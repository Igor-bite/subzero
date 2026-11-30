import Foundation
import Testing
@testable import SubzeroCore

struct GPSScrubberTests {
    @Test func sniffsContainers() {
        #expect(GPSScrubber.container(of: Data(Fix.jpeg(exif: nil, xmp: nil))) == .jpeg)
        #expect(GPSScrubber.container(of: Data(Fix.png(exif: nil, xmp: nil))) == .png)
        #expect(GPSScrubber.container(of: Data(Fix.webp(exif: nil, xmp: nil))) == .webp)
        #expect(GPSScrubber.container(of: Data(Fix.gif(xmp: nil))) == .gif)
        #expect(GPSScrubber.container(of: Data(Fix.tiff())) == .tiff)
        #expect(GPSScrubber.container(of: Data(Fix.tiff(bigEndian: true))) == .tiff)
        #expect(GPSScrubber.container(of: Data(Fix.tiff(magic: 0x4F52))) == .tiff)
        #expect(GPSScrubber.container(of: Data("FUJIFILMCCD-RAW 0201".utf8)) == .raf)
        #expect(GPSScrubber.container(of: Data([0xFF, 0x0A, 0x00, 0x00])) == .jxlCodestream)
        #expect(GPSScrubber.container(of: Data("hello".utf8)) == nil)
    }

    @Test func scrubsJPEGExifAndXMP() throws {
        let src = Data(Fix.jpeg(exif: Fix.tiff(), xmp: Fix.xmp))
        let r = try GPSScrubber.scrub(src)
        #expect(r.findings.filter { $0.kind == .exif }.count == 1)
        #expect(r.findings.filter { $0.kind == .xmp }.count == 5)
        #expect(r.data.count == src.count)
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    @Test func scrubsPNGAndFixesCRC() throws {
        let src = Data(Fix.png(exif: Fix.tiff(), xmp: Fix.xmp))
        let r = try GPSScrubber.scrub(src)
        #expect(r.findings.count == 6)
        #expect(r.data != src)
        let b = [UInt8](r.data)
        var pos = 8
        var chunks = 0
        while pos < b.count {
            let len = Int(try b.u32BE(at: pos))
            let crc = try b.u32BE(at: pos + 8 + len)
            #expect(crc == PNGChunks.crc32(b[(pos + 4)..<(pos + 8 + len)]))
            pos += 12 + len
            chunks += 1
        }
        #expect(chunks == 5)
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    @Test func truncatedPNGIsMalformed() {
        let full = Fix.png(exif: Fix.tiff(), xmp: Fix.xmp)
        #expect(throws: GPSScrubError.self) { try GPSScrubber.scrub(Data(full.dropLast(20))) }
    }

    @Test func scrubsWebPWithAndWithoutExifPrefix() throws {
        for prefix in [true, false] {
            let src = Data(Fix.webp(exif: Fix.tiff(), exifPrefix: prefix, xmp: nil))
            let r = try GPSScrubber.scrub(src)
            #expect(r.findings.filter { $0.kind == .exif }.count == 1)
            #expect(r.data.count == src.count)
            #expect(try GPSScrubber.detect(r.data).isEmpty)
        }
        let withXMP = try GPSScrubber.scrub(Data(Fix.webp(exif: nil, xmp: Fix.xmp)))
        #expect(withXMP.findings.filter { $0.kind == .xmp }.count == 5)
    }

    @Test func scrubsGIFXMP() throws {
        let src = Data(Fix.gif(xmp: Fix.xmp))
        let r = try GPSScrubber.scrub(src)
        #expect(r.findings.count == 5)
        #expect(r.data.count == src.count)
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    @Test func scrubsTIFFBasedRaw() throws {
        let r = try GPSScrubber.scrub(Data(Fix.tiff(bigEndian: true)))
        #expect(r.findings.count == 1)
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    @Test func scrubsRAFPreview() throws {
        let raf = Array("FUJIFILMCCD-RAW 0201".utf8) + Fix.jpeg(exif: Fix.tiff(), xmp: Fix.xmp)
        let r = try GPSScrubber.scrub(Data(raf))
        #expect(r.findings.count == 6)
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    @Test func scrubsEmbeddedPreviewExif() throws {
        let src = Data(Fix.tiff() + Fix.jpeg(exif: Fix.tiff(), xmp: nil))
        let r = try GPSScrubber.scrub(src)
        #expect(r.findings.count == 2)
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    @Test func tiffErrorsPropagate() {
        #expect(throws: GPSScrubError.unsupported) { try GPSScrubber.scrub(Data(Fix.tiff(magic: 43))) }
    }

    @Test func cleanFileIsUnchanged() throws {
        let src = Data(Fix.jpeg(exif: Fix.tiff(gps: false), xmp: nil))
        let r = try GPSScrubber.scrub(src)
        #expect(r.findings.isEmpty)
        #expect(r.data == src)
    }

    @Test func unknownDataIsUnsupported() {
        #expect(throws: GPSScrubError.unsupported) { try GPSScrubber.scrub(Data("hello".utf8)) }
    }

    private static func manyBlocks(_ n: Int) -> [UInt8] {
        let block = Array(Fix.jpeg(exif: Fix.tiff(), xmp: nil).dropFirst(2).dropLast(8))
        var buf: [UInt8] = [0xFF, 0xD8]
        for _ in 0..<n { buf += block }
        return buf
    }

    @Test(.timeLimit(.minutes(1))) func thousandExifBlocksAreWiped() throws {
        var buf = Self.manyBlocks(1000)
        #expect(try EmbeddedExif.wipeAll(&buf).count == 1000)
        #expect(try EmbeddedExif.wipeAll(&buf).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func tooManyExifBlocksIsMalformed() {
        var buf = Self.manyBlocks(20_000)
        #expect(throws: GPSScrubError.self) { try EmbeddedExif.wipeAll(&buf) }
        #expect(throws: GPSScrubError.self) { try GPSScrubber.scrub(Data(buf)) }
    }

    @Test(.timeLimit(.minutes(1))) func bareSignaturesAreRejectedCheaply() throws {
        let sig: [UInt8] = [0xFF, 0xE1, 0xFF, 0xFF, 0x45, 0x78, 0x69, 0x66, 0, 0]
        var buf: [UInt8] = []
        for _ in 0..<1_000_000 { buf += sig }
        #expect(try EmbeddedExif.wipeAll(&buf).isEmpty)
    }

    @Test func failedExifBlockIsLeftUntouched() throws {
        var bad = Fix.tiff()
        try bad.setU32(0x7000, at: 34, .little)   // следующий IFD вне границ: wipe бросает после затирания GPS
        let good = Fix.jpeg(exif: Fix.tiff(), xmp: nil).dropLast(8)
        let badBlock = Fix.jpeg(exif: bad, xmp: nil).dropFirst(2).dropLast(8)
        var buf = Array(good) + Array(badBlock)
        let badRange = good.count..<buf.count
        let badBefore = Array(buf[badRange])
        let offsets = try EmbeddedExif.wipeAll(&buf)
        #expect(offsets.count == 1)
        #expect(Array(buf[badRange]) == badBefore)
        #expect(Array(buf[..<good.count]) != Array(good))
    }
}
