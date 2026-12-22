import SubzeroCore
import SubzeroEngine
import SwiftUI

/// «Мониторинг трафика»: the route monitor's settings, the paths of the current network, the shared allow-list
/// and the domains each protected app connected to.
struct RoutesTab: View {
    @Bindable var engine: GuardEngine
    var navigation: SettingsNavigation = .shared
    @State private var domainQuery = ""
    @State private var expandedDomains: Set<UUID> = []
    /// The row a notification led to, while it glows.
    @State private var lit: RoutePlace?

    var body: some View {
        ScrollViewReader { scroll in
            form.task(id: navigation.targetCue) { await showTarget(scroll) }
        }
    }

    private var form: some View {
        Form {
            Section {
                Toggle(isOn: $engine.config.routeMonitor) {
                    row("Мониторинг трафика", "point.3.connected.trianglepath.dotted", .indigo)
                }
                FilterStatusRow(engine: engine)
                Picker(selection: $engine.config.routeLeakAction) {
                    ForEach(RouteLeakAction.allCases, id: \.self) { Text(RouteTexts.action($0)).tag($0) }
                } label: {
                    row("Если соединение идёт мимо VPN", "exclamationmark.triangle.fill", .orange)
                }
                if let text = RouteTexts.actionCaption(engine.config.routeLeakAction, filter: engine.filterState) {
                    caption(text)
                }
                // Holding a connection is the filter's job: off (and greyed) until it runs.
                let holdCaption = RouteTexts.holdCaption(engine.filterState)
                Toggle(isOn: holdCaption == nil ? $engine.config.routeHoldUntilKnown : .constant(false)) {
                    VStack(alignment: .leading, spacing: 2) {
                        row("Придерживать соединение до проверки пути", "hand.raised.fill", .blue)
                        if let holdCaption { caption(holdCaption).padding(.leading, 30) }
                    }
                }
                .disabled(holdCaption != nil)
                Picker(selection: $engine.config.routeProbeDepth) {
                    ForEach(2...6, id: \.self) { Text("\($0)").tag($0) }
                } label: {
                    row("Глубина проверки пути", "ruler.fill", .teal)
                }
                if let client = engine.proxyClient {
                    Label(RouteTexts.proxyClient(client), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .spotlight(.proxyClient, lit: lit)
                }
            } header: {
                Text("Монитор")
            } footer: {
                Text("Subzero смотрит, по какому пути уходят соединения защищаемых программ, и сравнивает его с путём проверки IP. Если проверка IP идёт через туннель, а соединение — через обычную сеть, оно считается идущим мимо VPN, пока вы не разметите путь. Соединения видны под процессами программы.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            NetworkPathsSection(engine: engine, lit: lit)

            Section {
                RouteAllowRows(entries: $engine.config.routeAllowed)
            } header: {
                Label { Text("Разрешено мимо VPN") } icon: { IconTile(symbol: "checkmark.shield.fill", color: .green) }
            } footer: {
                Text("Соединения с этими назначениями могут идти мимо VPN, реакции нет. «*.example.com» подходит и для самого example.com. Имена из обратного DNS (PTR) для разрешения не годятся. Список отдельной программы — в её карточке в «Программах».")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                ProcessRuleRows(rules: $engine.config.routeProcessRules)
            } header: {
                Label { Text(RouteTexts.processRulesTitle) } icon: { IconTile(symbol: "terminal.fill", color: .purple) }
            } footer: {
                Text(RouteTexts.processRulesFooter).font(.caption).foregroundStyle(.secondary)
            }

            DomainHistorySection(engine: engine, query: $domainQuery, expanded: $expandedDomains, lit: lit)
        }
        .formStyle(.grouped)
    }

    /// Scrolls to what the clicked notification is about and lights it up for a moment.
    private func showTarget(_ scroll: ScrollViewProxy) async {
        guard let target = navigation.takeTarget() else { return }
        lit = nil
        // Right after launch the history is still being read, and a reported host may be waiting for its name.
        var row = RoutePlace.row(for: target, in: engine)
        for _ in 0..<10 where row == nil {
            guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return }
            row = RoutePlace.row(for: target, in: engine)
        }
        guard let place = row ?? RoutePlace.fallback(for: target, in: engine) else { return }
        if case .domain(let app, _) = place {
            domainQuery = ""
            expandedDomains.insert(app)
        }
        // The page (or the group just opened) has to be laid out before it can be scrolled.
        guard (try? await Task.sleep(for: .milliseconds(200))) != nil else { return }
        withAnimation(.snappy(duration: 0.35)) { scroll.scrollTo(place, anchor: place.lightsUp ? .center : .top) }
        guard (try? await Task.sleep(for: .milliseconds(250))) != nil else { return }
        withAnimation(.easeOut(duration: 0.25)) { lit = place }
        guard (try? await Task.sleep(for: .seconds(1.2))) != nil else { return }
        withAnimation(.easeOut(duration: 0.9)) { lit = nil }
    }

    private func row(_ title: String, _ symbol: String, _ color: Color) -> some View {
        Label { Text(title) } icon: { IconTile(symbol: symbol, color: color) }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// «Расширение: …»: the network extension's state, what the user should do about it, and its buttons.
private struct FilterStatusRow: View {
    let engine: GuardEngine
    @State private var uninstalling = false

    var body: some View {
        let state = engine.filterState
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        if case .failed = state {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.warning)
                        }
                        Text("Расширение: \(RouteTexts.filterState(state))")
                            .foregroundStyle(color(state))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let url = RouteTexts.filterSettingsURL(state) {
                        Button("Открыть настройки") { NSWorkspace.shared.open(url) }
                            .controlSize(.small)
                    }
                }
            } icon: {
                IconTile(symbol: "puzzlepiece.extension.fill", color: .purple)
            }
            Spacer()
            Button(RouteTexts.checkPermissions) { WindowOpener.shared.openPermissions() }
                .controlSize(.small)
            if RouteTexts.canEnableFilter(state) {
                Button("Включить расширение") { engine.enableFilter() }
                    .disabled(!engine.config.routeMonitor || state == .starting || uninstalling)
                    .help(engine.config.routeMonitor ? "Активировать расширение и включить фильтр" : "Сначала включите мониторинг трафика")
            }
            if RouteTexts.canUninstallFilter(state) {
                if uninstalling { ProgressView().controlSize(.small) }
                Button("Удалить расширение") {
                    uninstalling = true
                    Task {
                        await engine.uninstallFilter()
                        uninstalling = false
                    }
                }
                .disabled(uninstalling)
            }
        }
    }

