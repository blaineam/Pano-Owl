import Foundation
import simd
import PanoTypes

/// CPU mirror of the Metal composite kernels (Shaders.metal) — same math,
/// same constants, same sampling conventions — so a stitch can run inside a
/// CPU-only `BGContinuedProcessingTask` (iOS reclaims background GPU work;
/// no iPhone is granted the background-GPU resource in iOS 26). Parity with
/// the GPU path is pinned by `CPUBackendTests`.
///
/// Working layout matches the GPU exactly:
///   - sources: RGBA8, premultiplied-last, top-left origin (the same bytes
///     `ImageIngest` uploads to the Metal texture)
///   - tile accumulators: RGBA float32, (sum(rgb·w), sum(w)) premultiplied
///   - samplers: texel centers at i+0.5, bilinear, clamp_to_edge
///
/// Every kernel parallelizes over output rows (`concurrentPerform`) — each
/// output pixel is written by exactly one iteration, so no synchronization.
enum CPUCompute {

    /// A decoded source frame — the CPU stand-in for the Metal source texture.
    struct Image {
        let pixels: [UInt8]   // rgba8, w*h*4, top-left origin
        let width: Int
        let height: Int
    }

    /// One RGBA float32 working tile (accumulator or resolved color).
    typealias Tile = [Float]

    static func makeTile(width: Int, height: Int) -> Tile {
        Tile(repeating: 0, count: width * height * 4)
    }

    // MARK: Colour transfer (composite in LINEAR light)

    /// sRGB → linear radiance. Mirrors `srgb_to_linear` in Shaders.metal.
    /// Every per-pixel operation downstream (exposure gain, band split, blend)
    /// is only correct on linear values — see the shader's header comment.
    @inline(__always)
    static func srgbToLinear(_ c: Float) -> Float {
        let x = min(max(c, 0), 1)
        return x <= 0.04045 ? x / 12.92 : powf((x + 0.055) / 1.055, 2.4)
    }

    /// Linear radiance → sRGB. Mirrors `linear_to_srgb` in Shaders.metal.
    @inline(__always)
    static func linearToSrgb(_ c: Float) -> Float {
        let x = max(c, 0)
        return x <= 0.0031308 ? x * 12.92 : 1.055 * powf(x, 1 / 2.4) - 0.055
    }

    @inline(__always)
    static func srgbToLinear(_ c: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(srgbToLinear(c.x), srgbToLinear(c.y), srgbToLinear(c.z))
    }

    /// Linear → sRGB → 16-bit, keyed by the **Float16 bit pattern**.
    ///
    /// Both backends land here: the Metal tile IS rgba16Float, and the CPU tile is
    /// rounded to Float16 first, so the two produce bit-identical output rows
    /// instead of drifting by a transcendental's last ulp. It also keeps the
    /// per-output-pixel cost at one table lookup rather than three `powf`s —
    /// on a gigapixel canvas that is the difference between seconds and minutes.
    /// (Half carries ~11 bits of mantissa at every magnitude, so the 16-bit
    /// output loses ≲ 0.02% at the very top of the range and nothing in shadows,
    /// where sRGB encoding is dense.)
    static let linearHalfToSrgb16: [UInt16] = {
        var lut = [UInt16](repeating: 0, count: 65536)
        for i in 0..<65536 {
            let f = Half.toFloat(UInt16(i))
            guard f.isFinite, f > 0 else { continue }
            lut[i] = UInt16(min(max(linearToSrgb(f), 0), 1) * 65535 + 0.5)
        }
        return lut
    }()

    // MARK: Sampling (Metal sampler conventions)

    /// Bilinear sample of an RGBA8 image at pixel coordinate (x, y) with texel
    /// centers at i+0.5 and clamp_to_edge — `sampler(coord::pixel,
    /// filter::linear, address::clamp_to_edge)`.
    @inline(__always)
    private static func sampleBilinear(_ px: UnsafePointer<UInt8>, _ w: Int, _ h: Int,
                                       _ x: Float, _ y: Float) -> SIMD4<Float> {
        let fx = x - 0.5, fy = y - 0.5
        let x0f = fx.rounded(.down), y0f = fy.rounded(.down)
        let tx = fx - x0f, ty = fy - y0f
        let x0 = min(max(Int(x0f), 0), w - 1), y0 = min(max(Int(y0f), 0), h - 1)
        let x1 = min(x0 + 1, w - 1), y1 = min(y0 + 1, h - 1)
        @inline(__always) func texel(_ xi: Int, _ yi: Int) -> SIMD4<Float> {
            let i = (yi * w + xi) * 4
            return SIMD4(Float(px[i]), Float(px[i + 1]), Float(px[i + 2]), Float(px[i + 3])) / 255
        }
        let top = texel(x0, y0) * (1 - tx) + texel(x1, y0) * tx
        let bot = texel(x0, y1) * (1 - tx) + texel(x1, y1) * tx
        return top * (1 - ty) + bot * ty
    }

