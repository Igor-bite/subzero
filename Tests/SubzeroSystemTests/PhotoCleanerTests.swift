import Foundation
import ImageIO
import SubzeroCore
import Testing
import UniformTypeIdentifiers
@testable import SubzeroSystem

private let sampleDate = "2026:01:02 03:04:05"

/// `{Exif}` DateTimeOriginal at index 0. ImageIO lists it among metadata paths as `photoshop:DateCreated`,
/// so EXIF survival is checked through the property dictionary.
private func dateTimeOriginal(_ data: Data) -> String? {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
          let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
    else { return nil }
    return exif[kCGImagePropertyExifDateTimeOriginal] as? String
}

private func foundGPS(_ check: PhotoCheck) -> Bool {
    if case .gps = check.kind { return true }
    return false
}

private let samples: [(String, UTType)] = [
    ("jpg", .jpeg), ("heic", .heic), ("tiff", .tiff), ("png", .png),
    ("avif", PhotoSamples.avif), ("gif", .gif), ("psd", PhotoSamples.psd),
]

/// GPS goes, EXIF stays, and the copy is exactly what the format's route produces:
/// ImageIO samples do not silently fall back to the scrubber. The GIF sample keeps its XMP in real
/// sub-blocks (length bytes split the packet), which the scrubber reassembles.
@Test(arguments: samples)
func cleanRemovesGPS(ext: String, type: UTType) throws {
    let src = PhotoSamples.make(type)
    let before = PhotoCleaner.check(src, fileExtension: ext)
    #expect(before.supported)
    #expect(foundGPS(before), "\(before)")
    #expect(dateTimeOriginal(src) == sampleDate)
    let out = try PhotoCleaner.clean(src, fileExtension: ext)
    #expect(PhotoCleaner.check(out, fileExtension: ext).kind == .noGPS)
    #expect(dateTimeOriginal(out) == sampleDate)
    switch PhotoRouting.route(typeIdentifier: type.identifier, fileExtension: ext, data: src) {
    case .imageIO: #expect(out == (try ImageIOGPSRemover.strip(src, typeIdentifier: type.identifier)))
    case .scrubber: #expect(out == (try GPSScrubber.scrub(src)).data)
    case .unsupported: Issue.record("no route for \(ext)")
    }
}

@Test func checkReportsCoordinate() {
    let kind = PhotoCleaner.check(PhotoSamples.make(.jpeg), fileExtension: "jpg").kind
    guard case .gps(let c?) = kind else { Issue.record("\(kind)"); return }
    #expect(abs(c.latitude - 55.7558) < 1e-4 && abs(c.longitude - 37.6173) < 1e-4)
}

@Test(arguments: ["webp", "jxl"])
func cleanFixtureRemovesGPS(ext: String) throws {
    let url = try #require(Bundle.module.url(forResource: "gps", withExtension: ext, subdirectory: "Fixtures"))
    let src = try Data(contentsOf: url)
    // The fixture carries GPS both as ImageIO sees it and as the own detector sees it.
    let info = try #require(PhotoInspector.inspect(src, fileExtension: ext))
    #expect(info.hasGPS)
    #expect(!(try GPSScrubber.detect(src)).isEmpty)
    let before = PhotoCleaner.check(src, fileExtension: ext)
    #expect(before.supported)
    #expect(foundGPS(before), "\(before)")
    let out = try PhotoCleaner.clean(src, fileExtension: ext)
    #expect(PhotoCleaner.check(out, fileExtension: ext).kind == .noGPS)
    #expect(dateTimeOriginal(out) == sampleDate)
}

/// GPS in a smart object's original JPEG inside a PSD: ImageIO neither sees it nor drops it from its copy,
/// so only the embedded sweep catches it. PSD has no fallback: the copy is refused.
@Test func psdEmbeddedJPEGGPSIsNotSaved() throws {
    let src = PhotoSamples.makePSDWithEmbeddedJPEG()
    let info = try #require(PhotoInspector.inspect(src, fileExtension: "psd"))
    #expect(info.typeIdentifier == PhotoSamples.psd.identifier)
    #expect(!info.hasGPS)
    #expect(PhotoCleaner.check(src, fileExtension: "psd") == PhotoCheck(kind: .gps(nil), supported: true))
    #expect(throws: PhotoCleanError.gpsRemains) { try PhotoCleaner.clean(src, fileExtension: "psd") }
}

