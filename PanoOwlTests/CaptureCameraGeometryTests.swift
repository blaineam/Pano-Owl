import Testing
import simd
import Foundation
import PanoCore
@testable import Pano_Owl

/// The capture-geometry conversion, pinned down by measurement rather than by reading.
///
/// A rotation that is transposed, mirrored, or flipped on the wrong axis still *looks*
/// like a rotation — it produces plausible panoramas that are subtly wrong forever. So
/// every case here checks a physical relationship that only the correct conversion can
/// satisfy: where the lens points, and where gravity lands in the camera's own frame.
///
/// Convention under test: `SourceCamera.rotation` is camera→world in the OpenCV basis
/// (+X image-right, +Y image-**down**, +Z forward). ARKit's camera basis is +Y up / −Z
/// forward, so the conversion is a change of the CAMERA basis — `R · diag(1, −1, −1)`,
/// which negates COLUMNS 1 and 2.
struct CaptureCameraGeometryTests {

    // MARK: - Fixtures

    /// Right-handed rotation about world X (ARKit world: +Y up, so this is pitch at identity).
    static func rotX(_ deg: Float) -> simd_float3x3 {
        let a = deg * .pi / 180, c = cos(a), s = sin(a)
        return simd_float3x3(columns: (SIMD3(1, 0, 0), SIMD3(0, c, s), SIMD3(0, -s, c)))
    }
    /// Right-handed rotation about world Y — yaw, since ARKit's `.gravity` world has +Y up.
    static func rotY(_ deg: Float) -> simd_float3x3 {
        let a = deg * .pi / 180, c = cos(a), s = sin(a)
        return simd_float3x3(columns: (SIMD3(c, 0, -s), SIMD3(0, 1, 0), SIMD3(s, 0, c)))
    }
    /// Right-handed rotation about world Z — at identity that is the camera's own optical
    /// axis, i.e. roll.
    static func rotZ(_ deg: Float) -> simd_float3x3 {
        let a = deg * .pi / 180, c = cos(a), s = sin(a)
        return simd_float3x3(columns: (SIMD3(c, s, 0), SIMD3(-s, c, 0), SIMD3(0, 0, 1)))
    }

    /// Unit "down" in the ARKit `.gravity` world frame.
    static let worldDown = SIMD3<Float>(0, -1, 0)

    /// Gravity re-expressed in the camera's own frame. `rotation` is camera→world, so its
    /// transpose takes world vectors into the camera. In the OpenCV camera basis a level
    /// camera sees gravity as (0, 1, 0) — straight down the image.
    static func gravityInCamera(_ rotation: simd_float3x3) -> SIMD3<Float> {
        rotation.transpose * worldDown
    }
    /// Horizon roll implied by gravity in the camera frame (0 = level).
    static func rollDegrees(_ g: SIMD3<Float>) -> Float { atan2(-g.x, g.y) * 180 / .pi }
    /// Camera pitch implied by gravity in the camera frame (0 = looking at the horizon).
    static func pitchDegrees(_ g: SIMD3<Float>) -> Float { atan2(-g.z, g.y) * 180 / .pi }

    static func expectClose(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ tol: Float = 1e-4,
                            _ what: String = "", sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(simd_length(a - b) < tol, "\(what) \(a) ≉ \(b)", sourceLocation: sourceLocation)
    }

    // MARK: - The basis conversion

    @Test("A level ARKit camera looks down world −Z and sees gravity as image-down")
    func identityConversion() {
        let r = CaptureCameraGeometry.openCVRotation(fromARKitCameraToWorld: matrix_identity_float3x3)

        // ARKit's camera looks along −Z; the OpenCV +Z column must land on it.
        Self.expectClose(CaptureCameraGeometry.opticalAxis(of: r), SIMD3(0, 0, -1), 1e-4, "optical axis")
        // …and OpenCV's +Y (image-down) column must land on world down.
        Self.expectClose(r.columns.1, SIMD3(0, -1, 0), 1e-4, "image-down axis")
        // The single relationship that matters for levelling the horizon.
        Self.expectClose(Self.gravityInCamera(r), SIMD3(0, 1, 0), 1e-4, "gravity in camera")
    }

