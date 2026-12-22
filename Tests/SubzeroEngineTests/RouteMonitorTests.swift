import Darwin
import Foundation
import Synchronization
import Testing
import SubzeroCore
@testable import SubzeroEngine
import SubzeroSystem

// The route monitor runs against fakes: no sockets, no probes, no DNS, no real signals.
// The reference path is the tunnel utun10 (10.8.1.2); en0 (192.168.1.10) is the physical interface.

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

    func count(_ signal: Int32) -> Int {
        state.withLock { $0.signals.filter { $0.0 == signal }.count }
    }

    /// How many signal sends so far: a mark for `pids(sent:since:)`.
    var mark: Int { state.withLock { $0.signals.count } }

    func pids(sent signal: Int32, since mark: Int) -> Set<Int32> {
        state.withLock { $0.signals.dropFirst(mark).filter { $0.0 == signal }.reduce(into: Set()) { $0.formUnion($1.1) } }
    }

    /// Processes whose last SIGSTOP/SIGCONT was SIGSTOP.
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
    private let state = Mutex<(flows: [Flow], calls: Int)>(([], 0))

    init(_ flows: [Flow]) {
        state.withLock { $0.flows = flows }
    }

    func set(_ flows: [Flow]) {
        state.withLock { $0.flows = flows }
    }

    func flows(for pids: Set<Int32>) async -> [Flow] {
        state.withLock { state in
            state.calls += 1
            return state.flows.filter { pids.contains($0.pid) }
        }
    }

    var calls: Int { state.withLock { $0.calls } }
}

/// Answers per address (default: the reference fingerprint), counts calls and concurrency.
private final class FakeProber: PathProbing {
    private let answers: [IPAddress: FingerprintState]
    private let delay: Duration?
    private let state = Mutex<(calls: [IPAddress], running: Int, maxRunning: Int)>(([], 0, 0))

    init(_ answers: [IPAddress: FingerprintState] = [:], delay: Duration? = nil) {
        self.answers = answers
        self.delay = delay
    }

    func fingerprint(to target: IPAddress, depth: Int) async -> FingerprintState {
        state.withLock { state in
            state.calls.append(target)
            state.running += 1
            state.maxRunning = max(state.maxRunning, state.running)
        }
        if let delay { try? await Task.sleep(for: delay) }
        state.withLock { $0.running -= 1 }
        return answers[target] ?? .known(silentPath)
    }

    var calls: [IPAddress] { state.withLock { $0.calls } }
    var maxRunning: Int { state.withLock { $0.maxRunning } }
}

/// Holds probes to one address until the test releases them; other addresses answer at once.
private final class GatedProber: PathProbing {
    private let gated: IPAddress
    private let answers: [FingerprintState]
    private let state = Mutex<(calls: Int, waiting: [Int: CheckedContinuation<Void, Never>], released: Set<Int>)>((0, [:], []))

    init(gated: IPAddress, answers: [FingerprintState]) {
        self.gated = gated
        self.answers = answers
    }

