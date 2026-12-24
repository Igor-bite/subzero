import Darwin
import Foundation
import Observation
import SubzeroCore
import SubzeroSystem

/// Orchestrates checks and enforcement. All state lives on the main actor.
///
/// Enforcement is declarative: every tick computes the set of processes that
/// should be stopped (auto-protected while blocked, plus manual freezes) and
/// sends SIGSTOP/SIGCONT only for the difference. Safari sites get the same
/// treatment through the Safari extension: every tick publishes a `SafariCommand`
/// (with a heartbeat, so the extension freezes on its own if Subzero dies).
///
/// The engine has no UI and no user-facing text. Hosts observe its state
/// (`@Observable`) and react to `onEvent` (notifications, sounds, logs).
///
/// ```swift
/// let engine = GuardEngine()
/// engine.onEvent = { event in print(event) }
/// engine.start()
/// // ...
/// engine.shutdown()   // releases everything Subzero stopped
/// ```
@MainActor
@Observable
public final class GuardEngine {
    public enum Phase: Equatable, Sendable {
        case checking
        case protected
        case blocked(BlockReason)
        case paused(until: Date)
    }

    // MARK: Published state

    /// Current settings. Every change is saved to the store and applied right away.
    public var config: GuardConfig {
        didSet {
            guard config != oldValue else { return }
            persist()
            configChanged(from: oldValue)
        }
    }

    public private(set) var snapshot: NetworkSnapshot?
    /// The external address shown as current. The snapshot's main address, except while services disagree:
    /// then the previous one stays as long as some service still names it (no flip-flop between checks).
    public private(set) var currentIP: IPAddress?
    public private(set) var verdict: Verdict?
    public private(set) var lastCheck: Date?
    public private(set) var isChecking = false
    public private(set) var pausedUntil: Date?
    public private(set) var killDeadline: Date?
    /// Protected rules whose processes are frozen because of the IP.
    public private(set) var frozenRuleIDs: Set<UUID> = []
    public private(set) var manualFreezes: [ManualFreeze] = []
    /// Protected rules the user unfroze during the current block.
    public private(set) var overrides: Set<UUID> = []
    public private(set) var appStates: [UUID: ControlledApp.State] = [:]
    /// Processes caught per subject (the app and all its descendants), refreshed every scan.
    public private(set) var appProcesses: [UUID: [ProcessRecord]] = [:]
    /// Apps whose process list is expanded in a host's UI. Not persisted, never read by the engine.
    public var expandedApps: Set<UUID> = []
    /// Last persistence error, if any.
    public private(set) var lastError: String?
    /// Last freeze/kill/release.
    public private(set) var lastHit: EnforcementHit?
    /// Safari sites frozen by hand (ids from `SafariSite.catalog`). Persisted.
    public private(set) var manualSiteFreezes: [String] = []
    /// Protected Safari sites the user unfroze during the current block.
    public private(set) var siteOverrides: Set<String> = []
    /// Latest report of the Safari extension, fresh or not.
    public private(set) var safariReport: SafariReport?
    /// Last failure to write the Safari command, if any.
    public private(set) var safariError: String?
    /// Updated every tick so countdowns refresh.
    public private(set) var now = Date()
    /// History of statuses, IP changes, freezes and kills.
    public let journal: Journal
    /// Protected rules frozen because a connection went around the VPN (route action "block").
    public private(set) var routeFrozenRuleIDs: Set<UUID> = []

    // MARK: Routes (published by the route monitor)

    /// Connections of protected apps with their path status, per rule and pid. Empty while the monitor is off.
    public var appFlows: [UUID: [Int32: [FlowStatus]]] { routes.appFlows }
    /// Paths of the current network: references, labelled ones, ones apps use.
    public var knownPaths: [KnownPath] { routes.knownPaths }
    /// Interface key (`if:en0`, `tunnel:10.8.0.2`) to its BSD name, from every scan: also for paths no app uses now.
    public var interfaceNames: [String: String] { routes.interfaceNames }
    /// A VPN/proxy client whose paths cannot be checked from outside, if one is recognised.
    public var proxyClient: String? { routes.proxyClient }
    /// The network the monitor last saw; nil while it is off.
    public var networkKey: NetworkKey? { routes.networkKey }
    /// The content filter's link; `.unavailable` when this build has no extension.
    public var filterState: FilterLinkState { routes.filterState }
    /// Names each protected app connected to (per `AppRule.id`), kept until the user clears them.
    /// Filled while the monitor is on; there even while it is off.
    public var domainHistory: DomainHistory { routes.domains.history }
    /// What reading the domain history file gave; nil while it is read (and in memory-only setups).
    /// Unless it is writable (`DomainHistoryLoad.writable`), this run keeps the history in memory only.
    public var domainHistoryStatus: DomainHistoryLoad.Status? { routes.domains.status }
    /// The domain (or address) `domainHistory` keeps a reported leak under now; nil when it has no such row.
    public func historyDomain(of connection: LeakedConnection) -> String? { routes.domains.domain(of: connection) }

    /// Called on the main actor for every `GuardEvent`.
    @ObservationIgnored
    public var onEvent: (@MainActor (GuardEvent) -> Void)?

    /// Text for a block reason, shown on frozen Safari tabs. Set by the host
    /// (the engine has no user-facing text); without it tabs show a generic text.
    @ObservationIgnored
    public var describeBlock: (@MainActor (BlockReason) -> String)?

    /// How often the Safari command is rewritten even when nothing changed.
    /// The extension treats a command older than 15 s as "Subzero is gone".
    public static let safariHeartbeat: TimeInterval = 3
    /// A report older than this means the extension is silent (it reports every ≤ 5 s).
    public static let safariReportFreshness: TimeInterval = 12

    // MARK: Private state

    @ObservationIgnored private let store: ConfigStore
    @ObservationIgnored private let defaults: UserDefaults?
    private static let manualKey = "manualFreezes"
    private static let manualSitesKey = "manualSiteFreezes"
    private static let filterRemovedKey = "filterRemovedByUser"

