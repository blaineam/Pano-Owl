import Foundation
import simd

/// Gravity-referenced, ROLL-LOCKED look direction for the gyro 360 viewer.
///
/// The naive gyro path fed CoreMotion's Euler angles (pitch − 90°, yaw, roll)
/// straight into the camera, so twisting the phone — or just panning while the
/// phone wasn't perfectly upright — rotated the horizon. The fix: take the
/// attitude **quaternion** (reference frame: any `*ZVertical`, i.e. +Z = up),
/// rotate the device's back-camera axis (−Z in device coordinates) into the
/// reference frame, and read the look direction's azimuth (yaw) and elevation
/// (pitch) off that single vector. Roll — rotation *about* the look axis —
/// never enters the result, so the rendered horizon is level by construction:
/// the camera node gets euler (pitch, yaw, 0).
///
/// Conventions (matching `CMAttitude` with `.xArbitraryZVertical`):
/// - The quaternion rotates device-frame vectors into the reference frame
///   (device flat on a table, screen up ⇒ identity).
/// - Device axes: +X right, +Y toward the top edge, +Z out of the screen.
/// - Returned `yaw` increases turning LEFT (counter-clockwise from above),
///   `pitch` is +π/2 looking straight up, −π/2 straight down — exactly the
///   values SceneKit's camera euler x/y expect in the viewer.
///
/// Gimbal safety: when the camera points within ~0.06° of straight up/down the
/// look direction has no defined azimuth (its horizontal projection vanishes),
/// so `fallbackYaw` — the caller's previous yaw — is returned instead of an
/// unstable `atan2(≈0, ≈0)`. Pitch is clamped into [−π/2, +π/2] against
/// floating-point overshoot, so the result never flips past the poles.
public enum GyroLook {

    /// Minimum horizontal magnitude of the look vector below which yaw is
    /// considered undefined (≈ 0.06° from the pole).
    public static let yawSingularityEpsilon = 1e-6

    /// Roll-locked (yaw, pitch) of the device's back camera for an attitude
    /// quaternion in a Z-vertical reference frame. See type docs for frames.
    public static func yawPitch(attitude q: simd_quatd,
                                fallbackYaw: Double = 0) -> (yaw: Double, pitch: Double) {
        // Back-camera look direction in the reference frame.
        let f = q.act(SIMD3<Double>(0, 0, -1))
        let pitch = asin(max(-1, min(1, f.z)))          // elevation above the horizon
        let horizontal = (f.x * f.x + f.y * f.y).squareRoot()
        guard horizontal > yawSingularityEpsilon else {
            return (fallbackYaw, pitch)                 // pole: keep the last heading
        }
        // Device upright at zero attitude-yaw looks along +Y; positive yaw
        // (counter-clockwise from above, right-handed about +Z) swings it
        // toward −X — hence atan2(−x, y).
        return (atan2(-f.x, f.y), pitch)
    }
}
