import Foundation

/// Проход по всему файлу: ищет `FF E1 <len> "Exif\0\0"` + TIFF-заголовок и чистит GPS внутри найденного блока.
enum EmbeddedExif {
    private static let exifID: [UInt8] = [0x45, 0x78, 0x69, 0x66, 0, 0]
    /// Бюджет блоков на файл, дошедших до разбора TIFF: защита от подложенных файлов.
    private static let maxBlocks = 1024

    /// Ошибки разбора внутри блока проглатываются (сигнатура может быть ложной); `TIFFGPS.wipe`
    /// при ошибке ничего не пишет. Возвращает абсолютные смещения затёртых GPS IFD.
    /// Бросает `.malformed`, если блоков с валидной TIFF-магией больше бюджета.
    static func wipeAll(_ bytes: inout [UInt8]) throws -> [Int] {
        var offsets: [Int] = []
        var blocks = 0
        var i = 0
        while i + 10 + 8 <= bytes.count {
            defer { i += 1 }
            guard bytes[i] == 0xFF, bytes[i + 1] == 0xE1,
                  bytes[(i + 4)..<(i + 10)].elementsEqual(exifID),
                  let length = try? bytes.u16(at: i + 2, .big), length >= 8,
                  isTIFFMagic(bytes, at: i + 10) else { continue }
            blocks += 1
            guard blocks <= maxBlocks else { throw GPSScrubError.malformed("too many embedded Exif blocks") }
            let end = min(bytes.count, i + 2 + Int(length))
            if let wiped = try? TIFFGPS.wipe(&bytes, tiff: i + 10, end: end) { offsets += wiped }
        }
        return offsets
    }

    private static func isTIFFMagic(_ b: [UInt8], at: Int) -> Bool {
        let order: ByteOrder
        switch (b[at], b[at + 1]) {
        case (0x49, 0x49): order = .little
        case (0x4D, 0x4D): order = .big
        default: return false
        }
        guard let magic = try? b.u16(at: at + 2, order) else { return false }
        return [42, 43, 0x4F52, 0x5352, 0x0055].contains(magic)
    }
}
