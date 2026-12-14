import Foundation

/// Flows paused until the app answers a probe request. Not thread-safe: the extension uses it
/// on one serial queue. Times are the caller's monotonic clock, in seconds.
public final class HeldFlows<Token: Sendable> {
    private var entries: [(token: Token, request: ProbeRequest, at: TimeInterval)] = []

    public init() {}

    public var count: Int { entries.count }

    public func add(_ token: Token, request: ProbeRequest, at: TimeInterval) {
        entries.append((token, request, at))
    }

    /// Removes and returns the flows waiting for `request`, in the order they arrived.
    public func resolve(_ request: ProbeRequest) -> [Token] {
        take { $0.request == request }
    }

    /// Removes and returns the flows held for `timeout` seconds or longer: nobody answered,
    /// so the path stays undetermined and they go through.
    public func expired(now: TimeInterval, timeout: TimeInterval = 5) -> [Token] {
        take { now - $0.at >= timeout }
    }

    private func take(where matches: ((token: Token, request: ProbeRequest, at: TimeInterval)) -> Bool) -> [Token] {
        var taken: [Token] = []
        var kept: [(token: Token, request: ProbeRequest, at: TimeInterval)] = []
        for entry in entries {
            if matches(entry) { taken.append(entry.token) } else { kept.append(entry) }
        }
        entries = kept
        return taken
    }
}
