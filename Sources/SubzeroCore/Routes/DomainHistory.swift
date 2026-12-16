import Foundation

/// What Subzero knows about one domain (or local address) a protected app connected to.
public struct DomainRecord: Codable, Equatable, Sendable {
    public var firstSeen: Date
    public var lastSeen: Date
    /// Distinct connections: one per process, protocol, address and port within `DomainHistory.connectionWindow`.
    public var connections: Int
    /// Where the name came from; empty for a local address recorded without one.
    public var sources: Set<HostSource>
    /// A connection to it went around the VPN or was dropped by the filter, at least once.
    public var wentAround: Bool
    /// The connection stayed in the local network.
    public var local: Bool
    /// The interfaces its connections went through: the BSD name of a physical one (`en0`), `tunnelToken` for any tunnel.
    public var interfaces: Set<String>
    /// Names of the processes that made its connections (`ProcessRecord.displayName`), at most `maxProcesses`.
    public var processes: Set<String>
    /// Names of the processes whose connections went around the VPN, at most `maxProcesses`;
    /// `unknownProcess` for one made by a process without a name. Nil in records from before it was
    /// kept: then any of `processes` may have.
    public var aroundProcesses: Set<String>?

    /// A connection around the VPN by a process whose name is not known: no process rule covers it.
    public static let unknownProcess = ""

    /// The processes that went around the VPN, as far as the record knows.
    public var knownAroundProcesses: Set<String> {
        guard wentAround else { return [] }
        if let aroundProcesses { return aroundProcesses }
        return processes.isEmpty ? [Self.unknownProcess] : processes
    }

    /// More process names are not kept: a domain hit by dozens of short-lived helpers says enough with these.
    public static let maxProcesses = 16

    /// A tunnel's BSD name (`utun4`, `utun7`…) changes on every reconnect and would pile up in the file.
    public static let tunnelToken = "tunnel"

    /// What the history keeps for an interface: its BSD name, or `tunnelToken` for a tunnel.
    public static func interfaceToken(forBSDName name: String) -> String {
        InterfaceKind.of(name: name) == .tunnel ? tunnelToken : name
    }

    /// Known only by its reverse DNS name: who owns the address, not what the app asked for.
    public var isHint: Bool { sources == [.ptr] }

    public init(firstSeen: Date, lastSeen: Date, connections: Int, sources: Set<HostSource>, wentAround: Bool, local: Bool,
        interfaces: Set<String> = [], processes: Set<String> = [], aroundProcesses: Set<String>? = []
    ) {
        self.firstSeen = firstSeen
        self.lastSeen = lastSeen
        self.connections = connections
        self.sources = sources
        self.wentAround = wentAround
        self.local = local
        self.interfaces = interfaces
        self.processes = processes
        self.aroundProcesses = aroundProcesses
    }

    /// The process names worth showing: none when every one is a main process of the app (`main`),
    /// since the app's name already says it; otherwise all of them, the main ones first.
    public func shownProcesses(main: Set<String>) -> [String] {
        guard !processes.isSubset(of: main) else { return [] }
        return processes.sorted { lhs, rhs in
            let (lhsMain, rhsMain) = (main.contains(lhs), main.contains(rhs))
            if lhsMain != rhsMain { return lhsMain }
            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
    }

    private enum CodingKeys: String, CodingKey {
        case firstSeen, lastSeen, connections, sources, wentAround, local, interfaces, processes, aroundProcesses
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        firstSeen = try container.decode(Date.self, forKey: .firstSeen)
        lastSeen = try container.decode(Date.self, forKey: .lastSeen)
        connections = try container.decode(Int.self, forKey: .connections)
        // One by one: a source a newer Subzero knows does not cost the whole record.
        let names = try container.decodeIfPresent([String].self, forKey: .sources) ?? []
        sources = Set(names.compactMap(HostSource.init(rawValue:)))
        wentAround = try container.decodeIfPresent(Bool.self, forKey: .wentAround) ?? false
        local = try container.decodeIfPresent(Bool.self, forKey: .local) ?? false
        interfaces = try container.decodeIfPresent(Set<String>.self, forKey: .interfaces) ?? []
        processes = try container.decodeIfPresent(Set<String>.self, forKey: .processes) ?? []
        aroundProcesses = try container.decodeIfPresent(Set<String>.self, forKey: .aroundProcesses)
    }
}

/// The domains of one protected app (`AppRule.id`).
public struct AppDomains: Codable, Equatable, Sendable {
    public struct Row: Equatable, Sendable {
        public let domain: String
        public let record: DomainRecord
        /// `DomainRecord.shownProcesses`: empty when only the app's main process connected.
        public let processes: [String]
    }

