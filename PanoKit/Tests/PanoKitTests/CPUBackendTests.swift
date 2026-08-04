import Testing
import Foundation
import CoreGraphics
import ImageIO
@testable import PanoCore
@testable import PanoStitch
import PanoTypes

/// Pins CPU-backend ↔ Metal-backend parity for the composite pipeline.
/// `StitchOptions.compute == .cpu` exists so a CPU-only
/// `BGContinuedProcessingTask` (no background-GPU grant — every iPhone in
/// iOS 26) can run the stitch to completion after the user leaves the app.
/// Same registration, same geometry, same blend math — these tests assert
/// the two backends produce the same panorama within sampling tolerance,
/// across the planar/homography path, the spherical/warp-map path, and the
/// deghost two-band path.
struct CPUBackendTests {

    /// Decode an 8-bit image to RGBA bytes for pixel comparison.
    private static func rgba(_ url: URL) -> (px: [UInt8], w: Int, h: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: bitmap) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (px, w, h)
    }

    /// Mean |Δ| over RGB (0–255) between two same-sized images.
    private static func meanAbsDiff(_ a: URL, _ b: URL) -> Double? {
        guard let ia = rgba(a), let ib = rgba(b), ia.w == ib.w, ia.h == ib.h else { return nil }
        var sum = 0.0
        var n = 0
        for i in stride(from: 0, to: ia.px.count, by: 4) {
            sum += Double(abs(Int(ia.px[i]) - Int(ib.px[i])))
                 + Double(abs(Int(ia.px[i + 1]) - Int(ib.px[i + 1])))
                 + Double(abs(Int(ia.px[i + 2]) - Int(ib.px[i + 2])))
            n += 3
        }
        return n > 0 ? sum / Double(n) : nil
    }

    /// Returns the split frames AND the image they were cut from — parity between
    /// two backends says nothing about either being right (two identically-broken
    /// mosaics are perfectly identical), so the source is needed to score content.
    private static func twoHalves(in dir: URL) throws -> (urls: [URL], source: CGImage) {
        let original = SyntheticStitchTests.makeTexturedImage(width: 900, height: 400)
        let halfW = (900 + 220) / 2
        let left = SyntheticStitchTests.crop(original, CGRect(x: 0, y: 0, width: halfW, height: 400))
        let right = SyntheticStitchTests.crop(original, CGRect(x: 900 - halfW, y: 0, width: halfW, height: 400))
        let l = dir.appendingPathComponent("l.png"), r = dir.appendingPathComponent("r.png")
        try SyntheticStitchTests.writePNG(left, to: l)
        try SyntheticStitchTests.writePNG(right, to: r)
        return ([l, r], original)
    }

    /// Both backends must reconstruct the source image, not merely agree with each
    /// other. This is the assertion whose absence let `geometry: .planar` compose
    /// uncorrelated content (NCC 0.08) at exactly the right canvas size, in parity,
    /// on both backends, with the suite green.
    private static func expectReconstructs(_ results: [(String, PanoResult)], source: CGImage) throws {
        for (label, r) in results {
            let m = try AffineMosaicTests.reconstructionNCC(r, source: source)
            #expect(m.ncc >= AffineMosaicTests.nccFloor,
                    "\(label) reconstruction NCC \(m.ncc) at offset (\(m.dx),\(m.dy))")
        }
    }

    private static func stitch(_ urls: [URL], dir: URL, label: String,
                               projection: PanoProjection = .planar,
                               geometry: CaptureGeometry = .planar,
                               compute: ComputeBackend, deghost: Bool = false) async throws -> PanoResult {
        var options = StitchOptions(projection: projection, geometry: geometry, bitDepth: .eight, deghost: deghost)
        options.compute = compute
        let s = Stitcher()
        let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) }, options: options,
                                outputDirectory: dir.appendingPathComponent(label))
        return try #require(try await s.run(req, progress: nil).first)
    }

    /// Backend parity assertion. The two stitches register INDEPENDENTLY and
    /// OpenCV's threaded matcher isn't bit-deterministic between runs (the
    /// pre-existing tiledEquivalence test allows ±4 px for the same reason),
    /// so: canvases must agree within registration jitter; when the two runs
    /// landed on the SAME canvas, pixels must match within `pixelTolerance`;
    /// when registration drifted a pixel, compare global luminance instead
    /// (per-pixel comparison across misaligned canvases is meaningless).
    private static func expectParity(metal: PanoResult, cpu: PanoResult, pixelTolerance: Double) {
        #expect(abs(metal.pixelWidth - cpu.pixelWidth) <= 4, "w \(metal.pixelWidth) vs \(cpu.pixelWidth)")
        #expect(abs(metal.pixelHeight - cpu.pixelHeight) <= 4, "h \(metal.pixelHeight) vs \(cpu.pixelHeight)")
        let cpuLum = SyntheticStitchTests.averageLuminance(cpu.outputURL)
        #expect(cpuLum > 0.03, "CPU output should not be blank")
        if metal.pixelWidth == cpu.pixelWidth, metal.pixelHeight == cpu.pixelHeight,
           let diff = meanAbsDiff(metal.outputURL, cpu.outputURL) {
            #expect(diff < pixelTolerance, "mean |Δ| \(diff)/255 — backends drifted apart")
        } else {
            let metalLum = SyntheticStitchTests.averageLuminance(metal.outputURL)
            #expect(abs(metalLum - cpuLum) < 0.02,
                    "luminance \(metalLum) vs \(cpuLum) — backends drifted apart (registration jitter run)")
        }
    }

    @Test("CPU and Metal backends compose the same planar panorama")
    func planarParity() async throws {
        guard Stitcher.isOnline else { return }   // needs OpenCV registration linked
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fx = try Self.twoHalves(in: dir)

        let metal = try await Self.stitch(fx.urls, dir: dir, label: "metal", compute: .metal)
        let cpu = try await Self.stitch(fx.urls, dir: dir, label: "cpu", compute: .cpu)
        // Per-pixel parity: rgba8 sources + float32 CPU math vs half-float GPU
        // textures + linear samplers — small rounding everywhere, no structure.
        Self.expectParity(metal: metal, cpu: cpu, pixelTolerance: 2.0)
        try Self.expectReconstructs([("metal", metal), ("cpu", cpu)], source: fx.source)
    }

    @Test("CPU and Metal backends compose the same spherical (warp-map) band")
    func sphericalParity() async throws {
        guard Stitcher.isOnline else { return }
        // Small rotational fixture (the SphericalStitchTests renderer): three
        // 60°-FOV views, ±20° yaw, over a feature-rich equirect source —
        // exercises the warp-MAP path (loadMap + map slicing) on both backends.
        let eqW = 1200, eqH = 600
        let src = SphericalStitchTests.equirectSource(eqW, eqH)
        let viewW = 360, viewH = 270
        let focal = Double(viewW) / (2 * tan(30.0 * .pi / 180))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var urls: [URL] = []
        for (i, yaw) in [-20.0, 0.0, 20.0].enumerated() {
            let view = SphericalStitchTests.renderView(src: src, eqW: eqW, eqH: eqH,
                                                       yawDeg: yaw, viewW: viewW, viewH: viewH, focal: focal)
            let u = dir.appendingPathComponent("v\(i).png")
            try SphericalStitchTests.writePNG(view, u)
            urls.append(u)
        }

        let metal = try await Self.stitch(urls, dir: dir, label: "metal",
                                          projection: .spherical, geometry: .rotational, compute: .metal)
        let cpu = try await Self.stitch(urls, dir: dir, label: "cpu",
                                        projection: .spherical, geometry: .rotational, compute: .cpu)
        // The CPU path warps through 8×-subsampled maps (bilinear-recovered;
        // measured ≤ 0.04 px coordinate shift). On this NOISE-heavy synthetic
        // fixture a sub-0.05 px sampling shift moves single-pixel features by
        // a few percent of intensity — hence the looser tolerance than the
        // planar test (which uses exact homographies and pins the blend math
        // at 2.0). On photographs the shift is invisible, and far below the
        // ~1 px registration error of handheld capture.
        Self.expectParity(metal: metal, cpu: cpu, pixelTolerance: 6.0)
    }

    @Test("Deghost (winner-take-all) path matches across backends")
    func deghostParity() async throws {
        guard Stitcher.isOnline else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fx = try Self.twoHalves(in: dir)

        let metal = try await Self.stitch(fx.urls, dir: dir, label: "metal", compute: .metal, deghost: true)
        let cpu = try await Self.stitch(fx.urls, dir: dir, label: "cpu", compute: .cpu, deghost: true)
        // Winner-take-all can flip ties at half-float precision, so the
        // tolerance is looser than the smooth-blend paths — still far below
        // anything structural.
        Self.expectParity(metal: metal, cpu: cpu, pixelTolerance: 4.0)
        try Self.expectReconstructs([("metal", metal), ("cpu", cpu)], source: fx.source)
    }
}
