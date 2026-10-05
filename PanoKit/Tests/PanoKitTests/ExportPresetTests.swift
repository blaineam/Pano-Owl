import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import PanoCore
import PanoMetadata

/// The export presets the app (and Shortcuts) promise, checked END TO END through a
/// real spherical stitch rather than at the encoder in isolation:
///
///   Standard → 8-bit HEIC · 10-bit → 10-bit HEIF · Maximum → 16-bit PNG
///
/// plus the metadata every one of them must carry: GPano equirect XMP (so Photos,
/// Vision Pro and web viewers open it as a panorama) and, when the request has a
/// geotag, the GPS IFD and the compass heading as GPano PoseHeadingDegrees.
///
/// One stitch per configuration, cached: the views are identical across tests and a
/// spherical stitch is the expensive part.
@Suite("Export presets through a real stitch", .serialized)
struct ExportPresetTests {

    /// A finished spherical stitch at `bitDepth`, optionally geotagged.
    static func stitch(_ bitDepth: BitDepth, geoTag: PanoGeoTag = .init()) async throws -> (PanoResult, URL)? {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return nil }
        let eqW = 1600, eqH = 800
        let src = SphericalStitchTests.equirectSource(eqW, eqH)
        let viewW = 480, viewH = 360
        let focal = Double(viewW) / (2 * tan(30.0 * .pi / 180))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("preset-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var urls: [URL] = []
        for (i, yaw) in [-40.0, -20.0, 0.0, 20.0, 40.0].enumerated() {
            let view = SphericalStitchTests.renderView(src: src, eqW: eqW, eqH: eqH, yawDeg: yaw,
                                                       viewW: viewW, viewH: viewH, focal: focal)
            let u = dir.appendingPathComponent("v\(i).png")
            try SphericalStitchTests.writePNG(view, u)
            urls.append(u)
        }
        let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                options: StitchOptions(projection: .spherical, geometry: .rotational,
                                                       bitDepth: bitDepth),
                                outputDirectory: dir.appendingPathComponent("out"),
                                geoTag: geoTag)
        let results = try await engine.stitch(req)
        return (try #require(results.first), dir)
    }

