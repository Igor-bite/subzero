import Darwin
import Foundation
import Synchronization
import Testing
import SubzeroCore
@testable import SubzeroEngine
import SubzeroSystem

// The route monitor with a content filter: a fake `FilterControlling` records what the engine sends
// and plays the extension's events. Same fixture as `RouteMonitorTests`: the reference path is the
// tunnel utun10 (10.8.1.2); en0 (192.168.1.10) is the physical interface.

@MainActor
private final class FakeFilter: FilterControlling {
    var state: FilterLinkState {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    var onStateChange: (@MainActor (FilterLinkState) -> Void)?
    var onFlowEvents: (@MainActor ([FilterFlowEvent]) -> Void)?
    var onHostEvents: (@MainActor ([FilterHostEvent]) -> Void)?
    var onProbeRequest: (@MainActor (ProbeRequest) -> Void)?

    /// What `enable()` leads to: `.running`, or a state stuck on the way (approval, permission).
    private let stateWhenOn: FilterLinkState
    private(set) var calls: [String] = []
    private(set) var snapshots: [FilterSnapshot] = []
    private(set) var probeResults: [ProbeResult] = []
    /// Each `flush`: its timeout and the last snapshot sent before it.
    private(set) var flushes: [(timeout: TimeInterval, last: FilterSnapshot?)] = []

    init(whenOn: FilterLinkState = .running) {
        state = .off
        stateWhenOn = whenOn
    }

    /// `explicit` of each `enable`.
    private(set) var explicitEnables: [Bool] = []

    func enable(explicit: Bool) {
        calls.append("enable")
        explicitEnables.append(explicit)
        state = stateWhenOn
    }

    func disable() {
        calls.append("disable")
        state = .off
    }

    func uninstall() async {
        calls.append("uninstall")
        state = .off
    }

    func send(_ snapshot: FilterSnapshot) {
        snapshots.append(snapshot)
    }

    func sendProbeResult(_ request: ProbeRequest, _ state: FingerprintState) {
        probeResults.append(ProbeResult(request: request, state: state))
    }

    func flush(timeout: TimeInterval) {
        flushes.append((timeout, snapshots.last))
    }

    var last: FilterSnapshot? { snapshots.last }
}

private struct FakeProbe: NetworkProbing {
    let result: NetworkSnapshot
    func snapshot(includeIPv6: Bool, includeDNS: Bool) async -> NetworkSnapshot { result }
}

private final class FakeProcesses: ProcessControlling {
    private let state: Mutex<(records: [ProcessRecord], signals: [(Int32, Set<Int32>)])>

    init(_ records: [ProcessRecord]) {
        state = Mutex((records, []))
    }

    func snapshot(includeInterpreterArguments: Bool) -> [ProcessRecord] {
        state.withLock { $0.records }
    }

    @discardableResult
    func send(_ signal: Int32, to pids: Set<Int32>) -> Int {
        state.withLock { $0.signals.append((signal, pids)) }
        return pids.count
    }

    func pids(sent signal: Int32) -> Set<Int32> {
        state.withLock { $0.signals.filter { $0.0 == signal }.reduce(into: Set()) { $0.formUnion($1.1) } }
    }

    var stopped: Set<Int32> {
        state.withLock { state in
            var result = Set<Int32>()
            for (signal, pids) in state.signals {
                if signal == SIGSTOP { result.formUnion(pids) }
                if signal == SIGCONT { result.subtract(pids) }
            }
            return result
        }
    }
}

private final class FakeFlows: FlowSource {
    private let state: Mutex<[Flow]>

    init(_ flows: [Flow]) {
        state = Mutex(flows)
    }

    func set(_ flows: [Flow]) {
        state.withLock { $0 = flows }
    }

    func flows(for pids: Set<Int32>) async -> [Flow] {
        state.withLock { $0.filter { pids.contains($0.pid) } }
    }
}

/// Answers per address (default: the reference fingerprint) and counts calls.
private final class FakeProber: PathProbing {
    private let answers: [IPAddress: FingerprintState]
    private let calls = Mutex<[IPAddress]>([])

    init(_ answers: [IPAddress: FingerprintState] = [:]) {
        self.answers = answers
    }

    func fingerprint(to target: IPAddress, depth: Int) async -> FingerprintState {
        calls.withLock { $0.append(target) }
        return answers[target] ?? .known(silentPath)
    }

    func count(_ address: IPAddress) -> Int { calls.withLock { $0.filter { $0 == address }.count } }
}

/// Holds every probe but the reference's until `open()`; records the order it was asked in.
private final class HoldingProber: PathProbing {
    private let state = Mutex<(calls: [IPAddress], open: Bool, waiting: [CheckedContinuation<Void, Never>])>(([], false, []))

