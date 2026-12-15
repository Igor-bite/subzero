import Foundation
import Security
import SubzeroCore

/// What the XPC service hands to the provider. Called on the provider's queue. Messages
/// arrive decoded (nil when they did not read): every one of them is the app's heartbeat.
protocol FilterServiceHandler: AnyObject {
    func received(snapshot: FilterSnapshot?, size: Int)
    func received(probeResult: ProbeResult?, size: Int)
    func clientChanged(connected: Bool)
}

/// The Mach-service listener the app connects to. Only processes signed by the extension's
/// own team get through: the system checks the requirement on each incoming message, so a
/// new connection is only a candidate until its first message arrives. Then it becomes the
/// one client and replaces the previous one. A peer that connects and stays silent never
/// receives anything and never displaces the app.
/// State lives on the provider's serial queue; nothing here blocks an NE callback.
final class FilterService: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private static let maxCandidates = 8

    private struct Peer {
        let connection: NSXPCConnection
        let proxy: (any SubzeroFilterClientXPC)?
    }

    private let queue: DispatchQueue
    /// JSON encoding of outgoing batches, off the verdict queue.
    private let outbox = DispatchQueue(label: "subzero.filter.outbox", qos: .utility)
    private weak var handler: (any FilterServiceHandler)?
    private var listener: NSXPCListener?
    /// Connections not yet proven by a message (queue only).
    /// Keyed by a serial number, never reused (unlike an object address).
    private var candidates: [UInt64: Peer] = [:]
    private var accepted: UInt64 = 0
    /// The app (queue only).
    private var current: (id: UInt64, peer: Peer)?
    /// `anchor apple generic and certificate leaf[subject.OU] = "<team>"`, nil when the
    /// extension is not team-signed: then every connection is refused.
    private let peerRequirement: String?

    init(queue: DispatchQueue, handler: any FilterServiceHandler) {
        self.queue = queue
        self.handler = handler
        self.peerRequirement = Self.ownTeamID().map {
            "anchor apple generic and certificate leaf[subject.OU] = \"\($0)\""
        }
        super.init()
    }

    /// Starts listening on `NetworkExtension` → `NEMachServiceName` from the extension's Info.plist.
    func start() {
        guard let name = Self.machServiceName() else {
            log.error("no NEMachServiceName in Info.plist: the app cannot connect")
            return
        }
        if peerRequirement == nil {
            log.error("the extension has no team signature: all XPC connections will be refused")
        }
        let listener = NSXPCListener(machServiceName: name)
        listener.delegate = self
        listener.resume()
        self.listener = listener
        log.info("listening on \(name, privacy: .public)")
    }

    /// Queue only.
    func stop() {
        listener?.invalidate()
        listener = nil
        for peer in candidates.values { peer.connection.invalidate() }
        candidates.removeAll()
        current?.peer.connection.invalidate()
        current = nil
    }

    /// Queue only.
    var hasClient: Bool { current?.peer.proxy != nil }

    /// Queue only. One-way messages, encoded off the queue: they never wait for the app.
    func send(flowEvents: [FilterFlowEvent]) {
        guard !flowEvents.isEmpty, let proxy = current?.peer.proxy else { return }
        let client = UncheckedBox(proxy)
        outbox.async { FilterWire.encode(flowEvents).map(client.value.flowEvents) }
    }

    func send(hostEvents: [FilterHostEvent]) {
        guard !hostEvents.isEmpty, let proxy = current?.peer.proxy else { return }
        let client = UncheckedBox(proxy)
        outbox.async { FilterWire.encode(hostEvents).map(client.value.hostEvents) }
    }

    func send(probe request: ProbeRequest) {
        guard let proxy = current?.peer.proxy else { return }
        let client = UncheckedBox(proxy)
        outbox.async { FilterWire.encode(request).map(client.value.probeRequest) }
    }

    // MARK: NSXPCListenerDelegate

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard let peerRequirement else {
            log.error("refused XPC connection from pid \(connection.processIdentifier): no team to check against")
            return false
        }
        // The listener's own queue: waiting for ours is safe (ours never waits for it).
        let id: UInt64 = queue.sync {
            accepted &+= 1
            return accepted
        }
        // Checked by the system on every incoming message; a peer that fails it is invalidated
        // before the message is delivered.
        connection.setCodeSigningRequirement(peerRequirement)
        connection.exportedInterface = NSXPCInterface(with: SubzeroFilterXPC.self)
        connection.exportedObject = Inbox(service: self, connection: id)
        connection.remoteObjectInterface = NSXPCInterface(with: SubzeroFilterClientXPC.self)
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            log.error("XPC send failed: \(error.localizedDescription, privacy: .public)")
        } as? any SubzeroFilterClientXPC
        connection.invalidationHandler = { [weak self] in
            guard let self else { return }
            self.queue.async { self.dropped(id) }
        }

        queue.sync {
            // Silent peers cannot pile up: the oldest candidate makes room.
            if candidates.count >= Self.maxCandidates, let oldest = candidates.keys.min() {
                candidates.removeValue(forKey: oldest)?.connection.invalidate()
            }
            candidates[id] = Peer(connection: connection, proxy: proxy)
        }
        connection.resume()
        return true
    }

    /// Queue only. The first message from a candidate proves it: it becomes the client.
    private func promote(_ id: UInt64) {
        guard current?.id != id, let peer = candidates.removeValue(forKey: id) else { return }
        let previous = current
        current = (id, peer)
        previous?.peer.connection.invalidate()
        log.info("app connected (pid \(peer.connection.processIdentifier))")
        handler?.clientChanged(connected: peer.proxy != nil)
    }

    /// Queue only. A candidate that goes away changes nothing.
    private func dropped(_ id: UInt64) {
        candidates[id] = nil
        guard current?.id == id else { return }
        current = nil
        log.info("app disconnected")
        handler?.clientChanged(connected: false)
    }

    /// - Parameter done: runs on the queue after `body` (or after the message was dropped).
    fileprivate func received(
        from id: UInt64, then done: (@Sendable () -> Void)? = nil,
        _ body: @escaping @Sendable (any FilterServiceHandler) -> Void
    ) {
        queue.async { [self] in
            defer { done?() }
            // From a connection that is neither the client nor a candidate (replaced, evicted, stopped): dropped.
            if current?.id != id, candidates[id] == nil { return }
            promote(id)
            if let handler { body(handler) }
        }
    }

    // MARK: Identity

    private static func machServiceName() -> String? {
        let section = Bundle.main.object(forInfoDictionaryKey: "NetworkExtension") as? [String: Any]
        return (section?["NEMachServiceName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The team identifier of this process's own signature; nil for ad-hoc or unsigned code.
    private static func ownTeamID() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &info) == errSecSuccess,
              let dictionary = info as? [String: Any],
              let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String,
              !team.isEmpty, team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else { return nil }
        return team
    }
}

