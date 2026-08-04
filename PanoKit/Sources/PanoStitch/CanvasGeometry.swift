import Foundation
import simd
import CVBridge
import PanoMetal

/// `StitchOptions.autoCrop`, implemented as a **restriction on which canvas
/// region gets composed** rather than as a crop of the finished image.
///
/// ## Why not crop the exported image
///
/// `PanoExporter.autoCropRect` works on a `CIImage`, i.e. it assumes the whole
/// canvas has been realised. Canvases here run 100–360 MP and the entire
/// out-of-core compositor exists precisely so they never are (cutting a 232 MP
/// export peak from 3788 MB). So the crop is folded into the canvas
/// origin/extent **before** tiling: tiles outside the kept rectangle are never
/// produced, the output file is already cropped when it is written, and peak
/// memory is unchanged (strictly lower — there are fewer tiles).
///
/// ## Why an inscribed rectangle and not a coverage threshold
///
/// A spherical/cylindrical canvas is the bounding box of *curved* footprints,
/// so it structurally cannot fill: the corners of the box are outside every
/// frame's warp no matter how carefully the capture was shot. Trimming
/// "transparent borders" (a tight bbox of covered pixels, which is what
/// `PanoExporter.autoCropRect` computes) therefore removes nothing at all —
/// the bbox of the covered region IS the canvas. The largest axis-aligned
/// rectangle that is entirely inside the covered region is the right tool, and
/// it is what the edit screen already uses (`PanoCore.InscribedRect`).
///
/// ## Why the mask is warp validity, not footprint rectangles
///
/// `PanoQuality.coverage` rasterises per-frame *bounding boxes*. Those
/// over-report badly on a curved projection — 0.9127 from rects vs 0.8135 from
/// real map validity on the same 14-frame set — and, crucially, they
/// over-report exactly where the empty wedges are: the bbox of a curved
/// footprint covers the very corners the warp leaves blank. An inscribed rect
/// over a rect-union mask is therefore ~the whole canvas, i.e. it would crop
/// nothing and leave the bug in place.
///
/// So the mask is built from what the compositor will actually paint: each
/// frame's warp map (`CVBackend.buildWarpMaps`, which yields negative source
/// coordinates for uncovered canvas pixels) on the projection path, and each
/// frame's inverse homography on the planar path — the same two source-bounds
/// tests the warp kernels apply (`sx < 0 || sy < 0 || sx > srcW-1 || sy > srcH-1`).
///
/// ## Bias
///
/// Cropping into real content is much worse than leaving a few empty pixels, so
/// every rounding here is outward:
///
///  * the mask is point-sampled on a coarse grid, so a cell that straddles the
///    content edge can read either way — the kept rect is therefore grown by
///    `marginCells` in all four directions after the search;
///  * the rect is only applied when it keeps at least `minKeptArea` of the
///    canvas (a mask that came out degenerate must not be trusted to throw most
///    of the panorama away);
///  * a rect within `noopFraction` of the canvas in both axes is treated as
///    "nothing to trim" and skipped entirely.
enum AutoCrop {

    /// Long side of the validity grid, in cells. 512 puts a cell at ~40 canvas
    /// px on a 20 000 px panorama — finer than the margin the search is then
    /// grown by, and ~0.2 M cells × frames of work (milliseconds).
    static let gridLongSide = 512

    /// Outward growth applied to the inscribed rect, in grid cells. Covers the
    /// point-sampling quantisation of the mask AND the ≤1 cell disagreement
    /// between the warper's ROI at the grid scale and at the compose scale.
    static let marginCells = 2

    /// Refuse to apply a rect that keeps less of the canvas than this. A crop
    /// this aggressive means the mask is wrong, not that the panorama is.
    static let minKeptArea = 0.35

    /// A rect at least this wide AND tall (as a fraction of the canvas) is
    /// treated as "already full" — no crop, no 3-pixel shuffle of the origin.
    static let noopFraction = 0.995

