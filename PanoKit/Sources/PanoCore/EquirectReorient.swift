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

    /// Apply a reorientation, returning a new equirectangular image of the same size.
    /// Longitude wraps; latitude clamps. Bilinear sampling.
    public static func apply(_ cg: CGImage, yawDeg: Double, pitchDeg: Double, rollDeg: Double) -> CGImage? {
        guard yawDeg != 0 || pitchDeg != 0 || rollDeg != 0 else { return cg }
        let w = cg.width, h = cg.height
        guard w > 1, h > 1 else { return cg }
        let bytesPerRow = w * 4
        let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let space = CGColorSpaceCreateDeviceRGB()

        // Decode source into a known RGBA buffer (top-left origin).
        var src = [UInt8](repeating: 0, count: bytesPerRow * h)
        guard let sctx = CGContext(data: &src, width: w, height: h, bitsPerComponent: 8,
                                   bytesPerRow: bytesPerRow, space: space, bitmapInfo: bitmap) else { return cg }
        sctx.translateBy(x: 0, y: CGFloat(h)); sctx.scaleBy(x: 1, y: -1)
        sctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        // We map each DEST direction back to SOURCE via the transpose (inverse) of R.
        let Rt = rotation(yawDeg: yawDeg, pitchDeg: pitchDeg, rollDeg: rollDeg).transpose
        var dst = [UInt8](repeating: 0, count: bytesPerRow * h)

        // Precompute per-column longitude sin/cos (constant across rows).
        var sinLon = [Double](repeating: 0, count: w), cosLon = [Double](repeating: 0, count: w)
        for x in 0..<w { let lon = (Double(x) + 0.5) / Double(w) * 2 * .pi - .pi; sinLon[x] = sin(lon); cosLon[x] = cos(lon) }

        src.withUnsafeBufferPointer { sp in
            dst.withUnsafeMutableBufferPointer { dp in
                let s = sp.baseAddress!, d = dp.baseAddress!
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
        }

        // Build the result via a TOP-DOWN CGImage(provider:) — `dst` is filled row 0 =
        // top, but CGContext.makeImage() reads bottom-up (which vertically flipped it).
        guard let provider = CGDataProvider(data: Data(dst) as CFData) else { return cg }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: bytesPerRow, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: bitmap), provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
