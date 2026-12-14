import Foundation
import SubzeroCore

/// The app's side of the content filter: turns the extension and its configuration on and
/// off, and talks to it over XPC.
///
/// States (`onStateChange` reports each change):
/// - no extension in this build → `.unavailable`, for good;
/// - not in /Applications → `.notInApplications` (nothing is asked of the system);
/// - otherwise `.off` until `enable()`, then `.starting` → activation request
///   (`.needsApproval` while the user decides) → filter configuration saved
///   (`.needsFilterPermission` if the user refuses) → XPC connection → `.waitingForApp`
///   (connected, the engine has no snapshot yet) or `.running`;
/// - a dropped connection → `.starting` and a new one 2 s later, while the filter is on;
///   after `failingAfter` attempts in a row without a settled connection → `.failed`,
///   still retrying;
/// - `disable()` / `uninstall()` → `.off`; any system error → `.failed(message)`.
///
/// The extension ignores a connection until its first message, so every new connection
/// opens with the latest snapshot (a disabled placeholder before the engine sends one).
@MainActor
public final class FilterLink {
    /// Pause before connecting again after the connection went away.
    static let reconnectDelay: Duration = .seconds(2)
    /// A connection that lasts this long after its first message counts as up: one-way XPC
    /// gives no other sign that the extension is there.
    static let settleDelay: Duration = .seconds(1)
    /// Connection attempts in a row that never settle before the link reports a failure.
    static let failingAfter = 5

    /// Sent on a (re)connect before the engine's first snapshot: protection off, so the
    /// filter passes everything, but the extension accepts the connection.
    public static let placeholderSnapshot = FilterSnapshot(
        enabled: false, action: .off, hold: false, rules: [], targets: [:],
        context: RouteContext(references: [], referenceAllowed: false, labels: [:], allowed: [], proxyInterfaces: [:]),
        fingerprints: [:], interfaces: [], networkID: "", sequence: 0)

    public private(set) var state: FilterLinkState {
        didSet {
            guard state != oldValue else { return }
            filterLog.info("filter link: \(String(describing: self.state), privacy: .public)")
            onStateChange?(state)
        }
    }

    public var onStateChange: (@MainActor (FilterLinkState) -> Void)?
    public var onFlowEvents: (@MainActor ([FilterFlowEvent]) -> Void)?
    public var onHostEvents: (@MainActor ([FilterHostEvent]) -> Void)?
    public var onProbeRequest: (@MainActor (ProbeRequest) -> Void)?

    public let configuration: FilterConfiguration?
    private let inApplications: Bool
    private let system: any FilterSystemControl

    /// The app wants the filter on.
    private var wanted = false
    /// The filter configuration is saved and enabled: the link keeps a connection.
    private var filterOn = false
    /// Bumped by every enable/disable/uninstall: answers to an older request are dropped.
    private var generation = 0
    private var connection: FilterConnection?
    private var connectionSerial: UInt64 = 0
    private var settled = false
    private var unsettledAttempts = 0
    private var reconnectTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    /// The engine's latest snapshot, sent again on every new connection.
    private var latest: FilterSnapshot?

    public init(
        configuration: FilterConfiguration? = FilterConfiguration.fromMainBundle(),
        bundleURL: URL = Bundle.main.bundleURL,
        system: (any FilterSystemControl)? = nil
    ) {
        self.configuration = configuration
        self.inApplications = FilterActivation.isInApplications(bundleURL)
        self.system = system ?? SystemFilterControl()
        if configuration == nil {
            state = .unavailable
        } else {
            state = inApplications ? .off : .notInApplications
        }
    }

    /// State when the filter is not wanted.
    private var idleState: FilterLinkState {
        configuration == nil ? .unavailable : inApplications ? .off : .notInApplications
    }

    // MARK: On and off

    /// Activates the extension (again: a new build replaces the old one), then saves the
    /// filter enabled and connects. Nothing while already on its way.
    public func enable() {
        guard let configuration else { return }
        guard inApplications else {
            state = .notInApplications
            return
        }
        if wanted, [.starting, .waitingForApp, .running].contains(state) { return }
        stopLink()
        wanted = true
        generation += 1
        let current = generation
        state = .starting
        system.activate(extensionID: configuration.filterBundleID) { [weak self] event in
            self?.activation(event, generation: current)
        }
    }