    /// The rule's name when last recorded: the group stays readable after the rule is renamed or removed.
    public var name: String
    public var domains: [String: DomainRecord]
    /// Names of the app's main processes: those its rule matches themselves, not their children.
    public var mainProcesses: Set<String>

    public init(name: String, domains: [String: DomainRecord] = [:], mainProcesses: Set<String> = []) {
        self.name = name
        self.domains = domains
        self.mainProcesses = mainProcesses
    }

    /// At least one domain went around the VPN or was dropped.
    public var wentAround: Bool { domains.values.contains { $0.wentAround } }

    /// Latest first (then by name); only those whose name or shown process contains `query`
    /// (case-insensitive) when it is not blank.
    public func rows(matching query: String = "") -> [Row] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return domains
            .map { Row(domain: $0.key, record: $0.value, processes: $0.value.shownProcesses(main: mainProcesses)) }
            .filter { needle.isEmpty || $0.domain.contains(needle) || $0.processes.contains { $0.lowercased().contains(needle) } }
            .sorted { ($1.record.lastSeen, $0.domain) < ($0.record.lastSeen, $1.domain) }
    }
}

/// What the user has allowed to go around the VPN for one protected app, as the domain history
/// checks it: a domain that went around counts only while something there is not allowed.
public struct AroundAllowance: Sendable {
    public let allowed: [RouteAllowEntry]
    /// Only rules that let the connection through («Разрешить»).
    public let processRules: [ProcessRouteRule]

    public init(allowed: [RouteAllowEntry], processRules: [ProcessRouteRule]) {
        self.allowed = allowed
        self.processRules = processRules.filter { $0.action == .off }
    }

    /// Everything around the VPN to `name` is allowed: by an allow-list, or for each process that went
    /// there by a rule that lets it through.
    public func covers(_ name: String, _ record: DomainRecord) -> Bool {
        if allowed.contains(where: { $0.matches(name: name) }) { return true }
        let around = record.knownAroundProcesses
        return !around.isEmpty && around.allSatisfy { process in
            processRules.contains { $0.process == process && $0.destination.matches(name: name) }
        }
    }
}

extension DomainRecord {
    /// Went around the VPN, and not everything of that is allowed now.
    public func wentAround(beyond allowance: AroundAllowance?, name: String) -> Bool {
        guard wentAround else { return false }
        guard let allowance else { return true }
        return !allowance.covers(name, self)
    }
}

extension AppDomains {
    /// Some domain went around the VPN, and not everything of that is allowed now.
    public func wentAround(beyond allowance: AroundAllowance?) -> Bool {
        domains.contains { $0.value.wentAround(beyond: allowance, name: $0.key) }
    }
}

