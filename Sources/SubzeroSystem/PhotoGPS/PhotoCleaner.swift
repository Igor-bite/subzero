import Foundation
import SubzeroCore
import UniformTypeIdentifiers

/// Read-only verdict for one file.
public struct PhotoCheck: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// GPS found; the coordinate is nil when only the own detector or a non-coordinate GPS tag saw it, including
        /// a structure the detector could not parse that may hold GPS (`GPSFinding.Kind.unparsed`).
        case gps(PhotoCoordinate?)
        case noGPS
        case notImage
    }
    public let kind: Kind
    /// A route exists to clean this format (`PhotoRouting.route` is not `.unsupported`).
    public let supported: Bool
}

public enum PhotoCleanError: Error, Equatable, Sendable {
    case unsupportedFormat
    case notAnImage
    case gpsRemains
    case metadataLost([String])
    case imageChanged(String)
    case scrubFailed(String)
    /// ImageIO refused to rewrite this file and the format has no scrubber fallback (PSD).
    case refused(Refusal)

    public enum Refusal: Equatable, Sendable {
        /// A GPS tag sits inside an XMP struct or array.
        case nestedGPS
        /// A secondary image carries GPS.
        case gpsBeyondFirstImage
        /// The first image has no metadata block.
        case noMetadata
    }
}

public enum PhotoCleaner {
    /// ImageIO plus the own detector (embedded sweep for unknown containers). Any finding, `.unparsed` included, is GPS.
    /// A detector error counts as no finding: this is read-only, `clean` surfaces it. Data ImageIO cannot open, or reads
    /// no image size from while it is not RAW (`hasImage`), is `.notImage`.
    public static func check(_ data: Data, fileExtension: String?) -> PhotoCheck {
        guard let info = readable(data, fileExtension: fileExtension) else {
            return PhotoCheck(kind: .notImage, supported: false)
        }
        let route = PhotoRouting.route(typeIdentifier: info.typeIdentifier, fileExtension: fileExtension, data: data)
        let found = info.hasGPS || !((try? detect(data)) ?? []).isEmpty
        return PhotoCheck(kind: found ? .gps(info.coordinate) : .noGPS, supported: route != .unsupported)
    }

    /// Returns a copy without GPS, verified by ImageIO and the own detector, or `data` itself when there is no GPS.
    /// Throws `PhotoCleanError`. Unlike `check`, an own-detector error here is an error, not "no GPS".
    public static func clean(_ data: Data, fileExtension: String?) throws -> Data {
        guard let info = readable(data, fileExtension: fileExtension) else { throw PhotoCleanError.notAnImage }
        guard try info.hasGPS || !scrubbing({ try detect(data) }).isEmpty else { return data }

        switch PhotoRouting.route(typeIdentifier: info.typeIdentifier, fileExtension: fileExtension, data: data) {
        case .unsupported:
            throw PhotoCleanError.unsupportedFormat
        case .scrubber:
            return try viaScrubber(data, original: info, fileExtension: fileExtension)
        case .imageIO(let fallback):
            do {
                let copy: Data
                do {
                    copy = try ImageIOGPSRemover.strip(data, typeIdentifier: info.typeIdentifier)
                } catch let error as ImageIOGPSError {
                    throw cleanError(error)
                }
                try verify(original: info, copy: copy, fileExtension: fileExtension, strict: true)
                return copy
            } catch {
                guard fallback else { throw error }
                return try viaScrubber(data, original: info, fileExtension: fileExtension)
            }
        }
    }

    private static func viaScrubber(_ data: Data, original: PhotoInfo, fileExtension: String?) throws -> Data {
        let copy = try scrubbing { try GPSScrubber.scrub(data).data }
        try verify(original: original, copy: copy, fileExtension: fileExtension, strict: false)
        return copy
    }

