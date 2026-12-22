import AppKit
import SubzeroCore
import SubzeroEngine
import SubzeroSystem
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

/// Pages of the settings window, in sidebar order.
enum SettingsPage: String, CaseIterable, Identifiable, Codable {
    case apps, allow, ipCheck, behavior, routes, journal, stats, photos, updates

    var id: Self { self }

    var title: String {
        switch self {
        case .apps: "Программы"
        case .allow: "Разрешено"
        case .ipCheck: "Проверка IP"
        case .behavior: "Поведение"
        case .routes: "Мониторинг трафика"
        case .journal: "Журнал"
        case .stats: "Статистика"
        case .photos: "Фото"
        case .updates: "Обновления"
        }
    }

    var symbol: String {
        switch self {
        case .apps: "square.stack.3d.up.fill"
        case .allow: "globe.europe.africa.fill"
        case .ipCheck: "checklist"
        case .behavior: "slider.horizontal.3"
        case .routes: "point.3.connected.trianglepath.dotted"
        case .journal: "list.bullet.rectangle.fill"
        case .stats: "chart.bar.xaxis"
        case .photos: "location.slash.fill"
        case .updates: "arrow.down.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .apps: .blue
        case .allow: .teal
        case .ipCheck: .cyan
        case .behavior: .gray
        case .routes: .indigo
        case .journal: .orange
        case .stats: .purple
        case .photos: .pink
        case .updates: .green
        }
    }
}

/// The selected settings page, shared so menus can open the window on a given page. Remembered across launches.
@MainActor @Observable final class SettingsNavigation {
    static let shared = SettingsNavigation()
    static let key = "settingsPage"

    @ObservationIgnored private let defaults: UserDefaults
    var page: SettingsPage {
        didSet { defaults.set(page.rawValue, forKey: Self.key) }
    }
    /// Counts the requests to show something on a page: the page looks for its target on every change.
    private(set) var targetCue = 0
    @ObservationIgnored private var target: NotificationTarget?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        page = defaults.string(forKey: Self.key).flatMap(SettingsPage.init(rawValue:)) ?? .apps
    }

    /// Selects the target's page and leaves the target for it to scroll to and light up.
    func show(_ target: NotificationTarget) {
        page = target.page
        self.target = target
        targetCue += 1
    }

    /// The target left for the page, once: coming back to the page later does not light it up again.
    func takeTarget() -> NotificationTarget? {
        defer { target = nil }
        return target
    }
}

struct SettingsView: View {
    static let windowID = "settings"
    @Bindable var engine: GuardEngine
    /// Owned by the app (`AppDelegate`), not the window: a running check or save survives switching pages and
    /// closing the window.
    let photos: PhotoCleanModel
    let updates: UpdateModel
    var navigation: SettingsNavigation = .shared

    var body: some View {
        VStack(spacing: 0) {
            SettingsBanner(engine: engine)
            HStack(spacing: 0) {
                sidebar
                    .frame(width: 210)
                Rectangle().fill(Arcade.night).frame(width: 1)
                detail(navigation.page)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .scrollContentBackground(.hidden)
                    .background(Color(red: 0.06, green: 0.08, blue: 0.15))
            }
        }
        .frame(minWidth: 760, minHeight: 600)
        .background(Arcade.night)
        .environment(\.colorScheme, .dark)
        .tint(Arcade.ice)
    }

    private var sidebar: some View {
        List(selection: selection) {
            ForEach(SettingsPage.allCases) { page in
                HStack {
                    Label { Text(page.title) } icon: { IconTile(symbol: page.symbol, color: page.color) }
                    if page == .updates, updates.offer != nil {
                        Spacer()
                        Circle().fill(Palette.running).frame(width: 8, height: 8)
                            .help("Доступна новая версия")
                    }
                }
                .tag(page)
            }
        }
        .listStyle(.sidebar)
        .contentMargins(.top, 12, for: .scrollContent)
    }

    private var selection: Binding<SettingsPage?> {
        Binding(get: { navigation.page }, set: { if let page = $0 { navigation.page = page } })
    }

