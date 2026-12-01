import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Sample photos generated through ImageIO: 64x48 with `{GPS}` (55.7558 N, 37.6173 E) and `{Exif}`.
enum PhotoSamples {
    static func image() -> CGImage {
        let w = 64, h = 48
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for y in 0..<h {
            for x in 0..<w {
                ctx.setFillColor(red: CGFloat(x) / 64, green: CGFloat(y) / 48, blue: CGFloat((x * y) % 7) / 7, alpha: 1)
                ctx.fill(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        return ctx.makeImage()!
    }

    /// `gpsFields` replaces the default `{GPS}` dictionary.
    static func make(_ type: UTType, gps: Bool = true, disparity: Bool = false, gpsFields: [CFString: Any]? = nil) -> Data {
        var props: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifUserComment: "hello",
                kCGImagePropertyExifDateTimeOriginal: "2026:01:02 03:04:05",
            ] as [CFString: Any],
            kCGImageDestinationLossyCompressionQuality: 0.8,
        ]
        if let gpsFields {
            props[kCGImagePropertyGPSDictionary] = gpsFields
        } else if gps {
            props[kCGImagePropertyGPSDictionary] = [
                kCGImagePropertyGPSLatitude: 55.7558, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 37.6173, kCGImagePropertyGPSLongitudeRef: "E",
                kCGImagePropertyGPSAltitude: 150.0,
            ] as [CFString: Any]
        }
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image(), props as CFDictionary)
        if disparity {
            let dw = 16, dh = 12
            let info: [CFString: Any] = [
                kCGImageAuxiliaryDataInfoData: Data(count: dw * dh * 2),
                kCGImageAuxiliaryDataInfoDataDescription: [
                    kCGImagePropertyWidth: dw, kCGImagePropertyHeight: dh,
                    kCGImagePropertyBytesPerRow: dw * 2,
                    kCGImagePropertyPixelFormat: kCVPixelFormatType_DisparityFloat16,
                ] as [CFString: Any],
            ]
            CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypeDisparity, info as CFDictionary)
        }
        precondition(CGImageDestinationFinalize(dest), "cannot generate \(type.identifier) sample")
        return data as Data
    }

    /// XMP struct `Iptc4xmpExt:LocationCreated` holding `GPSLatitude` and `City` (nested GPS tag).
    static func makeNestedXMPGPS(_ type: UTType) -> Data {
        let ns = "http://iptc.org/std/Iptc4xmpExt/2008-02-29/" as CFString
        let m = CGImageMetadataCreateMutable()
        CGImageMetadataRegisterNamespaceForPrefix(m, ns, "Iptc4xmpExt" as CFString, nil)
        func tag(_ ns: CFString, _ prefix: String, _ name: String, _ type: CGImageMetadataType, _ v: CFTypeRef) -> CGImageMetadataTag {
            CGImageMetadataTagCreate(ns, prefix as CFString, name as CFString, type, v)!
        }
        let lat = tag(kCGImageMetadataNamespaceExif, "exif", "GPSLatitude", .string, "55,45.348N" as CFString)
        let city = tag(ns, "Iptc4xmpExt", "City", .string, "Moscow" as CFString)
        let location = tag(ns, "Iptc4xmpExt", "LocationCreated", .structure,
                           ["exif:GPSLatitude": lat, "Iptc4xmpExt:City": city] as CFDictionary)
        CGImageMetadataSetTagWithPath(m, nil, "Iptc4xmpExt:LocationCreated" as CFString, location)
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImageAndMetadata(dest, image(), m, nil)
        precondition(CGImageDestinationFinalize(dest), "cannot generate nested XMP sample")
        return data as Data
    }

    /// Two images; GPS only on the second one.
    static func makeGPSOnSecondImage(_ type: UTType) -> Data {
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 2, nil)!
        CGImageDestinationAddImage(dest, image(), nil)
        CGImageDestinationAddImage(dest, image(), [kCGImagePropertyGPSDictionary: [
            kCGImagePropertyGPSLatitude: 55.7558, kCGImagePropertyGPSLatitudeRef: "N",
            kCGImagePropertyGPSLongitude: 37.6173, kCGImagePropertyGPSLongitudeRef: "E",
        ] as [CFString: Any]] as CFDictionary)
        precondition(CGImageDestinationFinalize(dest), "cannot generate two-image sample")
        return data as Data
    }

    /// PSD (with or without GPS of its own) whose layer and mask section ends with an `8BIMlnk2` block holding
    /// `embedded` (by default `make(.jpeg)`, GPS in its Exif), the way Photoshop keeps a smart object's original file.
    static func makePSDWithEmbeddedJPEG(gps: Bool = false, embedded: Data? = nil) -> Data {
        let bytes = [UInt8](make(psd, gps: gps))
        func u32(_ at: Int) -> Int { (0..<4).reduce(0) { $0 << 8 | Int(bytes[at + $1]) } }
        func be32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - 8 * $0)) } }
        // 26-byte header, then color mode data, image resources, layer and mask info: each a u32 length + body.
        let resources = 26 + 4 + u32(26)
        let layers = resources + 4 + u32(resources)
        let layersEnd = layers + 4 + u32(layers)
        var jpeg = [UInt8](embedded ?? make(.jpeg))
        while jpeg.count % 4 != 0 { jpeg.append(0) }
        let block = Array("8BIMlnk2".utf8) + be32(jpeg.count) + jpeg
        return Data(Array(bytes[..<layers]) + be32(u32(layers) + block.count)
            + Array(bytes[(layers + 4)..<layersEnd]) + block + Array(bytes[layersEnd...]))
    }

    /// `make(.jpeg)` with its Exif edited in place: `nextIFD` replaces IFD0's next-IFD pointer, `unknownGPSType`
    /// gives the last GPS IFD entry (GPSAltitude) a type TIFF does not define. ImageIO still reads the coordinates
    /// of both; the scrubber walks the first (the chain just ends) but not the second.
    static func makeJPEGWithEditedExif(nextIFD: Int? = nil, unknownGPSType: Bool = false) -> Data {
        var b = [UInt8](make(.jpeg))
        let exif = Array("Exif".utf8) + [0, 0]
        let app1 = (0..<(b.count - 10)).first { b[$0] == 0xFF && b[$0 + 1] == 0xE1 && b[($0 + 4)..<($0 + 10)].elementsEqual(exif) }!
        let tiff = app1 + 10
        let big = b[tiff] == 0x4D
        func read(_ at: Int, _ n: Int) -> Int {
            let s = b[at..<(at + n)]
            return big ? s.reduce(0) { $0 << 8 | Int($1) } : s.reversed().reduce(0) { $0 << 8 | Int($1) }
        }
        func write(_ at: Int, _ n: Int, _ v: Int) {
            for k in 0..<n { b[at + k] = UInt8(truncatingIfNeeded: v >> (8 * (big ? n - 1 - k : k))) }
        }
        let ifd0 = tiff + read(tiff + 4, 4)
        let count = read(ifd0, 2)
        if let nextIFD { write(ifd0 + 2 + 12 * count, 4, nextIFD) }
        if unknownGPSType {
            let pointer = (0..<count).map { ifd0 + 2 + 12 * $0 }.first { read($0, 2) == 0x8825 }!
            let gps = tiff + read(pointer + 8, 4)
            write(gps + 2 + 12 * (read(gps, 2) - 1) + 2, 2, 99)
        }
        return Data(b)
    }

    static let psd = UTType("com.adobe.photoshop-image")!
    static let avif = UTType("public.avif")!
}
