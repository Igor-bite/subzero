import Foundation
import Testing
@testable import SubzeroCore

struct ISOBMFFTests {
    /// Сломанный XMP с GPS-именем в `brob`: бокс остаётся сжатым, находка `.unparsed` — на его месте.
    @Test func brokenXMPInBrobIsUnparsed() throws {
        // Повтор сжимается: в потоке Brotli нет сырого текста, который нашёл бы общий проход по файлу.
        let xml = Array(("<x:xmpmeta>" + String(repeating: "<a>b</a>", count: 64) + "<d exif:GPSLatitude=\"1></x:xmpmeta>").utf8)
        let src = Fix.jxl(boxes: [Fix.box("brob", Array("xml ".utf8) + Fix.brotli(xml))])
        let r = try GPSScrubber.scrub(Data(src))
        #expect(r.findings == [GPSFinding(kind: .unparsed, offset: Fix.jxlSignature.count + 20)])   // за ftyp
        #expect(r.data == Data(src))
    }

    /// Абсолютное смещение TIFF-заголовка внутри Exif-элемента HEIF (последнее вхождение "Exif\0\0").
    private static func heifTIFFStart(_ b: [UInt8]) -> Int {
        Data(b).range(of: Data(Array("Exif".utf8) + [0, 0]), options: .backwards)!.upperBound
    }

