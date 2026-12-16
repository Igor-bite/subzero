import Foundation
import SubzeroCore

/// The app's side of the content filter: turns the extension and its configuration on and
/// off, and talks to it over XPC.
///
/// States (`onStateChange` reports each change):
/// - no extension in this build → `.unavailable`, for good;
/// - not in /Applications → `.notInApplications` (nothing is asked of the system);
/// - otherwise `.off` until `enable(explicit:)`, then `.starting` → activation request
///   (`.needsApproval` while the user decides) → filter configuration saved
///   (`.needsFilterPermission` if the user refuses) → XPC connection → `.waitingForApp`
///   (connected, the engine has no snapshot yet) or `.running`; a launch (not explicit) finds the
///   filter the user turned off in System Settings → `.disabledInSettings`, left off;
/// - a dropped connection → `.starting` and a new one after `reconnectDelay`, while the filter
///   is on; `failingAfter` drops in a row (reset by a message from the extension or a
///   connection that lasts `stableDelay`) → `.failed`, still retrying;
/// - the filter turned off or removed outside the app (System Settings) →
///   `.disabledInSettings`, no connection; back on → connects again. A burst of change
///   notifications is one status check, and the ones right after our own load or save (which
///   post the same notification) are ignored, so a check never sets off the next;
/// - `disable()` / `uninstall()` → `.off`; any system error → `.failed(message)`.
///
/// Every NetworkExtension configuration change (enable, disable, remove, re-read after an
/// outside change) runs in one chain, in call order, so the latest intent is applied last
/// even when saving waits for the user's answer.
///
/// The extension ignores a connection until its first message, so every new connection
/// opens with the latest snapshot (a disabled placeholder before the engine sends one).
@MainActor
public final class FilterLink {
    /// A connection that lasts this long without dropping resets the failure count.
    static let stableDelay: Duration = .seconds(30)
    /// Connection drops in a row before the link reports a failure.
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
    /// A connection that lasts this long after its first message counts as up: one-way XPC
    /// gives no other sign that the extension is there.
    private let settleDelay: Duration
    /// Pause before connecting again after the connection went away.
    private let reconnectDelay: Duration
    /// Change notifications this soon after our own NetworkExtension call are its echo.
    private let ownChangeQuiet: Duration
    /// How long «Удалить расширение» waits before it says the removal has not finished.
    private let uninstallTimeout: Duration

    /// The app wants the filter on.
    private var wanted = false
    /// Our filter configuration is saved and enabled: the link keeps a connection.
    private var filterOn = false
    /// Our filter was turned off or removed outside the app while wanted.
    private var offInSettings = false
    /// Bumped by every enable/disable/uninstall: answers to an older request are dropped.
    private var generation = 0
    private var connection: (any FilterConnectionHandle)?
    private var connectionSerial: UInt64 = 0
    private var settled = false
    /// Connection drops since the extension last proved itself.
    private var drops = 0
    private var reconnectTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    /// The tail of the NetworkExtension configuration chain.
    private var configTask: Task<Void, Never>?
    private var observing = false
    /// A status check is queued and has not started yet.
    private var statusCheckQueued = false
    /// Configuration steps running now, and when the last one ended.
    private var runningSteps = 0
    private var lastStepEnded: ContinuousClock.Instant?
    /// The engine's latest snapshot, sent again on every new connection.
    private var latest: FilterSnapshot?

