import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import PanoCore

struct HDRTests {

    @Test("Exposure fusion of dark/mid/bright brackets yields a mid-exposed image")
    func fuseBrackets() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }   // needs a Metal device

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // A textured base, rendered at three exposures (scaled brightness).
        let urls = try [0.3, 1.0, 2.2].enumerated().map { (i, gain) -> URL in
            let img = Self.exposure(gain: gain)
            let u = dir.appendingPathComponent("b\(i).png")
            try Self.write(img, u); return u
        }

        let result = try await engine.fuseExposures(urls.map { PanoSourceImage(url: $0) },
                                                    outputDirectory: dir.appendingPathComponent("out"))
        #expect(result.pixelWidth == 200 && result.pixelHeight == 200)

        // The fused image should be well-exposed: mean luminance near mid, not
        // crushed (like the dark frame) or blown (like the bright frame).
        let lum = Self.meanLuminance(result.outputURL)
        #expect(lum > 0.25 && lum < 0.85, "fused mean luminance \(lum) should be mid-range")
    }

    static func exposure(gain: Double, size: Int = 200) -> CGImage {
        let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        var seed: UInt64 = 0xABCDEF12
        func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1; return Double(seed >> 11) / Double(UInt64(1) << 53) }
        for y in stride(from: 0, to: size, by: 10) {
            for x in stride(from: 0, to: size, by: 10) {
                let base = 0.5 + 0.4 * (rnd() - 0.5)
                let v = min(1.0, base * gain)
                ctx.setFillColor(CGColor(red: v, green: v * 0.9, blue: v * 0.8, alpha: 1))
                ctx.fill(CGRect(x: x, y: y, width: 10, height: 10))
            }
        }
        return ctx.makeImage()!
    }

    static func write(_ image: CGImage, _ url: URL) throws {
        let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, image, nil)
        guard CGImageDestinationFinalize(dst) else { throw NSError(domain: "t", code: 1) }
    }

    static func meanLuminance(_ url: URL) -> Double {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return 0 }
        let w = 32, h = 32
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0.0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            sum += (0.299 * Double(bytes[i]) + 0.587 * Double(bytes[i+1]) + 0.114 * Double(bytes[i+2])) / 255
        }
        return sum / Double(w * h)
    }
}
