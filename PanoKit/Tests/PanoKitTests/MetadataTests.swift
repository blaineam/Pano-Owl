import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import PanoMetadata
@testable import PanoStitch
import PanoTypes

struct MetadataTests {

    @Test("GPano XMP round-trips through build → parse")
    func gpanoRoundTrip() throws {
        let original = GPanoMetadata.fullSphere(
            width: 16384, height: 8192, heading: 217, pitch: -3, roll: 1.5)

        let packet = original.xmpPacket()
        // Spec-required fields are present.
        #expect(packet.contains("GPano:ProjectionType=\"equirectangular\""))
        #expect(packet.contains("GPano:UsePanoramaViewer=\"True\""))
        #expect(packet.contains("ns.google.com/photos/1.0/panorama/"))

        let parsed = try #require(GPanoParser.parse(xmp: packet))
        #expect(parsed.fullPanoWidthPixels == 16384)
        #expect(parsed.fullPanoHeightPixels == 8192)
        #expect(parsed.croppedAreaImageWidthPixels == 16384)
        #expect(parsed.projectionType == "equirectangular")
        #expect(parsed.usePanoramaViewer == true)
        #expect(parsed.poseHeadingDegrees == 217)
        #expect(parsed.posePitchDegrees == -3)
        #expect(parsed.poseRollDegrees == 1.5)
    }

    @Test("Cropped sub-image fields survive a round-trip")
    func croppedRoundTrip() throws {
        let m = GPanoMetadata(
            fullPanoWidthPixels: 8000, fullPanoHeightPixels: 4000,
            croppedAreaImageWidthPixels: 6000, croppedAreaImageHeightPixels: 2500,
            croppedAreaLeftPixels: 1000, croppedAreaTopPixels: 700)
        let parsed = try #require(GPanoParser.parse(xmp: m.xmpPacket()))
        #expect(parsed.croppedAreaLeftPixels == 1000)
        #expect(parsed.croppedAreaTopPixels == 700)
        #expect(parsed.croppedAreaImageHeightPixels == 2500)
    }
}

/// Fixture round-trips through REAL files via ImageIO — what Photos / visionOS /
/// web viewers actually read back, not just the string serializer.
struct MetadataFileTests {

    /// Write a tiny image of the given type, returning nil if this host lacks
    /// the encoder (e.g. HEIC on some CI boxes) so the test can skip honestly.
    private func writeFixture(_ type: UTType, to url: URL) -> Bool {
        let ctx = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
        guard let img = ctx.makeImage(),
              let dst = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(dst, img, nil)
        return CGImageDestinationFinalize(dst)
    }

    private func readXMP(_ url: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let md = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
              let data = CGImageMetadataCreateXMPData(md, nil) else { return nil }
        return String(data: data as Data, encoding: .utf8)
    }

    @Test("GPano XMP survives an ImageIO write → file → read-back (HEIC + PNG)",
          arguments: [UTType.heic, UTType.png])
    func gpanoFileRoundTrip(type: UTType) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("pano.\(type.preferredFilenameExtension ?? "img")")
        guard writeFixture(type, to: url) else { return }   // no encoder on this host

        // Cropped band + full pose — every field the GPano spec defines for an
        // equirectangular partial sphere.
        let meta = GPanoMetadata(
            fullPanoWidthPixels: 4096, fullPanoHeightPixels: 2048,
            croppedAreaImageWidthPixels: 64, croppedAreaImageHeightPixels: 32,
            croppedAreaLeftPixels: 512, croppedAreaTopPixels: 900,
            poseHeadingDegrees: 217, posePitchDegrees: -12.5, poseRollDegrees: 1.25)
        try PanoExporter.injectGPano(meta, into: url)

        let xmp = try #require(readXMP(url), "file should carry an XMP packet")
        #expect(xmp.contains("ns.google.com/photos/1.0/panorama/"))
        let parsed = try #require(GPanoParser.parse(xmp: xmp))
        #expect(parsed.projectionType == "equirectangular")
        #expect(parsed.usePanoramaViewer == true)
        #expect(parsed.fullPanoWidthPixels == 4096)
        #expect(parsed.fullPanoHeightPixels == 2048)
        #expect(parsed.croppedAreaImageWidthPixels == 64)
        #expect(parsed.croppedAreaImageHeightPixels == 32)
        #expect(parsed.croppedAreaLeftPixels == 512)
        #expect(parsed.croppedAreaTopPixels == 900)
        #expect(parsed.poseHeadingDegrees == 217)
        #expect(parsed.posePitchDegrees == -12.5)
        #expect(parsed.poseRollDegrees == 1.25)

        // The lossless rewrite must not strip the image's own properties.
        let src = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        #expect(props[kCGImagePropertyPixelWidth] as? Int == 64)
        #expect(props[kCGImagePropertyPixelHeight] as? Int == 32)
    }

    @Test("GPS then GPano (the export order): both survive — GPano used to be stripped")
    func gpsThenGPanoBothSurvive() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("geo360.heic")
        guard writeFixture(.heic, to: url) else { return }   // no HEIC encoder on this host

        // Mirror Stitcher's order exactly: GPS (re-encode, merges properties)
        // BEFORE the GPano lossless metadata rewrite.
        PanoExporter.injectGPS(PanoGeoTag(latitude: 37.3349, longitude: -122.009,
                                          altitude: 50, headingDegrees: 217), into: url)
        try PanoExporter.injectGPano(.fullSphere(width: 4096, height: 2048, heading: 217), into: url)

        // GPano XMP intact…
        let xmp = try #require(readXMP(url))
        let parsed = try #require(GPanoParser.parse(xmp: xmp))
        #expect(parsed.fullPanoWidthPixels == 4096)
        #expect(parsed.poseHeadingDegrees == 217)

        // …and the EXIF GPS too.
        let src = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        let gps = try #require(props[kCGImagePropertyGPSDictionary] as? [CFString: Any])
        #expect((gps[kCGImagePropertyGPSLatitude] as? Double).map { abs($0 - 37.3349) < 0.01 } ?? false)
        #expect((gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W")
        #expect((gps[kCGImagePropertyGPSImgDirection] as? Double).map { abs($0 - 217) < 1 } ?? false)
    }
}
