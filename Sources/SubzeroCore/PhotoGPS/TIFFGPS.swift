import Foundation

/// Затирает GPS IFD внутри TIFF-структуры на месте, не меняя длину данных.
enum TIFFGPS {
    private static let gpsInfoTag: UInt16 = 0x8825
    private static let subIFDsTag: UInt16 = 0x014A
    /// Бюджет прочитанных записей на вызов `wipe`, по всем IFD, включая GPS IFD, и элементов таблиц SubIFDs:
    /// подложенный файл может направить много указателей в перекрывающиеся GPS IFD (каждая запись стоит диапазона
    /// на затирание) или много записей SubIFDs в одну таблицу из нулей (каждая стоит обхода таблицы).
    static let maxEntries = 200_000
    /// Предохранитель: всего IFD на вызов (цепочка, SubIFD, GPS IFD).
    static let maxIFDs = 4096
    /// Предел указателей в одной таблице SubIFDs: в реальных файлах их единицы.
    static let maxSubIFDs = 64
    /// Известные теги GPS IFD без позиции: версия (0), время (7), спутники (8), статус (9), режим измерения (0x0A), DOP (0x0B),
    /// скорость и курс (0x0C–0x0F), направление снимка (0x10, 0x11), датум (0x12), метод обработки (0x1B),
    /// дата (0x1D), дифференциальная поправка (0x1E), погрешность (0x1F). GPS IFD только с ними (как у камер без
    /// GPS-модуля) — не GPS: не затирается и не находка. Любой другой тег, неизвестные тоже, считается позиционным
    /// (fail-closed, как на стороне ImageIO): координаты под нестандартными номерами не пропускаются.
    static let nonPositionTags: Set<UInt16> = [0, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x11, 0x12,
                                                0x1B, 0x1D, 0x1E, 0x1F]

    /// - Parameters:
    ///   - tiff: смещение TIFF-заголовка; все смещения внутри TIFF отсчитываются от него.
    ///   - end: граница данных (не включительно); ничего за ней не читается и не пишется.
    ///   - ifd0IsGPS: IFD0 сам является GPS IFD (CR3 `CMT4`).
    /// - Returns: абсолютные смещения затёртых GPS IFD (только с позиционными или неизвестными тегами, см. `nonPositionTags`).
    /// - Important: двухфазно: сначала валидируется вся структура и собираются диапазоны,
    ///   затем они затираются. Если функция бросает, `bytes` не изменён.
    static func wipe(_ bytes: inout [UInt8], tiff start: Int, end: Int,
                     ifd0IsGPS: Bool = false) throws -> [Int] {
        var budget = maxEntries
        return try wipe(&bytes, tiff: start, end: end, ifd0IsGPS: ifd0IsGPS, budget: &budget)
    }

    /// То же, с бюджетом вызывающего (например, на все Exif-блоки файла): вызов читает не больше
    /// `min(maxEntries, budget)` записей, и `budget` уменьшается на прочитанное, даже если вызов бросает.
    /// Отрицательный `budget` после вызова значит, что вызов упёрся в бюджет вызывающего.
    static func wipe(_ bytes: inout [UInt8], tiff start: Int, end: Int,
                     ifd0IsGPS: Bool = false, budget: inout Int) throws -> [Int] {
        guard start >= 0, start <= end, end <= bytes.count else {
            throw GPSScrubError.malformed("TIFF вне границ данных")
        }
        guard end - start >= 8 else { throw GPSScrubError.malformed("TIFF короче заголовка") }

        let order: ByteOrder
        switch (bytes[start], bytes[start + 1]) {
        case (0x49, 0x49): order = .little
        case (0x4D, 0x4D): order = .big
        default: throw GPSScrubError.malformed("нет TIFF-заголовка")
        }
        switch try bytes.u16(at: start + 2, order) {
        case 42, 0x4F52, 0x5352, 0x0055: break   // TIFF, ORF (IIRO/MMOR/IIRS), RW2
        case 43: throw GPSScrubError.unsupported  // BigTIFF
        default: throw GPSScrubError.malformed("неизвестная магия TIFF")
        }

        var walker = Walker(start: start, end: end, order: order, limit: min(maxEntries, budget))
        defer { budget -= walker.entriesRead }
        let ifd0 = Int(try bytes.u32(at: start + 4, order))
        if ifd0IsGPS {
            try walker.wipeGPSIFD(&bytes, at: ifd0)
        } else {
            try walker.walkChain(&bytes, from: ifd0)
        }
        for r in walker.mergedRanges() { try bytes.zero(r) }
        return walker.wiped
    }