    /// The user removed the extension («Удалить расширение»): a launch does not install it again,
    /// only «Включить расширение» or turning the route monitor on does. Kept in `defaults`.
    public private(set) var filterRemovedByUser: Bool {
        get { filterRemovedValue }
        set {
            filterRemovedValue = newValue
            defaults?.set(newValue, forKey: Self.filterRemovedKey)
        }
    }
    @ObservationIgnored private var filterRemovedValue = false
    @ObservationIgnored private let safari: (any SafariLinking)?
    @ObservationIgnored private var lastSafariCommand: SafariCommand?
    @ObservationIgnored private var lastSafariPublish = Date.distantPast
    /// Last "close all tabs" order per site, seconds since 1970.
    @ObservationIgnored private var siteCloseAt: [String: Double] = [:]
    @ObservationIgnored private let probe: any NetworkProbing
    @ObservationIgnored private let processes: any ProcessControlling
    @ObservationIgnored private let observesSystem: Bool
    @ObservationIgnored private var enforcer = Enforcer()
    @ObservationIgnored private var frozenPIDs: Set<Int32> = []
    @ObservationIgnored private var lastScan = Date.distantPast
    private var networkChangePending = true   // fail closed until the first check
    private var sleeping = false
    @ObservationIgnored private var announcedBlock = false
    @ObservationIgnored private var notifiedDNSResolver: IPAddress?
    /// Sets of addresses already warned about on this network (cleared on a network change and on wake).
    @ObservationIgnored private var warnedDisagreements: [Set<IPAddress>] = []
    @ObservationIgnored private var activeChecks = 0
    @ObservationIgnored private var started = false
    /// Last status written to the journal.
    @ObservationIgnored private var journalStatus: JournalEvent?
    /// Last external IP written to the journal during this run.
    @ObservationIgnored private var journalIP: IPAddress?
    /// Apps and sites the journal considers frozen right now.
    @ObservationIgnored private var journalFrozen: Set<String> = []
    /// Those of them held only by a route freeze (not the IP, not the user's hand).
    @ObservationIgnored private var journalRouteFrozen: Set<String> = []
    /// Targets killed recently: their disappearance is not a separate journal entry.
    @ObservationIgnored private var journalKilled: [String: Date] = [:]

    @ObservationIgnored private var loopTask: Task<Void, Never>?
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var networkMonitor: NetworkChangeMonitor?
    @ObservationIgnored private var sleepMonitor: SleepWakeMonitor?
    @ObservationIgnored let routes: RouteMonitor
    /// Route-frozen rules the user unfroze: they run until the network changes.
    public private(set) var routeOverrides: Set<UUID> = []

    /// - Parameters:
    ///   - store: where the config is loaded from and saved to.
    ///   - defaults: where manual freezes are kept across restarts; `nil` keeps them in memory only.
    ///   - probe: source of network observations.
    ///   - processes: process listing and signals.
    ///   - safari: link to the Safari extension; `nil` leaves Safari alone.
    ///   - journal: where the history is kept; `nil` keeps it in memory only.
    ///   - observesSystem: react to network changes and sleep/wake. Turn off in tests.
    ///   - routes: what the route monitor scans, probes and asks.
    public init(
        store: ConfigStore = .standard,
        defaults: UserDefaults? = .standard,
        probe: any NetworkProbing = IPProbe(),
        processes: any ProcessControlling = SystemProcessController(),
        safari: (any SafariLinking)? = SafariChannel(),
        journal: JournalStore? = JournalStore(),
        observesSystem: Bool = true,
        routes: RouteDependencies = .system
    ) {
        self.store = store
        self.routes = RouteMonitor(dependencies: routes)
        self.journal = Journal(store: journal)
        self.defaults = defaults
        self.probe = probe
        self.processes = processes
        self.safari = safari
        self.observesSystem = observesSystem
        self.config = store.load()
        if let data = defaults?.data(forKey: Self.manualKey), let saved = try? JSONDecoder().decode([ManualFreeze].self, from: data) {
            manualFreezes = saved
        }
        filterRemovedValue = defaults?.bool(forKey: Self.filterRemovedKey) ?? false
        if let saved = defaults?.stringArray(forKey: Self.manualSitesKey) {
            manualSiteFreezes = saved.filter { SafariSite.site(id: $0) != nil }
        }
        self.routes.inputs = { [weak self] in self?.routeInputs }
        self.routes.onOutcome = { [weak self] in self?.applyRouteOutcome($0) }
        self.routes.onNetworkChange = { [weak self] in self?.releaseRouteFreezes() }
        self.routes.domains.onSaveError = { [weak self] in self?.lastError = $0.localizedDescription }
    }

    // MARK: Lifecycle

    /// Starts checking and enforcing. Idempotent.
    public func start() {
        guard !started else { return }
        started = true
        journal.open(now: Date(), keepDays: config.journalDays)
        journalStatus = nil
        journalIP = nil
        journalFrozen = []
        journalRouteFrozen = []

        if observesSystem {
            let monitor = NetworkChangeMonitor { [weak self] _ in
                Task { @MainActor in self?.networkChanged() }
            }
            monitor.start()
            networkMonitor = monitor

            let sleep = SleepWakeMonitor { [weak self] event in
                switch event {
                case .willSleep: self?.willSleep()
                case .didWake: self?.didWake()
                }
            }
            sleep.start()
            sleepMonitor = sleep
        }

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer

        // Removed by the user: left alone, or every launch (an update's relaunch too) would install it again.
        if config.routeMonitor, !filterRemovedByUser { routes.enableFilter(explicit: false) }
        tick()
        requestCheck()
    }

    /// Unfreezes everything we stopped (manual freezes come back on next start). Call on quit.
    public func shutdown() {
        guard started else { return }
        // The filter passes everything from now on; the last minute's drops are written first.
        routes.finishFilter()
        routes.domains.finish()
        let targets = currentTargets().keys
        started = false
        loopTask?.cancel()
        ticker?.invalidate()
        networkMonitor?.stop()
        sleepMonitor?.stop()

        processes.send(SIGCONT, to: Set(targets).union(frozenPIDs))
        frozenPIDs.removeAll()
        frozenRuleIDs.removeAll()
        routes.stop()
        routeFrozenRuleIDs.removeAll()
        routeOverrides.removeAll()
        // Normal quit: Safari releases every tab (a crash leaves the heartbeat to go stale).
        try? safari?.publish(makeSafariCommand(active: false))
        if !journalFrozen.isEmpty {
            let route = journalFrozen.intersection(journalRouteFrozen)
            let other = journalFrozen.subtracting(route)
            if !other.isEmpty { journal.record(.thawed(targets: other.sorted(), manual: false)) }
            if !route.isEmpty { journal.record(.thawed(targets: route.sorted(), manual: false, reason: .route)) }
            journalFrozen = []
            journalRouteFrozen = []
        }
        journal.close(now: Date())
    }

    // MARK: Derived state

    public var phase: Phase {
        if let until = pausedUntil, until > now { return .paused(until: until) }
        if networkChangePending || sleeping { return .checking }
        switch verdict {
        case .none: return .checking
        case .allowed: return .protected
        case .blocked(let reason): return .blocked(reason)
        }
    }

    public var enabledRules: [AppRule] { config.apps.filter(\.enabled) }

    public var frozenAppNames: [String] {
        config.apps.filter { frozenRuleIDs.contains($0.id) }.map(\.name)
    }

    /// Safari sites with tabs frozen because of the IP ("Claude в Safari").
    public var frozenSiteNames: [String] {
        controlledSites.filter { $0.mode == .freeze && !$0.isManuallyFrozen && $0.tabCount > 0 }.map(\.label)
    }

    /// Something stands frozen because of the IP: apps or Safari tabs.
    public var hasFrozenTargets: Bool {
        !frozenRuleIDs.isEmpty || !frozenSiteNames.isEmpty
    }

