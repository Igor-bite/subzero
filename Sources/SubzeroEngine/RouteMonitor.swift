import Foundation
import Observation
import SubzeroCore
import SubzeroSystem

/// A connection of a protected app and what Subzero makes of its path.
public struct FlowStatus: Identifiable, Equatable, Sendable {
    public let id: String
    public let flow: Flow
    /// BSD name of the interface the connection goes out through; nil when unknown.
    public let interface: String?
    /// The connection's path, once its fingerprint is known.
    public let key: PathKey?
    public let status: RouteStatus
    /// Reverse DNS name of the remote address: a hint, never proof.
    public let ptrName: String?
    /// The content filter dropped the connection.
    public let dropped: Bool
    /// Seen by the filter, not by the last socket scan (short-lived or dropped): shown for a minute.
    public let recent: Bool

    public init(
        id: String, flow: Flow, interface: String?, key: PathKey?, status: RouteStatus, ptrName: String?,
        dropped: Bool = false, recent: Bool = false
    ) {
        self.id = id
        self.flow = flow
        self.interface = interface
        self.key = key
        self.status = status
        self.ptrName = ptrName
        self.dropped = dropped
        self.recent = recent
    }
}

/// A path of the current network: a reference of the IP check, a labelled one, or one apps use.
public struct KnownPath: Identifiable, Equatable, Sendable {
    /// A path stays in the list this long after an app's connection was last seen on it.
    public static let retention: TimeInterval = 600

    public let id: PathKey
    /// The user's label in the current network.
    public let label: PathLabel?
    /// The IP check goes this way.
    public let isReference: Bool
    /// Connections on it count as going around the VPN without a label (tunnel reference, physical interface).
    public let autoLeak: Bool
    /// Protected apps seen on it, now or within `retention`.
    public let apps: [String]
    /// When an app's connections were last seen on it. Set only for a path kept after they closed
    /// (`isActive == false`): an active path's time moves every scan and would republish the list.
    public let lastSeen: Date?
    /// Apps' connections are on it in this evaluation. False only for a path kept after its connections
    /// closed; a path nothing ever used (`lastSeen == nil`) counts as active.
    public let isActive: Bool

    public init(
        id: PathKey, label: PathLabel?, isReference: Bool, autoLeak: Bool, apps: [String],
        lastSeen: Date? = nil, isActive: Bool = true
    ) {
        self.id = id
        self.label = label
        self.isReference = isReference
        self.autoLeak = autoLeak
        self.apps = apps
        self.lastSeen = lastSeen
        self.isActive = isActive
    }
}

/// A path's sightings with apps in the current network (what `knownPaths` keeps after the connections close).
private struct PathSighting {
    var apps: Set<String>
    var autoLeak: Bool
    var lastSeen: Date
}

/// Watches the connections of protected apps and judges their paths: libproc scans, plus the
/// content filter when the build has one (its snapshot, probe requests and flow and host events).
///
/// Everything slow (socket scans, route lookups, ICMP probes, DNS) runs in detached
/// tasks; results come back to the main actor and are dropped when the network
/// changed in between. `GuardEngine` owns enforcement: the monitor only says what
/// it found (`onOutcome`) and that the network changed (`onNetworkChange`).
@MainActor
@Observable
final class RouteMonitor {
    struct Inputs {
        var config: GuardConfig
        /// The IP check's verdict is "allowed" and still current.
        var referenceAllowed: Bool
        /// Protection is paused: statuses only, no reactions.
        var paused: Bool
    }

    enum Report: Equatable {
        case leak(
            app: String, host: String?, remote: String, path: String, action: RouteLeakAction, connection: LeakedConnection)
        case otherPath(app: String, path: String, key: PathKey)
        case proxyClient(String)
        case referenceSplit([String])
    }

    struct Outcome {
        /// New findings, each once per network.
        var reports: [Report] = []
        /// Rules with a leak while the action is "block": they should stand frozen.
        var freeze: Set<UUID> = []
        /// Rules with a new leaking connection while the action is "kill".
        var kill: Set<UUID> = []
        /// The judgement can be trusted again (reference rebuilt or changed, IP allowed again):
        /// route freezes whose app no longer leaks should be released.
        var resolve = false
        /// Connections the filter dropped during the last minute, per app and destination.
        var dropped: [DroppedCount] = []
        /// Rules that leaked only through connections the filter reported, and no longer do (the
        /// connection was re-judged otherwise or its minute is over): their route freeze may end.
        var released: Set<UUID> = []

        var isEmpty: Bool {
            reports.isEmpty && freeze.isEmpty && kill.isEmpty && !resolve && dropped.isEmpty && released.isEmpty
        }
    }

    struct DroppedCount: Equatable {
        let target: String
        /// The domain, or the address when the domain is unknown.
        let host: String
        let count: Int
    }

    /// What every judgement rests on: the monitor's own statuses and the filter's snapshot are both
    /// built from it, so the filter and the UI never disagree.
    struct Judging {
        let network: String
        let labels: [PathKey: PathLabel]
        let interfaces: [NetInterface]
        /// References whose interface is still there.
        let live: [PathKey]
        /// A reference's interface is gone: the reference no longer holds and must be rebuilt.
        let lostReference: Bool
        /// Judged against a usable reference with the IP allowed.
        let ready: Bool
        let context: RouteContext
        /// The running proxy client, or the one a reference's fingerprint gives away.
        let client: String?
    }

    struct ProbeKey: Hashable, Sendable {
        let network: String
        let interface: String
        let address: IPAddress
    }

    struct Scan: Sendable {
        let key: NetworkKey
        let interfaces: [NetInterface]
        let flows: [Flow]
        /// Interface the system routes each remote address through.
        let routes: [IPAddress: String]
    }

    struct ReferenceProbe: Sendable {
        let address: IPAddress
        let interface: NetInterface
        let state: FingerprintState
    }

    /// A connection as both the filter and libproc know it. The filter decides before the socket has
    /// a local port, so its events are matched without one when it is 0.
    private struct ConnectionKey: Hashable {
        let pid: Int32
        let proto: FlowProtocol
        let remote: IPAddress
        let remotePort: UInt16
        let localPort: UInt16?

        init(_ flow: Flow, anyLocalPort: Bool) {
            pid = flow.pid
            proto = flow.proto
            remote = flow.remote
            remotePort = flow.remotePort
            localPort = anyLocalPort ? nil : flow.localPort
        }
    }

    /// Where a domain learned by the filter applies.
    private struct HostKey: Hashable {
        let pid: Int32
        let remote: IPAddress
        let remotePort: UInt16
    }

    private struct DropKey: Hashable {
        let target: String
        let host: String
    }

    /// What was reported, per network: coming back to a network does not repeat its findings.
    private enum ReportKey: Hashable {
        /// Another path, not labelled yet.
        case path(UUID, PathKey, network: String)
        /// A path labelled «напрямую»: news even after its «другой путь» report.
        case leak(UUID, PathKey, network: String)
        /// Automatic leaks: once per app, interface and network, whatever the destinations.
        case autoLeak(UUID, interface: String, network: String)
        case proxy(network: String)
        case split(network: String)
    }

