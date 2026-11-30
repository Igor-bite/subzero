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

    @Test func rejectsCyclicIFD() {
        var b = Fix.tiff(nextIFDLoopsToSelf: true)
        #expect(throws: GPSScrubError.self) { try TIFFGPS.wipe(&b, tiff: 0, end: b.count) }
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
        var bytes = Fix.tiff()
        try bytes.setU32(0x7000, at: 34, .little)   // следующий IFD вне границ, GPS IFD0 при этом валиден
        let original = bytes
        #expect(throws: GPSScrubError.self) { try TIFFGPS.wipe(&bytes, tiff: 0, end: bytes.count) }
        #expect(bytes == original)
    }
}
