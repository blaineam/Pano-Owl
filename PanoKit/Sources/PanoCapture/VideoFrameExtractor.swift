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
    public func extractFrames(from url: URL, into directory: URL, maxFrames: Int = 24) async throws -> [URL] {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        guard duration.seconds > 0 else { throw ExtractError.noVideoTrack }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = CGSize(width: 4032, height: 4032)   // bound decode

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // Oversample 2× then keep the sharper of each adjacent pair.
        let candidateCount = max(2, maxFrames * 2)
        var scored: [(time: Double, image: CGImage, sharp: Double)] = []
        for i in 0..<candidateCount {
            let t = duration.seconds * Double(i) / Double(candidateCount - 1)
            let time = CMTime(seconds: t, preferredTimescale: 600)
            guard let cg = try? await generator.image(at: time).image else { continue }
            scored.append((t, cg, BlurDetector.sharpness(of: cg)))
        }
        guard !scored.isEmpty else { throw ExtractError.generationFailed }

        // Greedy: walk windows of 2, keep the sharper, up to maxFrames.
        var chosen: [(time: Double, image: CGImage)] = []
        var i = 0
        while i < scored.count, chosen.count < maxFrames {
            let a = scored[i]
            if i + 1 < scored.count {
                let b = scored[i + 1]
                chosen.append(a.sharp >= b.sharp ? (a.time, a.image) : (b.time, b.image))
                i += 2
            } else {
                chosen.append((a.time, a.image)); i += 1
            }
        }

        return try chosen.enumerated().map { idx, frame in
            let out = directory.appendingPathComponent(String(format: "vframe-%03d.jpg", idx))
            guard let dst = CGImageDestinationCreateWithURL(out as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw ExtractError.generationFailed
            }
            CGImageDestinationAddImage(dst, frame.image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
            guard CGImageDestinationFinalize(dst) else { throw ExtractError.generationFailed }
            return out
        }
    }
}
