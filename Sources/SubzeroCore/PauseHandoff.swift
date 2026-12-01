import Foundation

/// A protection pause carried across the restart that installs an update.
/// Written right before the old version quits, read once by the new one.
public struct PauseHandoff: Codable, Equatable, Sendable {
    /// End of the pause; `.distantFuture` for a pause without an end.
    public var until: Date
    public var writtenAt: Date

    /// A handoff older than this is ignored: the restart it was meant for did not happen.
    public static let maxAge: TimeInterval = 120

    public init(until: Date, writtenAt: Date) {
        self.until = until
        self.writtenAt = writtenAt
    }

    /// The pause end to restore, or `nil` when the handoff is stale, from the future, or the pause is over.
    public func restorableUntil(now: Date) -> Date? {
        let age = now.timeIntervalSince(writtenAt)
        guard age >= 0, age <= Self.maxAge, until > now else { return nil }
        return until
    }
}