    /// Quitting now would release something Subzero really holds: a frozen app, or open Safari tabs of a site that is
    /// frozen or cut off while the IP is checked. `shutdown()` lets all of it go, so a restart (an update) must wait
    /// until this is false. A blocked IP alone does not count: with nothing running there is nothing to release.
    public var quitReleasesProtection: Bool {
        frozenAppCount > 0 || !frozenPIDs.isEmpty || controlledSites.contains { $0.mode != .run && $0.tabCount > 0 }
    }

    /// How many apps and Safari sites stand frozen right now (any reason).
    public var frozenAppCount: Int {
        appStates.values.filter { $0 == .frozen }.count + controlledSites.filter { $0.state == .frozen }.count
    }

    /// DNS leak with the action the settings assign to it (default or per-country rule).
    public var dnsFinding: DNSFinding? {
        guard let snapshot else { return nil }
        return SubzeroCore.dnsFinding(in: snapshot, rules: config.allowRules, settings: config.policySettings)
    }

    /// DNS leak shown as a warning only (apps keep running).
    public var dnsWarning: DNSLeak? {
        guard let finding = dnsFinding, finding.action == .warn else { return nil }
        return finding.leak
    }

    /// Services named different addresses, all allowed: shown as a warning only (apps keep running).
    public var ipWarning: IPDisagreement? {
        guard let snapshot else { return nil }
        return allowedDisagreement(in: snapshot, rules: config.allowRules, settings: config.policySettings)
    }

    /// The current block is a DNS leak whose rule says "kill right away".
    public var killsImmediately: Bool {
        guard case .blocked(.dnsLeak) = phase else { return false }
        return dnsFinding?.action == .kill
    }

    /// Country of the current external IP, if known.
    public var currentCountry: String? {
        guard let snapshot, let ip = currentIP else { return nil }
        return snapshot.countries[ip]
    }

    public var controlledApps: [ControlledApp] {
        let rules = enabledRules
        let ruleKinds = Set(rules.map(\.kind))
        let manualKinds = Set(manualFreezes.map(\.kind))
        var result = rules.map { rule in
            ControlledApp(
                id: rule.id, name: rule.name, kind: rule.kind, isProtected: true,
                state: appStates[rule.id] ?? .notRunning,
                isManuallyFrozen: manualKinds.contains(rule.kind),
                isOverridden: overrides.contains(rule.id) || routeOverrides.contains(rule.id),
                isRouteFrozen: routeFrozenRuleIDs.contains(rule.id) && !routeOverrides.contains(rule.id),
                isRouteOverridden: routeOverrides.contains(rule.id)
            )
        }
        for entry in manualFreezes where !ruleKinds.contains(entry.kind) {
            result.append(ControlledApp(
                id: entry.id, name: entry.name, kind: entry.kind, isProtected: false,
                state: appStates[entry.id] ?? .notRunning,
                isManuallyFrozen: true, isOverridden: false
            ))
        }
        return result
    }

    // MARK: Safari

    /// Report of the Safari extension if it is recent enough to trust.
    private var freshSafariReport: SafariReport? {
        guard let report = safariReport, now.timeIntervalSince1970 - report.at < Self.safariReportFreshness else { return nil }
        return report
    }

    public var safariLink: SafariLink {
        guard let report = safariReport else { return .silent }
        if let fresh = freshSafariReport { return .connected(fresh) }
        return .lost(since: Date(timeIntervalSince1970: report.at))
    }

    /// Protected sites plus sites frozen by hand, in catalog order.
    public var controlledSites: [ControlledSite] {
        let report = freshSafariReport
        return SafariSite.catalog.compactMap { site in
            let protected = config.safariSites.contains(site.id)
            let manual = manualSiteFreezes.contains(site.id)
            guard protected || manual else { return nil }
            let tabs = report?.site(site.id)
            return ControlledSite(
                id: site.id, name: site.name, domains: site.domains,
                isProtected: protected, isManuallyFrozen: manual,
                isOverridden: siteOverrides.contains(site.id),
                mode: siteOrder(site.id).mode,
                openTabs: tabs?.open ?? 0, frozenTabs: tabs?.frozen ?? 0,
                hasAccess: report.map { _ in tabs?.access ?? false }
            )
        }
    }

    /// Hand freezes unload tabs. A confirmed block unloads them too; while the IP is
    /// only being re-checked the network is cut but tabs stay (no reload on every
    /// network change).
    private func siteOrder(_ id: String) -> (mode: SafariMode, why: SafariWhy?) {
        if manualSiteFreezes.contains(id) { return (.freeze, .manual) }
        guard config.safariSites.contains(id), !siteOverrides.contains(id), shouldBlock else { return (.run, nil) }
        if case .blocked = phase { return (.freeze, .network) }
        return (.hold, .network)
    }

    private var shouldBlock: Bool {
        if let until = pausedUntil, until > now { return false }
        if networkChangePending || sleeping { return true }
        guard let verdict else { return true }
        return !verdict.isAllowed
    }

    // MARK: User actions: protection

    /// Restarts the check loop with an immediate check.
    public func requestCheck() {
        loopTask?.cancel()
        loopTask = Task { [weak self] in
            await self?.runLoop()
        }
    }

    /// Runs one check now and applies its verdict. Does not touch the background loop.
    public func checkNow() async {
        await performCheck()
    }

    /// Stops enforcing for `duration` seconds, or until `endPause()` when `nil`.
    public func pause(for duration: TimeInterval?) {
        pause(until: duration.map { Date().addingTimeInterval($0) } ?? .distantFuture)
    }

    /// Pauses protection until `date` (`.distantFuture`: until resumed). Works before `start()` too:
    /// a pause restored after an update restart then skips even the fail-closed freeze on start.
    public func pause(until date: Date) {
        pausedUntil = date
        releaseRouteFreezes()
        tick()
    }

    public func endPause() {
        pausedUntil = nil
        networkChangePending = true
        tick()
        requestCheck()
    }

    public func allowIP(_ ip: IPAddress) {
        let text = ip.description
        guard !config.allowedNetworks.contains(text) else { return }
        config.allowedNetworks.append(text)
    }

    public func allowCountry(_ code: String) {
        let upper = code.uppercased()
        guard !config.allowedCountries.contains(upper) else { return }
        config.allowedCountries.append(upper)
    }

    // MARK: User actions: manual control

    /// Freeze now and keep frozen until unfrozen by hand, whatever the IP.
    public func freezeManually(kind: AppRuleKind, name: String) {
        markFrozenByHand(kind: kind, name: name)
        saveManualFreezes()
        reconcile(force: true)
        lastHit = EnforcementHit(names: [name], kinds: [kind], at: Date(), kind: .freeze)
        recordTargets(byUser: true)
    }