    static let scanInterval: TimeInterval = 1.9
    /// The gateway is read again this often even without a change notification (a routing table dump each time).
    static let networkKeyPeriod: TimeInterval = 30
    /// "No gateway" read by the scans for this long is a network of its own, not a moment's drop.
    static let noneNetworkAfter: TimeInterval = 30
    static let cachePeriod: TimeInterval = 600
    /// A failed probe is retried sooner than a good fingerprint expires.
    static let failedCachePeriod: TimeInterval = 60
    static let referencePeriod: TimeInterval = 600
    static let probeLimit = 4
    static let lookupLimit = 2
    static let cacheLimit = 4096
    /// Name for a proxy client seen by its signs only (same as `routeStatus` uses for fake IPs).
    static let unnamedClient = ProxyClients.unnamed
    /// The filter gets a snapshot at least this often: its heartbeat.
    static let snapshotHeartbeat: TimeInterval = 3
    /// A connection seen only by the filter stays in the list this long.
    static let recentPeriod: TimeInterval = 60
    static let recentLimit = 1024
    /// A path stays in `knownPaths` this long after an app's connection was last seen on it.
    static let pathRetention = KnownPath.retention
    /// A domain the filter learned for a connection is kept this long.
    static let hostPeriod: TimeInterval = 600
    /// Dropped connections go to the journal once per this window, per app and destination.
    static let dropWindow: TimeInterval = 60
    /// On quit the app waits this long at most for the extension to take the quit snapshot.
    static let quitFlushTimeout: TimeInterval = 1

    // MARK: Published (GuardEngine forwards these)

    private(set) var appFlows: [UUID: [Int32: [FlowStatus]]] = [:]
    private(set) var knownPaths: [KnownPath] = []
    /// Interface key to BSD name, from every scan. Set only when it changes: `interfaceNameCache` is
    /// written on every scan and must not be what views observe.
    private(set) var interfaceNames: [String: String] = [:]
    private(set) var proxyClient: String?
    private(set) var networkKey: NetworkKey?
    /// `.unavailable` when the build has no filter.
    private(set) var filterState: FilterLinkState
    /// Names each protected app connected to, kept until the user clears them: `stop()` leaves it alone.
    @ObservationIgnored let domains: DomainRecorder

    // MARK: Wiring

    /// Current settings and verdict; nil when the engine is not running.
    @ObservationIgnored var inputs: (@MainActor () -> Inputs?)?
    @ObservationIgnored var onOutcome: (@MainActor (Outcome) -> Void)?
    @ObservationIgnored var onNetworkChange: (@MainActor () -> Void)?
    /// The monitor's clock. Tests move it.
    @ObservationIgnored var clock: @MainActor () -> Date = { Date() }
    /// Seconds on a clock that never steps back (awake time), for the filter's heartbeat and the
    /// drop window: a wall-clock step must not silence the heartbeat. Tests move it.
    @ObservationIgnored var uptime: @MainActor () -> TimeInterval = {
        TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    // MARK: Private state

    @ObservationIgnored private let dependencies: RouteDependencies
    @ObservationIgnored private let probeLimiter = Limiter(RouteMonitor.probeLimit)
    @ObservationIgnored private let lookupLimiter = Limiter(RouteMonitor.lookupLimit)
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var referenceTask: Task<Void, Never>?
    /// Every background read of the network gets a number; an older read never overrides a newer one.
    @ObservationIgnored private var sequence = 0
    @ObservationIgnored private var adoptedSequence = 0

    @ObservationIgnored private var lastScan = Date.distantPast
    /// The network a scan last read, and when the scans last read it: in between they reuse it.
    @ObservationIgnored private var lastReadKey: NetworkKey?
    @ObservationIgnored private var keyReadAt: Date?
    /// `uptime` of the first scan in a row that read "no gateway" while another network is current.
    @ObservationIgnored private var noneSince: TimeInterval?
    /// "No gateway" became the network: its reference is built after the scan, not at the next IP check.
    @ObservationIgnored private var referenceWanted = false
    @ObservationIgnored private var scan: Scan?
    @ObservationIgnored private var owners: [Int32: UUID] = [:]
    /// The owners' processes as the domain history names them, from the scan's process list.
    @ObservationIgnored private var ownerProcesses: [Int32: DomainHistory.EntryProcess] = [:]
    @ObservationIgnored private var runningClient: String?
    @ObservationIgnored private var interfaceNameCache: [String: String] = [:]
    /// Paths an app's connection was seen on in the current network, kept for `pathRetention` after the last sighting.
    @ObservationIgnored private var pathSightings: [PathKey: PathSighting] = [:]

    @ObservationIgnored private var references: [PathKey] = []
    @ObservationIgnored private var referenceAt: Date?
    /// The reference may no longer hold (network or tunnel changed, depth changed): it is not used
    /// until a build that started after the change ends.
    @ObservationIgnored private var referenceStale = false
    /// Bumped whenever the reference goes stale; a build clears staleness only if none came during it.
    @ObservationIgnored private var staleGeneration = 0
    /// Background reads that produced the current scan and the current reference.
    @ObservationIgnored private var scanNumber = 0
    @ObservationIgnored private var referenceNumber = 0
    /// The last evaluation judged against a usable reference with the IP allowed.
    @ObservationIgnored private(set) var referenceReady = false
    /// The reference changed: the next ready evaluation asks the engine to release resolved freezes.
    @ObservationIgnored private var resolvePending = false

    @ObservationIgnored private var fingerprints: [ProbeKey: (state: FingerprintState, at: Date)] = [:]
    @ObservationIgnored private var probing: Set<ProbeKey> = []
    @ObservationIgnored private var names: [IPAddress: (name: String?, at: Date)] = [:]
    @ObservationIgnored private var naming: Set<IPAddress> = []

    @ObservationIgnored private var book: PathLabelBook?
    /// What was reported, in every network seen during this run.
    @ObservationIgnored private var reported: Set<ReportKey> = []
    /// Connections already answered with a kill, by pid and destination (the filter reports one
    /// before it has a local port), with when they were last seen: kept a minute after that, so
    /// the filter's report of a connection the scan no longer shows does not kill again.
    @ObservationIgnored private var killedFlows: [ConnectionKey: Date] = [:]
    /// Rules with at least one connection judged "around the VPN" in the last evaluation.
    @ObservationIgnored private(set) var leakingRules: Set<UUID> = []

    // MARK: Filter state

    @ObservationIgnored private let filter: (any FilterControlling)?
    /// Current pids of protected programs → their rule, as last handed over by the engine.
    @ObservationIgnored private var targets: [Int32: UUID] = [:]
    /// The last snapshot sent; a new one goes out when it differs or as the heartbeat.
    @ObservationIgnored private var lastSnapshot: FilterSnapshot?
    /// `uptime` of the last send; nil before the first.
    @ObservationIgnored private var lastSnapshotAt: TimeInterval?
    /// Flows the filter decided, by event id, with the moment they came in.
    @ObservationIgnored private var recentFlows: [UUID: (event: FilterFlowEvent, at: Date)] = [:]
    @ObservationIgnored private var filterHosts: [HostKey: (host: String, source: HostSource, at: Date)] = [:]
    @ObservationIgnored private var drops: [DropKey: Int] = [:]
    /// Start of the current drop window; nil while nothing was dropped.
    @ObservationIgnored private var dropsSince: TimeInterval?
    /// Rules that leaked through connections the filter dropped, in the last evaluation.
    @ObservationIgnored private var recentLeakingRules: Set<UUID> = []
    /// Rules that leaked through a connection that went through (scanned, or let through by the
    /// filter) and have leaked ever since: their freeze does not end with a dropped one's minute.
    @ObservationIgnored private var firmLeakingRules: Set<UUID> = []
    /// The quit snapshot (`enabled = false`) went out: nothing may follow it.
    @ObservationIgnored private var finishing = false
    /// Probes the filter asked for, running out of turn, and the requests waiting for them.
    @ObservationIgnored private var urgentProbing: Set<ProbeKey> = []
    @ObservationIgnored private var probeAnswers: [ProbeKey: Set<ProbeRequest>] = [:]

    init(dependencies: RouteDependencies) {
        self.dependencies = dependencies
        filter = dependencies.filter
        filterState = dependencies.filter?.state ?? .unavailable
        domains = DomainRecorder(store: dependencies.domains)
        filter?.onStateChange = { [weak self] in self?.filterStateChanged($0) }
        filter?.onFlowEvents = { [weak self] in self?.filterFlows($0) }
        filter?.onHostEvents = { [weak self] in self?.filterHostNames($0) }
        filter?.onProbeRequest = { [weak self] in self?.filterProbe($0) }
    }

    private var isEnabled: Bool { inputs?()?.config.routeMonitor == true }

    // MARK: Entry points

    /// On the reconcile cadence: scans the connections of `owners` (pid → rule) at most every 1.9 s.
    /// - Parameter processes: the full process list, for spotting proxy clients.
    func update(owners: [Int32: UUID], processes: [ProcessRecord]) {
        guard let inputs = inputs?(), inputs.config.routeMonitor else { return }
        targets = owners
        let now = clock()
        guard scanTask == nil, now.timeIntervalSince(lastScan) >= Self.scanInterval else { return }
        lastScan = now
        sequence += 1
        let number = sequence
        let client = ProxyClients.runningClient(in: processes, extra: inputs.config.routeProxyClients)
        let named = Self.entryProcesses(processes, owners: owners, rules: inputs.config.apps)
        let environment = dependencies.environment
        let source = dependencies.flows
        let pids = Set(owners.keys)
        let reuseKey = keyReadAt.map { now.timeIntervalSince($0) < Self.networkKeyPeriod } ?? false
        if !reuseKey { keyReadAt = now }
        let known = reuseKey ? lastReadKey : nil
        scanTask = launch { [weak self] in
            let scan = await Self.read(environment: environment, source: source, pids: pids, known: known)
            await self?.finishScan(scan, owners: owners, processes: named, client: client, sequence: number)
        }
    }

    /// The owned processes by pid, named as the domain history keeps them; main when their rule matches them themselves.
    static func entryProcesses(
        _ processes: [ProcessRecord], owners: [Int32: UUID], rules: [AppRule]
    ) -> [Int32: DomainHistory.EntryProcess] {
        let kinds = Dictionary(rules.map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first })
        var named: [Int32: DomainHistory.EntryProcess] = [:]
        for record in processes {
            guard let rule = owners[record.pid], let kind = kinds[rule] else { continue }
            named[record.pid] = DomainHistory.EntryProcess(name: record.displayName, main: ProcessMatcher.matches(kind, record))
        }
        return named
    }

