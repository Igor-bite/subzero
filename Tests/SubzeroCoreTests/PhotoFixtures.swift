import Compression
import Foundation

/// Синтетические файлы для тестов чистки GPS.
enum Fix {
    /// Смещение строки "Cam" (Model, inline) в `tiff()`.
    static let modelOffset = 18
    /// Смещение поля «значение» записи GPSLatitude в `tiff()` (little-endian, magic 42).
    static let latValueField = 60

    private struct Writer {
        let big: Bool
        var bytes: [UInt8] = []

        mutating func u8(_ v: UInt8...) { bytes += v }
        mutating func u16(_ v: UInt16) { bytes += big ? [UInt8(v >> 8), UInt8(v & 0xFF)] : [UInt8(v & 0xFF), UInt8(v >> 8)] }
        mutating func u32(_ v: UInt32) { bytes += (0..<4).map { UInt8(truncatingIfNeeded: v >> UInt32(big ? 24 - 8 * $0 : 8 * $0)) } }
        mutating func entry(_ tag: UInt16, _ type: UInt16, _ count: UInt32, inline: [UInt8]) {
            u16(tag); u16(type); u32(count)
            bytes += inline + [UInt8](repeating: 0, count: 4 - inline.count)
        }
        mutating func entry(_ tag: UInt16, _ type: UInt16, _ count: UInt32, value: UInt32) {
            u16(tag); u16(type); u32(count); u32(value)
        }
        mutating func header(magic: UInt16) {
            if big {
                u8(0x4D, 0x4D)
            } else {
                u8(0x49, 0x49)
            }
            u16(magic)
            u32(8)
        }
        /// 6 рациональных значений (3 координаты × num/den), 24 байта.
        mutating func rationals() { for _ in 0..<6 { u32(1) } }
    }

    /// IFD0 (смещение 8): Model "Cam" и указатель 0x8825 на GPS IFD (смещение 38).
    /// GPS IFD: LatRef "N", Lat ×3 (смещение 92), LonRef "E", Lon ×3 (смещение 116).
    static func tiff(bigEndian: Bool = false, magic: UInt16 = 42, gps: Bool = true,
                     nextIFDLoopsToSelf: Bool = false) -> [UInt8] {
        var w = Writer(big: bigEndian)
        w.header(magic: magic)
        w.u16(gps ? 2 : 1)
        w.entry(0x0110, 2, 4, inline: Array("Cam".utf8) + [0])
        if gps { w.entry(0x8825, 4, 1, value: 38) }
        w.u32(nextIFDLoopsToSelf ? 8 : 0)
        if gps {
            w.u16(4)
            gpsEntries(&w, ratLat: 92, ratLon: 116)
            w.u32(0)
            w.rationals(); w.rationals()
        }
        return w.bytes
    }

    /// TIFF, у которого сам IFD0 (смещение 8) состоит из 4 GPS-записей (как CR3 `CMT4`).
    static func gpsTIFF(bigEndian: Bool = false) -> [UInt8] {
        var w = Writer(big: bigEndian)
        w.header(magic: 42)
        w.u16(4)
        gpsEntries(&w, ratLat: 62, ratLon: 86)
        w.u32(0)
        w.rationals(); w.rationals()
        return w.bytes
    }

    private static func gpsEntries(_ w: inout Writer, ratLat: UInt32, ratLon: UInt32) {
        w.entry(1, 2, 2, inline: Array("N".utf8) + [0])
        w.entry(2, 5, 3, value: ratLat)
        w.entry(3, 2, 2, inline: Array("E".utf8) + [0])
        w.entry(4, 5, 3, value: ratLon)
    }

