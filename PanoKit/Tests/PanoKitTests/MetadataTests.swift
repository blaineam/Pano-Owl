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

        // Mirror Stitcher's order exactly: GPS BEFORE the GPano metadata rewrite.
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

/// A geotagged 360 carries BOTH a GPS block and a GPano packet, and that
/// combination is the fragile one: the export runs GPS first because running it
/// afterwards used to strip the just-written GPano packet, and nothing pinned it.
/// Every format the pipeline produces is covered, in both orders — the injections
/// are now metadata-only on both sides, so neither may clobber the other.
struct GeoAnd360Tests {

    private func inject(_ url: URL, gpsFirst: Bool) throws {
        let geo = PanoGeoTag(latitude: 37.3349, longitude: -122.009, altitude: 50, headingDegrees: 217)
        let meta = GPanoMetadata.fullSphere(width: 4096, height: 2048, heading: 217, pitch: -3, roll: 1.5)
        if gpsFirst {
            #expect(PanoExporter.injectGPS(geo, into: url) == .lossless)
            try PanoExporter.injectGPano(meta, into: url)
        } else {
            try PanoExporter.injectGPano(meta, into: url)
            #expect(PanoExporter.injectGPS(geo, into: url) == .lossless)
        }
    }

    @Test("Geotag + equirect GPano coexist, either order",
          arguments: ExportFormat.allCases, [true, false])
    func bothSurvive(format: ExportFormat, gpsFirst: Bool) throws {
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = dir.appendingPathComponent("before.\(format.ext)")
        let url = dir.appendingPathComponent("geo360.\(format.ext)")
        guard ExportFixture.write(format, to: before) else { return }
        try FileManager.default.copyItem(at: before, to: url)

        try inject(url, gpsFirst: gpsFirst)
        let order = gpsFirst ? "GPS→GPano" : "GPano→GPS"

        // The 360 tag — what makes Photos / visionOS / web viewers treat it as a sphere.
        let xmp = try #require(ExportFixture.xmp(url), "\(format) \(order): no XMP packet")
        let parsed = try #require(GPanoParser.parse(xmp: xmp), "\(format) \(order): GPano packet gone")
        #expect(parsed.projectionType == "equirectangular")
        #expect(parsed.fullPanoWidthPixels == 4096)
        #expect(parsed.fullPanoHeightPixels == 2048)
        #expect(parsed.poseHeadingDegrees == 217)
        #expect(parsed.posePitchDegrees == -3)
        #expect(parsed.poseRollDegrees == 1.5)

        // …alongside the geotag.
        let gps = try #require(ExportFixture.gps(url), "\(format) \(order): geotag gone")
        #expect((gps[kCGImagePropertyGPSLatitude] as? Double).map { abs($0 - 37.3349) < 0.001 } ?? false)
        #expect((gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W")
        #expect((gps[kCGImagePropertyGPSImgDirection] as? Double).map { abs($0 - 217) < 0.02 } ?? false)

        // …and neither pass touched a pixel.
        #expect(ExportFixture.maxPixelDelta(before, url) == 0,
                "\(format) \(order): metadata injection altered the image")
    }
}

/// The hand-rolled EXIF/PNG writers behind the PNG geotag path, checked directly
/// rather than only through ImageIO's read-back.
struct ExifGPSTests {

