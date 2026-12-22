import Foundation
import Observation
import SubzeroCore

/// The domain history of protected apps: what the route monitor's judged connections add to it,
/// when it goes to disk, and what reading the file gave.
///
/// The file is read off the main actor at launch; what is recorded before the read ends is merged
/// into it, and clears made meanwhile apply to it. Nothing is written before the read ends, and
/// nothing at all when the file belongs to a newer Subzero or could not be read.
@MainActor
@Observable
final class DomainRecorder {
    /// A connection as the history follows it.
    private struct Connection: Hashable {
        let rule: UUID
        let pid: Int32
        let proto: FlowProtocol
        let remote: IPAddress
        let remotePort: UInt16
    }

    /// A connection counted under a name.
    private struct Counted: Hashable {
        let connection: Connection
        let name: String
    }

    /// Where a reported leak went.
    private struct LeakDestination: Hashable {
        let rule: UUID
        let address: String
        let port: UInt16
    }

    private struct Sighting {
        let since: Date
        var last: Date
        /// It had a name of its own (system, SNI, DNS): its reverse DNS name adds nothing.
        var named: Bool
    }

    /// Changes worth a new name or mark are written within this; only `lastSeen` moving, within `lastSeenSaveInterval`.
    static let saveInterval: TimeInterval = 10
    static let lastSeenSaveInterval: TimeInterval = 60
    /// With the filter running, a connection known only by its reverse DNS name waits this long for its
    /// SNI or DNS name (the filter's host events come after the scan) before the PTR name is recorded.
    static let ptrGrace: TimeInterval = 2
    /// On quit, at most this long for the read and for the last write.
    static let quitTimeout: TimeInterval = 2

    /// Names each protected app connected to, kept until the user clears them.
    private(set) var history = DomainHistory()
    /// What reading the file gave; nil while it is read and when there is no file to keep it in.
    private(set) var status: DomainHistoryLoad.Status?

    /// Writing the file failed.
    @ObservationIgnored var onSaveError: (@MainActor (any Error) -> Void)?

    @ObservationIgnored private let writer: DomainHistoryWriter?
    @ObservationIgnored private var loaded: Bool
    @ObservationIgnored private var writable = false
    /// Not written yet, by how soon it should be.
    @ObservationIgnored private var unsaved = DomainHistory.Change.none
    /// `uptime` of the last write; nil before the first.
    @ObservationIgnored private var savedAt: TimeInterval?
    /// When each counted connection was last seen: counted again after `DomainHistory.connectionWindow` out of sight.
    @ObservationIgnored private var counted: [Counted: Date] = [:]
    @ObservationIgnored private var sightings: [Connection: Sighting] = [:]
    /// The name each reported leak was last recorded under. A leak is reported at once, often by address:
    /// its row then appears under the name that came later.
    @ObservationIgnored private var leakNames: [LeakDestination: String] = [:]
    /// Clears made before the read ended: they apply to what it brings.
    @ObservationIgnored private var clearedBeforeLoad: Set<UUID> = []
    @ObservationIgnored private var clearedAllBeforeLoad = false

    /// - Parameter store: where the history is kept; `nil` keeps it in memory only.
    init(store: (any DomainHistoryStoring)?) {
        writer = store.map { DomainHistoryWriter(store: $0) }
        loaded = store == nil
        writer?.load { [weak self] in
            Task { @MainActor in self?.applyLoaded() }
        }
    }

    // MARK: Recording

    /// Notes a connection the route monitor judged.
    /// - Parameters:
    ///   - ptr: the reverse DNS name of the address, when the flow has no name of its own.
    ///   - holdPTR: the filter runs, so a better name may still come for this connection.
    ///   - interface: BSD name of the interface the connection went through, when known (a tunnel is recorded as a token).
    ///   - process: the process that made the connection, when known.
    ///   - ptrPending: a reverse DNS lookup for the address is under way: a connection around the VPN
    ///     without a name waits for it rather than being recorded by address.
    func note(
        _ flow: Flow, ptr: String?, rule: AppRule, status: RouteStatus, dropped: Bool, holdPTR: Bool,
        interface: String? = nil, process: DomainHistory.EntryProcess? = nil, ptrPending: Bool = false, now: Date
    ) {
        var wentAround = dropped
        if case .leak = status { wentAround = true }
        let token = interface.map(DomainRecord.interfaceToken(forBSDName:))
        guard let entry = DomainHistory.entry(
            for: flow, ptr: ptr, local: status == .local, wentAround: wentAround, interface: token, process: process
        ) else { return }
        let connection = Connection(rule: rule.id, pid: flow.pid, proto: flow.proto, remote: flow.remote, remotePort: flow.remotePort)
        var sighting = sightings[connection] ?? Sighting(since: now, last: now, named: false)
        sighting.last = now
        if let source = entry.source, source != .ptr { sighting.named = true }
        sightings[connection] = sighting
        if entry.source == .ptr || (entry.source == nil && !entry.local) {
            if sighting.named { return }
            if holdPTR, Self.within(Self.ptrGrace, from: sighting.since, to: now) { return }
        }
        // By address only once no reverse DNS name is coming: else the leak shows twice, by address and by name.
        if entry.source == nil, !entry.local, ptrPending { return }

        if wentAround, !leakNames.isEmpty {
            let leak = LeakDestination(rule: rule.id, address: flow.remote.description, port: flow.remotePort)
            if leakNames[leak] != nil { leakNames[leak] = entry.name }
        }
        let seen = counted.updateValue(now, forKey: Counted(connection: connection, name: entry.name))
        let newConnection = seen.map { !Self.within(DomainHistory.connectionWindow, from: $0, to: now) } ?? true
        // Asked first, so a sighting with nothing new does not count as a change of the observed history.
        let change = history.change(
            app: rule.id, name: rule.name, entry: entry, newConnection: newConnection, wentAround: wentAround, at: now
        )
        guard change != .none else { return }
        history.record(app: rule.id, name: rule.name, entry: entry, newConnection: newConnection, wentAround: wentAround, at: now)
        unsaved = max(unsaved, change)
    }

