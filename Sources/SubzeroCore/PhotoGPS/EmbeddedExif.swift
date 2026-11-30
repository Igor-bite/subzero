import Foundation

/// Проход по всему файлу: ищет `FF E1 <len> "Exif\0\0"` + TIFF-заголовок и чистит GPS внутри найденного блока.
enum EmbeddedExif {
    private static let exifID: [UInt8] = [0x45, 0x78, 0x69, 0x66, 0, 0]

    /// Ошибки разбора внутри блока проглатываются (сигнатура может быть ложной);
    /// при ошибке блок возвращается к исходным байтам. Возвращает абсолютные смещения затёртых GPS IFD.
    static func wipeAll(_ bytes: inout [UInt8]) -> [Int] {
        var offsets: [Int] = []
        var i = 0
        while i + 10 + 8 <= bytes.count {
            defer { i += 1 }
            guard bytes[i] == 0xFF, bytes[i + 1] == 0xE1,
                  bytes[(i + 4)..<(i + 10)].elementsEqual(exifID),
                  let length = try? bytes.u16(at: i + 2, .big), length >= 8 else { continue }
            let end = min(bytes.count, i + 2 + Int(length))
            // TIFFGPS пишет только внутри tiff..<end; при ошибке (возможно, после частичной записи)
            // возвращаем окно блока — O(размер блока), а не O(размер файла).
            let window = (i + 10)..<end
            let saved = Array(bytes[window])
            if let wiped = try? TIFFGPS.wipe(&bytes, tiff: window.lowerBound, end: end) {
                offsets += wiped
            } else {
                bytes.replaceSubrange(window, with: saved)
            }
        }
        return offsets
    }
}