    func fingerprint(to target: IPAddress, depth: Int) async -> FingerprintState {
        guard target != referenceAddress else { return .known(silentPath) }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { state -> Bool in
                state.calls.append(target)
                if state.open { return true }
                state.waiting.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
        return .known(silentPath)
    }

    /// Lets the longest-held probe finish; the others stay held.
    func releaseOne() {
        let continuation = state.withLock { $0.waiting.isEmpty ? nil : $0.waiting.removeFirst() }
        continuation?.resume()
    }

    func open() {
        let waiting = state.withLock { state in
            state.open = true
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting { continuation.resume() }
    }

    var calls: [IPAddress] { state.withLock { $0.calls } }
    var held: Int { state.withLock { $0.waiting.count } }
}

private final class FakeEnvironment: RouteEnvironment {
    private let routes: [IPAddress: String]
    private let names: [IPAddress: String]
    private let network = Mutex(networkA)

    init(routes: [IPAddress: String], names: [IPAddress: String] = [:]) {
        self.routes = routes
        self.names = names
    }

    func interfaces() -> [NetInterface] { [utun10, en0] }
    func routeInterface(for remote: IPAddress, in interfaces: [NetInterface]) -> String? { routes[remote] ?? "utun10" }
    func networkKey() -> NetworkKey { network.withLock { $0 } }
    func setNetwork(_ key: NetworkKey) { network.withLock { $0 = key } }
    func resolve(_ host: String) async -> [IPAddress] { [referenceAddress] }
    func reverseName(_ ip: IPAddress) async -> String? { names[ip] }
}

/// Keeps the domain history in memory and counts the saves.
private final class FakeDomainStore: DomainHistoryStoring {
    private let state: Mutex<(history: DomainHistory, saves: Int)>

    init(_ history: DomainHistory = DomainHistory()) {
        state = Mutex((history, 0))
    }

    func load() -> DomainHistory { state.withLock { $0.history } }

    func save(_ history: DomainHistory) throws {
        state.withLock {
            $0.history = history
            $0.saves += 1
        }
    }

    var saved: DomainHistory { state.withLock { $0.history } }
    var saves: Int { state.withLock { $0.saves } }
}

// MARK: - Fixture

private let silentPath = PathFingerprint(hops: [.silent, .silent, .silent])
private let directPath = PathFingerprint(hops: [
    .address(IPAddress("192.168.1.1")!), .address(IPAddress("10.222.11.254")!), .address(IPAddress("10.11.12.163")!),
])
private let referenceAddress = IPAddress("104.16.1.1")!
private let networkA = NetworkKey(gateway: "192.168.1.1", gatewayMAC: "aa:bb:cc:dd:ee:01")
private let networkB = NetworkKey(gateway: "192.168.7.1", gatewayMAC: "aa:bb:cc:dd:ee:07")
private let utun10 = NetInterface(
    name: "utun10", kind: .tunnel, addresses: [IPAddress("10.8.1.2")!], networks: [IPNetwork("10.8.1.2/32")!]
)
private let en0 = NetInterface(
    name: "en0", kind: .physical, addresses: [IPAddress("192.168.1.10")!], networks: [IPNetwork("192.168.1.0/24")!]
)
private let tunnelReference = PathKey(interface: utun10.key, fingerprint: silentPath)
private let leakRemote = IPAddress("77.88.55.88")!
private let otherRemote = IPAddress("93.184.216.34")!
private let githubRemote = IPAddress("140.82.112.21")!

private let cursorPath = "/Applications/Cursor.app"
private let cursorProcesses = [
    ProcessRecord(pid: 9001, ppid: 1, name: "Cursor", path: "\(cursorPath)/Contents/MacOS/Cursor"),
    ProcessRecord(pid: 9002, ppid: 9001, name: "zsh", path: "/bin/zsh"),
]

private func flow(_ pid: Int32, to remote: IPAddress, via interface: NetInterface = utun10, port: UInt16 = 50_000) -> Flow {
    Flow(
        pid: pid, proto: .tcp, local: interface.addresses[0], localPort: port,
        remote: remote, remotePort: 443, host: nil, hostSource: nil
    )
}

/// Cursor goes to `leakRemote` through en0: around the tunnel reference.
private func leakFlow() -> Flow { flow(9001, to: leakRemote, via: en0) }

/// A flow as the filter sees it when deciding: no local address or port yet.
private func newFlow(_ pid: Int32, to remote: IPAddress, host: String? = nil, source: HostSource? = nil) -> Flow {
    Flow(pid: pid, proto: .tcp, local: nil, localPort: 0, remote: remote, remotePort: 443, host: host, hostSource: source)
}

private let allowedIP: NetworkSnapshot = {
    let address = IPAddress("185.10.10.10")!
    return NetworkSnapshot(ipv4: .agreed(address, votes: 3), ipv6: .none, countries: [address: "NL"])
}()

@MainActor
private final class Rig {
    let engine: GuardEngine
    let processes: FakeProcesses
    let filter: FakeFilter
    let environment: FakeEnvironment
    let flows: FakeFlows
    var events: [GuardEvent] = []
    /// Seconds the monitor's clocks (wall and uptime) are ahead of the real ones.
    var offset: TimeInterval = 0
    /// Seconds only the wall clock is moved by (a clock step).
    var wallStep: TimeInterval = 0

    init(
        flows: [Flow], prober: any PathProbing = FakeProber(), monitor: Bool = true, action: RouteLeakAction = .warn,
        filter: FakeFilter = FakeFilter(), routes: [IPAddress: String] = [leakRemote: "en0"],
        names: [IPAddress: String] = [:], domains: FakeDomainStore? = nil
    ) {
        processes = FakeProcesses(cursorProcesses)
        self.filter = filter
        environment = FakeEnvironment(routes: routes, names: names)
        self.flows = FakeFlows(flows)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("subzero-filter-\(UUID())")
        engine = GuardEngine(
            store: ConfigStore(url: url.appendingPathComponent("config.json")), defaults: nil,
            probe: FakeProbe(result: allowedIP), processes: processes, safari: nil, journal: nil, observesSystem: false,
            routes: RouteDependencies(
                flows: self.flows, prober: prober, environment: environment,
                labels: PathLabelStore(url: url.appendingPathComponent("labels.json")), filter: filter, domains: domains
            )
        )
        var config = GuardConfig()
        config.allowedCountries = ["NL"]
        config.apps = [AppRule(name: "Cursor", kind: .bundle(path: cursorPath))]
        config.checkIPv6 = false
        config.dnsCheck = .off
        config.routeMonitor = monitor
        config.routeLeakAction = action
        engine.config = config
        engine.onEvent = { [unowned self] in self.events.append($0) }
        engine.routes.clock = { [unowned self] in Date().addingTimeInterval(self.offset + self.wallStep) }
        let uptime = engine.routes.uptime
        engine.routes.uptime = { [unowned self] in uptime() + self.offset }
    }

    var cursor: UUID { engine.config.apps[0].id }

    /// Start, check the IP, wait for the reference and the first scan with everything it started.
    func start() async {
        engine.start()
        await engine.checkNow()
        await engine.settleRoutes()
    }

    /// One more scan (as on the reconcile cadence), with its probes and lookups.
    func tick() async {
        await engine.scanRoutesNow()
        await engine.settleRoutes()
    }

    func status(_ pid: Int32, _ remote: IPAddress) -> FlowStatus? {
        engine.appFlows.values.compactMap { $0[pid] }.joined().first { $0.flow.remote == remote }
    }

    /// The extension reports a flow it decided.
    func decided(_ flow: Flow, _ status: RouteStatus, _ verdict: FilterVerdict, via interface: String? = "en0") {
        filter.onFlowEvents?([FilterFlowEvent(
            id: UUID(), at: Date(), pid: flow.pid, rule: cursor, flow: flow, interface: interface, status: status,
            verdict: verdict, held: false
        )])
    }

    var routeEvents: [GuardEvent] {
        events.filter {
            switch $0 {
            case .routeLeak, .routeUnknownPath, .proxyClient: true
            default: false
            }
        }
    }

    /// Actions of the leaks in the journal: `.drop` reads «Соединение сброшено.».
    var leakActions: [RouteLeakAction] {
        engine.journal.entries.compactMap { if case .routeLeak(_, _, _, _, let action) = $0.event { action } else { nil } }
    }

    var killCount: Int { events.filter { $0 == .killed(apps: ["Cursor"], cause: .routeLeak) }.count }

    var dropJournal: [JournalEvent] {
        engine.journal.entries.map(\.event).filter { if case .routeDropped = $0 { true } else { false } }
    }
}

@MainActor
private func until(_ condition: @MainActor () -> Bool) async {
    for _ in 0..<400 where !condition() {
        try? await Task.sleep(for: .milliseconds(5))
    }
}

// MARK: - Tests

/// The snapshot carries the monitor's own judgement: run through the filter's decision, every
/// connection gets the status the UI shows. Unchanged, it goes again only as the 3 s heartbeat.
@MainActor
@Test func snapshotSentAfterEvaluate() async throws {
    let rig = Rig(flows: [flow(9001, to: githubRemote), leakFlow()], prober: FakeProber([leakRemote: .known(directPath)]))
    await rig.start()

    #expect(rig.filter.calls == ["enable"])
    let snapshot = try #require(rig.filter.last)
    #expect(snapshot.version == FilterSnapshot.currentVersion)
    #expect(snapshot.enabled)
    #expect(snapshot.action == .warn)
    #expect(snapshot.hold)
    #expect(snapshot.rules == rig.engine.config.apps)
    #expect(snapshot.targets == [9001: rig.cursor, 9002: rig.cursor])
    #expect(snapshot.context.references == [tunnelReference])
    #expect(snapshot.context.referenceAllowed)
    #expect(snapshot.fingerprints[FingerprintKey(interface: utun10.key, address: githubRemote)] == .known(silentPath))
    #expect(snapshot.fingerprints[FingerprintKey(interface: en0.key, address: leakRemote)] == .known(directPath))
    #expect(snapshot.fingerprints[FingerprintKey(interface: utun10.key, address: referenceAddress)] == .known(silentPath))
    #expect(snapshot.interfaces == [utun10, en0])
    #expect(snapshot.networkID == networkA.id)

    let shown = rig.engine.appFlows.values.flatMap(\.values).joined()
    #expect(shown.count == 2)
    for status in shown {
        let interface = [utun10, en0].first { $0.name == status.interface }
        let decision = filterDecision(
            flow: status.flow, rule: rig.cursor, interface: interface, routeMatchesFlow: true, snapshot: snapshot,
            appAlive: true)
        #expect(decision == .allow(status.status))
    }

    let sent = rig.filter.snapshots.count
    rig.engine.routes.heartbeat()
    #expect(rig.filter.snapshots.count == sent)
    rig.offset += 3.5
    rig.engine.routes.heartbeat()
    #expect(rig.filter.snapshots.count == sent + 1)
    #expect(try #require(rig.filter.last).sequence > snapshot.sequence)
    rig.engine.shutdown()
}

@MainActor
@Test func snapshotDisabledWhilePaused() async {
    let rig = Rig(flows: [leakFlow()])
    await rig.start()
    #expect(rig.filter.last?.enabled == true)

    rig.engine.pause(for: nil)
    #expect(rig.filter.last?.enabled == false)

    // Back from the pause the IP is checked again first: still off until it passes.
    rig.engine.endPause()
    #expect(rig.filter.last?.enabled == false)
    await rig.engine.checkNow()
    await rig.engine.settleRoutes()
    rig.engine.routes.heartbeat()
    #expect(rig.filter.last?.enabled == true)
    rig.engine.shutdown()
}

@MainActor
@Test func probeRequestAnsweredAndCached() async {
    let target = IPAddress("203.0.113.7")!
    let broken = IPAddress("198.51.100.9")!
    let prober = FakeProber([target: .known(directPath), broken: .failed])
    let rig = Rig(flows: [], prober: prober)
    await rig.start()

    let request = ProbeRequest(interface: en0.key, address: target)
    rig.filter.onProbeRequest?(request)
    await rig.engine.settleRoutes()
    #expect(rig.filter.probeResults == [ProbeResult(request: request, state: .known(directPath))])
    #expect(rig.filter.last?.fingerprints[FingerprintKey(interface: en0.key, address: target)] == .known(directPath))

    // Asked again: straight from the cache.
    rig.filter.onProbeRequest?(request)
    #expect(rig.filter.probeResults.count == 2)
    #expect(rig.filter.probeResults.last == ProbeResult(request: request, state: .known(directPath)))
    #expect(prober.count(target) == 1)

    // A failed probe is an answer too.
    let failing = ProbeRequest(interface: en0.key, address: broken)
    rig.filter.onProbeRequest?(failing)
    await rig.engine.settleRoutes()
    #expect(rig.filter.probeResults.last == ProbeResult(request: failing, state: .failed))
    rig.engine.shutdown()
}

/// A request from the filter goes ahead of probes waiting their turn, but never past the limit of four.
@MainActor
@Test func probeRequestJumpsTheQueueWithinFourProbes() async {
    let remotes = (0..<10).map { IPAddress("151.101.7.\($0 + 1)")! }
    let urgent = IPAddress("151.101.9.9")!
    let prober = HoldingProber()
    let rig = Rig(flows: remotes.enumerated().map { flow(9001, to: $1, port: UInt16(50_000 + $0)) }, prober: prober)
    rig.engine.start()
    await rig.engine.checkNow()
    await until { prober.held == 4 }
    #expect(prober.held == 4)

    let request = ProbeRequest(interface: utun10.key, address: urgent)
    rig.filter.onProbeRequest?(request)
    try? await Task.sleep(for: .milliseconds(50))
    #expect(prober.held == 4)
    #expect(!prober.calls.contains(urgent))

    // The first slot that frees up goes to the filter's request, ahead of the six queued before it.
    prober.releaseOne()
    await until { prober.calls.count == 5 }
    #expect(prober.calls.count == 5)
    #expect(prober.calls.last == urgent)
    #expect(prober.held == 4)

    prober.open()
    await rig.engine.settleRoutes()
    #expect(rig.filter.probeResults == [ProbeResult(request: request, state: .known(silentPath))])
    rig.engine.shutdown()
}

/// One journal entry per app and destination per minute, with the count; one notification in all.
@MainActor
@Test func droppedFlowsAggregatedPerMinute() async {
    let rig = Rig(flows: [], action: .drop)
    await rig.start()

    let named = newFlow(9001, to: leakRemote, host: "mc.yandex.ru", source: .system)
    rig.decided(named, .leak(auto: true), .drop)
    rig.decided(named, .leak(auto: true), .drop)
    rig.decided(newFlow(9002, to: otherRemote), .leak(auto: true), .drop)
    rig.decided(named, .leak(auto: true), .drop)

    #expect(rig.routeEvents == [.routeLeak(app: "Cursor", host: "mc.yandex.ru", remote: "77.88.55.88:443", action: .drop)])
    let shown = rig.engine.appFlows[rig.cursor].map { Array($0.values.joined()) } ?? []
    #expect(shown.count == 4)
    #expect(shown.allSatisfy { $0.dropped && $0.recent })
    #expect(rig.dropJournal.isEmpty)

    rig.offset += 30
    rig.engine.routes.heartbeat()
    #expect(rig.dropJournal.isEmpty)

    rig.offset += 31
    rig.engine.routes.heartbeat()
    #expect(rig.dropJournal == [
        .routeDropped(target: "Cursor", host: "93.184.216.34", count: 1),
        .routeDropped(target: "Cursor", host: "mc.yandex.ru", count: 3),
    ])