    public init(
        configuration: FilterConfiguration? = FilterConfiguration.fromMainBundle(),
        bundleURL: URL = Bundle.main.bundleURL,
        system: (any FilterSystemControl)? = nil,
        settleDelay: Duration = .seconds(1),
        reconnectDelay: Duration = .seconds(2),
        ownChangeQuiet: Duration = .seconds(1),
        uninstallTimeout: Duration = .seconds(30)
    ) {
        self.configuration = configuration
        self.inApplications = FilterActivation.isInApplications(bundleURL)
        self.system = system ?? SystemFilterControl()
        self.settleDelay = settleDelay
        self.reconnectDelay = reconnectDelay
        self.ownChangeQuiet = ownChangeQuiet
        self.uninstallTimeout = uninstallTimeout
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
    /// - Parameter explicit: the user asked for it (turned the monitor on, «Включить расширение»).
    ///   Otherwise (a launch) a filter the user turned off in System Settings is left off:
    ///   `.disabledInSettings` until they turn it on there or ask here.
    public func enable(explicit: Bool) {
        guard let configuration else { return }
        guard inApplications else {
            state = .notInApplications
            return
        }
        if wanted, [.starting, .waitingForApp, .running].contains(state) { return }
        stopLink()
        wanted = true
        let current = generation
        state = .starting
        observeChanges()
        system.activate(extensionID: configuration.filterBundleID) { [weak self] event in
            self?.activation(event, generation: current, explicit: explicit)
        }
    }

    /// Turns the filter off (`isEnabled = false`); the extension stays installed.
    public func disable() {
        guard configuration != nil else { return }
        stopLink()
        latest = nil
        state = idleState
        let current = generation
        configure { link, system in
            do {
                try await system.disableFilter()
            } catch {
                filterLog.error("disabling the filter failed: \(error as NSError, privacy: .public)")
                guard link.generation == current else { return }
                link.state = .failed(FilterActivation.message(for: error as NSError))
            }
        }
    }

    /// Removes the filter configuration and deactivates the extension. `.removedPendingReboot` when
    /// the system finishes only on restart. After `uninstallTimeout` (the system may be waiting for an
    /// administrator's password) `.failed`, and the request's own outcome replaces it when it comes.
    public func uninstall() async {
        guard let configuration else { return }
        stopLink()
        latest = nil
        state = idleState
        let current = generation
        let extensionID = configuration.filterBundleID
        let deactivate = inApplications
        await configure { link, system in
            let request = Task { @MainActor () -> FilterLinkState? in
                do {
                    let afterReboot = try await FilterActivation.uninstall(
                        extensionID: extensionID, deactivate: deactivate, system: system)
                    return afterReboot ? .removedPendingReboot : nil
                } catch {
                    return FilterActivation.state(for: error)
                }
            }
            let outcome = await FilterActivation.withTimeout(link.uninstallTimeout) { await request.value }
            guard link.generation == current else { return }
            guard let outcome else {
                link.state = .failed("удаление не закончилось за 30 секунд — возможно, система ждёт пароль администратора")
                // Not awaited here: the chain must not wait on the user. A later enable bumps the generation.
                Task { @MainActor [weak link] in
                    let late = await request.value
                    guard let link, link.generation == current else { return }
                    link.state = late ?? link.idleState
                }
                return
            }
            link.state = outcome ?? link.idleState
        }.value
    }

    private func activation(_ event: ExtensionRequestEvent, generation current: Int, explicit: Bool) {
        guard wanted, generation == current else { return }
        switch event {
        case .needsApproval:
            state = .needsApproval
        case .completedAfterReboot:
            state = .failed("перезагрузите Mac, чтобы закончить установку расширения")
        case .failed(let error):
            filterLog.error("activation failed: \(error, privacy: .public)")
            state = FilterActivation.state(for: error)
        case .completed:
            state = .starting
            configure { link, system in
                do {
                    // Saved before and turned off since: that was the user, in System Settings.
                    if !explicit, (try? await system.filterStatus()) == .disabled {
                        guard link.wanted, link.generation == current else { return }
                        filterLog.info("the filter is off in System Settings: left off")
                        link.offInSettings = true
                        link.state = .disabledInSettings
                        return
                    }
                    try await system.enableFilter()
                    guard link.wanted, link.generation == current else {
                        // The intent changed while the system asked the user. The disable or
                        // uninstall queued behind this applies it too; this closes the gap.
                        if !link.wanted { try? await system.disableFilter() }
                        return
                    }
                    link.filterOn = true
                    link.connect()
                } catch {
                    filterLog.error("saving the filter failed: \(error as NSError, privacy: .public)")
                    guard link.wanted, link.generation == current else { return }
                    link.state = FilterActivation.state(for: error)
                }
            }
        }
    }

    /// Appends a NetworkExtension configuration step to the chain: it starts when every step
    /// called before it has finished.
    @discardableResult
    private func configure(
        _ operation: @escaping @MainActor (FilterLink, any FilterSystemControl) async -> Void
    ) -> Task<Void, Never> {
        let previous = configTask
        let system = self.system
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            self.runningSteps += 1
            await operation(self, system)
            self.runningSteps -= 1
            self.lastStepEnded = .now
        }
        configTask = task
        return task
    }

    /// Waits until the configuration chain is idle. For tests.
    func configurationIdle() async {
        while let task = configTask {
            await task.value
            if configTask == task { return }
        }
    }

    // MARK: Changes outside the app

    private func observeChanges() {
        guard !observing else { return }
        observing = true
        system.observeFilterChanges { [weak self] in self?.filterConfigurationChanged() }
    }

