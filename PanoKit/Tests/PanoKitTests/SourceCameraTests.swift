import Testing
import Foundation
import simd
import PanoTypes

/// `SourceCamera.rotation` is camera→world, so its COLUMNS are the camera axes
/// expressed in world coordinates and `lookDirection` is column 2 (the optical
/// axis). `simd_float3x3` subscripts as `m[column][row]`, which makes the
/// transposed reading — `m[0][2], m[1][2], m[2][2]` — a silent, plausible-looking
/// bug: it yields world +Z in CAMERA coordinates, a different vector entirely.
/// It once shipped, and because `StitchRequest.init` derives `sourceDirections`
/// from `lookDirection` and `CVBackend.register` masks candidate pairs at a 70°
/// threshold off those directions, it excluded genuinely overlapping pairs and
/// dropped frames.
///
/// So these cases pin the value against an independently derived closed form
/// (not just against `rotation.columns.2`, which would restate the
/// implementation) and assert the transposed reading is actually different — a
/// discriminating test rather than one identity happens to pass.
struct SourceCameraTests {

    // MARK: - Helpers

    /// Rotation about world +X by `radians`, written as its three camera axes.
    static func rotX(_ a: Float) -> simd_float3x3 {
        simd_float3x3(columns: (SIMD3<Float>(1, 0, 0),
                                SIMD3<Float>(0, cos(a), sin(a)),
                                SIMD3<Float>(0, -sin(a), cos(a))))
    }

    /// Rotation about world +Y by `radians` ("yaw"; +Y is down in OpenCV's frame).
    static func rotY(_ a: Float) -> simd_float3x3 {
        simd_float3x3(columns: (SIMD3<Float>(cos(a), 0, -sin(a)),
                                SIMD3<Float>(0, 1, 0),
                                SIMD3<Float>(sin(a), 0, cos(a))))
    }

    /// The transposed misreading this test exists to catch: the third ROW.
    static func thirdRow(_ m: simd_float3x3) -> SIMD3<Float> {
        SIMD3(m[0][2], m[1][2], m[2][2])
    }

    static func camera(_ rotation: simd_float3x3) -> SourceCamera {
        SourceCamera(rotation: rotation,
                     focalPx: 3000,
                     principalPoint: SIMD2<Float>(2016, 1512),
                     referenceSize: SIMD2<Float>(4032, 3024))
    }

    static func expectClose(_ a: SIMD3<Float>, _ b: SIMD3<Float>,
                            _ tol: Float = 1e-5,
                            sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(simd_length(a - b) < tol,
                "\(a) != \(b) (within \(tol))",
                sourceLocation: sourceLocation)
    }

    // MARK: - Cases

    @Test("Identity rotation looks down +Z")
    func identity() {
        let look = Self.camera(matrix_identity_float3x3).lookDirection
        Self.expectClose(look, SIMD3<Float>(0, 0, 1))
        Self.expectClose(look, matrix_identity_float3x3.columns.2)
    }

    @Test("Pure yaw: lookDirection is the third column, not the third row")
    func pureYaw() {
        let a = Float.pi / 6          // 30°
        let r = Self.rotY(a)
        let look = Self.camera(r).lookDirection

        // Closed form, derived independently of the implementation: rotating the
        // camera's +Z axis by Ry(a) gives (sin a, 0, cos a).
        Self.expectClose(look, SIMD3<Float>(sin(a), 0, cos(a)))
        Self.expectClose(look, r.columns.2)

        // The row reading is (-sin a, 0, cos a) — same length, wrong direction.
        // Without this the case would pass on a transposed implementation for
        // any rotation whose axis happens to be symmetric.
        #expect(simd_length(look - Self.thirdRow(r)) > 0.1)
    }

    @Test("Compound yaw · pitch: lookDirection is the third column")
    func compound() {
        let yaw = Float.pi / 6        // 30° about +Y
        let pitch = Float.pi / 9      // 20° about +X
        let r = Self.rotY(yaw) * Self.rotX(pitch)
        let look = Self.camera(r).lookDirection

        // Ry(yaw) · Rx(pitch) · (0,0,1) = (sin yaw · cos pitch, −sin pitch, cos yaw · cos pitch)
        Self.expectClose(look, SIMD3<Float>(sin(yaw) * cos(pitch),
                                            -sin(pitch),
                                            cos(yaw) * cos(pitch)))
        Self.expectClose(look, r.columns.2)
        #expect(simd_length(look - Self.thirdRow(r)) > 0.1)
        #expect(abs(simd_length(look) - 1) < 1e-5)
    }

    @Test("Degenerate rotation falls back to +Z rather than NaN")
    func degenerate() {
        let zero = simd_float3x3(0)
        Self.expectClose(Self.camera(zero).lookDirection, SIMD3<Float>(0, 0, 1))
    }

    @Test("StitchRequest derives sourceDirections from the optical axes")
    func requestDerivesDirections() {
        let rotations = [matrix_identity_float3x3,
                         Self.rotY(.pi / 6),
                         Self.rotY(.pi / 6) * Self.rotX(.pi / 9)]
        let images = rotations.indices.map {
            PanoSourceImage(url: URL(fileURLWithPath: "/tmp/frame\($0).heic"))
        }
        let request = StitchRequest(images: images,
                                    outputDirectory: URL(fileURLWithPath: "/tmp"),
                                    sourceCameras: rotations.map { Self.camera($0) })

        let derived = try! #require(request.sourceDirections)
        #expect(derived.count == rotations.count)
        for (d, r) in zip(derived, rotations) {
            Self.expectClose(d, r.columns.2)
        }
    }

    @Test("An explicit sourceDirections array still wins over sourceCameras")
    func explicitDirectionsWin() {
        let explicit = [SIMD3<Float>(1, 0, 0)]
        let request = StitchRequest(images: [PanoSourceImage(url: URL(fileURLWithPath: "/tmp/a.heic"))],
                                    outputDirectory: URL(fileURLWithPath: "/tmp"),
                                    sourceDirections: explicit,
                                    sourceCameras: [Self.camera(Self.rotY(.pi / 6))])
        Self.expectClose(try! #require(request.sourceDirections).first!, explicit[0])
    }
}
