import UIKit

/// Generates a synthetic equirectangular panorama for previews / screenshots /
/// viewer verification (no PII). A lat–lon grid + hue sweep makes the sphere
/// mapping and orientation easy to read.
enum DemoPanorama {
    static func equirect(width: Int = 2048, height: Int = 1024) -> UIImage {
        let size = CGSize(width: width, height: height)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let cg = ctx.cgContext
            // Sky→ground gradient by latitude.
            let colors = [UIColor(hue: 0.58, saturation: 0.5, brightness: 0.95, alpha: 1).cgColor,
                          UIColor(hue: 0.55, saturation: 0.3, brightness: 0.7, alpha: 1).cgColor,
                          UIColor(hue: 0.09, saturation: 0.5, brightness: 0.45, alpha: 1).cgColor]
            let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                  colors: colors as CFArray, locations: [0, 0.5, 1])!
            cg.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: height), options: [])

            // Longitude hue bands (every 30°) so left/right wrap is visible.
            for i in 0..<12 {
                let x = CGFloat(i) * size.width / 12
                cg.setFillColor(UIColor(hue: CGFloat(i) / 12, saturation: 0.6, brightness: 0.9, alpha: 0.18).cgColor)
                cg.fill(CGRect(x: x, y: 0, width: size.width / 12, height: size.height))
            }

            // Lat–lon grid lines.
            cg.setStrokeColor(UIColor.white.withAlphaComponent(0.45).cgColor)
            cg.setLineWidth(2)
            for i in 0...12 { let x = CGFloat(i) * size.width / 12
                cg.move(to: CGPoint(x: x, y: 0)); cg.addLine(to: CGPoint(x: x, y: size.height)) }
            for j in 0...6 { let y = CGFloat(j) * size.height / 6
                cg.move(to: CGPoint(x: 0, y: y)); cg.addLine(to: CGPoint(x: size.width, y: y)) }
            cg.strokePath()

            // Equator emphasis + label.
            cg.setStrokeColor(UIColor.yellow.withAlphaComponent(0.8).cgColor)
            cg.setLineWidth(4)
            cg.move(to: CGPoint(x: 0, y: size.height / 2))
            cg.addLine(to: CGPoint(x: size.width, y: size.height / 2)); cg.strokePath()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.boldSystemFont(ofSize: 48), .foregroundColor: UIColor.white]
            ("Pano Owl — equator" as NSString).draw(at: CGPoint(x: 40, y: size.height / 2 - 60), withAttributes: attrs)
        }
    }
}
