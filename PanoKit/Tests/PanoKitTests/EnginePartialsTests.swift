import Testing
import Foundation
import AVFoundation
import CoreGraphics
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
@testable import PanoCore
@testable import PanoCapture
import PanoViewer

/// Engine behaviours that had only a single smoke test each: HDR exposure fusion's
/// output depth and input guard, the multi-panorama split's handling of a frame that
/// belongs to neither scene, the video extractor's sharpest-of-window pick, and the
/// viewer model's defaults.
struct HDRFuseOutputTests {

    static func brackets(in dir: URL) throws -> [URL] {
        try [0.3, 1.0, 2.2].enumerated().map { (i, gain) -> URL in
            let u = dir.appendingPathComponent("b\(i).png")
            try HDRTests.write(HDRTests.exposure(gain: gain), u)
            return u
        }
    }

    static func depth(_ url: URL) -> Int? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        return p[kCGImagePropertyDepth] as? Int
    }

    static func type(_ url: URL) -> String? {
        CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceGetType($0) as String? }
    }

    @Test("A 3-bracket fuse at .sixteen writes a 16-bit PNG")
    func sixteenBitFuse() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try await engine.fuseExposures(try Self.brackets(in: dir).map { PanoSourceImage(url: $0) },
                                               outputDirectory: dir.appendingPathComponent("out"),
                                               bitDepth: .sixteen)
        #expect(r.bitDepth == .sixteen)
        #expect(r.outputURL.pathExtension == "png")
        #expect(Self.type(r.outputURL) == UTType.png.identifier)
        #expect(Self.depth(r.outputURL) == 16, "HDR fuse lost its 16-bit depth: \(String(describing: Self.depth(r.outputURL)))")
        #expect(r.sourceImageIndices == [0, 1, 2])
    }

    @Test("An 8-bit fuse writes an 8-bit HEIC")
    func eightBitFuse() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try await engine.fuseExposures(try Self.brackets(in: dir).map { PanoSourceImage(url: $0) },
                                               outputDirectory: dir.appendingPathComponent("out"),
                                               bitDepth: .eight)
        #expect(Self.type(r.outputURL) == UTType.heic.identifier)
        #expect(Self.depth(r.outputURL) == 8)
    }

    @Test("A 10-bit fuse writes a 10-bit HEIF")
    func tenBitFuse() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try await engine.fuseExposures(try Self.brackets(in: dir).map { PanoSourceImage(url: $0) },
                                               outputDirectory: dir.appendingPathComponent("out"),
                                               bitDepth: .ten)
        #expect(Self.type(r.outputURL) == UTType.heic.identifier)
        #expect(Self.depth(r.outputURL) == 10, "10-bit fuse wrote depth \(String(describing: Self.depth(r.outputURL)))")
    }

    @Test("Fewer than two exposures is rejected before any GPU work")
    func singleExposureRejected() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let one = try Self.brackets(in: dir).prefix(1).map { PanoSourceImage(url: $0) }
        await #expect(throws: PanoError.self) {
            _ = try await engine.fuseExposures(Array(one), outputDirectory: dir.appendingPathComponent("out"),
                                               bitDepth: .sixteen)
        }
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("out").path),
                "a rejected fuse must not leave an output folder behind")
    }
}

struct MultiPanoLoneFrameTests {

    @Test("A frame matching neither scene is dropped; both scenes still come back")
    func loneFrameDropped() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        func halves(_ seed: UInt64, _ tag: String) throws -> (urls: [URL], full: CGImage) {
            let full = SyntheticStitchTests.makeTexturedImage(width: 800, height: 360, seedValue: seed)
            let l = SyntheticStitchTests.crop(full, CGRect(x: 0, y: 0, width: 500, height: 360))
            let r = SyntheticStitchTests.crop(full, CGRect(x: 300, y: 0, width: 500, height: 360))
            let lu = dir.appendingPathComponent("\(tag)-l.png"), ru = dir.appendingPathComponent("\(tag)-r.png")
            try SyntheticStitchTests.writePNG(l, to: lu); try SyntheticStitchTests.writePNG(r, to: ru)
            return ([lu, ru], full)
        }
        let a = try halves(0x1111_2222_3333_4444, "A")
        let b = try halves(0xAAAA_BBBB_CCCC_DDDD, "B")
        // A third, unrelated scene contributes a single frame — nothing to pair with.
        let loneImage = SyntheticStitchTests.makeTexturedImage(width: 500, height: 360, seedValue: 0x5151_7272_9393_0404)
        let lone = dir.appendingPathComponent("lone.png")
        try SyntheticStitchTests.writePNG(loneImage, to: lone)

