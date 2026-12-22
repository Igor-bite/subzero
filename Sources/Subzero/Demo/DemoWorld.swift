#if DEBUG
import Darwin
import Foundation
import SubzeroCore
import SubzeroEngine
import SubzeroSystem
import Synchronization

/// The made-up Mac the demo runs on: programs, connections, networks and IP services that exist only in
/// memory. Signals change its state and reach no process: even its pids are above what macOS gives out.
final class DemoWorld: NetworkProbing, ProcessControlling, FlowSource, PathProbing, RouteEnvironment {
    /// What the IP check services answer.
    enum Internet: CaseIterable, Identifiable, Sendable {
        case vpn, foreign, offline, split, dnsLeak

        var id: Self { self }
    }

    struct App: Sendable {
        let rule: AppRule
        /// Executable names: the main process first, the others are its children.
        let executables: [String]
    }

    /// macOS gives out pids up to 99 999.
    static let firstPID: Int32 = 900_001

    /// Fixed ids: a notification of an earlier run still finds its program.
    static let apps: [App] = [
        App(rule: rule("D3300000-0000-4000-8000-000000000001", "Демо-браузер", "Demo Browser"), executables: ["Demo Browser", "Demo Browser Helper"]),
        App(rule: rule("D3300000-0000-4000-8000-000000000002", "Демо-редактор", "Demo Editor"), executables: ["Demo Editor", "Demo Editor Helper", "zsh"]),
        App(rule: rule("D3300000-0000-4000-8000-000000000003", "Демо-мессенджер", "Demo Messenger"), executables: ["Demo Messenger"]),
    ]

    static let tunnel = NetInterface(
        name: "utun4", kind: .tunnel, addresses: [IPAddress("10.8.1.2")!], networks: [IPNetwork("10.8.1.2/32")!]
    )
    /// The IP check's path: through the tunnel, no hop answers.
    static let tunnelPath = PathFingerprint(hops: [.silent, .silent, .silent])

    private static let vpnIP = IPAddress("185.10.10.10")!
    private static let foreignIP = IPAddress("95.165.10.20")!
    private static let vpnResolver = IPAddress("185.10.10.53")!
    private static let foreignResolver = IPAddress("77.88.8.8")!
    private static let referenceAddress = IPAddress("104.16.1.1")!
    private static let proxyClientPath = "/opt/homebrew/bin/sing-box"

    private struct State {
        var internet = Internet.vpn
        /// The second address of the «split» answer: another one each time, or Subzero warns only once.
        var splitCount = 0
        var processes: [ProcessRecord] = []
        var nextPID = DemoWorld.firstPID
        var proxyClientPID: Int32?
        var flows: [Flow] = []
        var nextPort: UInt16 = 50_000
        /// BSD name of the interface each address goes out through; the tunnel for any other.
        var routes: [IPAddress: String] = [:]
        var paths: [IPAddress: PathFingerprint] = [:]
        var names: [IPAddress: String] = [:]
        var network = 1
        /// How many physical interfaces there are: `en0`, `en1`…
        var physicalCount = 1
        var onSignal: (@Sendable (Int32, [String]) -> Void)?

        var interfaces: [NetInterface] { [DemoWorld.tunnel] + (0..<physicalCount).map(physical) }

        func physical(_ index: Int) -> NetInterface {
            let prefix = "192.168.\(index == 0 ? network : 100 + index)"
            return NetInterface(
                name: "en\(index)", kind: .physical, addresses: [IPAddress("\(prefix).10")!], networks: [IPNetwork("\(prefix).0/24")!]
            )
        }
    }

    private let state = Mutex(State())
    /// How long the made-up network takes to answer. Zero in tests.
    private let latency: Duration

    init(latency: Duration = .milliseconds(400)) {
        self.latency = latency
        relaunchApps()
    }

    private static func rule(_ id: String, _ name: String, _ bundle: String) -> AppRule {
        AppRule(id: UUID(uuidString: id)!, name: name, kind: .bundle(path: "/Applications/\(bundle).app"))
    }

    /// Called when a signal changed something: the signal and the names of the programs it reached.
    func onSignal(_ action: @escaping @Sendable (Int32, [String]) -> Void) {
        state.withLock { $0.onSignal = action }
    }

    // MARK: Changing it