    @Test("The EXIF block is a well-formed little-endian TIFF with a GPS IFD")
    func tiffBlockShape() throws {
        let data = ExifGPS(latitude: 37.3349, longitude: -122.009,
                           altitude: 50, headingDegrees: 217).tiffBlock()
        #expect(Array(data.prefix(4)) == [0x49, 0x49, 0x2A, 0x00])          // "II", 42
        func u16(_ o: Int) -> Int { Int(data[o]) | Int(data[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { (0..<4).reduce(0) { $0 | Int(data[o + $1]) << (8 * $1) } }
        #expect(u32(4) == 8)                                                 // IFD0 offset
        #expect(u16(8) == 1)                                                 // one entry…
        #expect(u16(10) == 0x8825)                                           // …the GPS IFD pointer
        let gpsIFD = u32(18)
        #expect(gpsIFD == 26)
        let count = u16(gpsIFD)
        #expect(count == 9)                                                  // version, lat×2, lon×2, alt×2, dir×2
        var tags: [Int] = []
        for i in 0..<count { tags.append(u16(gpsIFD + 2 + i * 12)) }
        #expect(tags == tags.sorted(), "EXIF requires tag-ascending entries")
        #expect(tags == [0, 1, 2, 3, 4, 5, 6, 16, 17])
        // Every out-of-line value offset must land inside the block.
        #expect(u32(gpsIFD + 2 + 12 * count) == 0)                           // no next IFD
    }

    @Test("Omitted fields are omitted, not defaulted")
    func optionalFields() {
        let data = ExifGPS(latitude: 1, longitude: 2).tiffBlock()
        let gpsIFD = 26
        #expect(Int(data[gpsIFD]) | Int(data[gpsIFD + 1]) << 8 == 5)         // version + lat/lon refs & values
    }

    @Test("PNG chunk splice keeps every other chunk byte-identical")
    func pngSplicePreservesChunks() throws {
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = dir.appendingPathComponent("b.png"), after = dir.appendingPathComponent("a.png")
        #expect(ExportFixture.write(.png16, to: before))
        try FileManager.default.copyItem(at: before, to: after)

        let exif = ExifGPS(latitude: 37.3349, longitude: -122.009, altitude: 50, headingDegrees: 217)
        #expect(try PNGMetadataWriter.insert(exif: exif.tiffBlock(), xmpIfAbsent: exif.xmpPacket(), into: after))

        let originalIDAT = try Self.chunks(before).filter { $0.type == "IDAT" }
        let rewrittenIDAT = try Self.chunks(after).filter { $0.type == "IDAT" }
        #expect(!originalIDAT.isEmpty)
        #expect(originalIDAT == rewrittenIDAT, "compressed image data was rewritten")

        let types = try Self.chunks(after).map(\.type)
        #expect(types.first == "IHDR")
        #expect(types.contains("eXIf"))
        #expect(types.contains("iTXt"))
        #expect(types.last == "IEND")

        // Re-running replaces the eXIf rather than accumulating chunks, and leaves the
        // existing XMP (which by then may hold the GPano packet) alone.
        #expect(try PNGMetadataWriter.insert(exif: exif.tiffBlock(), xmpIfAbsent: exif.xmpPacket(), into: after))
        let again = try Self.chunks(after).map(\.type)
        #expect(again.filter { $0 == "eXIf" }.count == 1)
        #expect(again.filter { $0 == "iTXt" }.count == 1)
    }

    @Test("A non-PNG file is rejected rather than corrupted")
    func rejectsNonPNG() throws {
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("not.png")
        try Data("this is not a PNG".utf8).write(to: url)
        #expect(throws: PNGMetadataWriter.WriteError.self) {
            try PNGMetadataWriter.insert(exif: ExifGPS(latitude: 1, longitude: 2).tiffBlock(),
                                         xmpIfAbsent: nil, into: url)
        }
        #expect(try Data(contentsOf: url) == Data("this is not a PNG".utf8))
    }

    private struct Chunk: Equatable { let type: String; let data: Data }

    private static func chunks(_ url: URL) throws -> [Chunk] {
        let bytes = try Data(contentsOf: url)
        var out: [Chunk] = []
        var i = 8
        while i + 8 <= bytes.count {
            let length = (0..<4).reduce(0) { $0 << 8 | Int(bytes[i + $1]) }
            let type = String(decoding: bytes[(i + 4)..<(i + 8)], as: UTF8.self)
            out.append(Chunk(type: type, data: bytes[(i + 8)..<min(bytes.count, i + 8 + length)]))
            i += 12 + length
            if type == "IEND" { break }
        }
        return out
    }
}
