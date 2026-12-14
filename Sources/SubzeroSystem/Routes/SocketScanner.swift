import Darwin
import Foundation
import SubzeroCore

/// Live TCP/UDP flows of given processes, read from the kernel through libproc
/// (the fallback when the system offers nothing richer). Hosts are not known here.
public struct SocketScanner: Sendable {
    public init() {}

    /// Connected flows of `pids`: TCP in an active state, UDP with a remote address.
    /// A socket shared by several fds or processes is reported once, for the lowest pid.
    public func flows(for pids: Set<Int32>) async -> [Flow] {
        var seen: Set<FlowKey> = []
        var result: [Flow] = []
        for pid in pids.sorted() {
            for fd in Self.socketDescriptors(pid) {
                guard let flow = Self.flow(pid: pid, fd: fd) else { continue }
                if seen.insert(FlowKey(flow)).inserted { result.append(flow) }
            }
        }
        return result
    }

    // MARK: - libproc

    /// Socket fds of `pid`; empty when the process is gone or not ours to inspect.
    static func socketDescriptors(_ pid: Int32) -> [Int32] {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }

        // Fds opened between the two calls must still fit; grow if the list came back full.
        var capacity = Int(needed) / stride + 32
        for _ in 0..<4 {
            var buffer = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
            let bytes = buffer.withUnsafeMutableBytes { raw in
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw.baseAddress, Int32(raw.count))
            }
            guard bytes > 0 else { return [] }
            let count = min(buffer.count, Int(bytes) / stride)
            if count < capacity {
                return buffer.prefix(count).filter { $0.proc_fdtype == PROX_FDTYPE_SOCKET }.map(\.proc_fd)
            }
            capacity *= 2
        }
        return []
    }

    static func flow(pid: Int32, fd: Int32) -> Flow? {
        var info = socket_fdinfo()
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, &info, size) == size else { return nil }
        let socket = info.psi
        guard socket.soi_family == AF_INET || socket.soi_family == AF_INET6 else { return nil }

        let proto: FlowProtocol
        let inet: in_sockinfo
        switch Int(socket.soi_kind) {
        case SOCKINFO_TCP where socket.soi_protocol == IPPROTO_TCP:
            guard activeTCPStates.contains(socket.soi_proto.pri_tcp.tcpsi_state) else { return nil }
            proto = .tcp
            inet = socket.soi_proto.pri_tcp.tcpsi_ini
        case SOCKINFO_IN where socket.soi_protocol == IPPROTO_UDP:
            proto = .udp
            inet = socket.soi_proto.pri_in
        default:
            return nil
        }

        let v4 = inet.insi_vflag & UInt8(INI_IPV4) != 0
        guard let remote = address(inet.insi_faddr.ina_6, v4: v4) else { return nil }
        return Flow(
            pid: pid, proto: proto,
            local: address(inet.insi_laddr.ina_6, v4: v4), localPort: port(inet.insi_lport),
            remote: remote, remotePort: port(inet.insi_fport),
            host: nil, hostSource: nil)
    }

    private static let activeTCPStates: Set<Int32> = [
        TSI_S_SYN_SENT, TSI_S_ESTABLISHED, TSI_S__CLOSE_WAIT, TSI_S_FIN_WAIT_1, TSI_S_FIN_WAIT_2,
    ]

    /// The kernel keeps ports in network order in the low 16 bits of an int.
    private static func port(_ raw: Int32) -> UInt16 {
        UInt16(bigEndian: UInt16(truncatingIfNeeded: raw))
    }

    /// The address of an `in_sockinfo` union; nil when unspecified (all zeros).
    /// An IPv4 socket keeps its address in the last 4 bytes (`in4in6_addr`).
    private static func address(_ raw: in6_addr, v4: Bool) -> IPAddress? {
        var raw = raw
        let bytes = withUnsafeBytes(of: &raw) { Array($0) }
        let significant = v4 ? Array(bytes[12..<16]) : bytes
        guard significant.contains(where: { $0 != 0 }), let ip = IPAddress(bytes: significant) else { return nil }
        return normalized(ip)
    }

    /// `::ffff:a.b.c.d` (a dual-stack socket talking IPv4) becomes `a.b.c.d`.
    static func normalized(_ ip: IPAddress) -> IPAddress {
        guard ip.bytes.count == 16,
              ip.bytes[0..<10].allSatisfy({ $0 == 0 }),
              ip.bytes[10] == 0xff, ip.bytes[11] == 0xff
        else { return ip }
        return IPAddress(bytes: Array(ip.bytes[12..<16])) ?? ip
    }
}

/// A flow's identity: protocol and 4-tuple, without the owning process.
private struct FlowKey: Hashable {
    let proto: FlowProtocol
    let local: IPAddress?
    let localPort: UInt16
    let remote: IPAddress
    let remotePort: UInt16

    init(_ flow: Flow) {
        proto = flow.proto
        local = flow.local
        localPort = flow.localPort
        remote = flow.remote
        remotePort = flow.remotePort
    }
}
