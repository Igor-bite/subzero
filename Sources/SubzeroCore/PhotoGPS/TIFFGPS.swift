import Foundation

/// Затирает GPS IFD внутри TIFF-структуры на месте, не меняя длину данных.
enum TIFFGPS {
    private static let gpsInfoTag: UInt16 = 0x8825
    private static let subIFDsTag: UInt16 = 0x014A
    private static let maxChain = 16
    /// Общий бюджет IFD на файл (цепочка + SubIFD): защита от зависания на подложенных файлах.
    private static let maxIFDs = 64

    /// - Parameters:
    ///   - tiff: смещение TIFF-заголовка; все смещения внутри TIFF отсчитываются от него.
    ///   - end: граница данных (не включительно); ничего за ней не читается и не пишется.
    ///   - ifd0IsGPS: IFD0 сам является GPS IFD (CR3 `CMT4`).
    /// - Returns: абсолютные смещения затёртых GPS IFD.
    /// - Important: двухфазно: сначала валидируется вся структура и собираются диапазоны,
    ///   затем они затираются. Если функция бросает, `bytes` не изменён.
    static func wipe(_ bytes: inout [UInt8], tiff start: Int, end: Int,
                     ifd0IsGPS: Bool = false) throws -> [Int] {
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

        var walker = Walker(start: start, end: end, order: order)
        let ifd0 = Int(try bytes.u32(at: start + 4, order))
        if ifd0IsGPS {
            try walker.wipeGPSIFD(&bytes, at: ifd0)
        } else {
            try walker.walkChain(&bytes, from: ifd0)
        }
        for r in walker.toZero { try bytes.zero(r) }
        return walker.wiped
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

        init(start: Int, end: Int, order: ByteOrder) {
            self.start = start
            self.end = end
            self.order = order
        }

        /// Проверяет, что `[at, at + length)` внутри `[start, end]`; возвращает `at`.
        @discardableResult
        func require(_ at: Int, _ length: Int) throws -> Int {
            guard at >= start, length >= 0, at <= end, length <= end - at else {
                throw GPSScrubError.malformed("значение вне границ TIFF")
            }
            return at
        }

        func entry(_ b: [UInt8], ifd: Int, _ i: Int) -> Int { start + ifd + 2 + 12 * i }

        /// Читает размер IFD: число записей и абсолютное смещение блока записей.
        func header(_ b: [UInt8], ifd: Int) throws -> (count: Int, entries: Int) {
            let abs = start + ifd
            try require(abs, 2)
            let count = Int(try b.u16(at: abs, order))
            try require(abs, 2 + 12 * count + 4)
            return (count, abs + 2)
        }

        mutating func walkChain(_ b: inout [UInt8], from first: Int) throws {
            var next = first
            var length = 0
            while next != 0 {
                length += 1
                guard length <= maxChain else { throw GPSScrubError.malformed("слишком длинная цепочка IFD") }
                guard visited.insert(next).inserted else { throw GPSScrubError.malformed("цикл в цепочке IFD") }
                guard visited.count <= TIFFGPS.maxIFDs else { throw GPSScrubError.malformed("слишком много IFD") }
                let (count, entries) = try header(b, ifd: next)
                try scanEntries(&b, count: count, entries: entries, followSubIFDs: true)
                next = Int(try b.u32(at: entries + 12 * count, order))
            }
        }

        mutating func scanEntries(_ b: inout [UInt8], count: Int, entries: Int, followSubIFDs: Bool) throws {
            for i in 0..<count {
                let e = entries + 12 * i
                let tag = try b.u16(at: e, order)
                let type = try b.u16(at: e + 2, order)
                let n = Int(try b.u32(at: e + 4, order))
                switch tag {
                case gpsInfoTag:
                    guard (type == 4 || type == 13), n == 1 else {
                        throw GPSScrubError.malformed("некорректная запись GPSInfo")
                    }
                    let gps = Int(try b.u32(at: e + 8, order))
                    if gps != 0 { try wipeGPSIFD(&b, at: gps) }
                case subIFDsTag where followSubIFDs:
                    guard type == 4 || type == 13 else {
                        throw GPSScrubError.malformed("некорректная запись SubIFDs")
                    }
                    guard n <= TIFFGPS.maxIFDs else { throw GPSScrubError.malformed("слишком много SubIFD") }
                    let table = n == 1 ? e + 8 : start + Int(try b.u32(at: e + 8, order))
                    try require(table, 4 * n)
                    for k in 0..<n {
                        let sub = Int(try b.u32(at: table + 4 * k, order))
                        if sub == 0 { continue }
                        guard visited.insert(sub).inserted else {
                            throw GPSScrubError.malformed("цикл в SubIFD")
                        }
                        guard visited.count <= TIFFGPS.maxIFDs else { throw GPSScrubError.malformed("слишком много IFD") }
                        let (c, en) = try header(b, ifd: sub)
                        try scanEntries(&b, count: c, entries: en, followSubIFDs: false)
                    }
                default: break
                }
            }
        }

        /// Затирает GPS IFD. Возвращает `false`, если он уже пуст.
        @discardableResult
        mutating func wipeGPSIFD(_ b: inout [UInt8], at ifd: Int) throws -> Bool {
            let (count, entries) = try header(b, ifd: ifd)
            guard count > 0, gpsSeen.insert(ifd).inserted else { return false }
            var values: [Range<Int>] = []
            for i in 0..<count {
                let e = entries + 12 * i
                let type = Int(try b.u16(at: e + 2, order))
                let n = Int(try b.u32(at: e + 4, order))
                let size = try typeSize(type) * n   // n < 2^32, размер < 2^35: не переполняется
                if size > 4 {
                    let at = start + Int(try b.u32(at: e + 8, order))
                    try require(at, size)
                    values.append(at..<at + size)
                }
            }
            toZero += values
            toZero.append(start + ifd..<entries + 12 * count + 4)
            wiped.append(start + ifd)
            return true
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
