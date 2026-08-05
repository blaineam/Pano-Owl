import Foundation
import simd

/// Local mesh warping: per-frame displacement fields that correct the residual
/// misalignment a single global rotation per frame cannot fix (handheld parallax).
///
/// The inlier feature correspondences exported by registration are projected
/// through the FINAL cameras onto the canvas; the residual between a pair's two
/// projections is the local alignment error at that spot. Each frame takes HALF
/// the residual (symmetric — no drift), converted to source-pixel space through
/// the local projection Jacobian, then diffused over a coarse control grid with
/// Laplacian smoothing: rigid where there is no evidence, corrective where there
/// is. The result is baked into the warp maps at load time (src' = src + D(src)),
/// so the Metal and CPU compose paths — and their parity — are untouched.
enum MeshWarp {

    /// A frame's displacement field over its source pixels (full-resolution px).
    struct FrameMesh {
        let gw: Int, gh: Int              // grid nodes
        let cellW: Float, cellH: Float    // source px per cell
        var dx: [Float], dy: [Float]      // node displacements (source px)

        /// Bilinear sample at a source-pixel position (clamped to the grid).
        func sample(_ x: Float, _ y: Float) -> SIMD2<Float> {
            let fx = min(max(x / cellW, 0), Float(gw - 1) - 1e-4)
            let fy = min(max(y / cellH, 0), Float(gh - 1) - 1e-4)
            let x0 = Int(fx), y0 = Int(fy)
            let tx = fx - Float(x0), ty = fy - Float(y0)
            let x1 = min(x0 + 1, gw - 1), y1 = min(y0 + 1, gh - 1)
            @inline(__always) func node(_ xi: Int, _ yi: Int) -> SIMD2<Float> {
                SIMD2(dx[yi * gw + xi], dy[yi * gw + xi])
            }
            let top = node(x0, y0) * (1 - tx) + node(x1, y0) * tx
            let bot = node(x0, y1) * (1 - tx) + node(x1, y1) * tx
            return top * (1 - ty) + bot * ty
        }

        var isIdentity: Bool { !dx.contains { $0 != 0 } && !dy.contains { $0 != 0 } }

        /// Bake into a warp map in place (hot path — the map loader may rebuild a
        /// map on every LRU eviction, and footprint maps run to tens of millions
        /// of entries; unsafe buffers + hoisted locals keep this to a few ms/MP).
        func apply(xmap: inout [Float], ymap: inout [Float]) {
            let gw = self.gw, gh = self.gh
            let invCW = 1 / cellW, invCH = 1 / cellH
            let maxFX = Float(gw - 1) - 1e-4, maxFY = Float(gh - 1) - 1e-4
            dx.withUnsafeBufferPointer { dxb in
                dy.withUnsafeBufferPointer { dyb in
                    let dxp = dxb.baseAddress!, dyp = dyb.baseAddress!
                    xmap.withUnsafeMutableBufferPointer { xb in
                        ymap.withUnsafeMutableBufferPointer { yb in
                            let xp = xb.baseAddress!, yp = yb.baseAddress!
                            for k in 0..<xb.count {
                                let sx = xp[k], sy = yp[k]
                                if sx < 0 || sy < 0 { continue }
                                let fx = min(max(sx * invCW, 0), maxFX)
                                let fy = min(max(sy * invCH, 0), maxFY)
                                let x0 = Int(fx), y0 = Int(fy)
                                let tx = fx - Float(x0), ty = fy - Float(y0)
                                let x1 = min(x0 + 1, gw - 1), y1 = min(y0 + 1, gh - 1)
                                let i00 = y0 * gw + x0, i10 = y0 * gw + x1
                                let i01 = y1 * gw + x0, i11 = y1 * gw + x1
                                let w00 = (1 - tx) * (1 - ty), w10 = tx * (1 - ty)
                                let w01 = (1 - tx) * ty, w11 = tx * ty
                                xp[k] = sx + dxp[i00] * w00 + dxp[i10] * w10 + dxp[i01] * w01 + dxp[i11] * w11
                                yp[k] = sy + dyp[i00] * w00 + dyp[i10] * w10 + dyp[i01] * w01 + dyp[i11] * w11
                            }
                        }
                    }
                }
            }
        }
    }

    /// One alignment constraint: at source position `s`, displace by `d` (both
    /// full-resolution source px).
    struct Constraint {
        let s: SIMD2<Float>
        let d: SIMD2<Float>
    }