    @Test("The conversion is a rotation, not a mirror")
    func conversionStaysRightHanded() {
        for r in [matrix_identity_float3x3, Self.rotY(37), Self.rotX(-22), Self.rotZ(115),
                  Self.rotY(64) * Self.rotX(19) * Self.rotZ(-8)] {
            let c = CaptureCameraGeometry.openCVRotation(fromARKitCameraToWorld: r)
            #expect(abs(simd_determinant(c) - 1) < 1e-4, "determinant \(simd_determinant(c))")
            let identity = c.transpose * c
            Self.expectClose(identity.columns.0, SIMD3(1, 0, 0), 1e-4, "orthonormality")
            Self.expectClose(identity.columns.1, SIMD3(0, 1, 0), 1e-4, "orthonormality")
            Self.expectClose(identity.columns.2, SIMD3(0, 0, 1), 1e-4, "orthonormality")
        }
    }

    @Test("Pure yaw leaves the horizon dead level")
    func pureYaw() {
        for deg in [Float(-150), -90, -33, 0, 45, 120, 179] {
            let r = CaptureCameraGeometry.openCVRotation(fromARKitCameraToWorld: Self.rotY(deg))
            let a = deg * .pi / 180
            // Yawing by θ swings the optical axis around the vertical, nothing else.
            Self.expectClose(CaptureCameraGeometry.opticalAxis(of: r),
                             SIMD3(-sin(a), 0, -cos(a)), 1e-4, "yaw \(deg)° optical axis")
            let g = Self.gravityInCamera(r)
            Self.expectClose(g, SIMD3(0, 1, 0), 1e-4, "yaw \(deg)° gravity")
            #expect(abs(Self.rollDegrees(g)) < 1e-3)
            #expect(abs(Self.pitchDegrees(g)) < 1e-3)
        }
    }

    @Test("Pure roll tilts gravity by exactly that roll, with the right sign")
    func pureRoll() {
        for deg in [Float(-70), -19, 5, 30, 88] {
            let r = CaptureCameraGeometry.openCVRotation(fromARKitCameraToWorld: Self.rotZ(deg))
            // Rolling about the optical axis must not move the optical axis.
            Self.expectClose(CaptureCameraGeometry.opticalAxis(of: r), SIMD3(0, 0, -1), 1e-4,
                             "roll \(deg)° optical axis")
            let g = Self.gravityInCamera(r)
            #expect(abs(Self.rollDegrees(g) - deg) < 1e-2, "roll \(deg)° recovered \(Self.rollDegrees(g))")
            #expect(abs(Self.pitchDegrees(g)) < 1e-2, "roll must not read as pitch")
        }
    }

    @Test("Pure pitch reads as pitch, never as roll")
    func purePitch() {
        for deg in [Float(-60), -25, 12, 40, 85] {
            let r = CaptureCameraGeometry.openCVRotation(fromARKitCameraToWorld: Self.rotX(deg))
            let a = deg * .pi / 180
            // Tilting up about the camera's X axis raises the optical axis.
            Self.expectClose(CaptureCameraGeometry.opticalAxis(of: r),
                             SIMD3(0, sin(a), -cos(a)), 1e-4, "pitch \(deg)° optical axis")
            let g = Self.gravityInCamera(r)
            #expect(abs(Self.pitchDegrees(g) - deg) < 1e-2, "pitch \(deg)° recovered \(Self.pitchDegrees(g))")
            #expect(abs(Self.rollDegrees(g)) < 1e-2, "pitch must not read as roll")
        }
    }

