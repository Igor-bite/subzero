#if DEBUG
import AppKit
import SubzeroCore
import SubzeroEngine
import SubzeroSystem
import SwiftUI

/// Debug-only: `Subzero --render-snapshots <dir>` renders the UI with fake data
/// into PNGs (light and dark) and exits. Never starts checks or sends signals.
@MainActor
enum SnapshotRenderer {
    static func runIfRequested() {
        let args = CommandLine.arguments
        if let flag = args.firstIndex(of: "--render-iconset"), flag + 1 < args.count {
            IconRenderer.writeIconset(to: URL(fileURLWithPath: args[flag + 1], isDirectory: true))
            exit(0)
        }
        guard let flag = args.firstIndex(of: "--render-snapshots"), flag + 1 < args.count else { return }
        let dir = URL(fileURLWithPath: args[flag + 1], isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        render(to: dir)
        exit(0)
    }

    private static func makeEngine() -> (GuardEngine, cursor: UUID, chrome: UUID, claude: UUID) {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("subzero-snapshot-\(UUID()).json")
        // No domain history file: snapshots never read or write the real one.
        var routes = RouteDependencies.system
        routes.domains = nil
        let engine = GuardEngine(store: ConfigStore(url: tmp), defaults: nil, safari: nil, journal: nil, routes: routes)
        var config = GuardConfig()
        config.allowedCountries = ["NL", "DE"]
        config.allowedNetworks = ["185.10.10.10", "10.0.0.0/8"]
        let cursor = AppRule(name: "Cursor", kind: .bundle(path: "/Applications/Cursor.app"))
        let chrome = AppRule(name: "Google Chrome", kind: .bundle(path: "/Applications/Google Chrome.app"))
        let claude = AppRule(name: "Claude Code (CLI)", kind: .patterns(["claude"]))
        config.apps = [cursor, chrome, claude, AppRule(name: "Discord", kind: .bundle(path: "/Applications/Discord.app"), enabled: false)]
        engine.config = config
        return (engine, cursor.id, chrome.id, claude.id)
    }

    private static func cursorProcesses(stopped: Bool) -> [ProcessRecord] {
        let app = "/Applications/Cursor.app/Contents"
        let helper = "\(app)/Frameworks/Cursor Helper.app/Contents/MacOS/Cursor Helper"
        return [
            ProcessRecord(pid: 1201, ppid: 1, name: "Cursor", path: "\(app)/MacOS/Cursor", isStopped: stopped),
            ProcessRecord(pid: 1207, ppid: 1201, name: "Cursor Helper (G", path: "\(app)/Frameworks/Cursor Helper (GPU).app/Contents/MacOS/Cursor Helper (GPU)", isStopped: stopped),
            ProcessRecord(pid: 1215, ppid: 1201, name: "Cursor Helper (R", path: "\(app)/Frameworks/Cursor Helper (Renderer).app/Contents/MacOS/Cursor Helper (Renderer)", isStopped: stopped),
            ProcessRecord(pid: 1233, ppid: 1201, name: "Cursor Helper", path: helper, isStopped: stopped),
            ProcessRecord(pid: 2310, ppid: 1233, name: "zsh", path: "/bin/zsh", isStopped: stopped),
            ProcessRecord(pid: 2388, ppid: 2310, name: "node", path: "/opt/homebrew/bin/node",
                          arguments: ["node", "node_modules/.bin/vite"], isStopped: stopped),
            ProcessRecord(pid: 2402, ppid: 2310, name: "git", path: "/usr/bin/git", isStopped: stopped),
        ]
    }

    /// Cursor's connections on a network whose router carries the VPN (the IP check goes `en0` with a silent tunnel):
    /// one like the IP check, one on a path labelled «напрямую», one on a new path close to it, one still checked
    /// (named by PTR only) and one in the local network.
    /// Cursor with a leak, a reverse DNS hint and the router; Chrome; a rule removed since.
    private static func sampleDomainHistory(cursor: UUID, chrome: UUID) -> DomainHistory {
        var history = DomainHistory()
        let now = Date()
        func add(_ app: UUID, _ name: String, _ domain: String, _ source: HostSource?, ago: TimeInterval,
                 connections: Int = 1, around: Bool = false, local: Bool = false) {
            for index in 0..<connections {
                history.record(
                    app: app, name: name, entry: .init(name: domain, source: source, local: local),
                    newConnection: true, wentAround: around && index == 0, at: now.addingTimeInterval(-ago - Double(connections - index))
                )
            }
        }
        add(cursor, "Cursor", "api2.cursor.sh", .sni, ago: 30, connections: 14)
        add(cursor, "Cursor", "mc.yandex.ru", .dns, ago: 240, connections: 3, around: true)
        add(cursor, "Cursor", "lb-140-82-112-21-iad.github.com", .ptr, ago: 3 * 3600)
        add(cursor, "Cursor", "192.168.88.1", nil, ago: 2 * 86_400, local: true)
        add(chrome, "Google Chrome", "www.google.com", .system, ago: 90, connections: 5)
        add(UUID(), "Telegram", "telegram.org", .sni, ago: 9 * 86_400, connections: 2)
        return history
    }

    private static func applyRoutes(_ engine: GuardEngine, cursor: UUID) {
        let gateway = Hop.address(IPAddress("192.168.88.1")!)
        let reference = PathKey(interface: "if:en0", fingerprint: PathFingerprint(hops: [gateway, .silent, .silent]))
        let direct = PathKey(interface: "if:en0", fingerprint: PathFingerprint(hops: [
            gateway, .address(IPAddress("10.222.11.254")!), .address(IPAddress("10.11.12.163")!),
        ]))
        let other = PathKey(interface: "if:en0", fingerprint: PathFingerprint(hops: [
            gateway, .address(IPAddress("10.222.11.254")!), .address(IPAddress("10.11.12.99")!),
        ]))
        let kept = PathKey(interface: "tunnel:10.8.0.2", fingerprint: PathFingerprint(hops: [
            .address(IPAddress("10.8.0.1")!), .silent, .silent,
        ]))
        func flow(_ pid: Int32, _ remote: String, _ port: UInt16, host: String? = nil, source: HostSource? = nil,
                  key: PathKey?, status: RouteStatus, ptr: String? = nil) -> FlowStatus {
            let flow = Flow(pid: pid, proto: .tcp, local: IPAddress("192.168.88.20"), localPort: 50000 + port,
                            remote: IPAddress(remote)!, remotePort: port, host: host, hostSource: source)
            return FlowStatus(id: "\(pid)/\(remote):\(port)", flow: flow, interface: "en0", key: key, status: status, ptrName: ptr)
        }
        engine.debugApplyRoutes(
            appFlows: [cursor: [
                1201: [flow(1201, "192.168.88.10", 8080, key: nil, status: .local)],
                1215: [
                    flow(1215, "104.18.32.47", 443, host: "api2.cursor.sh", source: .system, key: reference, status: .asReference),
                    flow(1215, "77.88.55.88", 443, host: "mc.yandex.ru", source: .dns, key: direct, status: .leak(auto: false)),
                ],
                1233: [
                    flow(1233, "140.82.112.21", 443, host: "github.com", source: .sni, key: other, status: .otherPath),
                    flow(1233, "140.82.121.4", 443, key: nil, status: .checking, ptr: "lb-140-82-121-4-fra.github.com"),
                ],
            ]],
            knownPaths: [
                KnownPath(id: reference, label: nil, isReference: true, autoLeak: false, apps: ["Cursor"]),
                KnownPath(id: direct, label: .direct, isReference: false, autoLeak: false, apps: ["Cursor"]),
                KnownPath(id: other, label: nil, isReference: false, autoLeak: false, apps: ["Cursor"]),
                // Kept after its connections closed; the tunnel is down (no BSD name).
                KnownPath(id: kept, label: nil, isReference: false, autoLeak: false, apps: ["Cursor"],
                          lastSeen: Date().addingTimeInterval(-300), isActive: false),
            ],
            networkKey: NetworkKey(gateway: "192.168.88.1", gatewayMAC: "aa:bb:cc:dd:ee:01"),
            interfaceNames: ["if:en0": "en0"]
        )
    }

    private static func safari(claude: (open: Int, frozen: Int), chatgpt: (open: Int, frozen: Int), access: Bool = true) -> SafariReport {
        SafariReport(at: Date().timeIntervalSince1970, extensionVersion: "1.0", blocksNetwork: true, sites: [
            .init(id: "claude", open: claude.open, frozen: claude.frozen, access: true),
            .init(id: "chatgpt", open: chatgpt.open, frozen: chatgpt.frozen, access: access),
        ])
    }

    private static func render(to dir: URL) {
        let nl = IPAddress("185.10.10.10")!
        let ru = IPAddress("95.165.10.20")!
        let resolverRU = IPAddress("77.88.8.8")!
        let telegram = ManualFreeze(id: UUID(), name: "Telegram", kind: .bundle(path: "/Applications/Telegram.app"))

        var scenarios: [(String, GuardEngine)] = []

        do {
            let (engine, cursor, chrome, claude) = makeEngine()
            engine.config.dnsCheck = .warn
            engine.debugApply(
                snapshot: NetworkSnapshot(ipv4: .agreed(nl, votes: 4), ipv6: .none, countries: [nl: "NL", resolverRU: "RU"], dnsResolver: resolverRU),
                verdict: .allowed(nl),
                appStates: [cursor: .running, chrome: .running, claude: .notRunning, telegram.id: .frozen],
                manualFreezes: [telegram],
                safariReport: safari(claude: (2, 0), chatgpt: (0, 0), access: false)
            )
            scenarios.append(("menu-protected", engine))
        }
        do {
            let (engine, cursor, chrome, claude) = makeEngine()
            engine.debugApply(
                snapshot: NetworkSnapshot(ipv4: .agreed(ru, votes: 4), ipv6: .none, countries: [ru: "RU", resolverRU: "RU"], dnsResolver: resolverRU),
                verdict: .blocked(.notAllowed(ru, country: "RU")),
                appStates: [cursor: .frozen, chrome: .running, claude: .frozen],
                frozenRuleIDs: [cursor, claude],
                overrides: [chrome],
                killDeadline: Date().addingTimeInterval(187),
                appProcesses: [
                    cursor: cursorProcesses(stopped: true),
                    chrome: [ProcessRecord(pid: 812, ppid: 1, name: "Google Chrome", path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")],
                    claude: [
                        ProcessRecord(pid: 4120, ppid: 3990, name: "node", path: "/opt/homebrew/bin/node",
                                      arguments: ["node", "/Users/me/.local/bin/claude"], isStopped: true),
                        ProcessRecord(pid: 4188, ppid: 4120, name: "rg", path: "/opt/homebrew/bin/rg", isStopped: true),
                    ],
                ],
                expandedApps: [cursor],
                manualSiteFreezes: ["chatgpt"],
                safariReport: safari(claude: (0, 3), chatgpt: (0, 1))
            )
            scenarios.append(("menu-blocked", engine))
        }
        do {
            let (engine, cursor, chrome, claude) = makeEngine()
            engine.config.routeMonitor = true
            engine.debugApply(
                snapshot: NetworkSnapshot(ipv4: .agreed(nl, votes: 4), ipv6: .none, countries: [nl: "NL"]),
                verdict: .allowed(nl),
                appStates: [cursor: .running, chrome: .running, claude: .notRunning],
                appProcesses: [cursor: cursorProcesses(stopped: false)],
                expandedApps: [cursor]
            )
            applyRoutes(engine, cursor: cursor)
            scenarios.append(("menu-routes", engine))
        }
        // Throw frames are built right before capture: the animation is time-based.
        func thawEngine(age: TimeInterval) -> GuardEngine {
            let (engine, cursor, chrome, _) = makeEngine()
            engine.debugApply(
                snapshot: NetworkSnapshot(ipv4: .agreed(nl, votes: 4), ipv6: .none, countries: [nl: "NL"]),
                verdict: .allowed(nl),
                appStates: [cursor: .running, chrome: .running],
                lastHit: EnforcementHit(names: ["Cursor"], kinds: [.bundle(path: "/Applications/Cursor.app")], at: Date().addingTimeInterval(0.4 - age), kind: .thaw)
            )
            return engine
        }
        func throwEngine(age: TimeInterval) -> GuardEngine {
            let (engine, cursor, chrome, _) = makeEngine()
            engine.debugApply(
                snapshot: NetworkSnapshot(ipv4: .agreed(ru, votes: 4), ipv6: .none, countries: [ru: "RU"]),
                verdict: .blocked(.notAllowed(ru, country: "RU")),
                appStates: [cursor: .frozen, chrome: .frozen],
                frozenRuleIDs: [cursor, chrome],
                killDeadline: Date().addingTimeInterval(299),
                // Capture happens ~0.4 s after the view is installed.
                lastHit: EnforcementHit(names: ["Cursor"], kinds: [.bundle(path: "/Applications/Cursor.app")], at: Date().addingTimeInterval(0.4 - age), kind: .freeze)
            )
            return engine
        }
        let timed: [(String, () -> GuardEngine)] = [
            ("menu-throw", { throwEngine(age: 0.3) }),
            ("menu-impact", { throwEngine(age: 0.95) }),
            ("menu-thaw-throw", { thawEngine(age: 0.55) }),
            ("menu-thaw-melt", { thawEngine(age: 1.3) }),
        ]
        do {
            let (engine, cursor, chrome, _) = makeEngine()
            engine.debugApply(
                snapshot: NetworkSnapshot(ipv4: .agreed(nl, votes: 4), ipv6: .none, countries: [nl: "NL"]),
                verdict: .allowed(nl),
                appStates: [cursor: .running, chrome: .running],
                pausedUntil: Date().addingTimeInterval(45 * 60)
            )
            scenarios.append(("menu-paused", engine))
        }

        do {
            let (engine, cursor, chrome, claude) = makeEngine()
            engine.config.dnsCountryRules = [DNSCountryRule(country: "RU", action: .kill)]
            engine.debugApply(
                snapshot: NetworkSnapshot(ipv4: .agreed(nl, votes: 4), ipv6: .none, countries: [nl: "NL", resolverRU: "RU"], dnsResolver: resolverRU),
                verdict: .blocked(.dnsLeak(resolverRU, country: "RU")),
                appStates: [cursor: .notRunning, chrome: .notRunning, claude: .notRunning],
                frozenRuleIDs: []
            )
            scenarios.append(("menu-dnskill", engine))
        }
        do {
            let (engine, cursor, chrome, claude) = makeEngine()
            engine.debugApply(snapshot: nil, verdict: nil, appStates: [cursor: .running, chrome: .running, claude: .notRunning])
            scenarios.append(("menu-checking", engine))
        }
        // IP check services name different addresses: all allowed (a warning), then one foreign (a block).
        let de = IPAddress("185.20.20.20")!
        func splitSnapshot(_ other: IPAddress, country: String) -> NetworkSnapshot {
            NetworkSnapshot(
                ipv4: .disagreement([nl: 3, other: 1]), ipv6: .none, countries: [nl: "NL", other: country],
                services: [
                    ServiceAnswer(service: "api.ipify.org", family: .v4, ip: nl, duration: 0.084),
                    ServiceAnswer(service: "ipv4.icanhazip.com", family: .v4, ip: other, duration: 0.231),
                    ServiceAnswer(service: "v4.ident.me", family: .v4, ip: nl, duration: 0.156),
                    ServiceAnswer(service: "checkip.amazonaws.com", family: .v4, ip: nl, duration: 0.402),
                ]
            )
        }
        let splitAllowed = makeEngine()
        splitAllowed.0.debugApply(
            snapshot: splitSnapshot(de, country: "DE"), verdict: .allowed(nl),
            appStates: [splitAllowed.cursor: .running, splitAllowed.chrome: .running, splitAllowed.claude: .notRunning]
        )
        scenarios.append(("menu-ipsplit", splitAllowed.0))

        let appearances: [(String, NSAppearance)] = [
            ("light", NSAppearance(named: .aqua)!),
            ("dark", NSAppearance(named: .darkAqua)!),
        ]

        for (name, make) in timed {
            for (suffix, appearance) in appearances {
                save(MenuView(engine: make(), updates: makeUpdates()), width: 350, height: nil, appearance: appearance,
                     to: dir.appendingPathComponent("\(name)-\(suffix).png"))
            }
        }

        for (name, engine) in scenarios {
            for (suffix, appearance) in appearances {
                save(MenuView(engine: engine, updates: makeUpdates()), width: 350, height: nil, appearance: appearance,
                     to: dir.appendingPathComponent("\(name)-\(suffix).png"))
            }
        }

        // Update card and page.
        if let engine = scenarios.first?.1 {
            let dark = appearances[1].1
            let verified = VerifiedUpdate(appURL: URL(fileURLWithPath: "/tmp/Subzero.app"), version: snapshotOffer.version, stagingDirectory: URL(fileURLWithPath: "/tmp"))
            let pauseEnd = Calendar.current.date(bySettingHour: 14, minute: 30, second: 0, of: Date()) ?? Date()
            let cases: [(String, UpdateModel)] = [
                ("menu-update-available", makeUpdates(state: .available(snapshotOffer))),
                ("menu-update-downloading", makeUpdates(state: .downloading(snapshotOffer, progress: 0.42))),
                ("menu-update-frozen", makeUpdates(state: .ready(snapshotOffer, verified), frozen: true)),
                ("menu-update-paused", makeUpdates(state: .available(snapshotOffer), pausedUntil: pauseEnd)),
            ]
            for (name, updates) in cases {
                save(MenuView(engine: engine, updates: updates), width: 350, height: nil, appearance: dark,
                     to: dir.appendingPathComponent("\(name)-dark.png"))
            }
            save(UpdatesPage(updates: makeUpdates(state: .available(snapshotOffer))), width: 600, height: 560, appearance: dark,
                 to: dir.appendingPathComponent("settings-updates-dark.png"))
            save(UpdatesPage(updates: makeUpdates(state: .upToDate)), width: 600, height: 400, appearance: dark,
                 to: dir.appendingPathComponent("settings-updates-uptodate-dark.png"))
        }

        // «Проверка IP»: an allowed disagreement (warning), then a foreign address among the answers (block).
        for (suffix, appearance) in appearances {
            save(IPCheckTab(engine: splitAllowed.0), width: 600, height: 720, appearance: appearance,
                 to: dir.appendingPathComponent("settings-ipcheck-\(suffix).png"))
        }
        do {
            var snap = splitSnapshot(ru, country: "RU")
            snap.services[3] = ServiceAnswer(service: "checkip.amazonaws.com", family: .v4, ip: nil, failure: .timeout, duration: 6.0)
            snap.ipv4 = .disagreement([nl: 2, ru: 1])
            let blocked = makeEngine()
            blocked.0.debugApply(snapshot: snap, verdict: .blocked(.servicesDisagree([ru, nl])), frozenRuleIDs: [blocked.cursor])
            save(IPCheckTab(engine: blocked.0), width: 600, height: 760, appearance: appearances[1].1,
                 to: dir.appendingPathComponent("settings-ipcheck-blocked-dark.png"))
        }

        // Current IP not yet in the allowed list, so "Добавить текущий" shows up.
        let fresh = IPAddress("89.20.30.40")!
        let (engine, cursor, chrome, claude) = makeEngine()
        engine.debugApply(
            snapshot: NetworkSnapshot(ipv4: .agreed(fresh, votes: 4), ipv6: .none, countries: [fresh: "NL"]),
            verdict: .allowed(fresh),
            appStates: [cursor: .frozen, chrome: .running, claude: .notRunning],
            manualFreezes: [ManualFreeze(id: UUID(), name: "Cursor", kind: .bundle(path: "/Applications/Cursor.app")), telegram],
            appProcesses: [cursor: cursorProcesses(stopped: true)],
            expandedApps: [cursor],
            safariReport: safari(claude: (1, 0), chatgpt: (0, 0))
        )
        engine.config.routeMonitor = true
        engine.config.routeAllowed = [RouteAllowEntry(parsing: "*.yandex.ru")!, RouteAllowEntry(parsing: "203.0.113.0/24")!]
        if let index = engine.config.apps.firstIndex(where: { $0.id == cursor }) {
            engine.config.apps[index].routeAllowed = [RouteAllowEntry(parsing: "*.cursor.sh")!]
        }
        applyRoutes(engine, cursor: cursor)
        engine.debugApplyDomainHistory(sampleDomainHistory(cursor: cursor, chrome: chrome))
        for (suffix, appearance) in appearances {
            save(RoutesTab(engine: engine), width: 600, height: 1300, appearance: appearance, to: dir.appendingPathComponent("settings-routes-\(suffix).png"))
        }
        for (suffix, appearance) in appearances {
            save(AppsTab(engine: engine), width: 600, height: 1100, appearance: appearance, to: dir.appendingPathComponent("settings-apps-\(suffix).png"))
            save(AllowTab(engine: engine), width: 600, height: 540, appearance: appearance, to: dir.appendingPathComponent("settings-allow-\(suffix).png"))
            engine.config.dnsCountryRules = [DNSCountryRule(country: "RU", action: .kill), DNSCountryRule(country: "US", action: .off)]
            save(BehaviorTab(engine: engine), width: 600, height: 900, appearance: appearance, to: dir.appendingPathComponent("settings-behavior-\(suffix).png"))
            save(SettingsView(engine: engine, photos: PhotoCleanModel(), updates: makeUpdates(state: .available(snapshotOffer)), navigation: SettingsNavigation(defaults: UserDefaults(suiteName: "subzero-snapshot")!)), width: 880, height: 720, appearance: appearance, titled: true, to: dir.appendingPathComponent("settings-window-\(suffix).png"))
        }
        // Journal and stats over a made-up week.
        let today = Calendar.current.startOfDay(for: Date())
        let journalNow = today.addingTimeInterval(18.5 * 3600)
        engine.journal.debugReplace(sampleJournal(today: today, now: journalNow))
        for (suffix, appearance) in appearances {
            save(JournalTab(engine: engine), width: 600, height: 560, appearance: appearance, to: dir.appendingPathComponent("settings-journal-\(suffix).png"))
            save(StatsTab(engine: engine, fixedNow: journalNow), width: 600, height: 1500, appearance: appearance, to: dir.appendingPathComponent("settings-stats-\(suffix).png"))
        }
        save(StatsTab(engine: engine, fixedNow: journalNow, period: .day), width: 600, height: 900, appearance: appearances[1].1, to: dir.appendingPathComponent("settings-stats-day-dark.png"))
        engine.journal.debugReplace([])
        save(JournalTab(engine: engine), width: 600, height: 400, appearance: appearances[1].1, to: dir.appendingPathComponent("settings-journal-empty-dark.png"))
        save(StatsTab(engine: engine, fixedNow: journalNow), width: 600, height: 400, appearance: appearances[1].1, to: dir.appendingPathComponent("settings-stats-empty-dark.png"))

        // Photos: one row per status with a save summary (tall enough to show every row), the progress bar
        // while saving, and the empty drop zone.
        let photos = PhotoCleanModel(previewRows: samplePhotoRows(), summary: samplePhotoSummary())
        for (suffix, appearance) in appearances {
            save(PhotosTab(model: photos), width: 600, height: 770, appearance: appearance, to: dir.appendingPathComponent("settings-photos-\(suffix).png"))
        }
        let saving = PhotoCleanModel(previewRows: samplePhotoRows(), summary: nil, activity: .saving(done: 1208, total: 4815))
        save(PhotosTab(model: saving), width: 600, height: 400, appearance: appearances[1].1, to: dir.appendingPathComponent("settings-photos-saving-dark.png"))
        save(PhotosTab(model: PhotoCleanModel()), width: 600, height: 400, appearance: appearances[1].1, to: dir.appendingPathComponent("settings-photos-empty-dark.png"))

        // Only IP addresses allowed, no countries: no "nothing allowed" warning.
        let countries = engine.config.allowedCountries
        engine.config.allowedCountries = []
        save(AllowTab(engine: engine), width: 600, height: 540, appearance: appearances[1].1, to: dir.appendingPathComponent("settings-allow-ipsonly-dark.png"))
        engine.config.allowedCountries = countries
        print("Snapshots written to \(dir.path)")
    }

    private static func samplePhotoRows() -> [PhotoCleanModel.Row] {
        let pictures = URL(fileURLWithPath: "/Users/me/Pictures", isDirectory: true)
        let trip = pictures.appendingPathComponent("Отпуск", isDirectory: true)
        let mirror = pictures.appendingPathComponent("Отпуск (без GPS)", isDirectory: true)
        func inTrip(_ dir: String, _ name: String) -> PhotoItem {
            let parent = dir.isEmpty ? trip : trip.appendingPathComponent(dir, isDirectory: true)
            return PhotoItem(source: parent.appendingPathComponent(name), folder: trip, relativeDirectory: dir)
        }
        func loose(_ name: String) -> PhotoItem {
            PhotoItem(source: URL(fileURLWithPath: "/Users/me/Desktop/\(name)"), folder: nil, relativeDirectory: "")
        }
        return [
            .init(item: inTrip("день 1", "IMG_1234.HEIC"), status: .gps(PhotoCoordinate(latitude: 55.7558, longitude: 37.6173))),
            .init(item: inTrip("день 1", "IMG_1235.HEIC"), status: .noGPS),
            .init(item: inTrip("", "IMG_1236.jpg"), status: .saved(mirror.appendingPathComponent("IMG_1236.jpg"))),
            .init(item: inTrip("день 2/горы", "IMG_1240.HEIC"), status: .copied(mirror.appendingPathComponent("день 2/горы/IMG_1240.HEIC"))),
            .init(item: inTrip("день 2", "DJI_0042 панорама над перевалом в тумане, вид на ледник и озеро с вертолётной площадки.DNG"), status: .gps(nil)),
            .init(item: inTrip("", "scan.dng"), status: .failed(PhotoCleanError.metadataLost(["exif:LensModel", "tiff:Software"]).text)),
            .init(item: inTrip("", "обложка.psd"), status: .failed(PhotoCleanError.refused(.nestedGPS).text)),
            .init(item: loose("Панорама 360.tif"), status: .failed(PhotoReadError.tooLarge.text)),
            .init(item: loose("Снимок экрана 2026-11-28 в 14.03.11.png"), status: .checking),
            .init(item: loose("old-favicon.ico"), status: .unsupported),
            .init(item: loose("заметки.txt"), status: .notPhoto),
            .init(item: loose("IMG_1300.MOV"), status: .video),
        ]
    }

    private static func samplePhotoSummary() -> PhotoCleanModel.Summary {
        var summary = PhotoCleanModel.Summary(saved: 1, copied: 1, videos: 3, notPhotos: 1, unsupported: 1, total: 3)
        summary.failed = [.init(name: "scan.dng", reason: PhotoCleanError.metadataLost(["exif:LensModel", "tiff:Software"]).text)]
        summary.revealURL = URL(fileURLWithPath: "/Users/me/Pictures/Отпуск (без GPS)", isDirectory: true)
        summary.folderName = "Отпуск (без GPS)"
        return summary
    }

    /// A week of plausible history: daily runs, blocks with freezes, a kill, a DNS warning, services naming
    /// different allowed IPs, a pause, sleep.
    private static func sampleJournal(today: Date, now: Date) -> [JournalEntry] {
        var entries: [JournalEntry] = []
        func add(_ at: Date, _ event: JournalEvent) {
            guard at <= now else { return }
            entries.append(JournalEntry(at: at, event: event))
        }
        let nl = JournalEvent.ipChanged(ip: "185.10.10.10", country: "NL")
        let de = JournalEvent.ipChanged(ip: "91.200.12.7", country: "DE")
        let ru = JournalEvent.ipChanged(ip: "95.165.10.20", country: "RU")
        let ruBlock = JournalBlock(kind: .notAllowed, ip: "95.165.10.20", country: "RU")
        let protected = ["Claude Code (CLI)", "Claude в Safari", "Cursor"]
        let calendar = Calendar.current
        for back in (0..<7).reversed() {
            let day = calendar.date(byAdding: .day, value: -back, to: today)!
            func t(_ hours: Double) -> Date { day.addingTimeInterval(hours * 3600) }
            let open = 8.5 + Double(back % 3) * 0.5
            add(t(open), .started)
            add(t(open), .status(.checking))
            add(t(open) + 2, back % 4 == 1 ? de : nl)
            add(t(open) + 2, .status(.protected))

            // VPN drops in the afternoon on most days.
            if back != 1 {
                let drop = 13.0 + Double(back % 4) * 0.75
                let minutes = Double(3 + (back * 7) % 19)
                add(t(drop), .status(.checking))
                add(t(drop) + 2, ru)
                add(t(drop) + 2, .status(.blocked, block: ruBlock))
                add(t(drop) + 3, .frozen(targets: protected, manual: false))
                if back == 4 {
                    add(t(drop) + 300, .killed(targets: ["Claude Code (CLI)", "Claude в Safari", "Cursor"], cause: .graceExpired))
                    add(t(drop) + 420, nl)
                    add(t(drop) + 420, .status(.protected))
                } else {
                    let end = t(drop) + minutes * 60
                    if back == 2 { add(t(drop) + 120, .status(.blocked, block: JournalBlock(kind: .offline))) }
                    add(end, back % 4 == 1 ? de : nl)
                    add(end, .status(.protected))
                    add(end, .thawed(targets: protected, manual: false))
                }
            }
            if back == 3 { add(t(11), .dnsWarning(resolver: "77.88.8.8", country: "RU")) }
            if back == 0 { add(t(11.5), .servicesDisagreed(ips: ["185.10.10.10", "185.20.20.20"], countries: ["NL", "DE"])) }
            if back == 1 {
                add(t(10), .frozen(targets: ["Telegram"], manual: true))
                add(t(10.7), .thawed(targets: ["Telegram"], manual: true))
                add(t(15), .status(.paused, until: t(15.5)))
                add(t(15.5), .status(.checking))
                add(t(15.5) + 2, .status(.protected))
            }
            add(t(12), .status(.asleep))
            add(t(12.75), .status(.checking))
            add(t(12.75) + 3, .status(.protected))
            if back > 0 {
                add(t(19.5), .status(.asleep))
                add(t(23), .stopped(clean: back != 5))
            }
        }
        return entries.sorted { $0.at < $1.at }
    }

    // MARK: Updates

    private static let snapshotOffer: UpdateOffer = {
        let asset = GitHubRelease.Asset(name: "Subzero-0.6.0.zip", size: 3_200_000, digest: nil,
                                        downloadURL: URL(string: "https://github.com/Igor-bite/subzero/releases/download/v0.6.0/Subzero-0.6.0.zip")!)
        let release = GitHubRelease(
            tag: "v0.6.0",
            notes: "Обновление **прямо из приложения** и боковая панель в настройках.\n\n**Full Changelog**: https://github.com/Igor-bite/subzero/compare/v0.5.0...v0.6.0",
            pageURL: URL(string: "https://github.com/Igor-bite/subzero/releases/tag/v0.6.0")!,
            assets: [asset]
        )
        return UpdateOffer(release: release, version: AppVersion("0.6.0")!, asset: asset, sha256: nil)
    }()

    private struct NoNetwork: ReleaseFetching, UpdateDownloading, UpdateVerifying, BundleInstalling {
        func latestRelease() async throws -> GitHubRelease { throw ReleaseFeedError.invalidResponse }
        func download(_ asset: GitHubRelease.Asset, into directory: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
            throw UpdateDownloadError.http(0)
        }
        func verify(archive: URL, offer: UpdateOffer, installedApp: URL) throws -> VerifiedUpdate { throw UpdateVerifyError.appMissing }
        func recheck(_ update: VerifiedUpdate) throws { throw UpdateVerifyError.appMissing }
        func replace(installed: URL, with new: URL) throws {}
        func relaunch(_ app: URL, afterExitOf pid: Int32) throws {}
    }

    private static func makeUpdates(state: UpdateModel.State = .idle, frozen: Bool = false, pausedUntil: Date? = nil) -> UpdateModel {
        let none = NoNetwork()
        let model = UpdateModel(
            currentVersion: AppVersion("0.5.0"), appURL: URL(fileURLWithPath: "/Applications/Subzero.app"), appName: "Subzero",
            feed: none, downloader: none, verifier: none, installer: none,
            defaults: UserDefaults(suiteName: "subzero-snapshot-updates")!,
            isFrozen: { frozen },
            pausedUntil: { pausedUntil },
            location: { app, frozen in
                InstallConditions(hasTeamID: true, appPath: app.path, volumeIsReadOnly: false, folderIsWritable: true, somethingFrozen: frozen)
            },
            terminate: {}
        )
        model.debugSet(state)
        return model
    }

    /// - Parameter titled: render in a window with a transparent title bar over the content, like the settings window.
    private static func save(_ view: some View, width: CGFloat, height: CGFloat?, appearance: NSAppearance, titled: Bool = false, to url: URL) {
        let root = view
            .frame(width: width)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: root)
        host.appearance = appearance
        let size = NSSize(width: width, height: height ?? host.fittingSize.height)

        let style: NSWindow.StyleMask = titled ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView] : [.borderless]
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: style, backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = titled
        window.titleVisibility = titled ? .hidden : .visible
        window.appearance = appearance
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        host.layoutSubtreeIfNeeded()

        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}

/// App icon: the golem standing in a frozen arena.
@MainActor
enum IconRenderer {
    static func writeIconset(to dir: URL) {
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sizes: [(String, Int)] = [
            ("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64),
            ("128x128", 128), ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512),
            ("512x512", 512), ("512x512@2x", 1024),
        ]
        for (name, px) in sizes {
            try? render(pixels: px).write(to: dir.appendingPathComponent("icon_\(name).png"))
        }
        print("Iconset written to \(dir.path)")
    }

    static func render(pixels: Int) -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        let ctx = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .none
        let s = CGFloat(pixels) / 1024
        let body = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
        let squircle = NSBezierPath(roundedRect: body, xRadius: 185 * s, yRadius: 185 * s)

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
        shadow.shadowBlurRadius = 24 * s
        shadow.shadowOffset = NSSize(width: 0, height: -10 * s)
        shadow.set()
        NSColor.black.setFill()
        squircle.fill()
        NSGraphicsContext.restoreGraphicsState()

        NSGraphicsContext.saveGraphicsState()
        squircle.addClip()
        NSGradient(colors: [
            NSColor(red: 0.03, green: 0.04, blue: 0.10, alpha: 1),
            NSColor(red: 0.10, green: 0.22, blue: 0.48, alpha: 1),
            NSColor(red: 0.30, green: 0.62, blue: 0.92, alpha: 1),
        ])!.draw(in: body, angle: 90)
        // Floor.
        let floor = NSRect(x: body.minX, y: body.minY, width: body.width, height: 190 * s)
        NSColor(red: 0.10, green: 0.12, blue: 0.22, alpha: 1).setFill()
        floor.fill()
        NSColor(red: 0.62, green: 0.90, blue: 1.0, alpha: 1).setFill()
        NSRect(x: body.minX, y: floor.maxY - 12 * s, width: body.width, height: 12 * s).fill()
        // Snow.
        var seed: UInt32 = 3
        NSColor.white.withAlphaComponent(0.8).setFill()
        for _ in 0..<26 {
            seed = seed &* 1_103_515_245 &+ 12345
            let x = body.minX + CGFloat(seed % 1000) / 1000 * body.width
            seed = seed &* 1_103_515_245 &+ 12345
            let y = floor.maxY + CGFloat(seed % 1000) / 1000 * (body.maxY - floor.maxY)
            let d = (seed % 3 == 0 ? 20 : 12) * s
            NSRect(x: x.rounded(), y: y.rounded(), width: d, height: d).fill()
        }
        // Fighter.
        let sprite = Frost.sprite(.stance)
        let unit = (19 * s).rounded(.down) > 0 ? (19 * s) : 1
        let w = CGFloat(sprite.width) * unit, h = CGFloat(sprite.height) * unit
        let image = sprite.image(scale: 1)
        image.draw(in: NSRect(x: body.midX - w / 2 + 10 * s, y: floor.maxY - 70 * s, width: w, height: h),
                   from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()

        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }
}
#endif
