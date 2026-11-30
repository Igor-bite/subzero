import Foundation

/// GIF: проход по блокам и под-блокам. XMP в Application Extension `XMP DataXMP` бывает двух видов:
/// по спецификации XMP — сырой пакет и 258-байтовый «магический хвост» (его затирает общий проход по файлу),
/// и в настоящих под-блоках, как пишет ImageIO: байты длины разрывают текст пакета, поэтому данные
/// собираются в непрерывный буфер, чистятся и пишутся обратно на свои места. Байты длины не трогаются.
enum GIFBlocks {
    private static let xmpID = Array("XMP DataXMP".utf8)
    /// 0x01, 0xFF, 0xFE, …, 0x01, 0x00 — хвост сырого пакета перед нулевым терминатором блока.
    private static let magicTrailer: [UInt8] = [0x01] + (0...255).reversed().map { UInt8($0) }
    /// Бюджет блоков и под-блоков на файл: проход и так линейный, это предохранитель.
    private static let maxBlocks = 1_000_000

    /// Затирает GPS в XMP, разбитом на под-блоки. Возвращает находки XMP с абсолютными смещениями в файле.
    /// Файл, кончающийся ровно на границе блока без завершающего `0x3B`, — просто конец файла, как и для
    /// других читателей. Обрезанный блок или неизвестный блок — `.malformed`.
    static func wipeXMP(_ bytes: inout [UInt8]) throws -> [GPSFinding] {
        guard bytes.count >= 13 else { throw GPSScrubError.malformed("GIF: заголовок обрезан") }
        var budget = maxBlocks
        var findings: [GPSFinding] = []
        var i = 13 + colorTableSize(bytes[10])
        while true {
            budget -= 1
            guard budget >= 0 else { throw GPSScrubError.malformed("GIF: слишком много блоков") }
            guard i < bytes.count else { return findings }
            switch bytes[i] {
            case 0x3B:
                return findings
            case 0x21:
                guard i + 1 < bytes.count else { throw GPSScrubError.malformed("GIF: расширение обрезано") }
                let isApp = bytes[i + 1] == 0xFF
                let blocks = try subBlocks(bytes, at: i + 2, &budget, collect: isApp)
                if isApp, let id = blocks.data.first, bytes[id].elementsEqual(xmpID),
                   !endsWithMagicTrailer(bytes, after: id.upperBound, terminator: blocks.end - 1) {
                    findings += wipeSplit(&bytes, blocks.data.dropFirst())
                }
                i = blocks.end
            case 0x2C:
                // 0x2C, x, y, ширина, высота (по 2 байта), флаги; затем локальная палитра и LZW min code size.
                guard i + 10 <= bytes.count else { throw GPSScrubError.malformed("GIF: дескриптор изображения обрезан") }
                i = try subBlocks(bytes, at: i + 10 + colorTableSize(bytes[i + 9]) + 1, &budget, collect: false).end
            default:
                throw GPSScrubError.malformed("GIF: неизвестный блок 0x\(String(bytes[i], radix: 16)) на \(i)")
            }
        }
    }

    private static func colorTableSize(_ flags: UInt8) -> Int {
        flags & 0x80 == 0 ? 0 : 3 << (Int(flags & 7) + 1)
    }

    /// Под-блоки с `start` до нулевой длины. `end` — индекс после терминатора; `data` — диапазоны данных (если `collect`).
    private static func subBlocks(_ b: [UInt8], at start: Int, _ budget: inout Int,
                                  collect: Bool) throws -> (end: Int, data: [Range<Int>]) {
        var data: [Range<Int>] = []
        var j = start
        while true {
            budget -= 1
            guard budget >= 0 else { throw GPSScrubError.malformed("GIF: слишком много блоков") }
            guard j < b.count else { throw GPSScrubError.malformed("GIF: под-блоки обрезаны") }
            let n = Int(b[j])
            if n == 0 { return (j + 1, data) }
            guard n < b.count - j else { throw GPSScrubError.malformed("GIF: под-блок обрезан на \(j)") }
            if collect { data.append((j + 1)..<(j + 1 + n)) }
            j += 1 + n
        }
    }

    /// Раскладка по спецификации XMP: перед терминатором стоит магический хвост, пакет лежит сплошным текстом.
    private static func endsWithMagicTrailer(_ b: [UInt8], after start: Int, terminator: Int) -> Bool {
        let from = terminator - magicTrailer.count
        return from >= start && b[from..<terminator].elementsEqual(magicTrailer)
    }

    /// Собирает данные под-блоков в буфер, чистит XMP и возвращает изменённые байты на их места в файле.
    private static func wipeSplit(_ bytes: inout [UInt8], _ parts: ArraySlice<Range<Int>>) -> [GPSFinding] {
        var map: [Int] = []
        for r in parts { map += r }
        var buf = map.map { bytes[$0] }
        let found = XMPGPS.wipe(&buf, in: 0..<buf.count)
        for (k, at) in map.enumerated() where buf[k] != bytes[at] { bytes[at] = buf[k] }
        return found.map { GPSFinding(kind: $0.kind, offset: map[$0.offset]) }
    }
}
