import SwiftUI
import CoreImage
import CoreGraphics
import PanoCore

/// Backs the correction editor: renders a `PanoCorrection` over a downscaled
/// preview live, and the full-resolution result on apply. Cross-platform.
@MainActor
@Observable
final class CorrectionModel {
    let fullImage: PlatformImage
    private let previewCG: CGImage?
    var correction = PanoCorrection() { didSet { render() } }
    var rendered: PlatformImage?

    private let context = CIContext(options: [.useSoftwareRenderer: false])

    init(image: PlatformImage) {
        fullImage = image
        previewCG = image.cgImageValue.flatMap { Self.downscale($0, maxDimension: 1400) }
        render()
    }

    func render() {
        guard let cg = previewCG else { return }
        rendered = apply(to: cg)
    }

    /// Full-resolution corrected image (for save / view).
    func finalImage() -> PlatformImage? {
        guard let cg = fullImage.cgImageValue else { return nil }
        return apply(to: cg)
    }

    private func apply(to cg: CGImage) -> PlatformImage? {
        let bent = correction.bend(cg)   // CoreGraphics horizon-arch warp, before the CI chain
        let out = correction.apply(to: CIImage(cgImage: bent))
        guard let result = context.createCGImage(out, from: out.extent) else { return nil }
        #if os(iOS)
        return PlatformImage(cgImage: result)
        #else
        return PlatformImage(cgImage: result, size: NSSize(width: result.width, height: result.height))
        #endif
    }

    /// Downscale a CGImage so its longest side ≤ maxDimension (cross-platform).
    static func downscale(_ cg: CGImage, maxDimension: CGFloat) -> CGImage? {
        let longest = CGFloat(max(cg.width, cg.height))
        guard longest > maxDimension else { return cg }
        let scale = maxDimension / longest
        let w = Int(CGFloat(cg.width) * scale), h = Int(CGFloat(cg.height) * scale)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return cg }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}
