import SubzeroCore
import SubzeroEngine
import SwiftUI

extension RouteStatus {
    var symbol: String {
        switch self {
        case .local, .allowed, .asReference, .labeledVPN: "checkmark"
        case .leak, .referenceBlocked: "exclamationmark.triangle"
        case .proxyClient, .checking, .undetermined, .otherPath: "questionmark"
        }
    }

    var color: Color {
        switch self {
        case .allowed, .asReference, .labeledVPN: Palette.running
        case .leak: Palette.danger
        case .referenceBlocked, .otherPath: Palette.warning
        case .local, .proxyClient, .checking, .undetermined: .secondary
        }
    }

    /// The user can do something about it: label the path or allow the destination.
    var needsDecision: Bool {
        switch self {
        case .leak, .otherPath: true
        default: false
        }
    }
}

/// Connections of one protected app, under its process list: per process, each connection with its path status.
/// Empty (draws nothing) while the route monitor is off or the app has no connections.
struct FlowList: View {
    let ruleID: UUID
    let processes: [ProcessRecord]
    let engine: GuardEngine
    private static let visibleFlows = 6

    var body: some View {
        let byPID = engine.appFlows[ruleID] ?? [:]
        if !byPID.isEmpty {
            let names = Dictionary(processes.map { ($0.pid, $0.displayName) }, uniquingKeysWith: { first, _ in first })
            let pids = byPID.keys.sorted()
            let count = byPID.values.reduce(0) { $0 + $1.count }
            let list = VStack(alignment: .leading, spacing: 6) {
                ForEach(pids, id: \.self) { pid in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: "\(names[pid] ?? "pid \(pid)") · pid \(pid)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        ForEach(byPID[pid] ?? []) { flow in
                            FlowRow(flow: flow, ruleID: ruleID, engine: engine)
                        }
                    }
                }
            }
            Group {
                if count > Self.visibleFlows {
                    ScrollView { list }.frame(height: 220)
                } else {
                    list
                }
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 6)
            .background(Chamfer(cut: 4).fill(Arcade.night.opacity(0.45)))
        }
    }
}

/// One connection: name, address, protocol, interface, status, and what can be done about it.
private struct FlowRow: View {
    let flow: FlowStatus
    let ruleID: UUID
    let engine: GuardEngine
    @State private var allowing = false

    var body: some View {
        let host = RouteTexts.host(flow)
        let remote = RouteTexts.remote(flow.flow)
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: flow.status.symbol)
                .font(.system(size: 9, weight: .black))
                .foregroundStyle(flow.status.color)
                .frame(width: 10)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(host.isEmpty ? remote : host)
                        .font(.system(size: 11))
                        .foregroundStyle(RouteTexts.isHint(flow) ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    Text(RouteTexts.statusLine(flow))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(flow.status.color)
                        .lineLimit(1)
                        .fixedSize()
                        .modifier(LocalHelp(isLocal: flow.status == .local))
                }
                Text(verbatim: details(remote: host.isEmpty ? nil : remote))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(flow.key.map { $0.fingerprint.display } ?? "Путь ещё не снят")
                if flow.status == .otherPath, let key = flow.key,
                   let similar = RouteTexts.similarLabeledPath(to: key, in: engine.knownPaths), let label = similar.label {
                    HStack(spacing: 6) {
                        Text("Похоже на путь \(similar.id.fingerprint.display) — разметить так же?")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Разметить") { engine.label(key, as: label) }
                            .controlSize(.mini)
                    }
                }
                if flow.status.needsDecision {
                    HStack(spacing: 6) {
                        PathLabelMenu(key: flow.key, label: currentLabel, engine: engine, title: "Разметить…")
                        Button("Разрешить…") { allowing = true }
                            .controlSize(.mini)
                            .popover(isPresented: $allowing, arrowEdge: .bottom) {
                                RouteAllowChoice(flow: flow.flow, ruleID: ruleID, engine: engine)
                            }
                    }
                }
            }
        }
    }

    private var currentLabel: PathLabel? {
        guard let key = flow.key else { return nil }
        return engine.knownPaths.first { $0.id == key }?.label
    }

    /// `104.18.32.47:443  TCP  utun10` (the address is left out when it is the row's title).
    private func details(remote: String?) -> String {
        [remote, flow.flow.proto.rawValue.uppercased(), flow.interface].compactMap { $0 }.joined(separator: "  ")
    }
}

/// «Разметить…»: labels a path of the current network. Disabled until the path is known.
struct PathLabelMenu: View {
    let key: PathKey?
    let label: PathLabel?
    let engine: GuardEngine
    let title: String

    var body: some View {
        Menu(title) {
            if let key {
                Button(RouteTexts.labelVPN) { engine.label(key, as: .vpn) }
                    .disabled(label == .vpn)
                Button(RouteTexts.labelDirect) { engine.label(key, as: .direct) }
                    .disabled(label == .direct)
                Divider()
                Button(RouteTexts.labelRemove) { engine.label(key, as: nil) }
                    .disabled(label == nil)
            }
        }
        .controlSize(.mini)
        .fixedSize()
        .disabled(key == nil)
        .help(key == nil ? "Путь ещё проверяется — разметить можно, когда он будет снят." : "Пометка действует в этой сети")
    }
}

/// «Разрешить…»: lets the connection's domain or subnet bypass the tunnel, for this app or all of them.
private struct RouteAllowChoice: View {
    let flow: Flow
    let ruleID: UUID
    let engine: GuardEngine
    @Environment(\.dismiss) private var dismiss
    @State private var forAll = false
    @State private var byDomain = true

    var body: some View {
        let domain = RouteAllowOptions.domain(for: flow)
        let subnet = RouteAllowOptions.subnet(around: flow.remote)
        let entry = domain != nil && byDomain ? domain : subnet
        VStack(alignment: .leading, spacing: 10) {
            Text("Разрешить мимо VPN").font(.headline)
            Picker("", selection: $forAll) {
                Text("Только для этой программы").tag(false)
                Text("Для всех программ").tag(true)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            Picker("", selection: $byDomain) {
                if let domain {
                    Text("Домен \(RouteTexts.entry(domain))").tag(true)
                }
                if let subnet {
                    Text("Подсеть \(RouteTexts.entry(subnet))").tag(false)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            Text("Подсеть /24 (IPv4) или /48 (IPv6) срабатывает, даже когда имя сайта ещё не известно. Имена из обратного DNS (PTR) для разрешения не годятся.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }
                Button("Разрешить") {
                    if let entry { engine.allowDestination(entry, for: forAll ? nil : ruleID) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(entry == nil)
            }
        }
        .padding(14)
        .frame(width: 320)
        .onAppear { byDomain = domain != nil }
    }
}

/// The local network's explanation as a tooltip, only on a «локальная сеть» status: an empty `.help` elsewhere
/// would still make an (empty) tooltip area.
private struct LocalHelp: ViewModifier {
    let isLocal: Bool

    func body(content: Content) -> some View {
        if isLocal {
            content.help(RouteTexts.localExplanation)
        } else {
            content
        }
    }
}