    /// Describes a leak about to be reported and remembers what its connections get recorded under from now on.
    func follow(_ flow: Flow, ptr: String?, rule: UUID) -> LeakedConnection {
        let address = flow.remote.description
        let name = DomainHistory.entry(for: flow, ptr: ptr, local: false, wentAround: true)?.name ?? address
        leakNames[LeakDestination(rule: rule, address: address, port: flow.remotePort)] = name
        return LeakedConnection(rule: rule, name: name, address: address, port: flow.remotePort)
    }

    /// The row a reported leak has in the history: under the name it was reported with, else under the one
    /// learned later, else under its address. Nil when there is none (cleared, or not recorded yet).
    func domain(of leak: LeakedConnection) -> String? {
        guard let domains = history.apps[leak.rule]?.domains else { return nil }
        let later = leakNames[LeakDestination(rule: leak.rule, address: leak.address, port: leak.port)]
        return [leak.name, later, leak.address].compactMap { $0 }.first { domains[$0] != nil }
    }

    /// Forgets one app's domains, or all of them when `app` is nil, and writes that right away.
    /// Connections still open are news again.
    func clear(app: UUID?, at uptime: TimeInterval) {
        if app.map({ history.apps[$0] != nil }) ?? !history.isEmpty { history.clear(app: app) }
        counted = app.map { app in counted.filter { $0.key.connection.rule != app } } ?? [:]
        sightings = app.map { app in sightings.filter { $0.key.rule != app } } ?? [:]
        unsaved = .content
        guard loaded else {
            if let app { clearedBeforeLoad.insert(app) } else { clearedAllBeforeLoad = true }
            return
        }
        write(at: uptime)
    }

    // MARK: Saving

    /// On the engine's tick: forgets old sightings and writes the history when it is due.
    func saveIfDue(at uptime: TimeInterval, now: Date) {
        if counted.contains(where: { !Self.within(DomainHistory.connectionWindow, from: $0.value, to: now) }) {
            counted = counted.filter { Self.within(DomainHistory.connectionWindow, from: $0.value, to: now) }
        }
        if sightings.contains(where: { !Self.within(DomainHistory.connectionWindow, from: $0.value.last, to: now) }) {
            sightings = sightings.filter { Self.within(DomainHistory.connectionWindow, from: $0.value.last, to: now) }
        }
        guard unsaved != .none else { return }
        let interval = unsaved == .content ? Self.saveInterval : Self.lastSeenSaveInterval
        if let last = savedAt, Self.within(interval, from: last, to: uptime) { return }
        write(at: uptime)
    }

    /// Quit: waits for the read (it may hold sightings to merge) and the last write, each at most 2 s.
    func finish() {
        guard let writer else { return }
        writer.wait(timeout: Self.quitTimeout)
        applyLoaded()
        guard loaded, writable, unsaved != .none else { return }
        unsaved = .none
        writer.save(history) { _ in }
        writer.wait(timeout: Self.quitTimeout)
    }

    /// Hands the history to the writer, unless the file is not ours to write (or not read yet).
    private func write(at uptime: TimeInterval) {
        guard loaded, writable, let writer else { return }
        let change = unsaved
        unsaved = .none
        savedAt = uptime
        writer.save(history) { [weak self] error in
            Task { @MainActor in self?.saveFailed(error, change) }
        }
    }

    /// The write is retried (on the next due tick, or on quit).
    private func saveFailed(_ error: any Error, _ change: DomainHistory.Change) {
        unsaved = max(unsaved, change)
        onSaveError?(error)
    }

    // MARK: Loading

    /// Takes the read's result, once: the clears made meanwhile apply to it, the sightings made meanwhile join it.
    private func applyLoaded() {
        guard !loaded, let result = writer?.takeLoaded() else { return }
        var merged = result.history
        if clearedAllBeforeLoad {
            merged = DomainHistory()
        } else {
            for app in clearedBeforeLoad { merged.clear(app: app) }
        }
        let news = !history.isEmpty || clearedAllBeforeLoad || !clearedBeforeLoad.isEmpty
        merged.merge(history)
        clearedBeforeLoad = []
        clearedAllBeforeLoad = false
        loaded = true
        writable = result.writable
        status = result.status
        if merged != history { history = merged }
        if news { unsaved = .content }
    }

    // MARK: Tests and snapshots

    /// Waits for the read and the writes queued so far, and takes the read's result.
    func settle() async {
        await writer?.idle()
        applyLoaded()
    }

    #if DEBUG
    /// A fixed history for UI snapshots (never written).
    func debugApply(_ history: DomainHistory) {
        self.history = history
    }
    #endif

    /// `to` is less than `period` after `from`. A clock that went back counts as the period being over.
    private static func within(_ period: TimeInterval, from: TimeInterval, to: TimeInterval) -> Bool {
        let elapsed = to - from
        return elapsed >= 0 && elapsed < period
    }

    private static func within(_ period: TimeInterval, from: Date, to: Date) -> Bool {
        within(period, from: from.timeIntervalSinceReferenceDate, to: to.timeIntervalSinceReferenceDate)
    }
}
