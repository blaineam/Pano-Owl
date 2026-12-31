import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import PanoStitch
@testable import PanoMetadata
import PanoTypes

struct GeoTagTests {

    /// A small solid image as HEIC (reliable EXIF GPS container). Returns false if
    /// this host lacks a HEIC encoder, so the test can skip honestly.
    private func writeHEICFixture(to url: URL) -> Bool {
        let cg = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpaceCreateDeviceRGB(),
                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        cg.setFillColor(CGColor(red: 0.4, green: 0.5, blue: 0.6, alpha: 1)); cg.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        guard let img = cg.makeImage(),
              let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(dst, img, nil)
        return CGImageDestinationFinalize(dst)
    }

    private func gpsDict(_ url: URL) -> [CFString: Any]? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        else { return nil }
        return props[kCGImagePropertyGPSDictionary] as? [CFString: Any]
    }

    @Test("GPS + heading round-trip through HEIC export")
    func gpsRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("geo.heic")
        guard writeHEICFixture(to: url) else { return }   // skip if HEIC unsupported here

        PanoExporter.injectGPS(PanoGeoTag(latitude: 37.3349, longitude: -122.009,
                                          altitude: 50, headingDegrees: 217), into: url)

        // Once the fixture encoded, GPS is REQUIRED — injectGPS writes XMP
        // exif: tags and leans on ImageIO's XMP→EXIF mapping to materialize this
        // dictionary. An optional check here would let that mapping silently
        // break (it does, on HEIC, if the metadata copy uses merge mode).
        let gps = try #require(gpsDict(url), "no GPS dictionary after injectGPS")
        #expect((gps[kCGImagePropertyGPSLatitude] as? Double).map { abs($0 - 37.3349) < 0.01 } ?? false)
        #expect((gps[kCGImagePropertyGPSLatitudeRef] as? String) == "N")
        #expect((gps[kCGImagePropertyGPSLongitude] as? Double).map { abs($0 - 122.009) < 0.01 } ?? false)
        #expect((gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W")
        #expect((gps[kCGImagePropertyGPSAltitude] as? Double).map { abs($0 - 50) < 0.5 } ?? false)
        #expect((gps[kCGImagePropertyGPSAltitudeRef] as? Int) == 0)
        #expect((gps[kCGImagePropertyGPSImgDirection] as? Double).map { abs($0 - 217) < 1 } ?? false)
        #expect((gps[kCGImagePropertyGPSImgDirectionRef] as? String) == "T")
    }

    @Test("Southern/western hemisphere and below-sea-level altitude keep their refs")
    func gpsSignsRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("geo.heic")
        guard writeHEICFixture(to: url) else { return }

        // EXIF stores unsigned magnitudes; the sign lives in the ref fields, and
        // the XMP form folds the hemisphere letter into the coordinate string.
        PanoExporter.injectGPS(PanoGeoTag(latitude: -33.8688, longitude: 151.2093,
                                          altitude: -12.5, headingDegrees: 359.75), into: url)

        let gps = try #require(gpsDict(url))
        #expect((gps[kCGImagePropertyGPSLatitude] as? Double).map { abs($0 - 33.8688) < 0.01 } ?? false)
        #expect((gps[kCGImagePropertyGPSLatitudeRef] as? String) == "S")
        #expect((gps[kCGImagePropertyGPSLongitudeRef] as? String) == "E")
        #expect((gps[kCGImagePropertyGPSAltitude] as? Double).map { abs($0 - 12.5) < 0.5 } ?? false)
        #expect((gps[kCGImagePropertyGPSAltitudeRef] as? Int) == 1)   // below sea level
        // Fractional heading survives the rational encoding.
        #expect((gps[kCGImagePropertyGPSImgDirection] as? Double).map { abs($0 - 359.75) < 0.01 } ?? false)
    }

    /// injectGPS is a metadata-only copy, not a re-encode (the re-encode
    /// transiently allocated ~1.6 GB on a 100 MP canvas). The observable proof is
    /// that XMP already in the file survives: `CGImageDestinationAddImage` would
    /// drop the GPano packet, `CGImageDestinationCopyImageSource` keeps it.
    @Test("injectGPS preserves existing XMP — proof it is not re-encoding")
    func gpsKeepsExistingXMP() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("geo360.heic")
        guard writeHEICFixture(to: url) else { return }

        // Deliberately the REVERSE of Stitcher's order, so GPano is already in the
        // file when GPS runs.
        try PanoExporter.injectGPano(.fullSphere(width: 4096, height: 2048, heading: 217), into: url)
        PanoExporter.injectGPS(PanoGeoTag(latitude: 37.3349, longitude: -122.009,
                                          altitude: 50, headingDegrees: 217), into: url)

        let src = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let md = try #require(CGImageSourceCopyMetadataAtIndex(src, 0, nil))
        let xmp = try #require(CGImageMetadataCreateXMPData(md, nil) as Data?)
        let parsed = try #require(GPanoParser.parse(xmp: String(data: xmp, encoding: .utf8) ?? ""))
        #expect(parsed.fullPanoWidthPixels == 4096)
        #expect(parsed.poseHeadingDegrees == 217)

        let gps = try #require(gpsDict(url))
        #expect((gps[kCGImagePropertyGPSLatitude] as? Double).map { abs($0 - 37.3349) < 0.01 } ?? false)
    }
}