    /// Displacements larger than this (full-res source px) are treated as
    /// un-alignable (extreme close-range parallax or a bad correspondence) and
    /// rejected — the seam single-sources those regions instead. Sized to catch
    /// mid-range parallax on multi-hundred-MP canvases without letting one
    /// correspondence bend geometry visibly.
    static let maxDisplacement: Float = 96

    /// One frame's half of a correspondence's residual, expressed in that frame's
    /// SOURCE pixels — `nil` when the correspondence is un-alignable and the mesh
    /// therefore ignores it (non-finite projection, degenerate Jacobian, or a
    /// displacement past `maxDisplacement`).
    ///
    /// This is the mesh's admissibility test, factored out so that the quality
    /// residual reported to the user is measured over exactly the correspondences
    /// the warp was allowed to act on. Without that agreement the reported number
    /// mixes "the seam shears by N px" with "this match is wrong / this content is
    /// un-alignable and the seam finder single-sources it" — and a handful of the
    /// latter (spurious inliers between frames that barely overlap are routine)
    /// drags a p90 into the hundreds while every pixel on screen is fine.
    /// Gross misalignment is not thereby hidden: `PanoQuality.overlapAgreement` and
    /// `ghostEnergy` measure it densely, cannot be filtered by construction, and
    /// grade independently.
    @inline(__always)
    static func halfDisplacement(residual: SIMD2<Float>,
                                 Jx: SIMD2<Float>, Jy: SIMD2<Float>) -> SIMD2<Float>? {
        guard residual.x.isFinite, residual.y.isFinite else { return nil }
        let det = Jx.x * Jy.y - Jy.x * Jx.y
        guard abs(det) > 1e-9 else { return nil }
        let hv = residual * 0.5
        let d = SIMD2((Jy.y * hv.x - Jy.x * hv.y) / det,
                      (-Jx.y * hv.x + Jx.x * hv.y) / det)
        guard d.x.isFinite, d.y.isFinite, simd_length(d) <= Self.maxDisplacement else { return nil }
        return d
    }