    /// XMP-пакет с GPS-свойствами в виде атрибутов и элементов (5 штук) и не-GPS свойствами.
    static let xmp = """
    <?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
    <x:xmpmeta xmlns:x="adobe:ns:meta/">
     <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
      <rdf:Description rdf:about="" xmlns:exif="http://ns.adobe.com/exif/1.0/"
        xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:dc="http://purl.org/dc/elements/1.1/"
        xmlns:drone-dji="http://www.dji.com/drone-dji/1.0/"
        exif:GPSLatitude="55,45.348N" drone-dji:GpsLatitude="+55.7558" xmp:CreateDate="2024-01-01">
       <exif:GPSLongitude>37,37.038E</exif:GPSLongitude>
       <exif:GPSVersionID/>
       <exif:GPSAltitude rdf:datatype="x">150/1</exif:GPSAltitude>
       <dc:title>Title</dc:title>
      </rdf:Description>
     </rdf:RDF>
    </x:xmpmeta>
    <?xpacket end="w"?>
    """

    // MARK: Контейнеры

    private static func be32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - 8 * $0)) } }
    private static func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }

    /// Независимая от `PNGChunks` реализация CRC-32 (побитовая).
    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in bytes {
            c ^= UInt32(b)
            for _ in 0..<8 { c = c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        }
        return ~c
    }

    private static func app1(_ payload: [UInt8]) -> [UInt8] {
        let n = payload.count + 2
        return [0xFF, 0xE1, UInt8(n >> 8), UInt8(n & 0xFF)] + payload
    }

    /// APP1 `FF E1 <len> "Exif\0\0"` + `tiff`.
    static func exifAPP1(_ tiff: [UInt8]) -> [UInt8] {
        app1(Array("Exif".utf8) + [0, 0] + tiff)
    }

    static func jpeg(exif: [UInt8]?, xmp: String?) -> [UInt8] {
        var b: [UInt8] = [0xFF, 0xD8]
        if let exif { b += exifAPP1(exif) }
        if let xmp { b += app1(Array("http://ns.adobe.com/xap/1.0/".utf8) + [0] + Array(xmp.utf8)) }
        return b + [0xFF, 0xDA, 0x00, 0x02, 0x11, 0x22, 0xFF, 0xD9]
    }

    static func pngChunk(_ type: String, _ data: [UInt8]) -> [UInt8] {
        let body = Array(type.utf8) + data
        return be32(data.count) + body + be32(Int(crc32(body)))
    }

    static func png(exif: [UInt8]?, xmp: String?) -> [UInt8] {
        var b: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        b += pngChunk("IHDR", [0, 0, 0, 1, 0, 0, 0, 1, 8, 2, 0, 0, 0])
        if let exif { b += pngChunk("eXIf", exif) }
        if let xmp { b += pngChunk("iTXt", Array("XML:com.adobe.xmp".utf8) + [0, 0, 0, 0, 0] + Array(xmp.utf8)) }
        return b + pngChunk("IDAT", [1, 2, 3]) + pngChunk("IEND", [])
    }

    private static func riffChunk(_ type: String, _ data: [UInt8]) -> [UInt8] {
        Array(type.utf8) + le32(data.count) + data + (data.count % 2 == 1 ? [0] : [])
    }

    static func webp(exif: [UInt8]?, exifPrefix: Bool = true, xmp: String?) -> [UInt8] {
        var body = Array("WEBP".utf8) + riffChunk("VP8X", [UInt8](repeating: 0, count: 10))
        if let exif { body += riffChunk("EXIF", (exifPrefix ? Array("Exif".utf8) + [0, 0] : []) + exif) }
        if let xmp { body += riffChunk("XMP ", Array(xmp.utf8)) }
        return Array("RIFF".utf8) + le32(body.count) + body
    }

    /// XMP по спецификации: сырой пакет, затем магический хвост 0x01, 0xFF…0x00 и терминатор блока.
    static func gif(xmp: String?) -> [UInt8] {
        xmp.map { gif(rawXMP: Array($0.utf8)) } ?? Array("GIF89a".utf8) + [1, 0, 1, 0, 0, 0, 0, 0x3B]
    }

    static func gif(rawXMP data: [UInt8]) -> [UInt8] {
        let trailer: [UInt8] = [0x01] + (0...255).reversed().map { UInt8($0) }
        return Array("GIF89a".utf8) + [1, 0, 1, 0, 0, 0, 0]
            + [0x21, 0xFF, 0x0B] + Array("XMP DataXMP".utf8) + data + trailer + [0, 0x3B]
    }

    /// XMP в настоящих под-блоках, как пишет ImageIO, после изображения с глобальной и локальной палитрами.
    /// `cuts` — дополнительные границы под-блоков (смещения в пакете). `lengthBytes` — смещения байтов длины XMP.
    static func gifSubBlocks(xmp: String, cuts: Set<Int>) -> (bytes: [UInt8], lengthBytes: [Int]) {
        var b = Array("GIF89a".utf8) + [1, 0, 1, 0, 0x80, 0, 0] + [UInt8](repeating: 0, count: 6)
        b += [0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0x80] + [UInt8](repeating: 0, count: 6) + [2, 2, 0x4C, 0x01, 0]
        b += [0x21, 0xFF, 0x0B] + Array("XMP DataXMP".utf8)
        var lengths: [Int] = []
        var chunk: [UInt8] = []
        func flush() {
            lengths.append(b.count)
            b += [UInt8(chunk.count)] + chunk
            chunk = []
        }
        for (k, c) in Array(xmp.utf8).enumerated() {
            if !chunk.isEmpty, cuts.contains(k) || chunk.count == 255 { flush() }
            chunk.append(c)
        }
        flush()
        return (b + [0, 0x3B], lengths)
    }

    // MARK: ISOBMFF и JPEG XL

    private static func be16(_ v: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v)] }

    static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        be32(8 + payload.count) + Array(type.utf8) + payload
    }

    static func fullBox(_ type: String, version: UInt8, _ payload: [UInt8]) -> [UInt8] {
        box(type, [version, 0, 0, 0] + payload)
    }

    /// AVIF: ftyp + meta(hdlr `pict`, iinf(infe v2: 1 `av01`, 2 `Exif`), iloc, [idat]) + mdat.
    /// Элемент Exif: `u32BE(6)`, "Exif\0\0", затем `exif`. Для `ilocVersion` 1/2 у элементов в mdat
    /// смещение делится на base_offset и extent_offset, у экстентов есть extent_index.
    /// `exifItems` > 1 — несколько Exif-элементов (ID 2, 3, …) на одном и том же экстенте.
    static func heif(exif: [UInt8], inIdat: Bool, ilocVersion: UInt8, exifItems: Int = 1) -> [UInt8] {
        precondition(ilocVersion <= 2 && !(inIdat && ilocVersion == 0))
        let v = Int(ilocVersion)
        let item = be32(6) + Array("Exif".utf8) + [0, 0] + exif
        let image: [UInt8] = [0xAA, 0xBB, 0xCC, 0xDD]
        let ftyp = box("ftyp", Array("avif".utf8) + be32(0) + Array("mif1avif".utf8))

        func number(_ n: Int) -> [UInt8] { v < 2 ? be16(n) : be32(n) }
        func location(id: Int, method: Int, base: Int, offset: Int, length: Int) -> [UInt8] {
            var e = number(id)
            if v > 0 { e += be16(method) }
            e += be16(0)                        // data_reference_index
            if v > 0 { e += be32(base) }
            e += be16(1)                        // extent_count
            if v > 0 { e += be32(0) }           // extent_index
            return e + be32(offset) + be32(length)
        }
        func meta(mdat: Int) -> [UInt8] {
            let hdlr = fullBox("hdlr", version: 0, be32(0) + Array("pict".utf8) + [UInt8](repeating: 0, count: 13))
            let exifIDs = 2..<(2 + exifItems)
            var infes = fullBox("infe", version: 2, be16(1) + be16(0) + Array("av01".utf8) + [0])
            for id in exifIDs { infes += fullBox("infe", version: 2, be16(id) + be16(0) + Array("Exif".utf8) + [0]) }
            let iinf = fullBox("iinf", version: 0, be16(1 + exifItems) + infes)
            var loc: [UInt8] = [0x44, v == 0 ? 0x00 : 0x44] + number(1 + exifItems)
            loc += v == 0 ? location(id: 1, method: 0, base: 0, offset: mdat, length: image.count)
                          : location(id: 1, method: 0, base: mdat, offset: 0, length: image.count)
            for id in exifIDs {
                if inIdat {
                    loc += location(id: id, method: 1, base: 0, offset: 0, length: item.count)
                } else {
                    loc += v == 0 ? location(id: id, method: 0, base: 0, offset: mdat + image.count, length: item.count)
                                  : location(id: id, method: 0, base: mdat, offset: image.count, length: item.count)
                }
            }
            let iloc = fullBox("iloc", version: ilocVersion, loc)
            return fullBox("meta", version: 0, hdlr + iinf + iloc + (inIdat ? box("idat", item) : []))
        }
        let mdat = ftyp.count + meta(mdat: 0).count + 8
        return ftyp + meta(mdat: mdat) + box("mdat", image + (inIdat ? [] : item))
    }

    static let canonUUID: [UInt8] = [0x85, 0xC0, 0xB6, 0x87, 0x82, 0x0F, 0x11, 0xE0,
                                     0x81, 0x11, 0xF4, 0xCE, 0x46, 0x2B, 0x6A, 0x48]

    static let mvhd = fullBox("mvhd", version: 0, [UInt8](repeating: 0, count: 96))

    /// CR3: ftyp `crx ` + moov(uuid Canon(CNCV, CMT1, CMT4 = `gpsIFD`), mvhd, `moov`) + mdat.
    static func cr3(gpsIFD: [UInt8], moov extra: [UInt8] = []) -> [UInt8] {
        let ftyp = box("ftyp", Array("crx ".utf8) + be32(1) + Array("crx isom".utf8))
        let canon = box("uuid", canonUUID + box("CNCV", Array("CanonCR3_001/00.09.00/00.00.00".utf8))
            + box("CMT1", tiff(gps: false)) + box("CMT4", gpsIFD))
        let moov = box("moov", canon + mvhd + extra)
        return ftyp + moov + box("mdat", [1, 2, 3, 4])
    }

    // MARK: Вложенные meta (последовательности, QuickTime)

    /// Бокс с произвольным 4-байтовым типом (индекс ключа в `ilst`, `©xyz`).
    static func box(_ type: [UInt8], _ payload: [UInt8]) -> [UInt8] {
        be32(8 + payload.count) + type + payload
    }

    static let xyzType: [UInt8] = [0xA9, 0x78, 0x79, 0x7A]   // ©xyz

    /// Последовательность изображений (как `.heics`): ftyp `msf1` + moov(mvhd + `moov`) + mdat.
    static func sequence(moov: [UInt8]) -> [UInt8] {
        box("ftyp", Array("msf1".utf8) + be32(0) + Array("msf1heic".utf8)) + box("moov", mvhd + moov)
            + box("mdat", [1, 2, 3, 4])
    }

    static func trak(_ children: [UInt8]) -> [UInt8] {
        box("trak", fullBox("tkhd", version: 0, [UInt8](repeating: 0, count: 80)) + children)
    }

    /// `meta` (hdlr `pict`) с одним Exif-элементом (ID 1) в `idat`: iloc версии 1, construction_method 1,
    /// поля offset/length по 4 байта, без base_offset и extent_index.
    static func exifItemMeta(exif: [UInt8]) -> [UInt8] {
        let item = be32(6) + Array("Exif".utf8) + [0, 0] + exif
        let hdlr = fullBox("hdlr", version: 0, be32(0) + Array("pict".utf8) + [UInt8](repeating: 0, count: 13))
        let iinf = fullBox("iinf", version: 0, be16(1) + fullBox("infe", version: 2, be16(1) + be16(0) + Array("Exif".utf8) + [0]))
        let iloc = fullBox("iloc", version: 1, [0x44, 0x00] + be16(1)
            + be16(1) + be16(1) + be16(0) + be16(1) + be32(0) + be32(item.count))
        return fullBox("meta", version: 0, hdlr + iinf + iloc + box("idat", item))
    }

    static let iso6709 = "+55.7558+037.6173+150.000/"

    /// Метаданные QuickTime: meta(hdlr `mdta`, keys, ilst). `values` — значение (UTF-8) для ключа с этим индексом
    /// (с 1). `versioned`: у meta есть version/flags (MP4), иначе нет (QuickTime).
    static func quickTimeMeta(keys: [String], values: [Int: String], versioned: Bool = false) -> [UInt8] {
        quickTimeMeta(rawKeys: keys.map { ("mdta", Array($0.utf8)) }, values: values, versioned: versioned)
    }

    /// То же, но у ключей своё пространство имён (4 символа) и имя в байтах: `("udta", xyzType)` — идентификатор
    /// AVFoundation `udta/©xyz`.
    static func quickTimeMeta(rawKeys: [(namespace: String, name: [UInt8])], values: [Int: String],
                              versioned: Bool = false) -> [UInt8] {
        let keys = rawKeys
        let hdlr = fullBox("hdlr", version: 0, be32(0) + Array("mdta".utf8) + [UInt8](repeating: 0, count: 13))
        var entries: [UInt8] = []
        for key in keys { entries += be32(8 + key.name.count) + Array(key.namespace.utf8) + key.name }
        var items: [UInt8] = []
        for (index, value) in values.sorted(by: { $0.key < $1.key }) {
            items += box(be32(index), box("data", be32(1) + be32(0) + Array(value.utf8)))
        }
        let body = hdlr + fullBox("keys", version: 0, be32(keys.count) + entries) + box("ilst", items)
        return versioned ? fullBox("meta", version: 0, body) : box("meta", body)
    }

    /// Классический `©xyz` из `udta`: u16 длина строки, u16 язык, строка.
    static func xyz(_ text: String) -> [UInt8] {
        box(xyzType, be16(text.utf8.count) + be16(0x15C7) + Array(text.utf8))
    }

    static let jxlSignature: [UInt8] = [0, 0, 0, 0x0C, 0x4A, 0x58, 0x4C, 0x20, 0x0D, 0x0A, 0x87, 0x0A]

    /// JPEG XL-контейнер: сигнатура + ftyp + `boxes` + jxlc.
    static func jxl(boxes: [[UInt8]]) -> [UInt8] {
        jxlSignature + box("ftyp", Array("jxl ".utf8) + be32(0) + Array("jxl ".utf8))
            + Array(boxes.joined()) + box("jxlc", [0xFF, 0x0A, 0x01, 0x02])
    }

    /// Бокс `Exif` (смещение TIFF 0 + `exif`) либо `brob` с тем же содержимым, сжатым Brotli.
    static func jxl(exif: [UInt8], brotli: Bool) -> [UInt8] {
        let payload = be32(0) + exif
        return jxl(boxes: [brotli ? box("brob", Array("Exif".utf8) + Self.brotli(payload)) : box("Exif", payload)])
    }

    static func brotli(_ src: [UInt8]) -> [UInt8] {
        var dst = [UInt8](repeating: 0, count: src.count + 1024)
        let n = compression_encode_buffer(&dst, dst.count, src, src.count, nil, COMPRESSION_BROTLI)
        precondition(n > 0, "Brotli-кодирование не удалось")
        return Array(dst[..<n])
    }
}