    /// The kept rect's ORIGIN is snapped down to a multiple of this.
    ///
    /// Not cosmetic. The Laplacian pyramid is not shift-invariant, and the
    /// compositor makes neighbouring tiles agree by flooring every padded tile
    /// origin to a multiple of `OutOfCoreCompositor.pyramidAlign` — i.e. the
    /// blend is computed on an absolute grid anchored at the CANVAS ORIGIN.
    /// Moving that origin by an arbitrary offset therefore re-decomposes the
    /// whole panorama on a different grid: measured on the 109 MP night
    /// capture, an unaligned crop left 10.5% of the retained pixels differing
    /// by more than 8/255 from the uncropped compose (mean |Δ| 3.3, max 169) —
    /// a legal but *different* blend, which makes "the crop preserved the
    /// content" impossible to state honestly. Snapping the origin to the same
    /// grid drops that to the tile-edge ring alone.
    ///
    /// Snapping is also strictly conservative: it only ever moves the origin
    /// outward, keeping up to 15 more pixels.
    static let originAlign = OutOfCoreCompositor.pyramidAlign

    /// Canvas coverage, sampled on a coarse grid, as the compositor will paint
    /// it. Cell `(u, v)` spans canvas x ∈ [u/scale, (u+1)/scale).
    struct Mask {
        var bits: [Bool]
        var cellsX: Int
        var cellsY: Int
        /// canvas px → cells.
        var scale: Double

        /// Fraction of the cells inside `rect` (canvas px; nil = whole canvas)
        /// that some frame actually covers. This is the honest coverage number
        /// — `PanoQuality.coverage` measures footprint bounding boxes.
        func coverage(in rect: (x: Int, y: Int, w: Int, h: Int)? = nil) -> Double {
            let u0: Int, v0: Int, u1: Int, v1: Int
            if let r = rect {
                u0 = max(0, Int((Double(r.x) * scale).rounded(.down)))
                v0 = max(0, Int((Double(r.y) * scale).rounded(.down)))
                u1 = min(cellsX, max(u0 + 1, Int((Double(r.x + r.w) * scale).rounded(.up))))
                v1 = min(cellsY, max(v0 + 1, Int((Double(r.y + r.h) * scale).rounded(.up))))
            } else {
                u0 = 0; v0 = 0; u1 = cellsX; v1 = cellsY
            }
            guard u1 > u0, v1 > v0 else { return 0 }
            var covered = 0
            for v in v0..<v1 {
                let row = v * cellsX
                for u in u0..<u1 where bits[row + u] { covered += 1 }
            }
            return Double(covered) / Double((u1 - u0) * (v1 - v0))
        }
    }

    /// Grid dimensions for a canvas — long side `gridLongSide`, aspect preserved.
    static func grid(canvasW: Int, canvasH: Int) -> (cellsX: Int, cellsY: Int, scale: Double) {
        let long = max(1, min(gridLongSide, max(canvasW, canvasH)))
        let scale = Double(long) / Double(max(canvasW, canvasH))
        let cellsX = max(1, min(canvasW, Int((Double(canvasW) * scale).rounded())))
        let cellsY = max(1, min(canvasH, Int((Double(canvasH) * scale).rounded())))
        return (cellsX, cellsY, scale)
    }

    /// Planar path: inverse-map each cell centre through every frame's `hInv`
    /// (exactly what `warp_accumulate_homography` does per pixel) and mark the
    /// cell covered when the result lands inside some source frame.
    static func planarMask(hInv: [simd_float3x3], sizes: [(w: Int, h: Int)],
                           minX: Int, minY: Int, canvasW: Int, canvasH: Int) -> Mask {
        let g = grid(canvasW: canvasW, canvasH: canvasH)
        var bits = [Bool](repeating: false, count: g.cellsX * g.cellsY)
        let inv = 1 / g.scale
        for (k, H) in hInv.enumerated() where k < sizes.count {
            let maxX = Float(sizes[k].w - 1), maxY = Float(sizes[k].h - 1)
            guard maxX > 0, maxY > 0 else { continue }
            for v in 0..<g.cellsY {
                let cy = Float(Double(minY) + (Double(v) + 0.5) * inv)
                let row = v * g.cellsX
                for u in 0..<g.cellsX where !bits[row + u] {
                    let cx = Float(Double(minX) + (Double(u) + 0.5) * inv)
                    let p = H * SIMD3<Float>(cx, cy, 1)
                    guard p.z != 0 else { continue }
                    let sx = p.x / p.z, sy = p.y / p.z
                    if sx >= 0, sy >= 0, sx <= maxX, sy <= maxY { bits[row + u] = true }
                }
            }
        }
        return Mask(bits: bits, cellsX: g.cellsX, cellsY: g.cellsY, scale: g.scale)
    }

