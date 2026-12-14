import Darwin
import Foundation
import Network
import Testing
import SubzeroCore
@testable import SubzeroSystem

/// All sockets here stay on loopback.
@Suite struct SocketScannerTests {
    private func ip(_ s: String) -> SubzeroCore.IPAddress { SubzeroCore.IPAddress(s)! }

    private func ownFlows() async -> [Flow] {
        await SocketScanner().flows(for: [getpid()])
    }

    /// Scans until `ready` holds or 2 s pass, and returns the last scan.
    private func ownFlows(until ready: ([Flow]) -> Bool) async -> [Flow] {
        let deadline = ContinuousClock.now + .seconds(2)
        var flows = await ownFlows()
        while !ready(flows), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
            flows = await ownFlows()
        }
        return flows
    }

    /// The kernel's TCP state of one of our fds (`TSI_S_*`), nil if it is not a TCP socket.
    private func tcpState(_ fd: Int32) -> Int32? {
        var info = socket_fdinfo()
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        guard proc_pidfdinfo(getpid(), fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
              Int(info.psi.soi_kind) == SOCKINFO_TCP
        else { return nil }
        return info.psi.soi_proto.pri_tcp.tcpsi_state
    }

    @Test func scannerSeesOwnTCPConnection() async throws {
        let listener = try await LoopbackListener.start()
        defer { listener.cancel() }
        let connection = try await listener.connect()
        defer { connection.cancel() }

        // Our end exists once connect() returns; the accepted end appears when the listener takes it.
        func clientEnd(_ flows: [Flow]) -> Flow? {
            flows.first { $0.proto == .tcp && $0.remotePort == listener.port }
        }
        func hasAcceptedEnd(_ flows: [Flow], of client: Flow) -> Bool {
            flows.contains { $0.proto == .tcp && $0.localPort == listener.port && $0.remotePort == client.localPort }
        }
        let flows = await ownFlows { flows in clientEnd(flows).map { hasAcceptedEnd(flows, of: $0) } ?? false }
        let flow = try #require(clientEnd(flows))
        #expect(flow.remote == ip("127.0.0.1"))
        #expect(flow.local == ip("127.0.0.1"))
        #expect(flow.pid == getpid())
        #expect(flow.host == nil && flow.hostSource == nil)
        // The accepted end shows up too, as its own 4-tuple.
        #expect(hasAcceptedEnd(flows, of: flow))
    }

    @Test func scannerSkipsListeningSockets() async throws {
        let listener = try await LoopbackListener.start()
        defer { listener.cancel() }

        let flows = await ownFlows()
        #expect(!flows.contains { $0.localPort == listener.port || $0.remotePort == listener.port })
    }

    @Test func scannerKeepsConnectionClosedByPeer() async throws {
        let server = try LoopbackSocket(family: AF_INET, type: SOCK_STREAM)
        defer { server.close() }
        try server.bindLoopback()
        try server.listen()
        let client = try LoopbackSocket(family: AF_INET, type: SOCK_STREAM)
        defer { client.close() }
        try client.connectV4(port: server.port)
        try server.accept().close()

        // Wait for the FIN: only then is the client in CLOSE_WAIT, the state under test.
        let deadline = ContinuousClock.now + .seconds(2)
        while tcpState(client.fd) != TSI_S__CLOSE_WAIT, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(tcpState(client.fd) == TSI_S__CLOSE_WAIT)

        let flows = await ownFlows()
        let flow = try #require(flows.first { $0.proto == .tcp && $0.remotePort == server.port })
        #expect(flow.localPort == client.port)
        #expect(!flows.contains { $0.localPort == server.port })
    }

    @Test func scannerSeesConnectedUDP() async throws {
        let server = try LoopbackSocket(family: AF_INET, type: SOCK_DGRAM)
        defer { server.close() }
        try server.bindLoopback()
        let client = try LoopbackSocket(family: AF_INET, type: SOCK_DGRAM)
        defer { client.close() }
        try client.connectV4(port: server.port)

        let flows = await ownFlows()
        let flow = try #require(flows.first { $0.proto == .udp && $0.remotePort == server.port })
        #expect(flow.remote == ip("127.0.0.1"))
        #expect(flow.localPort == client.port)
        // The bound but unconnected server socket has no remote address.
        #expect(!flows.contains { $0.proto == .udp && $0.localPort == server.port })
    }

    @Test func socketSeenThroughSeveralFdsIsOneFlow() async throws {
        let server = try LoopbackSocket(family: AF_INET, type: SOCK_DGRAM)
        defer { server.close() }
        try server.bindLoopback()
        let client = try LoopbackSocket(family: AF_INET, type: SOCK_DGRAM)
        defer { client.close() }
        try client.connectV4(port: server.port)
        let copy = dup(client.fd)
        defer { _ = close(copy) }
        #expect(copy >= 0)

        let flows = await ownFlows()
        #expect(flows.filter { $0.remotePort == server.port }.count == 1)
    }

    @Test func dualStackSocketReportsIPv4() async throws {
        let server = try LoopbackSocket(family: AF_INET, type: SOCK_DGRAM)
        defer { server.close() }
        try server.bindLoopback()
        let client = try LoopbackSocket(family: AF_INET6, type: SOCK_DGRAM)
        defer { client.close() }
        try client.connectMappedV4(port: server.port)

        let flows = await ownFlows()
        let flow = try #require(flows.first { $0.proto == .udp && $0.remotePort == server.port })
        #expect(flow.remote == ip("127.0.0.1"))
        #expect(flow.remote.isV4)
        #expect(flow.local.map(\.isV4) ?? true)
    }

    @Test func mappedAddressesNormalizeToIPv4() {
        #expect(SocketScanner.normalized(ip("::ffff:192.0.2.7")) == ip("192.0.2.7"))
        #expect(SocketScanner.normalized(ip("::ffff:192.0.2.7")).isV4)
        #expect(SocketScanner.normalized(ip("2001:db8::1")) == ip("2001:db8::1"))
        #expect(SocketScanner.normalized(ip("::1")) == ip("::1"))
        #expect(SocketScanner.normalized(ip("10.0.0.1")) == ip("10.0.0.1"))
    }

    @Test func flowsForMissingProcessAreEmpty() async {
        #expect(await SocketScanner().flows(for: [Int32.max]).isEmpty)
        #expect(await SocketScanner().flows(for: []).isEmpty)
    }
}