    // The next minute starts with the next drop.
    rig.decided(named, .leak(auto: true), .drop)
    rig.offset += 61
    rig.engine.routes.heartbeat()
    #expect(rig.dropJournal.count == 3)
    #expect(rig.dropJournal.last == .routeDropped(target: "Cursor", host: "mc.yandex.ru", count: 1))
    #expect(rig.routeEvents.count == 1)
    rig.engine.shutdown()
}

/// A dropped leak with "kill" or "block" acts on the app as a leak seen by the scan does.
@MainActor
@Test(arguments: [RouteLeakAction.block, .kill])
func droppedLeakActsOnTheApp(action: RouteLeakAction) async {
    let rig = Rig(flows: [], action: action)
    await rig.start()
    #expect(rig.processes.stopped.isEmpty)

    rig.decided(newFlow(9001, to: leakRemote), .leak(auto: true), .drop)
    rig.decided(newFlow(9001, to: leakRemote), .leak(auto: true), .drop)

    switch action {
    case .block:
        #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])
        #expect(rig.processes.stopped == [9001, 9002])
    default:
        #expect(rig.processes.pids(sent: SIGKILL) == [9001, 9002])
        // The same connection (pid, destination) reported twice is killed once.
        #expect(rig.killCount == 1)
    }
    #expect(rig.routeEvents == [.routeLeak(app: "Cursor", host: nil, remote: "77.88.55.88:443", action: action)])
    rig.engine.shutdown()
}

@MainActor
@Test func filterHostFillsScannedFlow() async {
    let rig = Rig(flows: [flow(9001, to: githubRemote)])
    await rig.start()
    #expect(rig.status(9001, githubRemote)?.flow.host == nil)

    rig.filter.onHostEvents?([
        FilterHostEvent(pid: 9001, remote: githubRemote, remotePort: 443, host: "api.github.com", source: .sni),
        // Another process's connection to the same address says nothing about this one.
        FilterHostEvent(pid: 9002, remote: githubRemote, remotePort: 443, host: "evil.example", source: .sni),
    ])
    #expect(rig.status(9001, githubRemote)?.flow.host == "api.github.com")
    #expect(rig.status(9001, githubRemote)?.flow.hostSource == .sni)
    #expect(rig.status(9001, githubRemote)?.ptrName == nil)
    #expect(rig.status(9001, githubRemote)?.recent == false)

    // Kept ten minutes.
    rig.offset += 590
    await rig.tick()
    #expect(rig.status(9001, githubRemote)?.flow.host == "api.github.com")
    rig.offset += 11
    await rig.tick()
    #expect(rig.status(9001, githubRemote)?.flow.host == nil)
    rig.engine.shutdown()
}

@MainActor
@Test func allowListMatchesFilterHost() async {
    let rig = Rig(flows: [leakFlow(), flow(9001, to: otherRemote, via: en0, port: 50_001)], routes: [leakRemote: "en0", otherRemote: "en0"])
    rig.engine.config.routeAllowed = [RouteAllowEntry(parsing: "*.yandex.ru")!]
    rig.engine.start()
    rig.filter.onHostEvents?([
        FilterHostEvent(pid: 9001, remote: leakRemote, remotePort: 443, host: "mc.yandex.ru", source: .sni),
        // A reverse DNS name is never proof for a domain entry.
        FilterHostEvent(pid: 9001, remote: otherRemote, remotePort: 443, host: "evil.yandex.ru", source: .ptr),
    ])
    await rig.engine.checkNow()
    await rig.engine.settleRoutes()
    await rig.tick()

    #expect(rig.status(9001, leakRemote)?.status == .allowed)
    #expect(rig.status(9001, otherRemote)?.status == .leak(auto: true))
    #expect(rig.filter.last?.context.allowed == [RouteAllowEntry(parsing: "*.yandex.ru")!])
    rig.engine.shutdown()
}

@MainActor
@Test func shortFlowFromFilterShownForAMinute() async {
    let rig = Rig(flows: [flow(9001, to: githubRemote)])
    await rig.start()

    rig.decided(newFlow(9002, to: otherRemote, host: "example.com", source: .system), .checking, .allow, via: "utun10")
    // The scan has this one already: not shown twice.
    rig.decided(newFlow(9001, to: githubRemote), .asReference, .allow, via: "utun10")
    // Judged like a scanned flow: its fingerprint is taken, then it goes the IP check's way.
    #expect(rig.status(9002, otherRemote)?.status == .checking)
    await rig.engine.settleRoutes()

    let shown = rig.status(9002, otherRemote)
    #expect(shown?.recent == true)
    #expect(shown?.dropped == false)
    #expect(shown?.status == .asReference)
    #expect(shown?.interface == "utun10")
    #expect(shown?.flow.host == "example.com")
    #expect(rig.engine.appFlows[rig.cursor]?[9001]?.count == 1)
    #expect(rig.status(9001, githubRemote)?.recent == false)

    rig.offset += 30
    await rig.tick()
    #expect(rig.status(9002, otherRemote)?.recent == true)
    rig.offset += 31
    await rig.tick()
    #expect(rig.status(9002, otherRemote) == nil)
    rig.engine.shutdown()
}

@MainActor
@Test func dropActsAsWarnWithoutRunningFilter() async {
    let waiting = Rig(flows: [leakFlow()], action: .drop, filter: FakeFilter(whenOn: .needsApproval))
    await waiting.start()
    #expect(waiting.engine.filterState == .needsApproval)
    #expect(waiting.routeEvents == [.routeLeak(app: "Cursor", host: nil, remote: "77.88.55.88:443", action: .warn)])
    waiting.engine.shutdown()

    // A connection the scan sees is alive: nobody dropped it, so even with the filter running it is a warning.
    let running = Rig(flows: [leakFlow()], action: .drop)
    await running.start()
    #expect(running.engine.filterState == .running)
    #expect(running.routeEvents == [.routeLeak(app: "Cursor", host: nil, remote: "77.88.55.88:443", action: .warn)])
    #expect(running.engine.routeFrozenRuleIDs.isEmpty)
    #expect(running.processes.stopped.isEmpty)
    #expect(running.processes.pids(sent: SIGKILL).isEmpty)
    running.engine.shutdown()
}

@MainActor
@Test func monitorOffDisablesFilter() async {
    let off = Rig(flows: [leakFlow()], monitor: false)
    await off.start()
    #expect(off.filter.calls.isEmpty)
    #expect(off.filter.snapshots.isEmpty)
    off.engine.enableFilter()
    #expect(off.filter.calls.isEmpty)
    off.engine.shutdown()

    let rig = Rig(flows: [leakFlow()])
    await rig.start()
    #expect(rig.filter.calls == ["enable"])
    #expect(rig.engine.filterState == .running)

    rig.engine.config.routeMonitor = false
    #expect(rig.filter.calls == ["enable", "disable"])
    #expect(rig.engine.filterState == .off)
    let sent = rig.filter.snapshots.count
    rig.offset += 10
    rig.engine.routes.heartbeat()
    await rig.tick()
    #expect(rig.filter.snapshots.count == sent)

    rig.engine.config.routeMonitor = true
    #expect(rig.filter.calls == ["enable", "disable", "enable"])
    #expect(rig.engine.filterState == .running)

    rig.engine.disableFilter()
    #expect(rig.filter.calls.last == "disable")
    rig.engine.enableFilter()
    #expect(rig.filter.calls.last == "enable")
    await rig.engine.uninstallFilter()
    #expect(rig.filter.calls.last == "uninstall")
    #expect(rig.engine.filterState == .off)
    rig.engine.shutdown()
}

@MainActor
@Test func quitSendsDisabledSnapshot() async throws {
    let rig = Rig(flows: [], action: .drop)
    await rig.start()
    let before = try #require(rig.filter.last)
    #expect(before.enabled)
    rig.decided(newFlow(9001, to: leakRemote), .leak(auto: true), .drop)

    rig.engine.shutdown()
    let last = try #require(rig.filter.last)
    #expect(!last.enabled)
    #expect(last.sequence > before.sequence)
    #expect(!rig.filter.calls.contains("disable"))
    // The minute's drops are not lost.
    #expect(rig.dropJournal == [.routeDropped(target: "Cursor", host: "77.88.55.88", count: 1)])
}

// MARK: - Fix round 1

/// What the filter decided in the old network neither freezes, kills nor notifies again after a change.
@MainActor
@Test(arguments: [RouteLeakAction.block, .kill])
func oldNetworkDropsDoNotReactAgain(action: RouteLeakAction) async {
    let rig = Rig(flows: [], action: action)
    await rig.start()
    rig.decided(newFlow(9001, to: leakRemote), .leak(auto: true), .drop)
    #expect(rig.routeEvents.count == 1)
    let killed = { rig.events.filter { $0 == .killed(apps: ["Cursor"], cause: .routeLeak) }.count }
    #expect(killed() == (action == .kill ? 1 : 0))
    #expect(rig.engine.routeFrozenRuleIDs == (action == .block ? [rig.cursor] : []))

    rig.environment.setNetwork(networkB)
    rig.engine.routes.networkMayHaveChanged()
    await rig.tick()
    #expect(rig.engine.networkKey == networkB)
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.processes.stopped.isEmpty)
    #expect(rig.status(9001, leakRemote) == nil)

