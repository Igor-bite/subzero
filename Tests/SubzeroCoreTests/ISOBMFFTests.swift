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

    // MARK: Вложенные meta

    private static func offset(of text: String, in b: [UInt8]) -> Int {
        Data(b).range(of: Data(text.utf8))!.lowerBound
    }

    /// Exif-элемент в `meta` внутри `moov` по всем путям: `moov/meta`, `moov/udta/meta`, `moov/trak/meta`,
    /// `moov/trak/udta/meta`.
    @Test(arguments: 0..<4) func scrubsExifItemInNestedMeta(path: Int) throws {
        let meta = Fix.exifItemMeta(exif: Fix.tiff())
        let moov = [meta, Fix.box("udta", meta), Fix.trak(meta), Fix.trak(Fix.box("udta", meta))][path]
        let src = Fix.sequence(moov: moov)
        let r = try GPSScrubber.scrub(Data(src))
        let gpsIFD = Self.heifTIFFStart(src) + 38
        #expect(r.findings == [GPSFinding(kind: .exif, offset: gpsIFD)])
        #expect(r.data.count == src.count)
        #expect(r.data.prefix(gpsIFD) == Data(src.prefix(gpsIFD)))
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    /// Ключ `com.apple.quicktime.location.ISO6709` в `keys`: значение в `ilst` затирается пробелами той же длины,
    /// соседний ключ не трогается. У meta с version/flags (MP4) и без (QuickTime).
    @Test(arguments: [false, true]) func blanksQuickTimeLocation(versioned: Bool) throws {
        let meta = Fix.quickTimeMeta(keys: ["com.apple.quicktime.make", "com.apple.quicktime.location.ISO6709"],
                                     values: [1: "Apple", 2: Fix.iso6709], versioned: versioned)
        let src = Fix.sequence(moov: meta)
        let value = Self.offset(of: Fix.iso6709, in: src)
        let r = try GPSScrubber.scrub(Data(src))
        #expect(r.findings == [GPSFinding(kind: .location, offset: value)])
        #expect(r.data.count == src.count)
        let range = value..<(value + Fix.iso6709.utf8.count)
        #expect(r.data[range].allSatisfy { $0 == 0x20 })
        #expect(r.data.prefix(value) == Data(src.prefix(value)))
        #expect(r.data.suffix(from: range.upperBound) == Data(src.suffix(from: range.upperBound)))
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    /// Идентификатор AVFoundation `udta/©xyz`: ключ с пространством имён `udta` и именем `©xyz` (A9 78 79 7A) — тоже
    /// место съёмки. Такое же имя в другом пространстве имён (`mdta`) — нет.
    @Test(arguments: [("udta", true), ("mdta", false)]) func blanksUdtaXYZKey(namespace: String, location: Bool) throws {
        let meta = Fix.quickTimeMeta(rawKeys: [("mdta", Array("com.apple.quicktime.make".utf8)), (namespace, Fix.xyzType)],
                                     values: [1: "Apple", 2: Fix.iso6709])
        let src = Fix.sequence(moov: meta)
        let value = Self.offset(of: Fix.iso6709, in: src)
        let r = try GPSScrubber.scrub(Data(src))
        #expect(r.findings == (location ? [GPSFinding(kind: .location, offset: value)] : []))
        #expect(r.data.count == src.count)
        if location {
            #expect(r.data[value..<(value + Fix.iso6709.utf8.count)].allSatisfy { $0 == 0x20 })
            #expect(try GPSScrubber.detect(r.data).isEmpty)
        } else {
            #expect(r.data == Data(src))
        }
    }

    /// Любой ключ, в имени которого есть `location.ISO6709`, и в `trak/meta` тоже.
    @Test func blanksAnyISO6709KeyInTrackMeta() throws {
        let meta = Fix.quickTimeMeta(keys: ["com.example.location.ISO6709.camera"], values: [1: Fix.iso6709])
        let src = Fix.sequence(moov: Fix.trak(meta))
        let r = try GPSScrubber.scrub(Data(src))
        #expect(r.findings == [GPSFinding(kind: .location, offset: Self.offset(of: Fix.iso6709, in: src))])
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    /// Классический `©xyz` в `moov/udta` и `moov/trak/udta` (в том числе с 32-битным нулём в конце `udta`).
    @Test(arguments: [false, true]) func blanksUdtaXYZ(inTrak: Bool) throws {
        let udta = Fix.box("udta", Fix.xyz(Fix.iso6709) + [0, 0, 0, 0])
        let src = Fix.sequence(moov: inTrak ? Fix.trak(udta) : udta)
        let value = Self.offset(of: Fix.iso6709, in: src)
        let r = try GPSScrubber.scrub(Data(src))
        #expect(r.findings == [GPSFinding(kind: .location, offset: value)])
        #expect(r.data.count == src.count)
        #expect(r.data[value..<(value + Fix.iso6709.utf8.count)].allSatisfy { $0 == 0x20 })
        #expect(r.data[(value - 4)..<value] == Data(src[(value - 4)..<value]))   // длина и язык на месте
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    /// `ilst` не разбирается (у `data` нет type/locale), а в `keys` есть ключ ISO6709: `.unparsed` на meta,
    /// байты не тронуты. Тот же сломанный `ilst` без такого ключа — не находка.
    @Test(arguments: [true, false]) func malformedIlstIsUnparsedOnlyWithLocationKey(location: Bool) throws {
        let key = location ? "com.apple.quicktime.location.ISO6709" : "com.apple.quicktime.make"
        var meta = Fix.quickTimeMeta(keys: [key], values: [1: "x"])
        // data(type, locale, "x") → data из 4 байт полезной нагрузки: размеры data и элемента уменьшаются на 5.
        let data = Data(meta).range(of: Data("data".utf8))!.lowerBound - 4
        try meta.setU32(12, at: data, .big)
        try meta.setU32(20, at: data - 8, .big)
        meta.removeSubrange((data + 12)..<(data + 17))
        try meta.setU32(UInt32(meta.count), at: 0, .big)
        let ilst = Data(meta).range(of: Data("ilst".utf8))!.lowerBound - 4
        try meta.setU32(UInt32(meta.count - ilst), at: ilst, .big)
        let src = Fix.sequence(moov: meta)
        let r = try GPSScrubber.scrub(Data(src))
        let metaAt = Self.offset(of: "meta", in: src) - 4
        #expect(r.findings == (location ? [GPSFinding(kind: .unparsed, offset: metaAt)] : []))
        #expect(r.data == Data(src))
    }

    /// Вложенный meta с Exif-элементом, который не разбирается (смещение TIFF за элементом): `.unparsed`, не ошибка.
    @Test func brokenNestedExifItemIsUnparsed() throws {
        var src = Fix.sequence(moov: Fix.trak(Fix.exifItemMeta(exif: Fix.tiff())))
        try src.setU32(0x1000, at: Self.heifTIFFStart(src) - 10, .big)
        let r = try GPSScrubber.scrub(Data(src))
        #expect(r.findings == [GPSFinding(kind: .unparsed, offset: Self.offset(of: "meta", in: src) - 4)])
        #expect(r.data == Data(src))
    }

    /// `moov` не разбирается на боксы: `.unparsed`, если в нём есть признак GPS, иначе пропускается.
    @Test(arguments: [true, false]) func unparsableMoovIsUnparsedOnlyWithMarker(marker: Bool) throws {
        let tail = marker ? Fix.xyz(Fix.iso6709) : Fix.box("free", [1, 2, 3])
        // Бокс длиннее `moov`, в котором лежит: дети `moov` не разбираются.
        let src = Fix.box("ftyp", Array("msf1".utf8) + [0, 0, 0, 0] + Array("msf1".utf8))
            + Fix.box("moov", [0, 0, 0x10, 0] + Array("free".utf8) + tail)
        let r = try GPSScrubber.scrub(Data(src))
        #expect(r.findings == (marker ? [GPSFinding(kind: .unparsed, offset: 20)] : []))
    }

    /// Бюджет Exif-элементов (64) — на файл, по всем meta: 64 в meta верхнего уровня и ещё один во вложенном.
    @Test func exifItemBudgetCoversNestedMetas() throws {
        let top = Fix.heif(exif: Fix.tiff(gps: false), inIdat: false, ilocVersion: 2, exifItems: ISOBMFF.maxExifItems)
        #expect(try GPSScrubber.scrub(Data(top + Fix.box("moov", Fix.mvhd))).findings.isEmpty)
        Self.expectMalformed(top + Fix.box("moov", Fix.trak(Fix.exifItemMeta(exif: Fix.tiff()))))
    }

    /// Бюджет боксов — на весь обход, вложенные уровни тоже: ошибка, а не `.unparsed`.
    @Test(.timeLimit(.minutes(1))) func boxBudgetCoversNestedLevels() {
        let frees = Array([[UInt8]](repeating: Fix.box("free", []), count: 3000).joined())
        Self.expectMalformed(Fix.sequence(moov: frees + Fix.trak(frees + Fix.exifItemMeta(exif: Fix.tiff()))))
    }

    /// Обход фиксированной глубины: глубоко вложенные боксы не обходятся рекурсивно.
    @Test(.timeLimit(.minutes(1))) func deepNestingIsNotRecursed() throws {
        var inner = Fix.xyz(Fix.iso6709)
        for _ in 0..<2000 { inner = Fix.box("udta", inner) }
        _ = try GPSScrubber.scrub(Data(Fix.sequence(moov: inner)))
    }

    /// CR3: кроме CMT4, вложенные meta тоже (Exif-элемент в `trak/meta`).
    @Test func cr3ScrubsNestedMetaToo() throws {
        let src = Fix.cr3(gpsIFD: Fix.gpsTIFF(), moov: Fix.trak(Fix.exifItemMeta(exif: Fix.tiff())))
        let r = try GPSScrubber.scrub(Data(src))
        #expect(r.findings.count == 2)
        #expect(r.findings.contains(GPSFinding(kind: .exif, offset: Self.heifTIFFStart(src) + 38)))
        #expect(try GPSScrubber.detect(r.data).isEmpty)
    }

    /// CR3 без GPS-модуля: в CMT4 (IFD0 — GPS IFD) только GPSVersionID — не находка, файл не меняется.
    @Test func cr3VersionOnlyCMT4IsNoFinding() throws {
        let cmt4: [UInt8] = [0x49, 0x49, 42, 0, 8, 0, 0, 0, 1, 0] + [0, 0, 1, 0, 4, 0, 0, 0, 2, 3, 0, 0] + [0, 0, 0, 0]
        let src = Data(Fix.cr3(gpsIFD: cmt4))
        let r = try GPSScrubber.scrub(src)
        #expect(r.findings.isEmpty)
        #expect(r.data == src)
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
