import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import AVFoundation
import CoreVideo
import PanoCore
@testable import Pano_Owl

/// The Stitch tab's workflow model, driven with the real engine on small synthetic
/// fixtures: Files import, the "How it was shot" answer surviving a projection change
/// (the 2.5.3 regression), the fallback sweep, rotate/revert, reset, cancel, video and
/// guided-capture entry points.
@MainActor
@Suite("StitchModel workflow", .serialized)
struct StitchModelTests {

    let engine = PanoEngine()

    /// Two overlapping halves of a textured 900×400 image, as PNG files.
    static func halves(in dir: URL) throws -> [URL] {
        let full = AppTestFixtures.texturedImage(900, 400)
        let halfW = (900 + 220) / 2
        let l = try #require(full.cropping(to: CGRect(x: 0, y: 0, width: halfW, height: 400)))
        let r = try #require(full.cropping(to: CGRect(x: 900 - halfW, y: 0, width: halfW, height: 400)))
        let lu = dir.appendingPathComponent("l.png"), ru = dir.appendingPathComponent("r.png")
        try AppTestFixtures.writePNG(l, lu); try AppTestFixtures.writePNG(r, ru)
        return [lu, ru]
    }

    static func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("StitchModel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func size(of url: URL) -> CGSize? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return CGSize(width: w, height: h)
    }

    /// A model that has finished a flat-scan stitch of the two halves.
    func stitchedModel(_ dir: URL) async throws -> StitchModel? {
        guard engine.isEngineOnline else { return nil }
        let model = StitchModel()
        model.options = StitchOptions(projection: .planar, geometry: .planar, bitDepth: .eight)
        model.geometryChoice = .planar
        await model.stitchFromFiles(try Self.halves(in: dir), using: engine)
        try #require(model.phase == .done, "fixture stitch failed: \(model.phase)")
        return model
    }

    // MARK: - Engine gate

    /// Most tests below (and in StitchRuntimeTests / FuseSanityTests) start with
    /// `guard engine.isEngineOnline else { return }`. In a stub build (no OpenCV
    /// linked) every one of them would pass having asserted nothing — so the test
    /// host must prove the engine is really there.
    @Test("The test host links the real registration engine (no vacuous passes)")
    func engineIsOnline() {
        #expect(engine.isEngineOnline, "engine offline: \(engine.backendDescription)")
    }

    // MARK: - Files import