    // The new network's reference is built: still nothing.
    await rig.engine.checkNow()
    await rig.engine.settleRoutes()
    await rig.tick()
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(killed() == (action == .kill ? 1 : 0))
    #expect(rig.routeEvents.count == 1)
    rig.engine.shutdown()
}

/// While the judgement is not ready (stale reference) a filter flow gets no reaction, whatever the extension said.
@MainActor
@Test func noReactionToFilterFlowsWhileReferenceIsStale() async {
    let rig = Rig(flows: [], action: .kill)
    await rig.start()
    rig.engine.routes.networkMayHaveChanged()
    await rig.tick()

    rig.decided(newFlow(9001, to: leakRemote), .leak(auto: true), .drop)
    #expect(rig.status(9001, leakRemote)?.status == .checking)
    #expect(rig.status(9001, leakRemote)?.dropped == true)
    #expect(rig.processes.pids(sent: SIGKILL).isEmpty)
    #expect(rig.routeEvents.isEmpty)
    rig.engine.shutdown()
}

@MainActor
@Test func allowingDroppedDestinationThawsTheApp() async {
    let rig = Rig(flows: [], action: .block)
    await rig.start()
    rig.decided(newFlow(9001, to: leakRemote), .leak(auto: true), .drop)
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])
    #expect(rig.processes.stopped == [9001, 9002])

    rig.engine.allowDestination(RouteAllowEntry(parsing: "77.88.0.0/16")!, for: rig.cursor)
    #expect(rig.status(9001, leakRemote)?.status == .allowed)
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.processes.stopped.isEmpty)
    rig.engine.shutdown()
}