    /// Projection path: rebuild every frame's warp map at the *grid* scale (a
    /// few hundred px on the long side — a rounding error next to the seam
    /// pass's 1600 px maps) and mark a cell covered when that frame's map
    /// yields an in-bounds source coordinate there.
    ///
    /// `minX`/`minY` are the canvas origin in warper coords at `composeScale`;
    /// the maps come back in warper coords at `composeScale · grid.scale`, so a
    /// map cell index maps to a grid cell by a pure translation.
    static func projectionMask(cameras: [CVBackend.CVCamera], sizes: [(w: Int, h: Int)],
                               projection: pano_projection_t, composeScale: Double,
                               minX: Int, minY: Int, canvasW: Int, canvasH: Int) -> Mask? {
        let g = grid(canvasW: canvasW, canvasH: canvasH)
        guard let maps = try? CVBackend.buildWarpMaps(cameras: cameras, sizes: sizes,
                                                      projection: projection,
                                                      scale: composeScale * g.scale) else { return nil }
        var bits = [Bool](repeating: false, count: g.cellsX * g.cellsY)
        let gx0 = Int((Double(minX) * g.scale).rounded())
        let gy0 = Int((Double(minY) * g.scale).rounded())
        var anyValid = false
        for (k, m) in maps.enumerated() where m.valid && k < sizes.count {
            anyValid = true
            let maxX = Float(sizes[k].w - 1), maxY = Float(sizes[k].h - 1)
            for j in 0..<m.mapH {
                let v = m.cornerY + j - gy0
                guard v >= 0, v < g.cellsY else { continue }
                let mrow = j * m.mapW, brow = v * g.cellsX
                for i in 0..<m.mapW {
                    let u = m.cornerX + i - gx0
                    guard u >= 0, u < g.cellsX, !bits[brow + u] else { continue }
                    let sx = m.xmap[mrow + i], sy = m.ymap[mrow + i]
                    if sx >= 0, sy >= 0, sx <= maxX, sy <= maxY { bits[brow + u] = true }
                }
            }
        }
        return anyValid ? Mask(bits: bits, cellsX: g.cellsX, cellsY: g.cellsY, scale: g.scale) : nil
    }

    /// The canvas rect to keep, in canvas pixels, or `nil` for "leave it alone".
    ///
    /// - Parameter lockWidth: the canvas spans (nearly) a whole equirectangular
    ///   circumference, so narrowing it would break the horizontal wrap. A
    ///   full-width band is tried FIRST in that case — but only tried. A canvas
    ///   with no completely-covered row is not a closed sphere in the first
    ///   place (it is a wrap-around band with holes in it), and refusing to
    ///   crop it would leave the user's "Auto-crop edges" doing nothing on
    ///   exactly the captures with the most empty canvas. The free rectangle is
    ///   the fallback, and it stays honest because `composeProjection` folds the
    ///   crop into the canvas ORIGIN, so the GPano CroppedArea fields describe
    ///   the narrower band correctly.
    static func rect(from mask: Mask, canvasW: Int, canvasH: Int,
                     lockWidth: Bool = false) -> (x: Int, y: Int, w: Int, h: Int)? {
        guard canvasW > 0, canvasH > 0 else { return nil }
        var candidates: [(cells: (x: Int, y: Int, w: Int, h: Int), locked: Bool)] = []
        if lockWidth, let band = fullWidthBand(mask: mask.bits, width: mask.cellsX, height: mask.cellsY) {
            candidates.append((band, true))
        }
        if let free = largestRect(mask: mask.bits, width: mask.cellsX, height: mask.cellsY) {
            candidates.append((free, false))
        }
        for c in candidates {
            if let r = apply(cells: c.cells, mask: mask, canvasW: canvasW, canvasH: canvasH,
                             locked: c.locked) { return r }
        }
        return nil
    }

