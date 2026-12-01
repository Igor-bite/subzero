import Foundation

/// Проход по всему файлу: ищет `FF E1 <len> "Exif\0\0"` + TIFF-заголовок и чистит GPS внутри найденного блока.
enum EmbeddedExif {
    private static let exifID: [UInt8] = [0x45, 0x78, 0x69, 0x66, 0, 0]
    /// Бюджет блоков на файл, дошедших до разбора TIFF: защита от подложенных файлов.
    private static let maxBlocks = 1024
    /// Бюджет записей IFD на файл, по всем блокам: без него каждый из `maxBlocks` блоков (а они могут
    /// перекрываться) читал бы до `TIFFGPS.maxEntries` записей.
    static let maxEntries = 2_000_000

    /// Блок, который не разбирается (`TIFFGPS.wipe` бросает), не трогается: чистильщик не пишет в то, что
    /// не проверил. Но и молча не пропускается: если нестрогое чтение IFD0 не доказывает, что GPSInfo в нём нет,
    /// блок попадает в находки как `.unparsed` (смещение TIFF-заголовка) — ImageIO может прочитать в нём GPS.
    /// Затёртые GPS IFD — находки `.exif`. Бросает `.malformed`, если блоков с валидной TIFF-магией или прочитанных
    /// записей IFD больше бюджета на файл.
    static func wipeAll(_ bytes: inout [UInt8]) throws -> [GPSFinding] {
        var entriesLeft = maxEntries
        return try wipeAll(&bytes, budget: &entriesLeft)
    }

    /// То же с бюджетом записей вызывающего: он делится с другими разборами Exif того же файла (чанки `eXIf`,
    /// TIFF верхнего уровня), так что их сумма с общим проходом не больше `maxEntries` на файл.
    static func wipeAll(_ bytes: inout [UInt8], budget entriesLeft: inout Int) throws -> [GPSFinding] {
        var findings: [GPSFinding] = []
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
            let tiff = i + 10
            let end = min(bytes.count, i + 2 + Int(length))
            do {
                findings += try TIFFGPS.wipe(&bytes, tiff: tiff, end: end, budget: &entriesLeft)
                    .map { GPSFinding(kind: .exif, offset: $0) }
            } catch {
                guard entriesLeft >= 0 else { throw GPSScrubError.malformed("too many IFD entries in embedded Exif") }
                if !TIFFGPS.ifd0LacksGPS(bytes, tiff: tiff, end: end) {
                    findings.append(GPSFinding(kind: .unparsed, offset: tiff))
                }
            }
        }
        return findings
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
