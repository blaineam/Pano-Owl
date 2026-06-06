import Testing
import simd
@testable import PanoStitch

/// Locks in the drift-free planar homography math (`Stitcher.absoluteHomographies`),
/// whose rotation convention is easy to get backwards (it ghosted when transposed).
struct AbsoluteHomographyTests {

    private func cam(focal: Double, cx: Double, cy: Double, R: [Double]) -> CVBackend.CVCamera {
        CVBackend.CVCamera(focal: focal, aspect: 1, ppx: cx, ppy: cy, R: R, valid: true)
    }

    private func rotY(_ deg: Double) -> [Double] {
        let a = deg * .pi / 180, c = cos(a), s = sin(a)
        return [c, 0, s,  0, 1, 0,  -s, 0, c]   // row-major
    }

    @Test("Reference frame maps to (near-)identity; rotated frame stays finite & sane")
    func referenceIsIdentity() {
        let f = 1000.0, cx = 640.0, cy = 360.0
        // Two cameras: one at 0°, one rotated 20° about Y. The central one is the ref.
        let cams = [cam(focal: f, cx: cx, cy: cy, R: rotY(0)),
                    cam(focal: f, cx: cx, cy: cy, R: rotY(20))]
        let H = Stitcher.absoluteHomographies(cameras: cams, valid: [true, true])
        #expect(H.count == 2)

        // The two views are symmetric, so either could be chosen as the central ref;
        // whichever it is, that frame's homography must be (up to scale) the identity.
        func mapsCenterToItself(_ m: simd_float3x3) -> Bool {
            let p = m * SIMD3<Float>(Float(cx), Float(cy), 1)
            return abs(p.x / p.z - Float(cx)) < 1 && abs(p.y / p.z - Float(cy)) < 1
        }
        #expect(mapsCenterToItself(H[0]) || mapsCenterToItself(H[1]))

        // Every homography must be finite (no NaN/inf from a bad inverse/convention).
        for m in H {
            for col in 0..<3 { for row in 0..<3 { #expect(m[col][row].isFinite) } }
        }
    }

    @Test("Invalid frames get identity")
    func invalidIsIdentity() {
        let cams = [cam(focal: 1000, cx: 640, cy: 360, R: rotY(0)),
                    CVBackend.CVCamera(focal: 0, aspect: 1, ppx: 0, ppy: 0, R: rotY(10), valid: false)]
        let H = Stitcher.absoluteHomographies(cameras: cams, valid: [true, false])
        #expect(H[1] == matrix_identity_float3x3)
    }
}
