import CoreGraphics
import CoreText
import Foundation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Supplies the panorama shown by the demo viewer (`-PanoOwlDemo 360`) for
/// previews / screenshots. Uses a real equirectangular photo bundled in the
/// asset catalog; falls back to a synthetic grid only if the asset is missing.
enum DemoPanorama {
    static func equirect(width: Int = 2048, height: Int = 1024) -> PlatformImage {
        if let real = bundled() { return real }
        return synthetic(width: width, height: height)
    }

    private static func bundled() -> PlatformImage? {
        #if os(iOS)
        return UIImage(named: "DemoPanorama")
        #elseif os(macOS)
        return NSImage(named: "DemoPanorama")
        #else
        return nil
        #endif
    }

    // MARK: - Synthetic fallback (cross-platform CoreGraphics + CoreText)

    private static func synthetic(width: Int, height: Int) -> PlatformImage {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: 0, space: cs,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let w = CGFloat(width), h = CGFloat(height)
        func color(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor {
            CGColor(colorSpace: cs, components: [CGFloat(r), CGFloat(g), CGFloat(b), CGFloat(a)])!
        }
        let grad = CGGradient(colorsSpace: cs, colors: [
            color(0.55, 0.72, 0.95), color(0.45, 0.55, 0.78), color(0.42, 0.32, 0.2)
        ] as CFArray, locations: [0, 0.5, 1])!
        ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: h), end: .zero, options: [])
        ctx.setStrokeColor(color(1, 1, 1, 0.4)); ctx.setLineWidth(2)
        for i in 0...12 { let x = CGFloat(i) * w / 12; ctx.move(to: CGPoint(x: x, y: 0)); ctx.addLine(to: CGPoint(x: x, y: h)) }
        for j in 0...6 { let y = CGFloat(j) * h / 6; ctx.move(to: CGPoint(x: 0, y: y)); ctx.addLine(to: CGPoint(x: w, y: y)) }
        ctx.strokePath()
        let cg = ctx.makeImage()!
        #if os(iOS)
        return PlatformImage(cgImage: cg)
        #else
        return PlatformImage(cgImage: cg, size: NSSize(width: w, height: h))
        #endif
    }
}
