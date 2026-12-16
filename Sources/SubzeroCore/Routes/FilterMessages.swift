import Foundation

// Messages between the app and the content-filter system extension. They cross XPC as JSON
// (`FilterWire`), so both sides may run different builds: a message that does not read is
// dropped, never trapped on.

/// A fingerprint known for one destination address as seen from one interface (`NetInterface.key`).
public struct FingerprintKey: Codable, Hashable, Sendable {
    public let interface: String
    public let address: IPAddress

    public init(interface: String, address: IPAddress) {
        self.interface = interface
        self.address = address
    }
}

/// App → extension: everything the filter needs to decide on its own. Sent on every change
/// and as the heartbeat.
public struct FilterSnapshot: Codable, Equatable, Sendable {
    /// The format this build writes. Kept for skew checks between the app and the extension.
    public static let currentVersion = 1

    public var version: Int
    /// Protection is active (the monitor is on and not paused). A clean quit sends `false`.
    public var enabled: Bool
    public var action: RouteLeakAction
    /// Pause a flow whose path is still being checked until its fingerprint arrives.
    public var hold: Bool
    /// The protected programs, as in the config.
    public var rules: [AppRule]
    /// The user's process rules (`GuardConfig.routeProcessRules`).
    public var processRules: [ProcessRouteRule]
    /// Current pids of protected programs → their rule: the fast path for matching.
    public var targets: [Int32: UUID]
    public var context: RouteContext
    public var fingerprints: [FingerprintKey: FingerprintState]
    public var interfaces: [NetInterface]
    /// `NetworkKey.id` of the network the snapshot describes.
    public var networkID: String
    /// Grows with every snapshot the app sends, so a stale one can be told apart.
    public var sequence: UInt64

    public init(
        enabled: Bool, action: RouteLeakAction, hold: Bool, rules: [AppRule], targets: [Int32: UUID],
        context: RouteContext, fingerprints: [FingerprintKey: FingerprintState], interfaces: [NetInterface],
        networkID: String, sequence: UInt64, version: Int = FilterSnapshot.currentVersion,
        processRules: [ProcessRouteRule] = []
    ) {
        self.version = version
        self.processRules = processRules
        self.enabled = enabled
        self.action = action
        self.hold = hold
        self.rules = rules
        self.targets = targets
        self.context = context
        self.fingerprints = fingerprints
        self.interfaces = interfaces
        self.networkID = networkID
        self.sequence = sequence
    }

    private enum CodingKeys: String, CodingKey {
        case version, enabled, action, hold, rules, processRules, targets, context, fingerprints, interfaces, networkID, sequence
    }

    // A peer from before versioning sends no version: that is version 1.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        enabled = try c.decode(Bool.self, forKey: .enabled)
        action = try c.decode(RouteLeakAction.self, forKey: .action)
        hold = try c.decode(Bool.self, forKey: .hold)
        rules = try c.decode([AppRule].self, forKey: .rules)
        processRules = ProcessRouteRule.lossyList(in: c, forKey: .processRules)
        targets = try c.decode([Int32: UUID].self, forKey: .targets)
        context = try c.decode(RouteContext.self, forKey: .context)
        fingerprints = try c.decode([FingerprintKey: FingerprintState].self, forKey: .fingerprints)
        interfaces = try c.decode([NetInterface].self, forKey: .interfaces)
        networkID = try c.decode(String.self, forKey: .networkID)
        sequence = try c.decode(UInt64.self, forKey: .sequence)
    }
}

public enum FilterVerdict: String, Codable, Sendable {
    case allow, drop
}

/// Extension → app: a decided flow of a protected program.
public struct FilterFlowEvent: Codable, Equatable, Sendable {
    public let id: UUID
    public let at: Date
    /// The process that opened the flow (may be a child of the protected program).
    public let pid: Int32
    public let rule: UUID
    public let flow: Flow
    /// BSD name of the interface the flow goes out through.
    public let interface: String?
    public let status: RouteStatus
    public let verdict: FilterVerdict
    /// The flow was paused waiting for a fingerprint.
    public let held: Bool
    /// The opening process as the app names it (`ProcessRecord.displayName`); nil from an older extension.
    public let process: String?

    public init(
        id: UUID, at: Date, pid: Int32, rule: UUID, flow: Flow, interface: String?, status: RouteStatus,
        verdict: FilterVerdict, held: Bool, process: String? = nil
    ) {
        self.id = id
        self.at = at
        self.pid = pid
        self.rule = rule
        self.flow = flow
        self.interface = interface
        self.status = status
        self.verdict = verdict
        self.held = held
        self.process = process
    }
}

/// Extension → app: a flow's domain learned after the decision (SNI, a DNS answer).
public struct FilterHostEvent: Codable, Equatable, Sendable {
    public let pid: Int32
    public let remote: IPAddress
    public let remotePort: UInt16
    public let host: String
    public let source: HostSource

    public init(pid: Int32, remote: IPAddress, remotePort: UInt16, host: String, source: HostSource) {
        self.pid = pid
        self.remote = remote
        self.remotePort = remotePort
        self.host = host
        self.source = source
    }
}

/// Extension → app: take a fingerprint of the path to `address` through `interface` (`NetInterface.key`).
public struct ProbeRequest: Codable, Hashable, Sendable {
    public let interface: String
    public let address: IPAddress

    public init(interface: String, address: IPAddress) {
        self.interface = interface
        self.address = address
    }
}

/// App → extension: the fingerprint taken for a `ProbeRequest` (`.failed` when the probe got nothing).
public struct ProbeResult: Codable, Equatable, Sendable {
    public let request: ProbeRequest
    public let state: FingerprintState

    public init(request: ProbeRequest, state: FingerprintState) {
        self.request = request
        self.state = state
    }
}

/// The app's view of its link to the filter extension.
public enum FilterLinkState: Equatable, Sendable {
    /// The system cannot run the extension here.
    case unavailable
    /// The app has not turned the filter on (or turned it off).
    case off
    /// System extensions load only from an app in /Applications.
    case notInApplications
    /// Waiting for the user to allow the extension in System Settings.
    case needsApproval
    /// Waiting for the user to allow the content filter.
    case needsFilterPermission
    /// The filter was turned off or removed outside the app (System Settings → Network → Filters).
    case disabledInSettings
    case starting
    case running
    /// The extension runs but has no snapshot from the app.
    case waitingForApp
    /// Removed, but the system unloads the extension only on the next restart: until then it is
    /// still listed (terminated) in System Settings.
    case removedPendingReboot
    case failed(String)
}

/// The JSON coding of filter messages. Failures come back as nil, never as a trap.
public enum FilterWire {
    public static func encode<Value: Encodable>(_ value: Value) -> Data? {
        try? JSONEncoder().encode(value)
    }

    public static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) -> Value? {
        try? JSONDecoder().decode(type, from: data)
    }
}