    func fingerprint(to target: IPAddress, depth: Int) async -> FingerprintState {
        guard target == gated else { return .known(silentPath) }
        let index = state.withLock { state in
            state.calls += 1
            return state.calls - 1
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { state -> Bool in
                if state.released.contains(index) { return true }
                state.waiting[index] = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
        return answers[index]
    }

    func release(_ index: Int) {
        let continuation = state.withLock { state in
            state.released.insert(index)
            return state.waiting.removeValue(forKey: index)
        }
        continuation?.resume()
    }

    var calls: Int { state.withLock { $0.calls } }
}

/// Holds every probe but the reference's until `open()`; counts what it was asked.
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
    private struct State {
        var network: NetworkKey
        var routes: [IPAddress: String]
        var names: [IPAddress: String] = [:]
        var interfaces: [NetInterface] = [utun10, en0]
        /// Where addresses without their own route go: the tunnel holds the default route.
        var defaultRoute = "utun10"
        var resolves = 0
        var lookups = 0
        var keyReads = 0
    }

    private let state: Mutex<State>

    init(routes: [IPAddress: String] = [:], names: [IPAddress: String] = [:]) {
        state = Mutex(State(network: networkA, routes: routes, names: names))
    }

    func interfaces() -> [NetInterface] { state.withLock { $0.interfaces } }

    func routeInterface(for remote: IPAddress, in interfaces: [NetInterface]) -> String? {
        state.withLock { $0.routes[remote] ?? $0.defaultRoute }
    }

    func networkKey() -> NetworkKey {
        state.withLock { state in
            state.keyReads += 1
            return state.network
        }
    }

    func resolve(_ host: String) async -> [IPAddress] {
        state.withLock { $0.resolves += 1 }
        return [referenceAddress]
    }

    func reverseName(_ ip: IPAddress) async -> String? {
        state.withLock { state in
            state.lookups += 1
            return state.names[ip]
        }
    }

    func setNetwork(_ key: NetworkKey) { state.withLock { $0.network = key } }

    /// The VPN goes down (or up): another set of interfaces, another default route.
    func setInterfaces(_ interfaces: [NetInterface], defaultRoute: String) {
        state.withLock {
            $0.interfaces = interfaces
            $0.defaultRoute = defaultRoute
        }
    }

    func setDefaultRoute(_ name: String) { state.withLock { $0.defaultRoute = name } }

    var resolves: Int { state.withLock { $0.resolves } }
    var lookups: Int { state.withLock { $0.lookups } }
    var keyReads: Int { state.withLock { $0.keyReads } }
    var calls: Int { state.withLock { $0.resolves + $0.lookups } }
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
private let telegramRemote = IPAddress("149.154.167.50")!

private let cursorPath = "/Applications/Cursor.app"
private let telegramPath = "/Applications/Telegram.app"
private let cursorProcesses = [
    ProcessRecord(pid: 9001, ppid: 1, name: "Cursor", path: "\(cursorPath)/Contents/MacOS/Cursor"),
    ProcessRecord(pid: 9002, ppid: 9001, name: "zsh", path: "/bin/zsh"),
]
private let telegramProcesses = [
    ProcessRecord(pid: 9200, ppid: 1, name: "Telegram", path: "\(telegramPath)/Contents/MacOS/Telegram"),
]

private func flow(_ pid: Int32, to remote: IPAddress, via interface: NetInterface = utun10, port: UInt16 = 50_000) -> Flow {
    Flow(
        pid: pid, proto: .tcp, local: interface.addresses[0], localPort: port,
        remote: remote, remotePort: 443, host: nil, hostSource: nil
    )
}

/// Cursor goes to `leakRemote` through en0: around the tunnel reference.
private func leakFlow() -> Flow { flow(9001, to: leakRemote, via: en0) }

private func snapshot(_ ip: String, country: String) -> NetworkSnapshot {
    let address = IPAddress(ip)!
    return NetworkSnapshot(ipv4: .agreed(address, votes: 3), ipv6: .none, countries: [address: country])
}

private let allowedIP = snapshot("185.10.10.10", country: "NL")

@MainActor
private final class Rig {
    let engine: GuardEngine
    let processes: FakeProcesses
    let flows: FakeFlows
    let environment: FakeEnvironment
    var events: [GuardEvent] = []
    /// Seconds the monitor's clocks (wall and uptime) are ahead of the real ones.
    var offset: TimeInterval = 0

    init(
        flows: [Flow], prober: any PathProbing = FakeProber(), monitor: Bool = true, action: RouteLeakAction = .warn,
        withTelegram: Bool = false, extraProcesses: [ProcessRecord] = [], ip: NetworkSnapshot = allowedIP,
        routes: [IPAddress: String] = [leakRemote: "en0"], names: [IPAddress: String] = [:]
    ) {
        processes = FakeProcesses(cursorProcesses + (withTelegram ? telegramProcesses : []) + extraProcesses)
        self.flows = FakeFlows(flows)
        environment = FakeEnvironment(routes: routes, names: names)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("subzero-routes-\(UUID())")
        engine = GuardEngine(
            store: ConfigStore(url: url.appendingPathComponent("config.json")), defaults: nil,
            probe: FakeProbe(result: ip), processes: processes, safari: nil, journal: nil, observesSystem: false,
            routes: RouteDependencies(
                flows: self.flows, prober: prober, environment: environment,
                labels: PathLabelStore(url: url.appendingPathComponent("labels.json"))
            )
        )
        var config = GuardConfig()
        config.allowedCountries = ["NL"]
        config.apps = [AppRule(name: "Cursor", kind: .bundle(path: cursorPath))]
        if withTelegram { config.apps.append(AppRule(name: "Telegram", kind: .bundle(path: telegramPath))) }
        config.checkIPv6 = false
        config.dnsCheck = .off
        config.routeMonitor = monitor
        config.routeLeakAction = action
        engine.config = config
        engine.onEvent = { [unowned self] in self.events.append($0) }
        engine.routes.clock = { [unowned self] in Date().addingTimeInterval(self.offset) }
        let uptime = engine.routes.uptime
        engine.routes.uptime = { [unowned self] in uptime() + self.offset }
    }

    var cursor: UUID { engine.config.apps[0].id }

    /// What a reported leak of Cursor points at; without a name, at the address.
    func leaked(_ name: String? = nil, to remote: IPAddress = leakRemote) -> LeakedConnection {
        LeakedConnection(rule: cursor, name: name ?? remote.description, address: remote.description, port: 443)
    }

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

    var routeEvents: [GuardEvent] {
        events.filter {
            switch $0 {
            case .routeLeak, .routeUnknownPath, .proxyClient: true
            default: false
            }
        }
    }

    var routeJournal: [JournalEvent] {
        engine.journal.entries.map(\.event).filter {
            switch $0 {
            case .routeLeak, .routeUnknown, .proxyClient, .referenceSplit: true
            default: false
            }
        }
    }
}

@MainActor
private func until(_ condition: @MainActor () -> Bool) async {
    for _ in 0..<400 where !condition() {
        try? await Task.sleep(for: .milliseconds(5))
    }
}

// MARK: - Tests

@MainActor
@Test func monitorOffDoesNothing() async {
    let prober = FakeProber()
    let rig = Rig(flows: [leakFlow()], prober: prober, monitor: false)
    await rig.start()
    await rig.tick()

    #expect(rig.flows.calls == 0)
    #expect(prober.calls.isEmpty)
    #expect(rig.environment.calls == 0)
    #expect(rig.engine.appFlows.isEmpty)
    #expect(rig.engine.knownPaths.isEmpty)
    #expect(rig.engine.networkKey == nil)
    #expect(rig.engine.proxyClient == nil)
    #expect(rig.routeEvents.isEmpty)
    rig.engine.shutdown()
}

@MainActor
@Test func referenceBuiltAfterAllowedCheck() async {
    let rig = Rig(flows: [])
    await rig.start()

    #expect(rig.environment.resolves == IPProbe.ipv4Services.count)
    #expect(rig.engine.networkKey == networkA)
    #expect(rig.engine.knownPaths.contains { $0.id == tunnelReference && $0.isReference })
    rig.engine.shutdown()
}

@MainActor
@Test func leakOnPhysicalInterfaceWarnsOnce() async {
    let rig = Rig(flows: [leakFlow()], prober: FakeProber([leakRemote: .known(directPath)]))
    await rig.start()
    await rig.tick()
    await rig.tick()

    #expect(rig.status(9001, leakRemote)?.status == .leak(auto: true))
    #expect(rig.status(9001, leakRemote)?.interface == "en0")
    #expect(rig.routeEvents == [.routeLeak(app: "Cursor", host: nil, remote: "77.88.55.88:443", action: .warn, connection: rig.leaked())])
    #expect(rig.routeJournal.count == 1)
    if case .routeLeak(let target, _, let remote, _, let action) = rig.routeJournal.first {
        #expect(target == "Cursor")
        #expect(remote == "77.88.55.88:443")
        #expect(action == .warn)
    } else {
        Issue.record("no routeLeak in the journal")
    }
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.processes.stopped.isEmpty)
    rig.engine.shutdown()
}

@MainActor
@Test func blockFreezesOnlyOffendingApp() async {
    let rig = Rig(flows: [leakFlow(), flow(9200, to: telegramRemote)], action: .block, withTelegram: true)
    await rig.start()

    #expect(rig.status(9200, telegramRemote)?.status == .asReference)
    #expect(rig.processes.stopped == [9001, 9002])
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])
    #expect(rig.engine.phase == .protected)
    #expect(rig.engine.controlledApps.first { $0.name == "Cursor" }?.state == .frozen)
    #expect(rig.engine.controlledApps.first { $0.name == "Telegram" }?.state == .running)
    #expect(rig.routeEvents == [.routeLeak(app: "Cursor", host: nil, remote: "77.88.55.88:443", action: .block, connection: rig.leaked())])
    rig.engine.shutdown()
}

@MainActor
@Test func killKillsOffendingAppWithRouteCause() async {
    let rig = Rig(flows: [leakFlow()], action: .kill)
    await rig.start()
    await rig.tick()

    #expect(rig.processes.pids(sent: SIGKILL) == [9001, 9002])
    #expect(rig.processes.count(SIGKILL) == 1)
    #expect(rig.events.contains(.killed(apps: ["Cursor"], cause: .routeLeak)))
    #expect(rig.engine.journal.entries.map(\.event).contains(.killed(targets: ["Cursor"], cause: .routeLeak)))
    rig.engine.shutdown()
}

@MainActor
@Test func routeFreezeReleasedOnNetworkChange() async {
    let rig = Rig(flows: [leakFlow()], action: .block)
    await rig.start()
    #expect(rig.processes.stopped == [9001, 9002])

    rig.environment.setNetwork(networkB)
    rig.engine.routes.networkMayHaveChanged()
    await rig.tick()

    #expect(rig.engine.networkKey == networkB)
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.processes.stopped.isEmpty)
    rig.engine.shutdown()
}