    func setInternet(_ internet: Internet) {
        state.withLock { state in
            state.internet = internet
            if internet == .split { state.splitCount += 1 }
        }
    }

    /// Every program starts anew, each with one connection through the VPN; everything else is closed.
    func relaunchApps() {
        state.withLock { state in
            let client = state.proxyClientPID
            state.processes.removeAll { $0.pid != client }
            state.flows = []
            for (index, app) in Self.apps.enumerated() {
                guard case .bundle(let bundle) = app.rule.kind else { continue }
                let main = state.nextPID
                for name in app.executables {
                    let pid = state.nextPID
                    state.nextPID += 1
                    state.processes.append(ProcessRecord(
                        pid: pid, ppid: pid == main ? 1 : main, name: String(name.prefix(15)),
                        path: name == "zsh" ? "/bin/zsh" : "\(bundle)/Contents/MacOS/\(name)"
                    ))
                }
                let remote = IPAddress("192.0.2.\(index + 1)")!
                state.names[remote] = "vpn-\(index + 1).example.com"
                state.flows.append(Self.flow(pid: main, to: remote, via: Self.tunnel, in: &state))
            }
        }
    }

    /// A VPN client with its own TUN starts or quits.
    func setProxyClient(running: Bool) {
        state.withLock { state in
            if let pid = state.proxyClientPID { state.processes.removeAll { $0.pid == pid } }
            state.proxyClientPID = nil
            guard running else { return }
            state.proxyClientPID = state.nextPID
            state.processes.append(ProcessRecord(pid: state.nextPID, ppid: 1, name: "sing-box", path: Self.proxyClientPath))
            state.nextPID += 1
        }
    }

    /// Another Wi-Fi: another gateway, and the connections of the old one are gone.
    func changeNetwork() {
        state.withLock { state in
            state.network = state.network % 50 + 1
            state.physicalCount = 1
            state.flows.removeAll { $0.local != Self.tunnel.addresses[0] }
        }
    }

    /// The physical interface number `index`, there from now on.
    func physicalInterface(_ index: Int) -> NetInterface {
        state.withLock { state in
            state.physicalCount = max(state.physicalCount, index + 1)
            return state.physical(index)
        }
    }

    /// Where `remote` is, before a program connects to it.
    func place(_ remote: IPAddress, via interface: NetInterface, path: PathFingerprint, name: String) {
        state.withLock { state in
            state.routes[remote] = interface.name
            state.paths[remote] = path
            state.names[remote] = name
        }
    }

    /// A connection of `pid` to `remote`, not open yet: a filter may still drop it.
    func newFlow(pid: Int32, to remote: IPAddress, via interface: NetInterface) -> Flow {
        state.withLock { Self.flow(pid: pid, to: remote, via: interface, in: &$0) }
    }

    func open(_ flow: Flow) {
        state.withLock { state in
            guard state.processes.contains(where: { $0.pid == flow.pid }) else { return }
            state.flows.append(flow)
        }
    }

    private static func flow(pid: Int32, to remote: IPAddress, via interface: NetInterface, in state: inout State) -> Flow {
        defer { state.nextPort = state.nextPort == .max ? 50_000 : state.nextPort + 1 }
        return Flow(
            pid: pid, proto: .tcp, local: interface.addresses.first, localPort: state.nextPort,
            remote: remote, remotePort: 443, host: nil, hostSource: nil
        )
    }

    /// The main process of every program that runs and is not frozen, by rule.
    var activeApps: [(rule: AppRule, process: ProcessRecord)] {
        let processes = state.withLock { $0.processes }
        return Self.apps.compactMap { app in
            processes.first { Self.rule(of: $0, in: processes)?.id == app.rule.id && $0.ppid == 1 && !$0.isStopped }.map { (app.rule, $0) }
        }
    }

    private static func rule(of process: ProcessRecord, in processes: [ProcessRecord]) -> AppRule? {
        let root = process.ppid == 1 ? process : processes.first { $0.pid == process.ppid } ?? process
        return apps.first { app in
            if case .bundle(let path) = app.rule.kind { root.path?.hasPrefix(path + "/") == true } else { false }
        }?.rule
    }

    // MARK: ProcessControlling

    func snapshot(includeInterpreterArguments: Bool) -> [ProcessRecord] {
        state.withLock { $0.processes }
    }

