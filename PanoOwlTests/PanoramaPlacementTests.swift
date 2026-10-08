import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PanoMetadata
@testable import Pano_Owl

/// The 360° viewer's placement of a PARTIAL equirectangular band onto the full sphere.
///
/// Ignoring the GPano crop wraps e.g. a 120° sweep around all 360° — stretched 3×, with
/// the horizon in the wrong place. So these write real files carrying GPano XMP and read
/// the composed sphere back pixel by pixel.
struct PanoramaPlacementTests {

    static func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("Placement-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Solid opaque red image of `w`×`h`.
    static func red(_ w: Int, _ h: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()!
    }

    /// Write `image` as PNG with (optionally) GPano XMP — set the way the stitcher does.
    static func write(_ image: CGImage, gpano: GPanoMetadata?, to url: URL) throws {
        let dst = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        if let meta = gpano {
            let md = CGImageMetadataCreateMutable()
            let ns = GPanoMetadata.namespaceURI as CFString
            CGImageMetadataRegisterNamespaceForPrefix(md, ns, "GPano" as CFString, nil)
            func set(_ k: String, _ v: String) { CGImageMetadataSetValueWithPath(md, nil, "GPano:\(k)" as CFString, v as CFString) }
            set("ProjectionType", meta.projectionType)
            set("UsePanoramaViewer", "True")
            set("FullPanoWidthPixels", String(meta.fullPanoWidthPixels))
            set("FullPanoHeightPixels", String(meta.fullPanoHeightPixels))
            set("CroppedAreaImageWidthPixels", String(meta.croppedAreaImageWidthPixels))
            set("CroppedAreaImageHeightPixels", String(meta.croppedAreaImageHeightPixels))
            set("CroppedAreaLeftPixels", String(meta.croppedAreaLeftPixels))
            set("CroppedAreaTopPixels", String(meta.croppedAreaTopPixels))
            CGImageDestinationAddImageAndMetadata(dst, image, md, nil)
        } else {
            CGImageDestinationAddImage(dst, image, nil)
        }
        #expect(CGImageDestinationFinalize(dst))
    }

    /// Top-down RGBA8 pixels of a platform image.
    struct Pixels {
        let w: Int, h: Int, px: [UInt8]
        func rgb(_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
            let i = (y * w + x) * 4
            return (px[i], px[i + 1], px[i + 2])
        }
        func isRed(_ x: Int, _ y: Int) -> Bool { let p = rgb(x, y); return p.r > 200 && p.g < 40 && p.b < 40 }
        func isBlack(_ x: Int, _ y: Int) -> Bool { let p = rgb(x, y); return p.r < 20 && p.g < 20 && p.b < 20 }
    }

    static func pixels(_ image: PlatformImage) throws -> Pixels {
        let cg = try #require(image.cgImageValue)
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = try #require(CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                             | CGBitmapInfo.byteOrder32Big.rawValue))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return Pixels(w: w, h: h, px: px)
    }

    @Test("A 120° band lands at its GPano offsets on a black 2:1 sphere")
    func bandPlacedAtOffsets() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("band.png")
        // Full sphere 720×360 (0.5 px/°). Band: 240 px = 120° wide, 120 px tall,
        // 300 px from the left, 100 px from the TOP.
        let meta = GPanoMetadata(fullPanoWidthPixels: 720, fullPanoHeightPixels: 360,
                                 croppedAreaImageWidthPixels: 240, croppedAreaImageHeightPixels: 120,
                                 croppedAreaLeftPixels: 300, croppedAreaTopPixels: 100)
        try Self.write(Self.red(240, 120), gpano: meta, to: url)

        let image = try #require(PanoramaPlacement.viewerImage(for: url, maxPixel: 720))
        let p = try Self.pixels(image)
        #expect(p.w == 720 && p.h == 360, "viewer image \(p.w)x\(p.h) is not the full 2:1 sphere")

        #expect(p.isRed(420, 160), "band centre")
        #expect(p.isRed(302, 102) && p.isRed(537, 217), "band corners")
        #expect(p.isBlack(297, 160) && p.isBlack(543, 160), "left/right of the band")
        #expect(p.isBlack(420, 97), "above the band — top offset is from the TOP, not the bottom")
        #expect(p.isBlack(420, 223), "below the band")
        #expect(p.isBlack(10, 10) && p.isBlack(710, 350), "rest of the sphere is black")
        // The flipped-origin mistake would put the band at y = 360 − 100 − 120 = 140…260.
        #expect(p.isRed(420, 105) && p.isBlack(420, 250))
    }

