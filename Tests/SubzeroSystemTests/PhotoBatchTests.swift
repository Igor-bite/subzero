import Foundation
import Testing
@testable import SubzeroSystem

private func makeTemp() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("subzero-photos-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func touch(_ url: URL, _ bytes: String = "x") throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(bytes.utf8).write(to: url)
}

@Suite struct PhotoBatchTests {
    @Test func itemsRecurseWithRelativeDirectories() throws {
        let root = try makeTemp()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Отпуск")
        try touch(folder.appendingPathComponent("a.jpg"))
        try touch(folder.appendingPathComponent("день 1/b.heic"))

        let items = PhotoBatch.items(from: [folder])
        #expect(items.map(\.relativeDirectory) == ["", "день 1"])
        #expect(items.allSatisfy { $0.folder?.lastPathComponent == "Отпуск" })
        #expect(items.map { $0.source.lastPathComponent } == ["a.jpg", "b.heic"])
    }

    @Test func itemsDedupeFileInsideSelectedFolder() throws {
        let root = try makeTemp()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Отпуск")
        let file = folder.appendingPathComponent("a.jpg")
        try touch(file)
        try touch(folder.appendingPathComponent("sub/c.jpg"))

        let items = PhotoBatch.items(from: [folder, file, folder.appendingPathComponent("sub")])
        #expect(items.count == 2)
        #expect(items.allSatisfy { $0.folder != nil })
    }

    @Test func itemsSkipHiddenAndPackages() throws {
        let root = try makeTemp()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("F")
        try touch(folder.appendingPathComponent("a.jpg"))
        try touch(folder.appendingPathComponent(".DS_Store"))
        try touch(folder.appendingPathComponent("x.photoslibrary/originals/c.jpg"))

        let items = PhotoBatch.items(from: [folder])
        #expect(items.map { $0.source.lastPathComponent } == ["a.jpg"])
    }

    @Test func looseFilesAndSymlinks() throws {
        let root = try makeTemp()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appendingPathComponent("outside.jpg")
        try touch(outside)
        let folder = root.appendingPathComponent("F")
        try touch(folder.appendingPathComponent("a.jpg"))
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("link.jpg"), withDestinationURL: outside)