/// The final review's case: a PSD with GPS of its own and a smart object JPEG whose Exif ImageIO reads (coordinates
/// included) while the scrubber walks it only partly or not at all. Before, the own detector found nothing in the
/// second case, the PSD's own GPS was removed and the copy reported clean with the smart object's coordinates in it.
@Test(arguments: [(Int?(0x7000), false), (nil, true)])
func psdWithEditedEmbeddedExifIsNotSaved(nextIFD: Int?, unknownGPSType: Bool) throws {
    let jpeg = PhotoSamples.makeJPEGWithEditedExif(nextIFD: nextIFD, unknownGPSType: unknownGPSType)
    guard case .gps(let c?) = PhotoCleaner.check(jpeg, fileExtension: "jpg").kind else {
        Issue.record("ImageIO no longer reads the edited Exif"); return
    }
    #expect(abs(c.latitude - 55.7558) < 1e-4)

    let psd = PhotoSamples.makePSDWithEmbeddedJPEG(gps: true, embedded: jpeg)
    #expect(Set(try GPSScrubber.detectEmbedded(psd).map(\.kind)) == [unknownGPSType ? .unparsed : .exif])
    #expect(foundGPS(PhotoCleaner.check(psd, fileExtension: "psd")))
    #expect(throws: PhotoCleanError.gpsRemains) { try PhotoCleaner.clean(psd, fileExtension: "psd") }
}

/// The final review's hang, end to end: a JPEG followed by 1 MB of `<x:xmpmeta><a:GPS>` took seconds per 512 KB.
/// The broken packet holds a GPS-like name, so it counts as GPS.
@Test(.timeLimit(.minutes(1))) func checkWithBrokenXMPTailIsQuick() {
    let unit = Array("<x:xmpmeta><a:GPS>".utf8)
    let tail = Array([[UInt8]](repeating: unit, count: (1 << 20) / unit.count).joined())
    let data = PhotoSamples.make(.jpeg, gps: false) + Data(tail)
    #expect(PhotoCleaner.check(data, fileExtension: "jpg") == PhotoCheck(kind: .gps(nil), supported: true))
}

/// `moov/meta` with QuickTime keys and an ISO 6709 location after a HEIC's own boxes (as in an image sequence).
private func moovWithLocation() -> Data {
    func be32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - 8 * $0)) } }
    func box(_ type: [UInt8], _ payload: [UInt8]) -> [UInt8] { be32(8 + payload.count) + type + payload }
    func box(_ type: String, _ payload: [UInt8]) -> [UInt8] { box(Array(type.utf8), payload) }
    let key = Array("com.apple.quicktime.location.ISO6709".utf8)
    let hdlr = box("hdlr", [0, 0, 0, 0] + be32(0) + Array("mdta".utf8) + [UInt8](repeating: 0, count: 13))
    let keys = box("keys", [0, 0, 0, 0] + be32(1) + be32(8 + key.count) + Array("mdta".utf8) + key)
    let ilst = box("ilst", box(be32(1), box("data", be32(1) + be32(0) + Array("+55.7558+037.6173+150.000/".utf8))))
    return Data(box("moov", box("meta", hdlr + keys + ilst)))
}

/// ImageIO reads only the primary image, so it does not see a location in `moov`; the own detector does,
/// and no copy keeps it.
@Test func quickTimeLocationInMoovIsGPS() throws {
    let src = PhotoSamples.make(.heic, gps: false) + moovWithLocation()
    let info = try #require(PhotoInspector.inspect(src, fileExtension: "heic"))
    #expect(!info.hasGPS)
    #expect(try GPSScrubber.detect(src).map(\.kind) == [.location])
    #expect(PhotoCleaner.check(src, fileExtension: "heic") == PhotoCheck(kind: .gps(nil), supported: true))
    let out = try PhotoCleaner.clean(src, fileExtension: "heic")
    #expect(try GPSScrubber.detect(out).isEmpty)
    #expect(PhotoCleaner.check(out, fileExtension: "heic").kind == .noGPS)
}

