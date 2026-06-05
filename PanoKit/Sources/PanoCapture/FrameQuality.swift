import Foundation

/// Per-frame quality assessment used to flag blurry / bad captures and guide the
/// user back to re-shoot a cell. The GPU score (variance of Laplacian) is wired
/// to PanoMetal's `laplacian_response` kernel in Step 4; this type is the result.
public struct FrameQuality: Sendable, Equatable {
    /// Variance-of-Laplacian sharpness. Higher = sharper. Scene-relative.
    public let sharpness: Double
    /// Normalized 0…1 confidence the frame is usable.
    public let confidence: Double
    public var isAcceptable: Bool { confidence >= 0.5 }

    public init(sharpness: Double, confidence: Double) {
        self.sharpness = sharpness
        self.confidence = confidence
    }

    /// Map a raw sharpness score to confidence against a rolling scene baseline.
    public static func confidence(sharpness: Double, baseline: Double) -> FrameQuality {
        guard baseline > 0 else { return FrameQuality(sharpness: sharpness, confidence: 1) }
        let ratio = sharpness / baseline
        let c = max(0, min(1, (ratio - 0.4) / 0.6)) // <40% of baseline → unusable
        return FrameQuality(sharpness: sharpness, confidence: c)
    }
}
