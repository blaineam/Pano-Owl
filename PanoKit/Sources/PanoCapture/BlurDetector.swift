import Foundation
import CoreGraphics

/// On-device sharpness via variance of the Laplacian, computed on a small
/// grayscale thumbnail (cheap, runs per captured frame). Pairs with
/// `FrameQuality` to flag blurry captures and prompt a re-shoot.
public enum BlurDetector {

    /// Variance-of-Laplacian sharpness. Higher = sharper. Scene-relative.
    public static func sharpness(of image: CGImage, thumbSize: Int = 256) -> Double {
        let w = thumbSize, h = max(1, thumbSize * image.height / max(image.width, 1))
        var gray = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &gray, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 0 }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        var sum = 0.0, sumSq = 0.0, n = 0.0
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let c = Int(gray[y * w + x])
                let lap = Int(gray[y * w + x - 1]) + Int(gray[y * w + x + 1])
                        + Int(gray[(y - 1) * w + x]) + Int(gray[(y + 1) * w + x]) - 4 * c
                let v = Double(lap)
                sum += v; sumSq += v * v; n += 1
            }
        }
        guard n > 0 else { return 0 }
        let mean = sum / n
        return sumSq / n - mean * mean   // variance
    }

    /// Assess a frame against a rolling scene baseline (the running median/mean of
    /// recent sharp frames). Returns acceptability + confidence.
    public static func assess(_ image: CGImage, baseline: Double) -> FrameQuality {
        FrameQuality.confidence(sharpness: sharpness(of: image), baseline: baseline)
    }
}