/// A freeze that rests only on a dropped connection ends with its minute; one for a scanned leak stays.
@MainActor
@Test func droppedLeakFreezeEndsWithTheFlow() async {
    let rig = Rig(flows: [], action: .block)
    await rig.start()
    rig.decided(newFlow(9001, to: leakRemote), .leak(auto: true), .drop)
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])

    rig.offset += 30
    await rig.tick()
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])
    rig.offset += 31
    await rig.tick()
    #expect(rig.status(9001, leakRemote) == nil)
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.processes.stopped.isEmpty)
    rig.engine.shutdown()
}

/// The heartbeat runs on uptime: the wall clock going back an hour does not silence it.
@MainActor
@Test func heartbeatSurvivesWallClockStepBack() async {
    let rig = Rig(flows: [leakFlow()])
    await rig.start()
    let sent = rig.filter.snapshots.count
    rig.wallStep = -3600
    // Timed by uptime: the step itself neither sends nor holds anything back.
    rig.engine.routes.heartbeat()
    #expect(rig.filter.snapshots.count == sent)
    rig.offset += 3.5
    rig.engine.routes.heartbeat()
    #expect(rig.filter.snapshots.count == sent + 1)
    rig.engine.shutdown()
}

/// After the quit snapshot nothing else goes out, even when the link state changes meanwhile.
@MainActor
@Test func nothingSentAfterQuitSnapshot() async {
    let rig = Rig(flows: [leakFlow()])
    await rig.start()
    rig.engine.routes.finishFilter()
    let sent = rig.filter.snapshots.count
    #expect(rig.filter.last?.enabled == false)

    rig.filter.state = .starting
    rig.filter.state = .running
    rig.offset += 10
    rig.engine.routes.heartbeat()
    #expect(rig.filter.snapshots.count == sent)
    #expect(rig.filter.last?.enabled == false)
    rig.engine.shutdown()
}

