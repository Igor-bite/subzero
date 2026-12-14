import Darwin
import SubzeroCore

public enum NetworkIdentity {
    /// The current network: default gateway of a physical interface and its MAC.
    public static func current() -> NetworkKey {
        guard let routes = routeTable(NET_RT_DUMP, 0),
              let gateway = parseDefaultGateway(routes, isPhysical: isPhysical)
        else { return NetworkKey(gateway: nil, gatewayMAC: nil) }
        let mac = routeTable(NET_RT_FLAGS, RTF_LLINFO).flatMap { parseARP($0, gateway: gateway) }
        return NetworkKey(gateway: gateway.description, gatewayMAC: mac)
    }

    /// MAC of `gateway` in an ARP table dump (`sysctl` `NET_RT_FLAGS` with
    /// `RTF_LLINFO`), as `aa:bb:cc:dd:ee:ff`. Nil when absent or unresolved.
    public static func parseARP(_ sysctlBuffer: [UInt8], gateway: IPAddress) -> String? {
        guard gateway.isV4 else { return nil }
        for message in RouteMessage.parse(sysctlBuffer) {
            guard let dst = message.address(RTAX_DST), SocketAddress.ip(dst) == gateway,
                  let link = message.address(RTAX_GATEWAY), let mac = linkAddress(link)
            else { continue }
            return mac
        }
        return nil
    }

    /// IPv4 gateway of the default route through a physical interface. An
    /// unscoped default route wins over interface-scoped ones (`RTF_IFSCOPE`),
    /// which is all that is left for the physical interface while a VPN holds
    /// the primary default route.
    static func parseDefaultGateway(_ buffer: [UInt8], isPhysical: (UInt16) -> Bool) -> IPAddress? {
        let required = RTF_UP | RTF_GATEWAY
        let anyV4 = IPAddress(bytes: [0, 0, 0, 0])
        var scoped: IPAddress?
        for message in RouteMessage.parse(buffer) {
            // Cheap checks first: the interface name is a syscall, asked for default routes only.
            guard message.flags & required == required,
                  let dst = message.address(RTAX_DST), SocketAddress.ip(dst) == anyV4,
                  message.address(RTAX_NETMASK).map(isZeroMask) ?? true,
                  isPhysical(message.index),
                  let gatewaySA = message.address(RTAX_GATEWAY), let gateway = SocketAddress.ip(gatewaySA),
                  gateway.isV4
            else { continue }
            if message.flags & RTF_IFSCOPE == 0 { return gateway }
            if scoped == nil { scoped = gateway }
        }
        return scoped
    }

    /// Hardware address in a `sockaddr_dl`, lowercase, colon-separated.
    private static func linkAddress(_ sdl: [UInt8]) -> String? {
        // sdl_len, sdl_family, sdl_index(2), sdl_type, sdl_nlen, sdl_alen, sdl_slen, sdl_data…
        guard sdl.count >= 8, Int32(sdl[1]) == AF_LINK else { return nil }
        let start = 8 + Int(sdl[5])
        let count = Int(sdl[6])
        guard count > 0, start + count <= sdl.count else { return nil }
        return sdl[start..<start + count].map { hex($0) }.joined(separator: ":")
    }

    private static func hex(_ byte: UInt8) -> String {
        let digits = Array("0123456789abcdef")
        return String([digits[Int(byte >> 4)], digits[Int(byte & 0x0F)]])
    }

    /// Netmask bytes after sa_len/sa_family (shortened sockaddrs included) are all zero.
    private static func isZeroMask(_ sa: [UInt8]) -> Bool {
        sa.dropFirst(2).allSatisfy { $0 == 0 }
    }

    private static func isPhysical(_ index: UInt16) -> Bool {
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard if_indextoname(UInt32(index), &name) != nil else { return false }
        let utf8 = name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return InterfaceKind.of(name: String(decoding: utf8, as: UTF8.self)) == .physical
    }

    /// An IPv4 routing table dump (`CTL_NET`, `PF_ROUTE`, …, `AF_INET`, `op`, `arg`).
    private static func routeTable(_ op: Int32, _ arg: Int32) -> [UInt8]? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, op, arg]
        for _ in 0..<3 {   // the table can grow between the size query and the read
            var size = 0
            guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0 else { return nil }
            guard size > 0 else { return [] }
            size += size / 4
            var buffer = [UInt8](repeating: 0, count: size)
            if sysctl(&mib, u_int(mib.count), &buffer, &size, nil, 0) == 0 { return Array(buffer.prefix(size)) }
            guard errno == ENOMEM else { return nil }
        }
        return nil
    }
}

/// One `rt_msghdr` message of a routing table dump with its socket addresses.
struct RouteMessage {
    let flags: Int32
    let index: UInt16
    private let addresses: [Int32: [UInt8]]

    /// Socket address in slot `RTAX_*`, raw bytes bounded by its `sa_len`.
    func address(_ slot: Int32) -> [UInt8]? { addresses[slot] }

    /// Splits a dump into messages. Stops at the first message that does not
    /// fit the buffer; skips messages of another `RTM_VERSION`.
    static func parse(_ buffer: [UInt8]) -> [RouteMessage] {
        let headerSize = MemoryLayout<rt_msghdr>.size
        var messages: [RouteMessage] = []
        buffer.withUnsafeBytes { raw in
            var offset = 0
            while offset + headerSize <= raw.count {
                let header = raw.loadUnaligned(fromByteOffset: offset, as: rt_msghdr.self)
                let length = Int(header.rtm_msglen)
                guard length >= headerSize, offset + length <= raw.count else { break }
                defer { offset += length }
                guard header.rtm_version == UInt8(RTM_VERSION) else { continue }

                let end = offset + length
                var cursor = offset + headerSize
                var addresses: [Int32: [UInt8]] = [:]
                for slot in 0..<RTAX_MAX where header.rtm_addrs & (1 << slot) != 0 {
                    guard cursor < end else { break }
                    let saLength = Int(raw[cursor])
                    addresses[slot] = Array(raw[cursor..<min(cursor + saLength, end)])
                    // Socket addresses are padded to 4 bytes; an empty one still takes 4.
                    cursor += saLength == 0 ? 4 : (saLength + 3) & ~3
                }
                messages.append(RouteMessage(flags: header.rtm_flags, index: header.rtm_index, addresses: addresses))
            }
        }
        return messages
    }
}
