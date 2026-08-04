import SwiftUI
import CoreImage
import CoreGraphics
import ImageIO
import PanoCore
#if canImport(os)
import os
#endif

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
            // Never `CGImageSourceCreateImageAtIndex` the original unconditionally: a
            // 20301×11436 (232 MP) stitch realises ~1.9 GB of 16-bit source, and the
            // correction chain then needs two more full RGBA8 canvases on top. That
            // combination is what killed the app on Apply. `loadForEditing` decodes
            // downsampled instead whenever the full canvas doesn't fit the budget, and
            // returns nil rather than attempting an allocation the process can't survive
            // — in which case we fall back to the bounded preview, which always fits.
            let cg = url.flatMap { Self.loadForEditing($0) } ?? fallback
            guard let cg else { return nil }
            return Self.render(correction, to: cg)
        }.value
    }

    /// Decode the original stitch for a full-resolution edit, **bounded** to a canvas
    /// this process can actually hold. Returns nil if the file can't be read at all.
    nonisolated static func loadForEditing(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else {
            // Dimensions unknown — can't budget, so don't gamble on a full decode.
            return nil
        }
        let cap = editPixelCap()
        if w * h <= cap { return CGImageSourceCreateImageAtIndex(src, 0, nil) }

        // Downsample WHILE decoding — ImageIO never materialises the full image, so peak
        // memory tracks the *thumbnail* size, not the 232 MP source.
        let scale = (Double(cap) / (Double(w) * Double(h))).squareRoot()
        let maxPixel = max(2048, Int((Double(max(w, h)) * scale).rounded(.down)))
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// How many pixels the correction chain can afford to work over.
    ///
    /// `applyBytesPerPixel` is **measured**, not guessed. Instrumenting the whole Apply
    /// path (bounded decode → reorient → PNG write) against a 20301×11436 16-bit TIFF
    /// gives a peak that scales linearly with the *rendered* canvas:
    ///
    ///       9 MP → 226 MB · 37 MP → 678 MB · 126 MP → 2089 MB · 232 MP → 3788 MB
    ///                                                      ≈ 16.5 bytes/pixel
    ///
    /// It breaks down as ImageIO's decode intermediate + the reorient's two RGBA8
    /// canvases (`EquirectReorient.scratchBytesPerPixel`) + the encode. 232 MP therefore
    /// wants ~3.8 GB — which is why Apply jetsammed on the user's 232 MP stitch, on a
    /// device whose own stitch log shows only ~2 GB of headroom.
    ///
    /// The budget comes from what the process reports as actually available, so a phone
    /// under memory pressure caps harder than a Mac, and a small panorama is never
    /// downscaled at all.
    nonisolated static let applyBytesPerPixel = 17

    nonisolated static func editPixelCap() -> Int {
        let available: Int
        // Same override the stitcher honours, so the Simulator (which otherwise sees the
        // Mac's whole RAM) and tests can pin a realistic device budget. getenv, not
        // ProcessInfo.environment — the latter is snapshotted at launch.
        if let c = getenv("PANO_AVAIL_MB"), let mb = Int(String(cString: c)), mb > 0 {
            available = mb * 1_048_576
        } else {
            #if os(iOS)
            available = Int(os_proc_available_memory())
            #else
            available = Int(min(ProcessInfo.processInfo.physicalMemory / 2, 8 << 30))
            #endif
        }
        // `available` is already headroom-to-jetsam, but the edit screen still holds the
        // on-screen preview, a CIContext and Metal's caches, and the measurement above
        // was taken in a bare process — so keep a quarter back.
        let usable = Int(Double(max(available, 256 << 20)) * 0.75)
        // Floor: never degrade an edit below 16 MP over a pessimistic reading.
        // Ceiling: keep a 64 GB Mac from cheerfully attempting a 4 GP canvas.
        return max(16_000_000, min(usable / applyBytesPerPixel, 400_000_000))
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
        // Row 0 = top. A plain `draw` into a CGBitmapContext already lands the image's
        // TOP scanline in row 0 — the backing store is top-down even though CG's
        // drawing space is bottom-left. The `translateBy(0, h) + scaleBy(1, -1)` that
        // used to be here inverted the mask, so `rect.y` measured the gap from the
        // BOTTOM and the derived `cropTop`/`cropBottom` came out SWAPPED: on any
        // asymmetric warp (perspective pull, horizon bend) auto-inscribe trimmed the
        // wrong edge. Same root cause as the reorient mirror.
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
        let rotated = correction.rotate(cg)       // whole-image 90° steps (fix upside-down)
        let oriented = correction.reorient(rotated)   // 360 sphere reorientation (no-op if 2D)
        let bent = correction.bend(oriented)     // CoreGraphics horizon-arch warp, before the CI chain
        // Straighten/perspective/crop all identity? `bent` IS the answer — pushing it
        // through Core Image would allocate another full canvas to copy it unchanged.
        guard correction.needsCoreImageStage else { return platformImage(bent) }
        let ctx = context ?? CIContext(options: [.useSoftwareRenderer: false])
        let out = correction.apply(to: CIImage(cgImage: bent))
        guard let result = ctx.createCGImage(out, from: out.extent) else { return nil }
        return platformImage(result)
    }

    nonisolated private static func platformImage(_ cg: CGImage) -> PlatformImage {
        #if os(iOS)
        return PlatformImage(cgImage: cg)
        #else
        return PlatformImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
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
