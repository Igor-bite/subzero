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

public struct NetInterface: Hashable, Sendable {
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

public struct Flow: Hashable, Sendable {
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
    private static let localNetworks: [IPNetwork] = [
        "127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
        "169.254.0.0/16", "224.0.0.0/4",
        "::1", "fe80::/10", "fc00::/7", "ff00::/8",
    ].compactMap { IPNetwork($0) }

    /// True for traffic that never leaves the local network: loopback, private,
    /// link-local, multicast, or a subnet attached to one of our interfaces.
    public static func isLocal(_ ip: IPAddress, interfaceNetworks: [IPNetwork]) -> Bool {
        localNetworks.contains { $0.contains(ip) } || interfaceNetworks.contains { $0.contains(ip) }
    }
}