    /// Turns the filter off (`isEnabled = false`); the extension stays installed.
    public func disable() {
        guard configuration != nil else { return }
        stopLink()
        state = idleState
        let current = generation
        Task { [weak self, system] in
            do {
                try await system.disableFilter()
            } catch {
                guard let self, self.generation == current else { return }
                filterLog.error("disabling the filter failed: \(error.localizedDescription, privacy: .public)")
                self.state = FilterActivation.state(for: error)
            }
        }
    }

    /// Removes the filter configuration and deactivates the extension.
    public func uninstall() async {
        guard let configuration else { return }
        stopLink()
        state = idleState
        let current = generation
        do {
            try await FilterActivation.uninstall(extensionID: configuration.filterBundleID, system: system)
            guard generation == current else { return }
            state = idleState
        } catch {
            guard generation == current else { return }
            filterLog.error("removing the filter failed: \(error.localizedDescription, privacy: .public)")
            state = FilterActivation.state(for: error)
        }
    }

    private func activation(_ event: ExtensionRequestEvent, generation current: Int) {
        guard wanted, generation == current else { return }
        switch event {
        case .needsApproval:
            state = .needsApproval
        case .completedAfterReboot:
            state = .failed("Restart the Mac to finish installing the filter extension")
        case .failed(let error):
            filterLog.error("activation failed: \(error, privacy: .public)")
            state = FilterActivation.state(for: error)
        case .completed:
            state = .starting
            Task { [weak self, system] in
                do {
                    try await system.enableFilter()
                    guard let self, self.wanted, self.generation == current else { return }
                    self.filterOn = true
                    self.connect()
                } catch {
                    guard let self, self.wanted, self.generation == current else { return }
                    filterLog.error("saving the filter failed: \(error as NSError, privacy: .public)")
                    self.state = FilterActivation.state(for: error)
                }
            }
        }
    }

    /// Drops the connection (telling the extension that protection is off first) and any
    /// request in flight.
    private func stopLink() {
        wanted = false
        filterOn = false
        generation += 1
        reconnectTask?.cancel()
        reconnectTask = nil
        settleTask?.cancel()
        settleTask = nil
        if let connection {
            var off = latest ?? Self.placeholderSnapshot
            off.enabled = false
            connection.send(snapshot: off)
            connection.invalidate()
        }
        connection = nil
        settled = false
        unsettledAttempts = 0
    }

    // MARK: Messages

    /// Remembers the snapshot for reconnects and sends it if connected. Also the heartbeat.
    public func send(_ snapshot: FilterSnapshot) {
        guard configuration != nil else { return }
        latest = snapshot
        connection?.send(snapshot: snapshot)
        refreshLinkState()
    }

    public func sendProbeResult(_ request: ProbeRequest, _ state: FingerprintState) {
        connection?.send(probeResult: ProbeResult(request: request, state: state))
    }

    /// The bytes a snapshot crosses XPC as: `FilterWire` JSON with sorted keys, so the same
    /// snapshot always gives the same bytes (the extension's decoder does not care).
    nonisolated static func encode(_ snapshot: FilterSnapshot) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(snapshot)
    }

    // MARK: Connection

    private func connect() {
        guard wanted, filterOn, connection == nil, let configuration else { return }
        connectionSerial += 1
        let id = connectionSerial
        let connection = FilterConnection(configuration: configuration, id: id) { [weak self] event in
            self?.connectionEvent(event, id: id)
        }
        self.connection = connection
        settled = false
        connection.send(snapshot: latest ?? Self.placeholderSnapshot)
        scheduleSettle(id)
        refreshLinkState()
    }

    fileprivate func connectionEvent(_ event: FilterConnection.Event, id: UInt64) {
        guard let connection, connection.id == id else { return }
        switch event {
        case .received(let message):
            // The extension talks to us: the connection is certainly up.
            markSettled(id)
            deliver(message)
        case .interrupted:
            // The extension restarted: to the new one this is a fresh candidate.
            filterLog.info("filter connection interrupted, sending the snapshot again")
            settled = false
            connection.send(snapshot: latest ?? Self.placeholderSnapshot)
            scheduleSettle(id)
            refreshLinkState()
        case .invalidated:
            filterLog.info("filter connection invalidated")
            self.connection = nil
            settleTask?.cancel()
            settleTask = nil
            if !settled { unsettledAttempts += 1 }
            settled = false
            refreshLinkState()
            scheduleReconnect()
        }
    }

    private func deliver(_ message: FilterConnection.Message) {
        switch message {
        case .flows(let events): onFlowEvents?(events)
        case .hosts(let events): onHostEvents?(events)
        case .probe(let request): onProbeRequest?(request)
        }
    }

    private func scheduleSettle(_ id: UInt64) {
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: Self.settleDelay)
            guard !Task.isCancelled else { return }
            self?.markSettled(id)
        }
    }

    private func markSettled(_ id: UInt64) {
        guard connection?.id == id, !settled else { return }
        settled = true
        unsettledAttempts = 0
        refreshLinkState()
    }

    private func scheduleReconnect() {
        guard wanted, filterOn else { return }
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: Self.reconnectDelay)
            guard !Task.isCancelled, let self else { return }
            self.reconnectTask = nil
            self.connect()
        }
    }

    /// The state while the filter is on: it follows the connection.
    private func refreshLinkState() {
        guard wanted, filterOn else { return }
        if connection != nil, settled {
            state = latest == nil ? .waitingForApp : .running
        } else if unsettledAttempts >= Self.failingAfter {
            state = .failed("No connection to the filter extension")
        } else {
            state = .starting
        }
    }
}

