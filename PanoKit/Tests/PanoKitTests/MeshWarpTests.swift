import Testing
import simd
@testable import PanoStitch

/// Ground truth for the local-alignment mesh solver: constraints must be honored
/// where evidence exists, decay smoothly away from it, and gross outliers must
/// never bend the mesh.
struct MeshWarpTests {
    /// Identity projections: canvas == source, so the Jacobian is I and residuals
    /// convert 1:1. Frame 1 sits 10 px right of frame 0's estimate everywhere in
    /// the overlap; each frame should absorb ~5 px toward the midpoint.
    @Test("constraints are honored and split symmetrically")
    func honorsConstraints() {
        var matches: [(i: Int, j: Int, si: SIMD2<Float>, sj: SIMD2<Float>)] = []
        var projected: [SIMD2<Float>] = []
        let fd: Float = 4
        for k in 0..<40 {
            let y = Float(100 + k * 20)
            let si = SIMD2<Float>(900, y), sj = SIMD2<Float>(100, y)
            matches.append((i: 0, j: 1, si: si, sj: sj))
            // Frame 0 projects identically; frame 1's point lands 10 px right.
            projected.append(si)                       // c_i
            projected.append(si + SIMD2(fd, 0))        // +dx (J = I)
            projected.append(si + SIMD2(0, fd))        // +dy
            projected.append(si + SIMD2(10, 0))        // c_j = c_i + residual
        }
        let meshes = MeshWarp.buildMeshes(frameCount: 2,
                                          sizes: [(1000, 1000), (1000, 1000)],
                                          matches: matches, fScale: 1,
                                          projected: projected, fdStep: fd)
        let m0 = meshes[0], m1 = meshes[1]
        #expect(m0 != nil && m1 != nil)
        if let m0, let m1 {
            let d0 = m0.sample(900, 500), d1 = m1.sample(100, 500)
            #expect(abs(d0.x - 5) < 1.5, "frame 0 should move ~+5 px, got \(d0.x)")
            #expect(abs(d1.x + 5) < 1.5, "frame 1 should move ~-5 px, got \(d1.x)")
            #expect(abs(d0.y) < 1 && abs(d1.y) < 1)
            // Far from the evidence the mesh relaxes toward rigidity.
            let far = m0.sample(50, 50)
            #expect(simd_length(far) < simd_length(d0))
        }
    }

    @Test("gross outliers are rejected, not diffused")
    func rejectsOutliers() {
        var matches: [(i: Int, j: Int, si: SIMD2<Float>, sj: SIMD2<Float>)] = []
        var projected: [SIMD2<Float>] = []
        let fd: Float = 4
        for k in 0..<20 {
            let y = Float(100 + k * 40)
            let si = SIMD2<Float>(500, y)
            matches.append((i: 0, j: 1, si: si, sj: si))
            projected.append(si)
            projected.append(si + SIMD2(fd, 0))
            projected.append(si + SIMD2(0, fd))
            projected.append(si + SIMD2(400, 0))   // 400 px residual — a bad match
        }
        let meshes = MeshWarp.buildMeshes(frameCount: 2,
                                          sizes: [(1000, 1000), (1000, 1000)],
                                          matches: matches, fScale: 1,
                                          projected: projected, fdStep: fd)
        // Every constraint exceeded maxDisplacement → no mesh at all.
        #expect(meshes[0] == nil && meshes[1] == nil)
    }
}
