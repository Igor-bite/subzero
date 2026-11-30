import Darwin
import Foundation

public enum PhotoReadError: Error, Equatable, Sendable {
    /// Larger than `PhotoFiles.maxReadSize`.
    case tooLarge
}

/// Reading photos, naming and atomic writing of GPS-free copies. Originals are never touched or overwritten.
public enum PhotoFiles {
    public static let suffix = " (без GPS)"
    /// 1 GiB. A file is held in memory several times over (the data, the scrubber's working copy, the copy written
    /// out, ImageIO's buffers), up to four files at a time, so larger ones are not read at all.
    public static let maxReadSize = 1 << 30

    /// The whole file, after checking its size: over `maxReadSize` throws `PhotoReadError.tooLarge` without reading.
    public static func read(_ url: URL) throws -> Data {
        var url = url
        url.removeAllCachedResourceValues()   // the size seen at check time may be stale by save time
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .totalFileAllocatedSizeKey])
        if let size = values.fileSize ?? values.totalFileAllocatedSize, size > maxReadSize {
            throw PhotoReadError.tooLarge
        }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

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

    /// `Name (без GPS)` beside the folder. A volume root (an SD card at `/Volumes/CARD`) has no writable parent,
    /// so there the mirror goes inside it: `/Volumes/CARD/CARD (без GPS)`. `PhotoBatch.items` skips such mirrors
    /// when the volume root is added again.
    public static func mirrorURL(forFolder url: URL) -> URL {
        mirrorURL(forFolder: url, isVolume: isVolume(url))
    }

    static func mirrorURL(forFolder url: URL, isVolume: Bool) -> URL {
        let parent = isVolume ? url : url.deletingLastPathComponent()
        return uniqueURL(parent.appendingPathComponent(url.lastPathComponent + suffix, isDirectory: true))
    }

    static func isVolume(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isVolumeKey]))?.isVolume == true
    }

    /// `Name (без GPS)` or `Name (без GPS) 2`, `3`…: a name `mirrorURL` gives.
    static func isMirrorName(_ name: String) -> Bool {
        guard let range = name.range(of: suffix, options: .backwards) else { return false }
        let number = name[range.upperBound...].dropFirst()
        return range.upperBound == name.endIndex
            || name[range.upperBound] == " " && !number.isEmpty && number.allSatisfy { ("0"..."9").contains($0) }
    }

    /// Writes `data` to a temp file beside `destination`, flushes it to disk (`fsync`), then moves it into place
    /// with `RENAME_EXCL`, so an existing file is never replaced and a crash leaves either the whole copy or none.
    /// The temp file is removed on any failure. Where exclusive rename is unsupported (FAT/exFAT, some SMB),
    /// the copy is written in place with `O_EXCL`: a crash mid-write can leave it partial there.
    public static func write(_ data: Data, to destination: URL, datesFrom source: URL) throws {
        try write(data, to: destination, datesFrom: source) { renamex_np($0, $1, UInt32(RENAME_EXCL)) }
    }

    /// Same as the public `write`; the exclusive rename is injectable for tests.
    static func write(_ data: Data, to destination: URL, datesFrom source: URL,
                      rename: (String, String) -> Int32) throws {
        let fm = FileManager.default
        let dir = destination.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // Short name: the original (possibly long Cyrillic) name must not push the temp past NAME_MAX.
        let tmp = dir.appendingPathComponent(".subzero-\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tmp) }
        try data.write(to: tmp)
        do {
            let handle = try FileHandle(forWritingTo: tmp)
            defer { try? handle.close() }
            try handle.synchronize()   // fsync, closed before the rename
        }
        if rename(tmp.path, destination.path) != 0 {
            let code = errno
            // FAT/exFAT and some SMB mounts have no exclusive rename. There, create the destination with
            // O_EXCL (still never overwrites) instead of an atomic rename.
            guard code == ENOTSUP || code == EINVAL else {
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            try createExclusively(data, at: destination.path)
        }
        // Dates are best-effort: the copy is already in place and valid, so a failure here is ignored.
        if let attrs = try? fm.attributesOfItem(atPath: source.path) {
            var dates: [FileAttributeKey: Any] = [:]
            if let created = attrs[.creationDate] { dates[.creationDate] = created }
            if let modified = attrs[.modificationDate] { dates[.modificationDate] = modified }
            if !dates.isEmpty { try? fm.setAttributes(dates, ofItemAtPath: destination.path) }
        }
    }

    private static func createExclusively(_ data: Data, at path: String) throws {
        let fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var failure: Int32 = 0
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    return
                }
                offset += n
            }
        }
        if failure == 0, fsync(fd) != 0 { failure = errno }
        if close(fd) != 0, failure == 0 { failure = errno }
        if failure != 0 {
            unlink(path)
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
    }
}
