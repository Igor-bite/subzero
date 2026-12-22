import AppKit
import SubzeroCore
import SubzeroEngine
import SubzeroSystem
import SwiftUI

/// Entry point. `--deactivate-filter` (the Homebrew cask's zap step) removes the
/// network filter and exits before anything else starts: no UI, no engine, nothing frozen or thawed.
@main
enum SubzeroMain {
    static let deactivateFilterFlag = "--deactivate-filter"
    /// Removal may wait for an administrator prompt; a stuck request must not hang the uninstall.
    static let deactivateFilterTimeout: TimeInterval = 30

    @MainActor
    static func main() {
        if DemoMode.isOn {
            // A release build has no demo inside: running it would be the real Subzero, with real signals.
            #if !DEBUG
            FileHandle.standardError.write(Data("Subzero: the demo needs a debug build (Scripts/run_demo.sh)\n".utf8))
            exit(1)
            #endif
        } else if CommandLine.arguments.dropFirst().contains(deactivateFilterFlag) {
            deactivateFilterAndExit()
        }
        SubzeroApp.main()
    }

    /// Exits 0 when the filter configuration and the extension are gone (or never were), 1 otherwise.
    @MainActor
    private static func deactivateFilterAndExit() -> Never {
        DispatchQueue.main.asyncAfter(deadline: .now() + deactivateFilterTimeout) {
            FileHandle.standardError.write(Data("Subzero: filter deactivation timed out\n".utf8))
            exit(1)
        }
        Task { @MainActor in
            let removed = await FilterActivation.deactivateForUninstall()
            if !removed { FileHandle.standardError.write(Data("Subzero: filter deactivation failed\n".utf8)) }
            exit(removed ? 0 : 1)
        }
        // The delegate callbacks and the task run on the main queue.
        dispatchMain()
    }
}

struct SubzeroApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuView(engine: appDelegate.engine, updates: appDelegate.updates)
        } label: {
            MenuBarLabel(engine: appDelegate.engine)
        }
        .menuBarExtraStyle(.window)

        Window("Subzero — настройки", id: SettingsView.windowID) {
            SettingsView(engine: appDelegate.engine, photos: appDelegate.photos, updates: appDelegate.updates)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 880, height: 720)
        .defaultLaunchBehavior(.suppressed)
        .commands { SubzeroCommands(updates: appDelegate.updates) }

        Window(PermissionTexts.windowTitle, id: PermissionsView.windowID) {
            PermissionsView(engine: appDelegate.engine)
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 520, height: 520)
        .defaultLaunchBehavior(.suppressed)
    }
}

struct SubzeroCommands: Commands {
    let updates: UpdateModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Проверить обновления…") { updates.checkFromMenu() }
            Button(PermissionTexts.checkCommand) {
                DockPolicy.showIcon()
                openWindow(id: PermissionsView.windowID)
                NSApp.activate()
            }
        }
        CommandGroup(replacing: .appSettings) {
            if DemoMode.isOn {
                Button("Панель демо") { DemoMode.showPanel() }
                    .keyboardShortcut("d", modifiers: .command)
            }
            Button("Настройки…") {
                DockPolicy.showIcon()
                openWindow(id: SettingsView.windowID)
                NSApp.activate()
            }
            .keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(replacing: .newItem) {}
    }
}

/// Lets AppKit code (Dock clicks, Dock menu) open the SwiftUI settings window.
@MainActor
final class WindowOpener {
    static let shared = WindowOpener()
    /// Set once the menu bar label is on screen.
    var action: OpenWindowAction? {
        didSet {
            guard settingsRequested, action != nil else { return }
            openSettings()
        }
    }
    /// Asked for before `action` was there: a click on a notification launched the app.
    private var settingsRequested = false