    /// After an IP check: (re)builds the reference paths when the verdict is "allowed"
    /// and they are missing, older than 10 minutes or from before a network change.
    func checkCompleted() {
        guard let inputs = inputs?(), inputs.config.routeMonitor, inputs.referenceAllowed, referenceTask == nil else { return }
        if let at = referenceAt, !referenceStale, clock().timeIntervalSince(at) < Self.referencePeriod { return }
        sequence += 1
        let number = sequence
        let generation = staleGeneration
        let depth = inputs.config.routeProbeDepth
        let environment = dependencies.environment
        let prober = dependencies.prober
        let limiter = probeLimiter
        referenceTask = launch { [weak self] in
            let probes = await Self.probeReferences(environment: environment, prober: prober, limiter: limiter, depth: depth)
            await self?.finishReference(probes.key, probes.results, sequence: number, generation: generation)
        }
    }

    /// The system reported a network change: look again soon and rebuild the reference after the next check.
    /// Until then nothing is judged against the old reference.
    func networkMayHaveChanged() {
        markReferenceStale()
        lastScan = .distantPast
        keyReadAt = nil
    }

    /// Fingerprints of another depth do not compare: drop them and rebuild the reference.
    func depthChanged() {
        fingerprints = [:]
        // A kept path carries a fingerprint of the old depth: it would sit next to its new-depth twin.
        pathSightings = [:]
        markReferenceStale()
    }

    private func markReferenceStale() {
        referenceStale = true
        staleGeneration += 1
    }

    /// Monitor turned off or engine stopped: forget everything, cancel background work.
    func stop() {
        for task in tasks.values { task.cancel() }
        tasks = [:]
        scanTask = nil
        referenceTask = nil
        probing = []
        naming = []
        urgentProbing = []
        probeAnswers = [:]
        targets = [:]
        lastSnapshot = nil
        lastSnapshotAt = nil
        finishing = false
        recentLeakingRules = []
        firmLeakingRules = []
        recentFlows = [:]
        pathSightings = [:]
        filterHosts = [:]
        drops = [:]
        dropsSince = nil
        lastScan = .distantPast
        lastReadKey = nil
        keyReadAt = nil
        noneSince = nil
        referenceWanted = false
        scan = nil
        owners = [:]
        runningClient = nil
        references = []
        referenceAt = nil
        referenceStale = false
        staleGeneration += 1
        scanNumber = 0
        referenceNumber = 0
        referenceReady = false
        resolvePending = false
        fingerprints = [:]
        interfaceNameCache = [:]
        publishInterfaceNames()
        reported = []
        killedFlows = [:]
        leakingRules = []
        if !appFlows.isEmpty { appFlows = [:] }
        if !knownPaths.isEmpty { knownPaths = [] }
        if proxyClient != nil { proxyClient = nil }
        if networkKey != nil { networkKey = nil }
    }

    #if DEBUG
    /// Fixed published state for UI snapshots.
    func debugApply(
        appFlows: [UUID: [Int32: [FlowStatus]]], knownPaths: [KnownPath], proxyClient: String?, networkKey: NetworkKey?,
        interfaceNames: [String: String] = [:]
    ) {
        self.interfaceNames = interfaceNames
        self.appFlows = appFlows
        self.knownPaths = knownPaths
        self.proxyClient = proxyClient
        self.networkKey = networkKey
    }

    /// Fixed domain history for UI snapshots (never saved).
    func debugApply(domainHistory: DomainHistory) {
        domains.debugApply(domainHistory)
    }
    #endif

    // MARK: Labels

    func setLabel(_ key: PathKey, _ label: PathLabel?) throws {
        guard let network = networkKey?.id else { return }
        var updated = labelBook()
        updated.networks[network, default: [:]][key] = label
        if updated.networks[network]?.isEmpty == true { updated.networks[network] = nil }
        book = updated
        try dependencies.labels?.save(updated)
    }

    func forgetLabels() throws {
        guard let network = networkKey?.id else { return }
        var updated = labelBook()
        guard updated.networks.removeValue(forKey: network) != nil else { return }
        book = updated
        try dependencies.labels?.save(updated)
    }

    /// Read once, on first use: nothing touches the file while the monitor is off.
    private func labelBook() -> PathLabelBook {
        if let book { return book }
        let loaded = dependencies.labels?.load() ?? PathLabelBook()
        book = loaded
        return loaded
    }