@MainActor
@Test func routeFreezeReleasedWhenPathLabelledVPN() async {
    let rig = Rig(flows: [leakFlow()], prober: FakeProber([leakRemote: .known(directPath)]), action: .block)
    await rig.start()
    let key = PathKey(interface: en0.key, fingerprint: directPath)
    #expect(rig.status(9001, leakRemote)?.key == key)
    #expect(rig.processes.stopped == [9001, 9002])

    rig.engine.label(key, as: .vpn)

    #expect(rig.status(9001, leakRemote)?.status == .labeledVPN)
    #expect(rig.engine.knownPaths.first { $0.id == key }?.label == .vpn)
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.processes.stopped.isEmpty)
    await rig.tick()
    #expect(rig.processes.stopped.isEmpty)
    rig.engine.shutdown()
}

@MainActor
@Test func routeFreezeReleasedWhenActionChangesToWarn() async {
    let rig = Rig(flows: [leakFlow()], action: .block)
    await rig.start()
    #expect(rig.processes.stopped == [9001, 9002])

    rig.engine.config.routeLeakAction = .warn
    await rig.tick()

    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.processes.stopped.isEmpty)
    rig.engine.shutdown()
}

@MainActor
@Test func routeFreezeReleasedOnPause() async {
    let rig = Rig(flows: [leakFlow()], action: .block)
    await rig.start()
    #expect(rig.processes.stopped == [9001, 9002])

    rig.engine.pause(for: nil)
    await rig.tick()

    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.processes.stopped.isEmpty)
    rig.engine.shutdown()
}

@MainActor
@Test func manualUnfreezeOverridesRouteFreezeUntilNetworkChange() async {
    let rig = Rig(flows: [leakFlow()], action: .block)
    await rig.start()
    #expect(rig.processes.stopped == [9001, 9002])

    rig.engine.unfreeze(rig.engine.controlledApps.first { $0.name == "Cursor" }!)
    #expect(rig.processes.stopped.isEmpty)
    #expect(rig.engine.controlledApps.first { $0.name == "Cursor" }?.isOverridden == true)
    await rig.tick()
    await rig.tick()
    #expect(rig.processes.stopped.isEmpty)
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)

    rig.environment.setNetwork(networkB)
    rig.engine.routes.networkMayHaveChanged()
    await rig.tick()
    #expect(rig.engine.controlledApps.first { $0.name == "Cursor" }?.isOverridden == false)

    // The new network gets its own reference; the leak is still there.
    await rig.engine.checkNow()
    await rig.engine.settleRoutes()
    #expect(rig.processes.stopped == [9001, 9002])
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])
    rig.engine.shutdown()
}

@MainActor
@Test func allowListedDestinationDoesNotReact() async {
    let other = IPAddress("93.184.216.34")!
    let rig = Rig(
        flows: [leakFlow(), flow(9002, to: other, via: en0)], action: .block,
        routes: [leakRemote: "en0", other: "en0"]
    )
    rig.engine.allowDestination(RouteAllowEntry(parsing: "77.88.0.0/16")!, for: nil)
    rig.engine.allowDestination(RouteAllowEntry(parsing: "93.184.216.0/24")!, for: rig.cursor)
    await rig.start()
    await rig.tick()

    #expect(rig.status(9001, leakRemote)?.status == .allowed)
    #expect(rig.status(9002, other)?.status == .allowed)
    #expect(rig.routeEvents.isEmpty)
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.processes.stopped.isEmpty)
    rig.engine.shutdown()
}

@MainActor
@Test func fingerprintFromOldNetworkIsDiscarded() async {
    let remote = IPAddress("140.82.112.21")!
    let oldPath = PathFingerprint(hops: [.address(IPAddress("10.8.0.1")!), .silent, .silent])
    let prober = GatedProber(gated: remote, answers: [.known(oldPath), .known(silentPath)])
    let rig = Rig(flows: [flow(9001, to: remote)], prober: prober)
    rig.engine.start()
    await rig.engine.checkNow()
    await until { prober.calls == 1 }
    #expect(prober.calls == 1)

    rig.environment.setNetwork(networkB)
    rig.engine.routes.networkMayHaveChanged()
    await rig.engine.scanRoutesNow()
    #expect(rig.engine.networkKey == networkB)

    // The probe started in network A ends now: its answer must not land in network B.
    // Network B's own probe (the IP check passed, its reference is being built) waits meanwhile.
    prober.release(0)
    await until { prober.calls == 2 && rig.engine.routes.probesInFlight == 1 }
    #expect(rig.engine.routes.probesInFlight == 1)
    #expect(rig.status(9001, remote)?.key == nil)
    #expect(rig.status(9001, remote)?.status == .checking)

    await rig.engine.checkNow()
    prober.release(1)
    await rig.engine.settleRoutes()
    #expect(rig.status(9001, remote)?.key == PathKey(interface: utun10.key, fingerprint: silentPath))
    #expect(rig.status(9001, remote)?.status == .asReference)
    rig.engine.shutdown()
}

@MainActor
@Test func manyDestinationsProbeAtMostFourAtOnce() async {
    let remotes = (0..<50).map { IPAddress("151.101.\($0 / 10).\($0 % 10 + 1)")! }
    let prober = FakeProber(delay: .milliseconds(20))
    let rig = Rig(flows: remotes.enumerated().map { flow(9001, to: $1, port: UInt16(50_000 + $0)) }, prober: prober)
    await rig.start()

    #expect(Set(prober.calls).isSuperset(of: remotes))
    #expect(prober.maxRunning <= 4)
    #expect(prober.maxRunning > 1)
    #expect(remotes.allSatisfy { rig.status(9001, $0)?.status == .asReference })
    rig.engine.shutdown()
}

@MainActor
@Test func sameDestinationProbedOncePerCachePeriod() async {
    let remote = IPAddress("140.82.112.21")!
    let prober = FakeProber()
    let rig = Rig(flows: [flow(9001, to: remote), flow(9002, to: remote, port: 50_001)], prober: prober)
    await rig.start()
    await rig.tick()
    await rig.tick()

    #expect(prober.calls.filter { $0 == remote }.count == 1)
    #expect(rig.status(9002, remote)?.status == .asReference)
    rig.engine.shutdown()
}

@MainActor
@Test func proxyClientDetectedFromProcessList() async {
    let singBox = ProcessRecord(pid: 700, ppid: 1, name: "sing-box", path: "/opt/homebrew/bin/sing-box")
    let rig = Rig(
        flows: [flow(9001, to: IPAddress("140.82.112.21")!), flow(9002, to: telegramRemote)],
        action: .block, extraProcesses: [singBox]
    )
    await rig.start()
    await rig.tick()

    #expect(rig.engine.proxyClient == "sing-box")
    let statuses = rig.engine.appFlows.values.flatMap(\.values).joined().map(\.status)
    #expect(statuses.count == 2)
    #expect(statuses.allSatisfy { $0 == .proxyClient("sing-box") })
    #expect(rig.routeEvents == [.proxyClient(name: "sing-box")])
    #expect(rig.routeJournal == [.proxyClient(name: "sing-box")])
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.processes.stopped.isEmpty)
    rig.engine.shutdown()
}

@MainActor
@Test func dropWithoutFilterActsAsWarn() async {
    let rig = Rig(flows: [leakFlow()], action: .drop)
    await rig.start()
    await rig.tick()

    #expect(rig.routeEvents == [.routeLeak(app: "Cursor", host: nil, remote: "77.88.55.88:443", action: .warn, connection: rig.leaked())])
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.processes.stopped.isEmpty)
    #expect(rig.processes.count(SIGKILL) == 0)
    rig.engine.shutdown()
}

