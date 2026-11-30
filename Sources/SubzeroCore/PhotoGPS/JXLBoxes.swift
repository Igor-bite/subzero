import Compression
import Foundation

/// Верхнеуровневые боксы контейнера JPEG XL. `Exif` чистится на месте; `brob` с внутренним типом
/// `Exif` или `xml ` распаковывается и, если в нём нашёлся GPS, заменяется несжатым боксом того же
/// внутреннего типа. Это единственное место, где длина файла меняется: в контейнере JXL нет
/// абсолютных смещений между боксами. Остальные боксы копируются как есть.
enum JXLBoxes {
    /// Предел распакованного содержимого всех `brob` в файле вместе.
    static let maxDecoded = 16 << 20

    static func scrub(_ b: [UInt8]) throws -> (bytes: [UInt8], findings: [GPSFinding]) {
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        var findings: [GPSFinding] = []
        var budget = maxDecoded
        for box in try ISOBMFF.boxes(b, in: 0..<b.count) {
            let base = out.count
            switch box.type {
            case "Exif":
                out += b[box.start..<box.end]
                let shift = base - box.start
                findings += try ISOBMFF.wipeExifPayload(&out, (box.payload + shift)..<(box.end + shift))
            case "brob":
                let unpacked = try unpackWithGPS(b, box, budget: &budget)
                if let (inner, content, found) = unpacked, found.contains(where: { $0.kind != .unparsed }) {
                    out += withUnsafeBytes(of: UInt32(8 + content.count).bigEndian, Array.init) + inner + content
                    findings += found.map { GPSFinding(kind: $0.kind, offset: base + 8 + $0.offset) }
                } else {
                    // Ничего не затёрто: бокс остаётся сжатым, сломанный XMP в нём — находка на месте бокса.
                    out += b[box.start..<box.end]
                    if unpacked != nil { findings.append(GPSFinding(kind: .unparsed, offset: base)) }
                }
            default:
                out += b[box.start..<box.end]
            }
        }
        return (out, findings)
    }

    /// Распакованное и вычищенное содержимое `brob` с `Exif`/`xml ` — только если нашлось что-то (затёртое
    /// или `.unparsed`). Смещения находок — внутри `content`. Распакованный объём вычитается из `budget`.
    private static func unpackWithGPS(_ b: [UInt8], _ box: ISOBMFF.Box, budget: inout Int) throws
        -> (inner: [UInt8], content: [UInt8], findings: [GPSFinding])? {
        guard box.end - box.payload >= 4 else { throw GPSScrubError.malformed("JXL: brob без внутреннего типа") }
        let inner = Array(b[box.payload..<(box.payload + 4)])
        let isExif = inner.elementsEqual("Exif".utf8)
        guard isExif || inner.elementsEqual("xml ".utf8) else { return nil }

        var content = try brotliDecode(b[(box.payload + 4)..<box.end], limit: budget)
        budget -= content.count
        let found = isExif
            ? try ISOBMFF.wipeExifPayload(&content, 0..<content.count)
            : XMPGPS.wipe(&content, in: 0..<content.count)
        return found.isEmpty ? nil : (inner, content, found)
    }

    /// Распаковывает поток Brotli целиком. Ошибка, обрыв, байты после конца потока
    /// или результат больше `limit` байт → `.compressedMetadata`.
    static func brotliDecode(_ src: ArraySlice<UInt8>, limit: Int) throws -> [UInt8] {
        guard !src.isEmpty else { throw GPSScrubError.compressedMetadata }
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_BROTLI) == COMPRESSION_STATUS_OK else {
            throw GPSScrubError.compressedMetadata
        }
        defer { compression_stream_destroy(stream) }

        let chunk = 64 << 10
        var buffer = [UInt8](repeating: 0, count: chunk)
        var out: [UInt8] = []
        var status = COMPRESSION_STATUS_OK
        try src.withUnsafeBufferPointer { input in
            stream.pointee.src_ptr = input.baseAddress!
            stream.pointee.src_size = input.count
            repeat {
                let pending = stream.pointee.src_size
                status = buffer.withUnsafeMutableBufferPointer { dst in
                    stream.pointee.dst_ptr = dst.baseAddress!
                    stream.pointee.dst_size = dst.count
                    return compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                }
                let produced = chunk - stream.pointee.dst_size
                guard produced <= limit - out.count else { throw GPSScrubError.compressedMetadata }
                out += buffer[..<produced]
                // Ни ввода, ни вывода — поток застрял.
                if status == COMPRESSION_STATUS_OK, produced == 0, stream.pointee.src_size == pending {
                    throw GPSScrubError.compressedMetadata
                }
            } while status == COMPRESSION_STATUS_OK
        }
        guard status == COMPRESSION_STATUS_END, stream.pointee.src_size == 0 else {
            throw GPSScrubError.compressedMetadata
        }
        return out
    }
}