    // MARK: Background work

    @discardableResult
    private func launch(_ work: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task.detached(priority: .utility) { [weak self] in
            await work()
            await self?.finished(id)
        }
        tasks[id] = task
        return task
    }

    private func finished(_ id: UUID) {
        tasks[id] = nil
    }

    /// - Parameter known: the network as last read; nil reads it again (a routing table dump).
    nonisolated private static func read(
        environment: any RouteEnvironment, source: any FlowSource, pids: Set<Int32>, known: NetworkKey?
    ) async -> Scan {
        let key = known ?? environment.networkKey()
        let interfaces = environment.interfaces()
        let flows = pids.isEmpty ? [] : await source.flows(for: pids)
        var routes: [IPAddress: String] = [:]
        for remote in Set(flows.map(\.remote)) {
            if let name = environment.routeInterface(for: remote, in: interfaces) { routes[remote] = name }
        }
        return Scan(key: key, interfaces: interfaces, flows: flows, routes: routes)
    }

    nonisolated private static func probeReferences(
        environment: any RouteEnvironment, prober: any PathProbing, limiter: Limiter, depth: Int
    ) async -> (key: NetworkKey, results: [ReferenceProbe]) {
        let key = environment.networkKey()
        let hosts = IPProbe.ipv4Services.compactMap { $0.host() }
        let resolved = await withTaskGroup(of: [IPAddress].self) { group in
            for host in hosts { group.addTask { await environment.resolve(host) } }
            var all = Set<IPAddress>()
            for await addresses in group { all.formUnion(addresses) }
            return all.sorted()
        }
        let interfaces = environment.interfaces()
        let routed: [(IPAddress, NetInterface)] = resolved.compactMap { address in
            guard let name = environment.routeInterface(for: address, in: interfaces),
                  let interface = interfaces.first(where: { $0.name == name }) else { return nil }
            return (address, interface)
        }
        let results = await withTaskGroup(of: ReferenceProbe.self) { group in
            for (address, interface) in routed {
                group.addTask {
                    ReferenceProbe(address: address, interface: interface, state: await probe(prober, limiter, address, depth))
                }
            }
            var all: [ReferenceProbe] = []
            for await result in group { all.append(result) }
            return all.sorted { $0.address < $1.address }
        }
        return (key, results)
    }

    /// One probe, waiting its turn: at most `probeLimit` run at once.
    nonisolated private static func probe(_ prober: any PathProbing, _ limiter: Limiter, _ address: IPAddress, _ depth: Int) async -> FingerprintState {
        await limiter.acquire()
        let state = Task.isCancelled ? FingerprintState.unknown : await prober.fingerprint(to: address, depth: depth)
        await limiter.release()
        return state
    }

    /// A probe for a connection's destination. When its turn comes it runs only if the latest scan (or
    /// the filter, within the last minute) still has a connection there: a queue left over from a burst
    /// of connections drains for free.
    private func requestProbe(_ key: ProbeKey, depth: Int) {
        guard !urgentProbing.contains(key), probing.insert(key).inserted else { return }
        let prober = dependencies.prober
        let limiter = probeLimiter
        launch { [weak self] in
            await limiter.acquire()
            let wanted = await self?.stillWanted(key) ?? false
            let state = wanted && !Task.isCancelled ? await prober.fingerprint(to: key.address, depth: depth) : .unknown
            await limiter.release()
            await self?.finishProbe(key, state)
        }
    }

    /// Also false once the fingerprint is in the cache (an out-of-turn probe for the filter got it first).
    private func stillWanted(_ key: ProbeKey) -> Bool {
        key.network == networkKey?.id
            && (scan?.flows.contains { $0.remote == key.address } == true
                || recentFlows.values.contains { $0.event.flow.remote == key.address })
            && fresh(key, now: clock()) == nil
    }

    /// PTR name from the cache; when missing or old and `lookUp` allows, starts a lookup.
    /// At most `lookupLimit` run at once, and a slot is held until the system call really
    /// returns, so a stuck resolver never piles up blocked threads.
    /// Misses are cached too, so an address without a name is not asked again every scan.
    private func name(of ip: IPAddress, now: Date, lookUp: Bool) -> String? {
        if let cached = names[ip], now.timeIntervalSince(cached.at) < Self.cachePeriod { return cached.name }
        if lookUp, naming.insert(ip).inserted {
            let environment = dependencies.environment
            let limiter = lookupLimiter
            launch { [weak self] in
                await limiter.acquire()
                let name = Task.isCancelled ? nil : await environment.reverseName(ip)
                await limiter.release()
                await self?.finishName(ip, name)
            }
        }
        return names[ip]?.name
    }

    // MARK: Results (main actor)

    private func finishScan(
        _ result: Scan, owners: [Int32: UUID], processes: [Int32: DomainHistory.EntryProcess], client: String?,
        sequence number: Int
    ) {
        scanTask = nil
        guard !Task.isCancelled, isEnabled else { return }
        lastReadKey = result.key
        guard adopt(result.key, sequence: number) else { return }
        scan = result
        scanNumber = number
        self.owners = owners
        ownerProcesses = processes
        runningClient = client
        // Rebuilt, not grown: a gone tunnel must not keep its old name, nor a reconnected one show twice.
        interfaceNameCache = Dictionary(result.interfaces.map { ($0.key, $0.name) }, uniquingKeysWith: { first, _ in first })
        publishInterfaceNames()
        evaluate()
        if referenceWanted {
            referenceWanted = false
            checkCompleted()
        }
    }

    private func finishReference(_ key: NetworkKey, _ probes: [ReferenceProbe], sequence number: Int, generation: Int) {
        referenceTask = nil
        // Built without a gateway (Wi-Fi drop, wake): it says nothing about the network that comes back.
        if key.isNone, let current = networkKey, !current.isNone { return }
        guard !Task.isCancelled, isEnabled, adopt(key, sequence: number) else { return }
        // A change during the build leaves the reference stale: the next allowed check builds it again.
        if generation == staleGeneration { referenceStale = false }
        referenceNumber = number
        let now = clock()
        var paths: [PathKey] = []
        for probe in probes where probe.state != .unknown {
            fingerprints[ProbeKey(network: key.id, interface: probe.interface.key, address: probe.address)] = (probe.state, now)
            // Only an interface the scan has: the probe may come from one that is already gone.
            if scan?.interfaces.contains(where: { $0.key == probe.interface.key }) == true {
                interfaceNameCache[probe.interface.key] = probe.interface.name
            }
            guard case .known(let fingerprint) = probe.state else { continue }
            let path = PathKey(interface: probe.interface.key, fingerprint: fingerprint)
            if !paths.contains(path) { paths.append(path) }
        }
        if paths != references { resolvePending = true }
        references = paths
        // Without a single reference the next allowed check tries again.
        referenceAt = paths.isEmpty ? nil : now
        var outcome = Outcome()
        if paths.count > 1, reported.insert(.split(network: key.id)).inserted {
            outcome.reports.append(.referenceSplit(paths.map(describe)))
        }
        evaluate(adding: outcome)
    }

    private func finishProbe(_ key: ProbeKey, _ state: FingerprintState) {
        probing.remove(key)
        store(key, state)
    }