    /// «Заморозить всё»: every running app of the list, frozen by hand at once (one pass, one journal entry).
    public func freezeAllManually() {
        let running = controlledApps.filter { $0.state == .running }
        guard !running.isEmpty else { return }
        for app in running {
            markFrozenByHand(kind: app.kind, name: app.name)
        }
        saveManualFreezes()
        reconcile(force: true)
        lastHit = EnforcementHit(names: running.map(\.name), kinds: running.map(\.kind), at: Date(), kind: .freeze)
        recordTargets(byUser: true)
    }

    /// Kept frozen until unfrozen by hand: drops an «unfreeze anyway» of its rule. Not saved yet.
    private func markFrozenByHand(kind: AppRuleKind, name: String) {
        if let rule = enabledRules.first(where: { $0.kind == kind }) {
            overrides.remove(rule.id)
            routeOverrides.remove(rule.id)
        }
        if !manualFreezes.contains(where: { $0.kind == kind }) {
            manualFreezes.append(ManualFreeze(id: UUID(), name: name, kind: kind))
        }
    }

    public func freeze(_ app: ControlledApp) {
        freezeManually(kind: app.kind, name: app.name)
    }

    /// Unfreeze now. A protected app unfrozen during a block runs until the block ends.
    public func unfreeze(_ app: ControlledApp) {
        release(app)
        saveManualFreezes()
        reconcile(force: true)
        if app.state == .frozen {
            lastHit = EnforcementHit(names: [app.name], kinds: [app.kind], at: Date(), kind: .thaw)
        }
        recordTargets(byUser: true)
    }

    /// «Разморозить всё»: every frozen app of the list, unfrozen at once (one pass, one journal entry),
    /// each as by `unfreeze(_:)`.
    public func unfreezeAll() {
        let frozen = controlledApps.filter { $0.state == .frozen }
        guard !frozen.isEmpty else { return }
        for app in frozen {
            release(app)
        }
        saveManualFreezes()
        reconcile(force: true)
        lastHit = EnforcementHit(names: frozen.map(\.name), kinds: frozen.map(\.kind), at: Date(), kind: .thaw)
        recordTargets(byUser: true)
    }

    /// Lets the app run: drops its manual freeze; a protected app blocked by the IP or frozen because of
    /// a route runs until the block ends or the network changes. Not saved yet.
    private func release(_ app: ControlledApp) {
        manualFreezes.removeAll { $0.kind == app.kind }
        if app.isProtected && shouldBlock {
            overrides.insert(app.id)
        }
        // Frozen because of a route: runs until the network changes.
        if routeFrozenRuleIDs.contains(app.id) {
            routeFrozenRuleIDs.remove(app.id)
            routeOverrides.insert(app.id)
        }
    }

    /// SIGKILL every process of the app right now.
    public func forceKill(_ app: ControlledApp) {
        manualFreezes.removeAll { $0.kind == app.kind }
        saveManualFreezes()
        let records = processes.snapshot(includeInterpreterArguments: app.kind.needsArguments)
        let victims = ProcessMatcher.targets(processes: records, rules: [(app.id, app.kind)], excludingPIDs: [getpid()])
        processes.send(SIGKILL, to: Set(victims.keys))
        frozenPIDs.subtract(victims.keys)
        reconcile(force: true)
        lastHit = EnforcementHit(names: [app.name], kinds: [app.kind], at: Date(), kind: .shatter)
        if started, !victims.isEmpty {
            noteKilled([app.name])
            journal.record(.killed(targets: [app.name], cause: .manual))
        }
        recordTargets(byUser: true)
    }

    // MARK: User actions: Safari

    /// Freeze the site's tabs now and keep them frozen until unfrozen by hand, whatever the IP.
    public func freezeSite(_ id: String) {
        guard SafariSite.site(id: id) != nil else { return }
        siteOverrides.remove(id)
        if !manualSiteFreezes.contains(id) {
            manualSiteFreezes.append(id)
            saveManualSiteFreezes()
        }
        syncSafari(force: true)
        recordTargets(byUser: true)
    }

    /// Unfreeze now. A protected site unfrozen during a block runs until the block ends.
    public func unfreezeSite(_ site: ControlledSite) {
        manualSiteFreezes.removeAll { $0 == site.id }
        saveManualSiteFreezes()
        if site.isProtected && shouldBlock {
            siteOverrides.insert(site.id)
        }
        syncSafari(force: true)
        recordTargets(byUser: true)
    }

    /// Close every Safari tab of the site right now.
    public func closeSite(_ site: ControlledSite) {
        manualSiteFreezes.removeAll { $0 == site.id }
        saveManualSiteFreezes()
        siteCloseAt[site.id] = Date().timeIntervalSince1970
        syncSafari(force: true)
        if started, site.tabCount > 0 {
            noteKilled([site.label])
            journal.record(.killed(targets: [site.label], cause: .manual))
        }
        recordTargets(byUser: true)
    }

    // MARK: User actions: routes

    /// Labels a path of the current network (`nil` removes the label). Apps frozen because of a route
    /// that no longer have a connection around the VPN run again.
    public func label(_ key: PathKey, as label: PathLabel?) {
        do {
            try routes.setLabel(key, label)
        } catch {
            lastError = error.localizedDescription
        }
        routes.evaluate()
        releaseResolvedRouteFreezes()
    }

    public func forgetLabelsOfCurrentNetwork() {
        do {
            try routes.forgetLabels()
        } catch {
            lastError = error.localizedDescription
        }
        routes.evaluate()
        releaseResolvedRouteFreezes()
    }

    /// Lets a destination bypass the tunnel: for one app, or for all of them when `app` is nil.
    public func allowDestination(_ entry: RouteAllowEntry, for app: UUID?) {
        if let app {
            guard let index = config.apps.firstIndex(where: { $0.id == app }),
                  !config.apps[index].routeAllowed.contains(entry) else { return }
            config.apps[index].routeAllowed.append(entry)
        } else {
            guard !config.routeAllowed.contains(entry) else { return }
            config.routeAllowed.append(entry)
        }
        // The config change re-judges the connections and thaws apps that no longer leak.
    }

    /// Sets the user's rule for `process` and `destination` (one per pair), or removes it when `action` is nil.
    public func setProcessRule(process: String, destination: RouteAllowEntry, action: RouteLeakAction?) {
        let pair = ProcessRouteRule(process: process, destination: destination, action: action ?? .off)
        if let index = config.routeProcessRules.firstIndex(where: { $0.samePair(pair) }) {
            if let action { config.routeProcessRules[index].action = action } else { config.routeProcessRules.remove(at: index) }
        } else if action != nil {
            config.routeProcessRules.append(pair)
        }
        // The config change re-judges the connections and thaws apps that no longer leak.
    }

    /// Some domain of app `id` went around the VPN and not all of that is allowed now (the «⚠️» mark).
    public func domainsWentAround(_ id: UUID) -> Bool {
        domainHistory.apps[id]?.wentAround(beyond: config.aroundAllowance(app: id)) == true
    }

    /// Forgets the domains of one app, or of all of them when `app` is nil. Saved right away.
    public func clearDomainHistory(app: UUID?) {
        routes.clearDomainHistory(app: app)
    }

