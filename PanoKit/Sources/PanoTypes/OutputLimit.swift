import Foundation

/// The arithmetic behind `StitchOptions.maxOutputPixels`: how far to scale a canvas so what's
/// kept of it lands just under a pixel limit. Pure, so it can be tested without an engine.
public enum OutputLimit {

    /// Aim this fraction of the way to the limit, linearly. Canvas edges round to whole pixels and
    /// auto-crop is redone on a coarse grid at each scale, so aiming at the limit itself overshoots
    /// about half the time and costs another pass.
    static let aim = 0.998

    /// Linear factor (< 1) that brings a `width` × `height` canvas under `limit` pixels,
    /// or 1 when it already fits.
    public static func factor(width: Int, height: Int, limit: Int) -> Double {
        let area = Double(width) * Double(height)
        guard limit > 0, area > Double(limit) else { return 1 }
        return (Double(limit) / area).squareRoot() * aim
    }

    /// The last resort when rescaling still lands a few rows over: drop them evenly from the top
    /// and bottom. The width is never touched, because a full 360° panorama has to keep its wrap.
    public static func trim(_ rect: (x: Int, y: Int, w: Int, h: Int), limit: Int)
        -> (x: Int, y: Int, w: Int, h: Int) {
        guard limit > 0, rect.w > 0, rect.w * rect.h > limit else { return rect }
        let h = max(1, limit / rect.w)
        return (rect.x, rect.y + (rect.h - h) / 2, rect.w, h)
    }

    /// Longest side to decode source frames at once the canvas has been scaled by `scale`, or `nil`
    /// to leave them alone.
    ///
    /// The compositor samples each source with a plain bilinear tap, which skips pixels when a
    /// frame is shrunk to much less than its own size and turns fine texture into shimmer. ImageIO's
    /// reduced-size decode averages properly, so a strongly reduced canvas reads smaller frames
    /// instead. A little above 1:1 keeps the result crisp.
    public static func sourceLongSide(current: Int, scale: Double, minimum: Int) -> Int? {
        guard scale > 0, scale <= 0.75 else { return nil }
        let target = max(minimum, Int((Double(current) * scale * 1.15).rounded(.up)))
        return target < current ? target : nil
    }
}
