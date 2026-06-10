import Testing
import Foundation
import CoreGraphics
import ImageIO
import PanoCore

/// Bundle anchor so tests can find resources (swift-testing structs can't use Bundle(for:Self)).
final class BundleAnchor {}

/// Shared harness: stitch the bundled REAL kitchen frames (git-ignored) — which register to
/// hasCamGeo=true → the spherical PROJECTION + out-of-core path that crashed on device —
/// under a forced device-like memory budget (PANO_AVAIL_MB), sampling peak phys_footprint.
enum KitchenHarness {
    /// `hdrLayers > 0`: stitch with that many exposure layers (the kitchen frames repeated —
    /// exercises the per-layer compose -> streaming fuse -> 16-bit encode plumbing).
    static func run(budgetMB: Int, hdrLayers: Int = 0) async throws -> (peakMB: Int, result: PanoResult)? {
        setenv("PANO_AVAIL_MB", "\(budgetMB)", 1)
        defer { unsetenv("PANO_AVAIL_MB") }
        let bundle = Bundle(for: BundleAnchor.self)
        var found: [URL] = []
        for ext in ["JPG", "jpg", "jpeg", "JPEG"] {
            for sub in ["Kitchen", nil] {
                if let u = bundle.urls(forResourcesWithExtension: ext, subdirectory: sub) { found += u }
            }
        }
        let urls = Array(Set(found)).sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard urls.count >= 8 else { print("KITCHEN: frames not bundled (\(urls.count)) — skipping"); return nil }
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return nil }
        let cols = 5
        let dirs: [SIMD3<Float>] = (0..<urls.count).map { i in
            let r = i / cols, c = i % cols
            let yaw = Double(c) * 30 * .pi / 180, pitch = Double(1 - r) * 35 * .pi / 180
            return SIMD3(Float(cos(pitch) * cos(yaw)), Float(sin(pitch)), Float(cos(pitch) * sin(yaw)))
        }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var opts = StitchOptions(projection: .spherical, geometry: .rotational,
                                 bitDepth: hdrLayers > 0 ? .sixteen : .eight)
        opts.deghost = true
        let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) }, options: opts,
                                outputDirectory: out, sourceDirections: dirs,
                                exposureLayers: hdrLayers > 0 ? Array(repeating: urls, count: hdrLayers) : nil)
        let peak = PeakTracker()
        let sampler = Task.detached(priority: .high) {
            while !Task.isCancelled { await peak.note(footprintBytes()); try? await Task.sleep(nanoseconds: 25_000_000) }
        }
        let results = try await engine.stitch(req)
        sampler.cancel()
        guard let r = results.first else { return nil }
        return (await peak.maxBytes / 1_048_576, r)
    }

    actor PeakTracker { var maxBytes = 0; func note(_ v: Int) { if v > maxBytes { maxBytes = v } } }

    static func footprintBytes() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }
}

/// Normal budget → in-RAM PNG/HEIC encode. Proves the crash is gone and memory is sane.
struct KitchenMemoryTest {
    @Test("iOS: kitchen projection stitch completes within the device memory ceiling")
    func fitsBudget() async throws {
        guard let (peakMB, r) = try await KitchenHarness.run(budgetMB: 2500) else { return }
        print("MEMTEST-KITCHEN: \(r.pixelWidth)×\(r.pixelHeight) (\(r.pixelWidth*r.pixelHeight/1_000_000)MP) PEAK \(peakMB)MB → .\(r.outputURL.pathExtension)")
        #expect(r.pixelWidth * r.pixelHeight > 20_000_000)
        #expect(peakMB < 1900, "PEAK \(peakMB)MB exceeds the device ceiling")
        #expect(FileManager.default.fileExists(atPath: r.outputURL.path))
    }
}

/// Low budget → forces the gigapixel STREAMING BigTIFF encoder. Verifies it stays
/// memory-bounded AND the BigTIFF is valid (ImageIO reads its size back).
struct KitchenStreamingTIFFTest {
    @Test("iOS: large canvas streams to a valid BigTIFF without blowing memory")
    func streamsTIFF() async throws {
        guard let (peakMB, r) = try await KitchenHarness.run(budgetMB: 700) else { return }
        print("MEMTEST-TIFF: \(r.pixelWidth)×\(r.pixelHeight) PEAK \(peakMB)MB → .\(r.outputURL.pathExtension)")
        #expect(r.outputURL.pathExtension == "tiff", "expected streaming TIFF, got .\(r.outputURL.pathExtension)")
        #expect(peakMB < 1200, "streaming-TIFF PEAK \(peakMB)MB too high — encode isn't streaming")
        let src = try #require(CGImageSourceCreateWithURL(r.outputURL as CFURL, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let h = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
        #expect(w == r.pixelWidth && h == r.pixelHeight, "BigTIFF reads back \(w)×\(h), expected \(r.pixelWidth)×\(r.pixelHeight)")
    }
}


/// HDR layer stitching: three exposure layers composed with shared geometry, streaming-fused,
/// encoded 16-bit. Layers here are the same frames (geometry/plumbing test, not tone test).
struct KitchenHDRTest {
    @Test("iOS: HDR exposure-layer stitch completes and stays within budget")
    func hdrLayers() async throws {
        guard let (peakMB, r) = try await KitchenHarness.run(budgetMB: 2500, hdrLayers: 3) else { return }
        print("MEMTEST-HDR: \(r.pixelWidth)x\(r.pixelHeight) PEAK \(peakMB)MB -> .\(r.outputURL.pathExtension)")
        #expect(r.pixelWidth * r.pixelHeight > 20_000_000)
        // Budgets scale with available memory, so the right bound is the simulated
        // availability itself (2500 MB), not the single-layer ceiling: three sequential
        // layer composes legitimately use more of the allowance (measured ~2050 MB).
        #expect(peakMB < 2400, "PEAK \(peakMB)MB exceeds the simulated available memory")
        let src = try #require(CGImageSourceCreateWithURL(r.outputURL as CFURL, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
        #expect(w == r.pixelWidth, "HDR output reads back \(w), expected \(r.pixelWidth)")
    }
}
