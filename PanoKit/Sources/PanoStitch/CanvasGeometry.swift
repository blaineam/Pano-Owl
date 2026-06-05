import Foundation
import simd
import PanoMetal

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
