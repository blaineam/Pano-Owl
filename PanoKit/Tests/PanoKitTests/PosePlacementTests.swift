import Testing
import Foundation
import CoreGraphics
import simd
@testable import PanoStitch

/// Ground-truth tests for the capture-pose fallback (Stitcher.placeUnmatchedByCapturePose):
/// frames feature matching can't connect are placed from their AR capture directions.
/// The kitchen fixture can't verify this (its harness fabricates directions), so these
/// build a synthetic registration with KNOWN camera rotations, express the capture
/// directions in a deliberately different world frame, and check the fallback recovers
/// each dropped camera's true optical axis — and refuses bad direction data.
struct PosePlacementTests {
    private func rotation(yawDeg: Double, pitchDeg: Double) -> simd_double3x3 {
        let y = yawDeg * .pi / 180, p = pitchDeg * .pi / 180
        let Ry = simd_double3x3(rows: [SIMD3(cos(y), 0, sin(y)), SIMD3(0, 1, 0), SIMD3(-sin(y), 0, cos(y))])
        let Rx = simd_double3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, cos(p), -sin(p)), SIMD3(0, sin(p), cos(p))])
        return Ry * Rx
    }
    private func rowMajor(_ m: simd_double3x3) -> [Double] {
        [m[0][0], m[1][0], m[2][0], m[0][1], m[1][1], m[2][1], m[0][2], m[1][2], m[2][2]]
    }
    private func axis(_ R: [Double]) -> SIMD3<Double> { simd_normalize(SIMD3(R[2], R[5], R[8])) }

    private func makeCG(_ w: Int, _ h: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    /// 8 solved cameras on a capture grid + 3 dropped; directions supplied in a
    /// world frame rotated 40° away from the solve. Placement must recover each
    /// dropped camera's true axis to well under a degree.
    @Test("pose fallback recovers dropped cameras from capture directions")
    func recoversDroppedCameras() {
        let grid: [(yaw: Double, pitch: Double)] = [
            (-60, 0), (-30, 0), (0, 0), (30, 0), (60, 0),      // middle row (solved)
            (-30, 35), (0, 35), (30, 35),                       // top row (solved)
            (-30, -35), (0, -35), (30, -35),                    // bottom row: DROPPED
        ]
        let n = grid.count
        let trueR = grid.map { rotation(yawDeg: $0.yaw, pitchDeg: $0.pitch) }
        // Capture directions live in a different world frame (simulates AR vs solve).
        let Q = rotation(yawDeg: 40, pitchDeg: 8)
        let dirs: [SIMD3<Float>] = trueR.map { R in
            let d = Q * SIMD3(R[2][0], R[2][1], R[2][2])        // Q · (third column)
            return SIMD3(Float(d.x), Float(d.y), Float(d.z))
        }
        let dropped = [8, 9, 10]
        var cams: [CVBackend.CVCamera] = (0..<n).map { i in
            CVBackend.CVCamera(focal: 1200, aspect: 1, ppx: 750, ppy: 1000,
                               R: rowMajor(trueR[i]), valid: !dropped.contains(i))
        }
        for d in dropped { cams[d] = CVBackend.CVCamera(focal: 0, aspect: 1, ppx: 0, ppy: 0,
                                                        R: [Double](repeating: 0, count: 9), valid: false) }
        var reg = CVBackend.Registration(homographies: [simd_float3x3](repeating: matrix_identity_float3x3, count: n),
                                         valid: (0..<n).map { !dropped.contains($0) },
                                         cameras: cams, warpedImageScale: 1200, panoCount: 1)
        let cgs = (0..<n).map { _ in makeCG(1500, 2000) }
        let placed = Stitcher.placeUnmatchedByCapturePose(reg: &reg, directions: dirs, regCGs: cgs)
        #expect(placed == dropped.count)
        for d in dropped {
            #expect(reg.valid[d])
            let got = axis(reg.cameras[d].R)
            let want = simd_normalize(SIMD3(trueR[d][2][0], trueR[d][2][1], trueR[d][2][2]))
            let errDeg = acos(max(-1, min(1, simd_dot(got, want)))) * 180 / .pi
            #expect(errDeg < 0.5, "frame \(d) axis off by \(errDeg)°")
            #expect(abs(reg.cameras[d].focal - 1200) < 1e-6)
        }
    }

    /// Corrupted directions (off-by-one grid shift, like a mis-mapped fixture) must
    /// trip the Kabsch-residual trust gate: nothing placed, nothing overwritten.
    @Test("pose fallback refuses inconsistent direction data")
    func refusesBadDirections() {
        let grid: [(yaw: Double, pitch: Double)] = [
            (-60, 0), (-30, 0), (0, 0), (30, 0), (60, 0), (-30, 35), (0, 35), (30, 35), (0, -35),
        ]
        let n = grid.count
        let trueR = grid.map { rotation(yawDeg: $0.yaw, pitchDeg: $0.pitch) }
        // Shift directions by one grid cell — self-inconsistent with the solve.
        let dirs: [SIMD3<Float>] = (0..<n).map { i in
            let R = trueR[(i + 1) % n]
            return SIMD3(Float(R[2][0]), Float(R[2][1]), Float(R[2][2]))
        }
        let dropped = [8]
        let cams: [CVBackend.CVCamera] = (0..<n).map { i in
            CVBackend.CVCamera(focal: 1200, aspect: 1, ppx: 750, ppy: 1000,
                               R: rowMajor(trueR[i]), valid: !dropped.contains(i))
        }
        var reg = CVBackend.Registration(homographies: [simd_float3x3](repeating: matrix_identity_float3x3, count: n),
                                         valid: (0..<n).map { !dropped.contains($0) },
                                         cameras: cams, warpedImageScale: 1200, panoCount: 1)
        let cgs = (0..<n).map { _ in makeCG(1500, 2000) }
        let placed = Stitcher.placeUnmatchedByCapturePose(reg: &reg, directions: dirs, regCGs: cgs)
        #expect(placed == 0)
        #expect(!reg.valid[8])
    }
}