    // MARK: User actions: filter

    /// Turns the content filter on (again), e.g. after the user allowed it in System Settings.
    /// Only while the route monitor is on: the filter has nothing to go by otherwise.
    public func enableFilter() {
        guard config.routeMonitor else { return }
        filterRemovedByUser = false
        routes.enableFilter(explicit: true)
    }

    /// Turns the content filter off; the monitor goes on with libproc.
    public func disableFilter() {
        routes.disableFilter()
    }

    /// Removes the filter configuration and the extension, for good: the next launch leaves it removed.
    public func uninstallFilter() async {
        filterRemovedByUser = true
        await routes.uninstallFilter()
    }

    // MARK: Routes

    private var routeInputs: RouteMonitor.Inputs? {
        guard started else { return nil }
        return RouteMonitor.Inputs(
            config: config,
            referenceAllowed: verdict?.isAllowed == true && !networkChangePending && !sleeping,
            paused: pausedUntil.map { $0 > Date() } ?? false
        )
    }

    /// Journal and notify what the monitor found, then freeze or kill the offending apps.
    private func applyRouteOutcome(_ outcome: RouteMonitor.Outcome) {
        guard started else { return }
        for report in outcome.reports {
            switch report {
            case .leak(let app, let host, let remote, let path, let action, let connection):
                journal.record(.routeLeak(target: app, host: host, remote: remote, path: path, action: action))
                emit(.routeLeak(app: app, host: host, remote: remote, action: action, connection: connection))
            case .otherPath(let app, let path, let key):
                journal.record(.routeUnknown(target: app, path: path))
                emit(.routeUnknownPath(app: app, path: path, key: key))
            case .proxyClient(let name):
                journal.record(.proxyClient(name: name))
                emit(.proxyClient(name: name))
            case .referenceSplit(let paths):
                journal.record(.referenceSplit(paths: paths))
            }
        }
        for dropped in outcome.dropped {
            journal.record(.routeDropped(target: dropped.target, host: dropped.host, count: dropped.count))
        }
        if !outcome.kill.isEmpty { killForRoute(outcome.kill) }

        let freeze = outcome.freeze.subtracting(routeOverrides).subtracting(routeFrozenRuleIDs)
        if !freeze.isEmpty {
            routeFrozenRuleIDs.formUnion(freeze)
            let hit = config.apps.filter { freeze.contains($0.id) }
            lastHit = EnforcementHit(names: hit.map(\.name), kinds: hit.map(\.kind), at: Date(), kind: .freeze)
            reconcile(force: true)
            recordTargets()
        }
        // The reference was rebuilt or the IP is allowed again: edits made meanwhile take effect now.
        if outcome.resolve {
            releaseResolvedRouteFreezes()
        } else if !outcome.released.isEmpty {
            // Frozen only for connections the filter dropped, which are gone or no longer leak.
            releaseResolvedRouteFreezes(only: outcome.released)
        }
    }

    /// SIGKILL every process of the rules right now. Apps frozen by hand stay frozen.
    private func killForRoute(_ ids: Set<UUID>) {
        let manualIDs = manualSubjectIDs
        let victims = scan().targets.filter { ids.contains($0.value) && !manualIDs.contains($0.value) }
        guard !victims.isEmpty else { return }
        processes.send(SIGKILL, to: Set(victims.keys))
        frozenPIDs.subtract(victims.keys)
        let killedIDs = Set(victims.values)
        let killed = config.apps.filter { killedIDs.contains($0.id) }
        let names = killed.map(\.name)
        lastHit = EnforcementHit(names: names, kinds: killed.map(\.kind), at: Date(), kind: .shatter)
        noteKilled(names)
        journal.record(.killed(targets: names, cause: .routeLeak))
        emit(.killed(apps: names, cause: .routeLeak))
        reconcile(force: true)
    }

    /// Network changed, action no longer "block", pause, monitor off:
    /// apps frozen because of a route run again, and hand-unfreezes of them are forgotten.
    private func releaseRouteFreezes() {
        let released = routeFrozenRuleIDs
        guard !released.isEmpty || !routeOverrides.isEmpty else { return }
        routeFrozenRuleIDs = []
        routeOverrides = []
        if !released.isEmpty, !shouldBlock {
            let apps = config.apps.filter { released.contains($0.id) }
            lastHit = EnforcementHit(names: apps.map(\.name), kinds: apps.map(\.kind), at: Date(), kind: .thaw)
        }
        reconcile(force: true)
        recordTargets()
    }

    /// After a label or allow-list change, or a rebuilt reference: only apps without any connection around
    /// the VPN run again; the others stay frozen without a blink, and hand-unfreezes are kept.
    /// Nothing is released while the judgement cannot be trusted (IP not allowed, network change pending,
    /// reference stale or being rebuilt): no connection is "around the VPN" then, which proves nothing.
    /// The monitor asks again (`Outcome.resolve`) once it can judge.
    /// - Parameter only: release none but these rules.
    private func releaseResolvedRouteFreezes(only: Set<UUID>? = nil) {
        guard routeInputs?.referenceAllowed == true, routes.referenceReady else { return }
        var resolved = routeFrozenRuleIDs.subtracting(routes.leakingRules)
        if let only { resolved.formIntersection(only) }
        guard !resolved.isEmpty else { return }
        routeFrozenRuleIDs.subtract(resolved)
        if !shouldBlock {
            let apps = config.apps.filter { resolved.contains($0.id) }
            lastHit = EnforcementHit(names: apps.map(\.name), kinds: apps.map(\.kind), at: Date(), kind: .thaw)
        }
        reconcile(force: true)
        recordTargets()
    }

    /// Tests: scans routes now, regardless of the cadence, and waits until the scan is applied.
    func scanRoutesNow() async {
        await routes.waitForScan()
        routes.resetCadence()
        reconcile(force: true)
        await routes.waitForScan()
    }

    /// Tests: waits until the domain history file is read and the writes queued so far are done.
    func settleDomainHistory() async {
        await routes.domains.settle()
    }

    /// Tests: waits until the route monitor has no background work left.
    func settleRoutes() async {
        await routes.settle()
    }

    // MARK: Check loop

    private func runLoop() async {
        while !Task.isCancelled {
            await performCheck()
            if Task.isCancelled { return }
            let allowed = verdict?.isAllowed == true && !networkChangePending
            let interval = allowed ? max(5, config.checkInterval) : 5
            try? await Task.sleep(for: .seconds(interval))
        }
    }

    private func performCheck() async {
        activeChecks += 1
        isChecking = true
        defer {
            activeChecks -= 1
            isChecking = activeChecks > 0
        }

        let snap = await probe.snapshot(includeIPv6: config.checkIPv6, includeDNS: config.policySettings.needsDNS)
        guard !Task.isCancelled else { return }

        snapshot = snap
        lastCheck = Date()
        networkChangePending = false
        updateCurrentIP(snap)
        if started, let ip = currentIP, ip != journalIP {
            journalIP = ip
            journal.record(.ipChanged(ip: ip.description, country: snap.countries[ip]))
        }
        verdict = evaluate(snap, rules: config.allowRules, settings: config.policySettings)
        reportDNSWarningIfNeeded()
        reportIPWarningIfNeeded()
        routes.checkCompleted()
        tick()
    }