@Test func cleanKeepsHEICDisparity() throws {
    let src = PhotoSamples.make(.heic, disparity: true)
    let out = try PhotoCleaner.clean(src, fileExtension: "heic")
    let info = try #require(PhotoInspector.inspect(out, fileExtension: "heic"))
    #expect(!info.hasGPS)
    #expect(info.auxiliaryTypes.contains(kCGImageAuxiliaryDataTypeDisparity as String))
}

@Test func cleanWithoutGPSReturnsSameBytes() throws {
    let data = PhotoSamples.make(.jpeg, gps: false)
    #expect(PhotoCleaner.check(data, fileExtension: "jpg") == PhotoCheck(kind: .noGPS, supported: true))
    #expect(try PhotoCleaner.clean(data, fileExtension: "jpg") == data)
}

/// Cut inside the Exif block (its GPS IFD starts at byte 168): ImageIO opens it as 0×0 and sees no GPS,
/// the detector cannot walk the cut TIFF. A byte copy would carry the GPS IFD head, so it is refused.
@Test func cleanFailsOnTruncatedJPEG() {
    let data = Data(PhotoSamples.make(.jpeg).prefix(200))
    #expect(PhotoCleaner.check(data, fileExtension: "jpg").kind == .notImage)
    #expect(throws: PhotoCleanError.self) { try PhotoCleaner.clean(data, fileExtension: "jpg") }
}

@Test func bmpIsUnsupported() throws {
    let data = PhotoSamples.make(.bmp, gps: false)
    #expect(PhotoCleaner.check(data, fileExtension: "bmp") == PhotoCheck(kind: .noGPS, supported: false))
    #expect(try PhotoCleaner.clean(data, fileExtension: "bmp") == data)
}

@Test func notImageCheck() {
    let data = Data("hello".utf8)
    #expect(PhotoCleaner.check(data, fileExtension: nil).kind == .notImage)
    #expect(throws: PhotoCleanError.notAnImage) { try PhotoCleaner.clean(data, fileExtension: nil) }
}

/// ImageIO refuses GPS nested in an XMP struct; the scrubber takes over and keeps the sibling City.
@Test(arguments: [("jpg", UTType.jpeg), ("heic", .heic)])
func cleanFallsBackOnNestedXMPGPS(ext: String, type: UTType) throws {
    let src = PhotoSamples.makeNestedXMPGPS(type)
    #expect(foundGPS(PhotoCleaner.check(src, fileExtension: ext)))
    let out = try PhotoCleaner.clean(src, fileExtension: ext)
    #expect(PhotoCleaner.check(out, fileExtension: ext).kind == .noGPS)
    #expect(out == (try GPSScrubber.scrub(src)).data)
    let copy = try #require(CGImageSourceCreateWithData(out as CFData, nil))
    let meta = try #require(CGImageSourceCopyMetadataAtIndex(copy, 0, nil))
    let city = CGImageMetadataCopyStringValueWithPath(meta, nil, "Iptc4xmpExt:LocationCreated.Iptc4xmpExt:City" as CFString)
    #expect(city as String? == "Moscow")
}

/// On the route without a fallback (PSD) an ImageIO refusal is its own error, not «GPS remains after cleaning».
/// Not reproducible end to end with generated samples: ImageIO always writes metadata into a PSD and drops
/// nested XMP from it, and a PSD holds one image.
@Test func imageIORefusalsMapToRefused() {
    #expect(PhotoCleaner.cleanError(.nestedGPS) == .refused(.nestedGPS))
    #expect(PhotoCleaner.cleanError(.gpsBeyondFirstImage) == .refused(.gpsBeyondFirstImage))
    #expect(PhotoCleaner.cleanError(.noMetadata) == .refused(.noMetadata))
    #expect(PhotoCleaner.cleanError(.cannotOpen) == .scrubFailed("ImageIO: cannotOpen"))
}

/// ImageIO only rewrites index 0; GPS on the second TIFF page goes to the scrubber.
@Test func cleanFallsBackOnGPSBeyondFirstImage() throws {
    let src = PhotoSamples.makeGPSOnSecondImage(.tiff)
    #expect(foundGPS(PhotoCleaner.check(src, fileExtension: "tiff")))
    let out = try PhotoCleaner.clean(src, fileExtension: "tiff")
    #expect(PhotoCleaner.check(out, fileExtension: "tiff").kind == .noGPS)
    #expect(out == (try GPSScrubber.scrub(src)).data)
    #expect(PhotoInspector.inspect(out, fileExtension: "tiff")?.imageCount == 2)
}