// MARK: - Final review fixes

/// I1. Shutdown waits (at most a second) until the extension has taken the quit snapshot: the app
/// exits right after, and a lost `enabled = false` would leave the filter judging by stale rules.
@MainActor
@Test func shutdownWaitsForTheQuitSnapshotToBeTaken() async throws {
    let rig = Rig(flows: [leakFlow()])
    await rig.start()
    #expect(rig.filter.flushes.isEmpty)

    rig.engine.shutdown()
    #expect(rig.filter.flushes.count == 1)
    let flush = try #require(rig.filter.flushes.first)
    #expect(flush.timeout == 1)
    // The flush covers the quit snapshot: it was sent before the wait.
    #expect(flush.last?.enabled == false)
    #expect(flush.last == rig.filter.last)
}

/// M2. A launch respects the filter being off in System Settings; the user turning the monitor on
/// or pressing «Включить расширение» turns it on.
@MainActor
@Test func onlyUserActionsOverrideAFilterTurnedOff() async {
    let rig = Rig(flows: [])
    await rig.start()
    #expect(rig.filter.explicitEnables == [false])

    rig.engine.config.routeMonitor = false
    rig.engine.config.routeMonitor = true
    #expect(rig.filter.explicitEnables == [false, true])
    rig.engine.enableFilter()
    #expect(rig.filter.explicitEnables == [false, true, true])
    rig.engine.shutdown()
}

/// I2. «Соединение сброшено.» only for what the filter really dropped: a live connection from the
/// scan, or one the filter let through, is reported as a warning.
@MainActor
@Test func onlyDroppedConnectionsAreReportedAsDropped() async {
    let scanned = Rig(flows: [leakFlow()], action: .drop)
    await scanned.start()
    #expect(scanned.leakActions == [.warn])
    #expect(!scanned.leakActions.contains(.drop))
    scanned.engine.shutdown()

    let allowed = Rig(flows: [], action: .drop)
    await allowed.start()
    allowed.decided(newFlow(9001, to: leakRemote), .leak(auto: true), .allow)
    #expect(allowed.leakActions == [.warn])
    allowed.engine.shutdown()

    let dropped = Rig(flows: [], action: .drop)
    await dropped.start()
    dropped.decided(newFlow(9001, to: leakRemote), .leak(auto: true), .drop)
    #expect(dropped.leakActions == [.drop])
    dropped.engine.shutdown()
}

/// I3. A freeze for a connection that went through (the filter let it through, or the scan saw it)
/// is not let go when its minute in the list is over: only a dropped one's is.
@MainActor
@Test func freezeForAConnectionThatWentThroughOutlivesItsMinute() async {
    let allowed = Rig(flows: [], action: .block)
    await allowed.start()
    allowed.decided(newFlow(9001, to: leakRemote), .leak(auto: true), .allow)
    #expect(allowed.engine.routeFrozenRuleIDs == [allowed.cursor])
    allowed.offset += 61
    await allowed.tick()
    #expect(allowed.status(9001, leakRemote) == nil)
    #expect(allowed.engine.routeFrozenRuleIDs == [allowed.cursor])
    #expect(allowed.processes.stopped == [9001, 9002])
    allowed.engine.shutdown()

    // Frozen for a scanned leak, then a dropped one too: the scanned connection closes, the
    // dropped one's minute ends, the freeze stays.
    let mixed = Rig(flows: [leakFlow()], action: .block)
    await mixed.start()
    #expect(mixed.engine.routeFrozenRuleIDs == [mixed.cursor])
    mixed.decided(newFlow(9001, to: otherRemote), .leak(auto: true), .drop)
    mixed.flows.set([])
    await mixed.tick()
    mixed.offset += 61
    await mixed.tick()
    await mixed.tick()
    #expect(mixed.engine.appFlows[mixed.cursor] == nil)
    #expect(mixed.engine.routeFrozenRuleIDs == [mixed.cursor])
    #expect(mixed.processes.stopped == [9001, 9002])
    mixed.engine.shutdown()
}

