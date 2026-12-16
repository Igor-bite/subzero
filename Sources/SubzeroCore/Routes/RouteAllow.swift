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

    /// Matches a name as the domain history keeps it: a domain, or the address of a local connection.
    public func matches(name: String) -> Bool {
        if let ip = IPAddress(name) { return kind == .network && (IPNetwork(value)?.contains(ip) ?? false) }
        // A network entry knows no names; the address given here is never looked at.
        guard kind != .network else { return false }
        return matches(host: name, hostSource: .system, ip: IPAddress("0.0.0.0")!)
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

/// The user's own rule for one process of a protected program and one destination
/// (`glab` → `gitlab.com`): what to do when such a connection goes around the VPN, in place of
/// the common `routeLeakAction`. `.off` lets it through like an allow-list entry. Any other process
/// going there, or this process going elsewhere, is judged by the common setting.
public struct ProcessRouteRule: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    /// The process's shown name (`ProcessRecord.displayName`), compared exactly.
    public var process: String
    public var destination: RouteAllowEntry
    public var action: RouteLeakAction

    public init(id: UUID = UUID(), process: String, destination: RouteAllowEntry, action: RouteLeakAction) {
        self.id = id
        self.process = process
        self.destination = destination
        self.action = action
    }

    public func matches(process: String?, flow: Flow) -> Bool {
        guard let process, process == self.process else { return false }
        return destination.matches(host: flow.host, hostSource: flow.hostSource, ip: flow.remote)
    }

    /// Same process and destination: one rule per pair.
    public func samePair(_ other: ProcessRouteRule) -> Bool {
        process == other.process && destination == other.destination
    }
}

/// How the process rules change one connection's judgement.
public struct ProcessRuleEffect: Equatable, Sendable {
    /// The app's allow-list, plus the rule's destination when the rule lets it through.
    public let allowed: [RouteAllowEntry]
    /// What to do if it goes around the VPN.
    public let action: RouteLeakAction
    public let rule: ProcessRouteRule?

    /// The first rule for `process` and `flow` wins; without one, the app's list and the common action.
    public init(rules: [ProcessRouteRule], process: String?, flow: Flow, appAllowed: [RouteAllowEntry], action: RouteLeakAction) {
        let rule = rules.first { $0.matches(process: process, flow: flow) }
        self.rule = rule
        if let rule, rule.action == .off {
            allowed = appAllowed + [rule.destination]
        } else {
            allowed = appAllowed
        }
        self.action = rule?.action ?? action
    }
}
