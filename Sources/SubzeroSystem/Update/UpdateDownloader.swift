import Foundation
import SubzeroCore

/// Downloads an update archive.
public protocol UpdateDownloading: Sendable {
    /// Saves `asset` as `directory/<asset.name>` and returns that file. `progress` gets 0…1.
    func download(_ asset: GitHubRelease.Asset, into directory: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL
}

public enum UpdateDownloadError: Error, Equatable, Sendable {
    /// The server sent a different number of bytes than the release declares.
    case sizeMismatch(expected: Int, received: Int)
    case http(Int)
}

/// Streams the archive to disk, never accepting more bytes than the release declares.
/// Sends only `userAgent` about the client (no system User-Agent with OS versions, no locale).
public struct UpdateDownloader: UpdateDownloading {
    private let userAgent: String
    private let session: URLSession

    public init(userAgent: String, session: URLSession = .shared) {
        self.userAgent = userAgent
        self.session = session
    }

    public func download(
        _ asset: GitHubRelease.Asset,
        into directory: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let file = directory.appendingPathComponent(asset.name)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try? fm.removeItem(at: file)
        guard fm.createFile(atPath: file.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }

        var finished = false
        defer { if !finished { try? fm.removeItem(at: file) } }

        var request = URLRequest(url: asset.downloadURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        let (bytes, response) = try await session.bytes(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw UpdateDownloadError.http(http.statusCode)
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }

        let expected = max(asset.size, 1)
        var received = 0
        var buffer = Data()
        buffer.reserveCapacity(1 << 16)
        var lastReported = -1.0
        for try await byte in bytes {
            received += 1
            guard received <= asset.size else {
                throw UpdateDownloadError.sizeMismatch(expected: asset.size, received: received)
            }
            buffer.append(byte)
            if buffer.count == 1 << 16 {
                try handle.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
                let fraction = Double(received) / Double(expected)
                if fraction - lastReported >= 0.01 {
                    lastReported = fraction
                    progress(fraction)
                }
            }
        }
        try handle.write(contentsOf: buffer)
        guard received == asset.size else {
            throw UpdateDownloadError.sizeMismatch(expected: asset.size, received: received)
        }
        progress(1)
        finished = true
        return file
    }
}

/// Where downloads and unpacked updates live between steps.
public enum UpdateFiles {
    /// `~/Library/Caches/com.klyuzhevigor.subzero/Updates`.
    public static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.klyuzhevigor.subzero", isDirectory: true)
            .appendingPathComponent("Updates", isDirectory: true)
    }

    /// Removes leftovers of earlier updates. Called on every start.
    public static func removeStale() {
        try? FileManager.default.removeItem(at: directory)
    }
}
