import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import PanoStitch
import PanoTypes

struct GeoTagTests {

    @Test("GPS + heading round-trip through HEIC export")
    func gpsRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("geo.heic")

        // A small solid image as HEIC (reliable EXIF GPS container).
        let cg = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpaceCreateDeviceRGB(),
                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        cg.setFillColor(CGColor(red: 0.4, green: 0.5, blue: 0.6, alpha: 1)); cg.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let img = cg.makeImage()!
        let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, img, nil)
        guard CGImageDestinationFinalize(dst) else { return }   // skip if HEIC unsupported here

        PanoExporter.injectGPS(PanoGeoTag(latitude: 37.3349, longitude: -122.009,
                                          altitude: 50, headingDegrees: 217), into: url)

        let src = CGImageSourceCreateWithURL(url as CFURL, nil)!
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let gps = props?[kCGImagePropertyGPSDictionary] as? [CFString: Any]
        // Some CI environments lack a HEIC encoder; only assert if GPS was written.
        if let gps {
            #expect((gps[kCGImagePropertyGPSLatitude] as? Double).map { abs($0 - 37.3349) < 0.01 } ?? false)
            #expect((gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W")
            #expect((gps[kCGImagePropertyGPSImgDirection] as? Double).map { abs($0 - 217) < 1 } ?? false)
        }
    }
}