    private var settingsWindow: NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.contains(SettingsView.windowID) == true }
    }

    private var permissionsWindow: NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.contains(PermissionsView.windowID) == true }
    }

    var isSettingsVisible: Bool { settingsWindow?.isVisible == true }

    /// Opens (or brings forward) the settings window, on `page` if given.
    func openSettings(page: SettingsPage? = nil) {
        if let page { SettingsNavigation.shared.page = page }
        DockPolicy.showIcon()
        NSApp.activate()
        settingsRequested = action == nil
        if let action {
            action(id: SettingsView.windowID)
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// Opens (or brings forward) the settings window on what a notification is about; as it was without a target.
    func openSettings(target: NotificationTarget?) {
        if let target { SettingsNavigation.shared.show(target) }
        openSettings()
    }

    /// Opens (or brings forward) the permissions window.
    func openPermissions() {
        DockPolicy.showIcon()
        NSApp.activate()
        if let action {
            action(id: PermissionsView.windowID)
        }
        permissionsWindow?.makeKeyAndOrderFront(nil)
    }
}

/// Subzero's icon in the Dock and ⌘Tab. While one of its windows is open the icon is always there
/// (otherwise ⌘Tab can't reach the window); once the last one closes, it goes away unless
/// «Оставлять в Dock и ⌘Tab» is chosen (default: it goes away).
@MainActor
enum DockPolicy {
    static let key = "keepDockIconWhenClosed"

    static var keepWhenClosed: Bool {
        UserDefaults.standard.bool(forKey: key)
    }

    /// Call before activating for a window: switching after activation leaves the app without its menu bar.
    static func showIcon() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
    }

    /// Hides the icon if the setting says so and none of our windows is open.
    static func hideIconIfIdle() {
        guard !keepWhenClosed, NSApp.activationPolicy() != .accessory else { return }
        if !NSApp.windows.contains(where: { $0.isVisible && isOurs($0) }) {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    /// The settings and permissions windows and the demo's panel; not the menu bar panel, sheets or file dialogs.
    static func isOurs(_ window: NSWindow) -> Bool {
        guard let id = window.identifier?.rawValue else { return false }
        return id.contains(SettingsView.windowID) || id.contains(PermissionsView.windowID) || id == DemoMode.panelID
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let engine: GuardEngine
    /// The «Фото» tab's state lives as long as the app: closing the settings window must not orphan a running
    /// save (its summary lost) or forget the mirror folders already in use.
    let photos = PhotoCleanModel()
    /// In-app updates from GitHub Releases; lives as long as the app, like the engine.
    lazy var updates: UpdateModel = makeUpdates()
    private lazy var bridge = EngineBridge(engine: engine)
    private var signalSources: [DispatchSourceSignal] = []

    override init() {
        #if DEBUG
        engine = DemoMode.isOn ? DemoPanel.shared.stage.engine : GuardEngine()
        #else
        engine = GuardEngine()
        #endif
        super.init()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // One instance only: a second one would fight over SIGSTOP/SIGCONT.
        if let id = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .filter { $0 != NSRunningApplication.current }
            if let other = others.first {
                other.activate()
                exit(0)
            }
        }
        if !DockPolicy.keepWhenClosed {
            NSApp.setActivationPolicy(.accessory)
        }
        bridge.handleNotificationClicks()
        // Dock icon follows our windows. Every way of opening one shows the icon first (see `DockPolicy.showIcon`);
        // becoming key is the fallback for any path that doesn't.
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(windowDidBecomeKey(_:)), name: NSWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: nil)
    }

    @objc private func windowDidBecomeKey(_ note: Notification) {
        guard let window = note.object as? NSWindow, DockPolicy.isOurs(window) else { return }
        DockPolicy.showIcon()
    }

    @objc private func windowWillClose(_ note: Notification) {
        guard let window = note.object as? NSWindow, DockPolicy.isOurs(window) else { return }
        // The closing window still counts as visible here; look once it's gone.
        DispatchQueue.main.async { DockPolicy.hideIconIfIdle() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        SnapshotRenderer.runIfRequested()
        #endif
        // On kill/logout signals, unfreeze apps before exiting.
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.engine.shutdown()
                    exit(0)
                }
            }
            source.resume()
            signalSources.append(source)
        }
        if DemoMode.isOn {
            // No updates here: their files belong to the real Subzero.
            bridge.start()
            engine.start()
            DemoMode.showPanel()
            return
        }
        // Leftovers of an earlier update, and the pause the previous version handed over before restarting.
        UpdateFiles.removeStale()
        if let until = UpdateModel.takePauseHandoff(from: .standard, now: Date()) {
            engine.pause(until: until)
        }
        bridge.start()
        engine.start()
        updates.startSchedule()

        // Nothing configured yet: show settings right away.
        if engine.config.apps.isEmpty || engine.config.allowedCountries.isEmpty && engine.config.allowedNetworks.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                WindowOpener.shared.openSettings()
            }
        }
    }

    private func makeUpdates() -> UpdateModel {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        #if DEBUG
        if DemoMode.isOn { return DemoUpdates(version: version).model() }
        #endif
        let requirement = "(\(CodeIdentity.runningRequirement() ?? "never")) and notarized"
        return UpdateModel(
            currentVersion: AppVersion(version),
            appURL: Bundle.main.bundleURL,
            appName: "Subzero",
            feed: ReleaseFeed(userAgent: "Subzero/\(version)"),
            downloader: UpdateDownloader(userAgent: "Subzero/\(version)"),
            verifier: UpdateVerifier(appName: "Subzero", bundleIdentifier: Bundle.main.bundleIdentifier ?? "com.klyuzhevigor.subzero", requirement: requirement),
            installer: BundleInstaller(),
            defaults: .standard,
            isFrozen: { [engine] in engine.quitReleasesProtection },
            pausedUntil: { [engine] in
                if case .paused(let until) = engine.phase { return until }
                return nil
            },
            terminate: { NSApp.terminate(nil) }
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        engine.shutdown()
    }

    /// Dock icon click with no window open: show settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // `flag` is true whenever the menu bar item exists (its windows count as visible),
        // so check the settings window itself.
        if !WindowOpener.shared.isSettingsVisible { WindowOpener.shared.openSettings() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Right-click menu on the Dock icon.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let status = NSMenuItem(title: engine.statusSummary, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        let frozenNames = engine.frozenAppNames + engine.frozenSiteNames
        if !frozenNames.isEmpty {
            let frozen = NSMenuItem(title: "❄︎ \(frozenNames.joined(separator: ", "))", action: nil, keyEquivalent: "")
            frozen.isEnabled = false
            menu.addItem(frozen)
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Проверить IP сейчас") { [engine] in engine.requestCheck() })
        if case .paused = engine.phase {
            menu.addItem(ClosureMenuItem("Снять паузу") { [engine] in engine.endPause() })
        } else {
            menu.addItem(ClosureMenuItem("Пауза на 15 минут") { [engine] in engine.pause(for: 15 * 60) })
            menu.addItem(ClosureMenuItem("Пауза на 1 час") { [engine] in engine.pause(for: 60 * 60) })
        }
        menu.addItem(.separator())
        if DemoMode.isOn { menu.addItem(ClosureMenuItem("Панель демо") { DemoMode.showPanel() }) }
        menu.addItem(ClosureMenuItem("Проверить обновления…") { [updates] in updates.checkFromMenu() })
        menu.addItem(ClosureMenuItem("Настройки…") { WindowOpener.shared.openSettings() })
        menu.addItem(ClosureMenuItem(PermissionTexts.dockItem) { WindowOpener.shared.openPermissions() })
        return menu
    }
}

/// NSMenuItem that runs a closure.
@MainActor
final class ClosureMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(_ title: String, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func fire() { handler() }
}

struct MenuBarLabel: View {
    let engine: GuardEngine
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let phase = engine.phase
        HStack(spacing: 4) {
            Image(nsImage: MenuBarArt.image(color: phase.nsColor))
            if DemoMode.isOn { Text("ДЕМО") }
            if let text = engine.menuBarText {
                Text(text).monospacedDigit()
            }
        }
        .accessibilityLabel("Subzero: \(engine.statusSummary)")
        .task { WindowOpener.shared.action = openWindow }
    }
}
