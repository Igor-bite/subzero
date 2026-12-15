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

    /// Known only by its reverse DNS name: who owns the address, not what the app asked for.
    public var isHint: Bool { sources == [.ptr] }

    public init(firstSeen: Date, lastSeen: Date, connections: Int, sources: Set<HostSource>, wentAround: Bool, local: Bool) {
        self.firstSeen = firstSeen
        self.lastSeen = lastSeen
        self.connections = connections
        self.sources = sources
        self.wentAround = wentAround
        self.local = local
    }

    private enum CodingKeys: String, CodingKey {
        case firstSeen, lastSeen, connections, sources, wentAround, local
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        firstSeen = try container.decode(Date.self, forKey: .firstSeen)
        lastSeen = try container.decode(Date.self, forKey: .lastSeen)
        connections = try container.decode(Int.self, forKey: .connections)
        sources = try container.decodeIfPresent(Set<HostSource>.self, forKey: .sources) ?? []
        wentAround = try container.decodeIfPresent(Bool.self, forKey: .wentAround) ?? false
        local = try container.decodeIfPresent(Bool.self, forKey: .local) ?? false
    }
}

/// The domains of one protected app (`AppRule.id`).
public struct AppDomains: Codable, Equatable, Sendable {
    public struct Row: Equatable, Sendable {
        public let domain: String
        public let record: DomainRecord
    }

    /// The rule's name when last recorded: the group stays readable after the rule is renamed or removed.
    public var name: String
    public var domains: [String: DomainRecord]

    public init(name: String, domains: [String: DomainRecord] = [:]) {
        self.name = name
        self.domains = domains
    }

    /// Latest first (then by name); only those containing `query` (case-insensitive) when it is not blank.
    public func rows(matching query: String = "") -> [Row] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return domains
            .filter { needle.isEmpty || $0.key.contains(needle) }
            .map { Row(domain: $0.key, record: $0.value) }
            .sorted { ($1.record.lastSeen, $0.domain) < ($0.record.lastSeen, $1.domain) }
    }
}

/// Unique domains each protected app connected to, kept until the user clears them.
///
/// Connections are recorded under the domain the app asked for (system, SNI or DNS name), or else
/// under the reverse DNS name of the address (a hint about its owner, marked by its `.ptr` source).
/// Connections that stay in the local network are recorded too, by address when they have no name.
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

        public init(name: String, source: HostSource?, local: Bool) {
            self.name = name
            self.source = source
            self.local = local
        }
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
    /// the address of a local connection. Nil for a remote connection without a name.
    public static func entry(for flow: Flow, ptr: String?, local: Bool) -> Entry? {
        if let host = flow.host, let source = flow.hostSource, source != .ptr, let name = domain(host) {
            return Entry(name: name, source: source, local: local)
        }
        let reverse = flow.hostSource == .ptr ? flow.host : nil
        if let name = (reverse ?? ptr).flatMap(domain) {
            return Entry(name: name, source: .ptr, local: local)
        }
        return local ? Entry(name: flow.remote.description, source: nil, local: true) : nil
    }

    /// Notes a sighting. Returns whether anything changed.
    /// - Parameters:
    ///   - name: the rule's current name.
    ///   - newConnection: a connection not counted yet (the caller keeps the window).
    ///   - wentAround: this connection goes around the VPN or was dropped.
    @discardableResult
    public mutating func record(
        app: UUID, name: String, entry: Entry, newConnection: Bool, wentAround: Bool, at date: Date
    ) -> Bool {
        var group = apps[app] ?? AppDomains(name: name)
        var changed = apps[app] == nil || group.name != name
        group.name = name
        if var record = group.domains[entry.name] {
            var news = false
            if newConnection {
                record.connections += 1
                news = true
            }
            if let source = entry.source, record.sources.insert(source).inserted { news = true }
            if wentAround, !record.wentAround {
                record.wentAround = true
                news = true
            }
            if entry.local, !record.local {
                record.local = true
                news = true
            }
            if date > record.lastSeen, news || date.timeIntervalSince(record.lastSeen) >= Self.lastSeenStep {
                record.lastSeen = date
                news = true
            }
            if news {
                group.domains[entry.name] = record
                changed = true
            }
        } else {
            group.domains[entry.name] = DomainRecord(
                firstSeen: date, lastSeen: date, connections: 1, sources: entry.source.map { [$0] } ?? [],
                wentAround: wentAround, local: entry.local
            )
            changed = true
        }
        if changed { apps[app] = group }
        return changed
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
        apps = Dictionary(stored.map { ($0.id, AppDomains(name: $0.name, domains: $0.domains)) }, uniquingKeysWith: { first, _ in first })
    }

    /// `{"version": 1, "apps": [{"id", "name", "domains": {"github.com": {...}}}]}`, apps by name.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentVersion, forKey: .version)
        let stored = apps
            .map { StoredApp(id: $0.key, name: $0.value.name, domains: $0.value.domains) }
            .sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
        try container.encode(stored, forKey: .apps)
    }
}