    @Test("One image from Files fails gracefully with a clear message")
    func singleFileFails() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = StitchModel()
        await model.stitchFromFiles([try Self.halves(in: dir)[0]], using: engine)
        guard case .failed(let message) = model.phase else {
            Issue.record("expected .failed, got \(model.phase)"); return
        }
        #expect(message.contains("two"), "message: \(message)")
        #expect(model.resultURL == nil)
        #expect(!model.isBusy)
    }

    @Test("An unreadable file fails with its name, not a crash")
    func unreadableFileFails() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let good = try Self.halves(in: dir)[0]
        let gone = dir.appendingPathComponent("vanished.jpg")
        let model = StitchModel()
        await model.stitchFromFiles([good, gone], using: engine)
        guard case .failed(let message) = model.phase else {
            Issue.record("expected .failed, got \(model.phase)"); return
        }
        #expect(message.contains("vanished.jpg"))
    }

    @Test("Two overlapping files stitch to a result, with quality and placed frames")
    func filesStitch() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let model = try await stitchedModel(dir) else { return }
        let url = try #require(model.resultURL)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(model.resultImage != nil)
        #expect(model.resultSize.width > 760 && model.resultSize.width < 1040, "width \(model.resultSize.width)")
        #expect(model.quality != nil, "a two-frame stitch is scored")
        #expect(model.placedFrameIndices.sorted() == [0, 1])
        #expect(model.sourceURLs.count == 2)
        #expect(!model.canRevert, "nothing edited yet")
        #expect(model.canReproject)
    }

    // MARK: - Geometry choice (2.5.3)

    @Test("An explicit 'Flat scan' answer survives a projection change", arguments: [StitchModel.GeometryChoice.planar, .rotational])
    func reprojectKeepsExplicitGeometry(choice: StitchModel.GeometryChoice) async throws {
        guard engine.isEngineOnline else { return }
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = StitchModel()
        model.options = StitchOptions(projection: .planar, geometry: .rotational, bitDepth: .eight)
        model.geometryChoice = choice
        await model.stitchFromFiles(try Self.halves(in: dir), using: engine)
        let expected: CaptureGeometry = choice == .planar ? .planar : .rotational
        #expect(model.options.geometry == expected)
        #expect(model.options.autoGeometry == false, "an explicit answer is not a hint")

        await model.reproject(to: .cylindrical, using: engine)
        #expect(model.options.projection == .cylindrical)
        #expect(model.options.geometry == expected,
                "reprojecting reset the geometry to \(model.options.geometry) — the 2.5.3 regression")
        #expect(model.options.autoGeometry == false)
    }

    @Test("Automatic starts from the medium's assumption and lets the engine revise it")
    func automaticChoice() async throws {
        guard engine.isEngineOnline else { return }
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = StitchModel()
        model.geometryChoice = .automatic
        model.options = StitchOptions(projection: .planar, geometry: .planar, bitDepth: .eight)
        await model.stitchFromFiles(try Self.halves(in: dir), using: engine)
        #expect(model.options.autoGeometry == true)
    }

    @Test("The fallback sweep never varies an explicit geometry")
    func fallbackRespectsExplicitGeometry() {
        let model = StitchModel()
        model.options = StitchOptions(projection: .spherical, geometry: .planar)
        model.options.autoGeometry = false
        let explicit = model.fallbackOptions()
        #expect(!explicit.isEmpty)
        #expect(explicit.allSatisfy { $0.geometry == .planar }, "explicit planar was swept: \(explicit.map(\.geometry))")
        #expect(Set(explicit.map(\.projection)) == [.cylindrical, .planar, .spherical])

        model.options.autoGeometry = true
        let automatic = model.fallbackOptions()
        #expect(Set(automatic.map(\.geometry)) == [.rotational, .planar], "automatic should try both models")
        #expect(automatic.allSatisfy { $0.bitDepth == model.options.bitDepth && $0.deghost == model.options.deghost },
                "fallbacks must keep the user's other options")
    }

    @Test("A planar surface capture only ever falls back to planar output")
    func planarStaysPlanar() {
        let model = StitchModel()
        model.options = StitchOptions(projection: .planar, geometry: .planar)
        let f = model.fallbackOptions()
        #expect(f.count == 1)
        #expect(f.allSatisfy { $0.projection == .planar })
        #expect(f.first?.geometry == .rotational, "only the registration model may vary")
    }

    // MARK: - Result editing

    @Test("Rotating 90° then 270° restores the original size and pixels")
    func rotateRoundTrip() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let model = try await stitchedModel(dir) else { return }
        let original = try #require(model.resultURL)
        let size0 = try #require(Self.size(of: original))

        model.rotateResult(1)
        let rotated = try #require(model.resultURL)
        #expect(rotated != original)
        #expect(Self.size(of: rotated) == CGSize(width: size0.height, height: size0.width))
        #expect(model.canRevert)

        model.rotateResult(3)
        let back = try #require(model.resultURL)
        #expect(Self.size(of: back) == size0)
        let a = try #require(AppTestFixtures.rgba(of: original))
        let b = try #require(AppTestFixtures.rgba(of: back))
        var maxDelta = 0
        for i in stride(from: 0, to: a.px.count, by: 4) where a.px[i + 3] == 255 && b.px[i + 3] == 255 {
            for c in 0..<3 { maxDelta = max(maxDelta, abs(Int(a.px[i + c]) - Int(b.px[i + c]))) }
        }
        #expect(maxDelta <= 2, "quarter-turn round trip changed opaque pixels by \(maxDelta)")
    }

    @Test("Revert returns to the original stitch after an applied edit")
    func revertAfterApply() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let model = try await stitchedModel(dir) else { return }
        let original = try #require(model.resultURL)
        let originalSize = model.resultSize

        let editor = CorrectionModel(image: try #require(model.resultImage), fullResURL: original)
        var c = PanoCorrection(); c.cropLeft = 0.25
        editor.correction = c
        let applied = try #require(await editor.apply())
        model.applyCorrected(applied)
        #expect(model.resultURL != original)
        #expect(model.resultSize.width < originalSize.width, "crop didn't narrow the result")
        #expect(model.canRevert)
        #expect(model.didSave == false, "an edited result is unsaved")

        model.revertToOriginal()
        #expect(model.resultURL == original)
        #expect(model.resultSize == originalSize, "Revert must restore the original's dimensions, not keep the edit's")
        #expect(!model.canRevert)
    }

    @Test("Reverting a reduced-resolution edit, or stitching afresh, drops the edit's notice")
    func editNoticeDoesNotOutliveTheEdit() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let model = try await stitchedModel(dir) else { return }
        let image = try #require(model.resultImage)
        let applied = CorrectionModel.Applied(url: nil, image: image, size: image.pixelSize,
                                              reducedResolutionNotice: "smaller copy")
        model.applyCorrected(applied)
        #expect(model.editResolutionNotice == "smaller copy")
        model.revertToOriginal()
        #expect(model.editResolutionNotice == nil, "the original is full resolution — the notice no longer applies")

        model.applyCorrected(applied)
        #expect(model.editResolutionNotice != nil)
        await model.stitchFromFiles(try Self.halves(in: dir), using: engine)
        try #require(model.phase == .done)
        #expect(model.editResolutionNotice == nil, "a fresh stitch is unedited")
    }

    @Test("An in-memory edit (reduced-resolution path) is written to disk and carries its notice")
    func applyInMemoryEdit() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let model = try await stitchedModel(dir) else { return }
        let image = try #require(model.resultImage)
        let applied = CorrectionModel.Applied(url: nil, image: image, size: image.pixelSize,
                                              reducedResolutionNotice: "smaller copy")
        model.applyCorrected(applied)
        let url = try #require(model.resultURL)
        #expect(url.pathExtension == "png")
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(model.editResolutionNotice == "smaller copy")
    }

    @Test("reset clears the result and its quality verdict")
    func resetClears() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let model = try await stitchedModel(dir) else { return }
        #expect(model.quality != nil)
        model.reset()
        #expect(model.phase == .idle)
        #expect(model.resultURL == nil && model.resultImage == nil)
        #expect(model.quality == nil)
        #expect(model.placedFrameIndices.isEmpty)
        #expect(!model.showQualityReport && !model.qualityAcknowledged)
    }

    // MARK: - Cancel

    @Test("Cancelling a stitch ends in a settled, retryable state")
    func cancelSettles() async throws {
        guard engine.isEngineOnline else { return }
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let urls = try Self.halves(in: dir)
        let model = StitchModel()
        model.options = StitchOptions(projection: .planar, geometry: .planar, bitDepth: .eight)
        let engine = self.engine
        model.stitchTask = Task { await model.stitchFromFiles(urls, using: engine) }
        model.cancelStitch()
        await model.stitchTask?.value
        #expect(!model.isBusy, "phase stuck at \(model.phase)")
        #expect(model.phase == .cancelled || model.phase == .done, "phase \(model.phase)")
        #expect(model.didSave == false)
        if model.phase == .cancelled {
            #expect(model.sourceURLs.count == 2, "frames must be kept so the user can retry")
            model.retry(using: engine)
            await model.stitchTask?.value
            #expect(model.phase == .done, "retry after cancel: \(model.phase)")
        }
    }

    @Test("Retry with nothing to retry goes idle instead of stitching")
    func retryWithoutSources() {
        let model = StitchModel()
        model.phase = .cancelled
        model.retry(using: engine)
        #expect(model.phase == .idle)
        #expect(model.stitchTask == nil)
    }

    // MARK: - Video + guided capture

    /// A pan across a wide textured image: each frame is a 320×320 window sliding right.
    static func writePanVideo(to url: URL) async throws {
        let wide = AppTestFixtures.texturedImage(1400, 320)
        let size = 320, frames = 40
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
            let x = CGFloat(i) * CGFloat(1400 - size) / CGFloat(frames - 1)
            ctx.draw(wide, in: CGRect(x: -x, y: 0, width: 1400, height: 320))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 10))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }

    @Test("A panning video becomes a panorama wider than one frame")
    func videoStitches() async throws {
        guard engine.isEngineOnline else { return }
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let movie = dir.appendingPathComponent("pan.mov")
        try await Self.writePanVideo(to: movie)
        let model = StitchModel()
        model.options = StitchOptions(projection: .planar, geometry: .planar, bitDepth: .eight)
        // Through the Files entry point — a single movie routes to keyframe extraction.
        await model.stitchFromFiles([movie], using: engine)
        try #require(model.phase == .done, "video stitch: \(model.phase)")
        #expect(model.sourceURLs.count >= 2, "keyframes extracted: \(model.sourceURLs.count)")
        #expect(model.resultSize.width > 500, "a pan should be wider than one 320 px frame: \(model.resultSize)")
    }

    @Test("A file that isn't really a video fails with a clear message")
    func badVideoFails() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let movie = dir.appendingPathComponent("broken.mov")
        try Data("nope".utf8).write(to: movie)
        let model = StitchModel()
        await model.stitchFromVideo(movie, using: engine)
        guard case .failed(let message) = model.phase else {
            Issue.record("expected .failed, got \(model.phase)"); return
        }
        #expect(message.hasPrefix("Video import failed"))
    }

    @Test("Guided planar capture stitches flat, with the geometry locked and deghost on")
    func capturedPlanar() async throws {
        guard engine.isEngineOnline else { return }
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = StitchModel()
        await model.stitchFromCaptured(try Self.halves(in: dir), planar: true, using: engine)
        try #require(model.phase == .done, "planar capture: \(model.phase)")
        #expect(model.options.projection == .planar)
        #expect(model.options.geometry == .planar)
        #expect(model.options.autoGeometry == false, "capture mode is reported, not inferred")
        #expect(model.options.deghost == true)
    }

    @Test("Guided capture with fewer than two frames fails before stitching")
    func capturedTooFew() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = StitchModel()
        await model.stitchFromCaptured([try Self.halves(in: dir)[0]], using: engine)
        #expect(model.phase == .failed("Capture at least two frames."))
    }

    @Test("Toggling deghost re-stitches with the new setting; a no-op toggle does nothing")
    func deghostToggle() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let model = try await stitchedModel(dir) else { return }
        let first = model.resultURL
        await model.setDeghost(model.options.deghost, using: engine)
        #expect(model.resultURL == first, "same value must not re-stitch")
        await model.setDeghost(!model.options.deghost, using: engine)
        #expect(model.phase == .done)
        #expect(model.resultURL != first)
    }
}
