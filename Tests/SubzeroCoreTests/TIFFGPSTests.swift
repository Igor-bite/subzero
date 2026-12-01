import Foundation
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

    /// Одна таблица SubIFDs — не больше 64 указателей (в реальных файлах их единицы).
    @Test func subIFDTableIsCapped() throws {
        var atCap = Self.subIFDFanOut(ifds: 1, per: 1, n: TIFFGPS.maxSubIFDs)
        #expect(try TIFFGPS.wipe(&atCap, tiff: 0, end: atCap.count).isEmpty)
        var over = Self.subIFDFanOut(ifds: 1, per: 1, n: TIFFGPS.maxSubIFDs + 1)
        #expect(throws: GPSScrubError.self) { try TIFFGPS.wipe(&over, tiff: 0, end: over.count) }
    }

    /// Таблица SubIFDs идёт в бюджет записей до обхода: 1 запись IFD0 + 64 элемента таблицы.
    @Test func subIFDTableIsChargedToBudget() throws {
        var b = Self.subIFDFanOut(ifds: 1, per: 1, n: 64)
        var budget = 65
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count, budget: &budget).isEmpty)
        #expect(budget == 0)
        budget = 64
        #expect(throws: GPSScrubError.self) { try TIFFGPS.wipe(&b, tiff: 0, end: b.count, budget: &budget) }
        #expect(budget < 0)
    }

    /// Бюджет вызывающего: вызов читает не больше него, вычитает прочитанное, даже если бросает, и тогда
    /// ничего не затирает. В `Fix.tiff()` 2 записи IFD0 и 4 записи GPS IFD.
    @Test func callerBudgetIsChargedAndEnforced() throws {
        var b = Fix.tiff()
        var budget = 6
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count, budget: &budget) == [38])
        #expect(budget == 0)
        var c = Fix.tiff()
        let before = c
        budget = 5
        #expect(throws: GPSScrubError.self) { try TIFFGPS.wipe(&c, tiff: 0, end: c.count, budget: &budget) }
        #expect(budget < 0)
        #expect(c == before)
    }

    /// Находка ревьюера (subifd, E1): три IFD по 65535 записей SubIFDs, у каждой `n` указателей на общую нулевую
    /// таблицу. Нулевой указатель пропускался без учёта, так что каждая запись стоила `n` итераций, а в бюджет шла
    /// одной: при `n` = 4096 — 800 млн итераций. Теперь таблица больше 64 — ошибка, а при 64 таблицы идут в бюджет.
    @Test(.timeLimit(.minutes(1)), arguments: [64, 4096])
    func subIFDFanOutIsBounded(n: Int) {
        var b = Self.subIFDFanOut(ifds: 3, per: 65535, n: n)
        let before = b
        #expect(throws: GPSScrubError.self) { try TIFFGPS.wipe(&b, tiff: 0, end: b.count) }
        #expect(b == before)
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

    // MARK: GPS IFD без координат

    /// Камеры без GPS-модуля (Canon, Nikon, Olympus, Pentax) пишут GPS IFD только с версией: это не GPS.
    @Test func versionOnlyGPSIFDIsNotAFinding() throws {
        var b = Self.gpsIFD([(0, 1, 4, 0x0000_0302)])
        let before = b
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count).isEmpty)
        #expect(b == before)
        let jpeg = Data(Fix.jpeg(exif: before, xmp: nil))
        #expect(try GPSScrubber.detect(jpeg).isEmpty)
        #expect(try GPSScrubber.scrub(jpeg).data == jpeg)
    }

    /// Теги без координат: версия, время, спутники, статус, режим, DOP, скорость, курс, направление снимка, датум,
    /// метод, дата, дифференциальная поправка, погрешность. Внешние значения (датум, время) тоже не трогаются.
    @Test(arguments: [0, 7, 8, 9, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x11, 0x12, 0x1B, 0x1D, 0x1E, 0x1F])
    func gpsIFDWithoutPositionTagsIsLeft(tag: Int) throws {
        let tail = Self.tailOffset(4)
        var b = Self.gpsIFD([(0, 1, 4, 0x0000_0302), (0x12, 2, 7, tail), (7, 5, 3, tail + 8), (tag, 7, 4, 0x0102_0304)],
                            tail: Array("WGS-84\0\0".utf8) + [UInt8](repeating: 1, count: 24))
        let before = b
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count).isEmpty)
        #expect(b == before)
    }

    /// Позиционные теги: широта, долгота и высота с Ref, точка назначения (широта, долгота, азимут, расстояние
    /// с Ref), название места. Хватает одного, чтобы GPS IFD затирался целиком.
    @Test(arguments: [1, 2, 3, 4, 5, 6, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x1C])
    func gpsIFDWithAPositionTagIsWiped(tag: Int) throws {
        var b = Self.gpsIFD([(0, 1, 4, 0x0000_0302), (tag, 7, 4, 0x0102_0304)])
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count) == [26])
        #expect(b[26...].allSatisfy { $0 == 0 })
    }

    /// Fail-closed: тег вне списка известных непозиционных (`TIFFGPS.nonPositionTags`) считается позиционным, как на
    /// стороне ImageIO (неизвестное = GPS). Находка ревьюера (`gpsunknown`): координаты под тегами 0x41–0x46.
    @Test(arguments: [0x20, 0x41, 0x46, 0x7FFF, 0xFFFF])
    func gpsIFDWithAnUnknownTagIsWiped(tag: Int) throws {
        var b = Self.gpsIFD([(0, 1, 4, 0x0000_0302), (tag, 7, 4, 0x0102_0304)])
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count) == [26])
        #expect(b[26...].allSatisfy { $0 == 0 })
        let jpeg = Data(Fix.jpeg(exif: Self.gpsIFD([(0, 1, 4, 0x0000_0302), (tag, 7, 4, 0x0102_0304)]), xmp: nil))
        #expect(!(try GPSScrubber.detect(jpeg)).isEmpty)
    }

    /// Только высота (RATIONAL во внешнем значении): находка, затёрты и записи, и значение.
    @Test func altitudeOnlyGPSIFDIsWiped() throws {
        var b = Self.gpsIFD([(5, 1, 1, 0), (6, 5, 1, Self.tailOffset(2))], tail: Self.le32(150) + Self.le32(1))
        #expect(try TIFFGPS.wipe(&b, tiff: 0, end: b.count) == [26])
        #expect(b[26...].allSatisfy { $0 == 0 })
        #expect(try GPSScrubber.detect(Data(b)).isEmpty)
    }

    /// Строгая проверка GPS IFD остаётся и без координат: неизвестный тип или значение вне границ — ошибка.
    @Test func malformedGPSIFDWithoutPositionStillThrows() {
        var badType = Self.gpsIFD([(0, 99, 4, 0)])
        #expect(throws: GPSScrubError.self) { try TIFFGPS.wipe(&badType, tiff: 0, end: badType.count) }
        var outside = Self.gpsIFD([(0, 1, 4, 0x0302), (0x12, 2, 16, 0x7000)])
        #expect(throws: GPSScrubError.self) { try TIFFGPS.wipe(&outside, tiff: 0, end: outside.count) }
    }

    // MARK: Помощники

    /// Little-endian TIFF: IFD0 из одного GPSInfo на GPS IFD (смещение 26) из `entries`; `tail` — сразу за GPS IFD,
    /// на `tailOffset(entries.count)`.
    static func gpsIFD(_ entries: [(tag: Int, type: Int, count: Int, value: Int)], tail: [UInt8] = []) -> [UInt8] {
        [0x49, 0x49, 42, 0] + le32(8) + ifd([(0x8825, 4, 1, 26)], next: 0) + ifd(entries, next: 0) + tail
    }

    static func tailOffset(_ entries: Int) -> Int { 26 + 2 + 12 * entries + 4 }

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

    /// Big-endian TIFF: `ifds` IFD в цепочке по `per` записей SubIFDs (LONG, `n` указателей), все на одну
    /// нулевую таблицу за последним IFD.
    static func subIFDFanOut(ifds: Int, per: Int, n: Int) -> [UInt8] {
        let ifdSize = 2 + 12 * per + 4
        let table = 8 + ifds * ifdSize
        var b: [UInt8] = [0x4D, 0x4D, 0, 42] + be32(8)
        for j in 0..<ifds {
            b += be16(per)
            for _ in 0..<per { b += be16(0x014A) + be16(4) + be32(n) + be32(table) }
            b += be32(j == ifds - 1 ? 0 : 8 + (j + 1) * ifdSize)
        }
        return b + [UInt8](repeating: 0, count: 4 * max(n, 1))
    }

    /// Находка ревьюера (chainfan): big-endian TIFF для одного APP1. IFD0 из `count` записей, у каждой значение
    /// `count`: это и смещение нулевой таблицы, и число записей перекрывающих IFD. За IFD0 — `chain` «хвостовых»
    /// записей; `s`-я служит указателем на следующий IFD для IFD со сдвигом `12 * s` от IFD0, так что цепочка из `chain`
    /// IFD по `count` записей перекрывается со сдвигом в одну запись. Записи — SubIFDs с `n` указателями на нулевую
    /// таблицу либо, при `n == nil`, обычный тег (ImageWidth). Итого `chain * count` прочитанных записей.
    static func chainFan(count: Int, chain: Int, subIFDs n: Int?) -> [UInt8] {
        let ifd0 = count + 4 * (n ?? 0)   // нулевая таблица на `count`, IFD0 сразу за ней
        var t: [UInt8] = [0x4D, 0x4D, 0, 42] + be32(ifd0)
        t += [UInt8](repeating: 0, count: ifd0 - t.count)
        t += be16(count)
        let head = n.map { be16(0x014A) + be16(4) + be32($0) } ?? be16(0x0100) + be16(4) + be32(1)
        for _ in 0..<count { t += head + be32(count) }
        for s in 0..<chain { t += be32(s == chain - 1 ? 0 : ifd0 + 12 * (s + 1)) + be32(0) + be32(0) }
        return t + [UInt8](repeating: 0, count: 16)
    }
}
