import Testing
@testable import SubzeroCore

struct TIFFGPSTests {
    @Test func wipesLittleEndianGPS() throws {
        var b = Fix.tiff()
        let before = b
        let wiped = try TIFFGPS.wipe(&b, tiff: 0, end: b.count)
        #expect(wiped == [38])
        #expect(b.count == before.count)
        #expect(Array(b[Fix.modelOffset..<Fix.modelOffset + 3]) == Array("Cam".utf8))
        #expect(b[38..<before.count].allSatisfy { $0 == 0 })
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count).isEmpty)
    }

    @Test func wipesBigEndianGPS() throws {
        var b = Fix.tiff(bigEndian: true)
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count).count == 1)
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count).isEmpty)
    }

    @Test(arguments: [(false, UInt16(0x4F52)), (true, UInt16(0x4F52)), (false, UInt16(0x5352)), (false, UInt16(0x0055))])
    func acceptsRawMagics(bigEndian: Bool, magic: UInt16) throws {
        var b = Fix.tiff(bigEndian: bigEndian, magic: magic)
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count).count == 1)
    }

    @Test func noGPSReturnsEmptyAndLeavesBytes() throws {
        var b = Fix.tiff(gps: false)
        let before = b
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count).isEmpty)
        #expect(b == before)
    }

    /// Плохой указатель на следующий IFD заканчивает цепочку: GPS в уже пройденных IFD затирается.
    @Test func cyclicChainEndsWalk() throws {
        var b = Fix.tiff(nextIFDLoopsToSelf: true)
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count) == [38])
        #expect(b[38..<b.count].allSatisfy { $0 == 0 })
    }

    @Test func garbageNextPointerEndsChain() throws {
        var b = Fix.tiff()
        try b.setU32(0x7000, at: 34, .little)   // следующий IFD вне границ
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count) == [38])
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count).isEmpty)
    }

    /// Многостраничный TIFF: 40 IFD в цепочке (раньше предел был 16).
    @Test func wipesGPSInFortyIFDChain() throws {
        var b = Fix.tiff()
        try b.setU32(UInt32(b.count), at: 34, .little)
        for k in 0..<39 {
            let next = k == 38 ? 0 : b.count + 18
            b += Self.ifd([(0x0100, 3, 1, 64)], next: next)
        }
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count) == [38])
        #expect(b[38..<140].allSatisfy { $0 == 0 })
    }

    @Test func rejectsDuplicateGPSPointer() throws {
        var b = Fix.tiff()
        try b.setU16(0x8825, at: 10, .little)   // Model-запись становится вторым GPSInfo на тот же GPS IFD
        try b.setU16(4, at: 12, .little)
        try b.setU32(1, at: 14, .little)
        try b.setU32(38, at: 18, .little)
        let before = b
        #expect(throws: GPSScrubError.self) { try TIFFGPS.wipe(&b, tiff: 0, end: b.count) }
        #expect(b == before)
    }

    /// Находка ревьюера: 4000 указателей GPSInfo в одном IFD на разные GPS IFD в общей перекрывающейся области
    /// по 4000 записей — 16 млн диапазонов. Второй указатель в IFD уже ошибка.
    @Test(.timeLimit(.minutes(1))) func manyGPSPointersInOneIFDAreMalformed() {
        var b = Self.amplified(chain: 1, pointers: 4000, count: 4000)
        let before = b
        #expect(throws: GPSScrubError.self) { try TIFFGPS.wipe(&b, tiff: 0, end: b.count) }
        #expect(b == before)
    }

    /// По одному указателю в IFD, но IFD в цепочке много и GPS IFD перекрываются: срабатывает бюджет записей.
    @Test(.timeLimit(.minutes(1))) func overlappingGPSIFDsHitEntryBudget() {
        var b = Self.amplified(chain: 16, pointers: 1, count: 15_000)
        let before = b
        #expect(throws: GPSScrubError.self) { try TIFFGPS.wipe(&b, tiff: 0, end: b.count) }
        #expect(b == before)
    }

    @Test func rejectsOutOfBoundsGPSValue() throws {
        var b = Fix.tiff()
        try b.setU32(0xFFFF_FF00, at: Fix.latValueField, .little)
        let before = b
        #expect(throws: GPSScrubError.self) { try TIFFGPS.wipe(&b, tiff: 0, end: b.count) }
        #expect(b == before)
    }

    @Test func wipesIFD0WhenItIsGPS() throws {
        var b = Fix.gpsTIFF()
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count, ifd0IsGPS: true) == [8])
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count, ifd0IsGPS: true).isEmpty)
    }

    @Test func rejectsBigTIFF() {
        var b = Fix.tiff(magic: 43)
        #expect(throws: GPSScrubError.unsupported) { try TIFFGPS.wipe(&b, tiff: 0, end: b.count) }
    }

    // Поля записей IFD0 в Fix.tiff(): Model-запись с 10, GPSInfo-запись с 22 (tag, type +2, count +4).
    @Test func rejectsGPSInfoWithWrongType() throws {
        var b = Fix.tiff()
        try b.setU16(3, at: 24, .little)   // SHORT вместо LONG
        #expect(throws: GPSScrubError.self) { try TIFFGPS.wipe(&b, tiff: 0, end: b.count) }
    }

    @Test func rejectsGPSInfoWithWrongCount() throws {
        var b = Fix.tiff()
        try b.setU32(2, at: 26, .little)
        #expect(throws: GPSScrubError.self) { try TIFFGPS.wipe(&b, tiff: 0, end: b.count) }
    }

    @Test func rejectsSubIFDsWithWrongType() throws {
        var b = Fix.tiff()
        try b.setU16(0x014A, at: 10, .little)   // Model-запись становится SubIFDs, тип ASCII
        #expect(throws: GPSScrubError.self) { try TIFFGPS.wipe(&b, tiff: 0, end: b.count) }
    }

    @Test func rejectsTooManySubIFDs() throws {
        var b = Fix.tiff()
        try b.setU16(0x014A, at: 10, .little)
        try b.setU16(4, at: 12, .little)
        try b.setU32(1_000_000, at: 14, .little)
        #expect(throws: GPSScrubError.self) { try TIFFGPS.wipe(&b, tiff: 0, end: b.count) }
    }

    @Test func wipeLeavesBytesUntouchedOnError() throws {
        // GPS IFD из IFD0 валиден и был бы затёрт, но GPSInfo в IFD1 указывает за границу.
        var bytes = Fix.tiff()
        try bytes.setU32(UInt32(bytes.count), at: 34, .little)
        bytes += Self.ifd([(0x8825, 4, 1, 0x7000)], next: 0)
        let original = bytes
        #expect(throws: GPSScrubError.self) { try TIFFGPS.wipe(&bytes, tiff: 0, end: bytes.count) }
        #expect(bytes == original)
    }

    // MARK: Помощники

    private static func le16(_ v: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8)] }
    private static func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
    private static func be16(_ v: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v)] }
    private static func be32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - 8 * $0)) } }

    /// Little-endian IFD: число записей, записи (tag, type, count, value), указатель на следующий.
    static func ifd(_ entries: [(tag: Int, type: Int, count: Int, value: Int)], next: Int) -> [UInt8] {
        le16(entries.count) + entries.flatMap { le16($0.tag) + le16($0.type) + le32($0.count) + le32($0.value) } + le32(next)
    }

    /// Big-endian TIFF: `chain` IFD в цепочке, в каждом `pointers` записей GPSInfo. Каждая указывает на свой GPS IFD
    /// внутри общей области RATIONAL-записей (tag 2, n 1, значение `count`): GPS IFD начинается за 2 байта до записи,
    /// его число записей — младшие байты значения предыдущей, так что все GPS IFD по `count` записей и перекрываются.
    static func amplified(chain: Int, pointers: Int, count: Int) -> [UInt8] {
        let total = chain * pointers
        let ifdSize = 2 + 12 * pointers + 4
        let region = 8 + chain * ifdSize
        var b: [UInt8] = [0x4D, 0x4D, 0, 42] + be32(8)
        for j in 0..<chain {
            b += be16(pointers)
            for k in 0..<pointers {
                b += be16(0x8825) + be16(4) + be32(1) + be32(region + 12 * (j * pointers + k + 1) - 2)
            }
            b += be32(j == chain - 1 ? 0 : 8 + (j + 1) * ifdSize)
        }
        for _ in 0..<(total + count + 2) { b += be16(2) + be16(5) + be32(1) + be32(count) }
        return b + [UInt8](repeating: 0, count: 64)
    }
}