    private static func expectMalformed(_ bytes: [UInt8], sourceLocation: SourceLocation = #_sourceLocation) {
        let error = #expect(throws: GPSScrubError.self, sourceLocation: sourceLocation) {
            try GPSScrubber.scrub(Data(bytes))
        }
        if case .malformed? = error { return }
        Issue.record("ожидалась .malformed, получено \(String(describing: error))", sourceLocation: sourceLocation)
    }

    @Test func sniffsISOBMFFAndJXLContainer() {
        #expect(GPSScrubber.container(of: Data(Fix.heif(exif: Fix.tiff(), inIdat: false, ilocVersion: 0))) == .isobmff)
        #expect(GPSScrubber.container(of: Data(Fix.cr3(gpsIFD: Fix.gpsTIFF()))) == .isobmff)
        #expect(GPSScrubber.container(of: Data(Fix.jxl(exif: Fix.tiff(), brotli: false))) == .jxlContainer)
        #expect(GPSScrubber.container(of: Data(Fix.jxl(exif: Fix.tiff(), brotli: true))) == .jxlContainer)
    }

    @Test func boxesHandleLargeSizeAndSizeZero() throws {
        let large: [UInt8] = [0, 0, 0, 1] + Array("free".utf8) + [0, 0, 0, 0, 0, 0, 0, 20] + [1, 2, 3, 4]
        let toEnd: [UInt8] = [0, 0, 0, 0] + Array("mdat".utf8) + [5, 6, 7]
        let b = [9, 9] + large + toEnd
        #expect(try ISOBMFF.boxes(b, in: 2..<b.count) == [
            ISOBMFF.Box(type: "free", start: 2, payload: 18, end: 22),
            ISOBMFF.Box(type: "mdat", start: 22, payload: 30, end: 33),
        ])
    }

    @Test func boxSmallerThanHeaderOrPastParentIsMalformed() {
        let tiny = [0, 0, 0, 4] + Array("free".utf8)
        #expect(throws: GPSScrubError.self) { try ISOBMFF.boxes(tiny, in: 0..<tiny.count) }
        let long = Fix.box("free", [1, 2, 3])
        #expect(throws: GPSScrubError.self) { try ISOBMFF.boxes(long, in: 0..<(long.count - 1)) }
    }

    @Test func scrubsHEIFExifInMdat() throws {
        let src = Fix.heif(exif: Fix.tiff(), inIdat: false, ilocVersion: 0)
        let r = try GPSScrubber.scrub(Data(src))
        let gpsIFD = Self.heifTIFFStart(src) + 38
        #expect(r.findings == [GPSFinding(kind: .exif, offset: gpsIFD)])
        #expect(r.data.count == src.count)
        #expect(r.data.prefix(gpsIFD) == Data(src.prefix(gpsIFD)))
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    @Test func scrubsHEIFExifInIdatV1() throws {
        let src = Fix.heif(exif: Fix.tiff(), inIdat: true, ilocVersion: 1)
        let r = try GPSScrubber.scrub(Data(src))
        #expect(r.findings == [GPSFinding(kind: .exif, offset: Self.heifTIFFStart(src) + 38)])
        #expect(r.data.count == src.count)
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    @Test(arguments: [false, true]) func scrubsHEIFIlocV2(inIdat: Bool) throws {
        let src = Fix.heif(exif: Fix.tiff(bigEndian: true), inIdat: inIdat, ilocVersion: 2)
        let r = try GPSScrubber.scrub(Data(src))
        #expect(r.findings == [GPSFinding(kind: .exif, offset: Self.heifTIFFStart(src) + 38)])
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    @Test func cleanHEIFIsUnchanged() throws {
        let src = Data(Fix.heif(exif: Fix.tiff(gps: false), inIdat: false, ilocVersion: 0))
        let r = try GPSScrubber.scrub(src)
        #expect(r.findings.isEmpty)
        #expect(r.data == src)
    }

    @Test func exifTIFFOffsetOutsideItemIsMalformed() throws {
        var b = Fix.heif(exif: Fix.tiff(), inIdat: false, ilocVersion: 0)
        let item = Self.heifTIFFStart(b) - 10   // u32BE смещение перед "Exif\0\0"
        try b.setU32(0x1000, at: item, .big)
        Self.expectMalformed(b)
    }

    @Test func hugeIlocItemCountIsMalformed() throws {
        var b = Fix.heif(exif: Fix.tiff(), inIdat: false, ilocVersion: 2)
        let iloc = Data(b).range(of: Data("iloc".utf8))!.upperBound
        try b.setU32(0xFFFF_FFFF, at: iloc + 6, .big)   // version/flags, 2 байта размеров, item_count
        Self.expectMalformed(b)
    }

    @Test func exifItemBudgetIsPerFile() throws {
        let shared = Fix.heif(exif: Fix.tiff(), inIdat: false, ilocVersion: 2, exifItems: ISOBMFF.maxExifItems)
        // Все элементы на одном экстенте: GPS затирается первым, остальные обходы находят пустой GPS IFD.
        #expect(try GPSScrubber.scrub(Data(shared)).findings.count == 1)
        Self.expectMalformed(Fix.heif(exif: Fix.tiff(), inIdat: false, ilocVersion: 2,
                                      exifItems: ISOBMFF.maxExifItems + 1))
    }

    @Test func duplicateIlocEntryIsMalformed() throws {
        // Элемент 3 переименован в 2 и в iinf, и в iloc: Exif-ID один, но в iloc он дважды.
        var b = Fix.heif(exif: Fix.tiff(), inIdat: false, ilocVersion: 1, exifItems: 2)
        let infe3 = Data(b).range(of: Data([0, 3, 0, 0] + Array("Exif".utf8)))!.lowerBound
        try b.setU16(2, at: infe3, .big)
        // iloc v1: version/flags 4, размеры 2, item_count 2, затем записи по 24 байта; item_ID — первое поле.
        let iloc = Data(b).range(of: Data("iloc".utf8))!.upperBound
        try b.setU16(2, at: iloc + 8 + 24 * 2, .big)
        Self.expectMalformed(b)
    }

    @Test func truncatedBoxIsMalformed() throws {
        var b = Fix.heif(exif: Fix.tiff(), inIdat: false, ilocVersion: 0)
        let meta = Data(b).range(of: Data("meta".utf8))!.lowerBound - 4
        try b.setU32(UInt32(b.count * 2), at: meta, .big)
        Self.expectMalformed(b)
    }

    @Test(.timeLimit(.minutes(1))) func tooManyBoxesIsMalformed() {
        let ftyp = Fix.box("ftyp", Array("avif".utf8) + [0, 0, 0, 0] + Array("avif".utf8))
        let free = Fix.box("free", [])
        Self.expectMalformed(ftyp + Array([[UInt8]](repeating: free, count: 5000).joined()))
    }

    @Test(arguments: [false, true]) func scrubsCR3CMT4(bigEndian: Bool) throws {
        let src = Data(Fix.cr3(gpsIFD: Fix.gpsTIFF(bigEndian: bigEndian)))
        let r = try GPSScrubber.scrub(src)
        #expect(r.findings.count == 1)
        #expect(r.findings.first?.kind == .exif)
        #expect(r.data.count == src.count)
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    @Test func scrubsJXLPlainExif() throws {
        let src = Data(Fix.jxl(exif: Fix.tiff(), brotli: false))
        let r = try GPSScrubber.scrub(src)
        // сигнатура 12 + ftyp 20 + заголовок Exif 8 + смещение 4 → TIFF на 44, GPS IFD на 44 + 38
        #expect(r.findings == [GPSFinding(kind: .exif, offset: 82)])
        #expect(r.data.count == src.count)
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    @Test func scrubsJXLBrotliExif() throws {
        let r = try GPSScrubber.scrub(Data(Fix.jxl(exif: Fix.tiff(), brotli: true)))
        #expect(r.findings.count == 1)
        #expect(try GPSScrubber.detect(r.data).isEmpty)
        #expect(r.data.range(of: Data("brob".utf8)) == nil)   // replaced by plain Exif box
        // Заменённый бокс совпадает с вычищенным несжатым вариантом байт в байт.
        let plain = try GPSScrubber.scrub(Data(Fix.jxl(exif: Fix.tiff(), brotli: false)))
        #expect(r.data == plain.data)
        #expect(r.findings == plain.findings)
    }

    @Test func scrubsJXLBrotliXMP() throws {
        let brob = Fix.box("brob", Array("xml ".utf8) + Fix.brotli(Array(Fix.xmp.utf8)))
        let r = try GPSScrubber.scrub(Data(Fix.jxl(boxes: [brob])))
        #expect(r.findings.count == 5)
        #expect(r.findings.allSatisfy { $0.kind == .xmp })
        #expect(r.data.range(of: Data("brob".utf8)) == nil)
        #expect(try GPSScrubber.detect(r.data).isEmpty)
        let plain = Data(Fix.jxl(boxes: [Fix.box("xml ", Array(Fix.xmp.utf8))]))
        #expect(r.data.count == plain.count)
    }

    @Test func cleanJXLBrobIsLeftByteIdentical() throws {
        let src = Data(Fix.jxl(exif: Fix.tiff(gps: false), brotli: true))
        let r = try GPSScrubber.scrub(src)
        #expect(r.findings.isEmpty)
        #expect(r.data == src)
    }

    @Test func jxlBrokenBrotliIsCompressedMetadata() {
        let brob = Fix.box("brob", Array("Exif".utf8) + [UInt8](repeating: 0xFF, count: 32))
        #expect(throws: GPSScrubError.compressedMetadata) { try GPSScrubber.scrub(Data(Fix.jxl(boxes: [brob]))) }
    }

    @Test func jxlTruncatedOrPaddedBrotliIsCompressedMetadata() {
        let packed = Fix.brotli([0, 0, 0, 0] + Fix.tiff())
        for stream in [Array(packed.dropLast(3)), packed + [1, 2, 3]] {
            let brob = Fix.box("brob", Array("Exif".utf8) + stream)
            #expect(throws: GPSScrubError.compressedMetadata) { try GPSScrubber.scrub(Data(Fix.jxl(boxes: [brob]))) }
        }
    }

    @Test func jxlFindingOffsetsFollowReplacedBox() throws {
        let exif = Fix.box("Exif", [0, 0, 0, 0] + Fix.tiff())
        let packed = Fix.box("brob", Array("xml ".utf8) + Fix.brotli(Array(Fix.xmp.utf8)))
        let plain = Fix.box("xml ", Array(Fix.xmp.utf8))
        let r = try GPSScrubber.scrub(Data(Fix.jxl(boxes: [packed, exif])))
        let expected = try GPSScrubber.scrub(Data(Fix.jxl(boxes: [plain, exif])))
        #expect(r.data == expected.data)
        #expect(r.findings.count == 6)
        #expect(r.findings.sorted { $0.offset < $1.offset } == expected.findings.sorted { $0.offset < $1.offset })
    }

    @Test(.timeLimit(.minutes(1))) func jxlBrotliBudgetIsPerFile() throws {
        let half = Fix.box("brob", Array("xml ".utf8) + Fix.brotli([UInt8](repeating: 0x20, count: 9 << 20)))
        #expect(throws: GPSScrubError.compressedMetadata) { try GPSScrubber.scrub(Data(Fix.jxl(boxes: [half, half]))) }
        #expect(try GPSScrubber.scrub(Data(Fix.jxl(boxes: [half]))).findings.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func jxlBrotliBombIsCompressedMetadata() {
        let bomb = Fix.brotli([UInt8](repeating: 0x20, count: 17 << 20))
        let brob = Fix.box("brob", Array("xml ".utf8) + bomb)
        #expect(throws: GPSScrubError.compressedMetadata) { try GPSScrubber.scrub(Data(Fix.jxl(boxes: [brob]))) }
    }
}
