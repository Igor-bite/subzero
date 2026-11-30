import Darwin
import Foundation

/// Naming and atomic writing of GPS-free copies. Originals are never touched or overwritten.
public enum PhotoFiles {
    public static let suffix = " (без GPS)"

    /// `url` itself when free, otherwise `name 2.ext`, `name 3.ext`… (folders: `Name 2`).
    /// Collisions are checked with `fileExists(atPath:)`, which is Unicode-normalization aware.
    public static func uniqueURL(_ url: URL) -> URL {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return url }
        let dir = url.deletingLastPathComponent()
        let ext = isDir.boolValue ? "" : url.pathExtension
        let base = isDir.boolValue ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        var n = 2
        while true {
            let name = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            let candidate = dir.appendingPathComponent(name, isDirectory: isDir.boolValue)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }

    public static func copyURL(forFile url: URL) -> URL {
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent + suffix
        let name = ext.isEmpty ? base : "\(base).\(ext)"
        return uniqueURL(url.deletingLastPathComponent().appendingPathComponent(name))
    }

    public static func mirrorURL(forFolder url: URL) -> URL {
        uniqueURL(url.deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + suffix, isDirectory: true))
    }

    /// Writes `data` to a temp file beside `destination`, then moves it into place with `RENAME_EXCL`,
    /// so an existing file is never replaced. The temp file is removed on any failure.
    public static func write(_ data: Data, to destination: URL, datesFrom source: URL) throws {
        let fm = FileManager.default
        let dir = destination.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(destination.lastPathComponent).subzero-\(UUID().uuidString)")
        do {
            try data.write(to: tmp)
            if renamex_np(tmp.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
                let code = errno
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
        // Dates are best-effort: the copy is already in place and valid, so a failure here is ignored.
        if let attrs = try? fm.attributesOfItem(atPath: source.path) {
            var dates: [FileAttributeKey: Any] = [:]
            if let created = attrs[.creationDate] { dates[.creationDate] = created }
            if let modified = attrs[.modificationDate] { dates[.modificationDate] = modified }
            if !dates.isEmpty { try? fm.setAttributes(dates, ofItemAtPath: destination.path) }
        }
    }
}