    /// Bilinear sample of an RGBA float tile at pixel coordinate (same texel-
    /// center convention), clamp_to_edge.
    @inline(__always)
    private static func sampleTileBilinear(_ t: UnsafePointer<Float>, _ w: Int, _ h: Int,
                                           _ x: Float, _ y: Float) -> SIMD4<Float> {
        let fx = x - 0.5, fy = y - 0.5
        let x0f = fx.rounded(.down), y0f = fy.rounded(.down)
        let tx = fx - x0f, ty = fy - y0f
        let x0 = min(max(Int(x0f), 0), w - 1), y0 = min(max(Int(y0f), 0), h - 1)
        let x1 = min(x0 + 1, w - 1), y1 = min(y0 + 1, h - 1)
        @inline(__always) func texel(_ xi: Int, _ yi: Int) -> SIMD4<Float> {
            let i = (yi * w + xi) * 4
            return SIMD4(t[i], t[i + 1], t[i + 2], t[i + 3])
        }
        let top = texel(x0, y0) * (1 - tx) + texel(x1, y0) * tx
        let bot = texel(x0, y1) * (1 - tx) + texel(x1, y1) * tx
        return top * (1 - ty) + bot * ty
    }

    @inline(__always)
    private static func parallelRows(_ height: Int, _ body: @escaping (Int) -> Void) {
        if height >= 16 {
            // Every caller hands in a row kernel that writes only row `y` of its
            // destination through raw pointers — disjoint by construction, so running
            // them concurrently is sound. Making `body` @Sendable instead would push
            // the same unprovable claim onto each pointer capture at every call site.
            nonisolated(unsafe) let body = body
            DispatchQueue.concurrentPerform(iterations: height) { body($0) }
        } else {
            for y in 0..<height { body(y) }
        }
    }

    // MARK: warp_accumulate_homography

    /// Warp one source into the (tw×th) accumulator via an inverse homography,
    /// premultiplied by the edge-feather weight, and add.
    static func warpAccumulateHomography(src: Image, accum: inout Tile, tw: Int, th: Int,
                                         hInv: simd_float3x3, canvasOrigin: SIMD2<Int32>,
                                         srcW: Int, srcH: Int,
                                         feather: Float, weightExponent: Float) {
        src.pixels.withUnsafeBufferPointer { sp in
            accum.withUnsafeMutableBufferPointer { ap in
                let s = sp.baseAddress!, a = ap.baseAddress!
                let sw = src.width, sh = src.height
                parallelRows(th) { gy in
                    for gx in 0..<tw {
                        let ref = SIMD3(Float(gx) + Float(canvasOrigin.x),
                                        Float(gy) + Float(canvasOrigin.y), 1)
                        let p = hInv * ref
                        if p.z == 0 { continue }
                        let uv = SIMD2(p.x / p.z, p.y / p.z)
                        if uv.x < 0 || uv.y < 0 || uv.x > Float(srcW - 1) || uv.y > Float(srcH - 1) { continue }
                        let dEdge = min(min(uv.x, Float(srcW - 1) - uv.x),
                                        min(uv.y, Float(srcH - 1) - uv.y))
                        var w = min(max(dEdge / max(feather, 1), 0), 1)
                        w = pow(w, max(weightExponent, 1))
                        if w <= 0 { continue }
                        let s4 = sampleBilinear(s, sw, sh, uv.x, uv.y)
                        let c = srgbToLinear(SIMD3(s4.x, s4.y, s4.z))   // blend in linear light
                        let i = (gy * tw + gx) * 4
                        a[i] += c.x * w; a[i + 1] += c.y * w; a[i + 2] += c.z * w; a[i + 3] += w
                    }
                }
            }
        }
    }

    /// Bilinear sample of a byte mask at pixel coords (Metal sampler conventions:
    /// texel centers at i+0.5, clamp_to_edge) — the CPU twin of the seam sampler.
    @inline(__always)
    private static func sampleMaskBilinear(_ m: UnsafePointer<UInt8>, _ mw: Int, _ mh: Int,
                                           _ px: Float, _ py: Float) -> Float {
        let fx = px - 0.5, fy = py - 0.5
        let x0f = fx.rounded(.down), y0f = fy.rounded(.down)
        let tx = fx - x0f, ty = fy - y0f
        let x0 = min(max(Int(x0f), 0), mw - 1), y0 = min(max(Int(y0f), 0), mh - 1)
        let x1 = min(x0 + 1, mw - 1), y1 = min(y0 + 1, mh - 1)
        @inline(__always) func texel(_ xi: Int, _ yi: Int) -> Float { Float(m[yi * mw + xi]) / 255 }
        let top = texel(x0, y0) * (1 - tx) + texel(x1, y0) * tx
        let bot = texel(x0, y1) * (1 - tx) + texel(x1, y1) * tx
        return top * (1 - ty) + bot * ty
    }