    @ViewBuilder
    private func detail(_ page: SettingsPage) -> some View {
        switch page {
        case .apps: AppsTab(engine: engine)
        case .allow: AllowTab(engine: engine)
        case .ipCheck: IPCheckTab(engine: engine)
        case .behavior: BehaviorTab(engine: engine)
        case .routes: RoutesTab(engine: engine, navigation: navigation)
        case .journal: JournalTab(engine: engine)
        case .stats: StatsTab(engine: engine)
        case .photos: PhotosTab(model: photos)
        case .updates: UpdatesPage(updates: updates)
        }
    }
}

/// Title strip across the whole window: the fighter, the game name and the current state.
/// Its backdrop runs up under the transparent title bar; the window can be dragged by it.
private struct SettingsBanner: View {
    let engine: GuardEngine
    @AppStorage(EasterEggs.goldenKey) private var golden = false
    @State private var flipCue = 0
    @State private var titleClicks = ClickStreak(target: 7)
    @State private var blizzardAt: Date?

    var body: some View {
        HStack(alignment: .bottom, spacing: 12) {
            SpriteView(sprite: Frost.dressed(.stance, golden: golden), scale: 2, bob: true)
                .modifier(FighterTricks(height: 22, cue: flipCue))
                .padding(.bottom, 4)
            VStack(alignment: .leading, spacing: 4) {
                PixelText(text: "SUBZERO", scale: 5, colors: [Arcade.frost, Arcade.ice, Arcade.iceDeep])
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if titleClicks.click() {
                            blizzardAt = .now
                            flipCue += 1
                        }
                    }
                Text("Заморозка программ при чужом IP или утечке DNS")
                    .font(Arcade.font(11, weight: .bold))
                    .foregroundStyle(Arcade.frost.opacity(0.85))
                    .padding(.leading, 5)
            }
            .padding(.bottom, 26)
            Spacer()
            if DemoMode.isOn {
                Badge(text: "ДЕМО", color: .purple, symbol: "theatermasks.fill")
                    .padding(.bottom, 32)
            }
            Text(engine.statusSummary.uppercased())
                .font(Arcade.font(10, weight: .black))
                .foregroundStyle(engine.phase.tint)
                .lineLimit(1)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Chamfer(cut: 3).fill(Arcade.night.opacity(0.8)))
                .overlay(Chamfer(cut: 3).strokeBorder(engine.phase.tint.opacity(0.7), lineWidth: 1))
                .padding(.bottom, 30)
        }
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ArenaBackdrop(tint: engine.phase.tint).ignoresSafeArea(edges: .top))
        .overlay {
            if let blizzardAt {
                Blizzard(start: blizzardAt).ignoresSafeArea(edges: .top)
            }
        }
        .overlay(alignment: .bottom) { Rectangle().fill(Arcade.gold.opacity(0.8)).frame(height: 1) }
        .gesture(WindowDragGesture())
        .task(id: blizzardAt) {
            guard blizzardAt != nil else { return }
            guard (try? await Task.sleep(for: .seconds(Blizzard.duration))) != nil else { return }
            blizzardAt = nil
        }
        .modifier(KonamiCode {
            golden.toggle()
            flipCue += 1
        })
    }
}

// MARK: - Apps

struct AppsTab: View {
    @Bindable var engine: GuardEngine
    @State private var showingCLISheet = false
    @State private var alert: String?

