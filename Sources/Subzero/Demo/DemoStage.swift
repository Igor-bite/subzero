#if DEBUG
import Darwin
import Foundation
import Observation
import SubzeroCore
import SubzeroEngine
import SubzeroSystem

/// The demo's scenarios: a real `GuardEngine` wired to a `DemoWorld`, and the buttons that make something happen in it.
@MainActor @Observable
final class DemoStage {
    /// A signal Subzero would have sent on a real Mac.
    struct SignalLine: Identifiable {
        let id = UUID()
        let at = Date()
        let signal: Int32
        let apps: [String]
    }

    let engine: GuardEngine
    private(set) var internet = DemoWorld.Internet.vpn
    private(set) var proxyClientRuns = false
    /// Latest first.
    private(set) var signals: [SignalLine] = []

    @ObservationIgnored let world: DemoWorld
    @ObservationIgnored let filter = DemoFilter()
    @ObservationIgnored private var turn = 0
    /// Leaks of each program in this network: Subzero reports one per program and interface, so each goes out through a new one.
    @ObservationIgnored private var leaks: [UUID: Int] = [:]
    @ObservationIgnored private var addresses = 0

    static let signalsKept = 30
    private static let hosts = ["metrics.example.com", "api.example.net", "cdn.example.org", "sync.example.com", "push.example.net"]

    init(configURL: URL = DemoMode.configURL, latency: Duration = .milliseconds(400)) {
        let world = DemoWorld(latency: latency)
        self.world = world
        // In memory where it can be, and never the default of a parameter: those are the real system.
        engine = GuardEngine(
            store: ConfigStore(url: configURL), defaults: nil, probe: world, processes: world, safari: nil, journal: nil,
            observesSystem: false,
            routes: RouteDependencies(flows: world, prober: world, environment: world, labels: nil, filter: filter, domains: nil)
        )
        engine.config = Self.config
        world.onSignal { [weak self] signal, apps in
            Task { @MainActor in self?.note(signal, apps) }
        }
    }

    static var config: GuardConfig {
        var config = GuardConfig()
        config.allowedCountries = ["NL", "DE"]
        config.apps = DemoWorld.apps.map(\.rule)
        config.safariSites = []
        config.checkInterval = 10
        config.grace = 60
        config.routeMonitor = true
        return config
    }

    /// Some program can open a connection: it runs and is not frozen.
    var canConnect: Bool {
        engine.controlledApps.contains { app in app.state == .running && DemoWorld.apps.contains { $0.rule.id == app.id } }
    }

    // MARK: Scenarios

    func setInternet(_ internet: DemoWorld.Internet) {
        self.internet = internet
        world.setInternet(internet)
        engine.requestCheck()
    }

    /// A connection past the VPN, through a physical interface.
    /// - Parameter named: its domain is known at once; otherwise only the address is, and the name comes a moment later.
    func leak(named: Bool) {
        guard let app = nextApp() else { return }
        let index = leaks[app.rule.id, default: 0]
        leaks[app.rule.id] = index + 1
        let gateway = Hop.address(IPAddress("192.168.\(index == 0 ? 1 : 100 + index).1")!)
        connect(app, block: "198.51.100", via: world.physicalInterface(index), path: PathFingerprint(hops: [gateway, .silent, .silent]), named: named)
    }

    /// A connection through the tunnel by a path nobody has seen yet.
    func newPath() {
        guard let app = nextApp() else { return }
        let hop = Hop.address(IPAddress("10.60.\(addresses / 250 % 250).\(addresses % 250 + 1)")!)
        connect(app, block: "203.0.113", via: DemoWorld.tunnel, path: PathFingerprint(hops: [hop, .silent, .silent]), named: true)
    }

    func changeNetwork() {
        leaks = [:]
        world.changeNetwork()
        engine.debugNetworkChange()
    }

    func setProxyClient(running: Bool) {
        proxyClientRuns = running
        world.setProxyClient(running: running)
    }

    func relaunchApps() {
        world.relaunchApps()
    }

    // MARK: Private

    /// The programs take turns.
    private func nextApp() -> (rule: AppRule, process: ProcessRecord)? {
        let apps = world.activeApps
        guard !apps.isEmpty else { return nil }
        defer { turn += 1 }
        return apps[turn % apps.count]
    }

    /// - Parameter block: the first three bytes of the address; the documentation ranges, nobody's.
    private func connect(
        _ app: (rule: AppRule, process: ProcessRecord), block: String, via interface: NetInterface, path: PathFingerprint, named: Bool
    ) {
        let remote = IPAddress("\(block).\(addresses % 250 + 1)")!
        let host = Self.hosts[addresses % Self.hosts.count]
        addresses += 1
        world.place(remote, via: interface, path: path, name: host)
        let flow = world.newFlow(pid: app.process.pid, to: remote, via: interface)
        let seen = Flow(
            pid: flow.pid, proto: flow.proto, local: flow.local, localPort: flow.localPort, remote: remote, remotePort: flow.remotePort,
            host: named ? host : nil, hostSource: named ? .system : nil
        )
        filter.decide(DemoFilter.Attempt(flow: seen, interface: interface, process: app.process.displayName) { [world] in world.open(flow) })
    }

    private func note(_ signal: Int32, _ apps: [String]) {
        signals.insert(SignalLine(signal: signal, apps: apps), at: 0)
        if signals.count > Self.signalsKept { signals.removeLast(signals.count - Self.signalsKept) }
    }
}
#endif
