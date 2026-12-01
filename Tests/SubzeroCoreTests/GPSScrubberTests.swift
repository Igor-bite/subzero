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

    /// Сломанный пакет с GPS-именем в под-блоках: одна находка `.unparsed` на начале пакета в файле.
    @Test func brokenGIFXMPIsUnparsed() throws {
        let xml = "<x:xmpmeta><d exif:GPSLatitude=\"1></x:xmpmeta>"
        let (bytes, lengths) = Fix.gifSubBlocks(xmp: xml, cuts: [20])
        let r = try GPSScrubber.scrub(Data(bytes))
        #expect(r.findings == [GPSFinding(kind: .unparsed, offset: lengths[0] + 1)])
        #expect(r.data == Data(bytes))
    }

    @Test func malformedGIFStructureThrows() {
        let full = Fix.gifSubBlocks(xmp: Fix.xmp, cuts: []).bytes
        // Cut inside the XMP sub-blocks; unknown block introducer.
        for bad in [Array(full.prefix(full.count / 2)), Array(full.dropLast()) + [0x99]] {
            guard let error = #expect(throws: GPSScrubError.self, performing: { try GPSScrubber.scrub(Data(bad)) }) else { continue }
            if case .malformed = error { continue }
            Issue.record("expected .malformed, got \(error)")
        }
    }

    /// The file ends exactly where the next block introducer would be, without the 0x3B trailer: that is the end
    /// of the file, as for other readers, not damage.
    @Test func gifWithoutTrailerEndsAtBlockBoundary() throws {
        let src = Data(Fix.gifSubBlocks(xmp: Fix.xmp, cuts: []).bytes.dropLast())
        let r = try GPSScrubber.scrub(src)
        #expect(r.findings.count == 5)
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    /// Chunks are walked up to IEND; what follows is not a chunk (here it would read as a chunk longer than the file),
    /// but the whole-file sweep still finds and wipes GPS there.
    @Test func pngStopsAtIENDAndSweepsTheRest() throws {
        let png = Fix.png(exif: nil, xmp: nil)
        let tail = Array("<x:xmpmeta><d exif:GPSLatitude=\"55,45.348N\"/></x:xmpmeta>".utf8)
        #expect(try GPSScrubber.scrub(Data(png + [1, 2, 3])).findings.isEmpty)
        let src = Data(png + tail)
        let r = try GPSScrubber.scrub(src)
        #expect(r.findings == [GPSFinding(kind: .xmp, offset: png.count + 14)])
        #expect(r.data.prefix(png.count) == Data(png))
        #expect(try GPSScrubber.detect(r.data).isEmpty)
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

    /// Блок, который не разбирается, чистильщик не трогает, но и не пропускает: он попадает в находки как
    /// `.unparsed`, так что файл с ним никогда не считается чистым, даже после `scrub`.
    @Test func failedExifBlockIsLeftUntouched() throws {
        var bad = Fix.tiff()
        try bad.setU32(0xFFFF_FF00, at: Fix.latValueField, .little)   // значение GPSLatitude вне границ: wipe бросает
        let good = Fix.jpeg(exif: Fix.tiff(), xmp: nil).dropLast(8)
        let badBlock = Fix.jpeg(exif: bad, xmp: nil).dropFirst(2).dropLast(8)
        let src = Array(good) + Array(badBlock)
        var buf = src
        let badRange = good.count..<buf.count
        let unparsed = GPSFinding(kind: .unparsed, offset: good.count + 10)
        let findings = try EmbeddedExif.wipeAll(&buf)
        #expect(findings == [GPSFinding(kind: .exif, offset: 12 + 38), unparsed])
        #expect(Array(buf[badRange]) == Array(src[badRange]))
        #expect(Array(buf[..<good.count]) != Array(good))

        #expect(try GPSScrubber.detect(Data(src)) == findings)
        let r = try GPSScrubber.scrub(Data(src))
        #expect(r.findings == findings)
        #expect(try GPSScrubber.detect(r.data) == [unparsed])
    }

    /// Блок не разбирается из-за SubIFDs, но нестрогое чтение IFD0 показывает, что GPSInfo в нём нет: находки нет.
    @Test func unparsableExifWithoutGPSPointerIsNoFinding() throws {
        var tiff = Fix.tiff(gps: false)
        try tiff.setU16(0x014A, at: 10, .little)   // Model → SubIFDs с типом ASCII: wipe бросает
        var buf = Fix.jpeg(exif: tiff, xmp: nil)
        let before = buf
        #expect(try EmbeddedExif.wipeAll(&buf).isEmpty)
        #expect(buf == before)
    }

    /// IFD0 вне блока: нестрогое чтение ничего не доказывает, блок — `.unparsed`.
    @Test func exifWithUnreadableIFD0IsUnparsed() throws {
        var tiff = Fix.tiff()
        try tiff.setU32(0x7000, at: 4, .little)
        #expect(try GPSScrubber.detect(Data(Fix.jpeg(exif: tiff, xmp: nil))) == [GPSFinding(kind: .unparsed, offset: 12)])
    }

    /// Находка ревьюера (C1) внутри APP1 обычного JPEG: быстро и как `.unparsed`.
    @Test(.timeLimit(.minutes(1))) func amplifiedExifBlockIsUnparsedQuickly() throws {
        let jpeg = Fix.jpeg(exif: TIFFGPSTests.amplified(chain: 1, pointers: 1000, count: 1000), xmp: nil)
        #expect(try GPSScrubber.detect(Data(jpeg)) == [GPSFinding(kind: .unparsed, offset: 12)])
    }

    /// Находка ревьюера (chainfan): 16 APP1-блоков, в каждом цепочка из 78 перекрывающихся IFD по 2500 записей SubIFDs
    /// с 4096 указателями на нулевую таблицу — 800 млн итераций на блок. До исправления `PhotoCleaner.check` на 128
    /// таких блоках шёл 63 с (release). Теперь таблица больше 64 указателей — блок не разбирается, а IFD0 без GPSInfo:
    /// находок нет.
    @Test(.timeLimit(.minutes(1))) func chainFanIsBounded() throws {
        let block = Fix.exifAPP1(TIFFGPSTests.chainFan(count: 2500, chain: 78, subIFDs: 4096))
        let jpeg = Data(Fix.jpeg(exif: nil, xmp: nil) + Array([[UInt8]](repeating: block, count: 16).joined()))
        #expect(try GPSScrubber.detect(jpeg).isEmpty)
    }

    /// Находка ревьюера (subifd, E2): `blocks` перекрывающихся APP1 по 18 байт, IFD0 всех — один общий IFD из 2500 записей
    /// SubIFDs по 4096 указателей на нулевую таблицу. 1024 блока шли 6,6 с (release); теперь каждый блок обрывается на
    /// первой таблице, а 1024 блока исчерпывают бюджет записей на файл.
    @Test(.timeLimit(.minutes(1)), arguments: [256, 1024])
    func overlappingSubIFDBlocksAreBounded(blocks: Int) throws {
        let entries = 2500
        let shared = 18 * blocks                          // IFD0 всех блоков, от начала блоков
        let table = shared + 2 + 12 * entries + 4 - 10    // сразу за IFD, от TIFF-заголовка блока 0
        var tail: [UInt8] = []
        for k in 0..<blocks {
            tail += [0xFF, 0xE1, 0xFF, 0xFF] + Array("Exif".utf8) + [0, 0, 0x4D, 0x4D, 0, 42]
                + Self.be32(shared - (18 * k + 10))
        }
        tail += Self.be16(entries)
        for _ in 0..<entries { tail += Self.be16(0x014A) + Self.be16(4) + Self.be32(4096) + Self.be32(table) }
        tail += Self.be32(0) + [UInt8](repeating: 0, count: 18 * blocks + 16384 + 64)
        let jpeg = Data(Fix.jpeg(exif: nil, xmp: nil) + tail)
        if blocks <= 256 {
            #expect(try GPSScrubber.detect(jpeg).isEmpty)
        } else {
            #expect(throws: GPSScrubError.self) { try GPSScrubber.detect(jpeg) }
        }
    }

    /// Бюджет записей IFD — на файл, по всем Exif-блокам: блок читает до 200 000 записей, а блоков до 1024. Здесь каждый
    /// блок валиден и читает 195 000 записей (цепочка перекрывающихся IFD, без SubIFDs), и блоков на один больше, чем
    /// помещается в бюджет на файл. Раньше такие блоки проходили все, сколько бы их ни было.
    @Test(.timeLimit(.minutes(1))) func embeddedEntryBudgetIsPerFile() throws {
        let perBlock = 2500 * 78
        let block = Fix.exifAPP1(TIFFGPSTests.chainFan(count: 2500, chain: 78, subIFDs: nil))
        let blocks = EmbeddedExif.maxEntries / perBlock + 1
        var over = Fix.jpeg(exif: nil, xmp: nil) + Array([[UInt8]](repeating: block, count: blocks).joined())
        #expect(throws: GPSScrubError.self) { try EmbeddedExif.wipeAll(&over) }
    }

    /// Находка ревьюера (`dense`): каждый `eXIf`/`EXIF` получал свежий бюджет на 200 000 записей, так что тысячи плотных
    /// чанков шли без предела. Теперь чанки делят бюджет на файл (как общий проход): блок читает 195 000 записей,
    /// а чанков на один больше, чем помещается в бюджет.
    @Test(.timeLimit(.minutes(1))) func pngExifChunksShareTheFileBudget() throws {
        let dense = TIFFGPSTests.chainFan(count: 2500, chain: 78, subIFDs: nil)
        let chunks = EmbeddedExif.maxEntries / (2500 * 78) + 1
        let base = Fix.png(exif: nil, xmp: nil)
        let iend = Array(base.suffix(12))
        let png = Data(base.dropLast(12) + Array([[UInt8]](repeating: Fix.pngChunk("eXIf", dense), count: chunks).joined()) + iend)
        #expect(throws: GPSScrubError.self) { try GPSScrubber.scrub(png) }
    }

    @Test(.timeLimit(.minutes(1))) func webpExifChunksShareTheFileBudget() throws {
        let dense = TIFFGPSTests.chainFan(count: 2500, chain: 78, subIFDs: nil)
        func webp(chunks: Int) -> Data {
            var body = Array("WEBP".utf8)
            for _ in 0..<chunks { body += Array("EXIF".utf8) + Self.le32(dense.count) + dense + (dense.count % 2 == 1 ? [0] : []) }
            return Data(Array("RIFF".utf8) + Self.le32(body.count) + body)
        }
        let chunks = EmbeddedExif.maxEntries / (2500 * 78) + 1
        #expect(throws: GPSScrubError.self) { try GPSScrubber.scrub(webp(chunks: chunks)) }
    }

    private static func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
    private static func be16(_ v: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v)] }
    private static func be32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - 8 * $0)) } }

    /// JPEG с GPS в частном чанке PNG: общий проход находит его и затирает, CRC чанка пересчитан.
    @Test func scrubsExifInPrivatePNGChunk() throws {
        let png = Fix.png(exif: nil, xmp: nil)
        let src = Data(Array(png.dropLast(12)) + Fix.pngChunk("prVt", Fix.jpeg(exif: Fix.tiff(), xmp: Fix.xmp))
            + Fix.pngChunk("IEND", []))
        #expect(try GPSScrubber.detect(src).count == 6)
        let r = try GPSScrubber.scrub(src)
        #expect(r.data.count == src.count)
        let b = [UInt8](r.data)
        var pos = 8
        while pos < b.count {
            let len = Int(try b.u32BE(at: pos))
            #expect(try b.u32BE(at: pos + 8 + len) == Fix.crc32(Array(b[(pos + 4)..<(pos + 8 + len)])))
            pos += 12 + len
        }
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    /// HEIF/AVIF: JPEG-элемент (превью) со своим Exif вне Exif-элементов iinf находится общим проходом.
    @Test func scrubsJPEGInsideHEIF() throws {
        let heif = Fix.heif(exif: Fix.tiff(gps: false), inIdat: false, ilocVersion: 0)
        let src = Data(heif + Fix.box("free", Fix.jpeg(exif: Fix.tiff(), xmp: nil)))
        let findings = try GPSScrubber.detect(src)
        #expect(findings.map(\.kind) == [.exif])
        let r = try GPSScrubber.scrub(src)
        #expect(r.data.count == src.count)
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }
}
