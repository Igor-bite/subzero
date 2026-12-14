import Foundation
import Security
import SubzeroCore

/// What the XPC service hands to the provider. Called on the provider's queue.
protocol FilterServiceHandler: AnyObject {
    func received(snapshot: Data)
    func received(probeResult: Data)
    func clientChanged(connected: Bool)
}

/// The Mach-service listener the app connects to. One client at a time: a new connection
/// replaces the old one. Only processes signed by the extension's own team are accepted.
/// State lives on the provider's serial queue; nothing here blocks an NE callback.
final class FilterService: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let queue: DispatchQueue
    private weak var handler: (any FilterServiceHandler)?
    private var listener: NSXPCListener?
    /// The connected app (queue only).
    private var connection: NSXPCConnection?
    private var client: (any SubzeroFilterClientXPC)?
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
        connection?.invalidate()
        connection = nil
        client = nil
    }

    /// Queue only.
    var hasClient: Bool { client != nil }

    /// Queue only. One-way messages: they never wait for the app.
    func send(flowEvents: [FilterFlowEvent]) {
        guard let client, !flowEvents.isEmpty, let data = FilterWire.encode(flowEvents) else { return }
        client.flowEvents(data)
    }

    func send(hostEvents: [FilterHostEvent]) {
        guard let client, !hostEvents.isEmpty, let data = FilterWire.encode(hostEvents) else { return }
        client.hostEvents(data)
    }

    func send(probe request: ProbeRequest) {
        guard let client, let data = FilterWire.encode(request) else { return }
        client.probeRequest(data)
    }

    // MARK: NSXPCListenerDelegate

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard let peerRequirement else {
            log.error("refused XPC connection from pid \(connection.processIdentifier): no team to check against")
            return false
        }
        // Checked by the system on every message; a peer that does not satisfy it is invalidated.
        connection.setCodeSigningRequirement(peerRequirement)
        connection.exportedInterface = NSXPCInterface(with: SubzeroFilterXPC.self)
        connection.exportedObject = Inbox(service: self)
        connection.remoteObjectInterface = NSXPCInterface(with: SubzeroFilterClientXPC.self)
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            log.error("XPC send failed: \(error.localizedDescription, privacy: .public)")
        } as? any SubzeroFilterClientXPC
        let id = ObjectIdentifier(connection)
        connection.invalidationHandler = { [weak self] in
            guard let self else { return }
            self.queue.async { self.dropped(id) }
        }
        connection.resume()

        // The listener's own queue: waiting for ours is safe (ours never waits for it).
        queue.sync {
            let previous = self.connection
            self.connection = connection
            client = proxy
            previous?.invalidate()
            log.info("app connected (pid \(connection.processIdentifier))")
            handler?.clientChanged(connected: proxy != nil)
        }
        return true
    }

    private func dropped(_ id: ObjectIdentifier) {
        guard let connection, ObjectIdentifier(connection) == id else { return }
        self.connection = nil
        client = nil
        log.info("app disconnected")
        handler?.clientChanged(connected: false)
    }

    fileprivate func deliver(_ body: @escaping @Sendable (any FilterServiceHandler) -> Void) {
        queue.async { [self] in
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

/// The object the app calls. Every message, even one that does not decode, counts as the
/// app's heartbeat, so it is handed on as raw data.
private final class Inbox: NSObject, SubzeroFilterXPC, @unchecked Sendable {
    private weak var service: FilterService?

    init(service: FilterService) {
        self.service = service
    }

    func update(_ snapshot: Data) {
        service?.deliver { $0.received(snapshot: snapshot) }
    }

    func probeResult(_ result: Data) {
        service?.deliver { $0.received(probeResult: result) }
    }
}
