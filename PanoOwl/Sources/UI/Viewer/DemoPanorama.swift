import CoreGraphics
import CoreText
import Foundation

/// Generates a synthetic equirectangular panorama for previews / screenshots /
/// viewer verification (no PII). Cross-platform (CoreGraphics + CoreText).
enum DemoPanorama {
    static func equirect(width: Int = 2048, height: Int = 1024) -> PlatformImage {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: 0, space: cs,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let w = CGFloat(width), h = CGFloat(height)
        func color(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor {
            CGColor(colorSpace: cs, components: [CGFloat(r), CGFloat(g), CGFloat(b), CGFloat(a)])!
        }

        // Sky → ground gradient by latitude.
        let grad = CGGradient(colorsSpace: cs, colors: [
            color(0.55, 0.72, 0.95), color(0.45, 0.55, 0.78), color(0.42, 0.32, 0.2)
        ] as CFArray, locations: [0, 0.5, 1])!
        ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: h), end: .zero, options: [])

        // Longitude hue bands (every 30°).
        let hues: [(Double, Double, Double)] = [
            (0.9,0.4,0.4),(0.9,0.7,0.4),(0.8,0.9,0.4),(0.4,0.9,0.5),(0.4,0.9,0.9),
            (0.4,0.6,0.95),(0.6,0.4,0.95),(0.9,0.4,0.85),(0.95,0.5,0.5),(0.6,0.85,0.6),(0.85,0.85,0.5),(0.5,0.75,0.95)]
        for i in 0..<12 {
            let c = hues[i]; ctx.setFillColor(color(c.0, c.1, c.2, 0.16))
            ctx.fill(CGRect(x: CGFloat(i) * w / 12, y: 0, width: w / 12, height: h))
        }

        // Lat–lon grid.
        ctx.setStrokeColor(color(1, 1, 1, 0.45)); ctx.setLineWidth(2)
        for i in 0...12 { let x = CGFloat(i) * w / 12; ctx.move(to: CGPoint(x: x, y: 0)); ctx.addLine(to: CGPoint(x: x, y: h)) }
        for j in 0...6 { let y = CGFloat(j) * h / 6; ctx.move(to: CGPoint(x: 0, y: y)); ctx.addLine(to: CGPoint(x: w, y: y)) }
        ctx.strokePath()

        // Equator.
        ctx.setStrokeColor(color(1, 0.9, 0.2, 0.85)); ctx.setLineWidth(4)
        ctx.move(to: CGPoint(x: 0, y: h / 2)); ctx.addLine(to: CGPoint(x: w, y: h / 2)); ctx.strokePath()

        // Label via CoreText.
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 48, nil)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color(1, 1, 1)]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Pano Owl — equator", attributes: attrs))
        ctx.textPosition = CGPoint(x: 40, y: h / 2 + 14)
        CTLineDraw(line, ctx)

        let cg = ctx.makeImage()!
        #if os(iOS)
        return PlatformImage(cgImage: cg)
        #else
        return PlatformImage(cgImage: cg, size: NSSize(width: w, height: h))
        #endif
    }
}
