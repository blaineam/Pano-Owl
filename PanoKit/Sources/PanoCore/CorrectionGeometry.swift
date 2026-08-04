import Foundation
import CoreGraphics
import simd

/// The whole `PanoCorrection` chain collapsed into **one closed-form inverse map**
/// from an output pixel to the source pixel it reads.
///
/// ## Why this exists
///
/// Applied stage by stage (`rotate` → `reorient` → `bend` → Core Image
/// straighten/perspective → crop) every stage realises a full canvas, and the peak
/// is the sum: measured at **16.3 B/px**, i.e. 3788 MB on a 232 MP panorama, on a
/// device with ~2 GB free. That is the Apply crash, and the reason edits were
/// silently downscaled to fit.
///
/// But every stage is invertible in closed form, so the chain composes. Given an
/// output pixel you can compute its source coordinate directly, which means an
/// output band can be rendered from a *mapped* source without either the whole
/// output or the whole input being resident. Peak becomes O(band).
///
/// ## The composition (output → source)
///
/// Coordinates below are **continuous top-down**: x grows right, y grows *down*,
/// and the centre of pixel (col, row) is at (col + 0.5, row + 0.5). Core Image is
/// y-*up*, so the two CI stages are handled in CI coordinates and converted at the
/// boundary — `y_ci = H − y_td`.
///
/// 1. **crop** — a translation. `PanoCorrection.apply` crops to
///    `(minX + w·cropLeft, minY + h·cropBottom, w − l − r, h − t − b)` in CI space
///    and re-origins, so the inverse is "add the crop rect's origin back".
/// 2. **`CIPerspectiveTransform`** — the DLT homography carrying the *input
///    extent's* corners (minX,maxY), (maxX,maxY), (maxX,minY), (minX,minY) onto the
///    four requested points. Output extent is the **integral bounding box** of that
///    quad. Inverse is the inverse homography. (Measured against Core Image: max
///    0.006 px over 1050 interior samples — the residual is the probe's own
///    quantisation, so the model is exact.)
/// 3. **`CIStraightenFilter`** — rotation by `+angle` (counter-clockwise in CI's
///    y-up space) about the extent centre, followed by a uniform scale
///    `s = max((W·|cos| + H·|sin|)/W, (H·|cos| + W·|sin|)/H)` that makes the rotated
///    rectangle cover the original one. **The extent is unchanged** — this filter
///    crops back to the input extent rather than growing it, which is why it never
///    leaves transparent corners. Inverse: `src = C + R(−θ)·(p − C)/s`. (Measured:
///    the fitted `1/s` matched the formula to 6 decimal places at four angles, and
///    the fitted rotation matched `−angle` to 6 decimal places.)
/// 4. **`bend`** — `output(x, r) = input(x, r + d(x))` in top-down rows, with
///    `d = bendDisplacement`. Inverse is trivial; note the composed map evaluates
///    `d` per *pixel* where the staged implementation quantised it into ≤256
///    vertical strips, so this is the strictly more accurate of the two.
/// 5. **`reorient`** — already an inverse map by construction: output (x,y) →
///    lon/lat → `Rᵀ` → lon/lat → source (u,v). Longitude wraps, latitude clamps.
/// 6. **`rotate`** — exact 90° steps, an index permutation.
///
/// ## What it is NOT
///
/// This is deliberately *not* bit-compatible with running the stages one after
/// another: the staged chain resamples four times and this resamples once, so the
/// composed result is sharper. `CorrectionRenderer` renders previews and the final
/// image through this same map, so what is previewed is what is applied.
public struct CorrectionGeometry: Sendable {

    // MARK: Sizes

    public let sourceWidth: Int
    public let sourceHeight: Int

    /// Size after `rotationQuarters` — the space `reorient` and `bend` work in.
    public let rotatedWidth: Int
    public let rotatedHeight: Int

    /// Size of the finished, cropped canvas.
    public let outputWidth: Int
    public let outputHeight: Int

    /// True when longitude wrapping applies (the equirect reorient is active). The
    /// flat stages have hard edges; only the sphere is periodic.
    public let wrapsHorizontally: Bool

    // MARK: Stage parameters (all precomputed — the per-pixel path does no branching
    // it can avoid and no allocation at all)

    private let quarters: Int
    private let cropOriginX: Double
    private let cropOriginY: Double

    private let straightenActive: Bool
    private let cosT: Double, sinT: Double, invScale: Double
    private let centreX: Double, centreY: Double

    private let perspectiveActive: Bool
    private let hInv: simd_double3x3

    private let reorientActive: Bool
    private let rt: simd_double3x3

    private let bendActive: Bool
    private let bendAmplitude: Double
    private let bendCentre: Double

    /// True when the Core Image half of the chain narrows the valid region, i.e.
    /// output pixels can legitimately fall outside the incoming extent.
    private let clipsToRotatedExtent: Bool

    // MARK: - Construction

