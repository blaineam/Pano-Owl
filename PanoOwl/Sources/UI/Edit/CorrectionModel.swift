import SwiftUI
import CoreGraphics
import ImageIO
import PanoCore
#if canImport(os)
import os
#endif

/// Backs the correction editor: renders a `PanoCorrection` over a downscaled preview
/// live, and the **full-resolution** result on apply. Cross-platform.
///
/// ## Full resolution, bounded memory
///
/// Applying an edit used to run the chain stage by stage — `rotate` → `reorient` →
/// `bend` → Core Image → crop — each stage realising another full canvas. Measured
/// end to end that came to **16.3 B/px**, i.e. 3788 MB on a 232 MP panorama, on a
/// device with ~2 GB of headroom. It crashed, and the stop-gap was to decode the
/// original downsampled whenever the full canvas didn't fit a budget: a 232 MP
/// panorama quietly became a 92 MP one, with nothing on screen saying so.
///
/// `CorrectionRenderer` replaces that with a single composed inverse map rendered
/// band by band from a memory-mapped source, measured at **0.02 B/px** — a constant,
/// not a fraction of the canvas. Editing at full resolution is now the ordinary case
/// at any size, and `resolutionNotice` is non-nil only in the genuinely degraded
/// cases, which the editor shows the user *before* they commit.
@MainActor
@Observable
final class CorrectionModel {
    let fullImage: PlatformImage
    /// The original FULL-RESOLUTION stitch file. Edits render against this, out of core.
    private let fullResURL: URL?
    private let previewPlane: MappedPlane?
    private let livePlane: MappedPlane?          // tiny preview for smooth live dragging

    var correction = PanoCorrection() { didSet { render() } }
    var rendered: PlatformImage?
    /// While a slider is being dragged, render the tiny preview; on release, the full
    /// preview. Keeps the CPU 360-reorient resample feeling instant.
    var live = false { didSet { if oldValue != live { render() } } }

    /// 0…1 while a full-resolution apply is running, nil otherwise. A 232 MP edit is
    /// not instant, and a spinner with no sense of progress reads as a hang.
    var applyProgress: Double?

    /// Set when this panorama **cannot** be edited at full resolution — shown in the
    /// editor before the user commits, and carried out with the result. Nil is the
    /// normal case.
    var resolutionNotice: String?

    /// Pixel dimensions the applied edit will have, for the editor's status line.
    var outputSize: CGSize {
        let base = fullResSize ?? fullImage.pixelSize
        let geo = CorrectionGeometry(correction,
                                     sourceWidth: Int(base.width), sourceHeight: Int(base.height))
        return CGSize(width: geo.outputWidth, height: geo.outputHeight)
    }
    private var fullResSize: CGSize?

    /// The outcome of Done. `url` is a full-resolution file on disk when there is one;
    /// otherwise `image` carries the whole result (the in-memory editing path).
    struct Applied {
        var url: URL?
        var image: PlatformImage
        var size: CGSize
        /// Non-nil when the result is NOT at the panorama's full resolution.
        var reducedResolutionNotice: String?
    }

    init(image: PlatformImage, fullResURL: URL? = nil) {
        fullImage = image
        self.fullResURL = fullResURL
        previewPlane = image.cgImageValue
            .flatMap { Self.downscale($0, maxDimension: 1100) }
            .flatMap { MappedPlane.inMemory($0) }
        livePlane = image.cgImageValue
            .flatMap { Self.downscale($0, maxDimension: 520) }
            .flatMap { MappedPlane.inMemory($0) }
        if let fullResURL, let d = CorrectionSource.dimensions(of: fullResURL) {
            fullResSize = CGSize(width: d.width, height: d.height)
        }
        render()
        checkFeasibility()
    }

    /// Ask the renderer, off the main actor, whether a full-resolution edit of this
    /// panorama fits — so the editor can say so up front instead of silently shrinking.
    private func checkFeasibility() {
        guard let url = fullResURL else { return }
        let work = Self.workDirectory()
        Task.detached(priority: .utility) {
            let plan = CorrectionRenderer.plan(source: url, correction: PanoCorrection(),
                                               workDirectory: work)
            let notice = plan?.limitation
            await MainActor.run { self.resolutionNotice = notice }
        }
    }

    func render() {
        guard let plane = (live ? (livePlane ?? previewPlane) : previewPlane) else { return }
        // Previews go through the SAME composed map the apply does, so what is previewed
        // is exactly what is applied — including the single-resample sharpness the staged
        // chain could not give.
        rendered = CorrectionRenderer.renderInMemory(correction, plane: plane)
            .map(Self.platformImage)
    }

    // MARK: - Apply

