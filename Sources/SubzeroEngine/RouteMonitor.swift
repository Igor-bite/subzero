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

    public init(id: String, flow: Flow, interface: String?, key: PathKey?, status: RouteStatus, ptrName: String?) {
        self.id = id
        self.flow = flow
        self.interface = interface
        self.key = key
        self.status = status
        self.ptrName = ptrName
    }
}

/// A path of the current network: a reference of the IP check, a labelled one, or one apps use.
public struct KnownPath: Identifiable, Equatable, Sendable {
    public let id: PathKey
    /// The user's label in the current network.
    public let label: PathLabel?
    /// The IP check goes this way.
    public let isReference: Bool
    /// Connections on it count as going around the VPN without a label (tunnel reference, physical interface).
    public let autoLeak: Bool
    /// Protected apps with connections on it right now.
    public let apps: [String]

    public init(id: PathKey, label: PathLabel?, isReference: Bool, autoLeak: Bool, apps: [String]) {
        self.id = id
        self.label = label
        self.isReference = isReference
        self.autoLeak = autoLeak
        self.apps = apps
    }
}

/// Watches the connections of protected apps and judges their paths (libproc source, no filter).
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
        case leak(app: String, host: String?, remote: String, path: String, action: RouteLeakAction)
        case otherPath(app: String, path: String)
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

        var isEmpty: Bool { reports.isEmpty && freeze.isEmpty && kill.isEmpty && !resolve }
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
    static let cachePeriod: TimeInterval = 600
    /// A failed probe is retried sooner than a good fingerprint expires.
    static let failedCachePeriod: TimeInterval = 60
    static let referencePeriod: TimeInterval = 600
    static let probeLimit = 4
    static let lookupLimit = 2
    static let cacheLimit = 4096
    /// Name for a proxy client seen by its signs only (same as `routeStatus` uses for fake IPs).
    static let unnamedClient = ProxyClients.unnamed

    // MARK: Published (GuardEngine forwards these)

    private(set) var appFlows: [UUID: [Int32: [FlowStatus]]] = [:]
    private(set) var knownPaths: [KnownPath] = []
    private(set) var proxyClient: String?
    private(set) var networkKey: NetworkKey?

    // MARK: Wiring

    /// Current settings and verdict; nil when the engine is not running.
    @ObservationIgnored var inputs: (@MainActor () -> Inputs?)?
    @ObservationIgnored var onOutcome: (@MainActor (Outcome) -> Void)?
    @ObservationIgnored var onNetworkChange: (@MainActor () -> Void)?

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
    @ObservationIgnored private var scan: Scan?
    @ObservationIgnored private var owners: [Int32: UUID] = [:]
    @ObservationIgnored private var runningClient: String?
    @ObservationIgnored private var interfaceNames: [String: String] = [:]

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
    /// Connections already answered with a kill.
    @ObservationIgnored private var killedFlows: Set<String> = []
    /// Rules with at least one connection judged "around the VPN" in the last evaluation.
    @ObservationIgnored private(set) var leakingRules: Set<UUID> = []

    init(dependencies: RouteDependencies) {
        self.dependencies = dependencies
    }

    private var isEnabled: Bool { inputs?()?.config.routeMonitor == true }

    // MARK: Entry points

    /// On the reconcile cadence: scans the connections of `owners` (pid → rule) at most every 1.9 s.
    /// - Parameter processes: the full process list, for spotting proxy clients.
    func update(owners: [Int32: UUID], processes: [ProcessRecord]) {
        guard let inputs = inputs?(), inputs.config.routeMonitor else { return }
        let now = Date()
        guard scanTask == nil, now.timeIntervalSince(lastScan) >= Self.scanInterval else { return }
        lastScan = now
        sequence += 1
        let number = sequence
        let client = ProxyClients.runningClient(in: processes, extra: inputs.config.routeProxyClients)
        let environment = dependencies.environment
        let source = dependencies.flows
        let pids = Set(owners.keys)
        let reuseKey = keyReadAt.map { now.timeIntervalSince($0) < Self.networkKeyPeriod } ?? false
        if !reuseKey { keyReadAt = now }
        let known = reuseKey ? lastReadKey : nil
        scanTask = launch { [weak self] in
            let scan = await Self.read(environment: environment, source: source, pids: pids, known: known)
            await self?.finishScan(scan, owners: owners, client: client, sequence: number)
        }
    }

    /// After an IP check: (re)builds the reference paths when the verdict is "allowed"
    /// and they are missing, older than 10 minutes or from before a network change.
    func checkCompleted() {
        guard let inputs = inputs?(), inputs.config.routeMonitor, inputs.referenceAllowed, referenceTask == nil else { return }
        if let at = referenceAt, !referenceStale, Date().timeIntervalSince(at) < Self.referencePeriod { return }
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
        lastScan = .distantPast
        lastReadKey = nil
        keyReadAt = nil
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
        reported = []
        killedFlows = []
        leakingRules = []
        if !appFlows.isEmpty { appFlows = [:] }
        if !knownPaths.isEmpty { knownPaths = [] }
        if proxyClient != nil { proxyClient = nil }
        if networkKey != nil { networkKey = nil }
    }

    #if DEBUG
    /// Fixed published state for UI snapshots.
    func debugApply(appFlows: [UUID: [Int32: [FlowStatus]]], knownPaths: [KnownPath], proxyClient: String?, networkKey: NetworkKey?) {
        self.appFlows = appFlows
        self.knownPaths = knownPaths
        self.proxyClient = proxyClient
        self.networkKey = networkKey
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

    /// A probe for a connection's destination. When its turn comes it runs only if the latest scan
    /// still has a connection there: a queue left over from a burst of connections drains for free.
    private func requestProbe(_ key: ProbeKey, depth: Int) {
        guard probing.insert(key).inserted else { return }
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

    private func stillWanted(_ key: ProbeKey) -> Bool {
        key.network == networkKey?.id && scan?.flows.contains { $0.remote == key.address } == true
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

    private func finishScan(_ result: Scan, owners: [Int32: UUID], client: String?, sequence number: Int) {
        scanTask = nil
        guard !Task.isCancelled, isEnabled else { return }
        lastReadKey = result.key
        guard adopt(result.key, sequence: number) else { return }
        scan = result
        scanNumber = number
        self.owners = owners
        runningClient = client
        for interface in result.interfaces { interfaceNames[interface.key] = interface.name }
        evaluate()
    }

    private func finishReference(_ key: NetworkKey, _ probes: [ReferenceProbe], sequence number: Int, generation: Int) {
        referenceTask = nil
        // Built without a gateway (Wi-Fi drop, wake): it says nothing about the network that comes back.
        if key.isNone, let current = networkKey, !current.isNone { return }
        guard !Task.isCancelled, isEnabled, adopt(key, sequence: number) else { return }
        // A change during the build leaves the reference stale: the next allowed check builds it again.
        if generation == staleGeneration { referenceStale = false }
        referenceNumber = number
        let now = Date()
        var paths: [PathKey] = []
        for probe in probes where probe.state != .unknown {
            fingerprints[ProbeKey(network: key.id, interface: probe.interface.key, address: probe.address)] = (probe.state, now)
            interfaceNames[probe.interface.key] = probe.interface.name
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
        // A probe that started in another network says nothing about this one.
        guard !Task.isCancelled, isEnabled, key.network == networkKey?.id, state != .unknown else { return }
        if fingerprints.count >= Self.cacheLimit { pruneFingerprints(now: Date()) }
        fingerprints[key] = (state, Date())
        evaluate()
    }

    private func finishName(_ ip: IPAddress, _ name: String?) {
        naming.remove(ip)
        guard !Task.isCancelled, isEnabled else { return }
        let now = Date()
        if names.count >= Self.cacheLimit { names = names.filter { now.timeIntervalSince($0.value.at) < Self.cachePeriod } }
        let changed = names[ip]?.name != name
        names[ip] = (name, now)
        if changed { evaluate() }
    }

    /// Takes the network a background read saw. A different network than the current one
    /// resets everything tied to it (reference, fingerprints) and tells the engine.
    /// No gateway (a Wi-Fi drop, a wake) is not a network of its own: the last one stays, and the
    /// next gateway is compared with it, so A → none → A changes nothing.
    /// Returns false for a read older than the one that set the current network.
    private func adopt(_ key: NetworkKey, sequence number: Int) -> Bool {
        if key.isNone, networkKey != nil { return true }
        if let current = networkKey, current.id == key.id {
            adoptedSequence = max(adoptedSequence, number)
            return true
        }
        guard number > adoptedSequence else { return false }
        // The first gateway after a start without one is where we are, not a change.
        let changed = networkKey.map { !$0.isNone } ?? false
        networkKey = key
        adoptedSequence = number
        if changed {
            references = []
            referenceAt = nil
            fingerprints = [:]
            killedFlows = []
            onNetworkChange?()
        }
        return true
    }

    private func pruneFingerprints(now: Date) {
        fingerprints = fingerprints.filter { now.timeIntervalSince($0.value.at) < Self.lifetime($0.value.state) }
    }

    private static func lifetime(_ state: FingerprintState) -> TimeInterval {
        state == .failed ? failedCachePeriod : cachePeriod
    }

    // MARK: Judging

    /// Re-judges the last scan against the current reference, labels, cache and settings,
    /// publishes the result and hands new findings to the engine.
    func evaluate(adding pending: Outcome = Outcome()) {
        guard let inputs = inputs?(), inputs.config.routeMonitor else { return }
        var outcome = pending
        let config = inputs.config
        let now = Date()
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
            if live.count < references.count, !referenceStale { markReferenceStale() }
        }
        // While the reference is stale or being rebuilt, connections are «checking»: no leak, no other path.
        let active = referenceStale ? [] : live
        let ready = inputs.referenceAllowed && !active.isEmpty
        if ready, !referenceReady || resolvePending {
            outcome.resolve = true
            resolvePending = false
        }
        referenceReady = ready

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
            allowed: config.routeAllowed, proxyInterfaces: proxyInterfaces
        )
        let rules = Dictionary(config.apps.filter(\.enabled).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let action = config.routeLeakAction

        var grouped: [UUID: [Int32: [FlowStatus]]] = [:]
        var paths: [PathKey: (apps: Set<String>, autoLeak: Bool)] = [:]
        var liveFlows = Set<String>()
        var leaking = Set<UUID>()

        for flow in scan?.flows ?? [] {
            guard let ruleID = owners[flow.pid], let rule = rules[ruleID] else { continue }
            let id = Self.flowID(flow)
            liveFlows.insert(id)
            let interface = flow.local.flatMap { InterfaceTable.interface(owning: $0, in: interfaces) }
            let routeMatches = interface != nil && scan?.routes[flow.remote] == interface?.name
            let probeKey = interface.map { ProbeKey(network: network, interface: $0.key, address: flow.remote) }
            let fingerprint = probeKey.flatMap { fresh($0, now: now) } ?? .unknown
            let status = routeStatus(
                flow: flow, interface: interface, routeMatchesFlow: routeMatches, fingerprint: fingerprint,
                appAllowed: rule.routeAllowed, context: context
            )
            var path: PathKey?
            if case .known(let known) = fingerprint, let interface { path = PathKey(interface: interface.key, fingerprint: known) }

            // An automatic leak is decided without a fingerprint, but it is still taken so the path can be labelled.
            if fingerprint == .unknown, routeMatches, let probeKey, status == .checking || status == .leak(auto: true) {
                requestProbe(probeKey, depth: config.routeProbeDepth)
            }
            // A PTR query goes out through the system resolver: only while the IP check passes and protection is on.
            let ptr = flow.host == nil && status != .local
                ? name(of: flow.remote, now: now, lookUp: inputs.referenceAllowed && !inputs.paused) : nil

            grouped[ruleID, default: [:]][flow.pid, default: []].append(
                FlowStatus(id: id, flow: flow, interface: interface?.name, key: path, status: status, ptrName: ptr)
            )
            if let path {
                paths[path, default: ([], false)].apps.insert(rule.name)
                if status == .leak(auto: true) { paths[path]?.autoLeak = true }
            }
            if case .proxyClient(let name) = status, client == nil { client = name }
            if case .leak = status { leaking.insert(ruleID) }

            let reaction = routeReaction(status, action: action, canDrop: false)
            guard !inputs.paused, reaction != .none else { continue }
            switch status {
            case .leak(let auto):
                // A labelled path once per app and path; the automatic rule once per app and interface.
                let key: ReportKey? = auto
                    ? interface.map { .autoLeak(ruleID, interface: $0.key, network: network) }
                    : path.map { .leak(ruleID, $0, network: network) }
                if let key, reported.insert(key).inserted {
                    outcome.reports.append(.leak(
                        app: rule.name, host: Self.hostText(flow, ptr: ptr), remote: Self.remoteText(flow),
                        path: path.map(describe) ?? interface?.name ?? "?", action: Self.effectiveAction(reaction)
                    ))
                }
                if reaction == .freeze { outcome.freeze.insert(ruleID) }
                if reaction == .kill, killedFlows.insert(id).inserted { outcome.kill.insert(ruleID) }
            case .otherPath:
                if let path, reported.insert(.path(ruleID, path, network: network)).inserted {
                    outcome.reports.append(.otherPath(app: rule.name, path: describe(path)))
                }
            default:
                break
            }
        }
        killedFlows.formIntersection(liveFlows)
        leakingRules = leaking

        if let client, inputs.referenceAllowed, !inputs.paused, action != .off, reported.insert(.proxy(network: network)).inserted {
            outcome.reports.append(.proxyClient(client))
        }

        for (rule, byPID) in grouped {
            for (pid, flows) in byPID {
                grouped[rule]?[pid] = flows.sorted {
                    ($0.flow.remote, $0.flow.remotePort, $0.flow.localPort) < ($1.flow.remote, $1.flow.remotePort, $1.flow.localPort)
                }
            }
        }
        if appFlows != grouped { appFlows = grouped }

        for reference in live where paths[reference] == nil { paths[reference] = ([], false) }
        for key in labels.keys where paths[key] == nil { paths[key] = ([], false) }
        let known = paths.map { key, value in
            KnownPath(id: key, label: labels[key], isReference: live.contains(key), autoLeak: value.autoLeak, apps: value.apps.sorted())
        }.sorted { lhs, rhs in
            if lhs.isReference != rhs.isReference { return lhs.isReference }
            return (interfaceNames[lhs.id.interface] ?? lhs.id.interface, lhs.id.fingerprint.display)
                < (interfaceNames[rhs.id.interface] ?? rhs.id.interface, rhs.id.fingerprint.display)
        }
        if knownPaths != known { knownPaths = known }
        if proxyClient != client { proxyClient = client }

        if !outcome.isEmpty { onOutcome?(outcome) }
    }

    private func fresh(_ key: ProbeKey, now: Date) -> FingerprintState? {
        guard let entry = fingerprints[key], now.timeIntervalSince(entry.at) < Self.lifetime(entry.state) else { return nil }
        return entry.state
    }

    /// `en0 · 192.168.1.1 → * → *`
    private func describe(_ path: PathKey) -> String {
        "\(interfaceNames[path.interface] ?? path.interface) · \(path.fingerprint.display)"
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

    var probesInFlight: Int { probing.count }
}

/// Lets at most `limit` callers between `acquire` and `release`; the rest wait in order.
actor Limiter {
    private let limit: Int
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(_ limit: Int) {
        self.limit = limit
    }

    func acquire() async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Hands the slot to the next waiter, if any.
    func release() {
        if waiting.isEmpty {
            running -= 1
        } else {
            waiting.removeFirst().resume()
        }
    }
}