    /// Grid-cell rect → canvas-pixel rect, grown outward, subject to the trust gates.
    private static func apply(cells: (x: Int, y: Int, w: Int, h: Int), mask: Mask,
                              canvasW: Int, canvasH: Int,
                              locked: Bool) -> (x: Int, y: Int, w: Int, h: Int)? {
        let inv = 1 / mask.scale
        let margin = Double(marginCells) * inv
        var x0 = Int((Double(cells.x) * inv - margin).rounded(.down))
        var y0 = Int((Double(cells.y) * inv - margin).rounded(.down))
        var x1 = Int((Double(cells.x + cells.w) * inv + margin).rounded(.up))
        var y1 = Int((Double(cells.y + cells.h) * inv + margin).rounded(.up))
        x0 = max(0, min(canvasW - 1, x0)); y0 = max(0, min(canvasH - 1, y0))
        y0 -= y0 % originAlign; x0 -= x0 % originAlign      // keep the blend grid (see `originAlign`)
        x1 = max(x0 + 1, min(canvasW, x1)); y1 = max(y0 + 1, min(canvasH, y1))
        if locked { x0 = 0; x1 = canvasW }
        let w = x1 - x0, h = y1 - y0

        // Trust gates.
        let kept = Double(w) * Double(h) / (Double(canvasW) * Double(canvasH))
        guard kept >= minKeptArea else { return nil }
        if Double(w) >= noopFraction * Double(canvasW),
           Double(h) >= noopFraction * Double(canvasH) { return nil }
        return (x0, y0, w, h)
    }

    /// Largest all-`true` rectangle in a row-major boolean mask, by the
    /// maximal-rectangle-in-histogram method — O(width × height).
    ///
    /// This is a deliberate duplicate of `PanoCore.InscribedRect.largest`,
    /// which the edit screen uses. It cannot be shared today: `InscribedRect`
    /// lives in `PanoCore`, and `PanoCore` *depends on* `PanoStitch`, so
    /// importing it here would be a dependency cycle. `AutoCropTests` pins the
    /// two implementations to agree cell-for-cell on random masks, and moving
    /// `InscribedRect` down into `PanoTypes` (or `PanoQuality`) would let this
    /// copy be deleted — see the handover note.
    static func largestRect(mask: [Bool], width: Int, height: Int)
        -> (x: Int, y: Int, w: Int, h: Int)? {
        guard width > 0, height > 0, mask.count == width * height else { return nil }
        var heights = [Int](repeating: 0, count: width)
        var best = (area: 0, x: 0, y: 0, w: 0, h: 0)
        for row in 0..<height {
            let base = row * width
            for x in 0..<width { heights[x] = mask[base + x] ? heights[x] + 1 : 0 }
            var stack: [Int] = []
            var i = 0
            while i <= width {
                let cur = i < width ? heights[i] : 0
                if stack.isEmpty || cur >= heights[stack[stack.count - 1]] {
                    stack.append(i); i += 1
                } else {
                    let top = stack.removeLast()
                    let h = heights[top]
                    let left = stack.isEmpty ? 0 : stack[stack.count - 1] + 1
                    let area = h * (i - left)
                    if area > best.area { best = (area, left, row - h + 1, i - left, h) }
                }
            }
        }
        return best.area > 0 ? (best.x, best.y, best.w, best.h) : nil
    }