/// The object the app calls, one per connection. Messages are decoded here, on the XPC
/// queue, so the verdict queue never waits on JSON. Every message, even one that does not
/// decode, counts as the app's heartbeat.
private final class Inbox: NSObject, SubzeroFilterXPC, @unchecked Sendable {
    private weak var service: FilterService?
    private let connection: UInt64

    init(service: FilterService, connection: UInt64) {
        self.service = service
        self.connection = connection
    }

    func update(_ snapshot: Data) {
        let decoded = FilterWire.decode(FilterSnapshot.self, from: snapshot)
        let size = snapshot.count
        service?.received(from: connection) { $0.received(snapshot: decoded, size: size) }
    }

    /// The app's quit snapshot: answered once the provider has applied it.
    func update(_ snapshot: Data, reply: @escaping @Sendable () -> Void) {
        let decoded = FilterWire.decode(FilterSnapshot.self, from: snapshot)
        let size = snapshot.count
        guard let service else { return reply() }
        service.received(from: connection, then: reply) { $0.received(snapshot: decoded, size: size) }
    }

    func probeResult(_ result: Data) {
        let decoded = FilterWire.decode(ProbeResult.self, from: result)
        let size = result.count
        service?.received(from: connection) { $0.received(probeResult: decoded, size: size) }
    }
}