    static func properties(_ url: URL) -> [CFString: Any] {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return [:] }
        return p
    }

    static func containerType(_ url: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceGetType(src) as String?
    }

    static func gpano(_ url: URL) -> GPanoMetadata? {
        SphericalStitchTests.readXMP(url).flatMap { GPanoParser.parse(xmp: $0) }
    }

    /// Every test here (and in EnginePartialsTests) returns early when the engine is
    /// offline; in a stub build they would all pass having checked nothing.
    @Test("The package test build links the real registration engine (no vacuous passes)")
    func engineIsOnline() {
        let engine = PanoEngine()
        #expect(engine.isEngineOnline, "engine offline: \(engine.backendDescription)")
    }

    // MARK: - Container + depth per preset

    @Test("Standard (8-bit) writes an 8-bit HEIC carrying GPano")
    func eightBitIsHEIC() async throws {
        guard let (r, dir) = try await Self.stitch(.eight) else { return }
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(r.bitDepth == .eight)
        #expect(Self.containerType(r.outputURL) == UTType.heic.identifier,
                "8-bit preset wrote \(Self.containerType(r.outputURL) ?? "nil")")
        #expect(Self.properties(r.outputURL)[kCGImagePropertyDepth] as? Int == 8)
        let meta = try #require(Self.gpano(r.outputURL), "8-bit output lost its GPano XMP")
        #expect(meta.projectionType == "equirectangular")
        #expect(meta.croppedAreaImageWidthPixels == r.pixelWidth)
        // Full sphere is 2:1 (±1 px: width and height are rounded independently).
        #expect(abs(meta.fullPanoWidthPixels - 2 * meta.fullPanoHeightPixels) <= 1,
                "full sphere \(meta.fullPanoWidthPixels)x\(meta.fullPanoHeightPixels) is not 2:1")
    }

    @Test("Maximum (16-bit) writes a 16-bit PNG carrying GPano")
    func sixteenBitIsPNG() async throws {
        guard let (r, dir) = try await Self.stitch(.sixteen) else { return }
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(r.bitDepth == .sixteen)
        #expect(Self.containerType(r.outputURL) == UTType.png.identifier)
        #expect(Self.properties(r.outputURL)[kCGImagePropertyDepth] as? Int == 16,
                "16-bit preset lost its depth: \(String(describing: Self.properties(r.outputURL)[kCGImagePropertyDepth]))")
        let meta = try #require(Self.gpano(r.outputURL), "16-bit output lost its GPano XMP")
        #expect(meta.projectionType == "equirectangular")
    }

    /// The 10-bit preset is sold as "10-bit HEIF" in the app and in Shortcuts, and
    /// had no coverage at all.
    @Test("10-bit writes a 10-bit HEIF container carrying GPano")
    func tenBitIsHEIF() async throws {
        guard let (r, dir) = try await Self.stitch(.ten) else { return }
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(r.bitDepth == .ten)
        #expect(Self.containerType(r.outputURL) == UTType.heic.identifier,
                "10-bit preset wrote \(Self.containerType(r.outputURL) ?? "nil")")
        #expect(Self.properties(r.outputURL)[kCGImagePropertyDepth] as? Int == 10,
                "10-bit preset wrote depth \(String(describing: Self.properties(r.outputURL)[kCGImagePropertyDepth]))")
        let meta = try #require(Self.gpano(r.outputURL), "10-bit output lost its GPano XMP")
        #expect(meta.projectionType == "equirectangular")
    }

    /// Standard and 10-bit must not collapse into one file: the whole point of the
    /// preset is that Standard is the small one.
    @Test("Standard output is smaller than 10-bit output of the same stitch")
    func standardIsSmallerThanTenBit() async throws {
        guard let (r8, d8) = try await Self.stitch(.eight),
              let (r10, d10) = try await Self.stitch(.ten) else { return }
        defer { try? FileManager.default.removeItem(at: d8); try? FileManager.default.removeItem(at: d10) }
        let s8 = try #require(try r8.outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let s10 = try #require(try r10.outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(s8 < s10, "8-bit \(s8) B vs 10-bit \(s10) B")
    }

    // MARK: - Geotag through the whole pipeline

    static let tag = PanoGeoTag(latitude: 47.6062, longitude: -122.3321, altitude: 56.5, headingDegrees: 212)

    @Test("A geotagged stitch carries GPS + PoseHeading in both output containers",
          arguments: [BitDepth.eight, .sixteen])
    func geotagReachesStitchedFile(bitDepth: BitDepth) async throws {
        guard let (r, dir) = try await Self.stitch(bitDepth, geoTag: Self.tag) else { return }
        defer { try? FileManager.default.removeItem(at: dir) }
        let gps = try #require(Self.properties(r.outputURL)[kCGImagePropertyGPSDictionary] as? [CFString: Any],
                               "\(bitDepth) output has no GPS IFD")
        let lat = try #require(gps[kCGImagePropertyGPSLatitude] as? Double)
        let lon = try #require(gps[kCGImagePropertyGPSLongitude] as? Double)
        #expect(abs(lat - 47.6062) < 0.0001)
        #expect(abs(lon - 122.3321) < 0.0001)
        #expect(gps[kCGImagePropertyGPSLatitudeRef] as? String == "N")
        #expect(gps[kCGImagePropertyGPSLongitudeRef] as? String == "W", "west longitude lost its sign")
        let alt = try #require(gps[kCGImagePropertyGPSAltitude] as? Double)
        #expect(abs(alt - 56.5) < 0.01)

        // GPano is written AFTER GPS — it must survive and carry the heading.
        let meta = try #require(Self.gpano(r.outputURL), "GPS injection stripped the GPano XMP")
        let heading = try #require(meta.poseHeadingDegrees, "heading did not reach GPano PoseHeadingDegrees")
        #expect(abs(heading - 212) < 0.01)
    }

    @Test("An empty geotag writes no GPS and no pose heading")
    func emptyGeotagWritesNothing() async throws {
        guard let (r, dir) = try await Self.stitch(.sixteen) else { return }
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(Self.properties(r.outputURL)[kCGImagePropertyGPSDictionary] == nil,
                "untagged stitch invented a GPS block")
        let meta = try #require(Self.gpano(r.outputURL))
        #expect(meta.poseHeadingDegrees == nil)
    }
}