    /// Adopt a dense flow field as a displacement mesh.
    ///
    /// `FrameMesh` is already a grid with bilinear sampling, so a dense field is just
    /// a very fine one (16 source px per cell instead of 192) — no new bake path is
    /// needed, and Metal/CPU compose parity is untouched.
    ///
    /// Two things must happen before the field is usable, and skipping either produces
    /// a WORSE result than no correction at all:
    ///
    ///  1. UNMEASURED CELLS MUST BE FILLED. Flow only exists where two frames overlap;
    ///     the rest of the field is zero. Baking that directly puts a hard step at the
    ///     overlap boundary — the correction would switch off mid-image, which is a
    ///     tear exactly where the sparse mesh used to stay smooth. So unmeasured cells
    ///     are diffused from measured neighbours (the same role the Laplacian plays for
    ///     the sparse grid: rigid where there is no evidence, continuous getting there).
    ///  2. THE MEASURED CELLS MUST BE SMOOTHED A LITTLE. Per-pixel flow is noisy on
    ///     low-texture content (sky, lawn), and unlike the sparse mesh there is no
    ///     least-squares averaging to suppress it. A short box pass costs nothing and
    ///     keeps the field from injecting its own high-frequency wobble.
    static func fromFlowField(fieldW: Int, fieldH: Int, divisor: Int,
                              dx: [Float], dy: [Float], weight: [Float]) -> FrameMesh? {
        let n = fieldW * fieldH
        guard n > 0, dx.count == n, dy.count == n, weight.count == n, divisor > 0 else { return nil }
        guard weight.contains(where: { $0 > 0 }) else { return nil }

        var vx = dx, vy = dy
        var known = weight.map { $0 > 0 }

        // Light smoothing of the measured cells (3x3 box over known neighbours only).
        var sx = vx, sy = vy
        for yi in 0..<fieldH {
            for xi in 0..<fieldW where known[yi * fieldW + xi] {
                var ax: Float = 0, ay: Float = 0, c: Float = 0
                for dyi in -1...1 {
                    for dxi in -1...1 {
                        let nx = xi + dxi, ny = yi + dyi
                        guard nx >= 0, nx < fieldW, ny >= 0, ny < fieldH else { continue }
                        let o = ny * fieldW + nx
                        if known[o] { ax += vx[o]; ay += vy[o]; c += 1 }
                    }
                }
                if c > 0 { sx[yi * fieldW + xi] = ax / c; sy[yi * fieldW + xi] = ay / c }
            }
        }
        vx = sx; vy = sy

        // Diffuse into the unmeasured cells. Bounded rather than run to convergence:
        // far from any overlap the right answer is "no correction", and a fully
        // converged fill would instead smear the nearest measurement across the whole
        // frame. Each pass reaches one cell further, so this carries the correction a
        // bounded distance past the overlap and then lets it fade.
        for _ in 0..<24 {
            var changed = false
            var nx2 = vx, ny2 = vy
            var nk = known
            for yi in 0..<fieldH {
                for xi in 0..<fieldW where !known[yi * fieldW + xi] {
                    var ax: Float = 0, ay: Float = 0, c: Float = 0
                    for (ddx, ddy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
                        let ax2 = xi + ddx, ay2 = yi + ddy
                        guard ax2 >= 0, ax2 < fieldW, ay2 >= 0, ay2 < fieldH else { continue }
                        let o = ay2 * fieldW + ax2
                        if known[o] { ax += vx[o]; ay += vy[o]; c += 1 }
                    }
                    if c > 0 {
                        let i = yi * fieldW + xi
                        // 0.85 per ring: the correction decays as it leaves the region
                        // that actually measured it, rather than being held at full
                        // strength over content no pair ever compared.
                        nx2[i] = 0.85 * ax / c; ny2[i] = 0.85 * ay / c
                        nk[i] = true; changed = true
                    }
                }
            }
            vx = nx2; vy = ny2; known = nk
            if !changed { break }
        }

        var mesh = FrameMesh(gw: fieldW, gh: fieldH,
                             cellW: Float(divisor), cellH: Float(divisor),
                             dx: vx, dy: vy)
        for i in 0..<n {   // same safety clamp the sparse solver applies
            let l = (mesh.dx[i] * mesh.dx[i] + mesh.dy[i] * mesh.dy[i]).squareRoot()
            if l > Self.maxDisplacement {
                let s = Self.maxDisplacement / l
                mesh.dx[i] *= s; mesh.dy[i] *= s
            }
        }
        return mesh.isIdentity ? nil : mesh
    }

    /// Build per-frame meshes from canvas-space residuals.
    ///
    /// - matches: correspondences in SUBSET indices at REGISTRATION scale
    /// - canvasOf: projections of every needed point through the final cameras
    ///   (computed by the caller via the bridge, exact map convention), keyed as
    ///   laid out by `projectionRequests` — for each match k: base i, +dx i,
    ///   +dy i, base j (4 points per match, finite-difference step `fdStep`).
    static func buildMeshes(frameCount: Int,
                            sizes: [(w: Int, h: Int)],
                            matches: [(i: Int, j: Int, si: SIMD2<Float>, sj: SIMD2<Float>)],
                            fScale: Float,
                            projected: [SIMD2<Float>],
                            fdStep: Float,
                            gridCell: Float = 192) -> [Int: FrameMesh] {
        guard matches.count * 4 == projected.count, fdStep > 0 else { return [:] }
        var constraints: [[Constraint]] = Array(repeating: [], count: frameCount)
        for (k, m) in matches.enumerated() {
            let ci  = projected[k * 4]         // frame i's point on canvas
            let cix = projected[k * 4 + 1]     // + fdStep in source x
            let ciy = projected[k * 4 + 2]     // + fdStep in source y
            let cj  = projected[k * 4 + 3]     // frame j's matching point
            let residual = cj - ci
            // Local Jacobian ∂canvas/∂src for frame i (columns from finite diffs).
            // Invert: d_src = J⁻¹ · (residual/2). Each frame moves halfway. The
            // Jacobian was measured in FULL-res source px, so dSrc already is too.
            guard let dSrc = Self.halfDisplacement(residual: residual,
                                                   Jx: (cix - ci) / fdStep,
                                                   Jy: (ciy - ci) / fdStep) else { continue }
            let siFull = m.si * fScale, sjFull = m.sj * fScale
            if m.i < frameCount { constraints[m.i].append(Constraint(s: siFull, d: dSrc)) }
            // Frame j takes the opposite half. Its Jacobian differs from i's, but
            // for the small residuals mesh warping targets the same-magnitude
            // source-space step is within tolerance (the solver smooths it).
            if m.j < frameCount { constraints[m.j].append(Constraint(s: sjFull, d: -dSrc)) }
        }

        var meshes: [Int: FrameMesh] = [:]
        for f in 0..<frameCount where constraints[f].count >= 8 {
            let w = Float(sizes[f].w), h = Float(sizes[f].h)
            let gw = max(4, Int((w / gridCell).rounded(.up)) + 1)
            let gh = max(4, Int((h / gridCell).rounded(.up)) + 1)
            var mesh = FrameMesh(gw: gw, gh: gh,
                                 cellW: w / Float(gw - 1), cellH: h / Float(gh - 1),
                                 dx: [Float](repeating: 0, count: gw * gh),
                                 dy: [Float](repeating: 0, count: gw * gh))
            solve(&mesh, constraints: constraints[f])
            if !mesh.isIdentity { meshes[f] = mesh }
        }
        return meshes
    }

