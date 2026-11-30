import Foundation
import SubzeroCore
import UniformTypeIdentifiers

public enum PhotoRoute: Equatable, Sendable {
    /// ImageIO rewrite; `fallback` means the own scrubber can take over if ImageIO loses data.
    case imageIO(fallback: Bool)
    case scrubber
    case unsupported
}

public enum PhotoRouting {
    private static let imageIOWithFallback: Set<String> = ["public.jpeg", "public.heic", "public.heif", "public.tiff"]
    private static let imageIOOnly: Set<String> = ["com.adobe.photoshop-image"]
    private static let scrubberTypes: Set<String> = [
        "public.png", "org.webmproject.webp", "public.avif", "public.jpeg-xl",
        "com.compuserve.gif", "public.mpo-image",
    ]

    public static func route(typeIdentifier: String, fileExtension: String?, data: Data) -> PhotoRoute {
        // RAW files are often reported as public.tiff by content: decide by extension first.
        if let ext = fileExtension, let type = UTType(filenameExtension: ext), type.conforms(to: .rawImage) {
            return GPSScrubber.container(of: data) != nil ? .scrubber : .unsupported
        }
        if imageIOWithFallback.contains(typeIdentifier) { return .imageIO(fallback: true) }
        if imageIOOnly.contains(typeIdentifier) { return .imageIO(fallback: false) }
        if scrubberTypes.contains(typeIdentifier) { return .scrubber }
        if let type = UTType(typeIdentifier), type.conforms(to: .rawImage), GPSScrubber.container(of: data) != nil {
            return .scrubber
        }
        return .unsupported
    }
}
