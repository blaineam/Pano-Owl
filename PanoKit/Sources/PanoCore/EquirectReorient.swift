import Foundation
import CoreGraphics
import simd

/// Re-orients an **equirectangular** (360×180) panorama by rotating the viewing
/// sphere — yaw (spin / set "north"), pitch (lift/drop the horizon), and roll
/// (level a tilted horizon). This is fundamentally different from the flat
/// straighten/perspective tools: it resamples the sphere so the seam, zenith, and
/// nadir move correctly and the panorama stays a valid 360. Pure CoreGraphics so it
/// runs the same on every platform and is unit-testable.
public enum EquirectReorient {

    /// Rotation that maps a *destination* viewing direction back to the *source*
    /// direction to sample. Order: yaw (about Y) → pitch (about X) → roll (about Z).
    public static func rotation(yawDeg: Double, pitchDeg: Double, rollDeg: Double) -> simd_double3x3 {
        let y = yawDeg * .pi / 180, p = pitchDeg * .pi / 180, r = rollDeg * .pi / 180
        func rotY(_ a: Double) -> simd_double3x3 {
            simd_double3x3(SIMD3(cos(a), 0, -sin(a)), SIMD3(0, 1, 0), SIMD3(sin(a), 0, cos(a)))
        }
        func rotX(_ a: Double) -> simd_double3x3 {
            simd_double3x3(SIMD3(1, 0, 0), SIMD3(0, cos(a), sin(a)), SIMD3(0, -sin(a), cos(a)))
        }
        func rotZ(_ a: Double) -> simd_double3x3 {
            simd_double3x3(SIMD3(cos(a), sin(a), 0), SIMD3(-sin(a), cos(a), 0), SIMD3(0, 0, 1))
        }
        return rotZ(r) * rotX(p) * rotY(y)
    }

    /// Peak bytes of scratch this needs per output pixel: one RGBA8 source buffer plus
    /// one RGBA8 destination buffer, both fully resident (the resample is a global
    /// rotation of the sphere, so any output row can read any source row). Callers
    /// sizing a canvas against a memory budget should use this rather than guessing.
    ///
    /// Note this is the cost of the *whole-canvas* reorient. The editor no longer pays
    /// it: `CorrectionGeometry` folds this rotation into the composed inverse map, and
    /// `CorrectionRenderer` evaluates it per output band straight out of a mapped
    /// source — "any output row can read any source row" stops mattering once the
    /// source's pages are file-backed rather than heap. This entry point remains the
    /// reference the composed version is pinned against.
    public static let scratchBytesPerPixel = 8

