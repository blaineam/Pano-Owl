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
    /// Renders OFF the main actor — a 200+ MP stitch takes seconds through Core
    /// Image, and doing that synchronously froze the whole Adjust view on Done.
    func finalImage() async -> PlatformImage? {
        let correction = self.correction
        let fallback = fullImage.cgImageValue
        let url = fullResURL
        return await Task.detached(priority: .userInitiated) {
            var cg = fallback
            if let url, let src = CGImageSourceCreateWithURL(url as CFURL, nil),
               let full = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                cg = full
            }
            guard let cg else { return nil }
            return Self.render(correction, to: cg)
        }.value
    }

    /// Auto-crop to the **largest rectangle of real image data** — finds the biggest
    /// solid box inside the stitched panorama's valid (non-transparent) pixels,
    /// after the current straighten/distort/perspective, and sets the crop insets.
    func autoInscribe() {
        guard let base = fullImage.cgImageValue else { return }
        // Measure at mask scale, not full resolution: crop insets are fractions of
        // the corrected extent, so they're scale-invariant — and running bend + the
        // CI chain over a 200+ MP stitch on the main actor froze the UI for seconds
        // (the stale pre-crop preview then mismatched the crop that got applied).
        // The pre-chain must MATCH apply(to:) exactly (rotate → reorient → bend →
        // geometry); the old path skipped rotate/reorient, so with any
        // reorientation set the rectangle was measured in the wrong space.
        guard let baseSmall = Self.downscale(base, maxDimension: 1600) else { return }
        let rotated = correction.rotate(baseSmall)
        let oriented = correction.reorient(rotated)
        let bent = correction.bend(oriented)
        let geom = correction.applyGeometry(to: CIImage(cgImage: bent))
        guard let small = context.createCGImage(geom, from: geom.extent) else { return }

        let w = small.width, h = small.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let bmp = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: bmp) else { return }
        ctx.translateBy(x: 0, y: CGFloat(h)); ctx.scaleBy(x: 1, y: -1)   // row 0 = top
        ctx.draw(small, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Invalid = (transparent OR near-black) **and connected to the canvas border**.
        // The old "any dark pixel is invalid" rule treated dark CONTENT — shadows, night
        // sky, dark furniture — as holes, so the rectangle dodged legitimate image area
        // and came out small or oddly placed. Border-flood keeps interior darkness valid
        // while still eating opaque-black warp edges (which always touch the border).
        let n = w * h
        var candidate = [Bool](repeating: false, count: n)   // could be border filler
        for i in 0..<n {
            let a = px[i * 4 + 3]
            let lum = Int(px[i * 4]) + Int(px[i * 4 + 1]) + Int(px[i * 4 + 2])
            // Anything short of fully opaque is a border-filler candidate: the mask
            // downscale smears alpha across boundary cells, and the old ≤24 cutoff
            // let semi-transparent smear count as valid — the rectangle then reached
            // into it and the applied crop still showed transparent slivers at the
            // corners. Border-connectivity (below) keeps interior dark/soft content
            // safe, so the aggressive threshold costs nothing.
            candidate[i] = a < 250 || lum <= 18
        }
        var invalid = [Bool](repeating: false, count: n)
        var queue = [Int](); queue.reserveCapacity(n / 8)
        func seed(_ i: Int) { if candidate[i], !invalid[i] { invalid[i] = true; queue.append(i) } }
        for x in 0..<w { seed(x); seed((h - 1) * w + x) }
        for y in 0..<h { seed(y * w); seed(y * w + (w - 1)) }
        var head = 0
        while head < queue.count {
            let i = queue[head]; head += 1
            let x = i % w, y = i / w
            if x > 0 { seed(i - 1) }
            if x < w - 1 { seed(i + 1) }
            if y > 0 { seed(i - w) }
            if y < h - 1 { seed(i + w) }
        }
        var mask = [Bool](repeating: false, count: n)
        for i in 0..<n { mask[i] = !invalid[i] }

        guard var rect = InscribedRect.largest(mask: mask, width: w, height: h),
              rect.width > 6, rect.height > 6 else { return }
        // One-cell conservative inset: downscale blending can smear a sub-cell black
        // fringe across the boundary cells — guarantee a clean edge at full resolution.
        rect = (x: rect.x + 1, y: rect.y + 1, width: rect.width - 2, height: rect.height - 2)
        var c = correction
        c.cropLeft = Double(rect.x) / Double(w)
        c.cropRight = Double(w - (rect.x + rect.width)) / Double(w)
        c.cropTop = Double(rect.y) / Double(h)
        c.cropBottom = Double(h - (rect.y + rect.height)) / Double(h)
        correction = c
    }

    private func apply(to cg: CGImage) -> PlatformImage? {
        Self.render(correction, to: cg, context: context)
    }

    /// The one true correction chain — previews and the full-res final render both
    /// go through here so what's previewed is exactly what's applied.
    nonisolated private static func render(_ correction: PanoCorrection, to cg: CGImage,
                                           context: CIContext? = nil) -> PlatformImage? {
        let ctx = context ?? CIContext(options: [.useSoftwareRenderer: false])
        let rotated = correction.rotate(cg)       // whole-image 90° steps (fix upside-down)
        let oriented = correction.reorient(rotated)   // 360 sphere reorientation (no-op if 2D)
        let bent = correction.bend(oriented)     // CoreGraphics horizon-arch warp, before the CI chain
        let out = correction.apply(to: CIImage(cgImage: bent))
        guard let result = ctx.createCGImage(out, from: out.extent) else { return nil }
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