    private func reportDNSWarningIfNeeded() {
        guard let leak = dnsWarning else {
            notifiedDNSResolver = nil
            return
        }
        guard notifiedDNSResolver != leak.resolver else { return }
        notifiedDNSResolver = leak.resolver
        if started {
            journal.record(.dnsWarning(resolver: leak.resolver.description, country: leak.country))
        }
        emit(.dnsWarning(leak))
    }

    private func updateCurrentIP(_ snap: NetworkSnapshot) {
        let disagree = if case .disagreement = snap.ipv4 { true } else if case .disagreement = snap.ipv6 { true } else { false }
        if disagree, let current = currentIP, (snap.ipv4.addresses + snap.ipv6.addresses).contains(current) { return }
        if currentIP != snap.primaryIP { currentIP = snap.primaryIP }
    }

    /// Once per set of addresses on this network: a set inside one already shown is not news,
    /// and the memory outlives a moment of agreement (a floating exit pool would warn on every swing).
    private func reportIPWarningIfNeeded() {
        guard let warning = ipWarning else { return }
        let set = Set(warning.addresses)
        guard !warnedDisagreements.contains(where: { set.isSubset(of: $0) }) else { return }
        warnedDisagreements.append(set)
        if started {
            journal.record(.servicesDisagreed(
                ips: warning.addresses.map(\.description), countries: warning.addresses.map { warning.countries[$0] }
            ))
        }
        emit(.servicesDisagreeAllowed(warning))
    }

    private func emit(_ event: GuardEvent) {
        onEvent?(event)
    }

    // MARK: Events

    /// Tests: what a network change notification does.
    func simulateNetworkChange() { networkChanged() }

    /// Tests: what waking from sleep does.
    func simulateWake() { didWake() }

    private func networkChanged() {
        guard started else { return }
        warnedDisagreements = []
        routes.networkMayHaveChanged()
        if config.freezeOnNetworkChange {
            networkChangePending = true
            tick()
        }
        requestCheck()
    }

    private func willSleep() {
        sleeping = true
        tick()
    }

    private func didWake() {
        sleeping = false
        warnedDisagreements = []
        networkChangePending = true
        routes.networkMayHaveChanged()
        tick()
        requestCheck()
    }

    private func configChanged(from old: GuardConfig) {
        // Re-judge the last observation right away (e.g. "allow this country").
        if let snapshot {
            verdict = evaluate(snapshot, rules: config.allowRules, settings: config.policySettings)
        }
        let enabledIDs = Set(enabledRules.map(\.id))
        overrides.formIntersection(enabledIDs)
        routeOverrides.formIntersection(enabledIDs)
        if !routeFrozenRuleIDs.isSubset(of: enabledIDs) { routeFrozenRuleIDs.formIntersection(enabledIDs) }
        siteOverrides.formIntersection(config.safariSites)
        guard started else { return }
        if old.journalDays != config.journalDays {
            journal.prune(now: Date(), keepDays: config.journalDays)
        }
        if old.checkIPv6 != config.checkIPv6 || old.checkInterval != config.checkInterval
            || old.minAgree != config.minAgree || old.policySettings.needsDNS != config.policySettings.needsDNS {
            requestCheck()
        }
        if !config.routeMonitor {
            if old.routeMonitor {
                routes.disableFilter()
                routes.stop()
            }
            releaseRouteFreezes()
        } else {
            if !old.routeMonitor {
                filterRemovedByUser = false
                routes.enableFilter(explicit: true)
            }
            if old.routeProbeDepth != config.routeProbeDepth { routes.depthChanged() }
        }
        // Nothing freezes for a route any more: neither the common action nor a process rule.
        if config.routeLeakAction != .block, !config.routeProcessRules.contains(where: { $0.action == .block }) {
            releaseRouteFreezes()
        }
        tick()
        reconcile(force: true)
        // Builds the reference when the monitor was just turned on (or the depth changed), then re-judges.
        routes.checkCompleted()
        routes.evaluate()
        // An allow-list edit, from `allowDestination` or straight in the config, thaws apps that no longer leak.
        if old.routeAllowed != config.routeAllowed || old.apps.map(\.routeAllowed) != config.apps.map(\.routeAllowed)
            || old.routeProcessRules != config.routeProcessRules {
            releaseResolvedRouteFreezes()
        }
    }

