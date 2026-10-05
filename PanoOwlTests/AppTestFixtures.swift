import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Image fixtures shared by the platform-agnostic app tests (these files compile into
/// both the iOS and the macOS test bundles; `StitchRuntimeTests` is iOS-only).
enum AppTestFixtures {

    /// Dark background with deterministic coloured blobs — enough features to register.
    static func texturedImage(_ w: Int, _ h: Int, seed: UInt64 = 0x9E3779B97F4A7C15) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        var s = seed
        func rnd() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(UInt64(1) << 53) }
        let count = max(140, w * h / 2600)
        for _ in 0..<count {
            ctx.setFillColor(CGColor(red: rnd(), green: rnd(), blue: rnd(), alpha: 1))
            let x = rnd() * Double(w), y = rnd() * Double(h), sz = 12 + rnd() * 48
            if rnd() > 0.5 { ctx.fillEllipse(in: CGRect(x: x, y: y, width: sz, height: sz)) }
            else { ctx.fill(CGRect(x: x, y: y, width: sz, height: sz)) }
        }
        return ctx.makeImage()!
    }

    static func writePNG(_ image: CGImage, _ url: URL) throws {
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dst, image, nil)
        guard CGImageDestinationFinalize(dst) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Top-down RGBA8 pixels of a file, drawn channel-correct.
    static func rgba(of url: URL) -> (w: Int, h: Int, px: [UInt8])? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                      | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (w, h, px)
    }
}
