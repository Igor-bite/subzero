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

    static func jpeg(exif: [UInt8]?, xmp: String?) -> [UInt8] {
        var b: [UInt8] = [0xFF, 0xD8]
        if let exif { b += app1(Array("Exif".utf8) + [0, 0] + exif) }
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

    static func gif(xmp: String?) -> [UInt8] {
        var b = Array("GIF89a".utf8) + [1, 0, 1, 0, 0, 0, 0]
        if let xmp { b += [0x21, 0xFF, 0x0B] + Array("XMP DataXMP".utf8) + Array(xmp.utf8) + [0] }
        return b + [0x3B]
    }
}
