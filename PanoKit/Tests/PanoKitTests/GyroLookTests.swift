import Testing
import Foundation
import simd
@testable import PanoViewer

/// Hermetic fixtures for the roll-locked gyro math (quaternion → yaw/pitch).
/// Frames mirror CoreMotion `.xArbitraryZVertical`: +Z up, identity = device
/// flat on its back; device axes +X right / +Y top edge / +Z out of screen.
struct GyroLookTests {

    private let halfPi = Double.pi / 2

    // Attitude builders (device→reference, composed right-to-left like CMAttitude:
    // local rotations append on the right).
    private func qx(_ a: Double) -> simd_quatd { simd_quatd(angle: a, axis: SIMD3(1, 0, 0)) }
    private func qy(_ a: Double) -> simd_quatd { simd_quatd(angle: a, axis: SIMD3(0, 1, 0)) }
    private func qz(_ a: Double) -> simd_quatd { simd_quatd(angle: a, axis: SIMD3(0, 0, 1)) }
    /// Device held up like a window (back camera at the horizon), panned by
    /// `yaw`, tilted up by `pitch`, then twisted `roll` about the LOOK axis
    /// (device z — the twist that used to rotate the rendered horizon).
    private func attitude(yaw: Double, pitch: Double, roll: Double) -> simd_quatd {
        qz(yaw) * qx(halfPi + pitch) * qz(roll)
    }

    private func wrapped(_ a: Double) -> Double {
        var r = a.truncatingRemainder(dividingBy: 2 * .pi)
        if r > .pi { r -= 2 * .pi }; if r < -.pi { r += 2 * .pi }
        return r
    }
    private func expectAngle(_ a: Double, _ b: Double, tol: Double = 1e-9,
                             _ comment: Comment? = nil,
                             sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(abs(wrapped(a - b)) < tol, comment, sourceLocation: sourceLocation)
    }

    @Test("Upright device looks at the horizon: yaw 0, pitch 0")
    func upright() {
        let look = GyroLook.yawPitch(attitude: attitude(yaw: 0, pitch: 0, roll: 0))
        expectAngle(look.yaw, 0)
        expectAngle(look.pitch, 0)
    }

    @Test("Panning maps attitude yaw straight through (wrap included)",
          arguments: [-3.0, -1.6, -0.4, 0.7, 1.5708, 2.9, 3.5, -4.0])
    func pan(yaw: Double) {
        let look = GyroLook.yawPitch(attitude: attitude(yaw: yaw, pitch: 0, roll: 0))
        expectAngle(look.yaw, yaw)
        expectAngle(look.pitch, 0)
    }

    @Test("Tilting the device up/down maps to pitch, yaw untouched",
          arguments: [-1.0, -0.5, -0.2, 0.3, 0.6, 1.2])
    func tilt(pitch: Double) {
        let look = GyroLook.yawPitch(attitude: attitude(yaw: 0.9, pitch: pitch, roll: 0))
        expectAngle(look.yaw, 0.9)
        expectAngle(look.pitch, pitch)
    }

    @Test("ROLL LOCKED: twisting about the look axis changes nothing — the horizon stays level",
          arguments: [-Double.pi / 2, -0.5, 0.25, 0.8, Double.pi])
    func rollLocked(roll: Double) {
        let reference = GyroLook.yawPitch(attitude: attitude(yaw: -0.7, pitch: 0.4, roll: 0))
        let twisted = GyroLook.yawPitch(attitude: attitude(yaw: -0.7, pitch: 0.4, roll: roll))
        expectAngle(twisted.yaw, reference.yaw, "roll \(roll) leaked into yaw")
        expectAngle(twisted.pitch, reference.pitch, "roll \(roll) leaked into pitch")
        // And the API can't tilt the horizon at all: there IS no roll output.
    }

    @Test("CoreMotion euler 'roll' (about device Y) while upright is a PAN, never a horizon tilt")
    func eulerRollIsPanWhenUpright() {
        // This is the exact coupling the old euler-based gyro path got wrong
        // (it fed attitude.roll into the camera's z euler).
        for r in [-1.2, -0.3, 0.4, 1.0] {
            let look = GyroLook.yawPitch(attitude: qx(halfPi) * qy(r))
            expectAngle(look.yaw, r, "euler-roll \(r) should pan")
            expectAngle(look.pitch, 0, "euler-roll \(r) must not pitch")
        }
    }

    @Test("Matches the old euler formula where it was right (zero roll): pitch = attitudePitch − π/2")
    func eulerEquivalenceAtZeroRoll() {
        // CMAttitude euler (ZXY): for q = qz(y)·qx(p) the old camera euler was
        // (p − π/2, y, 0). Yaw/pitch behaviour must be preserved exactly.
        for p in stride(from: 0.05, through: Double.pi - 0.05, by: 0.3) {
            for y in [-2.0, 0.0, 1.3] {
                let look = GyroLook.yawPitch(attitude: qz(y) * qx(p))
                expectAngle(look.yaw, y, tol: 1e-7)
                expectAngle(look.pitch, p - halfPi, tol: 1e-7)
            }
        }
    }

    @Test("Steep pitch with twist stays stable (no gimbal weirdness near the pole)")
    func steepPitch() {
        let e = 89.99 * .pi / 180
        for roll in [-0.9, 0.0, 0.6] {
            let look = GyroLook.yawPitch(attitude: attitude(yaw: 1.1, pitch: e, roll: roll))
            expectAngle(look.yaw, 1.1, tol: 1e-5, "yaw unstable at 89.99° (roll \(roll))")
            expectAngle(look.pitch, e, tol: 1e-7)
        }
    }

    @Test("At the exact pole yaw is undefined — the caller's last yaw is kept")
    func poleFallback() {
        let up = GyroLook.yawPitch(attitude: attitude(yaw: 0.3, pitch: halfPi, roll: 0.5),
                                   fallbackYaw: 2.2)
        expectAngle(up.yaw, 2.2)
        expectAngle(up.pitch, halfPi, tol: 1e-7)

        // Flat on its back (identity attitude) looks straight DOWN: same rule.
        let down = GyroLook.yawPitch(attitude: simd_quatd(angle: 0, axis: SIMD3(0, 0, 1)),
                                     fallbackYaw: -1.4)
        expectAngle(down.yaw, -1.4)
        expectAngle(down.pitch, -halfPi)
    }

    @Test("Pitch never overshoots the poles even with FP noise")
    func pitchClamped() {
        // A quaternion renormalised through many compositions can push the
        // look vector's z a hair past ±1 — asin must be clamped, not NaN.
        var q = attitude(yaw: 0, pitch: halfPi, roll: 0)
        for _ in 0..<2000 { q = (q * qz(0.001) * qz(-0.001)).normalized }
        let look = GyroLook.yawPitch(attitude: q, fallbackYaw: 0)
        #expect(look.pitch.isFinite)
        #expect(abs(look.pitch) <= halfPi + 1e-12)
    }
}