    /// Caches a probe's answer, answers the filter if it asked for it, and judges again.
    private func store(_ key: ProbeKey, _ state: FingerprintState) {
        // A probe that started in another network says nothing about this one.
        guard !Task.isCancelled, isEnabled, key.network == networkKey?.id, state != .unknown else { return }
        let now = clock()
        if fingerprints.count >= Self.cacheLimit { pruneFingerprints(now: now) }
        fingerprints[key] = (state, now)
        if let requests = probeAnswers.removeValue(forKey: key) {
            for request in requests { filter?.sendProbeResult(request, state) }
        }
        evaluate()
    }

    private func finishName(_ ip: IPAddress, _ name: String?) {
        naming.remove(ip)
        guard !Task.isCancelled, isEnabled else { return }
        let now = clock()
        if names.count >= Self.cacheLimit { names = names.filter { now.timeIntervalSince($0.value.at) < Self.cachePeriod } }
        // A first answer counts even without a name: a connection around the VPN waits for it to be recorded by address.
        let changed = names[ip] == nil || names[ip]?.name != name
        names[ip] = (name, now)
        if changed { evaluate() }
    }

    /// Takes the network a background read saw. A different network than the current one
    /// resets everything tied to it (reference, fingerprints) and tells the engine.
    /// No gateway for a moment (a Wi-Fi drop, a wake) is not a network of its own: the last one
    /// stays, and the next gateway is compared with it, so A → none → A changes nothing. Read by
    /// the scans for 30 s (a tunnel holding the default route, a link without a gateway) it is:
    /// adopted as a change, and its reference is built if the IP is allowed.
    /// Returns false for a read older than the one that set the current network.
    private func adopt(_ key: NetworkKey, sequence number: Int) -> Bool {
        if key.isNone, let current = networkKey, !current.isNone {
            let now = uptime()
            guard let since = noneSince else {
                noneSince = now
                return true
            }
            guard now - since >= Self.noneNetworkAfter else { return true }
        } else if !key.isNone {
            noneSince = nil
        }
        if let current = networkKey, current.id == key.id {
            adoptedSequence = max(adoptedSequence, number)
            return true
        }
        guard number > adoptedSequence else { return false }
        // The first gateway after a start without one is where we are, not a change.
        let changed = networkKey.map { !$0.isNone } ?? false
        networkKey = key
        adoptedSequence = number
        noneSince = nil
        if changed, key.isNone { referenceWanted = true }
        if changed {
            references = []
            referenceAt = nil
            fingerprints = [:]
            killedFlows = [:]
            // What the filter decided in the old network says nothing about this one.
            recentFlows = [:]
            pathSightings = [:]
            recentLeakingRules = []
            firmLeakingRules = []
            onNetworkChange?()
        }
        return true
    }

    private func publishInterfaceNames() {
        if interfaceNames != interfaceNameCache { interfaceNames = interfaceNameCache }
    }

    private func pruneFingerprints(now: Date) {
        fingerprints = fingerprints.filter { now.timeIntervalSince($0.value.at) < Self.lifetime($0.value.state) }
    }

    private static func lifetime(_ state: FingerprintState) -> TimeInterval {
        state == .failed ? failedCachePeriod : cachePeriod
    }

    // MARK: Judging

    /// The context of the current moment. Pure: `evaluate` marks a lost reference stale itself.
    private func judging(_ inputs: Inputs) -> Judging {
        let network = networkKey?.id ?? NetworkKey(gateway: nil, gatewayMAC: nil).id
        let labels = networkKey.map { labelBook().networks[$0.id] ?? [:] } ?? [:]
        let interfaces = scan?.interfaces ?? []

        // A reference on an interface that is gone (the tunnel went down, the VPN reconnected with
        // another address) says nothing about the connections now: it is dropped from judgement and
        // rebuilt after the next allowed check. Only a scan newer than the reference can tell.
        var live = references
        if let scan, scanNumber > referenceNumber {
            let present = Set(scan.interfaces.map(\.key))
            live = references.filter { present.contains($0.interface) }
        }
        let lostReference = live.count < references.count
        // While the reference is stale or being rebuilt, connections are «checking»: no leak, no other path.
        let active = referenceStale || lostReference ? [] : live

        // Proxy clients: a known process owns every tunnel; a userspace stack answers for the reference.
        var client = runningClient
        var proxyInterfaces: [String: String] = [:]
        if let client {
            for interface in interfaces where interface.kind == .tunnel { proxyInterfaces[interface.key] = client }
        }
        for reference in live
        where proxyInterfaces[reference.interface] == nil && ProxyClients.looksLikeUserspaceStack(reference.fingerprint) {
            proxyInterfaces[reference.interface] = Self.unnamedClient
            client = client ?? Self.unnamedClient
        }
        let context = RouteContext(
            references: active, referenceAllowed: inputs.referenceAllowed, labels: labels,
            allowed: inputs.config.routeAllowed, proxyInterfaces: proxyInterfaces
        )
        return Judging(
            network: network, labels: labels, interfaces: interfaces, live: live, lostReference: lostReference,
            ready: inputs.referenceAllowed && !active.isEmpty, context: context, client: client
        )
    }

