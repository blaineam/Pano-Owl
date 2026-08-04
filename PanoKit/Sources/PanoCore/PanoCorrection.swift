import Foundation
import CoreImage
import CoreGraphics

/// Non-destructive geometric corrections for a stitched panorama: straighten
/// (level the horizon), free corner-pin perspective ("drag the preview to shape
/// it", Pano-Stitcher style), and an adjustable inset crop. Pure Core Image →
/// runs the same on iOS/macOS and is unit-testable.
/// **On the stage-at-a-time methods below** (`rotate`, `reorient`, `bend`,
/// `applyGeometry`, `apply`). Nothing in the app runs the chain this way any more:
/// each stage realises a full canvas, and the sum measured 16.3 B/px — 3788 MB on a
/// 232 MP panorama, which is the Apply crash. `CorrectionGeometry` composes all of it
/// into a single closed-form inverse map and `CorrectionRenderer` evaluates that band
/// by band at a measured 0.02 B/px.
///
/// They are kept because they are the **reference implementation**: the composed map
/// is only trustworthy insofar as it reproduces them, and `CorrectionGeometryTests`
/// checks it stage by stage against exactly these — including against Core Image's own
/// `CIStraightenFilter` and `CIPerspectiveTransform` semantics, which is the part no
/// amount of re-reading the derivation would have settled.
public struct PanoCorrection: Sendable, Equatable {

    /// Whole-image rotation in 90° clockwise steps (0–3) — fixes an upside-down or
    /// sideways panorama. Applied before everything else.
    public var rotationQuarters: Int = 0

    /// Straighten/level angle in radians.
    public var straightenRadians: Float = 0

    /// Horizon bend: vertical displacement following a smooth arch across the
    /// width, as a signed fraction of image height (≈ -0.3…0.3). Positive bows the
    /// horizon up at the center, negative bows it down — for taming, or adding,
    /// the curve a wide pano puts on a level horizon. 0 = no bend.
    public var horizonBend: Float = 0

    /// Where the arch peaks across the width, 0…1 (0.5 = center), so the bend can
    /// be aimed at the actual horizon feature rather than the geometric middle.
    public var horizonBendCenter: Float = 0.5

    /// Equirectangular reorientation (degrees) — only meaningful for 360 panoramas.
    /// Yaw spins / sets north, pitch lifts the horizon, roll levels a tilted horizon.
    /// Resamples the viewing sphere (see `EquirectReorient`), unlike the flat tools.
    public var reorientYaw: Double = 0
    public var reorientPitch: Double = 0
    public var reorientRoll: Double = 0

    /// Per-corner pull, normalized to image size, in (TL, TR, BR, BL) order.
    /// +x pulls right, +y pulls up (image space). Zero = no perspective change.
    public var cornerOffsets: [CGPoint] = [.zero, .zero, .zero, .zero]

    /// Inset crop as fractions of the (corrected) image, each 0…~0.45.
    public var cropLeft: Double = 0
    public var cropTop: Double = 0
    public var cropRight: Double = 0
    public var cropBottom: Double = 0

    public init() {}

    public var isIdentity: Bool {
        rotationQuarters % 4 == 0 && straightenRadians == 0 && horizonBend == 0
            && cornerOffsets.allSatisfy { $0 == .zero }
            && cropLeft == 0 && cropTop == 0 && cropRight == 0 && cropBottom == 0
            && reorientYaw == 0 && reorientPitch == 0 && reorientRoll == 0
    }

    /// True when the **Core Image** half of the chain (straighten · perspective · crop)
    /// would actually change anything. The CoreGraphics half (rotate · reorient · bend)
    /// already produces a finished CGImage, so when this is false the caller can return
    /// it directly instead of pushing the whole canvas through `CIContext.createCGImage`
    /// — which at 232 MP is another full-canvas allocation for a no-op. A reorient-only
    /// edit (the default mode for a 360) hits this path.
    public var needsCoreImageStage: Bool {
        straightenRadians != 0 || cornerOffsets.contains { $0 != .zero }
            || cropLeft != 0 || cropTop != 0 || cropRight != 0 || cropBottom != 0
    }

