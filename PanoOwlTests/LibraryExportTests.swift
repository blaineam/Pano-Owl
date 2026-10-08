import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PanoMetadata
@testable import Pano_Owl
#if os(macOS)
import AppKit
#endif

/// The gallery's Save to Photos / Save to Files export (`PanoramaPlacement.writePNG` and
/// `libraryExportPNG`, which `LibraryView`'s workbench calls).
///
/// Field report (support #37): a 4096×2048 equirectangular PNG rendered by a 3D tool and
/// saved from the gallery opened as a flat photo in Photos and on Apple Vision Pro, because
/// the export was a bare PNG with no GPano XMP. These read the written file back through
/// ImageIO exactly as Photos does — the XMP must be there, carry the full-sphere fields,
/// and leave the pixels untouched; a non-2:1 image must stay untagged.
struct LibraryExportTests {

    static func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryExport-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    /// An opaque `w`×`h` image with a unique colour per pixel (no flat regions a lossy or
    /// resampling path could hide behind), so any pixel change shows up.
    static func pattern(_ w: Int, _ h: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let buf = ctx.data!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * ctx.bytesPerRow + x * 4
                buf[i] = UInt8(truncatingIfNeeded: x &* 7 &+ y)
                buf[i + 1] = UInt8(truncatingIfNeeded: y &* 13 &+ x / 3)
                buf[i + 2] = UInt8(truncatingIfNeeded: (x ^ y) &* 5)
                buf[i + 3] = 255
            }
        }
        return ctx.makeImage()!
    }

    /// RGB bytes of `image`, redrawn into a plain sRGB buffer (top row first).
    static func rgb(_ image: CGImage) -> [UInt8] {
        let w = image.width, h = image.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: w * 4, space: sRGB,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        var out = [UInt8](); out.reserveCapacity(w * h * 3)
        for i in stride(from: 0, to: px.count, by: 4) { out += px[i..<i + 3] }
        return out
    }

    static func platformImage(_ cg: CGImage) -> PlatformImage {
        #if os(iOS)
        return PlatformImage(cgImage: cg)
        #else
        return PlatformImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
    }

    /// Every top-level GPano tag ImageIO decodes from the file, name → string value —
    /// read straight off `CGImageMetadata`, independent of the app's own `GPanoParser`.
    static func gpanoTags(_ url: URL) throws -> [String: String] {
        let src = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        guard let md = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
              let tags = CGImageMetadataCopyTags(md) as? [CGImageMetadataTag] else { return [:] }
        var out: [String: String] = [:]
        for tag in tags where CGImageMetadataTagCopyNamespace(tag) as String? == GPanoMetadata.namespaceURI {
            guard let name = CGImageMetadataTagCopyName(tag) as String? else { continue }
            out[name] = CGImageMetadataTagCopyValue(tag).map { "\($0)" }
        }
        return out
    }

    /// The parsed GPano block, or nil when the file carries none.
    static func gpano(_ url: URL) -> GPanoMetadata? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let md = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
              let xmp = CGImageMetadataCreateXMPData(md, nil) as Data? else { return nil }
        return GPanoParser.parse(xmp: String(decoding: xmp, as: UTF8.self))
    }

    static func decoded(_ url: URL) throws -> CGImage {
        let src = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        #expect(CGImageSourceGetType(src) as String? == UTType.png.identifier, "export is not a PNG")
        #expect(CGImageSourceGetCount(src) == 1)
        return try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
    }

    // MARK: - writePNG

    @Test("A spherical PNG carries every full-sphere GPano field, read back through ImageIO")
    func sphericalFields() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("sphere.png")
        #expect(PanoramaPlacement.writePNG(Self.pattern(512, 256), spherical: true, to: url))

        let tags = try Self.gpanoTags(url)
        #expect(tags["ProjectionType"] == "equirectangular")
        #expect(tags["UsePanoramaViewer"]?.lowercased() == "true")
        #expect(tags["FullPanoWidthPixels"] == "512")
        #expect(tags["FullPanoHeightPixels"] == "256")
        #expect(tags["CroppedAreaImageWidthPixels"] == "512")
        #expect(tags["CroppedAreaImageHeightPixels"] == "256")
        #expect(tags["CroppedAreaLeftPixels"] == "0")
        #expect(tags["CroppedAreaTopPixels"] == "0")
        // No pose was supplied, so none is invented.
        #expect(tags["PoseHeadingDegrees"] == nil && tags["PosePitchDegrees"] == nil && tags["PoseRollDegrees"] == nil)

        // The app's own parser agrees (that's what the in-app viewer reads).
        #expect(Self.gpano(url) == .fullSphere(width: 512, height: 256))
    }

    @Test("A Twinmotion-size 4096×2048 render is tagged at its full size")
    func fullSizeRender() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("render.png")
        #expect(PanoramaPlacement.writePNG(Self.pattern(4096, 2048), spherical: true, to: url))
        let src = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        #expect(props[kCGImagePropertyPixelWidth] as? Int == 4096)
        #expect(props[kCGImagePropertyPixelHeight] as? Int == 2048)
        let tags = try Self.gpanoTags(url)
        #expect(tags["FullPanoWidthPixels"] == "4096" && tags["FullPanoHeightPixels"] == "2048")
        #expect(tags["CroppedAreaImageWidthPixels"] == "4096" && tags["CroppedAreaImageHeightPixels"] == "2048")
    }

    @Test("A non-spherical PNG carries no GPano at all")
    func flatUntagged() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("flat.png")
        #expect(PanoramaPlacement.writePNG(Self.pattern(300, 100), spherical: false, to: url))
        #expect(try Self.gpanoTags(url).isEmpty)
        #expect(Self.gpano(url) == nil)
    }

    @Test("Pixels round-trip bit-exact, tagged or not", arguments: [true, false])
    func pixelsRoundTrip(spherical: Bool) throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("px.png")
        let source = Self.pattern(320, 160)
        #expect(PanoramaPlacement.writePNG(source, spherical: spherical, to: url))
        let back = try Self.decoded(url)
        #expect(back.width == 320 && back.height == 160)
        #expect(Self.rgb(back) == Self.rgb(source), "PNG export altered pixels")
    }

    @Test("A tagged export opens in the 360 viewer as a full sphere, not a letterboxed band")
    func taggedExportViewsAsSphere() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("sphere.png")
        #expect(PanoramaPlacement.writePNG(Self.pattern(800, 400), spherical: true, to: url))
        let view = try #require(PanoramaPlacement.viewerImage(for: url, maxPixel: 800)?.cgImageValue)
        #expect(view.width == 800 && view.height == 400)
        #expect(Self.rgb(view) == Self.rgb(Self.pattern(800, 400)), "full sphere must pass through untouched")
    }

    @Test("Writing into a missing directory fails instead of claiming success")
    func unwritableFails() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("no-such-dir-\(UUID().uuidString)/x.png")
        #expect(!PanoramaPlacement.writePNG(Self.pattern(64, 32), spherical: true, to: url))
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: - The 2:1 decision

    @Test("Full-sphere aspect: 2:1 within ±0.05, nothing else", arguments: [
        (4096.0, 2048.0, true),    // exact 2:1 (the field report)
        (4096, 2050, true),        // odd export height
        (4100, 2048, true),
        (8000, 4096, true),        // 1.953:1
        (2040, 1000, true),        // 2.04:1
        (1960, 1000, true),        // 1.96:1
        (2060, 1000, false),       // 2.06:1 — just outside
        (1940, 1000, false),       // 1.94:1 — just outside
        (2200, 1000, false),       // 2.2:1 — the workbench's 360 button still offers it,
        (1800, 1000, false),       //   but the file is not presented as a sphere
        (1920, 1080, false),       // 16:9 photo (1.78:1) — must never be tagged
        (3000, 1000, false),       // 3:1 partial band
        (1000, 1000, false),       // square
        (1000, 2000, false),       // 1:2 portrait
        (2000, 0, false),          // degenerate
        (0, 0, false),
    ])
    func aspect(width: Double, height: Double, expected: Bool) {
        #expect(PanoramaPlacement.isFullSphereAspect(width: width, height: height) == expected)
    }

    // MARK: - libraryExportPNG (what Save to Photos / Save to Files hand off)

    @Test("Gallery export of a 2:1 image is a tagged PNG in the given directory")
    func exportTagsSphere() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = Self.pattern(640, 320)
        let url = try #require(PanoramaPlacement.libraryExportPNG(Self.platformImage(src), in: dir))
        #expect(url.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)
        #expect(url.pathExtension == "png")
        #expect(Self.gpano(url) == .fullSphere(width: 640, height: 320))
        #expect(Self.rgb(try Self.decoded(url)) == Self.rgb(src))
    }

    @Test("Gallery export of a near-2:1 image is tagged with its own size")
    func exportTagsNearSphere() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // 812×400 = 2.03:1 — inside ±0.05.
        let url = try #require(PanoramaPlacement.libraryExportPNG(Self.platformImage(Self.pattern(812, 400)), in: dir))
        let tags = try Self.gpanoTags(url)
        #expect(tags["ProjectionType"] == "equirectangular")
        #expect(tags["FullPanoWidthPixels"] == "812" && tags["FullPanoHeightPixels"] == "400")
    }

    @Test("Gallery export of a wide band, a 16:9 photo or a square stays untagged",
          arguments: [(900, 300), (1920, 1080), (880, 400), (400, 400)])
    func exportLeavesFlatUntagged(w: Int, h: Int) throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = Self.pattern(w, h)
        let url = try #require(PanoramaPlacement.libraryExportPNG(Self.platformImage(src), in: dir))
        #expect(try Self.gpanoTags(url).isEmpty, "a \(w)×\(h) image must not be presented as a 360")
        #expect(Self.rgb(try Self.decoded(url)) == Self.rgb(src))
    }

    @Test("Each export gets its own file")
    func exportNamesAreUnique() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let img = Self.platformImage(Self.pattern(64, 32))
        let a = try #require(PanoramaPlacement.libraryExportPNG(img, in: dir))
        let b = try #require(PanoramaPlacement.libraryExportPNG(img, in: dir))
        #expect(a != b)
        #expect(FileManager.default.fileExists(atPath: a.path) && FileManager.default.fileExists(atPath: b.path))
    }

    @Test("Gallery export into a missing directory returns nil")
    func exportFailureIsNil() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("gone-\(UUID().uuidString)")
        #expect(PanoramaPlacement.libraryExportPNG(Self.platformImage(Self.pattern(64, 32)), in: missing) == nil)
    }
}
