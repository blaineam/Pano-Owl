import Foundation
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Extracts clean, well-spaced keyframes from a video for video-to-panorama.
/// Oversamples the timeline, scores each candidate's sharpness, and keeps the
/// sharpest frame in each window so motion-blurred frames are skipped.
public struct VideoFrameExtractor: Sendable {

    public init() {}

    public enum ExtractError: Error { case noVideoTrack, generationFailed }

    /// - Parameters:
    ///   - url: source video.
    ///   - directory: where extracted JPEGs are written.
    ///   - maxFrames: target number of keyframes (more overlap → better stitch).
    /// - Returns: URLs of the chosen frames, in time order.
    public func extractFrames(from url: URL, into directory: URL, maxFrames: Int = 16) async throws -> [URL] {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        guard duration.seconds > 0 else { throw ExtractError.noVideoTrack }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        // Bound per-frame decode. A multi-frame stitch's resolution comes from frame
        // count × overlap, not 4K per frame — capping here keeps the warped footprints
        // (held in RAM) small enough to avoid a memory jetsam on a video pano.
        generator.maximumSize = CGSize(width: 2560, height: 2560)

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // STREAM the timeline: oversample 2×, but only ever hold the two frames of
        // the current window in memory — score them, write the sharper to disk, and
        // release both before advancing. (Holding all candidate 4K frames at once
        // is a multi-GB OOM on a 4K source.)
        let candidateCount = max(2, maxFrames * 2)
        func timeAt(_ i: Int) -> CMTime {
            CMTime(seconds: duration.seconds * Double(i) / Double(candidateCount - 1), preferredTimescale: 600)
        }
        func frame(_ i: Int) async -> (img: CGImage, sharp: Double)? {
            guard let cg = try? await generator.image(at: timeAt(i)).image else { return nil }
            return (cg, BlurDetector.sharpness(of: cg))
        }

        var urls: [URL] = []
        var i = 0
        while i < candidateCount, urls.count < maxFrames {
            // Pick the sharper of this window's two candidates.
            let a = await frame(i)
            let b = (i + 1 < candidateCount) ? await frame(i + 1) : nil
            let pick: CGImage?
            switch (a, b) {
            case let (a?, b?): pick = a.sharp >= b.sharp ? a.img : b.img
            case let (a?, nil): pick = a.img
            case let (nil, b?): pick = b.img
            default: pick = nil
            }
            if let pick {
                let out = directory.appendingPathComponent(String(format: "vframe-%03d.jpg", urls.count))
                if let dst = CGImageDestinationCreateWithURL(out as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                    CGImageDestinationAddImage(dst, pick, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
                    if CGImageDestinationFinalize(dst) { urls.append(out) }
                }
            }
            i += 2
        }
        guard !urls.isEmpty else { throw ExtractError.generationFailed }
        return urls
    }
}
