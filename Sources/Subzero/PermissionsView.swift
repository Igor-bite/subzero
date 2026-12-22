import AppKit
import SubzeroCore
import SubzeroEngine
import SwiftUI
import UserNotifications

/// How a permission row looks: a green check, an orange warning or a grey question mark.
enum PermissionStatus: Equatable {
    case ok, warning, unknown
}

/// The state of one row: its icon and a one-line explanation.
struct PermissionState: Equatable {
    let status: PermissionStatus
    let text: String
}

/// Notification authorization as the window shows it; `unknown` when it cannot be asked (no .app bundle).
enum NotificationAccess: Equatable {
    case authorized, denied, notDetermined, unknown

    init(_ status: UNAuthorizationStatus?) {
        switch status {
        case .authorized, .provisional: self = .authorized
        case .denied: self = .denied
        case .notDetermined: self = .notDetermined
        case .none: self = .unknown
        @unknown default: self = .unknown
        }
    }
}

/// Texts and status logic of the permissions window, kept apart from the view so they can be tested.
enum PermissionTexts {
    static let windowTitle = "Subzero — разрешения"
    static let checkCommand = "Проверить разрешения…"
    static let dockItem = "Разрешения…"
    static let menuHelp = "Разрешения"
    static let refresh = "Обновить"
    static let footer = "Окно обновляется само, пока открыто. Что-то выдано, но здесь осталось оранжевым — нажмите «Обновить»."

    static let notificationsSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")

    // MARK: Titles

    static let applicationsTitle = "Subzero в «Программах»"
    static let routeMonitorTitle = "Мониторинг трафика"
    static let filterTitle = "Сетевое расширение"
    static let notificationsTitle = "Уведомления"
    static let safariTitle = "Расширение Safari"

    // MARK: Logic

    /// UNUserNotificationCenter crashes outside an app bundle (e.g. `swift run`).
    static func canAskNotifications(bundleIdentifier: String?, bundleURL: URL) -> Bool {
        bundleIdentifier != nil && bundleURL.pathExtension == "app"
    }

    /// A system extension loads only from an app in /Applications; the network extension needs it.
    static func installation(bundlePath: String, isDemo: Bool = DemoMode.isOn) -> PermissionState {
        if isDemo { return PermissionState(status: .ok, text: "для демо не нужно: сетевое расширение здесь ненастоящее") }
        if bundlePath.hasPrefix("/Applications/") {
            return PermissionState(status: .ok, text: "лежит в «Программах»")
        }
        return PermissionState(status: .warning, text: "перенесите Subzero в «Программы»: иначе сетевое расширение не запустится")
    }

    static func routeMonitor(enabled: Bool) -> PermissionState {
        enabled
            ? PermissionState(status: .ok, text: "включён")
            : PermissionState(status: .warning, text: "выключен: без него расширение не работает и маршруты не проверяются")
    }

    static func filter(_ state: FilterLinkState) -> PermissionState {
        let text = RouteTexts.filterState(state)
        switch state {
        case .running: return PermissionState(status: .ok, text: text)
        case .unavailable, .starting, .waitingForApp, .removedPendingReboot: return PermissionState(status: .unknown, text: text)
        // The first row already warns about this: one problem is counted once.
        case .notInApplications:
            return PermissionState(status: .unknown, text: "сначала перенесите Subzero в «Программы» — строка выше")
        case .off, .needsApproval, .needsFilterPermission, .disabledInSettings, .failed:
            return PermissionState(status: .warning, text: text)
        }
    }

    static func notifications(_ access: NotificationAccess) -> PermissionState {
        switch access {
        case .authorized: PermissionState(status: .ok, text: "разрешены")
        case .denied: PermissionState(status: .warning, text: "запрещены: о заморозке и утечках Subzero не сообщит")
        case .notDetermined: PermissionState(status: .warning, text: "ещё не запрашивались")
        case .unknown: PermissionState(status: .unknown, text: "неизвестно (запуск не из .app)")
        }
    }

    /// `problem` is `SafariExtension.problem(_:)`: it already says what to do. `linkLost`: the extension reported
    /// before and stopped (Safari is closed or it was turned off), which `problem` does not count as a fault.
    static func safari(identifier: String?, isEnabled: Bool?, problem: String?, linkLost: Bool = false) -> PermissionState {
        if identifier == nil {
            return PermissionState(status: .unknown, text: problem ?? "есть только в собранном Subzero.app")
        }
        if let problem { return PermissionState(status: .warning, text: problem) }
        if isEnabled == nil { return PermissionState(status: .unknown, text: "проверяется…") }
        if linkLost { return PermissionState(status: .unknown, text: "связь с расширением потеряна — откройте Safari") }
        return PermissionState(status: .ok, text: "включено, вкладки защищаемых сайтов подчиняются Subzero")
    }

    /// How many rows need attention, for the window's subtitle.
    static func summary(_ states: [PermissionState]) -> String {
        let warnings = states.filter { $0.status == .warning }.count
        if warnings > 0 { return "Требуют внимания: \(warnings)" }
        if states.contains(where: { $0.status == .unknown }) { return "Всё выдано, кроме того, что проверить нельзя" }
        return "Всё в порядке"
    }
}

/// «Subzero — разрешения»: everything Subzero needs from the system, with a button where there is something to do.
struct PermissionsView: View {
    static let windowID = "permissions"
    @Bindable var engine: GuardEngine
    private let safari = SafariExtension.shared
    @State private var notifications = NotificationAccess.unknown