    @Test("Flipping ROWS instead of COLUMNS mirrors yaw and inverts roll — the test can tell")
    func rowFlipIsDetectablyWrong() {
        // The plausible-looking mistake: `diag(1,−1,−1) · R` (a change of the WORLD basis)
        // rather than `R · diag(1,−1,−1)` (a change of the CAMERA basis).
        func rowFlipped(_ r: simd_float3x3) -> simd_float3x3 {
            CaptureCameraGeometry.openCVFromARKitCameraBasis * r
        }
        // Yaw: the wrong version points the lens at the mirror image of the right one.
        let yaw = Self.rotY(40)
        let right = CaptureCameraGeometry.openCVRotation(fromARKitCameraToWorld: yaw)
        let wrong = rowFlipped(yaw)
        #expect(simd_length(CaptureCameraGeometry.opticalAxis(of: right)
                            - CaptureCameraGeometry.opticalAxis(of: wrong)) > 0.5,
                "a 40° yaw must not survive the wrong conversion unchanged")

        // Roll: the wrong version reports it with the opposite SIGN — precisely how a
        // horizon ends up levelled the wrong way, and invisible to anyone eyeballing it.
        for deg in [Float(30), -55] {
            let rollG = Self.gravityInCamera(rowFlipped(Self.rotZ(deg)))
            #expect(abs(Self.rollDegrees(rollG) + deg) < 1e-2,
                    "row-flip inverts roll (correct: \(deg)°, wrong: \(Self.rollDegrees(rollG))°)")
            #expect(abs(Self.rollDegrees(rollG) - deg) > 1,
                    "…so it must NOT agree with the correct conversion")

            // Pure PITCH is the one case where the two agree — diag(1,−1,−1) commutes with
            // rotations about X, since it acts as −I on the Y/Z plane. That is exactly why
            // a pitch-only check would have passed the broken conversion, and why the
            // discriminating cases above are yaw and roll.
            let pitchWrong = Self.gravityInCamera(rowFlipped(Self.rotX(deg)))
            let pitchRight = Self.gravityInCamera(
                CaptureCameraGeometry.openCVRotation(fromARKitCameraToWorld: Self.rotX(deg)))
            Self.expectClose(pitchWrong, pitchRight, 1e-4, "pitch cannot discriminate")
        }
    }

    @Test("CoreMotion attitude lands on the same convention as ARKit")
    func coreMotionMatchesARKitConvention() {
        // Phone held upright in portrait, rear camera aimed at the horizon.
        // CoreMotion `.xArbitraryZVertical`: world +Z is up, so "down" is (0, 0, −1).
        // Device frame: +X right, +Y toward the top of the phone, +Z out of the screen.
        let xDev = SIMD3<Float>(1, 0, 0)      // device-right  → world +X
        let yDev = SIMD3<Float>(0, 0, 1)      // device-top    → world up
        let zDev = SIMD3<Float>(0, -1, 0)     // out of screen → toward the user
        let deviceToWorld = simd_double3x3(columns: (SIMD3<Double>(xDev),
                                                     SIMD3<Double>(yDev),
                                                     SIMD3<Double>(zDev)))
        let referenceToDevice = deviceToWorld.transpose   // CMAttitude maps world → device

        let stored = CaptureCameraGeometry.openCVRotation(fromCoreMotionReferenceToDevice: referenceToDevice)
        // The rear camera looks away from the user, i.e. world +Y here.
        Self.expectClose(CaptureCameraGeometry.opticalAxis(of: stored), SIMD3(0, 1, 0), 1e-4,
                         "rear camera direction")

        // A portrait still is stored landscape and tagged EXIF 6 ("rotate 90° CW to
        // display"). In the DISPLAYED image, image-down must be world-down.
        let displayed = stored * CaptureCameraGeometry.QuarterTurn(exifOrientation: 6).matrix
        Self.expectClose(displayed.columns.0, SIMD3(1, 0, 0), 1e-4, "display image-right")
        Self.expectClose(displayed.columns.1, SIMD3(0, 0, -1), 1e-4, "display image-down")
        // …and gravity lands exactly where ARKit's level camera put it: straight down
        // the image, (0, 1, 0). Two independent sensor stacks, one convention.
        let g = displayed.transpose * SIMD3<Float>(0, 0, -1)
        Self.expectClose(g, SIMD3(0, 1, 0), 1e-4, "gravity in camera")
    }

    // MARK: - EXIF orientation

    @Test("Every EXIF quarter-turn is a rotation, and mirrored tags fold onto one")
    func quarterTurnsAreRotations() {
        for exif in UInt32(1)...UInt32(8) {
            let m = CaptureCameraGeometry.QuarterTurn(exifOrientation: exif).matrix
            #expect(abs(simd_determinant(m) - 1) < 1e-5, "EXIF \(exif) determinant")
        }
        #expect(CaptureCameraGeometry.QuarterTurn(exifOrientation: 1) == .none)
        #expect(CaptureCameraGeometry.QuarterTurn(exifOrientation: 3) == .half)
        #expect(CaptureCameraGeometry.QuarterTurn(exifOrientation: 6) == .clockwise90)
        #expect(CaptureCameraGeometry.QuarterTurn(exifOrientation: 8) == .counterClockwise90)
        #expect(CaptureCameraGeometry.QuarterTurn(exifOrientation: 99) == .none)   // unknown ⇒ as-stored
    }

    @Test("The oriented camera describes the DISPLAYED image, intrinsics and rotation together")
    func orientationMovesIntrinsicsAndRotationTogether() throws {
        // PanoKit decodes sources with EXIF orientation baked in, so the camera we hand it
        // must describe the displayed pixels. Project one world ray through both cameras
        // and check the pixel moved exactly the way the rotation says it should.
        let storedSize = SIMD2<Float>(1920, 1440)
        let intr = CaptureCameraGeometry.PinholeIntrinsics(fx: 1500, fy: 1500, cx: 940, cy: 700,
                                                           size: storedSize)
        // A ray that is off-centre in BOTH axes, so a swapped axis cannot hide.
        let ray = simd_normalize(SIMD3<Float>(0.21, 0.13, -1))

        func camera(_ exif: UInt32) -> SourceCamera {
            CaptureCameraGeometry.sourceCamera(
                openCVCameraToWorld: CaptureCameraGeometry.openCVRotation(fromARKitCameraToWorld: matrix_identity_float3x3),
                intrinsics: intr, storedPixelSize: storedSize, exifOrientation: exif,
                gravity: Self.worldDown)
        }

        let native = camera(1)
        let p = try #require(CaptureCameraGeometry.project(worldDirection: ray, with: native))
        #expect(native.referenceSize == storedSize)

        let W = storedSize.x, H = storedSize.y
        // (x, y) ↦ (H − y, x)
        let cw = camera(6)
        #expect(cw.referenceSize == SIMD2(H, W))
        let pcw = try #require(CaptureCameraGeometry.project(worldDirection: ray, with: cw))
        Self.expectClose(SIMD3(pcw.x, pcw.y, 0), SIMD3(H - p.y, p.x, 0), 1e-2, "EXIF 6")

        // (x, y) ↦ (y, W − x)
        let ccw = camera(8)
        #expect(ccw.referenceSize == SIMD2(H, W))
        let pccw = try #require(CaptureCameraGeometry.project(worldDirection: ray, with: ccw))
        Self.expectClose(SIMD3(pccw.x, pccw.y, 0), SIMD3(p.y, W - p.x, 0), 1e-2, "EXIF 8")

        // (x, y) ↦ (W − x, H − y)
        let half = camera(3)
        #expect(half.referenceSize == storedSize)
        let phalf = try #require(CaptureCameraGeometry.project(worldDirection: ray, with: half))
        Self.expectClose(SIMD3(phalf.x, phalf.y, 0), SIMD3(W - p.x, H - p.y, 0), 1e-2, "EXIF 3")
    }

    // MARK: - Intrinsics rescaling

    @Test("A camera measured at the video resolution describes the same optics in the 48 MP still")
    func rescaleSameAspect() throws {
        // ARKit publishes intrinsics for its (small) video stream; the delivered still is
        // an order of magnitude larger. The camera must describe the still.
        let arSize = SIMD2<Float>(1920, 1440)
        let stillSize = SIMD2<Float>(8064, 6048)
        let intr = CaptureCameraGeometry.PinholeIntrinsics(fx: 1500, fy: 1500,
                                                           cx: arSize.x / 2, cy: arSize.y / 2,
                                                           size: arSize)
        let cam = CaptureCameraGeometry.sourceCamera(
            openCVCameraToWorld: CaptureCameraGeometry.openCVRotation(fromARKitCameraToWorld: matrix_identity_float3x3),
            intrinsics: intr, storedPixelSize: stillSize, exifOrientation: 1, gravity: Self.worldDown)

        #expect(cam.referenceSize == stillSize)
        // Same field of view: focal scales exactly with the width.
        #expect(abs(cam.focalPx / stillSize.x - 1500 / arSize.x) < 1e-5)
        #expect(abs(cam.aspect - 1) < 1e-5)
        Self.expectClose(SIMD3(cam.principalPoint.x, cam.principalPoint.y, 0),
                         SIMD3(stillSize.x / 2, stillSize.y / 2, 0), 1e-2, "principal point")

        // The same ray lands at the same *relative* position in both framings.
        let ray = simd_normalize(SIMD3<Float>(0.3, -0.18, -1))
        let small = SourceCamera(rotation: cam.rotation, focalPx: intr.fx, aspect: 1,
                                 principalPoint: SIMD2(intr.cx, intr.cy), referenceSize: arSize)
        let a = try #require(CaptureCameraGeometry.project(worldDirection: ray, with: small))
        let b = try #require(CaptureCameraGeometry.project(worldDirection: ray, with: cam))
        Self.expectClose(SIMD3(a.x / arSize.x, a.y / arSize.y, 0),
                         SIMD3(b.x / stillSize.x, b.y / stillSize.y, 0), 1e-4, "relative position")
    }

    @Test("A 16:9 AR video alongside a 4:3 still keeps the optical centre centred")
    func rescaleAcrossAspectRatios() throws {
        // The realistic iPhone case: ARKit runs a 4K 16:9 video format while the still is
        // 4:3. The two are concentric crops of one sensor — same width, different height —
        // so the focal scales with the width and the principal point stays in the middle
        // of the STILL rather than being dragged to the video's half-height.
        let arSize = SIMD2<Float>(3840, 2160)
        let stillSize = SIMD2<Float>(8064, 6048)
        let intr = try #require(CaptureCameraGeometry.intrinsics(horizontalFieldOfViewDegrees: 68,
                                                                  size: arSize))
        let cam = CaptureCameraGeometry.sourceCamera(
            openCVCameraToWorld: matrix_identity_float3x3,
            intrinsics: intr, storedPixelSize: stillSize, exifOrientation: 1, gravity: nil)

        #expect(cam.referenceSize == stillSize)
        #expect(abs(cam.focalPx - intr.fx * (stillSize.x / arSize.x)) < 1e-2)
        Self.expectClose(SIMD3(cam.principalPoint.x, cam.principalPoint.y, 0),
                         SIMD3(stillSize.x / 2, stillSize.y / 2, 0), 1e-2,
                         "principal point must be the STILL's centre, not the video's")
        #expect(cam.gravity == nil, "gravity must stay nil when it wasn't measured")
        #expect(cam.radialDistortion == nil, "distortion must stay nil rather than be invented")
    }

    @Test("Field-of-view intrinsics are centred, square, and reject nonsense")
    func fieldOfViewIntrinsics() throws {
        let size = SIMD2<Float>(4032, 3024)
        let i = try #require(CaptureCameraGeometry.intrinsics(horizontalFieldOfViewDegrees: 90, size: size))
        #expect(abs(i.fx - size.x / 2) < 1e-2)      // 90° ⇒ f = W/2
        #expect(i.fx == i.fy)
        #expect(i.cx == size.x / 2 && i.cy == size.y / 2)
        #expect(CaptureCameraGeometry.intrinsics(horizontalFieldOfViewDegrees: 0, size: size) == nil)
        #expect(CaptureCameraGeometry.intrinsics(horizontalFieldOfViewDegrees: 65, size: .zero) == nil)
    }

    @Test("A stored camera survives the resume manifest round-trip")
    func storedCameraRoundTrip() throws {
        let cam = CaptureCameraGeometry.sourceCamera(
            openCVCameraToWorld: CaptureCameraGeometry.openCVRotation(fromARKitCameraToWorld: Self.rotY(41) * Self.rotX(-12)),
            intrinsics: .init(fx: 1500, fy: 1512, cx: 950, cy: 730, size: SIMD2(1920, 1440)),
            storedPixelSize: SIMD2(4032, 3024), exifOrientation: 6, gravity: Self.worldDown)
        let data = try JSONEncoder().encode(PendingCaptureStore.StoredCamera(cam))
        let back = try #require(try JSONDecoder().decode(PendingCaptureStore.StoredCamera.self, from: data).sourceCamera)
        #expect(back == cam)
    }
}
