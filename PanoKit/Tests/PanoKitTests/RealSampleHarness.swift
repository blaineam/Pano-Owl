import Testing
import Foundation
import CoreGraphics
import ImageIO
import PanoCore
import PanoCapture
@testable import PanoStitch

/// Local debugging harness — runs the real stitcher against the sample files on
/// disk so I can validate "works reliably" against real data. Skips when the
/// samples aren't present (CI / other machines).
struct RealSampleHarness {
    static let poppyDir = "/Users/blainemiller/Desktop/poppy samples"
    static let videoPath = "/Users/blainemiller/Downloads/IMG_3894.MOV"
    static let kitchenDir = "/Users/blainemiller/Downloads/Kitchen Low Res Capture Frames"

    /// The real ARKit-captured kitchen pano frames — mirrors the in-app capture path
    /// (spherical / rotational, deghost on) so I can perfect the blend against true data.
    @Test("Stitch the real kitchen capture frames (deghost on vs off)")
    func kitchen() async throws {
        let fm = FileManager.default
        guard ProcessInfo.processInfo.environment["POPPY_HARNESS"] == "1",
              fm.fileExists(atPath: Self.kitchenDir), Stitcher.isOnline else {
            print("KITCHEN: set POPPY_HARNESS=1 — skipping"); return
        }
        let urls = (try fm.contentsOfDirectory(atPath: Self.kitchenDir))
            .filter { $0.lowercased().hasSuffix(".jpg") || $0.lowercased().hasSuffix(".jpeg") }
            .sorted()
            .map { URL(fileURLWithPath: Self.kitchenDir).appendingPathComponent($0) }
        print("KITCHEN: \(urls.count) frames")

        // Reconstruct approximate look directions for the 5×3 capture grid (raster order:
        // top row = ceiling … bottom row = floor) so registration matches only neighbours
        // and the camera solve stays well-conditioned (mirrors the in-app AR directions).
        let cols = 5
        let dirs: [SIMD3<Float>] = (0..<urls.count).map { i in
            let r = i / cols, c = i % cols
            let yaw = Double(c) * 30.0 * .pi / 180
            let pitch = Double(1 - r) * 35.0 * .pi / 180
            return SIMD3(Float(cos(pitch) * cos(yaw)), Float(sin(pitch)), Float(cos(pitch) * sin(yaw)))
        }

        let engine = PanoEngine()
        // "nodir" reproduces the Photos-library import path (no capture directions → all-pairs
        // matching), which is what crashed on device. "withdir" is the AR-capture path.
        for (tag, deghost, useDirs) in [("nodir", true, false), ("withdir", true, true)] {
            let out = fm.temporaryDirectory.appendingPathComponent("kitchen-\(tag)-\(UUID().uuidString)")
            var opts = StitchOptions(projection: .spherical, geometry: .rotational, bitDepth: .eight)
            opts.deghost = deghost
            let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                    options: opts, outputDirectory: out,
                                    sourceDirections: useDirs ? dirs : nil)
            let t0 = Date()
            guard let r = (try? await engine.stitch(req) { p in
                if p.fraction == 0 || Int(p.fraction * 10) != Int((p.fraction - 0.01) * 10) {
                    print("  [\(tag) \(Int(p.fraction * 100))%] \(p.detail ?? p.stage.rawValue)")
                }
            })?.first else { print("  \(tag): FAILED"); continue }
            let dt = Date().timeIntervalSince(t0)
            print("  \(tag): \(r.pixelWidth)×\(r.pixelHeight) (\(String(format: "%.1f", Double(r.pixelWidth * r.pixelHeight) / 1e6)) MP) from \(r.sourceImageIndices.count) frames in \(String(format: "%.1f", dt))s")
            let dest = URL(fileURLWithPath: "/tmp/kitchen-\(tag).png")
            try? fm.removeItem(at: dest); try? fm.copyItem(at: r.outputURL, to: dest)
            if let cg = downsample(r.outputURL, maxPixel: 2200) { writeJPEG(cg, to: "/tmp/kitchen-\(tag)-preview.jpg") }
            print("  -> /tmp/kitchen-\(tag).png")
        }
        #expect(true)
    }

    /// A flat page shot in overlapping sections — the shape of the zh_CN bug
    /// report against 2.5.2: sheet music on a tripod, ghosting every time.
    ///
    /// The camera TRANSLATES across a plane here; it does not pivot. Registering
    /// that with a rotation-only camera model is a wrong-model error, and this
    /// stitches it both ways so the difference is a picture rather than a claim.
    @Test("Stitch a flat page scan (rotational vs planar)")
    func sheetMusic() async throws {
        let fm = FileManager.default
        let dir = "/private/tmp/claude-501/-Users-blainemiller-Documents-mine-Personal-Apps/b7144902-1e53-445f-acc6-d79f5bc409f9/scratchpad/sheetmusic"
        guard ProcessInfo.processInfo.environment["POPPY_HARNESS"] == "1",
              fm.fileExists(atPath: dir), Stitcher.isOnline else {
            print("SHEET: set POPPY_HARNESS=1 — skipping"); return
        }
        let urls = (try fm.contentsOfDirectory(atPath: dir))
            .filter { $0.lowercased().hasSuffix(".jpg") }
            .sorted()
            .map { URL(fileURLWithPath: dir).appendingPathComponent($0) }
        print("SHEET: \(urls.count) frames")

        let engine = PanoEngine()
        for (tag, geom) in [("rotational", CaptureGeometry.rotational),
                            ("planar", CaptureGeometry.planar)] {
            let out = fm.temporaryDirectory.appendingPathComponent("sheet-\(tag)-\(UUID().uuidString)")
            var opts = StitchOptions(projection: .planar, geometry: geom, bitDepth: .eight)
            opts.deghost = false          // ghosting here is misregistration, not motion
            opts.autoCrop = true
            let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                    options: opts, outputDirectory: out)
            let t0 = Date()
            guard let r = (try? await engine.stitch(req) { _ in })?.first else {
                print("  \(tag): FAILED"); continue
            }
            let dt = Date().timeIntervalSince(t0)
            print("  \(tag): \(r.pixelWidth)×\(r.pixelHeight) from \(r.sourceImageIndices.count)/\(urls.count) frames in \(String(format: "%.1f", dt))s")
            if let cg = downsample(r.outputURL, maxPixel: 2000) {
                writeJPEG(cg, to: "/tmp/sheet-\(tag).jpg")
                print("  -> /tmp/sheet-\(tag).jpg")
            }
            // The registration residual is the number that matters here: it says
            // how well the chosen camera model actually explained the frames,
            // which eyes cannot judge on a downscaled preview.
            if let diag = Stitcher.diagURL, let text = try? String(contentsOf: diag, encoding: .utf8) {
                for line in text.split(separator: "\n") where line.contains("register-detail") {
                    print("  \(tag) \(line)")
                }
            }
        }
        #expect(true)
    }

    private func downsample(_ url: URL, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
    private func writeJPEG(_ cg: CGImage, to path: String) {
        guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                                                         "public.jpeg" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        CGImageDestinationFinalize(dest)
    }

    @Test("Stitch the sample video (real data)")
    func video() async throws {
        let fm = FileManager.default
        guard ProcessInfo.processInfo.environment["POPPY_HARNESS"] == "1",
              fm.fileExists(atPath: Self.videoPath), Stitcher.isOnline else {
            print("VIDEO: set POPPY_HARNESS=1 + provide video — skipping"); return
        }
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let frames = try await VideoFrameExtractor().extractFrames(
            from: URL(fileURLWithPath: Self.videoPath), into: dir.appendingPathComponent("frames"))
        print("VIDEO: extracted \(frames.count) keyframes")

        let engine = PanoEngine()
        let req = StitchRequest(images: frames.map { PanoSourceImage(url: $0) },
                                options: StitchOptions(projection: .cylindrical, geometry: .rotational, bitDepth: .eight),
                                outputDirectory: dir.appendingPathComponent("out"))
        let t0 = Date()
        let results = try await engine.stitch(req) { p in
            if Int(p.fraction * 10) != Int((p.fraction - 0.01) * 10) { print("  [\(Int(p.fraction * 100))%] \(p.detail ?? p.stage.rawValue)") }
        }
        let dt = Date().timeIntervalSince(t0)
        print("VIDEO: \(results.count) panorama(s) in \(String(format: "%.1f", dt))s")
        if let r = results.first {
            print("  \(r.pixelWidth)×\(r.pixelHeight) (\(String(format: "%.1f", Double(r.pixelWidth * r.pixelHeight) / 1e6)) MP) from \(r.sourceImageIndices.count) frames")
            let dest = URL(fileURLWithPath: "/tmp/video-result.png")
            try? fm.removeItem(at: dest); try? fm.copyItem(at: r.outputURL, to: dest)
            print("  -> /tmp/video-result.png")
        }
        #expect(!results.isEmpty)
    }

    @Test("Stitch the sample VIDEO in planar + spherical (diagnose alignment)")
    func videoPlanar() async throws {
        let fm = FileManager.default
        guard ProcessInfo.processInfo.environment["POPPY_HARNESS"] == "1",
              fm.fileExists(atPath: Self.videoPath), Stitcher.isOnline else {
            print("VIDEOPLANAR: set POPPY_HARNESS=1 + provide video — skipping"); return
        }
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let frames = try await VideoFrameExtractor().extractFrames(
            from: URL(fileURLWithPath: Self.videoPath), into: dir.appendingPathComponent("frames"))
        print("VIDEOPLANAR: \(frames.count) keyframes")

        let engine = PanoEngine()
        for (tag, proj, deghost) in [("spherical", PanoProjection.spherical, false),
                                     ("deghost", PanoProjection.spherical, true)] {
            let out = dir.appendingPathComponent("out-\(tag)")
            var opts = StitchOptions(projection: proj, geometry: .rotational, bitDepth: .eight)
            opts.deghost = deghost
            let req = StitchRequest(images: frames.map { PanoSourceImage(url: $0) },
                                    options: opts, outputDirectory: out)
            guard let r = (try? await engine.stitch(req) { _ in })?.first else { print("  \(tag): FAILED"); continue }
            print("  \(tag): \(r.pixelWidth)×\(r.pixelHeight) from \(r.sourceImageIndices.count) frames")
            let dest = URL(fileURLWithPath: "/tmp/video-\(tag).png")
            try? fm.removeItem(at: dest); try? fm.copyItem(at: r.outputURL, to: dest)
        }
    }

    @Test("Stitch a narrow subset in PLANAR (exercises the PlaneWarper camera path)")
    func planar() async throws {
        let fm = FileManager.default
        guard ProcessInfo.processInfo.environment["POPPY_HARNESS"] == "1",
              fm.fileExists(atPath: Self.poppyDir), Stitcher.isOnline else {
            print("PLANAR: set POPPY_HARNESS=1 + provide samples — skipping"); return
        }
        // A narrow pan (first few frames) so planar projection is well-conditioned.
        let urls = Array((try fm.contentsOfDirectory(atPath: Self.poppyDir))
            .filter { $0.lowercased().hasSuffix(".jpeg") || $0.lowercased().hasSuffix(".jpg") }
            .sorted()
            .map { URL(fileURLWithPath: Self.poppyDir).appendingPathComponent($0) }
            .prefix(5))
        print("PLANAR: \(urls.count) photos")

        let engine = PanoEngine()
        let out = fm.temporaryDirectory.appendingPathComponent("planar-out-\(UUID().uuidString)")
        let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                options: StitchOptions(projection: .planar, geometry: .rotational, bitDepth: .eight),
                                outputDirectory: out)
        let results = try await engine.stitch(req) { p in
            if p.fraction == 0 || Int(p.fraction * 10) != Int((p.fraction - 0.01) * 10) {
                print("  [\(Int(p.fraction * 100))%] \(p.detail ?? p.stage.rawValue)")
            }
        }
        for (i, r) in results.enumerated() {
            print("  PLANAR pano \(i): \(r.pixelWidth)×\(r.pixelHeight) (\(String(format: "%.1f", Double(r.pixelWidth * r.pixelHeight) / 1e6)) MP) from \(r.sourceImageIndices.count) frames")
            let dest = URL(fileURLWithPath: "/tmp/planar-result\(i).png")
            try? fm.removeItem(at: dest); try? fm.copyItem(at: r.outputURL, to: dest)
            print("  -> /tmp/planar-result\(i).png")
        }
        #expect(!results.isEmpty)
    }

    @Test("Stitch the poppy sample photos (real data)")
    func poppy() async throws {
        let fm = FileManager.default
        // Opt-in (POPPY_HARNESS=1) — it's a slow local debugging run, not a CI test.
        guard ProcessInfo.processInfo.environment["POPPY_HARNESS"] == "1",
              fm.fileExists(atPath: Self.poppyDir), Stitcher.isOnline else {
            print("REAL: set POPPY_HARNESS=1 + provide samples to run — skipping"); return
        }
        let urls = (try fm.contentsOfDirectory(atPath: Self.poppyDir))
            .filter { $0.lowercased().hasSuffix(".jpeg") || $0.lowercased().hasSuffix(".jpg") }
            .sorted()
            .map { URL(fileURLWithPath: Self.poppyDir).appendingPathComponent($0) }
        print("REAL: \(urls.count) photos")

        let engine = PanoEngine()
        let out = fm.temporaryDirectory.appendingPathComponent("poppy-out-\(UUID().uuidString)")
        let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                options: StitchOptions(projection: .cylindrical, geometry: .rotational, bitDepth: .eight),
                                outputDirectory: out)
        let t0 = Date()
        let results: [PanoResult]
        do {
            results = try await engine.stitch(req) { p in
                if p.fraction == 0 || Int(p.fraction * 20) != Int((p.fraction - 0.01) * 20) {
                    print("  [\(Int(p.fraction * 100))%] \(p.detail ?? p.stage.rawValue)")
                }
            }
        } catch {
            print("REAL: STITCH FAILED: \(error)"); throw error
        }
        let dt = Date().timeIntervalSince(t0)
        print("REAL: \(results.count) panorama(s) in \(String(format: "%.1f", dt))s")
        for (i, r) in results.enumerated() {
            print("  pano \(i): \(r.pixelWidth)×\(r.pixelHeight) (\(String(format: "%.1f", Double(r.pixelWidth * r.pixelHeight) / 1e6)) MP) from \(r.sourceImageIndices.count) frames")
            let dest = URL(fileURLWithPath: "/tmp/poppy-result\(i).png")
            try? fm.removeItem(at: dest); try? fm.copyItem(at: r.outputURL, to: dest)
            print("  -> /tmp/poppy-result\(i).png")
        }
        #expect(!results.isEmpty, "should produce at least one panorama")
    }
}
