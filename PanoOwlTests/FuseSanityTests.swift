import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PanoCore

/// Synthetic sanity checks for HDR exposure fusion: the fused output must keep the
/// input's ORIENTATION (top stays top) and EXPOSURE (fusing two identical mid-grey
/// frames returns ~the same grey — a double gamma / colorspace bug shows up as a
/// big luma shift). Uses tiny generated images, so it runs in seconds.
struct FuseSanityTests {

    /// 400×300: top half red, bottom half blue, both at value 128 (mid sRGB).
    private func makeTestPNG(at url: URL) throws {
        let w = 400, h = 300
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                            bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        // CGContext origin is BOTTOM-left: fill the bottom half blue first, top half red.
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h / 2))          // bottom = blue
        ctx.setFillColor(CGColor(red: 0.5, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: h / 2, width: w, height: h / 2))      // top = red
        let cg = ctx.makeImage()!
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cg, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    @Test("fused output keeps orientation and exposure")
    func fuseSanity() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let u1 = dir.appendingPathComponent("a.png"), u2 = dir.appendingPathComponent("b.png")
        try makeTestPNG(at: u1); try makeTestPNG(at: u2)

        let r = try await engine.fuseExposures([PanoSourceImage(url: u1), PanoSourceImage(url: u2)],
                                               outputDirectory: dir, bitDepth: .eight)
        let src = try #require(CGImageSourceCreateWithURL(r.outputURL as CFURL, nil))
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 400]
        let cg = try #require(CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary))
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let bctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8,
                             bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        bctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))   // row 0 of px = TOP row

        func rgb(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
            let i = (y * w + x) * 4; return (Int(px[i]), Int(px[i + 1]), Int(px[i + 2]))
        }
        let top = rgb(w / 2, h / 4), bottom = rgb(w / 2, 3 * h / 4)
        print("FUSE-SANITY: top=\(top) bottom=\(bottom) (expect top red ~128, bottom blue ~128)")
        // Orientation: top must be the RED half.
        #expect(top.r > top.b + 40, "fused output is vertically flipped: top=\(top)")
        #expect(bottom.b > bottom.r + 40, "fused output is vertically flipped: bottom=\(bottom)")
        // Exposure: fusing two identical frames must return ≈ the input value (128).
        // A linear/sRGB double-gamma bug reads ~186 here.
        #expect(abs(top.r - 128) < 25, "fused exposure shifted: top red=\(top.r), expected ≈128")
        #expect(abs(bottom.b - 128) < 25, "fused exposure shifted: bottom blue=\(bottom.b), expected ≈128")
    }
}