    /// Longest run of rows in which EVERY cell is covered — the width-locked
    /// twin of `largestRect`, for a canvas whose horizontal extent must not
    /// change (a full 360 sphere).
    static func fullWidthBand(mask: [Bool], width: Int, height: Int)
        -> (x: Int, y: Int, w: Int, h: Int)? {
        guard width > 0, height > 0, mask.count == width * height else { return nil }
        var bestY = 0, bestH = 0, runStart = 0, run = 0
        for row in 0..<height {
            let base = row * width
            var full = true
            for x in 0..<width where !mask[base + x] { full = false; break }
            if full {
                if run == 0 { runStart = row }
                run += 1
                if run > bestH { bestH = run; bestY = runStart }
            } else {
                run = 0
            }
        }
        return bestH > 0 ? (0, bestY, width, bestH) : nil
    }
}

/// Computes the output canvas that bounds every registered frame, plus the
/// per-image warp parameters the Metal blender needs. Pure math → unit-testable.
enum CanvasGeometry {

    struct Plan {
        var canvasWidth: Int
        var canvasHeight: Int
        var originX: Int          // canvas (0,0) in reference coords
        var originY: Int
        var params: [WarpHomographyParams]   // aligned to the input frames
    }

    /// - Parameters:
    ///   - homographies: frame i → reference coords (frame 0 identity).
    ///   - sizes: pixel size of each frame.
    ///   - maxCanvasPixels: area cap; the whole layout is uniformly downscaled
    ///     to fit (keeps MVP memory bounded — true gigapixel tiling is Step 3).
    ///   - featherMargin: edge feather width in px.
    static func plan(homographies: [simd_float3x3],
                     sizes: [(w: Int, h: Int)],
                     maxCanvasPixels: Int = 64_000_000,
                     featherMargin: Float = 48) -> Plan {
        precondition(homographies.count == sizes.count && !sizes.isEmpty)

        func corners(_ H: simd_float3x3, _ w: Int, _ h: Int) -> [SIMD2<Float>] {
            let pts: [SIMD3<Float>] = [
                SIMD3(0, 0, 1), SIMD3(Float(w), 0, 1),
                SIMD3(Float(w), Float(h), 1), SIMD3(0, Float(h), 1),
            ]
            return pts.map { p in
                let r = H * p
                return SIMD2(r.x / r.z, r.y / r.z)
            }
        }

        func bounds(_ Hs: [simd_float3x3]) -> (minX: Float, minY: Float, maxX: Float, maxY: Float) {
            var minX = Float.greatestFiniteMagnitude, minY = Float.greatestFiniteMagnitude
            var maxX = -Float.greatestFiniteMagnitude, maxY = -Float.greatestFiniteMagnitude
            for (i, H) in Hs.enumerated() {
                for c in corners(H, sizes[i].w, sizes[i].h) {
                    minX = min(minX, c.x); minY = min(minY, c.y)
                    maxX = max(maxX, c.x); maxY = max(maxY, c.y)
                }
            }
            return (minX, minY, maxX, maxY)
        }

        var Hs = homographies
        var b = bounds(Hs)
        var width = b.maxX - b.minX
        var height = b.maxY - b.minY

        // Uniformly shrink the reference space if the canvas would be too large.
        let area = Double(width) * Double(height)
        if area > Double(maxCanvasPixels) {
            let scale = Float((Double(maxCanvasPixels) / area).squareRoot())
            let S = simd_float3x3(SIMD3(scale, 0, 0), SIMD3(0, scale, 0), SIMD3(0, 0, 1))
            Hs = Hs.map { S * $0 }
            b = bounds(Hs)
            width = b.maxX - b.minX
            height = b.maxY - b.minY
        }

        let originX = Int(floor(b.minX))
        let originY = Int(floor(b.minY))
        let canvasW = max(1, Int(ceil(b.maxX)) - originX)
        let canvasH = max(1, Int(ceil(b.maxY)) - originY)

        let params = Hs.enumerated().map { (i, H) -> WarpHomographyParams in
            WarpHomographyParams(
                hInv: H.inverse,
                canvasOrigin: SIMD2(Int32(originX), Int32(originY)),
                srcW: Int32(sizes[i].w),
                srcH: Int32(sizes[i].h),
                featherMargin: featherMargin)
        }

        return Plan(canvasWidth: canvasW, canvasHeight: canvasH,
                    originX: originX, originY: originY, params: params)
    }
}
