import Foundation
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
        #expect(wiped.allSatisfy { $0.kind == .xmp && $0.offset >= 100 })
        #expect(Array(b[0..<100]) == pad && Array(b[(b.count - 100)...]) == pad)
    }

    /// Незакрытый пакет не трогается, но GPS-имя в нём делает его находкой `.unparsed`.
    @Test func unterminatedPacketIsUnparsedAndUntouched() {
        var b = Array("<x:xmpmeta xmlns:x=\"a\"><rdf:Description exif:GPSLatitude=\"1\"".utf8)
        let before = b
        #expect(XMPGPS.wipe(&b, in: 0..<b.count) == [GPSFinding(kind: .unparsed, offset: 0)])
        #expect(b == before)
    }

    /// Пакет, который не разбирается: `.unparsed`, если в его байтах есть `:gps`, `latitude` или `longitude`
    /// (без учёта регистра), иначе ничего. Байты не меняются.
    @Test(arguments: [
        ("<x:xmpmeta><d exif:GPSLatitude=\"1></x:xmpmeta>", true),   // незакрытая кавычка
        ("<x:xmpmeta><a:latitude>1</x:xmpmeta>", true),               // незакрытый GPS-элемент
        ("<x:xmpmeta><d a=\"1></x:xmpmeta>", false),
        ("pad <x:xmpmeta><d drone-dji:GpsLatitude='5'", true),         // незакрытый пакет
        ("pad <x:xmpmeta><d a='LONGITUDE'", true),
        ("pad <x:xmpmeta><d a='5'", false),
    ])
    func brokenPacketIsUnparsedOnlyWithGPSName(xml: String, unparsed: Bool) {
        var b = Array(xml.utf8)
        let before = b
        let start = xml.hasPrefix("pad ") ? 4 : 0
        #expect(XMPGPS.wipe(&b, in: 0..<b.count) == (unparsed ? [GPSFinding(kind: .unparsed, offset: start)] : []))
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

    /// Находка ревьюера: `<x:xmpmeta><a:GPS>` подряд. GPS-элемент без закрытия искался до конца буфера,
    /// и каждый следующий пакет начинал этот поиск заново: 288 КБ — 4 с, 10 МБ — около полутора часов.
    /// С закрывающим тегом в конце — то же самое, если поиск не ограничен пакетом.
    @Test(.timeLimit(.minutes(1))) func unterminatedGPSElementsScanLinearly() {
        let unit = Array("<x:xmpmeta><a:GPS>".utf8)
        let body = Array([[UInt8]](repeating: unit, count: (1 << 20) / unit.count).joined())
        for tail in ["", "</x:xmpmeta>"] {
            var b = body + Array(tail.utf8)
            let before = b
            #expect(XMPGPS.wipe(&b, in: 0..<b.count) == [GPSFinding(kind: .unparsed, offset: 0)])
            #expect(b == before)
        }
    }

    /// Тот же хвост за JPEG и в контейнере без разбора (общий проход по файлу).
    @Test(.timeLimit(.minutes(1))) func unterminatedGPSTailInFileIsLinear() throws {
        let unit = Array("<x:xmpmeta><a:GPS>".utf8)
        let tail = Array([[UInt8]](repeating: unit, count: (1 << 20) / unit.count).joined())
        let head = Fix.jpeg(exif: nil, xmp: nil)
        let jpeg = Data(head + tail)
        let r = try GPSScrubber.scrub(jpeg)
        #expect(r.data == jpeg)
        #expect(r.findings == [GPSFinding(kind: .unparsed, offset: head.count)])
        let psd = Data(Array("8BPS".utf8) + [UInt8](repeating: 0, count: 60) + tail)
        #expect(try GPSScrubber.detectEmbedded(psd) == [GPSFinding(kind: .unparsed, offset: 64)])
    }

    /// Сломанный пакет не мешает следующему: поиск после ошибки продолжается за его закрывающим тегом.
    @Test func brokenPacketDoesNotHideNextOne() {
        let xml = "<x:xmpmeta><a:GPS></x:xmpmeta> <x:xmpmeta><d a:GPSLatitude=\"1\" b=\"2\"/></x:xmpmeta>"
        var b = Array(xml.utf8)
        let found = XMPGPS.wipe(&b, in: 0..<b.count)
        #expect(found.filter { $0.kind == .xmp }.count == 1)
        #expect(found.contains(GPSFinding(kind: .unparsed, offset: 0)))
        let text = String(decoding: b, as: UTF8.self)
        #expect(!text.contains("GPSLatitude") && text.contains("b=\"2\"") && text.contains("<a:GPS>"))
    }

    /// Незакрытый `x:xmpmeta` не прячет следующий пакет другого вида (`x:xapmeta`).
    @Test func unterminatedPacketDoesNotHideOtherKind() {
        let xml = "<x:xmpmeta><a/> <x:xapmeta><d a:GPSLatitude=\"1\"/></x:xapmeta>"
        var b = Array(xml.utf8)
        // The unterminated tail holds no GPS name once the later packet is wiped: no `.unparsed`.
        #expect(XMPGPS.wipe(&b, in: 0..<b.count).map(\.kind) == [.xmp])
        #expect(!String(decoding: b, as: UTF8.self).contains("GPSLatitude"))
    }

    @Test func wipesNestedElementWhole() {
        let xml = "<x:xapmeta><a:GPSTrack><a:GPSTrack>x</a:GPSTrack><b>y</b></a:GPSTrack><c>k</c></x:xapmeta>"
        var b = Array(xml.utf8)
        #expect(XMPGPS.wipe(&b, in: 0..<b.count).count == 1)
        let text = String(decoding: b, as: UTF8.self)
        #expect(!text.contains("y") && text.contains("<c>k</c>"))
    }
}
