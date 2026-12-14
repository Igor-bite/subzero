import Darwin
import Dispatch
import Synchronization
import SubzeroCore

/// Takes the path fingerprint towards an address with TTL-limited ICMP echoes,
/// over the route the system picks. No root: unprivileged `SOCK_DGRAM` ICMP sockets.
public struct HopProber: Sendable {
    static let hopTimeout: Duration = .seconds(1)
    static let passPause: Duration = .seconds(1)
    static let maxDepth = 255   // TTL is one byte

    public init() {}

    /// Echo identifiers for this process: a counter, so two probes running at once never share one.
    /// It starts at a random point, away from whatever another prober on the Mac counts from.
    private static let identifiers = Atomic<UInt16>(UInt16.random(in: 1...UInt16.max))

    /// The next echo identifier; never 0.
    static func nextIdentifier() -> UInt16 {
        while true {
            let id = identifiers.wrappingAdd(1, ordering: .relaxed).newValue
            if id != 0 { return id }
        }
    }

    /// Two passes that agree give the fingerprint; otherwise a third pass decides by
    /// majority. `.failed` when the socket cannot be opened or a probe cannot be sent,
    /// `.unknown` when the task is cancelled between passes.
    public func fingerprint(to target: IPAddress, depth: Int) async -> FingerprintState {
        let depth = min(max(depth, 1), Self.maxDepth)
        // Every ICMP socket sees every reply: the identifier tells our probes apart, the target
        // (checked in `ICMPPacket.parseReply`) anyone else's that happen to share it.
        let id = Self.nextIdentifier()
        var passes: [[Hop]] = []
        for pass in 0..<3 {
            if pass > 0 {
                guard (try? await Task.sleep(for: Self.passPause)) != nil else { return .unknown }
            }
            // Sequences differ across passes, so a late reply cannot land in the next one.
            let base = UInt16(pass * (Self.maxDepth + 1))
            guard let hops = await Self.pass(to: target, depth: depth, id: id, sequenceBase: base) else {
                return .failed
            }
            passes.append(hops)
            if passes.count == 2, let stable = PathFingerprint.stabilized(passes[0], passes[1]) {
                return .known(stable)
            }
        }
        return .known(PathFingerprint.majority(passes))
    }

    /// One pass, TTL 1…depth, on a GCD thread: it blocks for up to a second per hop,
    /// which must not happen on the cooperative pool.
    static func pass(to target: IPAddress, depth: Int, id: UInt16, sequenceBase: UInt16) async -> [Hop]? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: blockingPass(to: target, depth: depth, id: id, sequenceBase: sequenceBase))
            }
        }
    }

    static func blockingPass(to target: IPAddress, depth: Int, id: UInt16, sequenceBase: UInt16) -> [Hop]? {
        let v6 = !target.isV4
        let fd = v6 ? socket(AF_INET6, SOCK_DGRAM, IPPROTO_ICMPV6) : socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var (address, addressLength) = socketAddress(target)
        var hops: [Hop] = []
        for ttl in 1...depth {
            var hopLimit = Int32(ttl)
            let size = socklen_t(MemoryLayout<Int32>.size)
            let set = v6
                ? setsockopt(fd, IPPROTO_IPV6, IPV6_UNICAST_HOPS, &hopLimit, size)
                : setsockopt(fd, IPPROTO_IP, IP_TTL, &hopLimit, size)
            guard set == 0 else { return nil }

            let sequence = sequenceBase &+ UInt16(ttl)
            let packet = ICMPPacket.echoRequest(id: id, sequence: sequence, v6: v6)
            let sent = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, packet, packet.count, 0, $0, addressLength)
                }
            }
            guard sent == packet.count else { return nil }

            let hop = awaitReply(fd, v6: v6, id: id, sequence: sequence, target: target) ?? .silent
            hops.append(hop)
            if hop == .destination { break }
        }
        return hops
    }

    /// Reads until a reply to this probe arrives or the hop timeout runs out;
    /// replies to other probes are skipped.
    private static func awaitReply(_ fd: Int32, v6: Bool, id: UInt16, sequence: UInt16, target: IPAddress) -> Hop? {
        let clock = ContinuousClock()
        let deadline = clock.now + hopTimeout
        var buffer = [UInt8](repeating: 0, count: 2048)
        while true {
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { return nil }
            let (seconds, attoseconds) = remaining.components
            let milliseconds = Int32(seconds * 1000 + attoseconds / 1_000_000_000_000_000) + 1

            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, milliseconds)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return nil }

            var from = sockaddr_storage()
            var fromLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, buffer.count, MSG_DONTWAIT, $0, &fromLength)
                }
            }
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { return nil }

            let sender = withUnsafeBytes(of: &from) { raw in
                SocketAddress.ip(UnsafeRawBufferPointer(rebasing: raw.prefix(Int(fromLength))))
            }
            if let hop = ICMPPacket.parseReply(
                Array(buffer[..<count]), v6: v6, id: id, sequence: sequence, target: target, from: sender)
            {
                return hop
            }
        }
    }

    private static func socketAddress(_ ip: IPAddress) -> (sockaddr_storage, socklen_t) {
        var storage = sockaddr_storage()
        let length: Int
        if ip.isV4 {
            var sin = sockaddr_in()
            length = MemoryLayout<sockaddr_in>.size
            sin.sin_len = UInt8(length)
            sin.sin_family = sa_family_t(AF_INET)
            withUnsafeMutableBytes(of: &sin.sin_addr) { $0.copyBytes(from: ip.bytes) }
            withUnsafeMutableBytes(of: &storage) { target in withUnsafeBytes(of: &sin) { target.copyMemory(from: $0) } }
        } else {
            var sin6 = sockaddr_in6()
            length = MemoryLayout<sockaddr_in6>.size
            sin6.sin6_len = UInt8(length)
            sin6.sin6_family = sa_family_t(AF_INET6)
            withUnsafeMutableBytes(of: &sin6.sin6_addr) { $0.copyBytes(from: ip.bytes) }
            withUnsafeMutableBytes(of: &storage) { target in withUnsafeBytes(of: &sin6) { target.copyMemory(from: $0) } }
        }
        return (storage, socklen_t(length))
    }
}
