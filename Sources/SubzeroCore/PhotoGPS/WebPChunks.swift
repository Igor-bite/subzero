import Foundation

enum WebPChunks {
    /// Записи IFD всех чанков `EXIF` идут в один бюджет `budget` на файл: исчерпание — `.malformed`.
    static func scrub(_ bytes: inout [UInt8], budget: inout Int) throws -> [GPSFinding] {
        var findings: [GPSFinding] = []
        var pos = 12
        while pos < bytes.count {
            guard pos + 8 <= bytes.count else { throw GPSScrubError.malformed("WebP: обрезанный чанк") }
            let type = String(decoding: bytes[pos..<(pos + 4)], as: UTF8.self)
            let size = Int(try bytes.u32(at: pos + 4, .little))
            guard size <= bytes.count - pos - 8 else { throw GPSScrubError.malformed("WebP: чанк длиннее файла") }
            let data = (pos + 8)..<(pos + 8 + size)

            if type == "EXIF" {
                let prefix: [UInt8] = [0x45, 0x78, 0x69, 0x66, 0, 0]
                let hasPrefix = size >= 6 && bytes[data.lowerBound..<(data.lowerBound + 6)].elementsEqual(prefix)
                let start = data.lowerBound + (hasPrefix ? 6 : 0)
                let wiped = try TIFFGPS.wipe(&bytes, tiff: start, end: data.upperBound, budget: &budget)
                findings += wiped.map { GPSFinding(kind: .exif, offset: $0) }
            } else if type == "XMP " {
                findings += XMPGPS.wipe(&bytes, in: data)
            }
            pos = data.upperBound + (size & 1)   // выравнивание до чётного
        }
        return findings
    }
}