    private var presets: [AppRule] {
        let existing = Set(engine.config.apps.map(\.kind))
        return (AppCatalog.installedPresets() + AppCatalog.cliPresets).filter { !existing.contains($0.kind) }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    if engine.config.apps.isEmpty {
                        Label("Пока ничего. Добавьте программы — при чужом IP они замёрзнут.", systemImage: "sparkles")
                            .foregroundStyle(.secondary)
                    }
                    ForEach($engine.config.apps) { $rule in
                        RuleRow(
                            rule: $rule,
                            app: engine.controlledApps.first { $0.id == rule.id },
                            engine: engine
                        ) {
                            engine.config.apps.removeAll { $0.id == rule.id }
                        }
                    }
                } header: {
                    Label { Text("Защищаемые программы") } icon: { IconTile(symbol: "shield.fill", color: .green) }
                } footer: {
                    Text("Замораживаются все процессы программы, включая помощники и всё, что она запустила. Браузер замерзает целиком, со всеми вкладками (для Safari — раздел ниже). Кнопки ❄︎ / ▶︎ / ✕ работают сразу, независимо от IP.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                SafariSection(engine: engine)

                let manualOnly = engine.controlledApps.filter { !$0.isProtected }
                if !manualOnly.isEmpty {
                    Section {
                        ForEach(manualOnly) { app in
                            let processes = AppProcesses(app: app, engine: engine)
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 10) {
                                    AppIcon(kind: app.kind)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(app.name)
                                            processes.toggle
                                        }
                                        AppStateBadge(app: app)
                                    }
                                    Spacer()
                                    AppControls(app: app, engine: engine)
                                }
                                processes.list
                                    .padding(.leading, 34)   // under the name: icon + spacing
                            }
                        }
                    } header: {
                        Label { Text("Заморожены вручную") } icon: { IconTile(symbol: "hand.raised.fill", color: .purple) }
                    }
                }

                if !presets.isEmpty {
                    Section {
                        ForEach(presets, id: \.kind) { preset in
                            HStack(spacing: 10) {
                                AppIcon(kind: preset.kind)
                                VStack(alignment: .leading) {
                                    Text(preset.name)
                                    Text(AppCatalog.subtitle(for: preset)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Button("Добавить") { add(preset) }
                                    .buttonStyle(.bordered)
                                    .tint(.green)
                            }
                        }
                    } header: {
                        Label { Text("Быстро добавить") } icon: { IconTile(symbol: "bolt.fill", color: .orange) }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Button { pickApps() } label: { Label("Добавить программу…", systemImage: "plus.app.fill") }
                    .buttonStyle(.borderedProminent)
                Button { showingCLISheet = true } label: { Label("Добавить CLI-команду…", systemImage: "terminal.fill") }
                    .buttonStyle(.bordered)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .sheet(isPresented: $showingCLISheet) {
            CLIRuleSheet { add($0) }
        }
        .alert("Нельзя добавить", isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } })) {
            Button("OK") { alert = nil }
        } message: {
            Text(alert ?? "")
        }
    }

    private func add(_ rule: AppRule) {
        if let reason = AppCatalog.rejection(for: rule) {
            alert = reason
            return
        }
        guard !engine.config.apps.contains(where: { $0.kind == rule.kind }) else { return }
        engine.config.apps.append(AppRule(name: rule.name, kind: rule.kind))
    }

    private func pickApps() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Защищать"
        NSApp.activate()
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { add(AppCatalog.rule(forAppAt: url)) }
    }
}

/// Sites protected in Safari through the extension.
private struct SafariSection: View {
    let engine: GuardEngine
    private let safari = SafariExtension.shared

    var body: some View {
        Section {
            ForEach(SafariSite.catalog) { site in
                let controlled = engine.controlledSites.first { $0.id == site.id }
                let on = engine.config.safariSites.contains(site.id)
                HStack(spacing: 10) {
                    Toggle("", isOn: binding(site.id))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(.green)
                        .help(on ? "Защищается" : "Защита выключена")
                    SiteIcon(id: site.id, name: site.name)
                        .saturation(on ? 1 : 0)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(site.name)
                            Text(site.domains.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if let controlled {
                            SiteStateBadge(site: controlled)
                        } else {
                            Text("Не защищается").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if let controlled {
                        SiteControls(site: controlled, engine: engine)
                    }
                }
                .opacity(on || controlled != nil ? 1 : 0.65)
            }

            HStack(alignment: .top, spacing: 10) {
                StatusDot(color: statusColor)
                    .padding(.top, 5)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("Расширение Subzero")
                        SafariLinkBadge(engine: engine)
                    }
                    Text(safari.problem(engine) ?? "Работает: вкладки этих сайтов подчиняются Subzero.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if safari.identifier != nil {
                    Button("Настройки Safari…") { safari.openSafariSettings() }
                        .buttonStyle(.bordered)
                }
            }
            .onAppear { safari.refresh() }
        } header: {
            Label { Text("Safari") } icon: { IconTile(symbol: "safari.fill", color: .blue) }
        } footer: {
            Text("Safari нельзя заморозить сигналом, поэтому вкладки этих сайтов замораживает расширение. При чужом IP сеть к сайту отрезается, а вкладки выгружаются и сами открываются снова, когда IP в порядке. Если разрешённый IP не вернулся вовремя, вкладки закрываются. Пока IP только перепроверяется (смена сети, пробуждение), сеть отрезана, но вкладки остаются. Если Subzero упал или завис, расширение само отрезает сайты от сети. Включите расширение в Safari → Настройки → Расширения и разрешите ему эти сайты.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var statusColor: Color {
        if safari.problem(engine) != nil { return Palette.warning }
        if case .connected = engine.safariLink { return Palette.running }
        return .gray
    }

    private func binding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { engine.config.safariSites.contains(id) },
            set: { on in
                if on {
                    if !engine.config.safariSites.contains(id) { engine.config.safariSites.append(id) }
                } else {
                    engine.config.safariSites.removeAll { $0 == id }
                }
            }
        )
    }
}

private struct RuleRow: View {
    @Binding var rule: AppRule
    let app: ControlledApp?
    let engine: GuardEngine
    let onDelete: () -> Void

