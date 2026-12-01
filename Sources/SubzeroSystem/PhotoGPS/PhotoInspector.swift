import Foundation
import ImageIO
import SubzeroCore
import UniformTypeIdentifiers

public struct PhotoCoordinate: Equatable, Sendable {
    public let latitude: Double
    public let longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

public struct PhotoInfo: Equatable, Sendable {
    public let typeIdentifier: String
    public let imageCount: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    /// Any image index has a `{GPS}` field or a GPS-named metadata tag with a position (`PhotoInspector.hasPosition`,
    /// `isPositionTag`). A GPS block with only the version, time or other non-position fields does not count.
    public let hasGPS: Bool
    /// First index that has both latitude and longitude; S and W are negative.
    public let coordinate: PhotoCoordinate?
    /// Index 0: depth, disparity, portrait matte, HDR gain map, ISO gain map.
    public let auxiliaryTypes: Set<String>
    /// Index 0: `CGImageMetadata` tag paths, GPS-named tags excluded.
    public let metadataPaths: Set<String>
    /// Index 0: top-level property keys except `{GPS}`.
    public let propertyGroups: Set<String>
}

public enum PhotoInspector {
    /// nil when ImageIO cannot open the data.
    public static func inspect(_ data: Data, fileExtension: String?) -> PhotoInfo? {
        var options: [CFString: Any] = [:]
        if let ext = fileExtension, let type = UTType(filenameExtension: ext) {
            options[kCGImageSourceTypeIdentifierHint] = type.identifier
        }
        guard let src = CGImageSourceCreateWithData(data as CFData, options as CFDictionary),
              let type = CGImageSourceGetType(src) as String?
        else { return nil }
        let count = CGImageSourceGetCount(src)
        guard count > 0 else { return nil }

        var hasGPS = false
        var coordinate: PhotoCoordinate?
        for i in 0..<count {
            let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]
            if let gps = props?[kCGImagePropertyGPSDictionary] as? [CFString: Any], !gps.isEmpty, coordinate == nil {
                coordinate = Self.coordinate(from: gps)
            }
            if !hasGPS { hasGPS = imageHasGPS(src, index: i) }
        }