    /// Gauss–Seidel relaxation: Laplacian smoothness + soft data terms splatted
    /// bilinearly onto the grid + a weak zero prior (unconstrained regions relax
    /// to rigid). 200 iterations on a ≤ 40×30 grid is sub-millisecond.
    private static func solve(_ mesh: inout FrameMesh, constraints: [Constraint]) {
        let gw = mesh.gw, gh = mesh.gh, n = gw * gh
        var tx = [Float](repeating: 0, count: n)   // Σ w·target per node
        var ty = [Float](repeating: 0, count: n)
        var tw = [Float](repeating: 0, count: n)   // Σ w per node
        for c in constraints {
            let fx = min(max(c.s.x / mesh.cellW, 0), Float(gw - 1) - 1e-4)
            let fy = min(max(c.s.y / mesh.cellH, 0), Float(gh - 1) - 1e-4)
            let x0 = Int(fx), y0 = Int(fy)
            let bx = fx - Float(x0), by = fy - Float(y0)
            let x1 = min(x0 + 1, gw - 1), y1 = min(y0 + 1, gh - 1)
            for (xi, yi, wgt) in [(x0, y0, (1 - bx) * (1 - by)), (x1, y0, bx * (1 - by)),
                                  (x0, y1, (1 - bx) * by), (x1, y1, bx * by)] where wgt > 0 {
                let idx = yi * gw + xi
                tx[idx] += wgt * c.d.x; ty[idx] += wgt * c.d.y; tw[idx] += wgt
            }
        }
        // Data term must DOMINATE the Laplacian at constrained nodes or the solved
        // field undershoots: at λ=2 a node with one constraint kept only ~1/3 of its
        // correction (measured post-mesh residuals ~half of pre — sheared seams).
        // λ=10 pins constrained nodes near their targets while the Laplacian still
        // interpolates unconstrained ones; the weak zero prior keeps bare regions rigid.
        let lambdaData: Float = 10.0, lambdaZero: Float = 0.05
        for _ in 0..<500 {
            for yi in 0..<gh {
                for xi in 0..<gw {
                    let i = yi * gw + xi
                    var sumX: Float = 0, sumY: Float = 0, deg: Float = 0
                    if xi > 0      { sumX += mesh.dx[i - 1];  sumY += mesh.dy[i - 1];  deg += 1 }
                    if xi < gw - 1 { sumX += mesh.dx[i + 1];  sumY += mesh.dy[i + 1];  deg += 1 }
                    if yi > 0      { sumX += mesh.dx[i - gw]; sumY += mesh.dy[i - gw]; deg += 1 }
                    if yi < gh - 1 { sumX += mesh.dx[i + gw]; sumY += mesh.dy[i + gw]; deg += 1 }
                    let denom = deg + lambdaData * tw[i] + lambdaZero
                    mesh.dx[i] = (sumX + lambdaData * tx[i]) / denom
                    mesh.dy[i] = (sumY + lambdaData * ty[i]) / denom
                }
            }
        }
        for i in 0..<n {   // final safety clamp
            let l = (mesh.dx[i] * mesh.dx[i] + mesh.dy[i] * mesh.dy[i]).squareRoot()
            if l > Self.maxDisplacement {
                let s = Self.maxDisplacement / l
                mesh.dx[i] *= s; mesh.dy[i] *= s
            }
        }
    }
}
