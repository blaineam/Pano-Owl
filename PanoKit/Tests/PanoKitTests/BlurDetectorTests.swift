import Testing
import CoreGraphics
@testable import PanoCapture

struct BlurDetectorTests {

    private func image(_ draw: (CGContext, Int, Int) -> Void, _ s: Int = 256) -> CGImage {
        let ctx = CGContext(data: nil, width: s, height: s, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        draw(ctx, s, s)
        return ctx.makeImage()!
    }

    @Test("Sharp detail scores higher than a smooth blur")
    func sharpVsBlur() {
        // Sharp: fine high-contrast checkerboard.
        let sharp = image { ctx, s, _ in
            for y in stride(from: 0, to: s, by: 8) {
                for x in stride(from: 0, to: s, by: 8) where (x / 8 + y / 8) % 2 == 0 {
                    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                    ctx.fill(CGRect(x: x, y: y, width: 8, height: 8))
                }
            }
        }
        // Blurry: a smooth gradient (no high-frequency detail).
        let blurry = image { ctx, s, _ in
            let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                               colors: [CGColor(red: 0, green: 0, blue: 0, alpha: 1),
                                        CGColor(red: 1, green: 1, blue: 1, alpha: 1)] as CFArray,
                               locations: [0, 1])!
            ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: s, y: s), options: [])
        }
        #expect(BlurDetector.sharpness(of: sharp) > BlurDetector.sharpness(of: blurry) * 5)
    }

    @Test("Confidence drops below baseline")
    func confidence() {
        let baseline = 1000.0
        #expect(FrameQuality.confidence(sharpness: 1000, baseline: baseline).isAcceptable)
        #expect(!FrameQuality.confidence(sharpness: 200, baseline: baseline).isAcceptable)
    }
}
