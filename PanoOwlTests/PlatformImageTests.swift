import Testing
import Foundation
import CoreGraphics
import ImageIO
@testable import Pano_Owl
#if os(macOS)
import AppKit
#endif

/// The cross-platform image helpers every gallery / viewer / export path goes through
/// (`PlatformImage` load, bounded downsampling, pixel size, blank-canvas detection, PNG).
/// The gallery's 360 export reads `cgImageValue` and the 2:1 test reads the real pixel
/// size, so a helper that lies about either silently mis-tags an export.
struct PlatformImageTests {

    static func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("PlatformImage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// `w`×`h` filled with `alpha` (premultiplied white), or a left-half-opaque split.
    static func image(_ w: Int, _ h: Int, alpha: CGFloat = 1, halfOpaque: Bool = false) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: alpha))
        ctx.fill(CGRect(x: 0, y: 0, width: halfOpaque ? w / 2 : w, height: h))
        return ctx.makeImage()!
    }

    static func platform(_ cg: CGImage) -> PlatformImage {
        #if os(iOS)
        return PlatformImage(cgImage: cg)
        #else
        return PlatformImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
    }

    @Test("pixelSize and cgImageValue report the bitmap's real pixels")
    func pixelSizeIsReal() throws {
        let img = Self.platform(Self.image(640, 320))
        #expect(img.pixelSize == CGSize(width: 640, height: 320))
        let cg = try #require(img.cgImageValue)
        #expect(cg.width == 640 && cg.height == 320)
    }

    @Test("PNG representation round-trips size through load(data:)")
    func pngRoundTrip() throws {
        let data = try #require(Self.platform(Self.image(120, 60)).pngRepresentation())
        #expect(data.starts(with: [0x89, 0x50, 0x4E, 0x47]), "not a PNG signature")
        let back = try #require(PlatformImage.load(data: data))
        #expect(back.pixelSize == CGSize(width: 120, height: 60))
    }

    @Test("load(contentsOf:) reads a file and returns nil for a missing one")
    func loadFile() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("a.png")
        try AppTestFixtures.writePNG(Self.image(90, 45), url)
        #expect(PlatformImage.load(contentsOf: url)?.pixelSize == CGSize(width: 90, height: 45))
        #expect(PlatformImage.load(contentsOf: dir.appendingPathComponent("missing.png")) == nil)
        #expect(PlatformImage.load(data: Data("not an image".utf8)) == nil)
    }

    @Test("Downsampling bounds the long edge and keeps the aspect", arguments: [256, 1000])
    func downsampleBounds(maxPixel: Int) throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("wide.png")
        try AppTestFixtures.writePNG(Self.image(1600, 800), url)

        let fromFile = try #require(PlatformImage.downsampledCGImage(contentsOf: url, maxPixel: maxPixel))
        #expect(max(fromFile.width, fromFile.height) == min(maxPixel, 1600))
        #expect(fromFile.width == 2 * fromFile.height, "2:1 must stay 2:1 so the 360 test still holds")

        let img = try #require(PlatformImage.downsampled(contentsOf: url, maxPixel: maxPixel))
        #expect(img.pixelSize == CGSize(width: fromFile.width, height: fromFile.height))

        let data = try Data(contentsOf: url)
        let fromData = try #require(PlatformImage.downsampled(data: data, maxPixel: maxPixel))
        #expect(fromData.pixelSize == img.pixelSize)
    }

    @Test("Downsampling unreadable input gives nil")
    func downsampleUnreadable() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("nope-\(UUID().uuidString).png")
        #expect(PlatformImage.downsampled(contentsOf: missing) == nil)
        #expect(PlatformImage.downsampled(data: Data([0, 1, 2, 3])) == nil)
    }

    @Test("opaqueFraction tells a blank canvas from a real panorama")
    func opaqueFraction() {
        #expect(PlatformImage.opaqueFraction(of: Self.image(400, 200)) > 0.99)
        #expect(PlatformImage.opaqueFraction(of: Self.image(400, 200, alpha: 0)) < 0.01)
        let half = PlatformImage.opaqueFraction(of: Self.image(400, 200, halfOpaque: true))
        #expect(abs(half - 0.5) < 0.05, "half-covered canvas read \(half)")
        // Smaller than the sample grid still works.
        #expect(PlatformImage.opaqueFraction(of: Self.image(10, 5)) > 0.99)
    }

    @Test("The demo panorama the 360 viewer and screenshots use is a 2:1 sphere")
    func demoPanoramaIsSphere() throws {
        let img = DemoPanorama.equirect()
        let s = img.pixelSize
        #expect(s.width > 0 && s.height > 0)
        #expect(PanoramaPlacement.isFullSphereAspect(width: s.width, height: s.height),
                "demo panorama is \(s.width)×\(s.height), not 2:1")
    }
}