@MainActor
@Test func existingIPBlockUnaffected() async {
    let prober = FakeProber()
    let rig = Rig(flows: [leakFlow()], prober: prober, action: .kill, ip: snapshot("95.165.10.20", country: "RU"))
    await rig.start()
    await rig.tick()

    #expect(rig.engine.phase == .blocked(.notAllowed(IPAddress("95.165.10.20")!, country: "RU")))
    #expect(rig.processes.pids(sent: SIGSTOP) == [9001, 9002])
    #expect(rig.processes.count(SIGKILL) == 0)
    #expect(rig.events.count == 1)
    #expect(rig.events.contains { if case .blocked(_, ["Cursor"]) = $0 { true } else { false } })
    #expect(rig.environment.resolves == 0)
    #expect(prober.calls.isEmpty)
    #expect(rig.status(9001, leakRemote)?.status == .referenceBlocked)
    #expect(rig.routeJournal.isEmpty)
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    rig.engine.shutdown()
}

// MARK: - Fix round 1

private let telegramLeakRemote = IPAddress("93.184.216.34")!
private let otherDirectPath = PathFingerprint(hops: [
    .address(IPAddress("192.168.1.1")!), .silent, .address(IPAddress("10.11.12.200")!),
])

/// Cursor and Telegram both go around the tunnel through en0, on two different known paths.
@MainActor
private func twoLeakingApps() -> Rig {
    Rig(
        flows: [leakFlow(), flow(9200, to: telegramLeakRemote, via: en0)],
        prober: FakeProber([leakRemote: .known(directPath), telegramLeakRemote: .known(otherDirectPath)]),
        action: .block, withTelegram: true, routes: [leakRemote: "en0", telegramLeakRemote: "en0"]
    )
}

@MainActor
@Test func failedProbeKeepsAutomaticLeakFrozen() async {
    let rig = Rig(flows: [leakFlow()], prober: FakeProber([leakRemote: .failed]), action: .block)
    await rig.start()
    await rig.tick()

    #expect(rig.status(9001, leakRemote)?.status == .leak(auto: true))
    #expect(rig.status(9001, leakRemote)?.key == nil)
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])
    #expect(rig.processes.stopped == [9001, 9002])
    rig.engine.shutdown()
}

@MainActor
@Test func labellingOnePathThawsOnlyThatApp() async {
    let rig = twoLeakingApps()
    await rig.start()
    #expect(rig.processes.stopped == [9001, 9002, 9200])
    let telegram = rig.engine.config.apps[1].id
    let mark = rig.processes.mark

    rig.engine.label(PathKey(interface: en0.key, fingerprint: directPath), as: .vpn)

    #expect(rig.engine.routeFrozenRuleIDs == [telegram])
    #expect(rig.processes.stopped == [9200])
    #expect(!rig.processes.pids(sent: SIGCONT, since: mark).contains(9200))
    #expect(!rig.processes.pids(sent: SIGSTOP, since: mark).contains(9200))
    rig.engine.shutdown()
}

@MainActor
@Test func manualUnfreezeSurvivesLabellingAnotherPath() async {
    let rig = twoLeakingApps()
    await rig.start()
    rig.engine.unfreeze(rig.engine.controlledApps.first { $0.name == "Telegram" }!)
    #expect(rig.processes.stopped == [9001, 9002])

    rig.engine.label(PathKey(interface: en0.key, fingerprint: directPath), as: .vpn)
    await rig.tick()

    #expect(rig.processes.stopped.isEmpty)
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.engine.controlledApps.first { $0.name == "Telegram" }?.isOverridden == true)
    rig.engine.shutdown()
}

@MainActor
@Test func allowingTheDestinationThawsTheApp() async {
    let rig = Rig(flows: [leakFlow()], action: .block)
    await rig.start()
    #expect(rig.processes.stopped == [9001, 9002])

    rig.engine.allowDestination(RouteAllowEntry(parsing: "77.88.0.0/16")!, for: rig.cursor)

    #expect(rig.status(9001, leakRemote)?.status == .allowed)
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.processes.stopped.isEmpty)
    rig.engine.shutdown()
}

/// A process rule (`zsh → …`) decides for that process only: «Разрешить» lets zsh through while the app's
/// main process going to the same address still goes around the VPN, by the common rule; removing it
/// brings zsh back under the common rule.
@MainActor
@Test func processRuleAppliesToThatProcessOnly() async {
    let rig = Rig(flows: [leakFlow(), flow(9002, to: leakRemote, via: en0, port: 50_001)], action: .block)
    await rig.start()
    #expect(rig.processes.stopped == [9001, 9002])

    let destination = RouteAllowEntry(parsing: "77.88.0.0/16")!
    rig.engine.setProcessRule(process: "zsh", destination: destination, action: .off)

    #expect(rig.status(9002, leakRemote)?.status == .allowed)
    if case .leak = rig.status(9001, leakRemote)?.status {} else {
        Issue.record("Cursor's own connection should still go around the VPN")
    }
    #expect(rig.processes.stopped == [9001, 9002])

    rig.engine.setProcessRule(process: "zsh", destination: destination, action: .warn)
    #expect(rig.engine.config.routeProcessRules.count == 1)
    #expect(rig.engine.config.routeProcessRules.first?.action == .warn)
    if case .leak = rig.status(9002, leakRemote)?.status {} else {
        Issue.record("«Предупреждать»: zsh's connection is still a leak, only the reaction changes")
    }

    rig.engine.setProcessRule(process: "zsh", destination: destination, action: nil)
    #expect(rig.engine.config.routeProcessRules.isEmpty)
    rig.engine.shutdown()
}

/// A stricter rule acts where the common setting only warns: «Заморозить программу» for zsh freezes
/// the app, and a later config edit does not thaw it while the rule stays.
@MainActor
@Test func processRuleCanBeStricterThanTheCommonOne() async {
    let rig = Rig(flows: [flow(9002, to: leakRemote, via: en0, port: 50_001)], action: .warn)
    await rig.start()
    #expect(rig.processes.stopped.isEmpty)

    rig.engine.setProcessRule(process: "zsh", destination: RouteAllowEntry(parsing: "77.88.0.0/16")!, action: .block)
    await rig.tick()
    #expect(rig.processes.stopped == [9001, 9002])

    rig.engine.config.routeProbeDepth = 4
    #expect(rig.processes.stopped == [9001, 9002])
    rig.engine.shutdown()
}

/// The «Мониторинг трафика» list writes the config directly: the frozen app thaws all the same.
@MainActor
@Test func editingAllowListInConfigThawsTheApp() async {
    let rig = Rig(flows: [leakFlow()], action: .block)
    await rig.start()
    #expect(rig.processes.stopped == [9001, 9002])

    rig.engine.config.routeAllowed.append(RouteAllowEntry(parsing: "77.88.0.0/16")!)

    #expect(rig.status(9001, leakRemote)?.status == .allowed)
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.processes.stopped.isEmpty)
    rig.engine.shutdown()
}

