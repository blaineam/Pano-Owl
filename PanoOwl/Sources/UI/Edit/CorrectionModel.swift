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
    /// The original FULL-RESOLUTION stitch file. Edits render against this so applying
    /// a tweak doesn't shrink the panorama to the preview size.
    private let fullResURL: URL?
    private let previewCG: CGImage?
    private let liveCG: CGImage?          // tiny preview for smooth live dragging
    var correction = PanoCorrection() { didSet { render() } }
    var rendered: PlatformImage?
    /// While a slider is being dragged, render the tiny preview; on release, the full
    /// preview. Keeps the CPU 360-reorient resample feeling instant.
    var live = false { didSet { if oldValue != live { render() } } }

    private let context = CIContext(options: [.useSoftwareRenderer: false])

    init(image: PlatformImage, fullResURL: URL? = nil) {
        fullImage = image
        self.fullResURL = fullResURL
        previewCG = image.cgImageValue.flatMap { Self.downscale($0, maxDimension: 1100) }
        liveCG = image.cgImageValue.flatMap { Self.downscale($0, maxDimension: 520) }
        render()
    }

    func render() {
        guard let cg = (live ? (liveCG ?? previewCG) : previewCG) else { return }
        rendered = apply(to: cg)
    }

    /// Full-resolution corrected image (for save / view). Loads the original stitch at
    /// FULL resolution from disk (not the preview) so the export keeps every pixel.
    func finalImage() -> PlatformImage? {
        var cg = fullImage.cgImageValue
        if let fullResURL, let src = CGImageSourceCreateWithURL(fullResURL as CFURL, nil),
           let full = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            cg = full
        }
        guard let cg else { return nil }
        return apply(to: cg)
    }

    /// Auto-crop to the **largest rectangle of real image data** — finds the biggest
    /// solid box inside the stitched panorama's valid (non-transparent) pixels,
    /// after the current straighten/distort/perspective, and sets the crop insets.
    func autoInscribe() {
        guard let base = fullImage.cgImageValue else { return }
        let bent = correction.bend(base)
        let geom = correction.applyGeometry(to: CIImage(cgImage: bent))
        guard let geomCG = context.createCGImage(geom, from: geom.extent),
              let small = Self.downscale(geomCG, maxDimension: 700) else { return }

        let w = small.width, h = small.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let bmp = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: bmp) else { return }
        ctx.translateBy(x: 0, y: CGFloat(h)); ctx.scaleBy(x: 1, y: -1)   // row 0 = top
        ctx.draw(small, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Valid = opaque AND not a near-black border. (Warps often leave OPAQUE black
        // edges, not transparent ones, so an alpha-only test left black cut-outs.)
        var mask = [Bool](repeating: false, count: w * h)
        for i in 0..<(w * h) {
            let a = px[i * 4 + 3]
            let lum = Int(px[i * 4]) + Int(px[i * 4 + 1]) + Int(px[i * 4 + 2])
            mask[i] = a > 24 && lum > 18
        }

        guard let rect = InscribedRect.largest(mask: mask, width: w, height: h),
              rect.width > 4, rect.height > 4 else { return }
        var c = correction
        c.cropLeft = Double(rect.x) / Double(w)
        c.cropRight = Double(w - (rect.x + rect.width)) / Double(w)
        c.cropTop = Double(rect.y) / Double(h)
        c.cropBottom = Double(h - (rect.y + rect.height)) / Double(h)
        correction = c
    }

    private func apply(to cg: CGImage) -> PlatformImage? {
        let rotated = correction.rotate(cg)       // whole-image 90° steps (fix upside-down)
        let oriented = correction.reorient(rotated)   // 360 sphere reorientation (no-op if 2D)
        let bent = correction.bend(oriented)     // CoreGraphics horizon-arch warp, before the CI chain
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
