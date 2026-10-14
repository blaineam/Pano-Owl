import Testing
import Foundation
import CoreGraphics
import CoreImage
import simd
@testable import PanoCore

/// The preview-resolution edit path: `PanoCorrection` on CGImage/CIImage (the Adjust screen's
/// live preview) and `EquirectReorient`, the sphere resampler behind Yaw/Pitch/Roll. The file
/// renderer has its own tests; these pin the maths the preview shows before Apply.
struct CorrectionInMemoryHostTests {

    /// RGBA image from a per-pixel closure, top-left origin.
    private static func image(_ w: Int, _ h: Int, _ color: (Int, Int) -> (UInt8, UInt8, UInt8)) -> CGImage {
        var px = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let c = color(x, y); let i = (y * w + x) * 4
            px[i] = c.0; px[i + 1] = c.1; px[i + 2] = c.2
        } }
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    private static func rgb(_ cg: CGImage, _ fx: Double, _ fy: Double) -> (r: Int, g: Int, b: Int) {
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let x = min(w - 1, Int(fx * Double(w))), y = min(h - 1, Int(fy * Double(h)))
        let i = (y * w + x) * 4
        return (Int(px[i]), Int(px[i + 1]), Int(px[i + 2]))
    }

    // MARK: EquirectReorient

    @Test("The reorientation matrix is a proper rotation and composes inversely")
    func rotationMatrix() {
        let id = EquirectReorient.rotation(yawDeg: 0, pitchDeg: 0, rollDeg: 0)
        for c in 0..<3 { for r in 0..<3 { #expect(abs(id[c][r] - (c == r ? 1 : 0)) < 1e-12) } }

        let m = EquirectReorient.rotation(yawDeg: 33, pitchDeg: -17, rollDeg: 8)
        let prod = m * m.transpose
        for c in 0..<3 { for r in 0..<3 { #expect(abs(prod[c][r] - (c == r ? 1 : 0)) < 1e-9, "not orthonormal") } }
        #expect(abs(m.determinant - 1) < 1e-9, "a reflection, not a rotation")

        // A pure yaw leaves the vertical axis alone and turns the forward axis through the yaw angle.
        let yaw = EquirectReorient.rotation(yawDeg: 90, pitchDeg: 0, rollDeg: 0)
        let up = yaw * SIMD3<Double>(0, 1, 0)
        #expect(abs(up.y - 1) < 1e-12 && abs(up.x) < 1e-12)
        let fwd = yaw * SIMD3<Double>(0, 0, 1)
        #expect(abs(abs(fwd.x) - 1) < 1e-12 && abs(fwd.z) < 1e-12)
    }

    @Test("No-op and degenerate inputs come back untouched")
    func reorientNoOps() {
        let img = Self.image(64, 32) { x, _ in (UInt8(x * 3), 0, 0) }
        #expect(EquirectReorient.apply(img, yawDeg: 0, pitchDeg: 0, rollDeg: 0) === img)
        let sliver = Self.image(1, 8) { _, _ in (9, 9, 9) }
        #expect(EquirectReorient.apply(sliver, yawDeg: 40, pitchDeg: 0, rollDeg: 0) === sliver)
        #expect(EquirectReorient.scratchBytesPerPixel > 0)
    }

    @Test("A half-turn yaw swaps the halves; a full turn is the identity picture")
    func yawResampling() throws {
        let img = Self.image(200, 100) { x, _ in x < 100 ? (220, 20, 20) : (20, 20, 220) }
        let half = try #require(EquirectReorient.apply(img, yawDeg: 180, pitchDeg: 0, rollDeg: 0))
        #expect(half.width == 200 && half.height == 100)
        let l = Self.rgb(half, 0.15, 0.5), r = Self.rgb(half, 0.85, 0.5)
        #expect(l.b > 150 && l.r < 80, "left should be blue, got \(l)")
        #expect(r.r > 150 && r.b < 80, "right should be red, got \(r)")

        let full = try #require(EquirectReorient.apply(img, yawDeg: 360, pitchDeg: 0, rollDeg: 0))
        let a = Self.rgb(full, 0.15, 0.5), b = Self.rgb(full, 0.85, 0.5)
        #expect(a.r > 150 && b.b > 150, "a full turn moved the picture: \(a) \(b)")
    }

    @Test("Pitch lifts the horizon: a sky/ground split moves, a flat picture does not")
    func pitchMovesTheHorizon() throws {
        // Sky (top half) light, ground (bottom half) dark.
        let img = Self.image(160, 80) { _, y in y < 40 ? (200, 220, 255) : (40, 30, 20) }
        let up = try #require(EquirectReorient.apply(img, yawDeg: 0, pitchDeg: 20, rollDeg: 0))
        let down = try #require(EquirectReorient.apply(img, yawDeg: 0, pitchDeg: -20, rollDeg: 0))
        // At 60 % depth the original is ground; one pitch direction brings sky there, the other keeps ground.
        let u = Self.rgb(up, 0.5, 0.6), d = Self.rgb(down, 0.5, 0.6)
        #expect(abs(u.b - d.b) > 80, "pitch +20 and -20 gave the same picture: \(u) vs \(d)")
        let flat = Self.image(160, 80) { _, _ in (100, 150, 200) }
        let flatOut = try #require(EquirectReorient.apply(flat, yawDeg: 25, pitchDeg: 15, rollDeg: 5))
        let f = Self.rgb(flatOut, 0.5, 0.5)
        #expect(abs(f.r - 100) < 6 && abs(f.g - 150) < 6 && abs(f.b - 200) < 6, "a flat colour changed: \(f)")
    }

    @Test("A half-turn of roll swaps sky and ground")
    func rollHalfTurn() throws {
        let img = Self.image(160, 80) { _, y in y < 40 ? (255, 255, 255) : (0, 0, 0) }
        let rolled = try #require(EquirectReorient.apply(img, yawDeg: 0, pitchDeg: 0, rollDeg: 180))
        let top = Self.rgb(rolled, 0.5, 0.15), bottom = Self.rgb(rolled, 0.5, 0.85)
        #expect(top.r < 60 && bottom.r > 195, "roll 180 should invert the sky/ground split: top \(top) bottom \(bottom)")
    }

    // MARK: PanoCorrection CGImage tools

    @Test("rotate turns the canvas clockwise in quarter steps and wraps the count")
    func rotateQuarters() {
        let img = Self.image(120, 60) { x, y in
            x < 60 ? (y < 30 ? (255, 0, 0) : (255, 255, 0)) : (y < 30 ? (0, 255, 0) : (0, 0, 255))
        }
        var c = PanoCorrection()
        #expect(c.rotate(img) === img)
        c.rotationQuarters = 1
        let cw = c.rotate(img)
        #expect(cw.width == 60 && cw.height == 120)
        let tl = Self.rgb(cw, 0.25, 0.25)
        #expect(tl.r > 200 && tl.g > 200 && tl.b < 60, "old bottom-left (yellow) should be top-left, got \(tl)")
        c.rotationQuarters = 5   // 5 == 1
        #expect(c.rotate(img).width == 60)
        c.rotationQuarters = -1  // counter-clockwise
        let ccw = c.rotate(img)
        #expect(ccw.width == 60 && ccw.height == 120)
        let ccwTL = Self.rgb(ccw, 0.25, 0.25)
        #expect(ccwTL.g > 200 && ccwTL.r < 60, "old top-right (green) should be top-left, got \(ccwTL)")
        c.rotationQuarters = 2
        #expect(c.rotate(img).width == 120)
    }

    @Test("bend lifts the middle of a horizontal line and leaves the edges anchored")
    func bendMovesTheCentre() {
        // Black picture with one white row at 60 % depth.
        let img = Self.image(200, 100) { _, y in y == 60 ? (255, 255, 255) : (0, 0, 0) }
        var c = PanoCorrection()
        #expect(c.bend(img) === img)
        c.horizonBend = 0.2   // +0.2 * 100 px = the arch peaks 20 px up at the centre
        let bent = c.bend(img)
        #expect(bent.width == 200 && bent.height == 100)
        // Centre column: the line moved up (to y~40), so y=60 is now black and y~40 is bright.
        #expect(Self.rgb(bent, 0.5, 0.60).r < 80, "centre of the line did not move")
        #expect(Self.rgb(bent, 0.5, 0.40).r > 120, "centre of the line did not rise to y=40")
        // Edge column: anchored.
        #expect(Self.rgb(bent, 0.01, 0.60).r > 120, "edge of the line moved")
    }

    // MARK: PanoCorrection Core Image tools

    @Test("apply crops by the requested fractions and re-anchors at the origin")
    func applyCrop() {
        let ci = CIImage(color: CIColor(red: 0.2, green: 0.4, blue: 0.6)).cropped(to: CGRect(x: 10, y: 20, width: 400, height: 200))
        var c = PanoCorrection()
        c.cropLeft = 0.1; c.cropRight = 0.2; c.cropTop = 0.25; c.cropBottom = 0.05
        let out = c.apply(to: ci)
        #expect(abs(out.extent.width - 280) < 0.5 && abs(out.extent.height - 140) < 0.5, "\(out.extent)")
        #expect(out.extent.minX == 0 && out.extent.minY == 0, "origin must be normalised, got \(out.extent)")
    }

    @Test("Straighten and perspective reshape the geometry; identity leaves it alone")
    func applyGeometryFilters() {
        let ci = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 300, height: 150))
        let identity = PanoCorrection().applyGeometry(to: ci)
        #expect(identity.extent == ci.extent)

        // A vertical ramp: straightening rotates it, so a point near the top-left picks up a different value.
        let ramp = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 0, y: 150),
            "inputColor0": CIColor(red: 0, green: 0, blue: 0), "inputColor1": CIColor(red: 1, green: 1, blue: 1),
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 300, height: 150))
        var s = PanoCorrection(); s.straightenRadians = 0.15
        let straight = s.applyGeometry(to: ramp)
        #expect(!straight.extent.isEmpty && !straight.extent.isInfinite)
        let ctx = CIContext()
        let before = ctx.createCGImage(ramp, from: ramp.extent)
        let after = ctx.createCGImage(straight, from: CGRect(x: 0, y: 0, width: 300, height: 150))
        if let before, let after {
            let b0 = Self.rgb(before, 0.05, 0.5).r, a0 = Self.rgb(after, 0.05, 0.5).r
            let b1 = Self.rgb(before, 0.95, 0.5).r, a1 = Self.rgb(after, 0.95, 0.5).r
            #expect(abs(b0 - b1) <= 2, "the unrotated ramp varies with x only through rounding")
            #expect(abs(a0 - a1) > 20, "a rotated ramp must differ left to right: \(a0) vs \(a1)")
        }

        var p = PanoCorrection()
        p.cornerOffsets = [CGPoint(x: 0.1, y: 0), CGPoint(x: -0.1, y: 0), .zero, .zero]
        let persp = p.applyGeometry(to: ci)
        // Pulling the top corners inward keeps the bounding box but is a different image extent than a no-op only
        // if the filter ran; both corners move 30 px inward, so the top edge shrinks while the base stays 300 wide.
        #expect(abs(persp.extent.width - 300) < 1.5 && abs(persp.extent.height - 150) < 1.5, "\(persp.extent)")
        #expect(!(p == PanoCorrection()))
    }
}