/// Same for the app's own list (its card under «Программы»).
@MainActor
@Test func editingAppAllowListInConfigThawsTheApp() async {
    let rig = Rig(flows: [leakFlow()], action: .block)
    await rig.start()
    #expect(rig.processes.stopped == [9001, 9002])

    let index = rig.engine.config.apps.firstIndex { $0.id == rig.cursor }!
    rig.engine.config.apps[index].routeAllowed.append(RouteAllowEntry(parsing: "77.88.0.0/16")!)

    #expect(rig.status(9001, leakRemote)?.status == .allowed)
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.processes.stopped.isEmpty)
    rig.engine.shutdown()
}

@MainActor
@Test func noProxyClientEventWithoutAllowedReference() async {
    let singBox = ProcessRecord(pid: 700, ppid: 1, name: "sing-box", path: "/opt/homebrew/bin/sing-box")
    let rig = Rig(
        flows: [flow(9001, to: IPAddress("140.82.112.21")!)], extraProcesses: [singBox],
        ip: snapshot("95.165.10.20", country: "RU")
    )
    // Before the first check: no verdict yet.
    rig.engine.start()
    await rig.engine.scanRoutesNow()
    await rig.engine.settleRoutes()
    #expect(rig.routeEvents.isEmpty)

    // The check blocks the IP.
    await rig.engine.checkNow()
    await rig.engine.settleRoutes()
    await rig.tick()
    #expect(rig.routeEvents.isEmpty)
    #expect(rig.routeJournal.isEmpty)
    rig.engine.shutdown()
}

@MainActor
@Test func manyDirectConnectionsNotifyOnce() async {
    let remotes = (1...5).map { IPAddress("77.88.55.\($0)")! }
    let rig = Rig(
        flows: remotes.enumerated().map { flow(9001, to: $1, via: en0, port: UInt16(50_000 + $0)) },
        routes: Dictionary(uniqueKeysWithValues: remotes.map { ($0, "en0") })
    )
    await rig.start()
    await rig.tick()

    #expect(remotes.allSatisfy { rig.status(9001, $0)?.status == .leak(auto: true) })
    #expect(rig.routeEvents.count == 1)
    #expect(rig.routeJournal.count == 1)
    rig.engine.shutdown()
}

// MARK: - Final review fixes

/// C1. The VPN goes down on the same physical network (the network key does not change):
/// the old tunnel reference must not judge the connections that now go through en0.
@MainActor
@Test(arguments: [RouteLeakAction.block, .kill])
func tunnelGoneOnSameNetworkNeitherFreezesNorKills(action: RouteLeakAction) async {
    let remote = IPAddress("140.82.112.21")!
    let rig = Rig(flows: [flow(9001, to: remote)], action: action, routes: [:])
    await rig.start()
    #expect(rig.status(9001, remote)?.status == .asReference)
    let mark = rig.processes.mark

    rig.environment.setInterfaces([en0], defaultRoute: "en0")
    rig.flows.set([flow(9001, to: remote, via: en0)])
    await rig.tick()
    await rig.tick()
    #expect(rig.status(9001, remote)?.status == .checking)
    #expect(rig.processes.pids(sent: SIGSTOP, since: mark).isEmpty)
    #expect(rig.processes.count(SIGKILL) == 0)
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)

    // The next allowed check builds the reference on en0: the app goes the IP check's way.
    await rig.engine.checkNow()
    await rig.engine.settleRoutes()
    await rig.tick()
    #expect(rig.engine.knownPaths.contains { $0.isReference && $0.id.interface == en0.key })
    #expect(!rig.engine.knownPaths.contains { $0.isReference && $0.id.interface == utun10.key })
    #expect(rig.status(9001, remote)?.status == .asReference)
    #expect(rig.processes.pids(sent: SIGSTOP, since: mark).isEmpty)
    #expect(rig.processes.count(SIGKILL) == 0)
    #expect(rig.processes.stopped.isEmpty)
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.routeEvents.isEmpty)
    rig.engine.shutdown()
}

/// C1 (c). The reference moves onto the frozen app's path: once rebuilt, the app runs again.
@MainActor
@Test func referenceMovingOntoTheAppsPathThawsIt() async {
    let rig = Rig(flows: [leakFlow()], action: .block)
    await rig.start()
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])

    // The VPN client's routes change: the IP check goes through en0 as well now.
    rig.environment.setDefaultRoute("en0")
    rig.engine.routes.networkMayHaveChanged()
    await rig.tick()
    // Nothing is decided while the reference is being rebuilt.
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])
    #expect(rig.processes.stopped == [9001, 9002])

    await rig.engine.checkNow()
    await rig.engine.settleRoutes()
    #expect(rig.status(9001, leakRemote)?.status == .asReference)
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.processes.stopped.isEmpty)
    rig.engine.shutdown()
}

/// I2. With the IP blocked nothing is judged: a label, allow-list or "forget" edit must not thaw a route freeze.
@MainActor
@Test func noRouteThawWhileIPIsBlocked() async {
    let rig = Rig(flows: [leakFlow()], prober: FakeProber([leakRemote: .known(directPath)]), action: .block)
    await rig.start()
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])

    rig.engine.config.allowedCountries = []
    #expect(rig.engine.phase != .protected)
    rig.engine.forgetLabelsOfCurrentNetwork()
    rig.engine.label(PathKey(interface: en0.key, fingerprint: otherDirectPath), as: .vpn)
    rig.engine.allowDestination(RouteAllowEntry(parsing: "203.0.113.0/24")!, for: nil)
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])

    // The IP is fine again and the connection still goes around the VPN: still frozen.
    rig.engine.config.allowedCountries = ["NL"]
    await rig.tick()
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])
    #expect(rig.processes.stopped == [9001, 9002])
    rig.engine.shutdown()
}

/// I2. A label set while the reference is being rebuilt takes effect once it is rebuilt, not before.
@MainActor
@Test func labelDuringReferenceRebuildThawsAfterIt() async {
    let rig = Rig(flows: [leakFlow()], prober: FakeProber([leakRemote: .known(directPath)]), action: .block)
    await rig.start()
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])

    rig.engine.routes.networkMayHaveChanged()
    await rig.tick()
    rig.engine.forgetLabelsOfCurrentNetwork()
    rig.engine.label(PathKey(interface: en0.key, fingerprint: directPath), as: .vpn)
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])
    #expect(rig.processes.stopped == [9001, 9002])

    await rig.engine.checkNow()
    await rig.engine.settleRoutes()
    #expect(rig.status(9001, leakRemote)?.status == .labeledVPN)
    #expect(rig.engine.routeFrozenRuleIDs.isEmpty)
    #expect(rig.processes.stopped.isEmpty)
    rig.engine.shutdown()
}

private let noNetwork = NetworkKey(gateway: nil, gatewayMAC: nil)

/// The system reports a network change and the Mac sees `key` from now on.
@MainActor
private func moveTo(_ key: NetworkKey, _ rig: Rig) async {
    rig.environment.setNetwork(key)
    rig.engine.routes.networkMayHaveChanged()
    await rig.tick()
    await rig.engine.checkNow()
    await rig.engine.settleRoutes()
    await rig.tick()
}

