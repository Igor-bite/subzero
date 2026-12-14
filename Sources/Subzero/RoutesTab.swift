import SubzeroCore
import SubzeroEngine
import SwiftUI

/// «Маршруты»: the route monitor's settings, the paths of the current network and the shared allow-list.
struct RoutesTab: View {
    @Bindable var engine: GuardEngine

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $engine.config.routeMonitor) {
                    row("Монитор маршрутов", "point.3.connected.trianglepath.dotted", .indigo)
                }
                Picker(selection: $engine.config.routeLeakAction) {
                    ForEach(RouteLeakAction.allCases, id: \.self) { Text(RouteTexts.action($0)).tag($0) }
                } label: {
                    row("Если соединение идёт мимо VPN", "exclamationmark.triangle.fill", .orange)
                }
                if engine.config.routeLeakAction == .drop {
                    caption(RouteTexts.dropWithoutExtension)
                }
                // Holding a connection needs the network extension, which this build does not have.
                Toggle(isOn: .constant(false)) {
                    VStack(alignment: .leading, spacing: 2) {
                        row("Придерживать соединение до проверки пути", "hand.raised.fill", .blue)
                        caption("нужно расширение").padding(.leading, 30)
                    }
                }
                .disabled(true)
                Picker(selection: $engine.config.routeProbeDepth) {
                    ForEach(2...6, id: \.self) { Text("\($0)").tag($0) }
                } label: {
                    row("Глубина проверки пути", "ruler.fill", .teal)
                }
                if let client = engine.proxyClient {
                    Label(RouteTexts.proxyClient(client), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Монитор")
            } footer: {
                Text("Subzero смотрит, по какому пути уходят соединения защищаемых программ, и сравнивает его с путём проверки IP. Если проверка IP идёт через туннель, а соединение — через обычную сеть, оно считается идущим мимо VPN, пока вы не разметите путь. Соединения видны под процессами программы.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            NetworkPathsSection(engine: engine)

            Section {
                RouteAllowRows(entries: $engine.config.routeAllowed)
            } header: {
                Label { Text("Разрешено мимо VPN") } icon: { IconTile(symbol: "checkmark.shield.fill", color: .green) }
            } footer: {
                Text("Соединения с этими назначениями могут идти мимо VPN, реакции нет. «*.example.com» подходит и для самого example.com. Имена из обратного DNS (PTR) для разрешения не годятся. Список отдельной программы — в её карточке в «Программах».")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func row(_ title: String, _ symbol: String, _ color: Color) -> some View {
        Label { Text(title) } icon: { IconTile(symbol: symbol, color: color) }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// Paths of the current network: the IP check's reference, labelled paths and the ones apps use now.
private struct NetworkPathsSection: View {
    let engine: GuardEngine

    var body: some View {
        let paths = engine.knownPaths
        Section {
            if !engine.config.routeMonitor {
                Text("Монитор маршрутов выключен.").foregroundStyle(.secondary)
            } else if paths.isEmpty {
                Text("Пути появятся после проверки IP и первых соединений программ.").foregroundStyle(.secondary)
            }
            let names = interfaceNames
            ForEach(paths) { path in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "\(RouteTexts.interface(path.id.interface, names: names)) · \(path.id.fingerprint.display)")
                            .font(.callout.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        if !path.apps.isEmpty {
                            Text(path.apps.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer()
                    // The IP check's own path takes its verdict: a label on it would mean nothing.
                    if path.isReference {
                        Badge(text: "эталон проверки IP", color: Palette.running, symbol: "checkmark")
                    } else {
                        PathLabelMenu(key: path.id, label: path.label, engine: engine, title: RouteTexts.label(path))
                    }
                }
            }
            if engine.config.routeMonitor {
                HStack {
                    Spacer()
                    Button("Забыть пометки этой сети") { engine.forgetLabelsOfCurrentNetwork() }
                        .disabled(!paths.contains { $0.label != nil })
                }
            }
        } header: {
            Label {
                Text(engine.networkKey.map { "Сеть: \(RouteTexts.network($0))" } ?? "Сеть")
            } icon: {
                IconTile(symbol: "network", color: .teal)
            }
        } footer: {
            Text("Пометки хранятся для каждой сети отдельно. «Через VPN / разрешено» — путь в порядке. «Напрямую (мимо)» — соединения по нему идут мимо VPN, и срабатывает реакция.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Interface key → BSD name, from the connections seen on it.
    private var interfaceNames: [String: String] {
        var names: [String: String] = [:]
        for byPID in engine.appFlows.values {
            for flows in byPID.values {
                for flow in flows {
                    if let key = flow.key, let name = flow.interface { names[key.interface] = name }
                }
            }
        }
        return names
    }
}

/// An editable list of allowed destinations: rows with «−» and a field to add `*.example.com`, a domain or a subnet.
struct RouteAllowRows: View {
    @Binding var entries: [RouteAllowEntry]
    @State private var newEntry = ""

    private var parsed: RouteAllowEntry? { RouteAllowEntry(parsing: newEntry) }

    var body: some View {
        ForEach(entries, id: \.self) { entry in
            HStack {
                Image(systemName: entry.kind == .network ? "number" : "globe").foregroundStyle(.teal)
                Text(RouteTexts.entry(entry)).font(.body.monospaced())
                Spacer()
                IconButton(symbol: "minus", color: Palette.danger, help: "Убрать") {
                    entries.removeAll { $0 == entry }
                }
            }
        }
        HStack {
            TextField("Домен или подсеть", text: $newEntry, prompt: Text("*.example.com или 203.0.113.0/24"))
                .onSubmit(add)
            if !newEntry.isEmpty {
                Image(systemName: parsed != nil ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(parsed != nil ? .green : .red)
            }
            Button("Добавить", action: add)
                .buttonStyle(.borderedProminent)
                .tint(.teal)
                .disabled(parsed == nil)
        }
    }

    private func add() {
        guard let entry = parsed else { return }
        if !entries.contains(entry) { entries.append(entry) }
        newEntry = ""
    }
}

/// The app's own allowed destinations, in its card under «Программы».
struct AppRouteAllowed: View {
    @Binding var entries: [RouteAllowEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Разрешено мимо VPN").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(entries, id: \.self) { entry in
                HStack(spacing: 6) {
                    Image(systemName: entry.kind == .network ? "number" : "globe")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.teal)
                    Text(RouteTexts.entry(entry)).font(.system(size: 11, design: .monospaced))
                    Spacer(minLength: 4)
                    Button {
                        entries.removeAll { $0 == entry }
                    } label: {
                        Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Убрать")
                }
            }
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 6)
        .background(Chamfer(cut: 4).fill(Arcade.night.opacity(0.45)))
    }
}
