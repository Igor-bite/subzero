import Testing
@testable import SubzeroCore

struct XMPGPSTests {
    @Test func wipesAttributeAndElementGPS() {
        var b = Array(Fix.xmp.utf8); let n = b.count
        let wiped = XMPGPS.wipe(&b, in: 0..<n)
        let text = String(decoding: b, as: UTF8.self)
        #expect(wiped.count == 5)
        #expect(b.count == n)
        #expect(!text.localizedCaseInsensitiveContains("gps"))
        #expect(text.contains("xmp:CreateDate") && text.contains("dc:title"))
        #expect(XMPGPS.wipe(&b, in: 0..<n).isEmpty)
    }

    @Test func gpsNameRule() {
        for name in ["GPSLatitude", "GpsLongitude", "Latitude", "longitude"] { #expect(GPSTagName.matches(name)) }
        for name in ["GPano", "CreateDate", "Make", "Altitude"] { #expect(!GPSTagName.matches(name)) }
    }

    @Test func findsPacketInsideLargerBuffer() {
        let pad = [UInt8](repeating: 0xAB, count: 100)
        var b = pad + Array(Fix.xmp.utf8) + pad
        let wiped = XMPGPS.wipe(&b, in: 0..<b.count)
        #expect(wiped.count == 5)
        #expect(wiped.allSatisfy { $0 >= 100 })
        #expect(Array(b[0..<100]) == pad && Array(b[(b.count - 100)...]) == pad)
    }

    @Test func ignoresUnterminatedPacket() {
        var b = Array("<x:xmpmeta xmlns:x=\"a\"><rdf:Description exif:GPSLatitude=\"1\"".utf8)
        let before = b
        #expect(XMPGPS.wipe(&b, in: 0..<b.count).isEmpty)
        #expect(b == before)
    }

    @Test func keepsNamespaceDeclarationsAndMidWordMatches() {
        let xml = "<x:xmpmeta><d xmlns:gpsfoo=\"u\" a:GPano='1' a:myGPS=\"2\" a:GPSMapDatum='WGS-84'/></x:xmpmeta>"
        var b = Array(xml.utf8)
        let wiped = XMPGPS.wipe(&b, in: 0..<b.count)
        let text = String(decoding: b, as: UTF8.self)
        #expect(wiped.count == 1)
        #expect(text.contains("xmlns:gpsfoo=\"u\"") && text.contains("a:GPano='1'") && text.contains("a:myGPS"))
        #expect(!text.contains("WGS-84"))
    }

    @Test func wipesNestedElementWhole() {
        let xml = "<x:xapmeta><a:GPSTrack><a:GPSTrack>x</a:GPSTrack><b>y</b></a:GPSTrack><c>k</c></x:xapmeta>"
        var b = Array(xml.utf8)
        #expect(XMPGPS.wipe(&b, in: 0..<b.count).count == 1)
        let text = String(decoding: b, as: UTF8.self)
        #expect(!text.contains("y") && text.contains("<c>k</c>"))
    }
}
