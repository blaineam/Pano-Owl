import Foundation
import CoreImage
import CoreGraphics

/// Non-destructive geometric corrections for a stitched panorama: straighten
/// (level the horizon), free corner-pin perspective ("drag the preview to shape
/// it", Pano-Stitcher style), and an adjustable inset crop. Pure Core Image →
/// runs the same on iOS/macOS and is unit-testable.
public struct PanoCorrection: Sendable, Equatable {

    /// Straighten/level angle in radians.
    public var straightenRadians: Float = 0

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
        straightenRadians == 0 && cornerOffsets.allSatisfy { $0 == .zero }
            && cropLeft == 0 && cropTop == 0 && cropRight == 0 && cropBottom == 0
    }

    /// Apply the correction, returning an origin-normalized CIImage.
    public func apply(to input: CIImage) -> CIImage {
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

        let e = ci.extent
        let l = e.width * cropLeft, r = e.width * cropRight
        let t = e.height * cropTop, b = e.height * cropBottom
        let rect = CGRect(x: e.minX + l, y: e.minY + b,
                          width: max(1, e.width - l - r), height: max(1, e.height - t - b))
        ci = ci.cropped(to: rect)
        return ci.transformed(by: CGAffineTransform(translationX: -ci.extent.minX, y: -ci.extent.minY))
    }
}