/// ImageIO reads no image size from some RAW files it recognizes (Panasonic RW2, Samsung SRW): by the ImageIO type
/// or by the extension, a RAW at 0×0 is still a photo. Any other 0×0 (a JPEG cut before its frame) is not.
@Test func zeroSizeIsUnreadableUnlessRAW() {
    func readable(_ type: String, _ ext: String?, _ w: Int, _ h: Int) -> Bool {
        PhotoCleaner.hasImage(typeIdentifier: type, fileExtension: ext, pixelWidth: w, pixelHeight: h)
    }
    #expect(readable("com.panasonic.rw2-raw-image", "RW2", 0, 0))
    #expect(readable("com.samsung.raw-image", nil, 0, 0))
    #expect(readable("public.tiff", "srw", 0, 0))
    #expect(!readable("public.jpeg", "jpg", 0, 0))
    #expect(!readable("public.tiff", nil, 0, 0))
    #expect(!readable("public.jpeg", "jpg", 64, 0))
    #expect(readable("public.jpeg", "jpg", 64, 48))
}

/// A GPS block counts only with a position field. ImageIO's view: `{GPS}` keys and GPS-named tags without one
/// (a camera without a GPS module writes the version alone) are not GPS; anything else, unknown keys included, is.
@Test func imageIOGPSCountsOnlyWithAPosition() {
    #expect(!PhotoInspector.hasPosition([kCGImagePropertyGPSVersion: [2, 3, 0, 0]]))
    #expect(!PhotoInspector.hasPosition([kCGImagePropertyGPSTimeStamp: "03:04:05", kCGImagePropertyGPSDateStamp: "2026:01:02",
                                         kCGImagePropertyGPSSatellites: "5", kCGImagePropertyGPSImgDirection: 90.0]))
    #expect(PhotoInspector.hasPosition([kCGImagePropertyGPSVersion: [2, 3, 0, 0], kCGImagePropertyGPSAltitude: 150.0]))
    #expect(PhotoInspector.hasPosition([kCGImagePropertyGPSDestLatitude: 55.0]))
    #expect(PhotoInspector.hasPosition(["SomethingNew" as CFString: 1]))
    for name in ["GPSVersionID", "GPSTimeStamp", "gpsMapDatum", "GPSImgDirection"] { #expect(!PhotoInspector.isPositionTag(name)) }
    for name in ["GPSLatitude", "GpsLongtitude", "GPSAltitude", "GPSAreaInformation", "Latitude"] { #expect(PhotoInspector.isPositionTag(name)) }
    #expect(!PhotoInspector.isPositionTag("CreateDate"))
}

/// End to end, a JPEG whose GPS block holds only the time and satellites: no GPS, no copy needed. With only
/// the altitude it is GPS, and the copy has none.
@Test func gpsWithoutPositionIsNoGPS() throws {
    let timeOnly = PhotoSamples.make(.jpeg, gpsFields: [kCGImagePropertyGPSTimeStamp: "03:04:05",
                                                         kCGImagePropertyGPSDateStamp: "2026:01:02",
                                                         kCGImagePropertyGPSSatellites: "5"])
    #expect(PhotoCleaner.check(timeOnly, fileExtension: "jpg") == PhotoCheck(kind: .noGPS, supported: true))
    #expect(try PhotoCleaner.clean(timeOnly, fileExtension: "jpg") == timeOnly)

    let altitudeOnly = PhotoSamples.make(.jpeg, gpsFields: [kCGImagePropertyGPSAltitude: 150.0,
                                                             kCGImagePropertyGPSAltitudeRef: 0])
    #expect(PhotoCleaner.check(altitudeOnly, fileExtension: "jpg") == PhotoCheck(kind: .gps(nil), supported: true))
    let out = try PhotoCleaner.clean(altitudeOnly, fileExtension: "jpg")
    #expect(PhotoCleaner.check(out, fileExtension: "jpg").kind == .noGPS)
    #expect(dateTimeOriginal(out) == sampleDate)
}
