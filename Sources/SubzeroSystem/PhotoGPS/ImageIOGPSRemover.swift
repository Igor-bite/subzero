import Foundation
import ImageIO

enum ImageIOGPSError: Error, Equatable {
    case cannotOpen
    case copyFailed(String)
}

/// Removes GPS metadata tags and copies the image through ImageIO without re-encoding.
/// `kCGImageMetadataShouldExcludeGPS` is deliberately not used: it keeps GPS for PNG/TIFF/HEIC/PSD
/// and drops all EXIF for JPEG.
enum ImageIOGPSRemover {
    static func strip(_ data: Data, typeIdentifier: String) throws -> Data {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { throw ImageIOGPSError.cannotOpen }
        guard let meta = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
              let mutable = CGImageMetadataCreateMutableCopy(meta)
        else { throw ImageIOGPSError.cannotOpen }
        for path in PhotoInspector.gpsPaths(in: mutable) {
            CGImageMetadataRemoveTagWithPath(mutable, nil, path as CFString)
        }
        let type = (CGImageSourceGetType(src) as String?) ?? typeIdentifier
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type as CFString, CGImageSourceGetCount(src), nil) else {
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