    // MARK: warp_maps_accumulate

    /// Resample one source into the accumulator using OpenCV warp maps (per
    /// pano pixel: where to sample the source; <0 ⇒ no source). The map region
    /// is (regionW×regionH) placed at `tileOrigin` within the (accW×accH)
    /// accumulator — mirroring WarpMapParams.
    static func warpMapsAccumulate(src: Image, accum: inout Tile, accW: Int, accH: Int,
                                   xs: [Float], ys: [Float], regionW: Int, regionH: Int,
                                   tileOrigin: SIMD2<Int32>, srcW: Int, srcH: Int,
                                   feather: Float, weightExponent: Float) {
        src.pixels.withUnsafeBufferPointer { sp in
            accum.withUnsafeMutableBufferPointer { ap in
                xs.withUnsafeBufferPointer { xp in
                    ys.withUnsafeBufferPointer { yp in
                        let s = sp.baseAddress!, a = ap.baseAddress!
                        let mx = xp.baseAddress!, my = yp.baseAddress!
                        let sw = src.width, sh = src.height
                        parallelRows(regionH) { gy in
                            let cy = Int(tileOrigin.y) + gy
                            if cy < 0 || cy >= accH { return }
                            for gx in 0..<regionW {
                                let cx = Int(tileOrigin.x) + gx
                                if cx < 0 || cx >= accW { continue }
                                let m = gy * regionW + gx
                                let sx = mx[m], sy = my[m]
                                if sx < 0 || sy < 0 || sx > Float(srcW - 1) || sy > Float(srcH - 1) { continue }
                                let dEdge = min(min(sx, Float(srcW - 1) - sx),
                                                min(sy, Float(srcH - 1) - sy))
                                var w = min(max(dEdge / max(feather, 1), 0), 1)
                                w = pow(w, max(weightExponent, 1))
                                if w <= 0 { continue }
                                let s4 = sampleBilinear(s, sw, sh, sx, sy)
                                let c = srgbToLinear(SIMD3(s4.x, s4.y, s4.z))   // blend in linear light
                                let i = (cy * accW + cx) * 4
                                a[i] += c.x * w; a[i + 1] += c.y * w; a[i + 2] += c.z * w; a[i + 3] += w
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: normalize_accum

    /// Resolve a weighted accumulator to straight-alpha, with the same 0.01
    /// confidence floor that kills the feather-tail border ring.
    static func normalizeAccum(_ accum: inout Tile, width: Int, height: Int) {
        accum.withUnsafeMutableBufferPointer { ap in
            let a = ap.baseAddress!
            parallelRows(height) { y in
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    let w = a[i + 3]
                    if w > 0.01 {
                        a[i] /= w; a[i + 1] /= w; a[i + 2] /= w; a[i + 3] = 1
                    } else {
                        a[i] = 0; a[i + 1] = 0; a[i + 2] = 0; a[i + 3] = 0
                    }
                }
            }
        }
    }

    // MARK: warp_color_homography / warp_color_maps

    /// Warp a source into a straight (rgb, centralityWeight) color tile — the
    /// two-band path's per-source input. The weight is the centrality ramp
    /// (0 at frame edge → 1 at centre), NOT a saturating feather (see the
    /// Metal kernel's deghost tie-break comment).
    static func warpColorHomography(src: Image, dst: inout Tile, tw: Int, th: Int,
                                    hInv: simd_float3x3, canvasOrigin: SIMD2<Int32>,
                                    srcW: Int, srcH: Int) {
        src.pixels.withUnsafeBufferPointer { sp in
            dst.withUnsafeMutableBufferPointer { dp in
                let s = sp.baseAddress!, d = dp.baseAddress!
                let sw = src.width, sh = src.height
                let halfMin = max(0.5 * Float(min(srcW, srcH)), 1)
                parallelRows(th) { gy in
                    for gx in 0..<tw {
                        let i = (gy * tw + gx) * 4
                        let ref = SIMD3(Float(gx) + Float(canvasOrigin.x),
                                        Float(gy) + Float(canvasOrigin.y), 1)
                        let p = hInv * ref
                        let uv = SIMD2(p.x / p.z, p.y / p.z)
                        if p.z == 0 || uv.x < 0 || uv.y < 0
                            || uv.x > Float(srcW - 1) || uv.y > Float(srcH - 1) {
                            d[i] = 0; d[i + 1] = 0; d[i + 2] = 0; d[i + 3] = 0
                            continue
                        }
                        let dEdge = min(min(uv.x, Float(srcW - 1) - uv.x),
                                        min(uv.y, Float(srcH - 1) - uv.y))
                        let w = min(max(dEdge / halfMin, 0), 1)
                        let s4 = sampleBilinear(s, sw, sh, uv.x, uv.y)
                        let c = srgbToLinear(SIMD3(s4.x, s4.y, s4.z))   // blend in linear light
                        d[i] = c.x; d[i + 1] = c.y; d[i + 2] = c.z; d[i + 3] = w
                    }
                }
            }
        }
    }

    /// Map variant of `warpColorHomography` — xs/ys are sized tw×th (the
    /// compositor slices the source map to the padded tile before calling).
    static func warpColorMaps(src: Image, dst: inout Tile, tw: Int, th: Int,
                              xs: [Float], ys: [Float], srcW: Int, srcH: Int) {
        src.pixels.withUnsafeBufferPointer { sp in
            dst.withUnsafeMutableBufferPointer { dp in
                xs.withUnsafeBufferPointer { xp in
                    ys.withUnsafeBufferPointer { yp in
                        let s = sp.baseAddress!, d = dp.baseAddress!
                        let mx = xp.baseAddress!, my = yp.baseAddress!
                        let sw = src.width, sh = src.height
                        let halfMin = max(0.5 * Float(min(srcW, srcH)), 1)
                        parallelRows(th) { gy in
                            for gx in 0..<tw {
                                let i = (gy * tw + gx) * 4
                                let sx = mx[gy * tw + gx], sy = my[gy * tw + gx]
                                if sx < 0 || sy < 0 || sx > Float(srcW - 1) || sy > Float(srcH - 1) {
                                    d[i] = 0; d[i + 1] = 0; d[i + 2] = 0; d[i + 3] = 0
                                    continue
                                }
                                let dEdge = min(min(sx, Float(srcW - 1) - sx),
                                                min(sy, Float(srcH - 1) - sy))
                                let w = min(max(dEdge / halfMin, 0), 1)
                                let s4 = sampleBilinear(s, sw, sh, sx, sy)
                                let c = srgbToLinear(SIMD3(s4.x, s4.y, s4.z))   // blend in linear light
                                d[i] = c.x; d[i + 1] = c.y; d[i + 2] = c.z; d[i + 3] = w
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: downsample_box

    /// Box-downsample a color tile's rgb by `factor` → the low-frequency band.
    static func downsampleBox(src: Tile, sw: Int, sh: Int,
                              dst: inout Tile, dw: Int, dh: Int, factor: Int) {
        src.withUnsafeBufferPointer { sp in
            dst.withUnsafeMutableBufferPointer { dp in
                let s = sp.baseAddress!, d = dp.baseAddress!
                let f = max(factor, 1)
                parallelRows(dh) { gy in
                    for gx in 0..<dw {
                        var sum = SIMD3<Float>(); var n: Float = 0
                        for dy in 0..<f {
                            let sy = gy * f + dy
                            if sy >= sh { break }
                            for dx in 0..<f {
                                let sx = gx * f + dx
                                if sx >= sw { break }
                                let i = (sy * sw + sx) * 4
                                sum += SIMD3(s[i], s[i + 1], s[i + 2]); n += 1
                            }
                        }
                        let i = (gy * dw + gx) * 4
                        let v = n > 0 ? sum / n : SIMD3<Float>()
                        d[i] = v.x; d[i + 1] = v.y; d[i + 2] = v.z; d[i + 3] = 1
                    }
                }
            }
        }
    }

    // MARK: band_accumulate / band_accumulate_deghost

    /// Split a warped color tile into low/high bands and accumulate. The low
    /// band is the bilinear-upsampled `lowSmall` (normalized-coords sampler);
    /// high = color − low, accumulated with the sharpened weight.
    static func bandAccumulate(color: Tile, tw: Int, th: Int,
                               lowSmall: Tile, lw: Int, lh: Int,
                               lowAcc: inout Tile, highAcc: inout Tile, exponent: Float) {
        color.withUnsafeBufferPointer { cp in
            lowSmall.withUnsafeBufferPointer { lp in
                lowAcc.withUnsafeMutableBufferPointer { lap in
                    highAcc.withUnsafeMutableBufferPointer { hap in
                        let c = cp.baseAddress!, lo = lp.baseAddress!
                        let la = lap.baseAddress!, ha = hap.baseAddress!
                        parallelRows(th) { gy in
                            for gx in 0..<tw {
                                let i = (gy * tw + gx) * 4
                                let w = c[i + 3]
                                if w <= 0 { continue }
                                // normalized-coords sampler: uv·size in pixel space
                                let px = (Float(gx) + 0.5) / Float(tw) * Float(lw)
                                let py = (Float(gy) + 0.5) / Float(th) * Float(lh)
                                let low = sampleTileBilinear(lo, lw, lh, px, py)
                                let high = SIMD3(c[i], c[i + 1], c[i + 2]) - SIMD3(low.x, low.y, low.z)
                                let wHigh = pow(w, max(exponent, 1))
                                la[i] += low.x * w; la[i + 1] += low.y * w; la[i + 2] += low.z * w; la[i + 3] += w
                                ha[i] += high.x * wHigh; ha[i + 1] += high.y * wHigh; ha[i + 2] += high.z * wHigh; ha[i + 3] += wHigh
                            }
                        }
                    }
                }
            }
        }
    }

    /// Deghost accumulate: low band blends with the steep (pow 8) centrality
    /// weight; the high band is winner-take-all (`highBest` keeps the single
    /// strongest source's detail).
    static func bandAccumulateDeghost(color: Tile, tw: Int, th: Int,
                                      lowSmall: Tile, lw: Int, lh: Int,
                                      lowAcc: inout Tile, highBest: inout Tile, lowBest: inout Tile,
                                      seamMask: [UInt8]? = nil, seamW: Int = 0, seamH: Int = 0,
                                      seamOffset: SIMD2<Float> = .zero, seamRatio: Float = 0) {
        (seamMask ?? []).withUnsafeBufferPointer { smp in
        color.withUnsafeBufferPointer { cp in
            lowSmall.withUnsafeBufferPointer { lp in
                lowAcc.withUnsafeMutableBufferPointer { lap in
                    highBest.withUnsafeMutableBufferPointer { hbp in
                        lowBest.withUnsafeMutableBufferPointer { lbp in
                            let c = cp.baseAddress!, lo = lp.baseAddress!
                            let la = lap.baseAddress!, hb = hbp.baseAddress!, lb = lbp.baseAddress!
                            let sm = smp.baseAddress
                            let hasSeam = sm != nil && seamRatio > 0 && seamW > 0 && seamH > 0
                            parallelRows(th) { gy in
                                for gx in 0..<tw {
                                    let i = (gy * tw + gx) * 4
                                    let w = c[i + 3]
                                    if w <= 0 { continue }
                                    // Mirrors the Metal kernel: detail winner switches
                                    // crisply at the ownership crossing; the low band
                                    // cross-fades softly over the wide blurred gradient.
                                    var own: Float = 1
                                    if hasSeam {
                                        own = sampleMaskBilinear(sm!, seamW, seamH,
                                                                 Float(gx) * seamRatio + seamOffset.x,
                                                                 Float(gy) * seamRatio + seamOffset.y)
                                    }
                                    let px = (Float(gx) + 0.5) / Float(tw) * Float(lw)
                                    let py = (Float(gy) + 0.5) / Float(th) * Float(lh)
                                    let low = sampleTileBilinear(lo, lw, lh, px, py)
                                    let high = SIMD3(c[i], c[i + 1], c[i + 2]) - SIMD3(low.x, low.y, low.z)
                                    // UNfloored — mirrors the Metal kernel: flooring flattened
                                    // low-weight regions to even blends (double exposure);
                                    // the winner's own low band below covers the tiny tail.
                                    // own² — mirrors the Metal kernel's tight low-band fade.
                                    let wl = pow(w, 8) * max(own * own, 1e-3)
                                    let wSel = w * own
                                    la[i] += low.x * wl; la[i + 1] += low.y * wl; la[i + 2] += low.z * wl; la[i + 3] += wl
                                    if wSel > hb[i + 3] {
                                        hb[i] = high.x; hb[i + 1] = high.y; hb[i + 2] = high.z; hb[i + 3] = wSel
                                        lb[i] = low.x; lb[i + 1] = low.y; lb[i + 2] = low.z; lb[i + 3] = 1
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        }
    }

    // MARK: band_resolve / band_resolve_deghost

    static func bandResolve(lowAcc: Tile, highAcc: Tile, dst: inout Tile, width: Int, height: Int) {
        lowAcc.withUnsafeBufferPointer { lp in
            highAcc.withUnsafeBufferPointer { hp in
                dst.withUnsafeMutableBufferPointer { dp in
                    let lo = lp.baseAddress!, hi = hp.baseAddress!, d = dp.baseAddress!
                    parallelRows(height) { y in
                        for x in 0..<width {
                            let i = (y * width + x) * 4
                            let lw = lo[i + 3]
                            if lw > 0.01 {
                                let hw = hi[i + 3]
                                let hx: Float = hw > 0.01 ? hi[i] / hw : 0
                                let hy: Float = hw > 0.01 ? hi[i + 1] / hw : 0
                                let hz: Float = hw > 0.01 ? hi[i + 2] / hw : 0
                                d[i] = lo[i] / lw + hx; d[i + 1] = lo[i + 1] / lw + hy
                                d[i + 2] = lo[i + 2] / lw + hz; d[i + 3] = 1
                            } else {
                                d[i] = 0; d[i + 1] = 0; d[i + 2] = 0; d[i + 3] = 0
                            }
                        }
                    }
                }
            }
        }
    }

    static func bandResolveDeghost(lowAcc: Tile, highBest: Tile, lowBest: Tile,
                                   dst: inout Tile, width: Int, height: Int) {
        lowAcc.withUnsafeBufferPointer { lp in
            highBest.withUnsafeBufferPointer { hp in
                lowBest.withUnsafeBufferPointer { lbp in
                    dst.withUnsafeMutableBufferPointer { dp in
                        let lo = lp.baseAddress!, hi = hp.baseAddress!, lb = lbp.baseAddress!, d = dp.baseAddress!
                        parallelRows(height) { y in
                            for x in 0..<width {
                                let i = (y * width + x) * 4
                                // Mirrors band_resolve_deghost: gate on the winner's RAW
                                // coverage weight (never the collapsed low sum — that
                                // black-holed single-coverage areas below w ≈ 0.56), and
                                // use the same 6.5e-5 blend threshold as the GPU so both
                                // backends pick the identical branch per pixel.
                                if hi[i + 3] > 0.01 {
                                    if lo[i + 3] > 6.5e-5 {
                                        // Content-adaptive: blend vs winner-low by local
                                        // disagreement — mirrors band_resolve_deghost.
                                        let lw = lo[i + 3]
                                        let bx = lo[i] / lw, by = lo[i + 1] / lw, bz = lo[i + 2] / lw
                                        let dx = bx - lb[i], dy = by - lb[i + 1], dz = bz - lb[i + 2]
                                        let dis = (dx * dx + dy * dy + dz * dz).squareRoot()
                                        let u = min(max((dis - 0.02) / 0.08, 0), 1)
                                        let t = u * u * (3 - 2 * u)
                                        d[i] = bx + (lb[i] - bx) * t + hi[i]
                                        d[i + 1] = by + (lb[i + 1] - by) * t + hi[i + 1]
                                        d[i + 2] = bz + (lb[i + 2] - bz) * t + hi[i + 2]
                                    } else {
                                        d[i] = lb[i] + hi[i]; d[i + 1] = lb[i + 1] + hi[i + 1]
                                        d[i + 2] = lb[i + 2] + hi[i + 2]
                                    }
                                    d[i + 3] = 1
                                } else {
                                    d[i] = 0; d[i + 1] = 0; d[i + 2] = 0; d[i + 3] = 0
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: Laplacian pyramid (pyr_down / pyr_accumulate / pyr_collapse / pyr_finish)

    /// `pyr_down` — weight-aware 5×5 Burt gaussian + 2× decimate. Colour is
    /// averaged premultiplied by coverage and renormalized (so the blur never
    /// pulls black from uncovered neighbours across a warped frame border); the
    /// weight is the plain kernel average, i.e. the mask's Gaussian pyramid.
    static func pyrDown(src: Tile, sw: Int, sh: Int, dst: inout Tile, dw: Int, dh: Int) {
        let k: [Float] = [0.0625, 0.25, 0.375, 0.25, 0.0625]
        src.withUnsafeBufferPointer { sp in
            dst.withUnsafeMutableBufferPointer { dp in
                let s = sp.baseAddress!, d = dp.baseAddress!
                parallelRows(dh) { gy in
                    for gx in 0..<dw {
                        let cx = gx * 2, cy = gy * 2
                        var sum = SIMD3<Float>(); var wsum: Float = 0, ksum: Float = 0
                        for dy in -2...2 {
                            let y = cy + dy
                            if y < 0 || y >= sh { continue }
                            for dx in -2...2 {
                                let x = cx + dx
                                if x < 0 || x >= sw { continue }
                                let kk = k[dx + 2] * k[dy + 2]
                                let i = (y * sw + x) * 4
                                let a = s[i + 3]
                                sum += SIMD3(s[i], s[i + 1], s[i + 2]) * (kk * a)
                                wsum += kk * a; ksum += kk
                            }
                        }
                        let o = (gy * dw + gx) * 4
                        let v = wsum > 0 ? sum / wsum : SIMD3<Float>()
                        d[o] = v.x; d[o + 1] = v.y; d[o + 2] = v.z
                        d[o + 3] = ksum > 0 ? wsum / ksum : 0
                    }
                }
            }
        }
    }

    /// `pyr_accumulate` — accumulate one source at one level. `coarser` is the
    /// next level down (bilinearly upsampled and subtracted to form the
    /// Laplacian); at the base level it is unused.
    static func pyrAccumulate(cur: Tile, w: Int, h: Int,
                              coarser: Tile, cw: Int, ch: Int,
                              acc: inout Tile, isBase: Bool, hasCoarser: Bool,
                              beta: Float, scale: Float) {
        cur.withUnsafeBufferPointer { cp in
            coarser.withUnsafeBufferPointer { qp in
                acc.withUnsafeMutableBufferPointer { ap in
                    let c = cp.baseAddress!, a = ap.baseAddress!
                    let q = qp.baseAddress
                    parallelRows(h) { gy in
                        for gx in 0..<w {
                            let i = (gy * w + gx) * 4
                            let wt = c[i + 3]
                            if wt <= 0 { continue }
                            var v = SIMD3(c[i], c[i + 1], c[i + 2])
                            if hasCoarser, let q {
                                let up = sampleTileBilinear(q, cw, ch,
                                                            (Float(gx) + 0.5) * 0.5, (Float(gy) + 0.5) * 0.5)
                                v -= SIMD3(up.x, up.y, up.z)
                            }
                            let wp = isBase ? scale * wt
                                            : scale * wt * expf(-beta * (1 - wt))
                            a[i] += v.x * wp; a[i + 1] += v.y * wp
                            a[i + 2] += v.z * wp; a[i + 3] += wp
                        }
                    }
                }
            }
        }
    }

    /// `pyr_accumulate_deghost` — detail levels winner-take-all, base level a
    /// steep smooth blend plus the winner's own base kept for the resolve.
    static func pyrAccumulateDeghost(cur: Tile, w: Int, h: Int,
                                     coarser: Tile, cw: Int, ch: Int,
                                     best: inout Tile, baseAcc: inout Tile,
                                     isBase: Bool, hasCoarser: Bool, scale: Float,
                                     seamMask: [UInt8]?, seamW: Int, seamH: Int,
                                     seamOffset: SIMD2<Float>, seamRatio: Float) {
        (seamMask ?? []).withUnsafeBufferPointer { smp in
        cur.withUnsafeBufferPointer { cp in
            coarser.withUnsafeBufferPointer { qp in
                best.withUnsafeMutableBufferPointer { bp in
                    baseAcc.withUnsafeMutableBufferPointer { lp in
                        let c = cp.baseAddress!, b = bp.baseAddress!
                        let q = qp.baseAddress, lo = lp.baseAddress
                        let sm = smp.baseAddress
                        let hasSeam = sm != nil && seamRatio > 0 && seamW > 0 && seamH > 0
                        parallelRows(h) { gy in
                            for gx in 0..<w {
                                let i = (gy * w + gx) * 4
                                let wt = c[i + 3]
                                if wt <= 0 { continue }
                                var own: Float = 1
                                if hasSeam {
                                    own = sampleMaskBilinear(sm!, seamW, seamH,
                                                             Float(gx) * seamRatio + seamOffset.x,
                                                             Float(gy) * seamRatio + seamOffset.y)
                                }
                                var v = SIMD3(c[i], c[i + 1], c[i + 2])
                                if hasCoarser, let q {
                                    let up = sampleTileBilinear(q, cw, ch,
                                                                (Float(gx) + 0.5) * 0.5, (Float(gy) + 0.5) * 0.5)
                                    v -= SIMD3(up.x, up.y, up.z)
                                }
                                if isBase, let lo {
                                    let wl = scale * powf(wt, 8) * max(own * own, 1e-3)
                                    lo[i] += v.x * wl; lo[i + 1] += v.y * wl
                                    lo[i + 2] += v.z * wl; lo[i + 3] += wl
                                }
                                let wSel = wt * own
                                if wSel > b[i + 3] {
                                    b[i] = v.x; b[i + 1] = v.y; b[i + 2] = v.z; b[i + 3] = wSel
                                }
                            }
                        }
                    }
                }
            }
        }
        }
    }

    /// `pyr_resolve_base_deghost` — mix the blended base against the winner's own
    /// base by how much the frames disagree (measured on sRGB-encoded values, so
    /// the tuned thresholds keep their perceptual meaning in linear light).
    static func pyrResolveBaseDeghost(baseAcc: Tile, best: inout Tile,
                                      width: Int, height: Int, gate: Float) {
        baseAcc.withUnsafeBufferPointer { lp in
            best.withUnsafeMutableBufferPointer { bp in
                let lo = lp.baseAddress!, b = bp.baseAddress!
                parallelRows(height) { y in
                    for x in 0..<width {
                        let i = (y * width + x) * 4
                        let win = SIMD3(b[i], b[i + 1], b[i + 2])
                        var low = win
                        if lo[i + 3] > gate {
                            let lw = lo[i + 3]
                            let blended = SIMD3(lo[i], lo[i + 1], lo[i + 2]) / lw
                            let ds = SIMD3(linearToSrgb(blended.x), linearToSrgb(blended.y), linearToSrgb(blended.z))
                                   - SIMD3(linearToSrgb(win.x), linearToSrgb(win.y), linearToSrgb(win.z))
                            let u = min(max((ds.x * ds.x + ds.y * ds.y + ds.z * ds.z).squareRoot() - 0.02, 0) / 0.08, 1)
                            let t = u * u * (3 - 2 * u)
                            low = blended + (win - blended) * t
                        }
                        b[i] = low.x; b[i + 1] = low.y; b[i + 2] = low.z
                    }
                }
            }
        }
    }

    /// `pyr_collapse` — normalize this level's blend and add the already-collapsed
    /// coarser level, upsampled with the SAME operator the Laplacian was built
    /// with (perfect reconstruction wherever one source covers a pixel).
    static func pyrCollapse(acc: inout Tile, width: Int, height: Int,
                            coarser: Tile, cw: Int, ch: Int,
                            normalize: Bool, hasCoarser: Bool) {
        coarser.withUnsafeBufferPointer { qp in
            acc.withUnsafeMutableBufferPointer { ap in
                let a = ap.baseAddress!, q = qp.baseAddress
                parallelRows(height) { y in
                    for x in 0..<width {
                        let i = (y * width + x) * 4
                        var v = SIMD3(a[i], a[i + 1], a[i + 2])
                        if normalize { v = a[i + 3] > 0 ? v / a[i + 3] : SIMD3<Float>() }
                        if hasCoarser, let q {
                            let up = sampleTileBilinear(q, cw, ch,
                                                        (Float(x) + 0.5) * 0.5, (Float(y) + 0.5) * 0.5)
                            v += SIMD3(up.x, up.y, up.z)
                        }
                        a[i] = v.x; a[i + 1] = v.y; a[i + 2] = v.z
                    }
                }
            }
        }
    }

    /// `pyr_finish` — straight-alpha resolve with the coverage gate that trims the
    /// sub-1% feather tail (otherwise a 1-px ring prints outside the content edge).
    static func pyrFinish(_ tile: inout Tile, width: Int, height: Int, gate: Float) {
        tile.withUnsafeMutableBufferPointer { tp in
            let t = tp.baseAddress!
            parallelRows(height) { y in
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    if t[i + 3] > gate {
                        t[i + 3] = 1
                    } else {
                        t[i] = 0; t[i + 1] = 0; t[i + 2] = 0; t[i + 3] = 0
                    }
                }
            }
        }
    }

    // MARK: scale_rgb / scale_rgb_map (exposure compensation, in place)

    /// Multiply a source's RGB in place by a per-channel gain — `scale_rgb`.
    /// The gain is a RADIANCE ratio, so it multiplies the LINEARIZED value and
    /// the result is re-encoded to sRGB for the 8-bit store (mirrors the kernel).
    static func applyGain(_ image: inout Image, gain: SIMD3<Float>) {
        guard gain != SIMD3<Float>(1, 1, 1) else { return }
        var px = image.pixels
        let w = image.width, h = image.height
        px.withUnsafeMutableBufferPointer { bp in
            let p = bp.baseAddress!
            parallelRows(h) { y in
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    let lin = srgbToLinear(SIMD3(Float(p[i]), Float(p[i + 1]), Float(p[i + 2])) / 255) * gain
                    p[i] = UInt8((min(max(linearToSrgb(lin.x), 0), 1) * 255).rounded())
                    p[i + 1] = UInt8((min(max(linearToSrgb(lin.y), 0), 1) * 255).rounded())
                    p[i + 2] = UInt8((min(max(linearToSrgb(lin.z), 0), 1) * 255).rounded())
                }
            }
        }
        image = Image(pixels: px, width: w, height: h)
    }

    /// Spatially-varying gain from a grid×grid RGB map (bilinear, normalized
    /// coords) — `scale_rgb_map`.
    static func applyGainMap(_ image: inout Image, map: [Float], grid: Int) {
        guard map.count >= grid * grid * 3 else { return }
        // An all-ones map is the common "no compensation available" case — skip it
        // rather than round-trip every pixel through the transfer function.
        guard map.prefix(grid * grid * 3).contains(where: { $0 != 1 }) else { return }
        // Pack RGB → RGBA float tile so the shared sampler applies (alpha unused).
        var gainTile = makeTile(width: grid, height: grid)
        for c in 0..<(grid * grid) {
            gainTile[c * 4] = map[c * 3]
            gainTile[c * 4 + 1] = map[c * 3 + 1]
            gainTile[c * 4 + 2] = map[c * 3 + 2]
            gainTile[c * 4 + 3] = 1
        }
        var px = image.pixels
        let w = image.width, h = image.height
        gainTile.withUnsafeBufferPointer { gp in
            px.withUnsafeMutableBufferPointer { bp in
                let g = gp.baseAddress!, p = bp.baseAddress!
                parallelRows(h) { y in
                    for x in 0..<w {
                        let ux = (Float(x) + 0.5) / Float(w) * Float(grid)
                        let uy = (Float(y) + 0.5) / Float(h) * Float(grid)
                        let gain = sampleTileBilinear(g, grid, grid, ux, uy)
                        let i = (y * w + x) * 4
                        let lin = srgbToLinear(SIMD3(Float(p[i]), Float(p[i + 1]), Float(p[i + 2])) / 255)
                                * SIMD3(gain.x, gain.y, gain.z)
                        p[i] = UInt8((min(max(linearToSrgb(lin.x), 0), 1) * 255).rounded())
                        p[i + 1] = UInt8((min(max(linearToSrgb(lin.y), 0), 1) * 255).rounded())
                        p[i + 2] = UInt8((min(max(linearToSrgb(lin.z), 0), 1) * 255).rounded())
                    }
                }
            }
        }
        image = Image(pixels: px, width: w, height: h)
    }
}