    /// Re-judges the last scan and the flows only the filter saw against the current reference, labels,
    /// cache and settings, publishes the result, hands new findings to the engine and updates the filter.
    func evaluate(adding pending: Outcome = Outcome()) {
        guard let inputs = inputs?(), inputs.config.routeMonitor else { return }
        var outcome = pending
        let config = inputs.config
        let now = clock()
        let judging = judging(inputs)
        if judging.lostReference, !referenceStale { markReferenceStale() }
        let ready = judging.ready
        if ready, !referenceReady || resolvePending {
            outcome.resolve = true
            resolvePending = false
        }
        referenceReady = ready

        let network = judging.network
        let labels = judging.labels
        let interfaces = judging.interfaces
        let live = judging.live
        let context = judging.context
        var client = judging.client
        let rules = Dictionary(config.apps.filter(\.enabled).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let action = config.routeLeakAction
        // Only a running filter can drop a connection: without it "drop" warns.
        let canDrop = filterState == .running
        forgetOldFilterData(now: now)

        var grouped: [UUID: [Int32: [FlowStatus]]] = [:]
        var paths: [PathKey: (apps: Set<String>, autoLeak: Bool)] = [:]
        var leaking = Set<UUID>()
        var recentLeaking = Set<UUID>()
        var firmLeaking = Set<UUID>()
        // The filter names a process as it opens the connection (with its script, even when the scan reads no arguments).
        var filterNames: [Int32: String] = [:]
        for (_, entry) in recentFlows { if let name = entry.event.process { filterNames[entry.event.pid] = name } }
        func process(of pid: Int32, named name: String? = nil) -> DomainHistory.EntryProcess? {
            let scanned = ownerProcesses[pid]
            guard let name = name ?? filterNames[pid] ?? scanned?.name else { return nil }
            return DomainHistory.EntryProcess(name: name, main: scanned?.main ?? false)
        }

        /// The connection's status and path, the same way for a scanned flow and one the filter reported;
        /// takes the fingerprint when it is missing.
        func assess(
            _ flow: Flow, rule: AppRule, interface: NetInterface?, routeMatches: Bool, process: String?
        ) -> (status: RouteStatus, path: PathKey?, action: RouteLeakAction) {
            let effect = ProcessRuleEffect(
                rules: config.routeProcessRules, process: process, flow: flow, appAllowed: rule.routeAllowed, action: action)
            let probeKey = interface.map { ProbeKey(network: network, interface: $0.key, address: flow.remote) }
            let fingerprint = probeKey.flatMap { fresh($0, now: now) } ?? .unknown
            let status = routeStatus(
                flow: flow, interface: interface, routeMatchesFlow: routeMatches, fingerprint: fingerprint,
                appAllowed: effect.allowed, context: context
            )
            var path: PathKey?
            if case .known(let known) = fingerprint, let interface { path = PathKey(interface: interface.key, fingerprint: known) }

            // An automatic leak is decided without a fingerprint, but it is still taken so the path can be labelled.
            if fingerprint == .unknown, routeMatches, let probeKey, status == .checking || status == .leak(auto: true) {
                requestProbe(probeKey, depth: config.routeProbeDepth)
            }
            return (status, path, effect.action)
        }

        /// Publishes one connection and reacts to it (unless `react` is false).
        func judge(
            _ flow: Flow, id: String, rule: AppRule, interface: NetInterface?, interfaceName: String?, path: PathKey?,
            status: RouteStatus, dropped: Bool, recent: Bool, react: Bool = true, process: DomainHistory.EntryProcess?,
            action: RouteLeakAction
        ) {
            let killKey = ConnectionKey(flow, anyLocalPort: true)
            if killedFlows[killKey] != nil { killedFlows[killKey] = now }
            // A PTR query goes out through the system resolver: only while the IP check passes and protection is on.
            let ptr = flow.host == nil && status != .local
                ? name(of: flow.remote, now: now, lookUp: inputs.referenceAllowed && !inputs.paused) : nil

            grouped[rule.id, default: [:]][flow.pid, default: []].append(FlowStatus(
                id: id, flow: flow, interface: interfaceName, key: path, status: status, ptrName: ptr,
                dropped: dropped, recent: recent
            ))
            domains.note(
                flow, ptr: ptr, rule: rule, status: status, dropped: dropped, holdPTR: filterState == .running,
                interface: interfaceName, process: process, ptrPending: ptr == nil && naming.contains(flow.remote), now: now
            )
            if let path {
                paths[path, default: ([], false)].apps.insert(rule.name)
                if status == .leak(auto: true) { paths[path]?.autoLeak = true }
            }
            if case .proxyClient(let name) = status, client == nil { client = name }
            if case .leak = status {
                leaking.insert(rule.id)
                if recent, dropped { recentLeaking.insert(rule.id) } else { firmLeaking.insert(rule.id) }
            }

            // «Dropped» only for what the filter did drop: a live connection is a warning.
            let reaction = routeReaction(status, action: action, canDrop: canDrop && dropped)
            guard react, !inputs.paused, reaction != .none else { return }
            switch status {
            case .leak(let auto):
                // A labelled path once per app and path; the automatic rule once per app and interface.
                let key: ReportKey? = auto
                    ? interface.map { .autoLeak(rule.id, interface: $0.key, network: network) }
                    : path.map { .leak(rule.id, $0, network: network) }
                if let key, reported.insert(key).inserted {
                    outcome.reports.append(.leak(
                        app: rule.name, host: Self.hostText(flow, ptr: ptr), remote: Self.remoteText(flow),
                        path: path.map(describe) ?? interfaceName ?? "?", action: Self.effectiveAction(reaction),
                        connection: domains.follow(flow, ptr: ptr, rule: rule.id)
                    ))
                }
                if reaction == .freeze { outcome.freeze.insert(rule.id) }
                if reaction == .kill, killedFlows.updateValue(now, forKey: killKey) == nil { outcome.kill.insert(rule.id) }
            case .otherPath:
                if let path, reported.insert(.path(rule.id, path, network: network)).inserted {
                    outcome.reports.append(.otherPath(app: rule.name, path: describe(path), key: path))
                }
            default:
                break
            }
        }

        let scanned = scan?.flows ?? []
        for scannedFlow in scanned {
            guard let ruleID = owners[scannedFlow.pid], let rule = rules[ruleID] else { continue }
            let id = Self.flowID(scannedFlow)
            // libproc knows no domains: the filter may have learned one for this connection.
            let flow = withFilterHost(scannedFlow, now: now)
            let interface = flow.local.flatMap { InterfaceTable.interface(owning: $0, in: interfaces) }
            let routeMatches = interface != nil && scan?.routes[flow.remote] == interface?.name
            let owner = process(of: flow.pid)
            let (status, path, flowAction) = assess(
                flow, rule: rule, interface: interface, routeMatches: routeMatches, process: owner?.name)
            judge(
                flow, id: id, rule: rule, interface: interface, interfaceName: interface?.name, path: path,
                status: status, dropped: false, recent: false, process: owner, action: flowAction
            )
        }

        // Connections the filter decided that the last scan does not show (short-lived, dropped), for a
        // minute. Judged again like scanned ones, so a network change, a stale reference, a blocked IP,
        // a label or an allow-list edit apply to them too; no reaction while the judgement is not ready.
        let seen = Set(scanned.map { ConnectionKey($0, anyLocalPort: false) })
        let seenAnyPort = Set(scanned.map { ConnectionKey($0, anyLocalPort: true) })
        let recent = recentFlows.sorted { ($0.value.at, $0.key.uuidString) < ($1.value.at, $1.key.uuidString) }
        for (eventID, entry) in recent {
            let event = entry.event
            guard let rule = rules[event.rule] else { continue }
            let anyPort = event.flow.localPort == 0
            guard !(anyPort ? seenAnyPort : seen).contains(ConnectionKey(event.flow, anyLocalPort: anyPort)) else { continue }
            let flow = withFilterHost(event.flow, now: now)
            // The interface the system routes the address through, as the extension found it; the flow's
            // own address, when it had one, must be on it (unknown counts as matching, as in the extension).
            let interface = event.interface.flatMap { name in interfaces.first { $0.name == name } }
            let routeMatches = interface != nil
                && (flow.local.map { InterfaceTable.interface(owning: $0, in: interfaces)?.name == event.interface } ?? true)
            let owner = process(of: event.flow.pid, named: event.process)
            let (status, path, flowAction) = assess(
                flow, rule: rule, interface: interface, routeMatches: routeMatches, process: owner?.name)
            judge(
                flow, id: "filter/\(eventID.uuidString)", rule: rule, interface: interface, interfaceName: event.interface,
                path: path, status: status, dropped: event.verdict == .drop, recent: true, react: ready,
                process: owner, action: flowAction
            )
        }
        if killedFlows.contains(where: { now.timeIntervalSince($0.value) >= Self.recentPeriod }) {
            killedFlows = killedFlows.filter { now.timeIntervalSince($0.value) < Self.recentPeriod }
        }
        leakingRules = leaking
        // A freeze that rests only on dropped connections ends with them; one a connection that went
        // through took part in stays until released the usual ways (label, allow list, network, by hand).
        outcome.released = recentLeakingRules.subtracting(leaking).subtracting(firmLeakingRules)
        recentLeakingRules = recentLeaking
        firmLeakingRules = firmLeakingRules.intersection(leaking).union(firmLeaking)

        if let client, inputs.referenceAllowed, !inputs.paused, action != .off, reported.insert(.proxy(network: network)).inserted {
            outcome.reports.append(.proxyClient(client))
        }

        for (rule, byPID) in grouped {
            for (pid, flows) in byPID {
                grouped[rule]?[pid] = flows.sorted {
                    ($0.flow.remote, $0.flow.remotePort, $0.flow.localPort, $0.id)
                        < ($1.flow.remote, $1.flow.remotePort, $1.flow.localPort, $1.id)
                }
            }
        }
        if appFlows != grouped { appFlows = grouped }

        // A path an app's connection used stays for a while after the connection closes: its list must not
        // change faster than one can read it.
        let active = Set(paths.filter { !$0.value.apps.isEmpty }.keys)
        for (key, value) in paths where active.contains(key) {
            var sighting = pathSightings[key] ?? PathSighting(apps: [], autoLeak: false, lastSeen: now)
            sighting.apps.formUnion(value.apps)
            sighting.autoLeak = sighting.autoLeak || value.autoLeak
            sighting.lastSeen = now
            pathSightings[key] = sighting
        }
        // A clock that went back keeps the sighting (it is not older than now).
        pathSightings = pathSightings.filter { now.timeIntervalSince($0.value.lastSeen) < Self.pathRetention }
        for (key, sighting) in pathSightings where paths[key] == nil { paths[key] = ([], sighting.autoLeak) }
        for reference in live where paths[reference] == nil { paths[reference] = ([], false) }
        for key in labels.keys where paths[key] == nil { paths[key] = ([], false) }
        let known = paths.map { key, value in
            let sighting = pathSightings[key]
            return KnownPath(
                id: key, label: labels[key], isReference: live.contains(key), autoLeak: value.autoLeak || (sighting?.autoLeak ?? false),
                apps: (sighting?.apps ?? value.apps).sorted(), lastSeen: active.contains(key) ? nil : sighting?.lastSeen,
                isActive: active.contains(key) || sighting == nil
            )
        }.sorted { lhs, rhs in
            if lhs.isReference != rhs.isReference { return lhs.isReference }
            return (interfaceNameCache[lhs.id.interface] ?? lhs.id.interface, lhs.id.fingerprint.display)
                < (interfaceNameCache[rhs.id.interface] ?? rhs.id.interface, rhs.id.fingerprint.display)
        }
        if knownPaths != known { knownPaths = known }
        if proxyClient != client { proxyClient = client }

        if !outcome.isEmpty { onOutcome?(outcome) }
        // Last: sending may change the link's state, which judges again.
        sendSnapshot(inputs, judging, now: now)
    }

    private func fresh(_ key: ProbeKey, now: Date) -> FingerprintState? {
        guard let entry = fingerprints[key], now.timeIntervalSince(entry.at) < Self.lifetime(entry.state) else { return nil }
        return entry.state
    }

    /// `en0 · 192.168.1.1 → * → *`
    private func describe(_ path: PathKey) -> String {
        "\(interfaceNameCache[path.interface] ?? path.interface) · \(path.fingerprint.display)"
    }

    private static func flowID(_ flow: Flow) -> String {
        "\(flow.pid)/\(flow.proto.rawValue)/\(flow.local?.description ?? "*"):\(flow.localPort)>\(flow.remote):\(flow.remotePort)"
    }

    /// The connection's name for a report; a reverse DNS name is marked, the address owner picks it.
    private static func hostText(_ flow: Flow, ptr: String?) -> String? {
        if let host = flow.host { return flow.hostSource == .ptr ? "\(host) (PTR)" : host }
        return ptr.map { "\($0) (PTR)" }
    }

    /// `1.2.3.4:443`, `[2001:db8::1]:443`
    private static func remoteText(_ flow: Flow) -> String {
        flow.remote.isV4 ? "\(flow.remote):\(flow.remotePort)" : "[\(flow.remote)]:\(flow.remotePort)"
    }

    /// What is actually done: without a filter nothing can drop a connection, so "drop" warns.
    private static func effectiveAction(_ reaction: RouteReaction) -> RouteLeakAction {
        switch reaction {
        case .none: .off
        case .notify: .warn
        case .drop: .drop
        case .freeze: .block
        case .kill: .kill
        }
    }

    // MARK: Filter

    /// Activates the extension and turns the filter on.
    /// - Parameter explicit: the user turned the monitor on or asked for the filter; at launch
    ///   (false) a filter the user turned off in System Settings stays off.
    func enableFilter(explicit: Bool) {
        filter?.enable(explicit: explicit)
    }

    /// Monitor turned off (or the user's button): the filter goes off, the extension stays installed.
    func disableFilter() {
        guard let filter else { return }
        writeDrops(force: true)
        lastSnapshot = nil
        filter.disable()
    }

    func uninstallFilter() async {
        guard let filter else { return }
        writeDrops(force: true)
        lastSnapshot = nil
        await filter.uninstall()
    }

    /// Clean quit: the minute's drops go to the journal, and the filter is told protection is off
    /// (it passes everything from now on, as `shutdown()` thaws everything). Waits up to a second
    /// for the extension to take it: the app exits right after, and one-way XPC would lose it.
    func finishFilter() {
        writeDrops(force: true)
        guard let filter else { return }
        finishing = true
        var off = lastSnapshot ?? FilterLink.placeholderSnapshot
        off.enabled = false
        off.sequence += 1
        lastSnapshot = off
        lastSnapshotAt = uptime()
        filter.send(off)
        filter.flush(timeout: Self.quitFlushTimeout)
    }

    /// Every engine tick: the snapshot goes out when it changed or as the heartbeat, and a minute
    /// of dropped connections goes to the journal.
    func heartbeat() {
        domains.saveIfDue(at: uptime(), now: clock())
        guard let inputs = inputs?(), inputs.config.routeMonitor else { return }
        writeDrops(force: false)
        guard filter != nil, !finishing else { return }
        sendSnapshot(inputs, judging(inputs), now: clock())
    }

    /// The filter's snapshot, from the same judgement the monitor's own statuses come from.
    private func makeSnapshot(_ inputs: Inputs, _ judging: Judging, now: Date) -> FilterSnapshot {
        var known: [FingerprintKey: FingerprintState] = [:]
        for key in fingerprints.keys where key.network == judging.network {
            if let state = fresh(key, now: now) { known[FingerprintKey(interface: key.interface, address: key.address)] = state }
        }
        let config = inputs.config
        return FilterSnapshot(
            enabled: config.routeMonitor && !inputs.paused && judging.ready, action: config.routeLeakAction,
            hold: config.routeHoldUntilKnown, rules: config.apps, targets: targets, context: judging.context,
            fingerprints: known, interfaces: judging.interfaces, networkID: judging.network,
            sequence: lastSnapshot?.sequence ?? 0, processRules: config.routeProcessRules
        )
    }

    /// Sends the snapshot when it differs from the last one or the heartbeat is due. Nothing after
    /// the quit snapshot.
    private func sendSnapshot(_ inputs: Inputs, _ judging: Judging, now: Date) {
        guard let filter, !finishing else { return }
        var snapshot = makeSnapshot(inputs, judging, now: now)
        let at = uptime()
        if snapshot == lastSnapshot, let last = lastSnapshotAt, Self.within(Self.snapshotHeartbeat, from: last, to: at) { return }
        snapshot.sequence += 1
        lastSnapshot = snapshot
        lastSnapshotAt = at
        filter.send(snapshot)
    }

    /// `to` is less than `period` after `from`. A clock that went back counts as the period being over.
    private static func within(_ period: TimeInterval, from: TimeInterval, to: TimeInterval) -> Bool {
        let elapsed = to - from
        return elapsed >= 0 && elapsed < period
    }


    private func filterStateChanged(_ state: FilterLinkState) {
        guard filterState != state else { return }
        filterState = state
        // "drop" works only while the filter runs.
        evaluate()
    }

    /// Flows the filter decided. Each is shown until the scan has it, or for a minute; a dropped one
    /// counts towards the minute's journal entry.
    private func filterFlows(_ events: [FilterFlowEvent]) {
        guard let inputs = inputs?(), inputs.config.routeMonitor else { return }
        let now = clock()
        let names = Dictionary(inputs.config.apps.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        for event in events {
            if let host = event.flow.host, let source = event.flow.hostSource {
                remember(host, source, for: HostKey(pid: event.flow.pid, remote: event.flow.remote, remotePort: event.flow.remotePort), now: now)
            }
            recentFlows[event.id] = (event, now)
            guard event.verdict == .drop, let name = names[event.rule] else { continue }
            let host = withFilterHost(event.flow, now: now).host ?? event.flow.remote.description
            drops[DropKey(target: name, host: host), default: 0] += 1
            if dropsSince == nil { dropsSince = uptime() }
        }
        if recentFlows.count > Self.recentLimit {
            let oldest = recentFlows.sorted { $0.value.at < $1.value.at }.prefix(recentFlows.count - Self.recentLimit)
            for (id, _) in oldest { recentFlows[id] = nil }
        }
        evaluate(adding: droppedOutcome(force: false))
    }

    /// Domains the filter learned after deciding (SNI, DNS answers): they name the matching connections
    /// of the scan, and the allow list sees them.
    private func filterHostNames(_ events: [FilterHostEvent]) {
        guard isEnabled else { return }
        let now = clock()
        for event in events {
            remember(event.host, event.source, for: HostKey(pid: event.pid, remote: event.remote, remotePort: event.remotePort), now: now)
        }
        evaluate()
    }

    /// The filter holds a flow until this fingerprint arrives: probed out of turn (ahead of the
    /// queue, within the same limit), answered whether it is known or failed, cached like any other.
    private func filterProbe(_ request: ProbeRequest) {
        guard let inputs = inputs?(), inputs.config.routeMonitor, let network = networkKey?.id else { return }
        let key = ProbeKey(network: network, interface: request.interface, address: request.address)
        if let state = fresh(key, now: clock()) {
            filter?.sendProbeResult(request, state)
            return
        }
        probeAnswers[key, default: []].insert(request)
        guard urgentProbing.insert(key).inserted else { return }
        let prober = dependencies.prober
        let limiter = probeLimiter
        let depth = inputs.config.routeProbeDepth
        launch { [weak self] in
            await limiter.acquire(urgent: true)
            // A probe from the queue may have answered meanwhile.
            let cached = await self?.cachedFingerprint(key)
            let state = if let cached {
                cached
            } else {
                Task.isCancelled ? FingerprintState.unknown : await prober.fingerprint(to: key.address, depth: depth)
            }
            await limiter.release()
            await self?.finishUrgentProbe(key, state, cached: cached != nil)
        }
    }

    private func cachedFingerprint(_ key: ProbeKey) -> FingerprintState? {
        fresh(key, now: clock())
    }

    private func finishUrgentProbe(_ key: ProbeKey, _ state: FingerprintState, cached: Bool) {
        urgentProbing.remove(key)
        // Nothing to say (cancelled, another network): the filter's wait runs out to "undetermined".
        defer { probeAnswers[key] = nil }
        guard cached else { return store(key, state) }
        guard !Task.isCancelled, isEnabled, key.network == networkKey?.id else { return }
        for request in probeAnswers[key] ?? [] { filter?.sendProbeResult(request, state) }
    }

    private func remember(_ host: String, _ source: HostSource, for key: HostKey, now: Date) {
        if filterHosts.count >= Self.cacheLimit, filterHosts[key] == nil {
            filterHosts = filterHosts.filter { now.timeIntervalSince($0.value.at) < Self.hostPeriod }
            if filterHosts.count >= Self.cacheLimit, let oldest = filterHosts.min(by: { $0.value.at < $1.value.at }) {
                filterHosts[oldest.key] = nil
            }
        }
        filterHosts[key] = (host, source, now)
    }

    /// The flow with the domain the filter learned for it, when it has none of its own.
    private func withFilterHost(_ flow: Flow, now: Date) -> Flow {
        guard flow.host == nil,
              let known = filterHosts[HostKey(pid: flow.pid, remote: flow.remote, remotePort: flow.remotePort)],
              now.timeIntervalSince(known.at) < Self.hostPeriod
        else { return flow }
        return Flow(
            pid: flow.pid, proto: flow.proto, local: flow.local, localPort: flow.localPort,
            remote: flow.remote, remotePort: flow.remotePort, host: known.host, hostSource: known.source
        )
    }

    private func forgetOldFilterData(now: Date) {
        if recentFlows.contains(where: { now.timeIntervalSince($0.value.at) >= Self.recentPeriod }) {
            recentFlows = recentFlows.filter { now.timeIntervalSince($0.value.at) < Self.recentPeriod }
        }
    }

    /// The minute's dropped connections, once the minute is over (or right away with `force`).
    private func droppedOutcome(force: Bool) -> Outcome {
        var outcome = Outcome()
        guard let since = dropsSince, force || !Self.within(Self.dropWindow, from: since, to: uptime()) else { return outcome }
        outcome.dropped = drops.map { DroppedCount(target: $0.key.target, host: $0.key.host, count: $0.value) }
            .sorted { ($0.target, $0.host) < ($1.target, $1.host) }
        drops = [:]
        dropsSince = nil
        return outcome
    }

    private func writeDrops(force: Bool) {
        let outcome = droppedOutcome(force: force)
        if !outcome.isEmpty { onOutcome?(outcome) }
    }

    // MARK: Domain history

    /// Forgets one app's domains, or all of them when `app` is nil; written right away.
    func clearDomainHistory(app: UUID?) {
        domains.clear(app: app, at: uptime())
    }

    // MARK: Tests

    /// Lets the next `update` scan regardless of the cadence.
    func resetCadence() {
        lastScan = .distantPast
    }

    /// Waits for the scan in flight, if any, to be applied.
    func waitForScan() async {
        await scanTask?.value
    }

    /// Waits until no background work is left (scans, reference, probes, lookups).
    func settle() async {
        while let task = tasks.values.first {
            await task.value
        }
    }

    var probesInFlight: Int { probing.count + urgentProbing.count }
}

/// Lets at most `limit` callers between `acquire` and `release`; the rest wait in order,
/// urgent ones ahead of the others.
actor Limiter {
    private let limit: Int
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// The first `urgentWaiting` of `waiting` are urgent.
    private var urgentWaiting = 0

    init(_ limit: Int) {
        self.limit = limit
    }

    func acquire(urgent: Bool = false) async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { continuation in
            if urgent {
                waiting.insert(continuation, at: urgentWaiting)
                urgentWaiting += 1
            } else {
                waiting.append(continuation)
            }
        }
    }

    /// Hands the slot to the next waiter, if any.
    func release() {
        if waiting.isEmpty {
            running -= 1
        } else {
            if urgentWaiting > 0 { urgentWaiting -= 1 }
            waiting.removeFirst().resume()
        }
    }
}