/// I4. Wi-Fi drops for a moment (no gateway) and comes back: the same network, so nothing is
/// reported again, and neither a route freeze nor a hand-unfreeze is let go. Another network is a change.
@MainActor
@Test func briefLossOfGatewayIsNotANetworkChange() async {
    let rig = twoLeakingApps()
    await rig.start()
    let telegram = rig.engine.config.apps[1].id
    rig.engine.unfreeze(rig.engine.controlledApps.first { $0.name == "Telegram" }!)
    #expect(rig.routeEvents.count == 2)
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])

    await moveTo(noNetwork, rig)
    #expect(rig.engine.networkKey == networkA)
    await moveTo(networkA, rig)

    #expect(rig.engine.networkKey == networkA)
    #expect(rig.routeEvents.count == 2)
    #expect(rig.routeJournal.count == 2)
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])
    #expect(rig.engine.controlledApps.first { $0.name == "Telegram" }?.isOverridden == true)
    #expect(rig.processes.stopped == [9001, 9002])

    // Another network: freezes and hand-unfreezes go; the leaks there are news and are reported.
    await moveTo(networkB, rig)
    #expect(rig.engine.networkKey == networkB)
    #expect(rig.routeEvents.count == 4)
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor, telegram])
    #expect(rig.engine.controlledApps.first { $0.name == "Telegram" }?.isOverridden == false)
    rig.engine.shutdown()
}

/// I4. Coming back to a network seen before does not repeat what was reported there.
@MainActor
@Test func reportsAreOncePerNetwork() async {
    let rig = Rig(flows: [leakFlow()], prober: FakeProber([leakRemote: .known(directPath)]))
    await rig.start()
    #expect(rig.routeEvents.count == 1)

    await moveTo(networkB, rig)
    #expect(rig.routeEvents.count == 2)
    await moveTo(networkA, rig)
    #expect(rig.routeEvents.count == 2)
    rig.engine.shutdown()
}

/// I6. The gateway is not read on every scan: once, then on a reported network change (or every 30 s).
@MainActor
@Test func networkKeyIsNotReadEveryScan() async {
    let rig = Rig(flows: [leakFlow()])
    await rig.start()
    let reads = rig.environment.keyReads
    for _ in 0..<5 { await rig.tick() }
    #expect(rig.environment.keyReads == reads)

    rig.engine.routes.networkMayHaveChanged()
    await rig.tick()
    await rig.tick()
    #expect(rig.environment.keyReads == reads + 1)
    rig.engine.shutdown()
}

/// I7. No reverse DNS while the IP is not allowed: the lookup itself would go out around the VPN.
@MainActor
@Test func noPTRLookupsWhileIPBlocked() async {
    let rig = Rig(flows: [leakFlow(), flow(9002, to: telegramRemote)], ip: snapshot("95.165.10.20", country: "RU"))
    await rig.start()
    await rig.tick()
    await rig.tick()
    #expect(rig.status(9001, leakRemote)?.status == .referenceBlocked)
    #expect(rig.environment.lookups == 0)
    rig.engine.shutdown()
}

/// I7. Nor while protection is paused.
@MainActor
@Test func noPTRLookupsWhilePaused() async {
    let rig = Rig(flows: [leakFlow(), flow(9002, to: telegramRemote)])
    rig.engine.pause(for: nil)
    await rig.start()
    await rig.tick()
    #expect(rig.engine.appFlows.isEmpty == false)
    #expect(rig.environment.lookups == 0)
    rig.engine.shutdown()
}

/// M3. A reverse DNS name in a leak report is marked as such: the address owner picks it.
@MainActor
@Test func ptrNameInLeakReportIsMarked() async {
    let remote = IPAddress("140.82.112.21")!
    let rig = Rig(flows: [flow(9001, to: remote)], prober: FakeProber([remote: .known(directPath)]), names: [remote: "edge.example.net"])
    await rig.start()
    await rig.tick()
    #expect(rig.status(9001, remote)?.status == .otherPath)
    #expect(rig.status(9001, remote)?.ptrName == "edge.example.net")

    rig.engine.label(PathKey(interface: utun10.key, fingerprint: directPath), as: .direct)
    #expect(rig.routeEvents.last == .routeLeak(app: "Cursor", host: "edge.example.net (PTR)", remote: "140.82.112.21:443", action: .warn,
        connection: rig.leaked("edge.example.net", to: remote)))
    if case .routeLeak(_, let host, _, _, _) = rig.routeJournal.last {
        #expect(host == "edge.example.net (PTR)")
    } else {
        Issue.record("no routeLeak in the journal")
    }
    rig.engine.shutdown()
}

/// A leak is reported at once, by address; the history gets it under the name that comes later. The
/// notification still finds its row, and none once the history is cleared.
@MainActor
@Test func reportedLeakIsFoundUnderItsLaterName() async throws {
    let rig = Rig(flows: [leakFlow()], prober: FakeProber([leakRemote: .known(directPath)]), names: [leakRemote: "mc.yandex.ru"])
    await rig.start()
    await rig.tick()

    guard case .routeLeak(_, _, _, _, let connection) = try #require(rig.routeEvents.first) else {
        Issue.record("no leak reported")
        return
    }
    #expect(connection == rig.leaked())
    #expect(rig.engine.domainHistory.apps[rig.cursor]?.domains.keys.sorted() == ["mc.yandex.ru"])
    #expect(rig.engine.historyDomain(of: connection) == "mc.yandex.ru")
    #expect(rig.engine.historyDomain(of: LeakedConnection(rule: UUID(), name: "mc.yandex.ru", address: "77.88.55.88", port: 443)) == nil)

    rig.engine.clearDomainHistory(app: nil)
    #expect(rig.engine.historyDomain(of: connection) == nil)
    rig.engine.shutdown()
}

/// Nothing ever names the address: the row is the address itself.
@MainActor
@Test func reportedLeakIsFoundByAddress() async {
    let rig = Rig(flows: [leakFlow()], prober: FakeProber([leakRemote: .known(directPath)]))
    await rig.start()
    await rig.tick()
    #expect(rig.engine.historyDomain(of: rig.leaked()) == "77.88.55.88")
    // Reported by a name the history does not have, as after a restart.
    #expect(rig.engine.historyDomain(of: rig.leaked("gone.example.net")) == "77.88.55.88")
    rig.engine.shutdown()
}

/// A new path is reported with its key in `knownPaths`.
@MainActor
@Test func unknownPathIsReportedWithItsKey() async {
    let remote = IPAddress("140.82.112.21")!
    let rig = Rig(flows: [flow(9001, to: remote)], prober: FakeProber([remote: .known(directPath)]))
    await rig.start()
    await rig.tick()
    let key = PathKey(interface: utun10.key, fingerprint: directPath)
    guard case .routeUnknownPath("Cursor", _, let reported) = rig.routeEvents.first else {
        Issue.record("no new path reported")
        return
    }
    #expect(reported == key)
    #expect(rig.engine.knownPaths.contains { $0.id == reported })
    rig.engine.shutdown()
}