    /// Apply a reorientation, returning a new equirectangular image of the same size.
    /// Longitude wraps; latitude clamps. Bilinear sampling.
    public static func apply(_ cg: CGImage, yawDeg: Double, pitchDeg: Double, rollDeg: Double) -> CGImage? {
        guard yawDeg != 0 || pitchDeg != 0 || rollDeg != 0 else { return cg }
        let w = cg.width, h = cg.height
        guard w > 1, h > 1 else { return cg }
        let bytesPerRow = w * 4
        let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let space = CGColorSpaceCreateDeviceRGB()

        // Decode source into a known RGBA buffer (top-left origin: row 0 = top).
        //
        // A plain `draw` into a CGBitmapContext ALREADY lands row 0 = the image's top
        // scanline — the bitmap backing store is top-down even though CG's drawing
        // coordinate space is bottom-left. Adding the usual
        // `translateBy(0, h) + scaleBy(1, -1)` here (as this once did) therefore made
        // `src` bottom-up while the encode below still published row 0 as the top,
        // so every reorientation came out vertically MIRRORED — and pitch ran the
        // wrong way, because row 0 was being treated as the zenith when it held the
        // nadir. Decode and encode must agree; both are top-down. See
        // `reorientRoundTripsThroughOneDecoderWithoutFlipping`.
        //
        // Buffers are raw allocations rather than `[UInt8]` so their lifetimes are
        // explicit: `src` is freed the moment the resample finishes, and `dst` is handed
        // straight to the CGDataProvider. The old code wrapped `dst` in `Data(dst)`,
        // which COPIES — a third full-canvas allocation. Measured on a 20301×11436
        // (232 MP) stitch, that took the peak from 1926 MB to 2879 MB (8.3 → 12.4 B/px)
        // on a device whose stitch log shows ~2 GB of headroom: the Apply crash.
        // `ReorientMemoryTests` pins the ratio.
        let byteCount = bytesPerRow * h
        let src = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
        src.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
        var freedSrc = false
        defer { if !freedSrc { src.deallocate() } }
        guard let sctx = CGContext(data: src, width: w, height: h, bitsPerComponent: 8,
                                   bytesPerRow: bytesPerRow, space: space, bitmapInfo: bitmap) else { return cg }
        sctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        // We map each DEST direction back to SOURCE via the transpose (inverse) of R.
        let Rt = rotation(yawDeg: yawDeg, pitchDeg: pitchDeg, rollDeg: rollDeg).transpose
        // Not zero-filled: the loop below writes every byte of every pixel.
        let dst = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
        var handedOffDst = false
        defer { if !handedOffDst { dst.deallocate() } }

        // Precompute per-column longitude sin/cos (constant across rows).
        var sinLon = [Double](repeating: 0, count: w), cosLon = [Double](repeating: 0, count: w)
        for x in 0..<w { let lon = (Double(x) + 0.5) / Double(w) * 2 * .pi - .pi; sinLon[x] = sin(lon); cosLon[x] = cos(lon) }

        do {
            let s = src.assumingMemoryBound(to: UInt8.self)
            let d = dst.assumingMemoryBound(to: UInt8.self)
            for y in 0..<h {
                let lat = .pi / 2 - (Double(y) + 0.5) / Double(h) * .pi
                let cosLat = cos(lat), sinLat = sin(lat)
                for x in 0..<w {
                    let dir = SIMD3(cosLat * sinLon[x], sinLat, cosLat * cosLon[x])
                    let sdir = Rt * dir
                    let slon = atan2(sdir.x, sdir.z)
                    let slat = asin(max(-1, min(1, sdir.y)))
                    var u = (slon + .pi) / (2 * .pi) * Double(w) - 0.5
                    let v = max(0, min(Double(h) - 1, (.pi / 2 - slat) / .pi * Double(h) - 0.5))
                    u = u.truncatingRemainder(dividingBy: Double(w)); if u < 0 { u += Double(w) }
                    let x0 = Int(u), y0 = Int(v)
                    let x1 = (x0 + 1) % w, y1 = min(h - 1, y0 + 1)
                    let fx = u - Double(x0), fy = v - Double(y0)
                    let o = (y * w + x) * 4
                    for c in 0..<4 {
                        let p00 = Double(s[(y0 * w + x0) * 4 + c]), p10 = Double(s[(y0 * w + x1) * 4 + c])
                        let p01 = Double(s[(y1 * w + x0) * 4 + c]), p11 = Double(s[(y1 * w + x1) * 4 + c])
                        let top = p00 + (p10 - p00) * fx, bot = p01 + (p11 - p01) * fx
                        d[o + c] = UInt8(max(0, min(255, (top + (bot - top) * fy).rounded())))
                    }
                }
            }
        }

        // Source is dead once the resample is done — give the canvas back before the
        // CGImage (and everything downstream) allocates anything else.
        src.deallocate(); freedSrc = true

        // Build the result via a TOP-DOWN CGImage(provider:) — `dst` is filled row 0 =
        // top, which is exactly what a provider-backed CGImage publishes as the top.
        // The provider takes ownership of `dst` and frees it (no copy).
        guard let provider = CGDataProvider(dataInfo: nil, data: dst, size: byteCount,
                                            releaseData: { _, data, _ in
                                                UnsafeMutableRawPointer(mutating: data).deallocate()
                                            }) else { return cg }
        handedOffDst = true
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: bytesPerRow, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: bitmap), provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
