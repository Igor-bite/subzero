import Foundation

/// Ошибки чистки GPS из фото.
public enum GPSScrubError: Error, Equatable, Sendable {
    /// Формат или вариант формата не поддерживается (например, BigTIFF).
    case unsupported
    /// Файл повреждён или выходит за собственные границы.
    case malformed(String)
    /// Метаданные сжаты, и чистильщик не может их изменить.
    case compressedMetadata
}

struct ByteOrder: Equatable {
    let isBig: Bool
    static let little = ByteOrder(isBig: false)
    static let big = ByteOrder(isBig: true)
}

extension Array where Element == UInt8 {
    /// Проверяет, что `[at, at + length)` лежит внутри массива.
    private func checkRange(_ at: Int, _ length: Int) throws {
        guard at >= 0, length >= 0, at <= count, length <= count - at else {
            throw GPSScrubError.malformed("выход за границы: \(at)+\(length) из \(count)")
        }
    }

    func u16(at: Int, _ o: ByteOrder) throws -> UInt16 {
        try checkRange(at, 2)
        let a = UInt16(self[at]), b = UInt16(self[at + 1])
        return o.isBig ? (a << 8 | b) : (b << 8 | a)
    }

    func u32(at: Int, _ o: ByteOrder) throws -> UInt32 {
        try checkRange(at, 4)
        let v = (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(self[at + $1]) }
        return o.isBig ? v : v.byteSwapped
    }

    func u32BE(at: Int) throws -> UInt32 { try u32(at: at, .big) }

    func u64BE(at: Int) throws -> UInt64 {
        try checkRange(at, 8)
        return (0..<8).reduce(UInt64(0)) { $0 << 8 | UInt64(self[at + $1]) }
    }

    mutating func setU16(_ value: UInt16, at: Int, _ o: ByteOrder) throws {
        try checkRange(at, 2)
        let v = o.isBig ? value : value.byteSwapped
        self[at] = UInt8(v >> 8)
        self[at + 1] = UInt8(v & 0xFF)
    }

    mutating func setU32(_ value: UInt32, at: Int, _ o: ByteOrder) throws {
        try checkRange(at, 4)
        let v = o.isBig ? value : value.byteSwapped
        for i in 0..<4 { self[at + i] = UInt8(truncatingIfNeeded: v >> UInt32(24 - 8 * i)) }
    }

    mutating func zero(_ range: Range<Int>) throws {
        try checkRange(range.lowerBound, range.count)
        for i in range { self[i] = 0 }
    }
}