@Suite struct ReverseDNSTests {
    @Test func cleansResolvedNames() {
        #expect(ReverseDNS.cleaned("host.example.", numeric: "192.0.2.1") == "host.example")
        #expect(ReverseDNS.cleaned("host.example", numeric: "192.0.2.1") == "host.example")
        #expect(ReverseDNS.cleaned("192.0.2.1", numeric: "192.0.2.1") == nil)
        #expect(ReverseDNS.cleaned("192.0.2.1.", numeric: "192.0.2.1") == nil)
        #expect(ReverseDNS.cleaned("", numeric: "192.0.2.1") == nil)
        #expect(ReverseDNS.cleaned(".", numeric: "192.0.2.1") == nil)
    }
}

// MARK: - Loopback helpers

/// A TCP listener on 127.0.0.1 that accepts and holds connections.
private final class LoopbackListener: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "subzero.tests.listener")
    private var accepted: [NWConnection] = []   // touched on `queue` only
    private(set) var port: UInt16 = 0

    private init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    static func start() async throws -> LoopbackListener {
        let result = try LoopbackListener()
        let listener = result.listener
        result.port = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let error):
                    if once.claim() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [result] connection in
                result.accepted.append(connection)
                connection.start(queue: result.queue)
            }
            listener.start(queue: result.queue)
        }
        return result
    }

    /// Connects to the listener and waits until the connection is up.
    func connect() async throws -> NWConnection {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = OnceFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume() }
                case .failed(let error), .waiting(let error):
                    if once.claim() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
        return connection
    }

    func cancel() {
        queue.sync { accepted.forEach { $0.cancel() } }
        listener.cancel()
    }
}

private struct SocketError: Error {
    let call: String
    let code: Int32
}

/// A plain BSD socket on loopback.
private struct LoopbackSocket {
    let fd: Int32

    private init(fd: Int32) { self.fd = fd }

    init(family: Int32, type: Int32) throws {
        fd = socket(family, type, 0)
        guard fd >= 0 else { throw SocketError(call: "socket", code: errno) }
        if family == AF_INET6 {
            var off: Int32 = 0
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
        }
    }

    func close() { _ = Darwin.close(fd) }

    func bindLoopback() throws {
        var sin = Self.loopbackV4(port: 0)
        let rc = withUnsafePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { throw SocketError(call: "bind", code: errno) }
    }

    func listen() throws {
        guard Darwin.listen(fd, 4) == 0 else { throw SocketError(call: "listen", code: errno) }
    }

    func accept() throws -> LoopbackSocket {
        let accepted = Darwin.accept(fd, nil, nil)
        guard accepted >= 0 else { throw SocketError(call: "accept", code: errno) }
        return LoopbackSocket(fd: accepted)
    }

    func connectV4(port: UInt16) throws {
        var sin = Self.loopbackV4(port: port)
        let rc = withUnsafePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { throw SocketError(call: "connect", code: errno) }
    }

    /// Connects an IPv6 socket to `::ffff:127.0.0.1`.
    func connectMappedV4(port: UInt16) throws {
        var sin6 = sockaddr_in6()
        sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sin6.sin6_family = sa_family_t(AF_INET6)
        sin6.sin6_port = port.bigEndian
        _ = inet_pton(AF_INET6, "::ffff:127.0.0.1", &sin6.sin6_addr)
        let rc = withUnsafePointer(to: &sin6) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard rc == 0 else { throw SocketError(call: "connect", code: errno) }
    }

    var port: UInt16 {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(fd, $0, &length) }
        }
        // sin_port and sin6_port sit at the same offset.
        return withUnsafeBytes(of: &storage) { UInt16(bigEndian: $0.load(fromByteOffset: 2, as: UInt16.self)) }
    }

    private static func loopbackV4(port: UInt16) -> sockaddr_in {
        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        sin.sin_addr.s_addr = inet_addr("127.0.0.1")
        return sin
    }
}
