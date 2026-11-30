import Foundation
import ImageIO

enum ImageIOGPSError: Error, Equatable {
    case cannotOpen
    /// A GPS tag is a child of an XMP struct/array; ImageIO cannot remove it safely (the call crashes).
    case nestedGPS
    /// A secondary image carries GPS; only index 0 is rewritten here.
    case gpsBeyondFirstImage
    /// Index 0 has no metadata block.
    case noMetadata
    case copyFailed(String)
}

/// Removes GPS metadata tags and copies the image through ImageIO without re-encoding.
/// `kCGImageMetadataShouldExcludeGPS` is deliberately not used: it keeps GPS for PNG/TIFF/HEIC/PSD
/// and drops all EXIF for JPEG.
enum ImageIOGPSRemover {
    static func strip(_ data: Data, typeIdentifier: String) throws -> Data {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { throw ImageIOGPSError.cannotOpen }
        let count = CGImageSourceGetCount(src)
        for i in 1..<max(count, 1) where PhotoInspector.imageHasGPS(src, index: i) {
            throw ImageIOGPSError.gpsBeyondFirstImage
        }
        guard let meta = CGImageSourceCopyMetadataAtIndex(src, 0, nil) else { throw ImageIOGPSError.noMetadata }
        guard let mutable = CGImageMetadataCreateMutableCopy(meta) else { throw ImageIOGPSError.cannotOpen }
        let paths = PhotoInspector.gpsPaths(in: mutable)
        // Removing a nested path (struct/array child) crashes ImageIO: refuse before touching anything.
        if paths.contains(where: { $0.contains(".") || $0.contains("[") }) { throw ImageIOGPSError.nestedGPS }
        for path in paths {
            CGImageMetadataRemoveTagWithPath(mutable, nil, path as CFString)
        }
        let type = (CGImageSourceGetType(src) as String?) ?? typeIdentifier
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type as CFString, count, nil) else {
            throw ImageIOGPSError.copyFailed("no destination for \(type)")
        }
        var error: Unmanaged<CFError>?
        let options: [CFString: Any] = [kCGImageDestinationMetadata: mutable, kCGImageDestinationMergeMetadata: false]
        guard CGImageDestinationCopyImageSource(dest, src, options as CFDictionary, &error) else {
            throw ImageIOGPSError.copyFailed(error?.takeRetainedValue().localizedDescription ?? "copy failed")
        }
        return out as Data
    }
}