        let props0 = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        var paths: Set<String> = []
        if let meta = CGImageSourceCopyMetadataAtIndex(src, 0, nil) {
            paths = allTagPaths(in: meta).subtracting(gpsPaths(in: meta))
        }
        let auxiliaryKinds: [CFString] = [
            kCGImageAuxiliaryDataTypeDepth, kCGImageAuxiliaryDataTypeDisparity,
            kCGImageAuxiliaryDataTypePortraitEffectsMatte, kCGImageAuxiliaryDataTypeHDRGainMap,
            kCGImageAuxiliaryDataTypeISOGainMap,
    ]
        let aux = Set(auxiliaryKinds.compactMap { kind in
            CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kind) != nil ? kind as String : nil
        })
        return PhotoInfo(
            typeIdentifier: type,
            imageCount: count,
            pixelWidth: (props0[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0,
            pixelHeight: (props0[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0,
            hasGPS: hasGPS,
            coordinate: coordinate,
            auxiliaryTypes: aux,
            metadataPaths: paths,
            propertyGroups: Set(props0.keys.map { $0 as String }).subtracting([kCGImagePropertyGPSDictionary as String])
        )
    }

    /// `{GPS}` dictionary with a position field, or a GPS-named metadata tag with a position, at this index.
    static func imageHasGPS(_ src: CGImageSource, index: Int) -> Bool {
        let props = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any]
        if let gps = props?[kCGImagePropertyGPSDictionary] as? [CFString: Any], hasPosition(gps) { return true }
        guard let meta = CGImageSourceCopyMetadataAtIndex(src, index, nil) else { return false }
        var found = false
        enumerate(meta) { _, name in if !found, isPositionTag(name) { found = true } }
        return found
    }

    /// `{GPS}` keys without a position: version, datum, time and date, satellites, status, measure mode, DOP,
    /// speed, track, image direction, processing method, differential correction, positioning error. The same fields
    /// the own detector ignores in a GPS IFD (`TIFFGPS.nonPositionTags`): a camera without a GPS module writes the
    /// version alone (Canon CR3).
    private static let nonPositionKeys: Set<String> = Set([
        kCGImagePropertyGPSVersion, kCGImagePropertyGPSMapDatum, kCGImagePropertyGPSTimeStamp,
        kCGImagePropertyGPSDateStamp, kCGImagePropertyGPSSatellites, kCGImagePropertyGPSStatus,
        kCGImagePropertyGPSMeasureMode, kCGImagePropertyGPSDOP, kCGImagePropertyGPSSpeed, kCGImagePropertyGPSSpeedRef,
        kCGImagePropertyGPSTrack, kCGImagePropertyGPSTrackRef, kCGImagePropertyGPSImgDirection,
        kCGImagePropertyGPSImgDirectionRef, kCGImagePropertyGPSProcessingMethod, kCGImagePropertyGPSDifferental,
        kCGImagePropertyGPSHPositioningError,
    ].map { $0 as String })

    /// The same fields as metadata tag names (`exif:GPSVersionID` …), lowercased.
    private static let nonPositionTags: Set<String> = [
        "gpsversionid", "gpsmapdatum", "gpstimestamp", "gpsdatestamp", "gpssatellites", "gpsstatus",
        "gpsmeasuremode", "gpsdop", "gpsspeed", "gpsspeedref", "gpstrack", "gpstrackref", "gpsimgdirection",
        "gpsimgdirectionref", "gpsprocessingmethod", "gpsdifferential", "gpshpositioningerror",
    ]

    /// A `{GPS}` dictionary with any key other than the known non-position ones: unknown keys count.
    static func hasPosition(_ gps: [CFString: Any]) -> Bool {
        gps.keys.contains { !nonPositionKeys.contains($0 as String) }
    }

    /// A GPS-named tag (`GPSTagName`) other than the known non-position ones: unknown and vendor names count.
    static func isPositionTag(_ name: String) -> Bool {
        GPSTagName.matches(name) && !nonPositionTags.contains(name.lowercased())
    }

    private static func coordinate(from gps: [CFString: Any]) -> PhotoCoordinate? {
        guard let lat = (gps[kCGImagePropertyGPSLatitude] as? NSNumber)?.doubleValue,
              let lon = (gps[kCGImagePropertyGPSLongitude] as? NSNumber)?.doubleValue
        else { return nil }
        let south = (gps[kCGImagePropertyGPSLatitudeRef] as? String)?.uppercased() == "S"
        let west = (gps[kCGImagePropertyGPSLongitudeRef] as? String)?.uppercased() == "W"
        return PhotoCoordinate(latitude: south ? -abs(lat) : abs(lat), longitude: west ? -abs(lon) : abs(lon))
    }

    /// Paths of all tags (recursive) whose local name is GPS-named.
    static func gpsPaths(in metadata: CGImageMetadata) -> [String] {
        var out: [String] = []
        enumerate(metadata) { path, name in if GPSTagName.matches(name) { out.append(path) } }
        return out
    }

    private static func allTagPaths(in metadata: CGImageMetadata) -> Set<String> {
        var out: Set<String> = []
        enumerate(metadata) { path, _ in out.insert(path) }
        return out
    }

    private static func enumerate(_ metadata: CGImageMetadata, _ body: (String, String) -> Void) {
        withoutActuallyEscaping(body) { body in
            CGImageMetadataEnumerateTagsUsingBlock(metadata, nil, [kCGImageMetadataEnumerateRecursively: true] as CFDictionary) { path, tag in
                body(path as String, CGImageMetadataTagCopyName(tag) as String? ?? "")
                return true
            }
        }
    }
}
