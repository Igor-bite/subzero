import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import SubzeroSystem

@Test func inspectReadsCoordinates() throws {
    let info = try #require(PhotoInspector.inspect(PhotoSamples.make(.jpeg), fileExtension: "jpg"))
    #expect(info.hasGPS)
    let c = try #require(info.coordinate)
    #expect(abs(c.latitude - 55.7558) < 1e-4 && abs(c.longitude - 37.6173) < 1e-4)
}

@Test func inspectWithoutGPS() throws {
    let info = try #require(PhotoInspector.inspect(PhotoSamples.make(.png, gps: false), fileExtension: "png"))
    #expect(!info.hasGPS)
    #expect(info.coordinate == nil)
}

@Test func inspectNonImageIsNil() {
    #expect(PhotoInspector.inspect(Data("hello".utf8), fileExtension: nil) == nil)
}

@Test func inspectReportsAuxiliaryTypes() throws {
    let info = try #require(PhotoInspector.inspect(PhotoSamples.make(.heic, disparity: true), fileExtension: "heic"))
    #expect(info.auxiliaryTypes.contains(kCGImageAuxiliaryDataTypeDisparity as String))
}

@Test func routesByType() {
    let d = PhotoSamples.make(.jpeg)
    func route(_ id: String) -> PhotoRoute { PhotoRouting.route(typeIdentifier: id, fileExtension: nil, data: d) }
    #expect(route("public.jpeg") == .imageIO(fallback: true))
    #expect(route("public.heic") == .imageIO(fallback: true))
    #expect(route("public.tiff") == .imageIO(fallback: true))
    #expect(route("com.adobe.photoshop-image") == .imageIO(fallback: false))
    #expect(route("public.png") == .scrubber)
    #expect(route("public.avif") == .scrubber)
    #expect(route("com.compuserve.gif") == .scrubber)
    #expect(route("com.microsoft.bmp") == .unsupported)
}

@Test func rawExtensionRoutesToScrubber() {
    let tiff = PhotoSamples.make(.tiff)
    #expect(PhotoRouting.route(typeIdentifier: "public.tiff", fileExtension: "nef", data: tiff) == .scrubber)
    #expect(PhotoRouting.route(typeIdentifier: "public.tiff", fileExtension: "nef", data: Data("junk".utf8)) == .unsupported)
}

@Test(arguments: [UTType.jpeg, .heic, .tiff, PhotoSamples.psd])
func stripRemovesGPSKeepsExif(_ type: UTType) throws {
    let src = PhotoSamples.make(type)
    let original = try #require(PhotoInspector.inspect(src, fileExtension: nil))
    #expect(original.hasGPS)
    let out = try ImageIOGPSRemover.strip(src, typeIdentifier: type.identifier)
    let info = try #require(PhotoInspector.inspect(out, fileExtension: nil))
    #expect(!info.hasGPS)
    #expect(info.metadataPaths.isSuperset(of: original.metadataPaths), "missing: \(original.metadataPaths.subtracting(info.metadataPaths))")
    #expect(info.imageCount == original.imageCount)
}

@Test func stripKeepsHEICDisparity() throws {
    let src = PhotoSamples.make(.heic, disparity: true)
    let out = try ImageIOGPSRemover.strip(src, typeIdentifier: UTType.heic.identifier)
    let info = try #require(PhotoInspector.inspect(out, fileExtension: nil))
    #expect(!info.hasGPS)
    #expect(info.auxiliaryTypes.contains(kCGImageAuxiliaryDataTypeDisparity as String))
}

@Test func stripFailsOnGarbage() {
    #expect(throws: (any Error).self) { try ImageIOGPSRemover.strip(Data("hello".utf8), typeIdentifier: "public.jpeg") }
}

@Test func inspectSeesExifMetadataPaths() throws {
    let info = try #require(PhotoInspector.inspect(PhotoSamples.make(.jpeg), fileExtension: nil))
    #expect(info.metadataPaths.contains { $0.contains("exif:UserComment") })
    #expect(!info.metadataPaths.contains { $0.localizedCaseInsensitiveContains("gps") })
}

@Test(arguments: [UTType.jpeg, .heic])
func nestedXMPGPSIsDetectedAndRefused(_ type: UTType) throws {
    let src = PhotoSamples.makeNestedXMPGPS(type)
    let info = try #require(PhotoInspector.inspect(src, fileExtension: nil))
    #expect(info.hasGPS)
    #expect(throws: ImageIOGPSError.nestedGPS) { try ImageIOGPSRemover.strip(src, typeIdentifier: type.identifier) }
}

@Test func stripRefusesGPSBeyondFirstImage() throws {
    let src = PhotoSamples.makeGPSOnSecondImage(.tiff)
    let info = try #require(PhotoInspector.inspect(src, fileExtension: nil))
    #expect(info.imageCount == 2 && info.hasGPS)
    #expect(throws: ImageIOGPSError.gpsBeyondFirstImage) { try ImageIOGPSRemover.strip(src, typeIdentifier: UTType.tiff.identifier) }
}