    private func persist() {
        do {
            try store.save(config)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func saveManualSiteFreezes() {
        defaults?.set(manualSiteFreezes, forKey: Self.manualSitesKey)
    }

    private func saveManualFreezes() {
        guard let defaults else { return }
        if let data = try? JSONEncoder().encode(manualFreezes) {
            defaults.set(data, forKey: Self.manualKey)
        }
    }

    // MARK: Enforcement

    /// Everything we may act on: enabled rules plus manual freezes not covered by a rule.
    private var subjects: [(id: UUID, kind: AppRuleKind)] {
        let rules = enabledRules
        let ruleKinds = Set(rules.map(\.kind))
        return rules.map { ($0.id, $0.kind) }
            + manualFreezes.filter { !ruleKinds.contains($0.kind) }.map { ($0.id, $0.kind) }
    }

    /// Subject ids that are frozen by hand (the rule's id when a rule covers the same app).
    private var manualSubjectIDs: Set<UUID> {
        let ruleByKind = Dictionary(enabledRules.map { ($0.kind, $0.id) }, uniquingKeysWith: { first, _ in first })
        return Set(manualFreezes.map { ruleByKind[$0.kind] ?? $0.id })
    }

    private func currentTargets() -> [Int32: UUID] {
        scan().targets
    }

    private func scan() -> (targets: [Int32: UUID], processes: [ProcessRecord]) {
        let subjects = subjects
        guard !subjects.isEmpty else { return ([:], []) }
        let records = processes.snapshot(includeInterpreterArguments: subjects.contains { $0.kind.needsArguments })
        return (ProcessMatcher.targets(processes: records, rules: subjects, excludingPIDs: [getpid()]), records)
    }

    private func tick() {
        guard started else { return }
        now = Date()
        if let until = pausedUntil, until <= now {
            pausedUntil = nil
            networkChangePending = true
            emit(.pauseEnded)
            requestCheck()
        }

        let grace: TimeInterval? = killsImmediately ? 0 : (config.killAfterGrace ? config.grace : nil)
        let blocked = shouldBlock
        let action = enforcer.step(blocked: blocked, now: now, grace: grace)
        let deadline = blocked ? enforcer.deadline(grace: grace) : nil
        if killDeadline != deadline { killDeadline = deadline }
        if action == .resume, !overrides.isEmpty { overrides.removeAll() }
        if action == .resume, !siteOverrides.isEmpty { siteOverrides.removeAll() }

        reconcile(action: action, force: false)
        syncSafari(force: action != .none)

        if action == .resume, announcedBlock {
            announcedBlock = false
            let ip: IPAddress? = if case .allowed(let ip) = verdict { currentIP ?? ip } else { nil }
            emit(.resumed(ip: ip, country: ip.flatMap { snapshot?.countries[$0] }))
        }
        announceIfNeeded()
        recordStatus()
        recordTargets()
        journal.heartbeat(now: now, keepDays: config.journalDays)
        routes.heartbeat()
    }

    private func reconcile(action: EnforcementAction = .none, force: Bool) {
        guard started else { return }
        let blocked = shouldBlock
        let busy = blocked || !manualFreezes.isEmpty || !frozenPIDs.isEmpty || action != .none
        // Scan every second while enforcing, every 2 s otherwise (for the status list).
        guard force || busy || Date().timeIntervalSince(lastScan) >= 1.9 else { return }
        lastScan = Date()

        let scanned = scan()
        var targets = scanned.targets
        let records = scanned.processes
        let autoIDs = Set(enabledRules.map(\.id)).subtracting(overrides)
        let manualIDs = manualSubjectIDs
        let routeIDs = routeFrozenRuleIDs.subtracting(routeOverrides)

        if action == .kill {
            // Kill what is frozen because of the IP; hand-frozen apps stay frozen.
            let victims = targets.filter { autoIDs.contains($0.value) && !manualIDs.contains($0.value) }
            var killedNames: [String] = []
            if !victims.isEmpty {
                processes.send(SIGKILL, to: Set(victims.keys))
                frozenPIDs.subtract(victims.keys)
                targets = targets.filter { victims[$0.key] == nil }
                let ids = Set(victims.values)
                let killed = config.apps.filter { ids.contains($0.id) }
                lastHit = EnforcementHit(names: killed.map(\.name), kinds: killed.map(\.kind), at: Date(), kind: .shatter)
                killedNames = killed.map(\.name)
            }
            killedNames += closeBlockedSites()
            if !killedNames.isEmpty {
                noteKilled(killedNames)
                journal.record(.killed(targets: killedNames, cause: killsImmediately ? .dnsLeak : .graceExpired))
                emit(.killed(apps: killedNames, cause: killsImmediately ? .dnsLeak : .graceExpired))
            }
        }

        var desired = Set<Int32>()
        var pidsByID: [UUID: [Int32]] = [:]
        for (pid, id) in targets {
            pidsByID[id, default: []].append(pid)
            if manualIDs.contains(id) || (blocked && autoIDs.contains(id)) || routeIDs.contains(id) {
                desired.insert(pid)
            }
        }

        let toStop = desired.subtracting(frozenPIDs)
        var toContinue = frozenPIDs.subtracting(desired)
        if action == .resume {
            // Also release matches we did not track: recovers apps left
            // stopped by a previous crash of the host.
            let autoPIDs = targets.filter { autoIDs.contains($0.value) }.keys
            toContinue.formUnion(Set(autoPIDs).subtracting(desired))
        }
        if !toStop.isEmpty { processes.send(SIGSTOP, to: toStop) }
        if !toContinue.isEmpty { processes.send(SIGCONT, to: toContinue) }
        frozenPIDs = desired

        // Kernel state comes from the scan, taken before the signals above:
        // patch in what we just sent, the next scan reports the real state.
        var processesByID: [UUID: [ProcessRecord]] = [:]
        for record in records {
            guard let id = targets[record.pid] else { continue }
            let stopped = toStop.contains(record.pid) ? true : toContinue.contains(record.pid) ? false : record.isStopped
            processesByID[id, default: []].append(record.with(isStopped: stopped))
        }
        if appProcesses != processesByID { appProcesses = processesByID }

        var states: [UUID: ControlledApp.State] = [:]
        for subject in subjects {
            let pids = pidsByID[subject.id] ?? []
            if pids.isEmpty {
                states[subject.id] = .notRunning
            } else {
                states[subject.id] = pids.allSatisfy(desired.contains) ? .frozen : .running
            }
        }
        if appStates != states { appStates = states }

        let autoFrozen = Set(targets.filter { desired.contains($0.key) && autoIDs.contains($0.value) && !manualIDs.contains($0.value) }.values)
        let newFrozenRules = blocked ? autoFrozen : []
        let justFrozen = newFrozenRules.subtracting(frozenRuleIDs)
        if !justFrozen.isEmpty {
            let hit = config.apps.filter { justFrozen.contains($0.id) }
            lastHit = EnforcementHit(names: hit.map(\.name), kinds: hit.map(\.kind), at: Date(), kind: .freeze)
        } else if !blocked, !frozenRuleIDs.isEmpty {
            // The block is over: apps frozen because of the IP are released.
            let released = config.apps.filter { frozenRuleIDs.contains($0.id) }
            lastHit = EnforcementHit(names: released.map(\.name), kinds: released.map(\.kind), at: Date(), kind: .thaw)
        }
        if frozenRuleIDs != newFrozenRules { frozenRuleIDs = newFrozenRules }

        let ruleIDs = Set(enabledRules.map(\.id))
        routes.update(owners: targets.filter { ruleIDs.contains($0.value) }, processes: records)
    }

    /// Report once per block episode, and only for real verdicts (not the
    /// sub-second freeze while re-checking after a network change).
    private func announceIfNeeded() {
        guard !announcedBlock, case .blocked(let reason) = phase, hasFrozenTargets else { return }
        announcedBlock = true
        emit(.blocked(reason, apps: frozenAppNames + frozenSiteNames))
    }

    // MARK: Journal

    /// Status as the journal sees it: like `phase`, plus sleep.
    private var currentJournalStatus: JournalEvent {
        if let until = pausedUntil, until > now {
            return .status(.paused, until: until == .distantFuture ? nil : until)
        }
        if sleeping { return .status(.asleep) }
        if networkChangePending { return .status(.checking) }
        switch verdict {
        case .none: return .status(.checking)
        case .allowed: return .status(.protected)
        case .blocked(let reason): return .status(.blocked, block: JournalBlock(reason))
        }
    }

    private func recordStatus() {
        let status = currentJournalStatus
        guard status != journalStatus else { return }
        journalStatus = status
        journal.record(status, at: now)
    }

    private func noteKilled(_ names: [String]) {
        let at = Date()
        for name in names { journalKilled[name] = at }
    }

    /// Writes freezes and releases of apps and sites since the last call.
    ///
    /// The short fail-closed freeze while the IP is re-checked (start, network change,
    /// wake) is not written: while checking, an app keeps the state the journal gave it.
    /// - Parameter byUser: releases come from the user's action.
    private func recordTargets(byUser: Bool = false) {
        guard started else { return }
        let at = Date()
        journalKilled = journalKilled.filter { at.timeIntervalSince($0.value) < 30 }
        let checking = if case .checking = phase { true } else { false }

        // `route`: held by a route freeze alone; while the IP blocks it, the IP is the reason.
        var current: [String: (state: ControlledApp.State, manual: Bool, route: Bool)] = [:]
        let ipBlocks = shouldBlock
        for app in controlledApps {
            let ipHolds = app.isProtected && ipBlocks && !overrides.contains(app.id)
            current[app.name] = (app.state, app.isManuallyFrozen, app.isRouteFrozen && !ipHolds)
        }
        for site in controlledSites { current[site.label] = (site.state, site.isManuallyFrozen, false) }

        var frozen = Set<String>(), routeFrozen = Set<String>()
        var frozenAuto: [String] = [], frozenRoute: [String] = [], frozenManual: [String] = []
        var thawed: [String] = [], thawedRoute: [String] = [], exited: [String] = []
        for (name, info) in current {
            let was = journalFrozen.contains(name)
            var isFrozen = info.state == .frozen
            if isFrozen, !info.manual, checking { isFrozen = was }
            if isFrozen {
                frozen.insert(name)
                // While the IP is re-checked an app keeps the reason the journal gave it.
                if checking && was ? journalRouteFrozen.contains(name) : info.route { routeFrozen.insert(name) }
            }
            if isFrozen, !was {
                if info.manual { frozenManual.append(name) } else if info.route { frozenRoute.append(name) } else { frozenAuto.append(name) }
            } else if !isFrozen, was {
                if info.state == .running {
                    if journalRouteFrozen.contains(name) { thawedRoute.append(name) } else { thawed.append(name) }
                } else if journalKilled[name] == nil {
                    exited.append(name)
                }
            }
        }
        // Gone from the list while frozen (manual freeze lifted, rule removed): it runs again.
        for name in journalFrozen where current[name] == nil && journalKilled[name] == nil {
            if journalRouteFrozen.contains(name) { thawedRoute.append(name) } else { thawed.append(name) }
        }
        journalFrozen = frozen
        journalRouteFrozen = routeFrozen

        if !frozenAuto.isEmpty { journal.record(.frozen(targets: frozenAuto.sorted(), manual: false), at: at) }
        if !frozenRoute.isEmpty { journal.record(.frozen(targets: frozenRoute.sorted(), manual: false, reason: .route), at: at) }
        if !frozenManual.isEmpty { journal.record(.frozen(targets: frozenManual.sorted(), manual: true), at: at) }
        if !thawed.isEmpty { journal.record(.thawed(targets: thawed.sorted(), manual: byUser), at: at) }
        if !thawedRoute.isEmpty { journal.record(.thawed(targets: thawedRoute.sorted(), manual: byUser, reason: .route), at: at) }
        if !exited.isEmpty { journal.record(.exited(targets: exited.sorted()), at: at) }
    }

    // MARK: Safari link

    /// Orders Safari to close the tabs of sites frozen because of the IP.
    /// Returns the labels of sites that had tabs.
    private func closeBlockedSites() -> [String] {
        let stamp = Date().timeIntervalSince1970
        var closed: [String] = []
        for site in controlledSites where site.isProtected && !site.isManuallyFrozen && site.mode != .run {
            siteCloseAt[site.id] = stamp
            if site.tabCount > 0 { closed.append(site.label) }
        }
        return closed
    }

    private func makeSafariCommand(active: Bool) -> SafariCommand {
        var detail: String?
        if active, case .blocked(let reason) = phase { detail = describeBlock?(reason) }
        let sites = SafariSite.catalog.map { site in
            let order = active ? siteOrder(site.id) : (mode: SafariMode.run, why: nil)
            return SafariCommand.Site(
                id: site.id, name: site.name, domains: site.domains,
                protected: config.safariSites.contains(site.id),
                mode: order.mode, why: order.why,
                closeAt: siteCloseAt[site.id] ?? 0
            )
        }
        return SafariCommand(active: active, updatedAt: Date().timeIntervalSince1970, detail: detail, sites: sites)
    }

    /// Reads the extension's report and publishes current orders: right away when they
    /// changed (or `force`), otherwise as a heartbeat.
    private func syncSafari(force: Bool = false) {
        guard started, let safari else { return }
        let report = safari.latestReport()
        if report != safariReport { safariReport = report }

        let command = makeSafariCommand(active: true)
        if !force, let last = lastSafariCommand, last.sameOrders(as: command),
           Date().timeIntervalSince(lastSafariPublish) < Self.safariHeartbeat {
            return
        }
        do {
            try safari.publish(command)
            lastSafariCommand = command
            lastSafariPublish = Date()
            if safariError != nil { safariError = nil }
        } catch {
            safariError = error.localizedDescription
        }
    }

    #if DEBUG
    /// Puts the engine into a fixed state for UI snapshots. Never starts checks or signals.
    public func debugApply(
        snapshot: NetworkSnapshot?,
        verdict: Verdict?,
        appStates: [UUID: ControlledApp.State] = [:],
        frozenRuleIDs: Set<UUID> = [],
        manualFreezes: [ManualFreeze] = [],
        overrides: Set<UUID> = [],
        pausedUntil: Date? = nil,
        killDeadline: Date? = nil,
        lastHit: EnforcementHit? = nil,
        appProcesses: [UUID: [ProcessRecord]] = [:],
        expandedApps: Set<UUID> = [],
        manualSiteFreezes: [String] = [],
        siteOverrides: Set<String> = [],
        safariReport: SafariReport? = nil
    ) {
        self.lastHit = lastHit
        self.manualSiteFreezes = manualSiteFreezes
        self.siteOverrides = siteOverrides
        self.safariReport = safariReport
        self.snapshot = snapshot
        self.currentIP = snapshot?.primaryIP
        self.verdict = verdict
        self.lastCheck = Date()
        self.networkChangePending = false
        self.appStates = appStates
        self.appProcesses = appProcesses
        self.expandedApps = expandedApps
        self.frozenRuleIDs = frozenRuleIDs
        self.manualFreezes = manualFreezes
        self.overrides = overrides
        self.pausedUntil = pausedUntil
        self.killDeadline = killDeadline
        self.now = Date()
    }

    /// Puts the route monitor's published state into a fixed shape for UI snapshots.
    public func debugApplyRoutes(
        appFlows: [UUID: [Int32: [FlowStatus]]], knownPaths: [KnownPath], proxyClient: String? = nil, networkKey: NetworkKey?,
        interfaceNames: [String: String] = [:]
    ) {
        routes.debugApply(
            appFlows: appFlows, knownPaths: knownPaths, proxyClient: proxyClient, networkKey: networkKey,
            interfaceNames: interfaceNames
        )
    }

    /// The demo's «another network»: what the system's own notification does.
    public func debugNetworkChange() { networkChanged() }

    /// Puts the domain history into a fixed shape for UI snapshots.
    public func debugApplyDomainHistory(_ history: DomainHistory) {
        routes.debugApply(domainHistory: history)
    }
    #endif
}