    var body: some View {
        let processes = AppProcesses(app: app, engine: engine)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Toggle("", isOn: $rule.enabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(.green)
                    .help(rule.enabled ? "Защищается" : "Защита выключена")
                AppIcon(kind: rule.kind)
                    .saturation(rule.enabled ? 1 : 0)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(rule.name)
                        if engine.domainsWentAround(rule.id) {
                            DomainsAroundMark()
                        }
                        processes.toggle
                    }
                    if let app {
                        AppStateBadge(app: app)
                    } else {
                        Text(AppCatalog.subtitle(for: rule)).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer()
                if let app {
                    AppControls(app: app, engine: engine)
                }
                IconButton(symbol: "trash", color: .secondary, help: "Убрать из защиты", action: onDelete)
            }
            // The whole row opens the process list, not only «N процессов ›».
            .togglesOnTap(processes.toggleExpanded)
            .opacity(rule.enabled ? 1 : 0.65)
            .help(AppCatalog.subtitle(for: rule))
            processes.list
                .padding(.leading, 76)   // under the name: switch + icon
            if !rule.routeAllowed.isEmpty {
                AppRouteAllowed(entries: $rule.routeAllowed)
                    .padding(.leading, 76)
            }
        }
    }
}

/// Process count toggle and the expandable process tree of one app (shared expand state with the menu).
@MainActor
private struct AppProcesses {
    let app: ControlledApp?
    let engine: GuardEngine

    private var processes: [ProcessRecord] {
        guard let app, app.state != .notRunning else { return [] }
        return engine.appProcesses[app.id] ?? []
    }

    private var expanded: Bool {
        guard let app else { return false }
        return !processes.isEmpty && engine.expandedApps.contains(app.id)
    }

    @ViewBuilder var toggle: some View {
        if !processes.isEmpty {
            ProcessToggle(processes: processes, expanded: expanded) {
                withAnimation(.snappy(duration: 0.2), toggleExpanded)
            }
        }
    }

    /// Opens or closes the process list; nothing while the app has no processes.
    func toggleExpanded() {
        guard let app, !processes.isEmpty else { return }
        if expanded {
            engine.expandedApps.remove(app.id)
        } else {
            engine.expandedApps.insert(app.id)
        }
    }

    @ViewBuilder var list: some View {
        if let app, expanded {
            VStack(alignment: .leading, spacing: 6) {
                ProcessList(processes: processes)
                FlowList(ruleID: app.id, processes: processes, engine: engine)
            }
            .transition(.opacity)
        }
    }
}