    /// Rotate the image by `rotationQuarters` × 90° clockwise (CoreGraphics
    /// draw+makeImage keeps orientation consistent). No-op at 0.
    public func rotate(_ cg: CGImage) -> CGImage {
        let q = ((rotationQuarters % 4) + 4) % 4
        guard q != 0 else { return cg }
        let w = cg.width, h = cg.height
        let (nw, nh) = (q % 2 == 0) ? (w, h) : (h, w)
        guard let ctx = CGContext(data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return cg }
        ctx.translateBy(x: CGFloat(nw) / 2, y: CGFloat(nh) / 2)
        ctx.rotate(by: -Double(q) * .pi / 2)   // clockwise
        ctx.translateBy(x: -CGFloat(w) / 2, y: -CGFloat(h) / 2)
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? cg
    }

    /// Apply the equirectangular reorientation to a CGImage (360 panos only). No-op
    /// when there's no reorientation. Runs before the flat correction chain.
    public func reorient(_ cg: CGImage) -> CGImage {
        EquirectReorient.apply(cg, yawDeg: reorientYaw, pitchDeg: reorientPitch, rollDeg: reorientRoll) ?? cg
    }

    /// Vertical displacement (in pixels, +up) of the horizon arch at normalized
    /// x = `t` (0…1) for an image `height` px tall. Raised-cosine hump centered at
    /// `horizonBendCenter`, pinned to 0 a half-width away so edges stay anchored.
    public func bendDisplacement(at t: Double, height: Double) -> Double {
        guard horizonBend != 0 else { return 0 }
        let dist = min(1.0, abs(t - Double(horizonBendCenter)) / 0.5)
        let hump = 0.5 * (1 + cos(.pi * dist))          // 1 at center → 0 at edges
        return Double(horizonBend) * height * hump
    }

    /// Apply the horizon bend to a CGImage (pure CoreGraphics so it composes before
    /// the Core Image chain and unit-tests without a GPU). Each thin vertical strip
    /// is shifted by `bendDisplacement`, approximating output(x,y)=input(x,y−d(x)).
    /// Returns the input unchanged when there's no bend.
    public func bend(_ cg: CGImage) -> CGImage {
        guard horizonBend != 0 else { return cg }
        let w = cg.width, h = cg.height
        guard w > 1, h > 1,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return cg }
        ctx.interpolationQuality = .high
        let strips = min(w, 256)
        for s in 0..<strips {
            let x0 = s * w / strips
            let x1 = (s + 1) * w / strips
            let cx = (Double(x0) + Double(x1)) / 2
            let d = bendDisplacement(at: cx / Double(w), height: Double(h))
            ctx.saveGState()
            ctx.clip(to: CGRect(x: x0, y: 0, width: max(1, x1 - x0), height: h))
            ctx.draw(cg, in: CGRect(x: 0, y: d, width: Double(w), height: Double(h)))   // +d = up
            ctx.restoreGState()
        }
        return ctx.makeImage() ?? cg
    }

    /// Apply the correction, returning an origin-normalized CIImage.
    public func apply(to input: CIImage) -> CIImage {
        var ci = applyGeometry(to: input)
        let e = ci.extent
        let l = e.width * cropLeft, r = e.width * cropRight
        let t = e.height * cropTop, b = e.height * cropBottom
        let rect = CGRect(x: e.minX + l, y: e.minY + b,
                          width: max(1, e.width - l - r), height: max(1, e.height - t - b))
        ci = ci.cropped(to: rect)
        return ci.transformed(by: CGAffineTransform(translationX: -ci.extent.minX, y: -ci.extent.minY))
    }

    /// Straighten + perspective only (no crop) — the geometry whose valid-pixel
    /// region the auto-inscribe crop measures.
    public func applyGeometry(to input: CIImage) -> CIImage {
        var ci = input

        if straightenRadians != 0 {
            ci = ci.applyingFilter("CIStraightenFilter", parameters: [kCIInputAngleKey: straightenRadians])
        }

        if cornerOffsets.contains(where: { $0 != .zero }) {
            let e = ci.extent
            let w = e.width, h = e.height
            func corner(_ base: CGPoint, _ off: CGPoint) -> CIVector {
                CIVector(x: base.x + off.x * w, y: base.y + off.y * h)
            }
            ci = ci.applyingFilter("CIPerspectiveTransform", parameters: [
                "inputTopLeft": corner(CGPoint(x: e.minX, y: e.maxY), cornerOffsets[0]),
                "inputTopRight": corner(CGPoint(x: e.maxX, y: e.maxY), cornerOffsets[1]),
                "inputBottomRight": corner(CGPoint(x: e.maxX, y: e.minY), cornerOffsets[2]),
                "inputBottomLeft": corner(CGPoint(x: e.minX, y: e.minY), cornerOffsets[3]),
            ])
        }
        return ci
    }
}