    private func color(_ state: FilterLinkState) -> Color {
        switch state {
        case .running: Palette.running
        case .notInApplications, .needsApproval, .needsFilterPermission, .disabledInSettings, .failed: Palette.warning
        case .unavailable, .off, .starting, .waitingForApp, .removedPendingReboot: .secondary
        }
    }
}

/// Paths of the current network: the IP check's reference, labelled paths and the ones apps use now.
private struct NetworkPathsSection: View {
    let engine: GuardEngine
    let lit: RoutePlace?

    var body: some View {
        let paths = engine.knownPaths
        Section {
            if !engine.config.routeMonitor {
                Text("Мониторинг трафика выключен.").foregroundStyle(.secondary)
            } else if paths.isEmpty {
                Text("Пути появятся после проверки IP и первых соединений программ.").foregroundStyle(.secondary)
            }
            let names = engine.interfaceNames
            let gateway = engine.networkKey?.gateway
            ForEach(paths) { path in
                PathRow(path: path, names: names, gateway: gateway, engine: engine, lit: lit)
                    .opacity(path.isActive ? 1 : 0.55)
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
            .id(RoutePlace.paths)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(RouteTexts.pathsLegend)
                Text(RouteTexts.pathsLegendLabels)
                Text(RouteTexts.pathsRetention)
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// One path: a human summary and its label; expanded, the hops one by one and what the path means.
private struct PathRow: View {
    let path: KnownPath
    let names: [String: String]
    let gateway: String?
    let engine: GuardEngine
    let lit: RoutePlace?
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(RouteTexts.hopLines(path, gateway: gateway).enumerated()), id: \.offset) { _, line in
                        Text(line).textSelection(.enabled)
                    }
                }
                Text(RouteTexts.pathMeaning(path))
                Text(RouteTexts.pathInterfaceLine(path, names: names))
                if let apps = RouteTexts.pathApps(path) { Text(apps) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(RouteTexts.pathSummary(path, names: names, gateway: gateway)).lineLimit(1).truncationMode(.tail)
                    // Not selectable: a click anywhere on the row opens it.
                    Text(verbatim: path.id.fingerprint.display)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    // A path kept after its connections closed; the minute hand moves on its own.
                    if !path.isActive, let lastSeen = path.lastSeen {
                        TimelineView(.everyMinute) { context in
                            Text(RouteTexts.lastSeen(lastSeen, now: context.date)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
                // The IP check's own path takes its verdict: a label on it would mean nothing.
                if path.isReference {
                    Badge(text: RouteTexts.referenceMark, color: Palette.running, symbol: "checkmark")
                        .help(RouteTexts.referenceHelp)
                } else {
                    PathLabelMenu(key: path.id, label: path.label, engine: engine, title: RouteTexts.label(path))
                }
            }
            .togglesOnTap($isExpanded)
            .spotlight(.path(path.id), lit: lit)
        }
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

/// The user's process rules: «процесс → назначение» with the action for it, and a row to add one.
struct ProcessRuleRows: View {
    @Binding var rules: [ProcessRouteRule]
    @State private var process = ""
    @State private var destination = ""
    @State private var action = RouteLeakAction.off

    private var parsed: RouteAllowEntry? { RouteAllowEntry(parsing: destination) }
    private var trimmedProcess: String { process.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canAdd: Bool { !trimmedProcess.isEmpty && parsed != nil }

    var body: some View {
        if rules.isEmpty {
            Text(RouteTexts.processRulesEmpty).font(.callout).foregroundStyle(.secondary)
        }
        ForEach($rules) { $rule in
            HStack(spacing: 8) {
                Text(rule.process).font(.body.monospaced()).lineLimit(1).truncationMode(.middle)
                Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                Text(RouteTexts.entry(rule.destination)).font(.body.monospaced()).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                Picker("", selection: $rule.action) {
                    ForEach(RouteLeakAction.allCases, id: \.self) { Text(RouteTexts.ruleAction($0)).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                IconButton(symbol: "minus", color: Palette.danger, help: "Убрать правило") {
                    rules.removeAll { $0.id == rule.id }
                }
            }
        }
        HStack {
            TextField("Процесс", text: $process, prompt: Text("glab"))
                .frame(maxWidth: 140)
            TextField("Назначение", text: $destination, prompt: Text("gitlab.com или *.gitlab.com"))
                .onSubmit(add)
            Picker("", selection: $action) {
                ForEach(RouteLeakAction.allCases, id: \.self) { Text(RouteTexts.ruleAction($0)).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            Button("Добавить", action: add)
                .buttonStyle(.borderedProminent)
                .tint(.purple)
                .disabled(!canAdd)
        }
    }

    private func add() {
        guard canAdd, let entry = parsed else { return }
        let rule = ProcessRouteRule(process: trimmedProcess, destination: entry, action: action)
        if let index = rules.firstIndex(where: { $0.samePair(rule) }) {
            rules[index].action = action
        } else {
            rules.append(rule)
        }
        process = ""
        destination = ""
        action = .off
    }
}