    public init(_ correction: PanoCorrection, sourceWidth: Int, sourceHeight: Int) {
        self.sourceWidth = max(1, sourceWidth)
        self.sourceHeight = max(1, sourceHeight)

        let q = ((correction.rotationQuarters % 4) + 4) % 4
        quarters = q
        let rw = q % 2 == 0 ? self.sourceWidth : self.sourceHeight
        let rh = q % 2 == 0 ? self.sourceHeight : self.sourceWidth
        rotatedWidth = rw
        rotatedHeight = rh

        // --- reorient -------------------------------------------------------
        reorientActive = correction.reorientYaw != 0 || correction.reorientPitch != 0
            || correction.reorientRoll != 0
        rt = EquirectReorient.rotation(yawDeg: correction.reorientYaw,
                                       pitchDeg: correction.reorientPitch,
                                       rollDeg: correction.reorientRoll).transpose
        wrapsHorizontally = reorientActive

        // --- bend -----------------------------------------------------------
        bendActive = correction.horizonBend != 0
        bendAmplitude = Double(correction.horizonBend)
        bendCentre = Double(correction.horizonBendCenter)

        // --- straighten (CI, y-up) -----------------------------------------
        let w3 = Double(rw), h3 = Double(rh)
        let theta = Double(correction.straightenRadians)
        straightenActive = theta != 0
        cosT = cos(theta)
        sinT = sin(theta)
        centreX = w3 / 2
        centreY = h3 / 2
        invScale = 1 / Self.straightenCoverScale(width: w3, height: h3, angle: theta)

        // --- perspective (CI, y-up) ----------------------------------------
        // `applyGeometry` reads the corners off the extent *after* straighten, and
        // straighten leaves the extent alone, so they always come from (0,0,w3,h3).
        let offsets = correction.cornerOffsets.count == 4
            ? correction.cornerOffsets : [.zero, .zero, .zero, .zero]
        let hasPerspective = offsets.contains { $0 != .zero }
        var extent = CGRect(x: 0, y: 0, width: w3, height: h3)
        var forward = matrix_identity_double3x3
        if hasPerspective {
            func corner(_ base: CGPoint, _ off: CGPoint) -> SIMD2<Double> {
                SIMD2(Double(base.x) + Double(off.x) * w3, Double(base.y) + Double(off.y) * h3)
            }
            let tl = corner(CGPoint(x: 0, y: h3), offsets[0])
            let tr = corner(CGPoint(x: w3, y: h3), offsets[1])
            let br = corner(CGPoint(x: w3, y: 0), offsets[2])
            let bl = corner(CGPoint(x: 0, y: 0), offsets[3])
            forward = Self.homography(from: [SIMD2(0, h3), SIMD2(w3, h3), SIMD2(w3, 0), SIMD2(0, 0)],
                                      to: [tl, tr, br, bl]) ?? matrix_identity_double3x3
            // Core Image reports the INTEGRAL bounding box of the quad (verified
            // exactly against `CIPerspectiveTransform.extent`).
            let xs = [tl.x, tr.x, br.x, bl.x], ys = [tl.y, tr.y, br.y, bl.y]
            let minX = xs.min()!.rounded(.down), maxX = xs.max()!.rounded(.up)
            let minY = ys.min()!.rounded(.down), maxY = ys.max()!.rounded(.up)
            extent = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }
        perspectiveActive = hasPerspective
        hInv = hasPerspective ? forward.inverse : matrix_identity_double3x3

        // --- crop -----------------------------------------------------------
        let ew = Double(extent.width), eh = Double(extent.height)
        let l = ew * correction.cropLeft, r = ew * correction.cropRight
        let t = eh * correction.cropTop, b = eh * correction.cropBottom
        let rectW = max(1, ew - l - r), rectH = max(1, eh - t - b)
        cropOriginX = Double(extent.minX) + l
        cropOriginY = Double(extent.minY) + b
        outputWidth = max(1, Int(rectW.rounded()))
        outputHeight = max(1, Int(rectH.rounded()))

        clipsToRotatedExtent = correction.needsCoreImageStage
    }

    /// The uniform scale `CIStraightenFilter` applies so the rotated rectangle still
    /// covers the (unchanged) extent. Derived from the two edge-cover constraints and
    /// **verified against Core Image** — the least-squares fit of the filter's own
    /// inverse map reproduced `1/s` to six decimal places at ±0.05, ±0.2, ±0.26, ±0.35 rad.
    static func straightenCoverScale(width w: Double, height h: Double, angle: Double) -> Double {
        guard angle != 0, w > 0, h > 0 else { return 1 }
        let c = abs(cos(angle)), s = abs(sin(angle))
        return max((w * c + h * s) / w, (h * c + w * s) / h)
    }

    // MARK: - The map

    /// Where output pixel `(col, row)` reads from, in **stage-1 space** (the image
    /// after `rotate`, which is what `reorient`/`bend` operate in), as continuous
    /// top-down coordinates. `nil` means "no source pixel" — transparent.
    ///
    /// The result stops at stage 1 rather than going all the way to the source
    /// because `rotate` is an exact index permutation: it is cheaper and *exactly*
    /// equivalent for the sampler to take its four bilinear taps in stage-1 index
    /// space and permute each tap, which also keeps longitude wrapping meaningful
    /// (the sphere is periodic in stage-1 columns, not in source columns).
    @inline(__always)
    public func stage1Point(col: Int, row: Int) -> SIMD2<Double>? {
        stage1Point(x: Double(col) + 0.5, y: Double(row) + 0.5)
    }

