import Foundation
import CoreGraphics
import simd
import PanoCore

/// Turns capture-time device measurements (ARKit / AVFoundation / CoreMotion) into
/// the engine's `SourceCamera`.
///
/// Deliberately free of ARKit, AVFoundation and CoreMotion imports: everything here
/// is plain `simd`, so it compiles on macOS alongside the shared Stitch UI and — more
/// importantly — the basis conversion can be proved by unit test instead of by
/// inspection. A silently transposed or mirrored rotation looks plausible on screen
/// and quietly degrades every stitch, so the conversion lives in one place with
/// tests around it (`CaptureCameraGeometryTests`).
///
/// ## Conventions
///
/// * **ARKit camera basis** — `+X` image-right, `+Y` image-**up**, `−Z` forward along
///   the optical axis. `ARFrame.camera.transform` is camera→world in that basis, and
///   its axes are those of the camera's *native* (landscape) image, the one
///   `camera.imageResolution` and `camera.intrinsics` describe.
/// * **OpenCV camera basis** (what `SourceCamera.rotation` wants) — `+X` image-right,
///   `+Y` image-**down**, `+Z` forward. This is the basis the pixel intrinsics already
///   live in (origin top-left, x right, y down).
/// * **Delivered image** — PanoKit decodes source frames with
///   `kCGImageSourceCreateThumbnailWithTransform`, i.e. **EXIF orientation baked in**.
///   So the camera we hand the engine must describe the *displayed* image, not the
///   stored pixel buffer. `orientedCamera` applies the quarter-turn to the intrinsics
///   AND to the rotation together, so the two can never drift apart.
enum CaptureCameraGeometry {

    // MARK: - Basis conversion

    /// ARKit camera basis → OpenCV camera basis, as a change of the **camera** basis.
    ///
    /// A vector `v` written in OpenCV camera coordinates is the same physical vector as
    /// `basis · v` written in ARKit camera coordinates (flip Y and Z). Hence
    ///
    ///     v_world = R_arkit · (basis · v_opencv)   ⇒   R_opencv = R_arkit · basis
    ///
    /// — which negates **columns** 1 and 2. Negating *rows* instead (`basis · R_arkit`)
    /// is a change of the *world* basis: a different matrix, equally plausible-looking,
    /// and wrong. `CaptureCameraGeometryTests` pins the difference down with gravity.
    static let openCVFromARKitCameraBasis = simd_float3x3(diagonal: SIMD3<Float>(1, -1, -1))

    /// Camera→world rotation in the OpenCV convention, from ARKit's camera→world rotation.
    static func openCVRotation(fromARKitCameraToWorld rotation: simd_float3x3) -> simd_float3x3 {
        rotation * openCVFromARKitCameraBasis
    }

