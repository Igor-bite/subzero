import Foundation

/// Whether a connection goes through the VPN, as far as Subzero can tell.
public enum RouteStatus: Codable, Equatable, Sendable {
    case local
    case allowed
    case proxyClient(String)
    case referenceBlocked
    case checking
    case undetermined
    case asReference
    case labeledVPN
    /// `auto`: decided by the tunnel-reference rule rather than a user's label.
    case leak(auto: Bool)
    case otherPath
}

/// What the current network knows about paths.
public struct RouteContext: Codable, Equatable, Sendable {
    /// Paths the IP check went through.
    public let references: [PathKey]
    /// The IP check's verdict is "allowed".
    public let referenceAllowed: Bool
    /// The user's labels for paths in the current network.
    public let labels: [PathKey: PathLabel]
    /// Destinations allowed for every app.
    public let allowed: [RouteAllowEntry]
    /// Interface key → name of the proxy client recognised on it.
    public let proxyInterfaces: [String: String]

    public init(
        references: [PathKey], referenceAllowed: Bool, labels: [PathKey: PathLabel],
        allowed: [RouteAllowEntry], proxyInterfaces: [String: String]
    ) {
        self.references = references
        self.referenceAllowed = referenceAllowed
        self.labels = labels
        self.allowed = allowed
        self.proxyInterfaces = proxyInterfaces
    }

    private enum CodingKeys: String, CodingKey {
        case references, referenceAllowed, labels, allowed, proxyInterfaces
    }

    // Crosses XPC to the filter extension: a peer of another build may leave out the optional
    // parts, and an allow entry of a kind this build does not know is skipped, not fatal.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        references = try c.decode([PathKey].self, forKey: .references)
        referenceAllowed = try c.decode(Bool.self, forKey: .referenceAllowed)
        labels = try c.decodeIfPresent([PathKey: PathLabel].self, forKey: .labels) ?? [:]
        allowed = RouteAllowEntry.lossyList(in: c, forKey: .allowed)
        proxyInterfaces = try c.decodeIfPresent([String: String].self, forKey: .proxyInterfaces) ?? [:]
    }

    /// The reference goes through tunnels while this connection does not.
    fileprivate func bypassesTunnelReference(_ interface: NetInterface) -> Bool {
        !references.isEmpty && references.allSatisfy { $0.interface.hasPrefix("tunnel:") }
            && interface.kind == .physical
    }
}

/// Decides a connection's status. The first check that applies wins; the order
/// is the specification and is covered test by test.
public func routeStatus(
    flow: Flow, interface: NetInterface?, routeMatchesFlow: Bool, fingerprint: FingerprintState,
    appAllowed: [RouteAllowEntry], context: RouteContext
) -> RouteStatus {
    if RouteAddress.isLocal(flow.remote, interfaceNetworks: interface?.networks ?? []) {
        return .local
    }
    if (appAllowed + context.allowed).contains(where: {
        $0.matches(host: flow.host, hostSource: flow.hostSource, ip: flow.remote)
    }) {
        return .allowed
    }
    if let key = interface?.key, let client = context.proxyInterfaces[key] {
        return .proxyClient(client)
    }
    if ProxyClients.fakeIP.contains(flow.remote) {
        return .proxyClient(ProxyClients.unnamed)
    }
    guard let interface, routeMatchesFlow else { return .undetermined }
    guard context.referenceAllowed else { return .referenceBlocked }
    // The IP check passed but its paths are not known yet (being built, or rebuilt after a change).
    guard !context.references.isEmpty else { return .checking }

    // Without a fingerprint (not taken yet, or the probe failed) only the tunnel-reference rule
    // can decide; a failed probe must not switch it off.
    let path: PathFingerprint
    switch fingerprint {
    case .unknown, .failed:
        let unlabeled = !context.labels.keys.contains { $0.interface == interface.key }
        if context.bypassesTunnelReference(interface) && unlabeled { return .leak(auto: true) }
        return fingerprint == .failed ? .undetermined : .checking
    case .known(let known):
        path = known
    }

    let key = PathKey(interface: interface.key, fingerprint: path)
    switch context.labels[key] {
    case .vpn: return .labeledVPN
    case .direct: return .leak(auto: false)
    case nil: break
    }
    if context.references.contains(key) { return .asReference }
    if context.bypassesTunnelReference(interface) { return .leak(auto: true) }
    return .otherPath
}

/// The user's setting for what to do when a connection goes around the VPN.
public enum RouteLeakAction: String, Codable, Sendable, CaseIterable {
    case off, warn, drop, block, kill

    public var stopsTraffic: Bool {
        switch self {
        case .off, .warn: false
        case .drop, .block, .kill: true
        }
    }
}

public enum RouteReaction: Equatable, Sendable {
    case none, notify, drop, freeze, kill
}

/// Only a leak stops traffic. Another path and a proxy client are worth a
/// notification; every other status needs nothing.
public func routeReaction(_ status: RouteStatus, action: RouteLeakAction, canDrop: Bool) -> RouteReaction {
    switch status {
    case .leak:
        switch action {
        case .off: .none
        case .warn: .notify
        case .drop: canDrop ? .drop : .notify
        case .block: .freeze
        case .kill: .kill
        }
    case .otherPath, .proxyClient:
        action == .off ? .none : .notify
    case .local, .allowed, .referenceBlocked, .checking, .undetermined, .asReference, .labeledVPN:
        .none
    }
}