    var body: some View {
        let rows = states
        Form {
            Section {
                row(PermissionTexts.applicationsTitle, rows.installation) {
                    if rows.installation.status == .warning {
                        Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                    }
                }
                row(PermissionTexts.routeMonitorTitle, rows.routeMonitor) {
                    Toggle("", isOn: $engine.config.routeMonitor)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(.green)
                        .accessibilityLabel(PermissionTexts.routeMonitorTitle)
                }
                row(PermissionTexts.filterTitle, rows.filter) { filterButtons }
                row(PermissionTexts.notificationsTitle, rows.notifications) { notificationButtons }
                row(PermissionTexts.safariTitle, rows.safari) {
                    if safari.identifier != nil {
                        Button("Настройки Safari…") { safari.openSafariSettings() }
                    }
                }
            } header: {
                HStack {
                    Text(PermissionTexts.summary(rows.all))
                    Spacer()
                    Button(PermissionTexts.refresh) { Task { await refresh() } }
                        .controlSize(.small)
                }
            } footer: {
                Text(PermissionTexts.footer).font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(Color(red: 0.06, green: 0.08, blue: 0.15))
        .frame(minWidth: 520, minHeight: 520)
        .environment(\.colorScheme, .dark)
        .tint(Arcade.ice)
        // Starts when the window appears and is cancelled when it goes away: no polling while hidden.
        .task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private struct Rows {
        let installation, routeMonitor, filter, notifications, safari: PermissionState
        var all: [PermissionState] { [installation, routeMonitor, filter, notifications, safari] }
    }

    private var states: Rows {
        Rows(
            installation: PermissionTexts.installation(bundlePath: Bundle.main.bundleURL.path),
            routeMonitor: PermissionTexts.routeMonitor(enabled: engine.config.routeMonitor),
            filter: PermissionTexts.filter(engine.filterState),
            notifications: PermissionTexts.notifications(notifications),
            safari: PermissionTexts.safari(
                identifier: safari.identifier, isEnabled: safari.isEnabled, problem: safari.problem(engine), linkLost: linkLost
            )
        )
    }

    private var linkLost: Bool {
        if case .lost = engine.safariLink { return true }
        return false
    }

    /// «Запросить» while the system has not been asked; «Открыть настройки» once it said no.
    @ViewBuilder
    private var notificationButtons: some View {
        switch notifications {
        case .notDetermined where canAskNotifications:
            Button("Запросить") {
                Task {
                    // Async API, not the completion handler: see SafariExtension.refresh.
                    _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                    await refresh()
                }
            }
        case .denied:
            if let url = PermissionTexts.notificationsSettingsURL {
                Button("Открыть настройки") { NSWorkspace.shared.open(url) }
            }
        case .authorized, .notDetermined, .unknown:
            EmptyView()
        }
    }

    private var canAskNotifications: Bool {
        PermissionTexts.canAskNotifications(bundleIdentifier: Bundle.main.bundleIdentifier, bundleURL: Bundle.main.bundleURL)
    }

    private func refresh() async {
        safari.refresh()
        guard canAskNotifications else {
            notifications = .unknown
            return
        }
        // Async API, not the completion handler: see SafariExtension.refresh.
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        notifications = NotificationAccess(settings.authorizationStatus)
    }

    private func row<Actions: View>(_ title: String, _ state: PermissionState, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon(state.status))
                .foregroundStyle(color(state.status))
                .font(.title3)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(state.text)
                    .font(.caption)
                    .foregroundStyle(state.status == .warning ? Palette.warning : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            actions()
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var filterButtons: some View {
        let state = engine.filterState
        if let url = RouteTexts.filterSettingsURL(state) {
            Button("Открыть настройки") { NSWorkspace.shared.open(url) }
        }
        if RouteTexts.canEnableFilter(state) {
            Button("Включить расширение") { engine.enableFilter() }
                .disabled(!engine.config.routeMonitor || state == .starting)
                .help(engine.config.routeMonitor ? "Активировать расширение и включить фильтр" : "Сначала включите мониторинг трафика")
        }
    }

    private func icon(_ status: PermissionStatus) -> String {
        switch status {
        case .ok: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .unknown: "questionmark.circle.fill"
        }
    }

    private func color(_ status: PermissionStatus) -> Color {
        switch status {
        case .ok: Palette.running
        case .warning: Palette.warning
        case .unknown: .gray
        }
    }
}

/// «⚠️» after an app's name: some of its domains went around the VPN.
struct DomainsAroundMark: View {
    static let help = "Хотя бы один домен этой программы шёл мимо VPN, и это не разрешено — см. «Мониторинг трафика» → «Домены программ». Отметка уходит, когда всё такое разрешено (списком или правилом «Разрешить» для процесса), или после очистки истории доменов."
    /// Inside «Домены программ» itself: the domains are right below.
    static let groupHelp = "Хотя бы один домен этой программы шёл мимо VPN, и это не разрешено — такие домены отмечены «мимо VPN». Отметка уходит, когда всё такое разрешено (списком или правилом «Разрешить» для процесса), или после очистки истории доменов."

    var help = Self.help

    var body: some View {
        Text("⚠️")
            .help(help)
            .accessibilityLabel("Домен мимо VPN")
    }
}
