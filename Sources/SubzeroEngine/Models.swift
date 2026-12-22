import Foundation
import SubzeroCore

/// A row in the "programs" list: a protected rule or an app frozen by hand.
public struct ControlledApp: Identifiable, Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case notRunning
        case running
        case frozen
    }

    public let id: UUID
    public let name: String
    public let kind: AppRuleKind
    /// Covered by an enabled protection rule.
    public let isProtected: Bool
    public let state: State
    /// Frozen by the user, independent of the IP.
    public let isManuallyFrozen: Bool
    /// Protected, but the user let it run: during the current block, or despite a connection around the VPN.
    public let isOverridden: Bool
    /// Frozen because a connection went around the VPN (route action "block"), not because of the IP.
    public let isRouteFrozen: Bool
    /// The user let it run despite a connection around the VPN: until the network changes.
    public let isRouteOverridden: Bool

    public init(
        id: UUID, name: String, kind: AppRuleKind, isProtected: Bool, state: State,
        isManuallyFrozen: Bool, isOverridden: Bool, isRouteFrozen: Bool = false, isRouteOverridden: Bool = false
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.isProtected = isProtected
        self.state = state
        self.isManuallyFrozen = isManuallyFrozen
        self.isOverridden = isOverridden
        self.isRouteFrozen = isRouteFrozen
        self.isRouteOverridden = isRouteOverridden
    }
}

/// The last thing enforcement did to apps: froze them, killed them, or released them.
public struct EnforcementHit: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case freeze, shatter, thaw }

    public let id: UUID
    public let names: [String]
    public let kinds: [AppRuleKind]
    public let at: Date
    public let kind: Kind

    public init(id: UUID = UUID(), names: [String], kinds: [AppRuleKind], at: Date, kind: Kind) {
        self.id = id
        self.names = names
        self.kinds = kinds
        self.at = at
        self.kind = kind
    }

    /// The apps were killed.
    public var shatter: Bool { kind == .shatter }
}

/// An app the user froze by hand. Persisted, so it stays frozen across restarts.
public struct ManualFreeze: Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var kind: AppRuleKind

    public init(id: UUID = UUID(), name: String, kind: AppRuleKind) {
        self.id = id
        self.name = name
        self.kind = kind
    }
}

/// Why protected apps were killed.
public enum KillCause: Equatable, Sendable {
    /// A DNS leak whose rule says "kill right away".
    case dnsLeak
    /// No allowed IP came back within the grace period.
    case graceExpired
    /// A connection went around the VPN and the route rule says "kill".
    case routeLeak
}

/// The connection behind a `GuardEvent.routeLeak`: enough to find its row in the domain history later.
public struct LeakedConnection: Codable, Hashable, Sendable {
    /// `AppRule.id` of the app that made it.
    public let rule: UUID
    /// What the domain history calls it as far as was known then: the domain, or the address without one.
    public let name: String
    /// The address, as `IPAddress` prints it.
    public let address: String
    public let port: UInt16

    public init(rule: UUID, name: String, address: String, port: UInt16) {
        self.rule = rule
        self.name = name
        self.address = address
        self.port = port
    }
}

/// Things worth telling the user about. Delivered once per occurrence, on the main actor.
public enum GuardEvent: Equatable, Sendable {
    /// Protected apps were frozen because of the network; sent once per block episode.
    case blocked(BlockReason, apps: [String])
    /// The block is over and frozen apps run again.
    case resumed(ip: IPAddress?, country: String?)
    /// Protected apps were killed.
    case killed(apps: [String], cause: KillCause)
    /// A timed pause ran out; protection is back.
    case pauseEnded
    /// A DNS leak whose action is "warn" (apps keep running). Sent once per resolver.
    case dnsWarning(DNSLeak)
    /// IP check services named different addresses, every one of them allowed (apps keep running).
    /// Sent once per set of addresses.
    case servicesDisagreeAllowed(IPDisagreement)
    /// A connection of a protected app goes around the VPN. Once per app, path and network.
    /// `action` is what was done: "drop" without the filter is reported as "warn".
    case routeLeak(app: String, host: String?, remote: String, action: RouteLeakAction, connection: LeakedConnection)
    /// A protected app uses a path that is neither the reference nor labelled. Once per app, path and network.
    /// `key` is the path in `GuardEngine.knownPaths`.
    case routeUnknownPath(app: String, path: String, key: PathKey)
    /// A VPN/proxy client with its own TUN decides paths inside itself. Once per network.
    case proxyClient(name: String)
}

/// A row in the "Safari" list: a site protected or frozen by hand, with its tabs.
public struct ControlledSite: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let domains: [String]
    /// Protection is on for the site.
    public let isProtected: Bool
    /// Frozen by the user, independent of the IP.
    public let isManuallyFrozen: Bool
    /// Protected, but the user let it run during the current block.
    public let isOverridden: Bool
    /// What Subzero currently orders Safari to do with the site.
    public let mode: SafariMode
    /// Tabs per the extension's latest fresh report; 0 while it is silent.
    public let openTabs: Int
    public let frozenTabs: Int
    /// Safari lets the extension see the site; `nil` while the extension is silent.
    public let hasAccess: Bool?

    public init(
        id: String, name: String, domains: [String], isProtected: Bool, isManuallyFrozen: Bool,
        isOverridden: Bool, mode: SafariMode, openTabs: Int, frozenTabs: Int, hasAccess: Bool?
    ) {
        self.id = id
        self.name = name
        self.domains = domains
        self.isProtected = isProtected
        self.isManuallyFrozen = isManuallyFrozen
        self.isOverridden = isOverridden
        self.mode = mode
        self.openTabs = openTabs
        self.frozenTabs = frozenTabs
        self.hasAccess = hasAccess
    }

    public var tabCount: Int { openTabs + frozenTabs }

    /// Same states as apps: no tabs, live tabs, frozen tabs.
    public var state: ControlledApp.State {
        if tabCount == 0 { return .notRunning }
        if mode == .freeze || openTabs == 0 { return .frozen }
        return .running
    }

    /// Name for lists that mix apps and sites.
    public var label: String { "\(name) в Safari" }
}

/// Whether the Safari extension talks to Subzero.
public enum SafariLink: Equatable, Sendable {
    /// No report ever: the extension is off or Safari has not run with it.
    case silent
    /// Reports arrive.
    case connected(SafariReport)
    /// Reports stopped: Safari is closed or the extension was turned off.
    case lost(since: Date)
}