/// M3. One connection is killed for once, whether the scan or the filter reports it, and even
/// when the filter's report comes after the scan stopped showing it.
@MainActor
@Test func sameConnectionIsKilledOnce() async {
    let rig = Rig(flows: [leakFlow()], action: .kill)
    await rig.start()
    #expect(rig.killCount == 1)

    // The filter's report of the same connection: no local port yet.
    rig.decided(newFlow(9001, to: leakRemote), .leak(auto: true), .allow)
    #expect(rig.killCount == 1)
    rig.flows.set([])
    await rig.tick()
    #expect(rig.killCount == 1)
    rig.offset += 30
    await rig.tick()
    rig.decided(newFlow(9001, to: leakRemote), .leak(auto: true), .allow)
    #expect(rig.killCount == 1)

    // Another connection is news.
    rig.decided(newFlow(9001, to: otherRemote), .leak(auto: true), .allow)
    #expect(rig.killCount == 2)
    rig.engine.shutdown()
}

// MARK: - Domain history

private let routerAddress = IPAddress("192.168.1.1")!
private let printerAddress = IPAddress("192.168.1.20")!
private let cdnRemote = IPAddress("151.101.1.1")!

extension Rig {
    func domains(_ app: UUID? = nil) -> [String: DomainRecord] {
        engine.domainHistory.apps[app ?? cursor]?.domains ?? [:]
    }
}

/// System, SNI and DNS names, from the scan (filled by the filter's host events) and from the filter's flows.
@MainActor
@Test func domainsRecordedFromScanAndFilter() async throws {
    let rig = Rig(flows: [flow(9001, to: githubRemote)])
    await rig.start()
    #expect(rig.engine.domainHistory.isEmpty)

    rig.filter.onHostEvents?([FilterHostEvent(pid: 9001, remote: githubRemote, remotePort: 443, host: "API.GitHub.com.", source: .sni)])
    rig.decided(newFlow(9001, to: otherRemote, host: "mc.yandex.ru", source: .system), .checking, .allow, via: "utun10")
    rig.decided(newFlow(9002, to: cdnRemote, host: "cdn.example.com", source: .dns), .checking, .allow, via: "utun10")

    let group = try #require(rig.engine.domainHistory.apps[rig.cursor])
    #expect(group.name == "Cursor")
    #expect(Set(group.domains.keys) == ["api.github.com", "mc.yandex.ru", "cdn.example.com"])
    #expect(group.domains["api.github.com"]?.sources == [.sni])
    #expect(group.domains["mc.yandex.ru"]?.sources == [.system])
    #expect(group.domains["cdn.example.com"]?.sources == [.dns])
    #expect(group.domains.values.allSatisfy { $0.connections == 1 && !$0.wentAround && !$0.local })
    rig.engine.shutdown()
}

/// A remote connection without any name is not recorded; a local one is, by name or by address.
@MainActor
@Test func localConnectionsRecordedByNameOrAddress() async throws {
    let rig = Rig(flows: [flow(9001, to: otherRemote), flow(9001, to: routerAddress, via: en0, port: 50_001)])
    await rig.start()

    rig.decided(newFlow(9001, to: printerAddress, host: "Printer.local", source: .dns), .local, .allow)
    let domains = rig.domains()
    #expect(Set(domains.keys) == ["192.168.1.1", "printer.local"])
    #expect(domains["192.168.1.1"]?.local == true)
    #expect(domains["192.168.1.1"]?.sources == [])
    #expect(domains["printer.local"]?.local == true)
    #expect(domains["printer.local"]?.sources == [.dns])
    rig.engine.shutdown()
}

/// Only a reverse DNS name known: recorded under it, as a `.ptr` hint (the filter's or the monitor's own lookup).
@MainActor
@Test func reverseDNSOnlyConnectionsRecordedAsPTR() async throws {
    let rig = Rig(
        flows: [flow(9001, to: githubRemote), flow(9001, to: cdnRemote, port: 50_001)],
        names: [cdnRemote: "edge-151-101-1-1.fastly.net."]
    )
    await rig.start()
    rig.filter.onHostEvents?([FilterHostEvent(pid: 9001, remote: githubRemote, remotePort: 443, host: "lb-140-82-112-21.github.com", source: .ptr)])
    await rig.tick()

    let domains = rig.domains()
    #expect(Set(domains.keys) == ["lb-140-82-112-21.github.com", "edge-151-101-1-1.fastly.net"])
    #expect(domains.values.allSatisfy { $0.sources == [.ptr] && $0.isHint })
    rig.engine.shutdown()
}

/// A connection with a domain is recorded under it alone, not under the address's reverse DNS name too.
@MainActor
@Test func domainPreferredOverPTR() async throws {
    let rig = Rig(flows: [flow(9001, to: githubRemote)], names: [githubRemote: "lb-140-82-112-21.github.com"])
    rig.engine.start()
    rig.filter.onHostEvents?([FilterHostEvent(pid: 9001, remote: githubRemote, remotePort: 443, host: "github.com", source: .sni)])
    await rig.engine.checkNow()
    await rig.engine.settleRoutes()
    await rig.tick()

    #expect(Array(rig.domains().keys) == ["github.com"])
    rig.decided(newFlow(9002, to: githubRemote, host: "api.github.com", source: .sni), .checking, .allow, via: "utun10")
    await rig.tick()
    #expect(Set(rig.domains().keys) == ["github.com", "api.github.com"])
    rig.engine.shutdown()
}

/// Seen on every scan, a connection counts once; it counts again only after ten minutes out of sight.
@MainActor
@Test func connectionCountedOncePerWindow() async throws {
    let named = newFlow(9001, to: otherRemote, host: "mc.yandex.ru", source: .system)
    let rig = Rig(flows: [])
    await rig.start()

    rig.decided(named, .checking, .allow, via: "utun10")
    rig.decided(named, .checking, .allow, via: "utun10")
    await rig.tick()
    rig.offset += 30
    await rig.tick()
    #expect(rig.domains()["mc.yandex.ru"]?.connections == 1)

    // Another connection to it (another process, another port) is another one.
    rig.decided(newFlow(9002, to: otherRemote, host: "mc.yandex.ru", source: .system), .checking, .allow, via: "utun10")
    #expect(rig.domains()["mc.yandex.ru"]?.connections == 2)

    rig.offset += 601
    rig.decided(named, .checking, .allow, via: "utun10")
    let record = try #require(rig.domains()["mc.yandex.ru"])
    #expect(record.connections == 3)
    #expect(record.lastSeen > record.firstSeen)
    rig.engine.shutdown()
}