        let items = PhotoBatch.items(from: [folder, outside])
        #expect(items.count == 2)
        let loose = items.first { $0.folder == nil }
        #expect(loose?.relativeDirectory == "")
        #expect(items.contains { $0.folder != nil && $0.source.lastPathComponent == "a.jpg" })
    }

    @Test func destinationMirrorsOrNamesCopy() throws {
        let root = try makeTemp()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("F")
        try touch(folder.appendingPathComponent("d/a.jpg"))
        let item = try #require(PhotoBatch.items(from: [folder]).first)
        let mirror = root.appendingPathComponent("F (без GPS)")
        #expect(PhotoBatch.destination(for: item, mirrorRoot: mirror)
            == mirror.appendingPathComponent("d").appendingPathComponent("a.jpg"))

        let loose = PhotoItem(source: root.appendingPathComponent("p.jpg"), folder: nil, relativeDirectory: "")
        #expect(PhotoBatch.destination(for: loose, mirrorRoot: nil).lastPathComponent == "p (без GPS).jpg")
    }

    @Test func copyURLAvoidsCollisions() throws {
        let root = try makeTemp()
        defer { try? FileManager.default.removeItem(at: root) }
        try touch(root.appendingPathComponent("IMG 1.jpg"))
        let src = root.appendingPathComponent("IMG 1.jpg")
        #expect(PhotoFiles.copyURL(forFile: src).lastPathComponent == "IMG 1 (без GPS).jpg")
        try touch(root.appendingPathComponent("IMG 1 (без GPS).jpg"))
        #expect(PhotoFiles.copyURL(forFile: src).lastPathComponent == "IMG 1 (без GPS) 2.jpg")
    }

    @Test func mirrorURLAvoidsCollisions() throws {
        let root = try makeTemp()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Отпуск")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Отпуск (без GPS)"), withIntermediateDirectories: true)
        #expect(PhotoFiles.mirrorURL(forFolder: folder).lastPathComponent == "Отпуск (без GPS) 2")
    }

    /// A volume root (an SD card at `/Volumes/CARD`) has no writable parent: the mirror goes inside it.
    @Test func mirrorOfVolumeRootGoesInside() throws {
        let root = try makeTemp()
        defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("CARD")
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        let mirror = PhotoFiles.mirrorURL(forFolder: card, isVolume: true)
        #expect(mirror.path == card.appendingPathComponent("CARD (без GPS)").path)
        try FileManager.default.createDirectory(at: mirror, withIntermediateDirectories: true)
        #expect(PhotoFiles.mirrorURL(forFolder: card, isVolume: true).lastPathComponent == "CARD (без GPS) 2")
        #expect(PhotoFiles.mirrorURL(forFolder: card, isVolume: false).path == root.appendingPathComponent("CARD (без GPS)").path)
    }

    /// Adding the volume root again does not take in the mirrors made inside it. Elsewhere a folder named like
    /// a mirror is an ordinary folder.
    @Test func itemsSkipMirrorsInsideVolumeRoot() throws {
        let root = try makeTemp()
        defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("CARD")
        try touch(card.appendingPathComponent("DCIM/a.jpg"))
        try touch(card.appendingPathComponent("CARD (без GPS)/DCIM/a.jpg"))
        try touch(card.appendingPathComponent("CARD (без GPS) 2/DCIM/a.jpg"))
        try touch(card.appendingPathComponent("DCIM/Old (без GPS)/b.jpg"))

        let onCard = PhotoBatch.items(from: [card], isVolume: { $0.lastPathComponent == "CARD" })
        #expect(onCard.map(\.relativeDirectory) == ["DCIM", "DCIM/Old (без GPS)"])
        let plain = PhotoBatch.items(from: [card], isVolume: { _ in false })
        #expect(plain.count == 4)

        for name in ["CARD (без GPS)", "CARD (без GPS) 2", "CARD (без GPS) 12"] { #expect(PhotoFiles.isMirrorName(name)) }
        for name in ["CARD", "CARD (без GPS) x", "CARD (без GPS)2", "CARD (без GPS) "] { #expect(!PhotoFiles.isMirrorName(name)) }
    }

    @Test func writeKeepsDatesAndRefusesOverwrite() throws {
        let root = try makeTemp()
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("src.jpg")
        try touch(src)
        let old = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.creationDate: old, .modificationDate: old], ofItemAtPath: src.path)

        let dest = root.appendingPathComponent("new/sub/out.jpg")
        try PhotoFiles.write(Data("one".utf8), to: dest, datesFrom: src)
        let attrs = try FileManager.default.attributesOfItem(atPath: dest.path)
        #expect(attrs[.modificationDate] as? Date == old)
        #expect(attrs[.creationDate] as? Date == old)

        #expect(throws: (any Error).self) {
            try PhotoFiles.write(Data("two".utf8), to: dest, datesFrom: src)
        }
        #expect(try Data(contentsOf: dest) == Data("one".utf8))
        let left = try FileManager.default.contentsOfDirectory(atPath: dest.deletingLastPathComponent().path)
        #expect(left == ["out.jpg"])
    }

    @Test func writeFailsInReadOnlyFolder() throws {
        let root = try makeTemp()
        let dir = root.appendingPathComponent("ro")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let src = root.appendingPathComponent("src.jpg")
        try touch(src)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: root)
        }
        #expect(throws: (any Error).self) {
            try PhotoFiles.write(Data("x".utf8), to: dir.appendingPathComponent("o.jpg"), datesFrom: src)
        }
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(left.isEmpty)
    }

    @Test func writeFallsBackWhenExclusiveRenameUnsupported() throws {
        let root = try makeTemp()
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("src.jpg")
        try touch(src)
        let unsupported: (String, String) -> Int32 = { _, _ in errno = ENOTSUP; return -1 }

        let dest = root.appendingPathComponent("out/o.jpg")
        try PhotoFiles.write(Data("bytes".utf8), to: dest, datesFrom: src, rename: unsupported)
        #expect(try Data(contentsOf: dest) == Data("bytes".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dest.deletingLastPathComponent().path) == ["o.jpg"])

        var code: POSIXErrorCode?
        do { try PhotoFiles.write(Data("other".utf8), to: dest, datesFrom: src, rename: unsupported) }
        catch let e as POSIXError { code = e.code }
        #expect(code == .EEXIST)
        #expect(try Data(contentsOf: dest) == Data("bytes".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dest.deletingLastPathComponent().path) == ["o.jpg"])
    }

    /// Files over `PhotoFiles.maxReadSize` are refused before any byte is read (a sparse file: no disk used).
    @Test func readRefusesFilesOverLimit() throws {
        let root = try makeTemp()
        defer { try? FileManager.default.removeItem(at: root) }
        let small = root.appendingPathComponent("small.jpg")
        try touch(small, "abc")
        #expect(try PhotoFiles.read(small) == Data("abc".utf8))

        let big = root.appendingPathComponent("big.tif")
        #expect(FileManager.default.createFile(atPath: big.path, contents: nil))
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(PhotoFiles.maxReadSize) + 1)
        try handle.close()
        #expect(throws: PhotoReadError.tooLarge) { try PhotoFiles.read(big) }
    }

    @Test func videoDetection() {
        #expect(PhotoBatch.isVideo(URL(fileURLWithPath: "/x/a.MOV")))
        #expect(PhotoBatch.isVideo(URL(fileURLWithPath: "/x/b.mp4")))
        #expect(!PhotoBatch.isVideo(URL(fileURLWithPath: "/x/c.jpg")))
    }
}