    /// Spec «Перепроверка копии». Any own-detector finding in the copy, `.unparsed` included, is `.gpsRemains`: a block
    /// the scrubber could not parse was left as is, and ImageIO may still read GPS there.
    /// `strict` (ImageIO route): same size, auxiliary data and metadata as the original.
    private static func verify(original: PhotoInfo, copy: Data, fileExtension: String?, strict: Bool) throws {
        guard let info = readable(copy, fileExtension: fileExtension) else {
            throw PhotoCleanError.imageChanged("copy does not open")
        }
        if info.hasGPS { throw PhotoCleanError.gpsRemains }
        if try !scrubbing({ try detect(copy) }).isEmpty { throw PhotoCleanError.gpsRemains }
        guard info.imageCount == original.imageCount else {
            throw PhotoCleanError.imageChanged("image count \(original.imageCount) → \(info.imageCount)")
        }
        guard strict else { return }
        guard info.pixelWidth == original.pixelWidth, info.pixelHeight == original.pixelHeight else {
            throw PhotoCleanError.imageChanged(
                "size \(original.pixelWidth)×\(original.pixelHeight) → \(info.pixelWidth)×\(info.pixelHeight)")
        }
        guard info.auxiliaryTypes == original.auxiliaryTypes else {
            throw PhotoCleanError.imageChanged(
                "auxiliary data \(original.auxiliaryTypes.sorted()) → \(info.auxiliaryTypes.sorted())")
        }
        let lost = original.metadataPaths.subtracting(info.metadataPaths)
            .union(original.propertyGroups.subtracting(info.propertyGroups))
        if !lost.isEmpty { throw PhotoCleanError.metadataLost(lost.sorted()) }
    }

    /// ImageIO opens the data and reads the image size (or the image is RAW, see `hasImage`).
    private static func readable(_ data: Data, fileExtension: String?) -> PhotoInfo? {
        guard let info = PhotoInspector.inspect(data, fileExtension: fileExtension),
              hasImage(typeIdentifier: info.typeIdentifier, fileExtension: fileExtension,
                       pixelWidth: info.pixelWidth, pixelHeight: info.pixelHeight)
        else { return nil }
        return info
    }

    /// ImageIO read an image size, or the image is RAW by its ImageIO type or its extension. A JPEG cut before its
    /// frame header opens as 0×0 with its Exif unreadable, so neither ImageIO nor the detector would see GPS left
    /// in it. ImageIO reads no size from some valid RAW files too (Panasonic RW2, Samsung SRW), but RAW goes to
    /// the own scrubber, whose detector walks the whole TIFF structure.
    static func hasImage(typeIdentifier: String, fileExtension: String?, pixelWidth: Int, pixelHeight: Int) -> Bool {
        if pixelWidth > 0, pixelHeight > 0 { return true }
        let types = [UTType(typeIdentifier), fileExtension.flatMap { UTType(filenameExtension: $0) }]
        return types.contains { $0?.conforms(to: .rawImage) == true }
    }

    /// Own detector findings. A container it cannot parse (PSD, BMP…) still gets the embedded Exif/XMP sweep:
    /// a PSD smart object keeps its original JPEG, GPS included, where ImageIO does not look.
    private static func detect(_ data: Data) throws -> [GPSFinding] {
        GPSScrubber.container(of: data) == nil ? try GPSScrubber.detectEmbedded(data) : try GPSScrubber.detect(data)
    }

    /// Own scrubber/detector errors (`GPSScrubError`) as `.scrubFailed`.
    private static func scrubbing<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch {
            throw PhotoCleanError.scrubFailed(String(describing: error))
        }
    }

    /// ImageIO refusing a file it reads fine is not «GPS remains after cleaning»: nothing was cleaned.
    static func cleanError(_ error: ImageIOGPSError) -> PhotoCleanError {
        switch error {
        case .nestedGPS: .refused(.nestedGPS)
        case .gpsBeyondFirstImage: .refused(.gpsBeyondFirstImage)
        case .noMetadata: .refused(.noMetadata)
        case .cannotOpen, .copyFailed: .scrubFailed("ImageIO: \(error)")
        }
    }
}