/// One XPC connection to the extension's Mach service. Outgoing messages are encoded and
/// sent in order on a serial queue, off the main thread; incoming ones are decoded on the
/// XPC queue and handed to the link on the main queue, in order.
private final class FilterConnection: @unchecked Sendable {
    enum Message: Sendable {
        case flows([FilterFlowEvent])
        case hosts([FilterHostEvent])
        case probe(ProbeRequest)
    }

    enum Event: Sendable {
        case received(Message)
        case interrupted
        case invalidated
    }

    let id: UInt64
    private let connection: NSXPCConnection
    private let proxy: (any SubzeroFilterXPC)?
    private let outbox = DispatchQueue(label: "subzero.filter.link", qos: .utility)

    init(configuration: FilterConfiguration, id: UInt64, events: @escaping @MainActor @Sendable (Event) -> Void) {
        self.id = id
        let post: @Sendable (Event) -> Void = { event in
            DispatchQueue.main.async { MainActor.assumeIsolated { events(event) } }
        }
        let connection = NSXPCConnection(machServiceName: configuration.machService, options: [])
        // Only an extension signed by our own team may receive the snapshot or talk back.
        connection.setCodeSigningRequirement(configuration.peerRequirement)
        connection.remoteObjectInterface = NSXPCInterface(with: SubzeroFilterXPC.self)
        connection.exportedInterface = NSXPCInterface(with: SubzeroFilterClientXPC.self)
        connection.exportedObject = FilterClientInbox(post: post)
        connection.interruptionHandler = { post(.interrupted) }
        connection.invalidationHandler = { post(.invalidated) }
        self.connection = connection
        self.proxy = connection.remoteObjectProxyWithErrorHandler { error in
            filterLog.error("filter XPC send failed: \(error.localizedDescription, privacy: .public)")
        } as? any SubzeroFilterXPC
        if proxy == nil { filterLog.error("filter XPC proxy has the wrong type") }
        connection.resume()
    }

    func send(snapshot: FilterSnapshot) {
        outbox.async { [self] in
            guard let data = FilterLink.encode(snapshot) else {
                filterLog.error("snapshot \(snapshot.sequence) did not encode")
                return
            }
            proxy?.update(data)
        }
    }

    func send(probeResult: ProbeResult) {
        outbox.async { [self] in
            FilterWire.encode(probeResult).map { proxy?.probeResult($0) }
        }
    }

    /// After everything already queued has gone out.
    func invalidate() {
        outbox.async { [self] in connection.invalidate() }
    }
}

/// What the extension calls. Runs on the XPC queue; a message that does not decode is dropped.
private final class FilterClientInbox: NSObject, SubzeroFilterClientXPC, @unchecked Sendable {
    private let post: @Sendable (FilterConnection.Event) -> Void

    init(post: @escaping @Sendable (FilterConnection.Event) -> Void) {
        self.post = post
    }

    func flowEvents(_ events: Data) {
        guard let decoded = FilterWire.decode([FilterFlowEvent].self, from: events) else {
            filterLog.error("flow events unreadable (\(events.count) bytes)")
            return
        }
        post(.received(.flows(decoded)))
    }

    func hostEvents(_ events: Data) {
        guard let decoded = FilterWire.decode([FilterHostEvent].self, from: events) else {
            filterLog.error("host events unreadable (\(events.count) bytes)")
            return
        }
        post(.received(.hosts(decoded)))
    }

    func probeRequest(_ request: Data) {
        guard let decoded = FilterWire.decode(ProbeRequest.self, from: request) else {
            filterLog.error("probe request unreadable (\(request.count) bytes)")
            return
        }
        post(.received(.probe(decoded)))
    }
}
