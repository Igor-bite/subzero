import Foundation
import SubzeroCore

/// Keeps the user's path labels as one JSON file next to the config.
public final class PathLabelStore: Sendable {
    public let url: URL

    public init(url: URL = PathLabelStore.defaultURL) {
        self.url = url
    }

    public static var defaultURL: URL {
        ConfigStore.defaultURL.deletingLastPathComponent().appendingPathComponent("path-labels.json")
    }

    /// The saved book; a missing or unreadable file is an empty one.
    public func load() -> PathLabelBook {
        guard let data = try? Data(contentsOf: url) else { return PathLabelBook() }
        return (try? JSONDecoder().decode(PathLabelBook.self, from: data)) ?? PathLabelBook()
    }

    public func save(_ book: PathLabelBook) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(book).write(to: url, options: .atomic)
    }
}