/// M7. Probes waiting their turn for destinations the app no longer talks to are dropped.
@MainActor
@Test func queuedProbesForGoneDestinationsAreDropped() async {
    let remotes = (0..<10).map { IPAddress("151.101.7.\($0 + 1)")! }
    let prober = HoldingProber()
    let rig = Rig(flows: remotes.enumerated().map { flow(9001, to: $1, port: UInt16(50_000 + $0)) }, prober: prober)
    rig.engine.start()
    await rig.engine.checkNow()
    await until { prober.held == 4 }
    #expect(prober.held == 4)

    // Only the four being probed stay; the six still queued are gone from the next scan.
    let probing = prober.calls
    let kept = remotes.enumerated().filter { probing.contains($0.element) }
    rig.flows.set(kept.map { flow(9001, to: $0.element, port: UInt16(50_000 + $0.offset)) })
    await rig.engine.scanRoutesNow()
    prober.open()
    await rig.engine.settleRoutes()

    #expect(Set(prober.calls) == Set(probing))
    #expect(prober.calls.count == 4)
    #expect(kept.allSatisfy { rig.status(9001, $0.element)?.status == .asReference })
    #expect(rig.engine.routes.probesInFlight == 0)
    rig.engine.shutdown()
}

/// I5. A route freeze shows as one: in the app list and in the journal, apart from IP freezes.
@MainActor
@Test func routeFreezeIsVisibleAsSuch() async {
    let rig = Rig(flows: [leakFlow()], prober: FakeProber([leakRemote: .known(directPath)]), action: .block)
    await rig.start()
    let cursor = { rig.engine.controlledApps.first { $0.name == "Cursor" }! }
    #expect(cursor().state == .frozen)
    #expect(cursor().isRouteFrozen)
    #expect(!cursor().isOverridden)
    #expect(rig.engine.journal.entries.map(\.event).contains(.frozen(targets: ["Cursor"], manual: false, reason: .route)))

    rig.engine.label(PathKey(interface: en0.key, fingerprint: directPath), as: .vpn)
    #expect(!cursor().isRouteFrozen)
    #expect(rig.engine.journal.entries.map(\.event).last == .thawed(targets: ["Cursor"], manual: false, reason: .route))
    rig.engine.shutdown()
}

/// I5. Unfreezing a route-frozen app by hand lets it run until the network changes, and says so.
@MainActor
@Test func handUnfreezeOfRouteFreezeIsARouteOverride() async {
    let rig = Rig(flows: [leakFlow()], action: .block)
    await rig.start()
    let cursor = { rig.engine.controlledApps.first { $0.name == "Cursor" }! }
    rig.engine.unfreeze(cursor())
    #expect(cursor().isOverridden)
    #expect(cursor().isRouteOverridden)
    #expect(!cursor().isRouteFrozen)
    #expect(rig.engine.routeOverrides == [rig.cursor])
    #expect(rig.engine.journal.entries.map(\.event).last == .thawed(targets: ["Cursor"], manual: true, reason: .route))
    rig.engine.shutdown()
}

// MARK: - Final review fixes

/// P1. No gateway for a few seconds is the same network: nothing is reset.
@MainActor
@Test func gatewayLostForSecondsChangesNothing() async {
    let rig = Rig(flows: [leakFlow()], prober: FakeProber([leakRemote: .known(directPath)]), action: .block)
    await rig.start()
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])
    let reads = rig.environment.resolves

    rig.environment.setNetwork(noNetwork)
    rig.engine.routes.networkMayHaveChanged()
    await rig.tick()
    rig.offset += 5
    rig.engine.routes.networkMayHaveChanged()
    await rig.tick()
    #expect(rig.engine.networkKey == networkA)

    await moveTo(networkA, rig)
    #expect(rig.engine.networkKey == networkA)
    #expect(rig.engine.routeFrozenRuleIDs == [rig.cursor])
    #expect(rig.processes.stopped == [9001, 9002])
    #expect(rig.routeEvents.count == 1)
    // Rebuilt after the reported change, as before: one build, not one per "no gateway" read.
    #expect(rig.environment.resolves == reads + IPProbe.ipv4Services.count)
    #expect(rig.status(9001, leakRemote)?.status == .leak(auto: true))
    rig.engine.shutdown()
}

/// P1. No gateway that lasts (a tunnel holding the default route, a link without one) becomes the
/// network: the reference is built under it and connections are judged, not «checking» for ever.
@MainActor
@Test func lastingLossOfGatewayBecomesTheNetwork() async {
    let rig = Rig(flows: [flow(9001, to: telegramRemote)])
    await rig.start()
    #expect(rig.status(9001, telegramRemote)?.status == .asReference)

    await moveTo(noNetwork, rig)
    #expect(rig.engine.networkKey == networkA)
    #expect(rig.status(9001, telegramRemote)?.status == .checking)

    // Thirty seconds on, the scans read the gateway again: still none.
    rig.offset += 31
    await rig.tick()
    await rig.engine.settleRoutes()
    #expect(rig.engine.networkKey == noNetwork)
    #expect(rig.engine.knownPaths.contains { $0.id == tunnelReference && $0.isReference })
    #expect(rig.status(9001, telegramRemote)?.status == .asReference)

    // The gateway comes back: judged there after its check, as on any change.
    await moveTo(networkA, rig)
    #expect(rig.engine.networkKey == networkA)
    #expect(rig.status(9001, telegramRemote)?.status == .asReference)
    rig.engine.shutdown()
}

// MARK: - Path retention, interface names, domain interfaces

private let directKey = PathKey(interface: en0.key, fingerprint: directPath)

@MainActor
@Test func pathStaysAfterItsConnectionClosesAndDropsAfterRetention() async {
    let rig = Rig(flows: [leakFlow()], prober: FakeProber([leakRemote: .known(directPath)]))
    await rig.start()
    await rig.tick()
    #expect(rig.engine.knownPaths.first { $0.id == directKey }?.apps == ["Cursor"])
    #expect(rig.engine.knownPaths.first { $0.id == directKey }?.isActive == true)
    // An active path carries no time: it would change on every scan.
    #expect(rig.engine.knownPaths.first { $0.id == directKey }?.lastSeen == nil)
    let closedAt = Date().addingTimeInterval(rig.offset)

    rig.flows.set([])
    rig.offset += 5
    await rig.tick()
    let kept = rig.engine.knownPaths.first { $0.id == directKey }
    #expect(kept?.apps == ["Cursor"])
    #expect(kept?.autoLeak == true)
    #expect(kept?.isActive == false)
    // The time of the last scan that saw it, not of the one that found it gone.
    let lastSeen = kept?.lastSeen
    #expect(lastSeen != nil)
    #expect(lastSeen.map { $0 >= closedAt - 1 && $0 <= closedAt + 5 } == true)
    #expect(rig.engine.appFlows.isEmpty)

    rig.offset += 590
    await rig.tick()
    #expect(rig.engine.knownPaths.contains { $0.id == directKey })

    rig.offset += 20
    await rig.tick()
    #expect(!rig.engine.knownPaths.contains { $0.id == directKey })
    rig.engine.shutdown()
}