    /// Нестрогое чтение для обнаружения: `true`, только если записи IFD0 читаются в пределах `[tiff, end)`
    /// и среди них нет GPSInfo (0x8825). Указатель на следующий IFD и значения записей не проверяются.
    static func ifd0LacksGPS(_ b: [UInt8], tiff: Int, end: Int) -> Bool {
        guard tiff >= 0, end <= b.count, end - tiff >= 8 else { return false }
        let order: ByteOrder
        switch (b[tiff], b[tiff + 1]) {
        case (0x49, 0x49): order = .little
        case (0x4D, 0x4D): order = .big
        default: return false
        }
        // BigTIFF устроен иначе (8-байтовые смещения, 20-байтовые записи): ничего не доказывает.
        guard let magic = try? b.u16(at: tiff + 2, order), magic != 43,
              let ifd0 = try? Int(b.u32(at: tiff + 4, order)) else { return false }
        let abs = tiff + ifd0
        guard abs <= end - 2, let count = try? Int(b.u16(at: abs, order)), 12 * count <= end - abs - 2 else { return false }
        return (0..<count).allSatisfy { (try? b.u16(at: abs + 2 + 12 * $0, order)) != gpsInfoTag }
    }

    private struct Walker {
        let start: Int
        let end: Int
        let order: ByteOrder
        var visited = Set<Int>()
        var wiped: [Int] = []
        /// Диапазоны, которые будут затёрты после успешной валидации всей структуры.
        var toZero: [Range<Int>] = []
        var gpsSeen = Set<Int>()
        /// Прочитано IFD и записей в них, вместе с элементами таблиц SubIFDs (см. `maxIFDs`, `maxEntries`).
        var ifds = 0
        var entriesRead = 0
        /// Предел `entriesRead`, не больше `maxEntries`.
        let limit: Int

        init(start: Int, end: Int, order: ByteOrder, limit: Int) {
            self.start = start
            self.end = end
            self.order = order
            self.limit = limit
        }

        /// Проверяет, что `[at, at + length)` внутри `[start, end]`; возвращает `at`.
        @discardableResult
        func require(_ at: Int, _ length: Int) throws -> Int {
            guard at >= start, length >= 0, at <= end, length <= end - at else {
                throw GPSScrubError.malformed("значение вне границ TIFF")
            }
            return at
        }

        /// Число записей и абсолютное начало их блока; nil, если IFD вместе с указателем
        /// на следующий не помещается в TIFF.
        func directory(_ b: [UInt8], at ifd: Int) -> (count: Int, entries: Int)? {
            let abs = start + ifd
            guard ifd >= 0, abs <= end - 2, let count = try? Int(b.u16(at: abs, order)),
                  2 + 12 * count + 4 <= end - abs
            else { return nil }
            return (count, abs + 2)
        }

        func header(_ b: [UInt8], ifd: Int) throws -> (count: Int, entries: Int) {
            guard let dir = directory(b, at: ifd) else { throw GPSScrubError.malformed("IFD вне границ TIFF") }
            return dir
        }

        /// Учитывает прочитанный IFD и его записи в бюджетах.
        mutating func charge(entries count: Int) throws {
            ifds += 1
            guard ifds <= TIFFGPS.maxIFDs else { throw GPSScrubError.malformed("слишком много IFD") }
            try charge(reads: count)
        }

        /// Учитывает `count` прочитанных записей IFD или элементов таблицы SubIFDs.
        mutating func charge(reads count: Int) throws {
            entriesRead += count
            guard entriesRead <= limit else { throw GPSScrubError.malformed("слишком много записей IFD") }
        }