    /// Render the correction at full resolution and return the file it was written to.
    ///
    /// Runs entirely off the main actor and reports progress as it goes: a 232 MP edit
    /// takes tens of seconds, and doing it synchronously froze the Adjust view on Done.
    func apply() async -> Applied? {
        applyProgress = 0
        defer { applyProgress = nil }

        guard let url = fullResURL else {
            // No original on disk (the library's in-memory editing path) — the loaded
            // image IS the panorama, so render it whole. Bounded by construction.
            guard let cg = fullImage.cgImageValue,
                  let out = CorrectionRenderer.renderInMemory(correction, source: cg) else { return nil }
            let img = Self.platformImage(out)
            return Applied(url: nil, image: img, size: img.pixelSize, reducedResolutionNotice: nil)
        }

        let work = Self.workDirectory()
        let correction = self.correction
        let plan = CorrectionRenderer.plan(source: url, correction: correction, workDirectory: work)

        if let limitation = plan?.limitation {
            // The genuine last resort. It still happens off the main actor, it still
            // produces a usable edit — and unlike before, the user is told.
            guard let img = await Self.renderReduced(url, correction: correction) else { return nil }
            return Applied(url: nil, image: img, size: img.pixelSize,
                           reducedResolutionNotice: limitation)
        }

        let dest = work.appendingPathComponent("corrected-\(UUID().uuidString)")
        do {
            let out = try await Task.detached(priority: .userInitiated) {
                try await CorrectionRenderer.renderToFile(
                    source: url, correction: correction, workDirectory: work,
                    destinationBase: dest,
                    progress: { f in Task { @MainActor in self.applyProgress = f } })
            }.value
            // A bounded preview for the screen; the file on disk keeps every pixel.
            let preview = PlatformImage.downsampledCGImage(contentsOf: out.url, maxPixel: 4096)
                .map(Self.platformImage) ?? fullImage
            return Applied(url: out.url, image: preview,
                           size: CGSize(width: out.width, height: out.height),
                           reducedResolutionNotice: nil)
        } catch is CancellationError {
            return nil
        } catch {
            #if canImport(os)
            Logger(subsystem: "com.blainemiller.OwlPano", category: "edit")
                .error("Full-resolution edit failed: \(String(describing: error), privacy: .public)")
            #endif
            // Never lose the user's edit to an IO failure — fall back to the bounded
            // render and say so, rather than returning nothing.
            guard let img = await Self.renderReduced(url, correction: correction) else { return nil }
            return Applied(url: nil, image: img, size: img.pixelSize,
                           reducedResolutionNotice: "This edit couldn't be applied at full size, "
                                + "so it was applied to a smaller copy. The original is unchanged.")
        }
    }

    /// The reduced-resolution path: decode downsampled (ImageIO never materialises the
    /// full image, so peak tracks the *thumbnail*) and render the same composed map over
    /// it. Only reached when `plan` says full resolution will not fit, or the
    /// full-resolution render failed outright — and never without telling the user.
    private nonisolated static func renderReduced(_ url: URL, correction: PanoCorrection) async -> PlatformImage? {
        await Task.detached(priority: .userInitiated) {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: reducedMaxPixel(),
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary),
                  let out = CorrectionRenderer.renderInMemory(correction, source: cg) else { return nil }
            return platformImage(out)
        }.value
    }

    /// Longest side of the reduced fallback, from the budget the engine itself uses so a
    /// phone under pressure caps harder than a Mac. 4 B/px for the render's canvas plus
    /// the decode's own intermediate, with a quarter held back for the editor's preview,
    /// the CIContext and Metal's caches.
    nonisolated static func reducedMaxPixel() -> Int {
        let usable = Int(Double(max(CorrectionRenderer.availableMemoryBytes(), 256 << 20)) * 0.75)
        let pixels = max(16_000_000, min(usable / 12, 400_000_000))
        return max(2048, Int(Double(pixels).squareRoot() * 2))
    }

    private static func workDirectory() -> URL {
        let d = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("edit", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    // MARK: - Auto-inscribe

    /// Auto-crop to the **largest rectangle of real image data** — finds the biggest
    /// solid box inside the stitched panorama's valid (non-transparent) pixels, after
    /// the current rotate/reorient/bend/straighten/perspective, and sets the crop insets.
    func autoInscribe() {
        // Measure at mask scale, not full resolution: crop insets are fractions of the
        // corrected extent, so they're scale-invariant — and running the chain over a
        // 200+ MP stitch on the main actor froze the UI for seconds (the stale pre-crop
        // preview then mismatched the crop that got applied).
        guard let base = fullImage.cgImageValue,
              let small = Self.downscale(base, maxDimension: 1600),
              let plane = MappedPlane.inMemory(small) else { return }
        // The pre-chain must MATCH what apply does. It now literally is the same code:
        // one render through the composed map with the crop cleared.
        var uncropped = correction
        uncropped.cropLeft = 0; uncropped.cropRight = 0
        uncropped.cropTop = 0; uncropped.cropBottom = 0
        guard let geom = CorrectionRenderer.renderInMemory(uncropped, plane: plane),
              let mask = MappedPlane.inMemory(geom) else { return }

        let w = geom.width, h = geom.height
        // Row 0 is the TOP row — `MappedPlane` is top-down throughout, and so are the
        // `cropTop`/`cropBottom` insets derived below. The bottom-up read that used to
        // be here made auto-inscribe trim the wrong edge on any asymmetric warp.
        let n = w * h
        var candidate = [Bool](repeating: false, count: n)
        for r in 0..<h {
            for c in 0..<w {
                let px = mask.pixel(col: c, row: r)
                let lum = px.x + px.y + px.z
                // Anything short of fully opaque is a border-filler candidate: the mask
                // downscale smears alpha across boundary cells, and a laxer cutoff lets
                // semi-transparent smear count as valid — the applied crop then still
                // showed transparent slivers at the corners.
                candidate[r * w + c] = px.w < 250.0 / 255 || lum <= 18.0 / 255
            }
        }
        // Invalid = (transparent OR near-black) **and connected to the canvas border**.
        // A plain "any dark pixel is invalid" rule treats dark CONTENT — shadows, night
        // sky, dark furniture — as holes. Border-flood keeps interior darkness valid
        // while still eating the opaque-black warp edges, which always touch the border.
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
        var valid = [Bool](repeating: false, count: n)
        for i in 0..<n { valid[i] = !invalid[i] }

        guard var rect = InscribedRect.largest(mask: valid, width: w, height: h),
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

    // MARK: - Helpers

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