@MainActor
@Test func retainedPathBecomesActiveAgainAndUnionsApps() async {
    let rig = Rig(flows: [leakFlow()], prober: FakeProber([leakRemote: .known(directPath)]), withTelegram: true)
    await rig.start()
    rig.flows.set([])
    rig.offset += 30
    await rig.tick()
    #expect(rig.engine.knownPaths.first { $0.id == directKey }?.isActive == false)

    rig.flows.set([flow(9200, to: leakRemote, via: en0, port: 50_001)])
    rig.offset += 30
    await rig.tick()
    let path = rig.engine.knownPaths.first { $0.id == directKey }
    #expect(path?.isActive == true)
    #expect(path?.apps == ["Cursor", "Telegram"])
    rig.engine.shutdown()
}

/// Two scans with nothing changed must not assign `knownPaths`: the menu and settings observe it.
@MainActor
@Test func unchangedPathsAreNotRepublished() async {
    let rig = Rig(flows: [leakFlow()], prober: FakeProber([leakRemote: .known(directPath)]))
    await rig.start()
    await rig.tick()
    let before = rig.engine.knownPaths
    #expect(before.contains { $0.id == directKey && $0.isActive })

    let republished = Mutex(false)
    withObservationTracking {
        _ = rig.engine.routes.knownPaths
    } onChange: {
        republished.withLock { $0 = true }
    }
    for _ in 0..<2 {
        rig.offset += 2
        await rig.tick()
    }
    #expect(!republished.withLock { $0 })
    #expect(rig.engine.knownPaths == before)
    rig.engine.shutdown()
}

@MainActor
@Test func pathSightingsAreClearedOnDepthChange() async {
    let rig = Rig(flows: [leakFlow()], prober: FakeProber([leakRemote: .known(directPath)]))
    await rig.start()
    await rig.tick()
    rig.flows.set([])
    rig.offset += 5
    await rig.tick()
    #expect(rig.engine.knownPaths.first { $0.id == directKey }?.isActive == false)

    // Its fingerprint is of the old depth: kept, it would sit next to the new one.
    rig.engine.routes.depthChanged()
    await rig.tick()
    #expect(!rig.engine.knownPaths.contains { $0.id == directKey })
    rig.engine.shutdown()
}

@MainActor
@Test func referenceNeverUsedByAppsHasNoLastSeen() async {
    let rig = Rig(flows: [])
    await rig.start()
    let reference = rig.engine.knownPaths.first { $0.id == tunnelReference }
    #expect(reference?.isReference == true)
    #expect(reference?.lastSeen == nil)
    #expect(reference?.isActive == true)
    rig.engine.shutdown()
}

@MainActor
@Test func retainedPathsAreClearedOnNetworkChange() async {
    let rig = Rig(flows: [leakFlow()], prober: FakeProber([leakRemote: .known(directPath)]))
    await rig.start()
    await rig.tick()
    rig.flows.set([])
    rig.offset += 5
    await rig.tick()
    #expect(rig.engine.knownPaths.contains { $0.id == directKey })

    await moveTo(networkB, rig)
    #expect(rig.engine.networkKey == networkB)
    #expect(!rig.engine.knownPaths.contains { $0.id == directKey })
    rig.engine.shutdown()
}

@MainActor
@Test func retainedPathsAreClearedOnStop() async {
    let rig = Rig(flows: [leakFlow()], prober: FakeProber([leakRemote: .known(directPath)]))
    await rig.start()
    await rig.tick()
    #expect(rig.engine.knownPaths.contains { $0.id == directKey })
    rig.flows.set([])
    rig.engine.routes.stop()
    #expect(rig.engine.knownPaths.isEmpty)
    rig.engine.shutdown()
}

@MainActor
@Test func interfaceNamesArePublishedForEveryInterface() async {
    let rig = Rig(flows: [])
    await rig.start()
    #expect(rig.engine.interfaceNames[utun10.key] == "utun10")
    #expect(rig.engine.interfaceNames[en0.key] == "en0")
    rig.engine.shutdown()
}

@MainActor
@Test func interfaceMissingFromLaterScanLeavesInterfaceNames() async {
    let rig = Rig(flows: [])
    await rig.start()
    #expect(rig.engine.interfaceNames[utun10.key] == "utun10")

    // The VPN goes down: its old name must not stay.
    rig.environment.setInterfaces([en0], defaultRoute: "en0")
    await rig.tick()
    #expect(rig.engine.interfaceNames[utun10.key] == nil)
    #expect(rig.engine.interfaceNames[en0.key] == "en0")

    // It comes back under another number: one key, the new name.
    let utun11 = NetInterface(name: "utun11", kind: .tunnel, addresses: utun10.addresses, networks: utun10.networks)
    rig.environment.setInterfaces([utun11, en0], defaultRoute: "utun11")
    await rig.tick()
    #expect(rig.engine.interfaceNames[utun10.key] == "utun11")
    #expect(rig.engine.interfaceNames.count == 2)
    rig.engine.shutdown()
}

@MainActor
@Test func interfaceNamesAreClearedOnStop() async {
    let rig = Rig(flows: [])
    await rig.start()
    #expect(!rig.engine.interfaceNames.isEmpty)
    rig.engine.routes.stop()
    #expect(rig.engine.interfaceNames.isEmpty)
    rig.engine.shutdown()
}

@MainActor
@Test func domainRecordsTheInterfaceOfItsConnections() async throws {
    let rig = Rig(
        flows: [leakFlow(), flow(9001, to: IPAddress("140.82.112.21")!, via: utun10, port: 50_002)],
        routes: [leakRemote: "en0"], names: [leakRemote: "yandex.ru", IPAddress("140.82.112.21")!: "github.com"]
    )
    await rig.start()
    await rig.tick()
    await until { rig.engine.domainHistory.apps[rig.cursor]?.domains.count == 2 }
    await rig.tick()

    let domains = try #require(rig.engine.domainHistory.apps[rig.cursor]?.domains)
    #expect(domains["yandex.ru"]?.interfaces == ["en0"])
    #expect(domains["github.com"]?.interfaces == [DomainRecord.tunnelToken])
    // The leak waited for its reverse DNS name: not recorded by address as well.
    #expect(domains[leakRemote.description] == nil)
    #expect(rig.engine.domainHistory.apps[rig.cursor]?.wentAround == true)
    rig.engine.shutdown()
}

/// A connection around the VPN with no name at all (SSH by address) is in the history by address,
/// like the notification names it; one through the tunnel without a name is not.
@MainActor
@Test func namelessLeakIsRecordedByAddress() async throws {
    let tunnelRemote = IPAddress("140.82.112.21")!
    let rig = Rig(
        flows: [leakFlow(), flow(9001, to: tunnelRemote, via: utun10, port: 50_002)],
        routes: [leakRemote: "en0"]
    )
    await rig.start()
    await rig.tick()
    await until { rig.engine.domainHistory.apps[rig.cursor]?.domains[leakRemote.description] != nil }
    await rig.tick()

    let domains = try #require(rig.engine.domainHistory.apps[rig.cursor]?.domains)
    let record = try #require(domains[leakRemote.description])
    #expect(record.wentAround)
    #expect(!record.local)
    #expect(record.sources.isEmpty)
    #expect(record.interfaces == ["en0"])
    #expect(domains[tunnelRemote.description] == nil)
    rig.engine.shutdown()
}