/// Unique domains each protected app connected to, kept until the user clears them.
///
/// Connections are recorded under the domain the app asked for (system, SNI or DNS name), or else
/// under the reverse DNS name of the address (a hint about its owner, marked by its `.ptr` source).
/// Connections that stay in the local network are recorded too, by address when they have no name;
/// so are those without a name that went around the VPN.
public struct DomainHistory: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    /// A connection is counted once per this window, however often it is seen.
    public static let connectionWindow: TimeInterval = 600
    /// Seeing a domain again moves `lastSeen` at most this often (nothing else changing).
    public static let lastSeenStep: TimeInterval = 60

    /// What a connection is recorded under.
    public struct Entry: Equatable, Sendable {
        public let name: String
        public let source: HostSource?
        public let local: Bool
        /// The interface the connection went through, when known, as `DomainRecord.interfaces` keeps it.
        public let interface: String?
        /// The process that made the connection, when known.
        public let process: EntryProcess?

        public init(name: String, source: HostSource?, local: Bool, interface: String? = nil, process: EntryProcess? = nil) {
            self.name = name
            self.source = source
            self.local = local
            self.interface = interface
            self.process = process
        }
    }

    /// A process as the history keeps it: its shown name, and whether the app's rule matches it itself.
    public struct EntryProcess: Equatable, Sendable {
        public let name: String
        /// The rule matches this process, not one of its ancestors.
        public let main: Bool

        public init(name: String, main: Bool) {
            self.name = name
            self.main = main
        }
    }

    /// What a sighting changed, by how soon it is worth writing down.
    public enum Change: Int, Comparable, Sendable {
        case none
        /// Only `lastSeen` moved.
        case lastSeen
        /// A new app, name or domain, a counted connection, a source, an interface or a mark.
        case content

        public static func < (lhs: Change, rhs: Change) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public var apps: [UUID: AppDomains]

    public init(apps: [UUID: AppDomains] = [:]) {
        self.apps = apps
    }

    public var isEmpty: Bool { apps.isEmpty }

    /// `host` as a domain: lowercase, without the trailing dot. Nil for an address or nothing at all.
    public static func domain(_ host: String) -> String? {
        var name = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty, !name.contains(":"), !name.contains(" "), IPAddress(name) == nil else { return nil }
        return name
    }

    /// What `flow` is recorded under, one name per connection: the name the app asked for (system,
    /// SNI, DNS); without one, the reverse DNS name (`ptr`, or the flow's own PTR name); without any,
    /// the address of a local connection or of one that went around the VPN (`wentAround`), so a
    /// leak notified by address is in the history too. Nil for any other remote connection without a name.
    public static func entry(
        for flow: Flow, ptr: String?, local: Bool, wentAround: Bool = false, interface: String? = nil,
        process: EntryProcess? = nil
    ) -> Entry? {
        if let host = flow.host, let source = flow.hostSource, source != .ptr, let name = domain(host) {
            return Entry(name: name, source: source, local: local, interface: interface, process: process)
        }
        let reverse = flow.hostSource == .ptr ? flow.host : nil
        if let name = (reverse ?? ptr).flatMap(domain) {
            return Entry(name: name, source: .ptr, local: local, interface: interface, process: process)
        }
        guard local || wentAround else { return nil }
        return Entry(name: flow.remote.description, source: nil, local: local, interface: interface, process: process)
    }

    /// Notes a sighting, changing the stored records in place. Returns what changed.
    /// - Parameters:
    ///   - name: the rule's current name.
    ///   - newConnection: a connection not counted yet (the caller keeps the window).
    ///   - wentAround: this connection goes around the VPN or was dropped.
    @discardableResult
    public mutating func record(
        app: UUID, name: String, entry: Entry, newConnection: Bool, wentAround: Bool, at date: Date
    ) -> Change {
        var change = Change.none
        if apps[app] == nil {
            apps[app] = AppDomains(name: name)
            change = .content
        } else if apps[app]?.name != name {
            apps[app]?.name = name
            change = .content
        }
        if let process = entry.process, process.main, apps[app]?.mainProcesses.insert(process.name).inserted == true {
            change = .content
        }
        let (record, recordChange) = Self.updated(
            apps[app]?.domains[entry.name], entry: entry, newConnection: newConnection, wentAround: wentAround, at: date
        )
        if recordChange != .none { apps[app]?.domains[entry.name] = record }
        return max(change, recordChange)
    }

    /// What `record` with the same arguments would change, without changing anything.
    public func change(app: UUID, name: String, entry: Entry, newConnection: Bool, wentAround: Bool, at date: Date) -> Change {
        guard let group = apps[app] else { return .content }
        var renamed: Change = group.name != name ? .content : .none
        if let process = entry.process, process.main, !group.mainProcesses.contains(process.name) { renamed = .content }
        let recordChange = Self.updated(
            group.domains[entry.name], entry: entry, newConnection: newConnection, wentAround: wentAround, at: date
        ).change
        return max(renamed, recordChange)
    }

    private static func updated(
        _ existing: DomainRecord?, entry: Entry, newConnection: Bool, wentAround: Bool, at date: Date
    ) -> (record: DomainRecord, change: Change) {
        guard var record = existing else {
            let new = DomainRecord(
                firstSeen: date, lastSeen: date, connections: 1, sources: entry.source.map { [$0] } ?? [],
                wentAround: wentAround, local: entry.local,
                interfaces: entry.interface.map { [$0] } ?? [], processes: entry.process.map { [$0.name] } ?? [],
                aroundProcesses: wentAround ? [entry.process?.name ?? DomainRecord.unknownProcess] : []
            )
            return (new, .content)
        }
        var change = Change.none
        if newConnection {
            record.connections += 1
            change = .content
        }
        if let source = entry.source, record.sources.insert(source).inserted { change = .content }
        if let interface = entry.interface, record.interfaces.insert(interface).inserted { change = .content }
        if let process = entry.process, record.processes.count < DomainRecord.maxProcesses,
           record.processes.insert(process.name).inserted {
            change = .content
        }
        if wentAround {
            // Started from what the record knew, so an older one keeps its «any of them may have».
            var around = record.knownAroundProcesses
            if around.count < DomainRecord.maxProcesses,
               around.insert(entry.process?.name ?? DomainRecord.unknownProcess).inserted || record.aroundProcesses == nil {
                record.aroundProcesses = around
                change = .content
            }
            if !record.wentAround {
                record.wentAround = true
                change = .content
            }
        }
        if entry.local, !record.local {
            record.local = true
            change = .content
        }
        if date > record.lastSeen, change != .none || date.timeIntervalSince(record.lastSeen) >= lastSeenStep {
            record.lastSeen = date
            change = max(change, .lastSeen)
        }
        return (record, change)
    }

    /// Adds `other` (newer sightings) to this history: counts add up, sources and marks join, the
    /// first and last sightings widen, names come from `other`.
    public mutating func merge(_ other: DomainHistory) {
        for (id, app) in other.apps {
            guard apps[id] != nil else {
                apps[id] = app
                continue
            }
            apps[id]?.name = app.name
            apps[id]?.mainProcesses.formUnion(app.mainProcesses)
            for (name, theirs) in app.domains {
                guard let mine = apps[id]?.domains[name] else {
                    apps[id]?.domains[name] = theirs
                    continue
                }
                apps[id]?.domains[name] = DomainRecord(
                    firstSeen: min(mine.firstSeen, theirs.firstSeen), lastSeen: max(mine.lastSeen, theirs.lastSeen),
                    connections: mine.connections + theirs.connections, sources: mine.sources.union(theirs.sources),
                    wentAround: mine.wentAround || theirs.wentAround, local: mine.local || theirs.local,
                    interfaces: mine.interfaces.union(theirs.interfaces),
                    processes: Set(mine.processes.union(theirs.processes).sorted().prefix(DomainRecord.maxProcesses)),
                    aroundProcesses: Set(mine.knownAroundProcesses.union(theirs.knownAroundProcesses).sorted()
                        .prefix(DomainRecord.maxProcesses))
                )
            }
        }
    }

    /// Forgets one app's domains, or everything when `app` is nil. Returns whether anything was there.
    @discardableResult
    public mutating func clear(app: UUID?) -> Bool {
        guard let app else {
            defer { apps = [:] }
            return !apps.isEmpty
        }
        return apps.removeValue(forKey: app) != nil
    }

    // MARK: Codable

    private struct StoredApp: Codable {
        let id: UUID
        let name: String
        let domains: [String: DomainRecord]
        /// Absent in files from before process names.
        let mainProcesses: Set<String>?
    }

    private enum CodingKeys: String, CodingKey {
        case version, apps
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard version <= Self.currentVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .version, in: container, debugDescription: "Domain history version \(version) is newer than \(Self.currentVersion)"
            )
        }
        let stored = try container.decode([StoredApp].self, forKey: .apps)
        apps = Dictionary(stored.map { ($0.id, AppDomains(name: $0.name, domains: $0.domains, mainProcesses: $0.mainProcesses ?? [])) }, uniquingKeysWith: { first, _ in first })
    }

    /// `{"version": 1, "apps": [{"id", "name", "domains": {"github.com": {...}}}]}`, apps by name.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentVersion, forKey: .version)
        let stored = apps
            .map { StoredApp(
                id: $0.key, name: $0.value.name, domains: $0.value.domains,
                mainProcesses: $0.value.mainProcesses.isEmpty ? nil : $0.value.mainProcesses
            ) }
            .sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
        try container.encode(stored, forKey: .apps)
    }
}

/// What reading the history file gave, and whether this run may write it.
public struct DomainHistoryLoad: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case loaded
        /// No file yet.
        case missing
        /// Written by a newer Subzero: left as it is.
        case newer
        /// Could not be read (permissions, I/O): left as it is.
        case unreadable
        /// Not a history; moved aside under this file name, a new one is started.
        case movedAside(String)
        /// Not a history, and it could not be moved aside: left as it is.
        case corruptKept
    }

    public let history: DomainHistory
    public let status: Status

    public init(history: DomainHistory = DomainHistory(), status: Status) {
        self.history = history
        self.status = status
    }

    /// The file may be (over)written. Otherwise the history of this run stays in memory only.
    public var writable: Bool {
        switch status {
        case .loaded, .missing, .movedAside: true
        case .newer, .unreadable, .corruptKept: false
        }
    }
}