    /// The system's filter configuration changed (ours, or by the user in System Settings).
    /// At most one status check waits at a time; none while our own call runs or right after it.
    private func filterConfigurationChanged() {
        guard wanted, filterOn || offInSettings, !statusCheckQueued, runningSteps == 0 else { return }
        if let last = lastStepEnded, ContinuousClock.now < last + ownChangeQuiet { return }
        statusCheckQueued = true
        let current = generation
        configure { link, system in
            link.statusCheckQueued = false
            guard link.wanted, link.generation == current, link.filterOn || link.offInSettings,
                  let status = try? await system.filterStatus(),
                  link.wanted, link.generation == current
            else { return }
            filterLog.debug("filter configuration changed: \(String(describing: status), privacy: .public)")
            switch status {
            case .enabled:
                guard link.offInSettings else { return }
                filterLog.info("the filter is on again")
                link.offInSettings = false
                link.filterOn = true
                link.connect()
            case .disabled, .missing:
                guard link.filterOn else { return }
                filterLog.info("the filter was turned off outside the app")
                link.dropConnection()
                link.filterOn = false
                link.offInSettings = true
                link.state = .disabledInSettings
            }
        }
    }

    // MARK: Connection

    /// Forgets the intent and the connection; answers to anything in flight are dropped.
    private func stopLink() {
        wanted = false
        filterOn = false
        offInSettings = false
        generation += 1
        dropConnection()
    }

    /// Closes the connection, telling the extension that protection is off first (best effort).
    private func dropConnection() {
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
        drops = 0
    }

    private func connect() {
        guard wanted, filterOn, connection == nil, let configuration else { return }
        connectionSerial += 1
        let id = connectionSerial
        let connection = system.connect(configuration) { [weak self] event in
            self?.connectionEvent(event, id: id)
        }
        self.connection = connection
        settled = false
        connection.send(snapshot: latest ?? Self.placeholderSnapshot)
        scheduleSettle(id)
        refreshLinkState()
    }

    private func connectionEvent(_ event: FilterConnectionEvent, id: UInt64) {
        guard let connection, connectionSerial == id else { return }
        switch event {
        case .flows(let events):
            proven(id)
            onFlowEvents?(events)
        case .hosts(let events):
            proven(id)
            onHostEvents?(events)
        case .probe(let request):
            proven(id)
            onProbeRequest?(request)
        case .interrupted:
            // The extension restarted: to the new one this is a fresh candidate.
            filterLog.info("filter connection interrupted, sending the snapshot again")
            drops += 1
            settled = false
            connection.send(snapshot: latest ?? Self.placeholderSnapshot)
            scheduleSettle(id)
            refreshLinkState()
        case .invalidated:
            filterLog.info("filter connection invalidated")
            self.connection = nil
            settleTask?.cancel()
            settleTask = nil
            drops += 1
            settled = false
            refreshLinkState()
            scheduleReconnect()
        }
    }

    /// The extension talked to us: the connection is certainly up.
    private func proven(_ id: UInt64) {
        drops = 0
        markSettled(id)
        refreshLinkState()
    }

    private func scheduleSettle(_ id: UInt64) {
        settleTask?.cancel()
        settleTask = Task { [weak self, settleDelay] in
            try? await Task.sleep(for: settleDelay)
            guard !Task.isCancelled else { return }
            self?.markSettled(id)
            try? await Task.sleep(for: Self.stableDelay)
            guard !Task.isCancelled, let self, self.connectionSerial == id, self.connection != nil else { return }
            self.drops = 0
            self.refreshLinkState()
        }
    }

    private func markSettled(_ id: UInt64) {
        guard connection != nil, connectionSerial == id, !settled else { return }
        settled = true
        refreshLinkState()
    }

    private func scheduleReconnect() {
        guard wanted, filterOn else { return }
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self, reconnectDelay] in
            try? await Task.sleep(for: reconnectDelay)
            guard !Task.isCancelled, let self else { return }
            self.reconnectTask = nil
            self.connect()
        }
    }

    /// The state while the filter is on: it follows the connection.
    private func refreshLinkState() {
        guard wanted, filterOn else { return }
        if drops >= Self.failingAfter {
            state = .failed("нет связи с расширением")
        } else if connection != nil, settled {
            state = latest == nil ? .waitingForApp : .running
        } else {
            state = .starting
        }
    }

    // MARK: Messages

    /// Remembers the snapshot for reconnects and sends it if connected. Also the heartbeat.
    public func send(_ snapshot: FilterSnapshot) {
        guard configuration != nil else { return }
        latest = snapshot
        connection?.send(snapshot: snapshot)
        refreshLinkState()
    }

    /// Blocks until the extension has taken the latest snapshot, at most `timeout` seconds: the
    /// quit snapshot must not be lost when the app exits right after it. Nothing without a connection.
    public func flush(timeout: TimeInterval) {
        guard let connection, let latest else { return }
        if connection.flush(snapshot: latest, timeout: timeout) {
            filterLog.info("snapshot \(latest.sequence) taken by the extension")
        } else {
            filterLog.error("the extension did not confirm snapshot \(latest.sequence) within \(timeout) s")
        }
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
}
