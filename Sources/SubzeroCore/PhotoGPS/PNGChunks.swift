import Foundation

enum PNGChunks {
    private static let xmpKeyword = Array("XML:com.adobe.xmp".utf8)

    struct Chunk: Equatable {
        /// Начало поля длины.
        let start: Int
        /// Данные чанка; за ними 4 байта CRC (тип + данные).
        let data: Range<Int>
        var end: Int { data.upperBound + 4 }
    }

    /// Чанки от сигнатуры до IEND включительно. То, что после IEND, читатели PNG не разбирают, и здесь
    /// оно не разбирается: его видит только общий проход по файлу.
    static func chunks(_ bytes: [UInt8]) throws -> [Chunk] {
        var out: [Chunk] = []
        var pos = 8
        while pos < bytes.count {
            guard pos + 12 <= bytes.count else { throw GPSScrubError.malformed("PNG: обрезанный чанк") }
            let length = Int(try bytes.u32BE(at: pos))
            guard length <= bytes.count - pos - 12 else { throw GPSScrubError.malformed("PNG: чанк длиннее файла") }
            let chunk = Chunk(start: pos, data: (pos + 8)..<(pos + 8 + length))
            out.append(chunk)
            if bytes[(pos + 4)..<(pos + 8)].elementsEqual("IEND".utf8) { break }
            pos = chunk.end
        }
        return out
    }

    /// `eXIf` и несжатый XMP в `iTXt`; CRC изменённых чанков пересчитывается. Записи IFD всех `eXIf` идут в один
    /// бюджет `budget` на файл: исчерпание — `.malformed`.
    static func scrub(_ bytes: inout [UInt8], _ chunks: [Chunk], budget: inout Int) throws -> [GPSFinding] {
        var findings: [GPSFinding] = []
        for chunk in chunks {
            let type = bytes[(chunk.start + 4)..<(chunk.start + 8)]
            var changed = false
            if type.elementsEqual("eXIf".utf8) {
                let wiped = try TIFFGPS.wipe(&bytes, tiff: chunk.data.lowerBound, end: chunk.data.upperBound,
                                            budget: &budget)
                findings += wiped.map { GPSFinding(kind: .exif, offset: $0) }
                changed = !wiped.isEmpty
            } else if type.elementsEqual("iTXt".utf8) {
                changed = wipeXMP(&bytes, chunk.data, into: &findings)
            }
            if changed { try updateCRC(&bytes, chunk) }
        }
        return findings
    }

    /// Пересчитывает CRC чанков, в которых что-то отличается от `original` (байты до правок).
    static func updateCRCs(_ bytes: inout [UInt8], _ chunks: [Chunk], changedFrom original: Data) throws {
        let changed = original.withUnsafeBytes { raw in
            let o = raw.bindMemory(to: UInt8.self)
            return chunks.filter { c in !bytes[c.start..<c.end].elementsEqual(o[c.start..<c.end]) }
        }
        for chunk in changed { try updateCRC(&bytes, chunk) }
    }

    private static func updateCRC(_ bytes: inout [UInt8], _ chunk: Chunk) throws {
        try bytes.setU32(crc32(bytes[(chunk.start + 4)..<chunk.data.upperBound]), at: chunk.data.upperBound, .big)
    }

    /// iTXt: keyword\0, флаг сжатия, метод, ... Сжатые не трогаем. Возвращает, изменились ли байты.
    private static func wipeXMP(_ bytes: inout [UInt8], _ data: Range<Int>, into findings: inout [GPSFinding]) -> Bool {
        guard let nul = bytes[data].firstIndex(of: 0), nul + 1 < data.upperBound,
              bytes[data.lowerBound..<nul].elementsEqual(xmpKeyword),
              bytes[nul + 1] == 0 else { return false }
        let found = XMPGPS.wipe(&bytes, in: data)
        findings += found
        return found.contains { $0.kind == .xmp }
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