private struct CLIRuleSheet: View {
    let onAdd: (AppRule) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var patterns = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label { Text("CLI-команда").font(.headline) } icon: { IconTile(symbol: "terminal.fill", color: .gray) }
            TextField("Название", text: $name, prompt: Text("Например, Aider"))
            TextField("Шаблоны через запятую", text: $patterns, prompt: Text("aider, /site-packages/aider/"))
            Text("Шаблон срабатывает, если совпадает с именем исполняемого файла (с учётом регистра) или, если в нём есть «/» или «@», встречается в пути. Для node, python, bun и т. п. проверяются и аргументы — так находятся скрипты.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }
                Button("Добавить") {
                    let list = patterns.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    let title = name.trimmingCharacters(in: .whitespaces)
                    onAdd(AppRule(name: title.isEmpty ? (list.first ?? "CLI") : title, kind: .patterns(list)))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(patterns.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

// MARK: - Allow lists

struct AllowTab: View {
    @Bindable var engine: GuardEngine
    @State private var newNetwork = ""
    @State private var countryToAdd = ""

    private var currentCountry: String? { engine.currentCountry }

    private var networkIsValid: Bool { IPNetwork(newNetwork) != nil }

    /// Current external addresses (IPv4, and IPv6 if checked): every address the services named, so a
    /// network that covers only a minority address is still marked «вы здесь».
    private var currentAddresses: [IPAddress] {
        guard let snap = engine.snapshot else { return [] }
        return snap.ipv4.addresses + (engine.config.checkIPv6 ? snap.ipv6.addresses : [])
    }

    private func isCovered(_ ip: IPAddress) -> Bool {
        engine.config.allowRules.networks.contains { $0.contains(ip) }
    }

    private func coversCurrent(_ entry: String) -> Bool {
        guard let net = IPNetwork(entry) else { return false }
        return currentAddresses.contains { net.contains($0) }
    }

    var body: some View {
        Form {
            Section {
                if engine.config.allowedCountries.isEmpty && engine.config.allowedNetworks.isEmpty {
                    Label("Ни одной страны и ни одного IP — любой адрес считается чужим.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                ForEach(engine.config.allowedCountries, id: \.self) { code in
                    HStack(spacing: 10) {
                        Text(CountryInfo.flag(code)).font(.title2)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(CountryInfo.name(code))
                            Text(code).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        if code == currentCountry {
                            Badge(text: "вы здесь", color: .green, symbol: "location.fill")
                        }
                        Spacer()
                        IconButton(symbol: "minus", color: Palette.danger, help: "Убрать") {
                            engine.config.allowedCountries.removeAll { $0 == code }
                        }
                    }
                }
                Picker("Добавить страну", selection: $countryToAdd) {
                    Text("Выберите…").tag("")
                    ForEach(CountryInfo.allCodes().filter { !engine.config.allowedCountries.contains($0) }, id: \.self) { code in
                        Text(CountryInfo.label(code)).tag(code)
                    }
                }
                .onChange(of: countryToAdd) { _, code in
                    guard !code.isEmpty else { return }
                    engine.allowCountry(code)
                    countryToAdd = ""
                }
                if let code = currentCountry, !engine.config.allowedCountries.contains(code) {
                    Button {
                        engine.allowCountry(code)
                    } label: {
                        Label("Разрешить текущую: \(CountryInfo.label(code))", systemImage: "location.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                }
            } header: {
                Label { Text("Разрешённые страны") } icon: { IconTile(symbol: "globe.europe.africa.fill", color: .blue) }
            } footer: {
                Text("Программы работают, только если внешний IP из этих стран.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                ForEach(engine.config.allowedNetworks, id: \.self) { net in
                    HStack {
                        Image(systemName: "number").foregroundStyle(.teal)
                        Text(net).font(.body.monospaced())
                        if coversCurrent(net) {
                            Badge(text: "вы здесь", color: .green, symbol: "location.fill")
                        }
                        Spacer()
                        IconButton(symbol: "minus", color: Palette.danger, help: "Убрать") {
                            engine.config.allowedNetworks.removeAll { $0 == net }
                        }
                    }
                }
                HStack {
                    TextField("IP или подсеть", text: $newNetwork, prompt: Text("185.10.10.10 или 10.0.0.0/8"))
                        .onSubmit(addNetwork)
                    if !newNetwork.isEmpty {
                        Image(systemName: networkIsValid ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(networkIsValid ? .green : .red)
                    }
                    Button("Добавить", action: addNetwork)
                        .buttonStyle(.borderedProminent)
                        .tint(.teal)
                        .disabled(!networkIsValid)
                }
                if currentAddresses.isEmpty {
                    HStack {
                        Image(systemName: "location.slash").foregroundStyle(.secondary)
                        Text("Текущий IP ещё не определён").foregroundStyle(.secondary)
                        Spacer()
                        Button("Добавить текущий") {}
                            .disabled(true)
                    }
                }
                ForEach(currentAddresses.filter { !isCovered($0) }, id: \.self) { ip in
                    HStack(spacing: 8) {
                        Image(systemName: "location.fill").foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Текущий \(ip.isV4 ? "IPv4" : "IPv6")").font(.caption).foregroundStyle(.secondary)
                            HStack(spacing: 6) {
                                Text(ip.description).font(.body.monospaced()).textSelection(.enabled)
                                    .lineLimit(1).truncationMode(.middle)
                                if let code = engine.snapshot?.countries[ip] {
                                    Text(CountryInfo.label(code)).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                        Spacer()
                        Button {
                            engine.allowIP(ip)
                        } label: {
                            Label("Добавить текущий", systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                    }
                }
            } header: {
                Label { Text("Разрешённые IP и подсети") } icon: { IconTile(symbol: "network", color: .teal) }
            } footer: {
                Text("Эти адреса разрешены всегда, независимо от страны — например, IP вашего VPN-сервера.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func addNetwork() {
        guard let net = IPNetwork(newNetwork) else { return }
        let text = net.description
        if !engine.config.allowedNetworks.contains(text) {
            engine.config.allowedNetworks.append(text)
        }
        newNetwork = ""
    }
}

// MARK: - DNS rules

extension DNSCheckMode {
    var title: String {
        switch self {
        case .off: "Игнорировать"
        case .warn: "Предупреждать"
        case .block: "Замораживать"
        case .kill: "Убивать сразу"
        }
    }

    var color: Color {
        switch self {
        case .off: .gray
        case .warn: Palette.warning
        case .block: Palette.frozen
        case .kill: Palette.danger
        }
    }
}

/// Default DNS leak behavior plus explicit rules for chosen resolver countries.
struct DNSRulesSection: View {
    @Bindable var engine: GuardEngine
    @State private var countryToAdd = ""

    var body: some View {
        Section {
            Picker(selection: $engine.config.dnsCheck) {
                ForEach(DNSCheckMode.allCases, id: \.self) { Text($0.title).tag($0) }
            } label: {
                Label { Text("Остальные страны") } icon: { IconTile(symbol: "globe", color: .cyan) }
            }
            ForEach($engine.config.dnsCountryRules, id: \.country) { $rule in
                HStack(spacing: 10) {
                    Text(CountryInfo.flag(rule.country)).font(.title2)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(CountryInfo.name(rule.country))
                        Text(rule.country).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    if engine.dnsFinding?.leak.country == rule.country {
                        Badge(text: "сейчас", color: rule.action.color, symbol: "drop.fill")
                    }
                    Spacer()
                    Picker("", selection: $rule.action) {
                        ForEach(DNSCheckMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    IconButton(symbol: "minus", color: Palette.danger, help: "Убрать правило") {
                        engine.config.dnsCountryRules.removeAll { $0.country == rule.country }
                    }
                }
            }
            Picker("Правило для страны", selection: $countryToAdd) {
                Text("Выберите…").tag("")
                ForEach(CountryInfo.allCodes().filter { code in !engine.config.dnsCountryRules.contains { $0.country == code } }, id: \.self) { code in
                    Text(CountryInfo.label(code)).tag(code)
                }
            }
            .onChange(of: countryToAdd) { _, code in
                guard !code.isEmpty else { return }
                // A new rule starts harmless: the user picks a stricter action deliberately.
                engine.config.dnsCountryRules.append(DNSCountryRule(country: code, action: .off))
                countryToAdd = ""
            }
        } header: {
            Label { Text("Утечка DNS") } icon: { IconTile(symbol: "drop.fill", color: .cyan) }
        } footer: {
            Text("Утечка DNS — трафик идёт через VPN, а DNS-запросы через резолвер в другой стране (обычно провайдера). Правило для страны срабатывает, когда резолвер в ней, даже если страна разрешена; резолвер в стране VPN утечкой не считается. «Убивать сразу» закрывает защищаемые программы без ожидания. Резолвер определяется через whoami.akamai.net.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Behavior

struct BehaviorTab: View {
    @Bindable var engine: GuardEngine
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?
    @AppStorage(DockPolicy.key) private var keepDockIconWhenClosed = false

    private static let intervals: [TimeInterval] = [10, 15, 30, 60, 120]
    private static let graces: [TimeInterval] = [60, 120, 300, 600, 900, 1800, 3600]

    var body: some View {
        Form {
            Section {
                Picker(selection: $engine.config.checkInterval) {
                    ForEach(Self.intervals, id: \.self) { Text(duration($0)).tag($0) }
                } label: {
                    row("Проверять IP каждые", "clock.fill", .blue)
                }
                LabeledContent {
                    HStack(spacing: 6) {
                        Text("\(engine.config.minAgree) из \(IPProbe.ipv4Services.count)").monospacedDigit()
                        Stepper("", value: $engine.config.minAgree, in: 1...4).labelsHidden()
                    }
                } label: {
                    row("Сколько сервисов должны назвать один IP", "person.3.fill", .indigo)
                }
                Toggle(isOn: $engine.config.checkIPv6) {
                    row("Проверять утечку IPv6", "6.circle.fill", .purple)
                }
            } header: {
                Text("Проверка")
            }

            DNSRulesSection(engine: engine)

            Section {
                Toggle(isOn: $engine.config.freezeOnNetworkChange) {
                    row("Замораживать при смене сети", "wifi", .blue)
                }
                Toggle(isOn: $engine.config.blockWhenOffline) {
                    row("Замораживать, когда нет интернета", "wifi.slash", .gray)
                }
                Toggle(isOn: $engine.config.killAfterGrace) {
                    row("Закрывать, если разрешённый IP не вернулся", "xmark.octagon.fill", .red)
                }
                Picker(selection: $engine.config.grace) {
                    ForEach(Self.graces, id: \.self) { Text(duration($0)).tag($0) }
                } label: {
                    row("Ждать перед закрытием", "timer", .orange)
                }
                .disabled(!engine.config.killAfterGrace)
            } header: {
                Text("Заморозка")
            } footer: {
                Text("Замороженная программа стоит и ничего не отправляет, но сохраняет состояние. Закрытие принудительное (SIGKILL): мягкое закрытие потребовало бы разморозить программу при чужом IP.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Picker(selection: $engine.config.menuBarText) {
                    Text("Только значок").tag(MenuBarText.icon)
                    Text("Флаг и страна").tag(MenuBarText.country)
                    Text("IP-адрес").tag(MenuBarText.ip)
                } label: {
                    row("Рядом со значком в строке меню", "menubar.rectangle", .indigo)
                }
                Picker(selection: $keepDockIconWhenClosed) {
                    Text("Убирать из Dock и ⌘Tab").tag(false)
                    Text("Оставлять в Dock и ⌘Tab").tag(true)
                } label: {
                    row("Значок, когда окно закрыто", "dock.rectangle", .blue)
                }
            } header: {
                Text("Вид")
            } footer: {
                Text("Пока окно Subzero открыто, значок есть в Dock и ⌘Tab всегда. Без значка Subzero остаётся в строке меню; бейдж с числом замороженных программ и меню по правому клику есть только у значка в Dock.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Прочее") {
                Toggle(isOn: $engine.config.notifications) {
                    row("Уведомления", "bell.badge.fill", .red)
                }
                Toggle(isOn: $launchAtLogin) {
                    row("Запускать при входе в систему", "power", .green)
                }
                .onChange(of: launchAtLogin) { _, on in setLaunchAtLogin(on) }
                .disabled(DemoMode.isOn)
                if let loginError {
                    Text(loginError).font(.caption).foregroundStyle(.red)
                }
                LabeledContent {
                    Button("Показать в Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([DemoMode.shownConfigURL])
                    }
                } label: {
                    row("Файл настроек", "doc.text.fill", .gray)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func row(_ title: String, _ symbol: String, _ color: Color) -> some View {
        Label { Text(title) } icon: { IconTile(symbol: symbol, color: color) }
    }

    private func duration(_ seconds: TimeInterval) -> String {
        seconds < 60 ? "\(Int(seconds)) с" : "\(Int(seconds / 60)) мин"
    }

    private func setLaunchAtLogin(_ on: Bool) {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            loginError = nil
        } catch {
            loginError = "Не получилось: \(error.localizedDescription)"
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}
