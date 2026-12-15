import Darwin
import Foundation
import Synchronization
import SubzeroCore
import SubzeroSystem

/// Live connections of given processes. `SocketScanner` (libproc) is the real one.
public protocol FlowSource: Sendable {
    func flows(for pids: Set<Int32>) async -> [Flow]
}

/// Path fingerprints by TTL-limited probes. `HopProber` is the real one.
public protocol PathProbing: Sendable {
    func fingerprint(to target: IPAddress, depth: Int) async -> FingerprintState
}

/// Where the domain history is kept. `DomainHistoryStore` is the real one.
/// Both are called off the main actor, one at a time.
public protocol DomainHistoryStoring: Sendable {
    func load() -> DomainHistoryLoad
    func save(_ history: DomainHistory) throws
}

extension SocketScanner: FlowSource {}
extension HopProber: PathProbing {}
extension DomainHistoryStore: DomainHistoryStoring {}

/// What the route monitor asks of the system besides connections and probes.
/// The synchronous calls make syscalls: the monitor runs them off the main actor.
public protocol RouteEnvironment: Sendable {
    func interfaces() -> [NetInterface]
    /// BSD name of the interface the system routes `remote` through, one of `interfaces`.
    func routeInterface(for remote: IPAddress, in interfaces: [NetInterface]) -> String?
    func networkKey() -> NetworkKey
    /// IPv4 addresses of `host`; empty when it does not resolve in time.
    func resolve(_ host: String) async -> [IPAddress]
    /// PTR name of `ip`; nil when there is none. Returns only when the lookup has really ended:
    /// the monitor holds one of its few lookup slots until then.
    func reverseName(_ ip: IPAddress) async -> String?
}

/// The real environment: interface table, routing table, gateway, system resolver.
public struct SystemRouteEnvironment: RouteEnvironment {
    static let resolveTimeout: TimeInterval = 5

    public init() {}

    public func interfaces() -> [NetInterface] { InterfaceTable.current() }

    public func routeInterface(for remote: IPAddress, in interfaces: [NetInterface]) -> String? {
        RouteLookup.interfaceName(for: remote, in: interfaces)
    }

    public func networkKey() -> NetworkKey { NetworkIdentity.current() }

    /// getaddrinfo cannot be cancelled, so a stuck lookup is abandoned, not awaited.
    public func resolve(_ host: String) async -> [IPAddress] {
        await withCheckedContinuation { (continuation: CheckedContinuation<[IPAddress], Never>) in
            let once = Once()
            DispatchQueue.global(qos: .utility).async {
                let result = Self.blockingResolve(host)
                if once.claim() { continuation.resume(returning: result) }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.resolveTimeout) {
                if once.claim() { continuation.resume(returning: []) }
            }
        }
    }

    public func reverseName(_ ip: IPAddress) async -> String? {
        await ReverseDNS.name(for: ip)
    }

    static func blockingResolve(_ host: String) -> [IPAddress] {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return [] }
        defer { freeaddrinfo(list) }
        var result: [IPAddress] = []
        for entry in sequence(first: first, next: { $0.pointee.ai_next }) {
            guard entry.pointee.ai_family == AF_INET, let sa = entry.pointee.ai_addr else { continue }
            let address = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                var raw = sin.pointee.sin_addr
                return IPAddress(bytes: withUnsafeBytes(of: &raw) { Array($0) })
            }
            if let address, !result.contains(address) { result.append(address) }
        }
        return result
    }
}

/// The app's side of the content filter, as the route monitor drives it. `FilterLink` is the real one.
@MainActor
public protocol FilterControlling: AnyObject, Sendable {
    var state: FilterLinkState { get }
    var onStateChange: (@MainActor (FilterLinkState) -> Void)? { get set }
    var onFlowEvents: (@MainActor ([FilterFlowEvent]) -> Void)? { get set }
    var onHostEvents: (@MainActor ([FilterHostEvent]) -> Void)? { get set }
    var onProbeRequest: (@MainActor (ProbeRequest) -> Void)? { get set }
    /// - Parameter explicit: the user asked for it; a launch leaves a filter turned off in System Settings off.
    func enable(explicit: Bool)
    func disable()
    func uninstall() async
    /// Also the heartbeat: the extension takes a silent app for a crashed one.
    func send(_ snapshot: FilterSnapshot)
    /// Blocks until the extension has taken the last snapshot sent, at most `timeout` seconds.
    func flush(timeout: TimeInterval)
    func sendProbeResult(_ request: ProbeRequest, _ state: FingerprintState)
}

extension FilterLink: FilterControlling {}

/// Everything the route monitor talks to. Tests plug in fakes.
public struct RouteDependencies: Sendable {
    public var flows: any FlowSource
    public var prober: any PathProbing
    public var environment: any RouteEnvironment
    /// Where path labels are kept; `nil` keeps them in memory only.
    public var labels: PathLabelStore?
    /// The content filter; `nil` when this build has no extension (connections come from libproc only).
    public var filter: (any FilterControlling)?
    /// Where the domain history is kept; `nil` keeps it in memory only.
    public var domains: (any DomainHistoryStoring)?

    public init(
        flows: any FlowSource, prober: any PathProbing, environment: any RouteEnvironment, labels: PathLabelStore?,
        filter: (any FilterControlling)? = nil, domains: (any DomainHistoryStoring)? = nil
    ) {
        self.flows = flows
        self.prober = prober
        self.environment = environment
        self.labels = labels
        self.filter = filter
        self.domains = domains
    }

    /// libproc sockets, ICMP probes, the system's tables, the default label and domain history files;
    /// the content filter when the extension is embedded in the app.
    @MainActor
    public static var system: RouteDependencies {
        RouteDependencies(
            flows: SocketScanner(), prober: HopProber(), environment: SystemRouteEnvironment(), labels: PathLabelStore(),
            filter: FilterConfiguration.fromMainBundle().map { FilterLink(configuration: $0) }, domains: DomainHistoryStore()
        )
    }
}

/// Lets exactly one of several racing callbacks through.
private final class Once: Sendable {
    private let claimed = Mutex(false)

    func claim() -> Bool {
        claimed.withLock { claimed in
            defer { claimed = true }
            return !claimed
        }
    }
}