    @Test("The band is scaled with the sphere when the sphere exceeds maxPixel")
    func scaledPlacement() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("band.png")
        let meta = GPanoMetadata(fullPanoWidthPixels: 1440, fullPanoHeightPixels: 720,
                                 croppedAreaImageWidthPixels: 480, croppedAreaImageHeightPixels: 240,
                                 croppedAreaLeftPixels: 600, croppedAreaTopPixels: 200)
        try Self.write(Self.red(480, 240), gpano: meta, to: url)
        let p = try Self.pixels(try #require(PanoramaPlacement.viewerImage(for: url, maxPixel: 720)))
        #expect(p.w == 720 && p.h == 360)
        #expect(p.isRed(420, 160))
        #expect(p.isBlack(290, 160) && p.isBlack(550, 160))
        #expect(p.isBlack(420, 90) && p.isBlack(420, 230))
    }

    @Test("A full-sphere image passes through, just downsampled")
    func fullSpherePassthrough() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("full.png")
        try Self.write(Self.red(800, 400), gpano: .fullSphere(width: 800, height: 400), to: url)
        let p = try Self.pixels(try #require(PanoramaPlacement.viewerImage(for: url, maxPixel: 400)))
        #expect(max(p.w, p.h) == 400 && p.w == 2 * p.h)
        #expect(p.isRed(2, 2) && p.isRed(p.w - 3, p.h - 3), "no black letterbox on a full sphere")
    }

    @Test("An image with no GPano XMP passes through unchanged in shape")
    func noXMPPassthrough() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("plain.png")
        try Self.write(Self.red(300, 100), gpano: nil, to: url)
        let p = try Self.pixels(try #require(PanoramaPlacement.viewerImage(for: url, maxPixel: 4096)))
        #expect(p.w == 300 && p.h == 100, "a plain photo must not be put on a sphere")
        #expect(p.isRed(0, 0) && p.isRed(299, 99))
    }

    /// GPano read back out of a written file, or nil when it carries none.
    static func readGPano(_ url: URL) -> GPanoMetadata? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let md = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
              let xmp = CGImageMetadataCreateXMPData(md, nil) as Data? else { return nil }
        return GPanoParser.parse(xmp: String(decoding: xmp, as: UTF8.self))
    }

    @Test("Library save tags a 2:1 PNG as a full-sphere equirect (Photos / Vision Pro see a 360)")
    func librarySaveTagsSphere() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("render.png")
        #expect(PanoramaPlacement.writePNG(Self.red(800, 400), spherical: true, to: url))
        let meta = try #require(Self.readGPano(url), "saved 2:1 PNG carries no GPano XMP")
        #expect(meta == .fullSphere(width: 800, height: 400))
        let src = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        #expect(CGImageSourceGetType(src) as String? == UTType.png.identifier)
    }

    @Test("Library save leaves a non-spherical image untagged")
    func librarySavePlainUntagged() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("plain.png")
        #expect(PanoramaPlacement.writePNG(Self.red(300, 100), spherical: false, to: url))
        #expect(Self.readGPano(url) == nil)
    }

    @Test("An unreadable file gives nil")
    func unreadable() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(PanoramaPlacement.viewerImage(for: dir.appendingPathComponent("missing.png")) == nil)
        let junk = dir.appendingPathComponent("junk.png")
        try Data("definitely not a png".utf8).write(to: junk)
        #expect(PanoramaPlacement.viewerImage(for: junk) == nil)
    }
}
