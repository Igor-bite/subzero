import Darwin
import SubzeroCore

public enum RouteLookup {
    /// The interface the system would route traffic to `remote` through.
    ///
    /// Asks the kernel to pick a source address for a connected UDP socket
    /// (`connect` on UDP sends nothing), then maps that address to its interface.
    /// - Parameter interfaces: the interface table to map it with; read afresh when nil.
    ///   A caller that looks up many addresses passes one table for all of them.
    public static func interfaceName(for remote: IPAddress, in interfaces: [NetInterface]? = nil) -> String? {
        guard let local = localAddress(towards: remote) else { return nil }
        return InterfaceTable.interface(owning: local, in: interfaces ?? InterfaceTable.current())?.name
    }

    static func localAddress(towards remote: IPAddress) -> IPAddress? {
        let family = remote.isV4 ? AF_INET : AF_INET6
        let fd = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        let port = in_port_t(53).bigEndian   // any port; nothing is sent
        let connected: Bool
        if remote.isV4 {
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = port
            withUnsafeMutableBytes(of: &sin.sin_addr) { $0.copyBytes(from: remote.bytes) }
            connected = withUnsafePointer(to: &sin) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
        } else {
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = port
            withUnsafeMutableBytes(of: &sin6.sin6_addr) { $0.copyBytes(from: remote.bytes) }
            connected = withUnsafePointer(to: &sin6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
                }
            }
        }
        guard connected else { return nil }

        var local = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let named = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) == 0 }
        }
        guard named else { return nil }
        return withUnsafeBytes(of: &local) { raw in
            SocketAddress.ip(UnsafeRawBufferPointer(rebasing: raw.prefix(Int(length))))
        }
    }
}