        /// IFD0 обязан читаться. Плохой указатель на следующий IFD (за границей, цикл) и цепочка длиннее
        /// `maxIFDs` заканчивают обход без ошибки: дальше не пройдёт и другой читатель.
        mutating func walkChain(_ b: inout [UInt8], from first: Int) throws {
            var next = first
            while next != 0, ifds < TIFFGPS.maxIFDs, visited.insert(next).inserted {
                let dir: (count: Int, entries: Int)
                if next == first {
                    dir = try header(b, ifd: next)
                } else if let found = directory(b, at: next) {
                    dir = found
                } else {
                    return
                }
                try charge(entries: dir.count)
                try scanEntries(&b, count: dir.count, entries: dir.entries, followSubIFDs: true)
                next = Int(try b.u32(at: dir.entries + 12 * dir.count, order))
            }
        }

        mutating func scanEntries(_ b: inout [UInt8], count: Int, entries: Int, followSubIFDs: Bool) throws {
            var sawGPS = false
            for i in 0..<count {
                let e = entries + 12 * i
                let tag = try b.u16(at: e, order)
                let type = try b.u16(at: e + 2, order)
                let n = Int(try b.u32(at: e + 4, order))
                switch tag {
                case gpsInfoTag:
                    guard !sawGPS else { throw GPSScrubError.malformed("два указателя GPSInfo в одном IFD") }
                    sawGPS = true
                    guard (type == 4 || type == 13), n == 1 else {
                        throw GPSScrubError.malformed("некорректная запись GPSInfo")
                    }
                    let gps = Int(try b.u32(at: e + 8, order))
                    if gps != 0 { try wipeGPSIFD(&b, at: gps) }
                case subIFDsTag where followSubIFDs:
                    guard type == 4 || type == 13 else {
                        throw GPSScrubError.malformed("некорректная запись SubIFDs")
                    }
                    guard n <= TIFFGPS.maxSubIFDs else { throw GPSScrubError.malformed("слишком много SubIFD") }
                    let table = n == 1 ? e + 8 : start + Int(try b.u32(at: e + 8, order))
                    try require(table, 4 * n)
                    // Таблица читается целиком, и нулевые указатели тоже: она идёт в бюджет до обхода.
                    try charge(reads: n)
                    for k in 0..<n {
                        let sub = Int(try b.u32(at: table + 4 * k, order))
                        if sub == 0 { continue }
                        guard visited.insert(sub).inserted else {
                            throw GPSScrubError.malformed("цикл в SubIFD")
                        }
                        let (c, en) = try header(b, ifd: sub)
                        try charge(entries: c)
                        try scanEntries(&b, count: c, entries: en, followSubIFDs: false)
                    }
                default: break
                }
            }
        }

        /// Затирает GPS IFD. Возвращает `false`, если он уже пуст или в нём только известные непозиционные теги (`nonPositionTags`):
        /// такой проверяется так же строго, но не трогается.
        @discardableResult
        mutating func wipeGPSIFD(_ b: inout [UInt8], at ifd: Int) throws -> Bool {
            let (count, entries) = try header(b, ifd: ifd)
            guard count > 0, gpsSeen.insert(ifd).inserted else { return false }
            try charge(entries: count)
            var values: [Range<Int>] = []
            var position = false
            for i in 0..<count {
                let e = entries + 12 * i
                if !TIFFGPS.nonPositionTags.contains(try b.u16(at: e, order)) { position = true }
                let type = Int(try b.u16(at: e + 2, order))
                let n = Int(try b.u32(at: e + 4, order))
                let size = try typeSize(type) * n   // n < 2^32, размер < 2^35: не переполняется
                if size > 4 {
                    let at = start + Int(try b.u32(at: e + 8, order))
                    try require(at, size)
                    values.append(at..<at + size)
                }
            }
            guard position else { return false }
            toZero += values
            toZero.append(start + ifd..<entries + 12 * count + 4)
            wiped.append(start + ifd)
            return true
        }

        /// `toZero`, отсортированные и слитые: перекрывающиеся значения затираются один раз,
        /// так что запись не дороже размера данных.
        func mergedRanges() -> [Range<Int>] {
            var out: [Range<Int>] = []
            for r in toZero.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                if let last = out.last, r.lowerBound <= last.upperBound {
                    out[out.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
                } else {
                    out.append(r)
                }
            }
            return out
        }

        func typeSize(_ type: Int) throws -> Int {
            switch type {
            case 1, 2, 6, 7: return 1
            case 3, 8: return 2
            case 4, 9, 11, 13: return 4
            case 5, 10, 12: return 8
            default: throw GPSScrubError.malformed("неизвестный тип TIFF: \(type)")
            }
        }
    }
}