    /// Camera→world rotation in the OpenCV convention, from `ARFrame.camera.transform`.
    /// The upper-left 3×3 of an ARKit camera transform is already orthonormal.
    static func openCVRotation(fromARKitTransform t: simd_float4x4) -> simd_float3x3 {
        openCVRotation(fromARKitCameraToWorld: simd_float3x3(columns: (
            SIMD3(t.columns.0.x, t.columns.0.y, t.columns.0.z),
            SIMD3(t.columns.1.x, t.columns.1.y, t.columns.1.z),
            SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z))))
    }

    /// The rear camera's **native (stored) image** axes expressed in the CoreMotion
    /// device frame (`+X` device-right, `+Y` device-top, `+Z` out of the screen).
    ///
    /// Anchored on a fact that is easy to check and hard to get wrong: a rear-camera
    /// still shot in portrait is stored landscape and tagged EXIF orientation 6
    /// ("rotate 90° clockwise to display"). Displaying it in portrait puts image-right
    /// on device-right and image-down on device-down, so working backwards the stored
    /// image's axes are `X_stored = −Y_device`, `Y_stored = −X_device`, and the optical
    /// axis `Z_stored = −Z_device` (the camera looks out of the back).
    static let openCVCameraAxesInDeviceFrame = simd_float3x3(columns: (
        SIMD3<Float>( 0, -1,  0),   // stored image-right
        SIMD3<Float>(-1,  0,  0),   // stored image-down
        SIMD3<Float>( 0,  0, -1)))  // optical axis (forward)

    /// Camera→world rotation in the OpenCV convention from a CoreMotion attitude.
    ///
    /// `CMAttitude.rotationMatrix` maps **reference→device** (`v_device = R · v_world`),
    /// so `Rᵀ` maps device→world and the camera axes above ride along.
    static func openCVRotation(fromCoreMotionReferenceToDevice r: simd_double3x3) -> simd_float3x3 {
        let f = simd_float3x3(columns: (SIMD3<Float>(r[0]), SIMD3<Float>(r[1]), SIMD3<Float>(r[2])))
        return f.transpose * openCVCameraAxesInDeviceFrame
    }

    /// The optical axis (forward) in world space: the **third column** of a camera→world
    /// rotation, i.e. where the lens points.
    ///
    /// - Note: `PanoTypes.SourceCamera.lookDirection` computes the same thing and now
    ///   agrees with this. It used to index the third *row* (`rotation[0][2],
    ///   rotation[1][2], rotation[2][2]`) — the world `+Z` axis in camera coordinates —
    ///   which corrupted the angular match mask `StitchRequest.init` derives. Fixed
    ///   engine-side and pinned by `SourceCameraTests`.
    static func opticalAxis(of rotation: simd_float3x3) -> SIMD3<Float> {
        let v = rotation.columns.2
        let n = simd_length(v)
        return n > 0 ? v / n : SIMD3(0, 0, 1)
    }

    // MARK: - Intrinsics

    /// A pinhole model in the pixels of one specific image size, OpenCV convention
    /// (origin top-left, `x` right, `y` down).
    struct PinholeIntrinsics: Equatable, Sendable {
        var fx: Float
        var fy: Float
        var cx: Float
        var cy: Float
        /// The pixel dimensions `fx…cy` are expressed in.
        var size: SIMD2<Float>

        init(fx: Float, fy: Float, cx: Float, cy: Float, size: SIMD2<Float>) {
            self.fx = fx; self.fy = fy; self.cx = cx; self.cy = cy; self.size = size
        }

        /// From an ARKit-style 3×3 intrinsic matrix (column-major: `[0][0] = fx`,
        /// `[1][1] = fy`, `[2][0] = cx`, `[2][1] = cy`) and its reference resolution.
        init(matrix m: simd_float3x3, referenceSize: SIMD2<Float>) {
            self.init(fx: m[0][0], fy: m[1][1], cx: m[2][0], cy: m[2][1], size: referenceSize)
        }

        /// Re-express the same optics for a *differently framed* capture of the same lens.
        ///
        /// The scale comes from the **width** ratio (the engine rescales the same way,
        /// see `CVBackend.register`). Where the aspect ratios differ — an ARKit 16:9 video
        /// format alongside a 4:3 still, which is the normal case on an iPhone — the two
        /// framings are concentric crops of one sensor, so the principal point is carried
        /// across with the crop offset rather than merely scaled. When the aspects match,
        /// the offset term is zero and this is a plain scale.
        func rescaled(to newSize: SIMD2<Float>) -> PinholeIntrinsics {
            guard size.x > 0, size.y > 0, newSize.x > 0, newSize.y > 0 else { return self }
            let s = newSize.x / size.x
            return PinholeIntrinsics(fx: fx * s, fy: fy * s,
                                     cx: cx * s + (newSize.x - size.x * s) / 2,
                                     cy: cy * s + (newSize.y - size.y * s) / 2,
                                     size: newSize)
        }

        /// The same optics described in the image after `turn` has been applied.
        func rotated(_ turn: QuarterTurn) -> PinholeIntrinsics {
            switch turn {
            case .none:
                return self
            case .half:
                return PinholeIntrinsics(fx: fx, fy: fy, cx: size.x - cx, cy: size.y - cy, size: size)
            case .clockwise90:
                // (x, y) ↦ (H − y, x)
                return PinholeIntrinsics(fx: fy, fy: fx, cx: size.y - cy, cy: cx,
                                         size: SIMD2(size.y, size.x))
            case .counterClockwise90:
                // (x, y) ↦ (y, W − x)
                return PinholeIntrinsics(fx: fy, fy: fx, cx: cy, cy: size.x - cx,
                                         size: SIMD2(size.y, size.x))
            }
        }
    }

    // MARK: - EXIF orientation

    /// The quarter-turn an EXIF orientation tag applies to the stored pixels to produce
    /// the displayed image — which is the image PanoKit actually decodes.
    ///
    /// Mirrored tags (2/4/5/7) cannot come off a rear camera and are folded onto their
    /// unmirrored twin: a mirrored `SourceCamera` is not representable (the rotation
    /// would have determinant −1), so pretending is strictly better than lying.
    enum QuarterTurn: Sendable, Equatable {
        case none, clockwise90, half, counterClockwise90

        init(exifOrientation: UInt32) {
            switch exifOrientation {
            case 3, 4: self = .half
            case 5, 8: self = .counterClockwise90
            case 6, 7: self = .clockwise90
            default:   self = .none          // 1, 2, and anything unrecognised
            }
        }

        /// The displayed camera axes expressed in the stored image's camera basis, so
        /// `R_stored · matrix` is the camera→world rotation of the displayed image.
        var matrix: simd_float3x3 {
            switch self {
            case .none:
                return matrix_identity_float3x3
            case .clockwise90:
                // display-x = −stored-y, display-y = +stored-x
                return simd_float3x3(columns: (SIMD3(0, -1, 0), SIMD3(1, 0, 0), SIMD3(0, 0, 1)))
            case .half:
                return simd_float3x3(columns: (SIMD3(-1, 0, 0), SIMD3(0, -1, 0), SIMD3(0, 0, 1)))
            case .counterClockwise90:
                // display-x = +stored-y, display-y = −stored-x
                return simd_float3x3(columns: (SIMD3(0, 1, 0), SIMD3(-1, 0, 0), SIMD3(0, 0, 1)))
            }
        }
    }

    // MARK: - Assembly

    /// Build the `SourceCamera` for one delivered frame.
    ///
    /// - Parameters:
    ///   - openCVCameraToWorld: camera→world rotation of the **stored** image, already in
    ///     the OpenCV basis (see `openCVRotation(fromARKit…)`).
    ///   - intrinsics: the measured pinhole model, in whatever resolution the measurement
    ///     refers to (ARKit's video `imageResolution`, an `AVCameraCalibrationData`
    ///     reference size, or a FOV-derived model at the still's own size).
    ///   - storedPixelSize: the delivered file's **stored** pixel dimensions
    ///     (`kCGImagePropertyPixelWidth/Height` — before orientation is applied).
    ///   - exifOrientation: the file's `kCGImagePropertyOrientation`.
    ///   - gravity: unit "down" in the **same world frame** as the rotation, or nil.
    ///   - radialDistortion: measured Brown–Conrady (k1, k2), or nil for "unknown".
    ///     Never fabricate these — the engine estimates a shared k1 when nobody measures one.
    static func sourceCamera(openCVCameraToWorld rotation: simd_float3x3,
                             intrinsics: PinholeIntrinsics,
                             storedPixelSize: SIMD2<Float>,
                             exifOrientation: UInt32,
                             gravity: SIMD3<Float>?,
                             radialDistortion: SIMD2<Float>? = nil) -> SourceCamera {
        let turn = QuarterTurn(exifOrientation: exifOrientation)
        let oriented = intrinsics.rescaled(to: storedPixelSize).rotated(turn)
        return SourceCamera(rotation: rotation * turn.matrix,
                            focalPx: oriented.fx,
                            aspect: oriented.fx > 0 ? oriented.fy / oriented.fx : 1,
                            principalPoint: SIMD2(oriented.cx, oriented.cy),
                            referenceSize: oriented.size,
                            radialDistortion: radialDistortion,
                            gravity: gravity)
    }

    /// A pinhole model from a horizontal field of view — the only intrinsic an
    /// `AVCaptureDevice` volunteers (`activeFormat.videoFieldOfView`). Square pixels and
    /// a centred principal point are the honest defaults when nothing better is measured.
    static func intrinsics(horizontalFieldOfViewDegrees fov: Double,
                           size: SIMD2<Float>) -> PinholeIntrinsics? {
        guard fov > 1, fov < 179, size.x > 0, size.y > 0 else { return nil }
        let f = Float(Double(size.x) / (2 * tan(fov * .pi / 360)))
        return PinholeIntrinsics(fx: f, fy: f, cx: size.x / 2, cy: size.y / 2, size: size)
    }

    // MARK: - Projection (used by tests and diagnostics)

    /// Project a world-space direction into the camera's reference image, in pixels.
    /// Returns nil when the direction is behind the camera.
    static func project(worldDirection d: SIMD3<Float>, with camera: SourceCamera) -> SIMD2<Float>? {
        let c = camera.rotation.transpose * d          // world → camera (rotation is camera→world)
        guard c.z > 1e-6 else { return nil }
        return SIMD2(camera.focalPx * c.x / c.z + camera.principalPoint.x,
                     camera.focalPx * camera.aspect * c.y / c.z + camera.principalPoint.y)
    }
}
