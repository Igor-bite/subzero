import Foundation

public enum InterfaceKind: String, Codable, Sendable {
    case tunnel
    case physical

    private static let tunnelPrefixes = ["utun", "ipsec", "ppp", "tun", "tap"]

    /// Classifies an interface by its BSD name: VPN-style devices are tunnels.
    public static func of(name: String) -> InterfaceKind {
        tunnelPrefixes.contains { name.hasPrefix($0) } ? .tunnel : .physical
    }
}

public struct NetInterface: Codable, Hashable, Sendable {
    public let name: String
    public let kind: InterfaceKind
    public let addresses: [IPAddress]
    public let networks: [IPNetwork]

    public init(name: String, kind: InterfaceKind, addresses: [IPAddress], networks: [IPNetwork]) {
        self.name = name
        self.kind = kind
        self.addresses = addresses
        self.networks = networks
    }

    /// Stable identity. A tunnel is identified by its address, because the
    /// `utunN` number changes between reconnects; anything else by name.
    public var key: String {
        switch kind {
        case .physical:
            return "if:" + name
        case .tunnel:
            guard let first = addresses.min() else { return "tunnel:" + name }
            return "tunnel:" + first.description
        }
    }
}

/// Identity of the network we are attached to: the default gateway and its MAC.
public struct NetworkKey: Hashable, Codable, Sendable {
    public let gateway: String?
    public let gatewayMAC: String?

    /// The MAC is kept lowercase, so the same gateway always gives the same key.
    public init(gateway: String?, gatewayMAC: String?) {
        self.gateway = gateway
        self.gatewayMAC = gatewayMAC?.lowercased()
    }

    /// No default gateway: the Mac is offline or between networks.
    public var isNone: Bool { gateway == nil }

    /// `gw:<ip>@<mac>`, `gw:<ip>` when the MAC is unknown, `none` without a gateway.
    public var id: String {
        guard let gateway else { return "none" }
        guard let mac = gatewayMAC else { return "gw:" + gateway }
        return "gw:\(gateway)@\(mac.lowercased())"
    }
}

/// The user's verdicts on paths, per network (`NetworkKey.id`).
public struct PathLabelBook: Codable, Equatable, Sendable {
    public var networks: [String: [PathKey: PathLabel]]

    public init(networks: [String: [PathKey: PathLabel]] = [:]) {
        self.networks = networks
    }
}

public enum FlowProtocol: String, Codable, Sendable {
    case tcp
    case udp
}

public enum HostSource: String, Codable, Sendable {
    case system
    case sni
    case dns
    case ptr
}

public struct Flow: Codable, Hashable, Sendable {
    public let pid: Int32
    public let proto: FlowProtocol
    public let local: IPAddress?
    public let localPort: UInt16
    public let remote: IPAddress
    public let remotePort: UInt16
    public let host: String?
    public let hostSource: HostSource?

    public init(
        pid: Int32, proto: FlowProtocol, local: IPAddress?, localPort: UInt16,
        remote: IPAddress, remotePort: UInt16, host: String?, hostSource: HostSource?
    ) {
        self.pid = pid
        self.proto = proto
        self.local = local
        self.localPort = localPort
        self.remote = remote
        self.remotePort = remotePort
        self.host = host
        self.hostSource = hostSource
    }
}

public enum RouteAddress {
    /// Addresses that never go beyond this Mac or its link, whatever the routing table says.
    private static let alwaysLocalNetworks: [IPNetwork] = [
        "127.0.0.0/8", "169.254.0.0/16", "224.0.0.0/4",
        "::1", "fe80::/10", "ff00::/8",
    ].compactMap { IPNetwork($0) }

    /// True for traffic that stays on this Mac or on the physical network it is directly attached to:
    /// loopback, link-local and multicast (always), or an address inside a subnet attached to the
    /// physical `interface` the connection goes through (on-link, no gateway).
    ///
    /// Private ranges (10/8, 172.16/12, 192.168/16, fc00::/7) are deliberately not enough. Such an
    /// address can be routed through a VPN tunnel (a private network on the far side of the VPN, or the
    /// tunnel's own subnet), where it has to be judged like any other connection. It can also sit behind
    /// the gateway of a physical interface (the provider's network, CGNAT, another subnet), where
    /// treating it as local would hide a leak around the VPN. Unknown interface: only the always-local
    /// ranges count.
    public static func isLocal(_ ip: IPAddress, via interface: NetInterface?) -> Bool {
        if alwaysLocalNetworks.contains(where: { $0.contains(ip) }) { return true }
        guard let interface, interface.kind == .physical else { return false }
        return interface.networks.contains { $0.contains(ip) }
    }
}
