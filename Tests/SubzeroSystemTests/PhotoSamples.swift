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

    static func make(_ type: UTType, gps: Bool = true, disparity: Bool = false) -> Data {
        var props: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifUserComment: "hello",
                kCGImagePropertyExifDateTimeOriginal: "2026:01:02 03:04:05",
            ] as [CFString: Any],
            kCGImageDestinationLossyCompressionQuality: 0.8,
        ]
        if gps {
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

    static let psd = UTType("com.adobe.photoshop-image")!
    static let avif = UTType("public.avif")!
}
