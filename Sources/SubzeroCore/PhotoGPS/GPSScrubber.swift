import Foundation

public struct GPSFinding: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case exif, xmp
        /// QuickTime location text, blanked with spaces: the `ilst` value of a `keys` entry named `…location.ISO6709`
        /// a `udta/©xyz` key, or of a `©xyz` item, or a classic `©xyz` string in `udta`.
        case location
        /// GPS may be present, but the structure could not be parsed, so nothing there was wiped: an Exif block
        /// whose TIFF does not walk while its IFD0 may point at GPS, an XMP packet that does not parse while
        /// its bytes hold a GPS-like name, or an ISOBMFF structure nested in `moov` (`trak`, `udta`, `meta`, `©xyz`)
        /// that does not parse while its bytes hold an `Exif` item type, an ISO 6709 key or `©xyz`.
        /// Counts as GPS: a file with such a finding is never reported clean.
        case unparsed
    }
    public let kind: Kind
    /// Абсолютное смещение в файле.
    public let offset: Int
}

public struct GPSScrubResult: Equatable, Sendable {
    public let data: Data
    /// Пусто — `data` равен входным данным. `.unparsed` в `data` остаётся: такой результат не чистый.
    public let findings: [GPSFinding]
}

public enum PhotoContainer: Equatable, Sendable {
    case jpeg, png, webp, gif, tiff, raf, isobmff, jxlContainer, jxlCodestream
}

public enum GPSScrubber {
    public static func container(of data: Data) -> PhotoContainer? {
        let b = [UInt8](data.prefix(16))
        func has(_ prefix: [UInt8], at: Int = 0) -> Bool {
            b.count >= at + prefix.count && Array(b[at..<(at + prefix.count)]) == prefix
        }
        func ascii(_ s: String) -> [UInt8] { Array(s.utf8) }

        if has([0xFF, 0xD8, 0xFF]) { return .jpeg }
        if has([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return .png }
        if has(ascii("RIFF")) && has(ascii("WEBP"), at: 8) { return .webp }
        if has(ascii("GIF87a")) || has(ascii("GIF89a")) { return .gif }
        if has(ascii("FUJIFILMCCD-RAW")) { return .raf }
        if has([0x00, 0x00, 0x00, 0x0C, 0x4A, 0x58, 0x4C, 0x20, 0x0D, 0x0A, 0x87, 0x0A]) { return .jxlContainer }
        if has([0xFF, 0x0A]) { return .jxlCodestream }
        if has(ascii("ftyp"), at: 4) { return .isobmff }
        if b.count >= 4 {
            let big: Bool
            switch (b[0], b[1]) {
            case (0x49, 0x49): big = false
            case (0x4D, 0x4D): big = true
            default: return nil
            }
            let magic = big ? UInt16(b[2]) << 8 | UInt16(b[3]) : UInt16(b[3]) << 8 | UInt16(b[2])
            if [42, 43, 0x4F52, 0x5352, 0x0055].contains(magic) { return .tiff }
        }
        return nil
    }

    /// Findings of `scrub`, `.unparsed` included: any finding means the file may carry GPS.
    public static func detect(_ data: Data) throws -> [GPSFinding] {
        try scrub(data).findings
    }

    /// Только поиск, для контейнеров без своего разбора (PSD, BMP…): встроенные Exif-блоки и XMP по всему файлу,
    /// как общий проход в `scrub` (тот же бюджет блоков), вместе с `.unparsed`. Например, исходный JPEG
    /// смарт-объекта в PSD.
    public static func detectEmbedded(_ data: Data) throws -> [GPSFinding] {
        var bytes = [UInt8](data)
        var budget = EmbeddedExif.maxEntries
        return unique(try sweep(&bytes, budget: &budget))
    }

    public static func scrub(_ data: Data) throws -> GPSScrubResult {
        guard let container = container(of: data) else { throw GPSScrubError.unsupported }
        var bytes = [UInt8](data)   // работаем на копии: при ошибке частично затёртое не возвращается
        var findings: [GPSFinding] = []
        // Бюджет записей IFD на файл: общий у всех разборов Exif (TIFF верхнего уровня, чанки `eXIf`/`EXIF`)
        // и общего прохода.
        var budget = EmbeddedExif.maxEntries

        switch container {
        case .jpeg, .raf:
            findings = try sweep(&bytes, budget: &budget)
        case .gif:
            // Сначала XMP в под-блоках (байты длины не трогаются), затем общий проход: пакет по спецификации XMP
            // лежит сплошным текстом. Затёртое первым проходом второй не видит; повторы убираются ниже.
            findings = try GIFBlocks.wipeXMP(&bytes) + xmpSweep(&bytes)
        case .tiff:
            let wiped = try TIFFGPS.wipe(&bytes, tiff: 0, end: bytes.count, budget: &budget)
            findings = wiped.map { GPSFinding(kind: .exif, offset: $0) } + (try sweep(&bytes, budget: &budget))
        case .png:
            // Чанки до IEND, затем общий проход по всему файлу: Exif и XMP в прочих чанках и после IEND.
            // Чанкам, которые он изменил, пересчитывается CRC.
            let chunks = try PNGChunks.chunks(bytes)
            findings = try PNGChunks.scrub(&bytes, chunks, budget: &budget)
            let swept = try sweep(&bytes, budget: &budget)
            if swept.contains(where: { $0.kind != .unparsed }) {
                try PNGChunks.updateCRCs(&bytes, chunks, changedFrom: data)
            }
            findings += swept
        case .webp:
            findings = try WebPChunks.scrub(&bytes, budget: &budget)
        case .jxlCodestream:
            break
        case .isobmff where ISOBMFF.isCR3(bytes):
            // CR3 — RAW со встроенными JPEG-превью: после CMT4 и meta, как у TIFF-RAW и RAF, EmbeddedExif + XMP.
            findings = try ISOBMFF.scrubCR3(&bytes)
            findings += try ISOBMFF.scrubMetas(&bytes)
            findings += try sweep(&bytes, budget: &budget)
        case .isobmff:
            // Exif-элементы и координаты QuickTime во всех meta (и вложенных в moov), затем общий проход:
            // JPEG-элементы (превью) со своим Exif и XMP.
            findings = try ISOBMFF.scrubMetas(&bytes)
            findings += try sweep(&bytes, budget: &budget)
        case .jxlContainer:
            let r = try JXLBoxes.scrub(bytes)
            bytes = r.bytes
            findings = r.findings + xmpSweep(&bytes)
        }
        findings = unique(findings)
        return GPSScrubResult(data: findings.isEmpty ? data : Data(bytes), findings: findings)
    }

    /// EmbeddedExif + XMP по всему файлу.
    private static func sweep(_ bytes: inout [UInt8], budget: inout Int) throws -> [GPSFinding] {
        try EmbeddedExif.wipeAll(&bytes, budget: &budget) + xmpSweep(&bytes)
    }

    private static func xmpSweep(_ bytes: inout [UInt8]) -> [GPSFinding] {
        XMPGPS.wipe(&bytes, in: 0..<bytes.count)
    }

    /// Без повторов, по смещению: один и тот же пакет могут найти и разбор контейнера, и общий проход.
    private static func unique(_ findings: [GPSFinding]) -> [GPSFinding] {
        Set(findings).sorted { ($0.offset, $0.kind.rank) < ($1.offset, $1.kind.rank) }
    }
}

private extension GPSFinding.Kind {
    var rank: Int {
        switch self {
        case .exif: 0
        case .xmp: 1
        case .location: 2
        case .unparsed: 3
        }
    }
}
