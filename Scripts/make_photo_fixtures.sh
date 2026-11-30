#!/usr/bin/env bash
# Writes the WebP and JPEG XL test fixtures with GPS to Tests/SubzeroSystemTests/Fixtures.
# Needs: brew install webp jpeg-xl
# Source: a 64x48 JPEG with {GPS} (55.7558 N, 37.6173 E) and {Exif}, as PhotoSamples.make(.jpeg).
# The JXL is a lossless JPEG transcode: its Exif lands in a Brotli-compressed `brob` box.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT="$ROOT/Tests/SubzeroSystemTests/Fixtures"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$OUT"

swift - "$TMP/in.jpg" <<'SWIFT'
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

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
let props: [CFString: Any] = [
    kCGImagePropertyExifDictionary: [
        kCGImagePropertyExifUserComment: "hello",
        kCGImagePropertyExifDateTimeOriginal: "2026:01:02 03:04:05",
    ] as [CFString: Any],
    kCGImagePropertyGPSDictionary: [
        kCGImagePropertyGPSLatitude: 55.7558, kCGImagePropertyGPSLatitudeRef: "N",
        kCGImagePropertyGPSLongitude: 37.6173, kCGImagePropertyGPSLongitudeRef: "E",
        kCGImagePropertyGPSAltitude: 150.0,
    ] as [CFString: Any],
    kCGImageDestinationLossyCompressionQuality: 0.8,
]
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, ctx.makeImage()!, props as CFDictionary)
guard CGImageDestinationFinalize(dest) else { fatalError("cannot write \(url.path)") }
SWIFT

cwebp -quiet -metadata exif,xmp "$TMP/in.jpg" -o "$OUT/gps.webp"
cjxl --quiet --lossless_jpeg=1 "$TMP/in.jpg" "$OUT/gps.jxl"

# Both fixtures must carry the coordinates as ImageIO reads them.
swift - "$OUT/gps.webp" "$OUT/gps.jxl" <<'SWIFT'
import Foundation
import ImageIO

for path in CommandLine.arguments.dropFirst() {
    let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil)
    let props = src.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]
    let gps = props?[kCGImagePropertyGPSDictionary] as? [CFString: Any]
    guard let lat = gps?[kCGImagePropertyGPSLatitude] as? Double, abs(lat - 55.7558) < 1e-4 else {
        fatalError("\(path): no GPS latitude as ImageIO reads it")
    }
}
SWIFT

ls -l "$OUT"