        let mixed = [a.urls[0], lone, b.urls[0], a.urls[1], b.urls[1]]
        let request = StitchRequest(
            images: mixed.map { PanoSourceImage(url: $0) },
            options: StitchOptions(projection: .planar, geometry: .planar, bitDepth: .eight,
                                   detectMultiplePanoramas: true),
            outputDirectory: dir.appendingPathComponent("out"))
        let results = try await engine.stitch(request)

        #expect(results.count == 2, "expected the two real scenes only, got \(results.count)")
        var matched: Set<Int> = []
        for r in results {
            // Each result is one two-frame scene: a lone frame glued on would widen it.
            #expect(r.sourceImageIndices.count == 2, "result placed \(r.sourceImageIndices.count) frames")
            #expect(r.pixelWidth > 600 && r.pixelWidth < 1000, "width \(r.pixelWidth)")
            let scores = [a.full, b.full].map { (try? AffineMosaicTests.reconstructionNCC(r, source: $0))?.ncc ?? -1 }
            let best = scores.firstIndex(of: scores.max()!)!
            #expect(scores[best] >= AffineMosaicTests.nccFloor, "NCC A=\(scores[0]) B=\(scores[1])")
            matched.insert(best)
        }
        #expect(matched == [0, 1], "both results reconstructed the same scene")
    }
}

struct VideoSharpestPickTests {

    /// 30 frames at 10 fps. `detailed(i)` decides whether frame i carries texture or
    /// is a flat (zero-sharpness) fill — a stand-in for a motion-blurred frame.
    static func writeVideo(to url: URL, detailed: (Int) -> Bool) async throws {
        let size = 256, frames = 30
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size, AVVideoHeightKey: size,
        ])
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
            while !input.isReadyForMoreMediaData { await Task.yield() }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, size, size, kCVPixelFormatType_32ARGB, nil, &pb)
            let buffer = try #require(pb)
            CVPixelBufferLockBaseAddress(buffer, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: size, height: size,
                                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
            ctx.setFillColor(CGColor(red: 0.4, green: 0.4, blue: 0.45, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
            if detailed(i) {
                for _ in 0..<160 {
                    ctx.setFillColor(CGColor(red: rnd(), green: rnd(), blue: rnd(), alpha: 1))
                    ctx.fill(CGRect(x: rnd() * Double(size), y: rnd() * Double(size), width: 10, height: 10))
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 10))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }

    static func sharpness(_ url: URL) throws -> Double {
        let src = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let cg = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        return BlurDetector.sharpness(of: cg)
    }

    /// With maxFrames 2 the extractor samples 4 candidates (t = 0, d/3, 2d/3, d) and
    /// keeps the sharper of each pair. Frame content flips at frame 5 (0.5 s), so the
    /// first window is always {t=0, t≈1 s}: one flat, one textured. Whichever side the
    /// texture is on, the first kept frame must be the textured one.
    @Test("The first window keeps its sharp candidate, whether it comes first or second",
          arguments: [true, false])
    func keepsSharperOfWindow(sharpFirst: Bool) async throws {
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let movie = dir.appendingPathComponent("clip.mov")
        try await Self.writeVideo(to: movie) { i in sharpFirst ? i < 5 : i >= 5 }

        let urls = try await VideoFrameExtractor().extractFrames(from: movie, into: dir.appendingPathComponent("f"),
                                                                 maxFrames: 2)
        #expect((1...2).contains(urls.count))
        let first = try #require(urls.first)
        let s = try Self.sharpness(first)
        // Reference: what a flat frame and a textured frame score on their own.
        #expect(s > 0.01, "kept a flat (blurred) frame over a textured one: sharpness \(s)")
        #expect(first.lastPathComponent == "vframe-000.jpg", "frames are numbered in time order")
    }

    @Test("A file with no video track fails instead of returning frames")
    func notAVideo() async throws {
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bogus = dir.appendingPathComponent("clip.mov")
        try Data("not a movie".utf8).write(to: bogus)
        await #expect(throws: (any Error).self) {
            _ = try await VideoFrameExtractor().extractFrames(from: bogus, into: dir.appendingPathComponent("f"))
        }
    }
}

struct PanoViewerModelTests {

    @Test("Viewer model defaults: spherical, gyro on, looking at the origin")
    func defaults() {
        let m = PanoViewerModel(imageURL: URL(fileURLWithPath: "/tmp/p.png"))
        #expect(m.projection == .spherical)
        #expect(m.isImmersive)
        #expect(m.gyroEnabled)
        #expect(m.initialYaw == 0 && m.initialPitch == 0)
    }

    @Test("Only spherical panoramas open immersive")
    func immersiveOnlyForSpherical() {
        for p in PanoProjection.allCases {
            let m = PanoViewerModel(imageURL: URL(fileURLWithPath: "/tmp/p.png"), projection: p,
                                    initialYaw: 212, initialPitch: -10)
            #expect(m.isImmersive == (p == .spherical), "\(p)")
            #expect(m.initialYaw == 212 && m.initialPitch == -10)
        }
    }
}
