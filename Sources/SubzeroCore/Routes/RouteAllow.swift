import Foundation

/// A user-defined destination that is allowed to bypass the tunnel.
public struct RouteAllowEntry: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case domainSuffix
        case domain
        case network
    }

    public let kind: Kind
    public let value: String

    public init(kind: Kind, value: String) {
        self.kind = kind
        self.value = value
    }

    /// Parses `*.example.com`, `example.com` or a CIDR/IP. Returns nil for junk.
    public init?(parsing text: String) {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !input.isEmpty else { return nil }

        if let network = IPNetwork(input) {
            self.init(kind: .network, value: network.description)
            return
        }
        if input.hasPrefix("*.") {
            guard let name = Self.normalizedDomain(String(input.dropFirst(2))) else { return nil }
            self.init(kind: .domainSuffix, value: name)
            return
        }
        guard let name = Self.normalizedDomain(input) else { return nil }
        self.init(kind: .domain, value: name)
    }

    /// Domain entries ignore PTR names: a reverse lookup is not proof of the
    /// destination. Network entries match by address alone.
    public func matches(host: String?, hostSource: HostSource?, ip: IPAddress) -> Bool {
        switch kind {
        case .network:
            return IPNetwork(value)?.contains(ip) ?? false
        case .domain, .domainSuffix:
            guard hostSource != .ptr, let host, let name = Self.normalizedDomain(host) else {
                return false
            }
            return kind == .domain ? name == value : (name == value || name.hasSuffix("." + value))
        }
    }

    private static func normalizedDomain(_ raw: String) -> String? {
        var name = raw.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty else { return nil }
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-_.")
        guard name.allSatisfy({ allowed.contains($0) }) else { return nil }
        guard !name.split(separator: ".", omittingEmptySubsequences: false).contains(where: \.isEmpty) else {
            return nil
        }
        return name
    }
}

/// A destination allowed to bypass the tunnel for one process of an app only (`glab: gitlab.com`).
/// Any other process of the app going there is judged as usual.
public struct ProcessRouteAllowEntry: Codable, Hashable, Sendable {
    /// The process's shown name (`ProcessRecord.displayName`), compared exactly.
    public let process: String
    public let entry: RouteAllowEntry

    public init(process: String, entry: RouteAllowEntry) {
        self.process = process
        self.entry = entry
    }

    public func applies(to process: String?) -> Bool {
        process == self.process
    }
}
