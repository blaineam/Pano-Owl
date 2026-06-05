import Testing
import Foundation
import AVFoundation
import CoreGraphics
import CoreVideo
@testable import PanoCapture

struct VideoExtractorTests {

    @Test("Extracts a bounded set of frames from a video (streaming, no hold-all)")
    func extractsFrames() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let movie = dir.appendingPathComponent("clip.mov")
        try await Self.writeTestVideo(to: movie, frames: 20, size: 320)

        let urls = try await VideoFrameExtractor().extractFrames(from: movie, into: dir.appendingPathComponent("frames"), maxFrames: 6)
        #expect(urls.count >= 2 && urls.count <= 6, "got \(urls.count) frames")
        for u in urls { #expect(FileManager.default.fileExists(atPath: u.path)) }
    }

    /// Write a short H.264 clip with distinct per-frame content (varying detail so
    /// the sharpness pick has something to choose between).
    static func writeTestVideo(to url: URL, frames: Int, size: Int) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: size, AVVideoHeightKey: size,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        var seed: UInt64 = 0x2545F4914F6CDD1D
        func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1; return Double(seed >> 11) / Double(UInt64(1) << 53) }

        for i in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, size, size, kCVPixelFormatType_32ARGB, nil, &pb)
            guard let buffer = pb else { continue }
            CVPixelBufferLockBaseAddress(buffer, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: size, height: size,
                                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
            ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.15, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
            for _ in 0..<(20 + i * 2) {   // more detail in later frames
                ctx.setFillColor(CGColor(red: rnd(), green: rnd(), blue: rnd(), alpha: 1))
                ctx.fill(CGRect(x: rnd() * Double(size), y: rnd() * Double(size), width: 14, height: 14))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 10))
        }
        input.markAsFinished()
        await writer.finishWriting()
    }
}
