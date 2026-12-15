import Foundation
import SubzeroCore

/// Keeps the domain history as one JSON file next to the config. Nothing is ever dropped from it
/// automatically: an unreadable file (torn, or from a newer Subzero) is moved aside to
/// `domain-history.corrupt-<seconds>.json` rather than overwritten by the next save.
public final class DomainHistoryStore: Sendable {
    public let url: URL

    public init(url: URL = DomainHistoryStore.defaultURL) {
        self.url = url
    }

    public static var defaultURL: URL {
        ConfigStore.defaultURL.deletingLastPathComponent().appendingPathComponent("domain-history.json")
    }

    /// The saved history; empty when the file is missing or unreadable.
    public func load() -> DomainHistory {
        load(now: Date())
    }

    /// - Parameter now: stamps the name an unreadable file is moved aside to.
    public func load(now: Date) -> DomainHistory {
        guard let data = try? Data(contentsOf: url) else { return DomainHistory() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        if let history = try? decoder.decode(DomainHistory.self, from: data) { return history }
        moveAside(now: now)
        return DomainHistory()
    }

    public func save(_ history: DomainHistory) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(history).write(to: url, options: .atomic)
    }

    private func moveAside(now: Date) {
        let dir = url.deletingLastPathComponent()
        let stem = "\(url.deletingPathExtension().lastPathComponent).corrupt-\(Int(now.timeIntervalSince1970))"
        var target = dir.appendingPathComponent(stem + ".json")
        var attempt = 1
        while FileManager.default.fileExists(atPath: target.path) {
            attempt += 1
            target = dir.appendingPathComponent("\(stem)-\(attempt).json")
        }
        try? FileManager.default.moveItem(at: url, to: target)
    }
}
