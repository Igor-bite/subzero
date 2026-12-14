import Darwin
import SubzeroCore

public enum InterfaceTable {
    /// Interfaces that are up (`IFF_UP`), loopback included, with their IPv4 and
    /// IPv6 addresses and the subnets those addresses belong to.
    public static func current() -> [NetInterface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var names: [String] = []
        var addresses: [String: [IPAddress]] = [:]
        var networks: [String: [IPNetwork]] = [:]
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = entry.pointee
            guard ifa.ifa_flags & UInt32(IFF_UP) != 0, let rawName = ifa.ifa_name else { continue }
            let name = String(cString: rawName)
            if addresses[name] == nil {
                names.append(name)
                addresses[name] = []
                networks[name] = []
            }
            guard let sa = ifa.ifa_addr, let address = SocketAddress.ip(sa) else { continue }
            if !addresses[name, default: []].contains(address) { addresses[name, default: []].append(address) }
            if let mask = ifa.ifa_netmask, let network = SocketAddress.network(of: address, netmask: mask),
               !networks[name, default: []].contains(network) {
                networks[name, default: []].append(network)
            }
        }
        return names.map {
            NetInterface(name: $0, kind: .of(name: $0), addresses: addresses[$0] ?? [], networks: networks[$0] ?? [])
        }
    }

    /// The interface that has `local` as one of its own addresses.
    public static func interface(owning local: IPAddress, in interfaces: [NetInterface]) -> NetInterface? {
        interfaces.first { $0.addresses.contains(local) }
    }
}

/// Reading `sockaddr_in` / `sockaddr_in6` out of raw bytes, bounds-checked.
enum SocketAddress {
    private static let v4Offset = 4   // sin_addr in sockaddr_in
    private static let v6Offset = 8   // sin6_addr in sockaddr_in6

    /// The IP in a socket address. `raw` holds the sockaddr, possibly truncated.
    static func ip(_ raw: UnsafeRawBufferPointer) -> IPAddress? {
        guard raw.count >= 2 else { return nil }
        let length = min(Int(raw[0]), raw.count)
        switch Int32(raw[1]) {
        case AF_INET:
            guard length >= v4Offset + 4 else { return nil }
            return IPAddress(bytes: Array(raw[v4Offset..<v4Offset + 4]))
        case AF_INET6:
            guard length >= v6Offset + 16 else { return nil }
            var bytes = Array(raw[v6Offset..<v6Offset + 16])
            // The kernel embeds the scope (interface index) into bytes 2–3 of
            // link-local addresses; they are always zero on the wire.
            if bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 {
                bytes[2] = 0
                bytes[3] = 0
            }
            return IPAddress(bytes: bytes)
        default:
            return nil
        }
    }

    static func ip(_ bytes: [UInt8]) -> IPAddress? {
        bytes.withUnsafeBytes { ip($0) }
    }

    static func ip(_ sa: UnsafePointer<sockaddr>) -> IPAddress? {
        ip(UnsafeRawBufferPointer(start: sa, count: Int(sa.pointee.sa_len)))
    }

    /// The subnet of `address` under `netmask`. Netmask sockaddrs may be
    /// shortened (and carry no family); missing bytes are zero. A zero mask
    /// gives nil: an interface never owns the whole address space.
    static func network(of address: IPAddress, netmask: UnsafePointer<sockaddr>) -> IPNetwork? {
        let raw = UnsafeRawBufferPointer(start: netmask, count: Int(netmask.pointee.sa_len))
        let offset = address.isV4 ? v4Offset : v6Offset
        let mask = (0..<address.bytes.count).map { offset + $0 < raw.count ? raw[offset + $0] : 0 }

        var prefix = 0
        for byte in mask {
            let ones = (~byte).leadingZeroBitCount
            prefix += ones
            if ones < 8 { break }
        }
        guard prefix > 0 else { return nil }
        let base = zip(address.bytes, mask).map { $0 & $1 }
        guard let baseAddress = IPAddress(bytes: base) else { return nil }
        return IPNetwork("\(baseAddress)/\(prefix)")
    }
}