    /// Changes only this world. There is no `kill(2)` here.
    @discardableResult
    func send(_ signal: Int32, to pids: Set<Int32>) -> Int {
        let (count, names, report) = state.withLock { state in
            let hit = state.processes.filter { process in
                guard pids.contains(process.pid) else { return false }
                return switch signal {
                case SIGSTOP: !process.isStopped
                case SIGCONT: process.isStopped
                case SIGKILL: true
                default: false
                }
            }
            let all = state.processes
            let names = Self.apps.map(\.rule).filter { rule in hit.contains { Self.rule(of: $0, in: all)?.id == rule.id } }.map(\.name)
            let changed = Set(hit.map(\.pid))
            if signal == SIGKILL {
                state.processes.removeAll { changed.contains($0.pid) }
                state.flows.removeAll { changed.contains($0.pid) }
            } else {
                state.processes = state.processes.map { changed.contains($0.pid) ? $0.with(isStopped: signal == SIGSTOP) : $0 }
            }
            return (all.filter { pids.contains($0.pid) }.count, names, state.onSignal)
        }
        if !names.isEmpty { report?(signal, names) }
        return count
    }

    // MARK: NetworkProbing

    func snapshot(includeIPv6: Bool, includeDNS: Bool) async -> NetworkSnapshot {
        try? await Task.sleep(for: latency)
        let (internet, splitCount) = state.withLock { ($0.internet, $0.splitCount) }
        let services = IPProbe.ipv4Services.compactMap { $0.host() }
        func answers(_ ip: (Int) -> IPAddress?) -> [ServiceAnswer] {
            services.enumerated().map { index, service in
                let ip = ip(index)
                return ServiceAnswer(
                    service: service, family: .v4, ip: ip, failure: ip == nil ? .network(code: URLError.notConnectedToInternet.rawValue) : nil,
                    duration: 0.1 + Double(index) * 0.05
                )
            }
        }
        func agreed(_ ip: IPAddress, _ country: String, resolver: IPAddress = Self.vpnResolver, resolverCountry: String = "NL") -> NetworkSnapshot {
            NetworkSnapshot(
                ipv4: .agreed(ip, votes: services.count), ipv6: .none, countries: [ip: country, resolver: resolverCountry],
                dnsResolver: includeDNS ? resolver : nil, services: answers { _ in ip }
            )
        }
        switch internet {
        case .vpn: return agreed(Self.vpnIP, "NL")
        case .foreign: return agreed(Self.foreignIP, "RU")
        case .dnsLeak: return agreed(Self.vpnIP, "NL", resolver: Self.foreignResolver, resolverCountry: "RU")
        case .offline: return NetworkSnapshot(ipv4: .none, ipv6: .none, countries: [:], services: answers { _ in nil })
        case .split:
            let second = IPAddress("185.10.11.\(splitCount % 250 + 1)")!
            return NetworkSnapshot(
                ipv4: .disagreement([Self.vpnIP: services.count - 1, second: 1]), ipv6: .none,
                countries: [Self.vpnIP: "NL", second: "DE", Self.vpnResolver: "NL"], dnsResolver: includeDNS ? Self.vpnResolver : nil,
                services: answers { $0 == services.count - 1 ? second : Self.vpnIP }
            )
        }
    }

    // MARK: Routes

    func flows(for pids: Set<Int32>) async -> [Flow] {
        state.withLock { $0.flows.filter { pids.contains($0.pid) } }
    }

    func fingerprint(to target: IPAddress, depth: Int) async -> FingerprintState {
        try? await Task.sleep(for: latency)
        return .known(state.withLock { $0.paths[target] } ?? Self.tunnelPath)
    }

    func interfaces() -> [NetInterface] { state.withLock { $0.interfaces } }

    func routeInterface(for remote: IPAddress, in interfaces: [NetInterface]) -> String? {
        state.withLock { $0.routes[remote] } ?? Self.tunnel.name
    }

    func networkKey() -> NetworkKey {
        let network = state.withLock { $0.network }
        return NetworkKey(gateway: "192.168.\(network).1", gatewayMAC: "02:00:00:00:00:" + String(format: "%02x", network))
    }

    func resolve(_ host: String) async -> [IPAddress] { [Self.referenceAddress] }

    func reverseName(_ ip: IPAddress) async -> String? {
        try? await Task.sleep(for: latency)
        return state.withLock { $0.names[ip] }
    }
}
#endif
