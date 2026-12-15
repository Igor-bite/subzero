import Foundation
import SubzeroCore

/// Keeps the domain history as one JSON file next to the config. Nothing is ever dropped from it
/// automatically: a file of a newer Subzero or one that cannot be read is left alone (the caller
/// must not write it), an undecodable one is moved aside to `domain-history.corrupt-<seconds>.json`.
public final class DomainHistoryStore: Sendable {
    public let url: URL

    public init(url: URL = DomainHistoryStore.defaultURL) {
        self.url = url
    }

    public static var defaultURL: URL {
        ConfigStore.defaultURL.deletingLastPathComponent().appendingPathComponent("domain-history.json")
    }

    /// The saved history, and whether this run may write the file. Empty only when there is no file;
    /// a file this run cannot read or does not understand is never treated as empty.
    public func load() -> DomainHistoryLoad {
        load(now: Date())
    }

    /// - Parameter now: stamps the name an undecodable file is moved aside to.
    public func load(now: Date) -> DomainHistoryLoad {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return DomainHistoryLoad(status: .missing)
        } catch {
            return DomainHistoryLoad(status: .unreadable)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        if let header = try? decoder.decode(Header.self, from: data), header.version > DomainHistory.currentVersion {
            return DomainHistoryLoad(status: .newer)
        }
        if let history = try? decoder.decode(DomainHistory.self, from: data) {
            return DomainHistoryLoad(history: history, status: .loaded)
        }
        guard let name = moveAside(now: now) else { return DomainHistoryLoad(status: .corruptKept) }
        return DomainHistoryLoad(status: .movedAside(name))
    }

    public func save(_ history: DomainHistory) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(history).write(to: url, options: .atomic)
    }

    private struct Header: Decodable {
        let version: Int
    }

    /// Moves the file to `domain-history.corrupt-<seconds>[-n].json`; the new name, nil when it stayed.
    private func moveAside(now: Date) -> String? {
        let dir = url.deletingLastPathComponent()
        let stem = "\(url.deletingPathExtension().lastPathComponent).corrupt-\(Int(now.timeIntervalSince1970))"
        var target = dir.appendingPathComponent(stem + ".json")
        var attempt = 1
        while FileManager.default.fileExists(atPath: target.path) {
            attempt += 1
            target = dir.appendingPathComponent("\(stem)-\(attempt).json")
        }
        do {
            try FileManager.default.moveItem(at: url, to: target)
            return target.lastPathComponent
        } catch {
            return nil
        }
    }
}
