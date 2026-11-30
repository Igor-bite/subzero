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

    /// ImageIO's layout: length bytes split the packet, here inside an element name (`<exif:GPSLon` | `gitude>`).
    @Test func scrubsGIFXMPSplitAcrossSubBlocks() throws {
        let xmp = Array(Fix.xmp.utf8)
        let name = Array("<exif:GPSLongitude>".utf8)
        let at = try #require((0...(xmp.count - name.count)).first { xmp[$0..<($0 + name.count)].elementsEqual(name) })
        let (bytes, lengthBytes) = Fix.gifSubBlocks(xmp: Fix.xmp, cuts: [at + 9])
        let src = Data(bytes)
        let r = try GPSScrubber.scrub(src)
        #expect(r.findings.count == 5)
        #expect(Set(r.findings.map(\.offset)).count == 5)
        #expect(r.data.count == src.count)
        #expect(lengthBytes.allSatisfy { r.data[$0] == src[$0] })
        // Only XMP data bytes change, and only to spaces; the non-GPS properties stay.
        #expect(src.indices.allSatisfy { r.data[$0] == src[$0] || r.data[$0] == 0x20 })
        let text = String(decoding: r.data, as: UTF8.self)
        #expect(text.contains("xmp:CreateDate=\"2024-01-01\"") && text.contains("<dc:title>Title</dc:title>"))
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    /// Spec layout (raw packet + magic trailer) is left to the whole-file sweep. Here a leading 0xFF reads as one
    /// 255-byte "sub-block" holding the whole packet, so reassembling it would parse by accident.
    @Test func gifWalkLeavesTrailerLayoutToRawSweep() throws {
        let packet = Array(("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">"
            + "<rdf:Description xmlns:exif=\"http://ns.adobe.com/exif/1.0/\" exif:GPSLatitude=\"55,45.348N\"/>"
            + "</rdf:RDF></x:xmpmeta>").utf8)
        var bytes = Fix.gif(rawXMP: [0xFF] + packet + [UInt8](repeating: 0x20, count: 255 - packet.count))
        let src = bytes
        #expect(try GIFBlocks.wipeXMP(&bytes).isEmpty)
        #expect(bytes == src)
        #expect(try GPSScrubber.scrub(Data(src)).findings.count == 1)
    }

    @Test func malformedGIFStructureThrows() {
        let full = Fix.gifSubBlocks(xmp: Fix.xmp, cuts: []).bytes
        // No 0x3B trailer; cut inside the XMP sub-blocks; unknown block introducer.
        for bad in [Array(full.dropLast()), Array(full.prefix(full.count / 2)), Array(full.dropLast()) + [0x99]] {
            guard let error = #expect(throws: GPSScrubError.self, performing: { try GPSScrubber.scrub(Data(bad)) }) else { continue }
            if case .malformed = error { continue }
            Issue.record("expected .malformed, got \(error)")
        }
    }

    @Test func scrubsTIFFBasedRaw() throws {
        let r = try GPSScrubber.scrub(Data(Fix.tiff(bigEndian: true)))
        #expect(r.findings.count == 1)
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    /// A container without a parser (here a PSD-like buffer) holding a whole JPEG, as a smart object would.
    @Test func detectsEmbeddedGPSWithoutContainer() throws {
        let head = Array("8BPS".utf8) + [UInt8](repeating: 0, count: 60)
        let withGPS = Data(head + Fix.jpeg(exif: Fix.tiff(), xmp: Fix.xmp) + [0, 0])
        #expect(GPSScrubber.container(of: withGPS) == nil)
        let findings = try GPSScrubber.detectEmbedded(withGPS)
        #expect(findings.count == 6)
        #expect(findings.filter { $0.kind == .exif }.count == 1)
        let clean = Data(head + Fix.jpeg(exif: Fix.tiff(gps: false), xmp: nil) + [0, 0])
        #expect(try GPSScrubber.detectEmbedded(clean).isEmpty)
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
        try bad.setU32(0xFFFF_FF00, at: Fix.latValueField, .little)   // значение GPSLatitude вне границ: wipe бросает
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
