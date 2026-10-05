import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PanoCore
@testable import Pano_Owl

/// The Adjust editor's model: what Done actually writes. The renderer itself is covered
/// in PanoKit; this pins the app-side plumbing — the full-resolution file path, the
/// in-memory path, the auto-inscribe crop, and the reduced-fallback size bounds.
@MainActor
struct CorrectionModelTests {

    static func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("Correction-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Left half red, right half blue, fully opaque.
    static func split(_ w: Int, _ h: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w / 2, height: h))
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: w / 2, y: 0, width: w - w / 2, height: h))
        return ctx.makeImage()!
    }

    static func platform(_ cg: CGImage) -> PlatformImage {
        #if os(iOS)
        return PlatformImage(cgImage: cg)
        #else
        return PlatformImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
    }

    static func writePNG(_ cg: CGImage, _ url: URL) throws {
        let dst = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dst, cg, nil)
        #expect(CGImageDestinationFinalize(dst))
    }

    /// Mean (r, g, b) of a decoded file or image, 0…1.
    static func meanRGB(_ cg: CGImage) -> (r: Double, g: Double, b: Double) {
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var r = 0.0, g = 0.0, b = 0.0
        for i in stride(from: 0, to: px.count, by: 4) { r += Double(px[i]); g += Double(px[i + 1]); b += Double(px[i + 2]) }
        let n = Double(w * h) * 255
        return (r / n, g / n, b / n)
    }

    @Test("Full-resolution apply writes a file at the geometry's output size, with the cropped content")
    func applyFullResolutionCrop() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let full = Self.split(1000, 400)
        let url = dir.appendingPathComponent("pano.png")
        try Self.writePNG(full, url)

        // The preview image is deliberately SMALLER than the file: the apply must render
        // against the full-resolution original, not the preview.
        let preview = try #require(CorrectionModel.downscale(full, maxDimension: 500))
        let model = CorrectionModel(image: Self.platform(preview), fullResURL: url)
        var c = PanoCorrection()
        c.cropLeft = 0.55      // drop all of the red half (and a sliver of blue)
        c.cropTop = 0.25
        model.correction = c
        #expect(model.outputSize == CGSize(width: 450, height: 300), "status line size \(model.outputSize)")

        // The Simulator reports no jetsam headroom (os_proc_available_memory → 0), which
        // would push every edit onto the reduced path; pin a device-like budget the way
        // CorrectionApplyBudgetTests does, under the same process-wide gate.
        #if os(iOS)
        await StitchGate.shared.acquire()
        setenv("PANO_AVAIL_MB", "2000", 1)
        #endif
        let maybeApplied = await model.apply()
        #if os(iOS)
        unsetenv("PANO_AVAIL_MB")
        await StitchGate.shared.release()
        #endif
        let applied = try #require(maybeApplied)
        #expect(applied.reducedResolutionNotice == nil, "a 0.4 MP edit must not fall back to reduced resolution")
        let out = try #require(applied.url, "full-resolution apply must produce a file")
        #expect(applied.size == CGSize(width: 450, height: 300))
        let src = try #require(CGImageSourceCreateWithURL(out as CFURL, nil))
        let cg = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil), "applied file doesn't decode")
        #expect(cg.width == 450 && cg.height == 300)
        let m = Self.meanRGB(cg)
        #expect(m.b > 0.9 && m.r < 0.1, "cropped result should be the blue half only, got \(m)")
        #expect(model.applyProgress == nil, "progress must clear when the apply finishes")
    }

    @Test("Identity apply on the in-memory path keeps the image size")
    func applyIdentityInMemory() async throws {
        let image = Self.platform(Self.split(320, 160))
        let model = CorrectionModel(image: image)
        let applied = try #require(await model.apply())
        #expect(applied.url == nil, "no original on disk → result carried in memory")
        #expect(applied.size == CGSize(width: 320, height: 160))
        #expect(applied.reducedResolutionNotice == nil)
    }

    @Test("A quarter-turn on the in-memory path swaps width and height")
    func applyQuarterTurn() async throws {
        let model = CorrectionModel(image: Self.platform(Self.split(320, 160)))
        var c = PanoCorrection(); c.rotationQuarters = 1
        model.correction = c
        let applied = try #require(await model.apply())
        #expect(applied.size == CGSize(width: 160, height: 320))
        #expect(model.outputSize == CGSize(width: 160, height: 320))
    }

    @Test("The live preview re-renders when the correction changes")
    func previewFollowsCorrection() throws {
        let model = CorrectionModel(image: Self.platform(Self.split(800, 400)))
        let before = try #require(model.rendered?.cgImageValue)
        var c = PanoCorrection(); c.cropRight = 0.5
        model.correction = c
        let after = try #require(model.rendered?.cgImageValue)
        #expect(Double(after.width) / Double(after.height) < Double(before.width) / Double(before.height),
                "cropping half the width must narrow the preview")
        let m = Self.meanRGB(after)
        #expect(m.r > 0.9 && m.b < 0.1, "right-cropped preview should be the red half, got \(m)")
    }

    @Test("Auto-inscribe crops to the opaque content, not the transparent border")
    func autoInscribeFindsContent() throws {
        // 400×200 canvas, opaque textured block at x 60…340, y 40…160 (top-down);
        // everything else fully transparent — the stitched-pano border case.
        let w = 400, h = 200
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(red: 0.6, green: 0.5, blue: 0.3, alpha: 1))
        ctx.fill(CGRect(x: 60, y: 40, width: 280, height: 120))   // CG origin bottom-left; symmetric anyway
        let model = CorrectionModel(image: Self.platform(ctx.makeImage()!))
        model.autoInscribe()
        let c = model.correction
        #expect(c.cropLeft >= 0.15 && c.cropLeft <= 0.18, "cropLeft \(c.cropLeft) (content starts at 0.15)")
        #expect(c.cropRight >= 0.15 && c.cropRight <= 0.18, "cropRight \(c.cropRight)")
        #expect(c.cropTop >= 0.2 && c.cropTop <= 0.24, "cropTop \(c.cropTop) (content starts at 0.2)")
        #expect(c.cropBottom >= 0.2 && c.cropBottom <= 0.24, "cropBottom \(c.cropBottom)")
    }

    @Test("Auto-inscribe leaves an already-full image essentially uncropped")
    func autoInscribeFullImage() {
        let model = CorrectionModel(image: Self.platform(Self.split(400, 200)))
        model.autoInscribe()
        let c = model.correction
        for v in [c.cropLeft, c.cropRight, c.cropTop, c.cropBottom] {
            #expect(v < 0.02, "a fully covered image lost \(v) to auto-inscribe")
        }
    }

    @Test("The reduced fallback stays between 16 MP and 400 MP")
    func reducedMaxPixelBounds() {
        let side = CorrectionModel.reducedMaxPixel()
        let pixels = Double(side / 2) * Double(side / 2)   // side = 2·√pixels
        #expect(side >= 2048)
        #expect(pixels >= 15_900_000 && pixels <= 400_100_000, "side \(side) → \(pixels) px")
    }

    @Test("downscale caps the longest side and keeps the aspect ratio")
    func downscaleBounds() throws {
        let big = Self.split(3000, 1000)
        let small = try #require(CorrectionModel.downscale(big, maxDimension: 600))
        #expect(small.width == 600 && small.height == 200)
        let tiny = Self.split(300, 100)
        #expect(CorrectionModel.downscale(tiny, maxDimension: 600)?.width == 300, "never upscales")
    }
}