    @inline(__always)
    public func stage1Point(x outX: Double, y outY: Double) -> SIMD2<Double>? {
        // 1. crop: back into the geometry stage's CI coordinates (y-up).
        var px = cropOriginX + outX
        var py = cropOriginY + (Double(outputHeight) - outY)

        // 2. perspective: inverse homography.
        if perspectiveActive {
            let p = hInv * SIMD3(px, py, 1)
            guard p.z != 0, p.z.isFinite else { return nil }
            px = p.x / p.z
            py = p.y / p.z
            guard px.isFinite, py.isFinite else { return nil }
        }

        // 3. straighten: rotate back by −θ about the centre and undo the cover scale.
        if straightenActive {
            let dx = px - centreX, dy = py - centreY
            px = centreX + (cosT * dx + sinT * dy) * invScale
            py = centreY + (-sinT * dx + cosT * dy) * invScale
        }

        // Into top-down coordinates for the CoreGraphics half of the chain.
        let w3 = Double(rotatedWidth), h3 = Double(rotatedHeight)
        let x3 = px
        var y3 = h3 - py
        if clipsToRotatedExtent {
            guard x3 >= 0, x3 <= w3, y3 >= 0, y3 <= h3 else { return nil }
        }

        // 4. bend: output row r shows input row r + d(x).
        if bendActive {
            let dist = min(1.0, abs(x3 / w3 - bendCentre) / 0.5)
            let hump = 0.5 * (1 + cos(.pi * dist))
            y3 += bendAmplitude * h3 * hump
            guard y3 >= 0, y3 <= h3 else { return nil }
        }

        // 5. reorient: destination direction → Rᵀ → source direction.
        guard reorientActive else { return SIMD2(x3, y3) }
        let lon = x3 / w3 * 2 * .pi - .pi
        let lat = .pi / 2 - y3 / h3 * .pi
        let cosLat = cos(lat), sinLat = sin(lat)
        let dir = SIMD3(cosLat * sin(lon), sinLat, cosLat * cos(lon))
        let sdir = rt * dir
        let slon = atan2(sdir.x, sdir.z)
        let slat = asin(max(-1, min(1, sdir.y)))
        // `EquirectReorient` works in INDEX space (integer = pixel centre); +0.5 puts
        // the result back on this type's continuous convention. Latitude clamps to the
        // first/last row exactly as the sphere resample does; longitude is left to the
        // sampler, which wraps.
        let u = (slon + .pi) / (2 * .pi) * w3
        let v = max(0, min(h3 - 1, (.pi / 2 - slat) / .pi * h3 - 0.5)) + 0.5
        return SIMD2(u, v)
    }

    // MARK: - rotate⁻¹ (exact index permutation)

    /// Source pixel index for a stage-1 pixel index. `rotate` turns the image
    /// `quarters` × 90° **clockwise**, so this undoes that.
    @inline(__always)
    public func sourceIndex(stage1Col c: Int, stage1Row r: Int) -> (col: Int, row: Int) {
        switch quarters {
        case 1:  return (r, sourceHeight - 1 - c)
        case 2:  return (sourceWidth - 1 - c, sourceHeight - 1 - r)
        case 3:  return (sourceWidth - 1 - r, c)
        default: return (c, r)
        }
    }

    // MARK: - Homography

    /// Direct linear transform for the 4→4 point correspondence, normalised to
    /// `h₂₂ = 1`. Returns nil if the system is singular (a degenerate quad).
    static func homography(from s: [SIMD2<Double>], to d: [SIMD2<Double>]) -> simd_double3x3? {
        guard s.count == 4, d.count == 4 else { return nil }
        var m = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 8)
        for i in 0..<4 {
            let x = s[i].x, y = s[i].y, u = d[i].x, v = d[i].y
            m[2 * i] = [x, y, 1, 0, 0, 0, -u * x, -u * y, u]
            m[2 * i + 1] = [0, 0, 0, x, y, 1, -v * x, -v * y, v]
        }
        // Gauss-Jordan with partial pivoting.
        for i in 0..<8 {
            var piv = i
            for k in i..<8 where abs(m[k][i]) > abs(m[piv][i]) { piv = k }
            guard abs(m[piv][i]) > 1e-12 else { return nil }
            m.swapAt(i, piv)
            let d0 = m[i][i]
            for q in i...8 { m[i][q] /= d0 }
            for k in 0..<8 where k != i {
                let f = m[k][i]
                guard f != 0 else { continue }
                for q in i...8 { m[k][q] -= f * m[i][q] }
            }
        }
        let h = (0..<8).map { m[$0][8] }
        guard h.allSatisfy({ $0.isFinite }) else { return nil }
        return simd_double3x3(rows: [SIMD3(h[0], h[1], h[2]),
                                     SIMD3(h[3], h[4], h[5]),
                                     SIMD3(h[6], h[7], 1)])
    }
}
