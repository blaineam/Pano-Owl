import Foundation
import PanoTypes

/// Apple-only alignment fast path (no C++). Uses Vision's homographic/translational
/// image registration for capture-time pre-alignment and for small image counts.
/// In Step 2+ this becomes a selectable registration backend alongside CVBridge;
/// the plan's long-term goal is to grow this until OpenCV is unneeded for common
/// cases.
public struct VisionRegistrar: Sendable {
    public init() {}

    /// Whether the Vision registration path is usable for this set. Conservative
    /// for now: small, single-row sets where homography alignment is reliable.
    public func canHandle(imageCount: Int, geometry: CaptureGeometry) -> Bool {
        imageCount >= 2 && imageCount <= 4 && geometry == .rotational
    }
}