/// A leak or a drop marks the domain for good.
@MainActor
@Test func wentAroundMarkedForLeakAndDrop() async throws {
    let rig = Rig(flows: [leakFlow(), flow(9001, to: githubRemote, port: 50_001)], prober: FakeProber([leakRemote: .known(directPath)]))
    await rig.start()
    rig.filter.onHostEvents?([
        FilterHostEvent(pid: 9001, remote: leakRemote, remotePort: 443, host: "mc.yandex.ru", source: .sni),
        FilterHostEvent(pid: 9001, remote: githubRemote, remotePort: 443, host: "github.com", source: .sni),
    ])
    #expect(rig.status(9001, leakRemote)?.status == .leak(auto: true))
    // Dropped by the filter, whatever the monitor makes of it now.
    rig.decided(newFlow(9002, to: cdnRemote, host: "cdn.example.com", source: .dns), .leak(auto: true), .drop, via: "utun10")

    let domains = rig.domains()
    #expect(domains["mc.yandex.ru"]?.wentAround == true)
    #expect(domains["cdn.example.com"]?.wentAround == true)
    #expect(domains["github.com"]?.wentAround == false)

    // The leak ends (the path is labelled «через VPN»): the mark stays.
    let path = try #require(rig.status(9001, leakRemote)?.key)
    rig.engine.label(path, as: .vpn)
    #expect(rig.status(9001, leakRemote)?.status == .labeledVPN)
    #expect(rig.domains()["mc.yandex.ru"]?.wentAround == true)
    rig.engine.shutdown()
}

/// Turning the monitor off forgets its connections, not the history; on again, it adds to it.
@MainActor
@Test func historySurvivesMonitorOffAndOn() async throws {
    let rig = Rig(flows: [])
    await rig.start()
    rig.decided(newFlow(9001, to: otherRemote, host: "mc.yandex.ru", source: .system), .checking, .allow, via: "utun10")
    #expect(rig.domains().keys.contains("mc.yandex.ru"))

    rig.engine.config.routeMonitor = false
    #expect(rig.engine.appFlows.isEmpty)
    #expect(rig.domains().keys.contains("mc.yandex.ru"))
    // Nothing is recorded while it is off.
    rig.decided(newFlow(9001, to: cdnRemote, host: "cdn.example.com", source: .dns), .checking, .allow, via: "utun10")
    #expect(rig.domains()["cdn.example.com"] == nil)

    rig.engine.config.routeMonitor = true
    await rig.engine.checkNow()
    await rig.engine.settleRoutes()
    rig.decided(newFlow(9001, to: cdnRemote, host: "cdn.example.com", source: .dns), .checking, .allow, via: "utun10")
    #expect(Set(rig.domains().keys) == ["mc.yandex.ru", "cdn.example.com"])
    rig.engine.shutdown()
}

/// The saved history is there at launch, before anything runs, including groups of rules removed since.
@MainActor
@Test func historyLoadedAtLaunchAndClearedByHand() async throws {
    let removed = UUID()
    var saved = DomainHistory()
    saved.record(
        app: removed, name: "Telegram", entry: .init(name: "telegram.org", source: .sni, local: false),
        newConnection: true, wentAround: false, at: Date(timeIntervalSince1970: 1_800_000_000)
    )
    let store = FakeDomainStore(saved)
    let rig = Rig(flows: [], domains: store)
    #expect(rig.engine.domainHistory == saved)

    await rig.start()
    let named = newFlow(9001, to: otherRemote, host: "mc.yandex.ru", source: .system)
    rig.decided(named, .checking, .allow, via: "utun10")
    #expect(Set(rig.engine.domainHistory.apps.keys) == [removed, rig.cursor])

    // One app: gone from memory and from disk at once.
    let saves = store.saves
    rig.engine.clearDomainHistory(app: rig.cursor)
    #expect(Set(rig.engine.domainHistory.apps.keys) == [removed])
    #expect(store.saves == saves + 1)
    #expect(store.saved == rig.engine.domainHistory)

    // A connection still open is news again after the clear.
    rig.decided(named, .checking, .allow, via: "utun10")
    #expect(rig.domains()["mc.yandex.ru"]?.connections == 1)

    rig.engine.clearDomainHistory(app: nil)
    #expect(rig.engine.domainHistory.isEmpty)
    #expect(store.saved.isEmpty)
    rig.engine.shutdown()
}

/// Saved at most once per 10 s while it changes, and once more on quit.
@MainActor
@Test func historySavedDebouncedAndOnQuit() async throws {
    let store = FakeDomainStore()
    let rig = Rig(flows: [], domains: store)
    await rig.start()
    rig.engine.routes.heartbeat()
    #expect(store.saves == 0)

    rig.decided(newFlow(9001, to: otherRemote, host: "mc.yandex.ru", source: .system), .checking, .allow, via: "utun10")
    rig.engine.routes.heartbeat()
    #expect(store.saves == 1)
    #expect(store.saved == rig.engine.domainHistory)

    rig.decided(newFlow(9001, to: cdnRemote, host: "cdn.example.com", source: .dns), .checking, .allow, via: "utun10")
    rig.offset += 5
    rig.engine.routes.heartbeat()
    #expect(store.saves == 1)
    rig.offset += 5
    rig.engine.routes.heartbeat()
    #expect(store.saves == 2)
    #expect(store.saved == rig.engine.domainHistory)

    // Nothing new: nothing written.
    rig.offset += 20
    rig.engine.routes.heartbeat()
    #expect(store.saves == 2)

    rig.decided(newFlow(9002, to: githubRemote, host: "github.com", source: .sni), .checking, .allow, via: "utun10")
    rig.engine.shutdown()
    #expect(store.saves == 3)
    #expect(store.saved.apps[rig.cursor]?.domains.keys.contains("github.com") == true)
}
