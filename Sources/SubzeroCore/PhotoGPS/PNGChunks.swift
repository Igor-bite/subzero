import Foundation

enum PNGChunks {
    private static let xmpKeyword = Array("XML:com.adobe.xmp".utf8)

    static func scrub(_ bytes: inout [UInt8]) throws -> [GPSFinding] {
        var findings: [GPSFinding] = []
        var pos = 8
        while pos < bytes.count {
            guard pos + 12 <= bytes.count else { throw GPSScrubError.malformed("PNG: обрезанный чанк") }
            let length = Int(try bytes.u32BE(at: pos))
            guard length <= bytes.count - pos - 12 else { throw GPSScrubError.malformed("PNG: чанк длиннее файла") }
            let type = Array(bytes[(pos + 4)..<(pos + 8)])
            let data = (pos + 8)..<(pos + 8 + length)
            var changed = false

            if type == Array("eXIf".utf8) {
                let wiped = try TIFFGPS.wipe(&bytes, tiff: data.lowerBound, end: data.upperBound)
                findings += wiped.map { GPSFinding(kind: .exif, offset: $0) }
                changed = !wiped.isEmpty
            } else if type == Array("iTXt".utf8) {
                changed = wipeXMP(&bytes, data, into: &findings)
            }
            if changed {
                let crc = crc32(bytes[(pos + 4)..<data.upperBound])
                try bytes.setU32(crc, at: data.upperBound, .big)
            }
            pos = data.upperBound + 4
        }
        return findings
    }

    /// iTXt: keyword\0, флаг сжатия, метод, ... Сжатые не трогаем.
    private static func wipeXMP(_ bytes: inout [UInt8], _ data: Range<Int>, into findings: inout [GPSFinding]) -> Bool {
        guard let nul = bytes[data].firstIndex(of: 0), nul + 1 < data.upperBound,
              bytes[data.lowerBound..<nul].elementsEqual(xmpKeyword),
              bytes[nul + 1] == 0 else { return false }
        let wiped = XMPGPS.wipe(&bytes, in: data)
        findings += wiped.map { GPSFinding(kind: .xmp, offset: $0) }
        return !wiped.isEmpty
    }

    private static let table: [UInt32] = (0..<256).map { n in
        (0..<8).reduce(UInt32(n)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    }

    static func crc32<C: Collection>(_ bytes: C) -> UInt32 where C.Element == UInt8 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in bytes { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }
}
