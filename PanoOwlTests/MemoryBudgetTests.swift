import Testing
import Foundation
import CoreGraphics
import ImageIO
import PanoCore

/// Bundle anchor so tests can find resources (swift-testing structs can't use Bundle(for:Self)).
final class BundleAnchor {}

/// Process-wide exclusive gate for memory-sensitive stitches. Swift Testing runs
/// suites CONCURRENTLY in one process, which broke the memory tests two ways:
/// every sampler saw the combined footprint of whatever else was stitching (all
/// three kitchen tests once reported the identical process-wide peak), and the
/// process-global PANO_AVAIL_MB setenv/unsetenv raced across tests — another
/// test's teardown could yank the override mid-encode and flip the exporter from
/// streaming BigTIFF to in-memory HEIC. One gated stitch at a time restores
/// per-test meaning; the tiny (<2 MP) runtime stitches stay ungated because a
/// few dozen MB of concurrent noise doesn't move these budgets.
actor StitchGate {
    static let shared = StitchGate()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }   // resumed still-busy by release()
    }
    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

func withStitchGate<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
    await StitchGate.shared.acquire()
    do {
        let value = try await body()
        await StitchGate.shared.release()
        return value
    } catch {
        await StitchGate.shared.release()
        throw error
    }
}

/// Shared harness: stitch the bundled REAL kitchen frames (git-ignored) — which register to
/// hasCamGeo=true → the spherical PROJECTION + out-of-core path that crashed on device —
/// under a forced device-like memory budget (PANO_AVAIL_MB), sampling phys_footprint.
///
/// Measurement is a PER-TEST DELTA: peak sampled footprint minus the footprint at test
/// start (after a short settle). Absolute footprint is process-lifetime state — malloc
/// and framework caches retained by earlier suites inflate it — so absolute budgets only
/// held when a suite ran alone. The delta isolates what THIS stitch adds. (If earlier
/// residual pages get reused by our allocations the delta reads slightly low; that slack
/// is why the budgets keep some headroom rather than sitting on the measured value.)
enum KitchenHarness {
    /// `hdrLayers > 0`: stitch with that many exposure layers (the kitchen frames repeated —
    /// exercises the per-layer compose -> streaming fuse -> 16-bit encode plumbing).
    static func run(budgetMB: Int, hdrLayers: Int = 0) async throws
        -> (peakMB: Int, baselineMB: Int, result: PanoResult)? {
        let bundle = Bundle(for: BundleAnchor.self)
        var found: [URL] = []
        for ext in ["JPG", "jpg", "jpeg", "JPEG"] {
            for sub in ["Kitchen", nil] {
                if let u = bundle.urls(forResourcesWithExtension: ext, subdirectory: sub) { found += u }
            }
        }
        let urls = Array(Set(found)).sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard urls.count >= 8 else { print("KITCHEN: frames not bundled (\(urls.count)) — skipping"); return nil }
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

        return try await withStitchGate { () async throws -> (peakMB: Int, baselineMB: Int, result: PanoResult)? in
            let engine = PanoEngine()
            guard engine.isEngineOnline else { return nil }
            // The env override is process-global; the gate guarantees no other stitch
            // reads (or clears) it while this one runs.
            setenv("PANO_AVAIL_MB", "\(budgetMB)", 1)
            defer { unsetenv("PANO_AVAIL_MB") }
            // Let the previous test's teardown/frees land before taking the baseline.
            try? await Task.sleep(nanoseconds: 300_000_000)
            let baseline = footprintBytes()
            let peak = PeakTracker()
            // 5 ms, not 25 ms. The encode peak lives and dies inside a single
            // `CGImageDestinationFinalize` call, so a coarse sampler walks straight
            // past it: at 25 ms this harness reported Δ1509 where a 5 ms probe
            // measured Δ1667 on the same run, and the number wandered between runs.
            // A budget test that under-reads its own peak is worse than no budget.
            let sampler = Task.detached(priority: .high) {
                while !Task.isCancelled { await peak.note(footprintBytes()); try? await Task.sleep(nanoseconds: 5_000_000) }
            }
            let results = try await engine.stitch(req)
            sampler.cancel()
            guard let r = results.first else { return nil }
            let peakBytes = max(await peak.maxBytes, baseline)
            return ((peakBytes - baseline) / 1_048_576, baseline / 1_048_576, r)
        }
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

    /// Per-test peak-DELTA budget (MB). Device numbers are the shipping regression bars
    /// and stay generous: on device, phys_footprint counts Metal texture memory, which
    /// the Simulator's software Metal barely registers (tile diag reads ~94 MB flat while
    /// composing). Sim numbers are measured-in-isolation (2026-07-12, iPhone 17 Pro sim:
    /// kitchen Δ1251, TIFF Δ194, HDR Δ197) plus headroom — NOT the device number, which
    /// misfired both ways when shared.
    static func cap(device: Int, sim: Int) -> Int {
        #if targetEnvironment(simulator)
        return sim
        #else
        return device
        #endif
    }
}

/// All three budget tests share one SERIALIZED suite: each asserts on a footprint the
/// others would distort, and each mutates the process-global PANO_AVAIL_MB override.
@Suite("Kitchen memory budgets", .serialized)
struct MemoryBudgetTests {

    /// Normal budget → in-RAM PNG/HEIC encode. Proves the crash is gone and memory is sane.
    @Test("iOS: kitchen projection stitch completes within the device memory ceiling")
    func fitsBudget() async throws {
        guard let (peakMB, baseMB, r) = try await KitchenHarness.run(budgetMB: 2500) else { return }
        print("MEMTEST-KITCHEN: \(r.pixelWidth)×\(r.pixelHeight) (\(r.pixelWidth*r.pixelHeight/1_000_000)MP) PEAK Δ\(peakMB)MB (baseline \(baseMB)MB) → .\(r.outputURL.pathExtension)")
        #expect(r.pixelWidth * r.pixelHeight > 20_000_000)
        // Sim bar dropped 1600 → 1100 once `encodeRaw`'s ImageIO branch stopped
        // realising the canvas at 16.1 B/px (measured Δ844 after; Δ1509 before, and
        // that was itself an under-read — see the sampler note above). Left at 1600
        // this would no longer catch a return to the old behaviour on a smaller
        // canvas, which is the regression it exists to catch.
        #expect(peakMB < KitchenHarness.cap(device: 1900, sim: 1100), "PEAK Δ\(peakMB)MB exceeds the device ceiling")
        #expect(FileManager.default.fileExists(atPath: r.outputURL.path))
    }

    /// Low budget → forces the gigapixel STREAMING BigTIFF encoder. Verifies it stays
    /// memory-bounded AND the BigTIFF is valid (ImageIO reads its size back).
    @Test("iOS: large canvas streams to a valid BigTIFF without blowing memory")
    func streamsTIFF() async throws {
        guard let (peakMB, baseMB, r) = try await KitchenHarness.run(budgetMB: 700) else { return }
        print("MEMTEST-TIFF: \(r.pixelWidth)×\(r.pixelHeight) PEAK Δ\(peakMB)MB (baseline \(baseMB)MB) → .\(r.outputURL.pathExtension)")
        #expect(r.outputURL.pathExtension == "tiff", "expected streaming TIFF, got .\(r.outputURL.pathExtension)")
        // A non-streaming regression (whole canvas realized, or autoreleased strips
        // retained) lands at 800+ — well past this bar even with suite noise.
        #expect(peakMB < KitchenHarness.cap(device: 1200, sim: 500), "streaming-TIFF PEAK Δ\(peakMB)MB too high — encode isn't streaming")
        let src = try #require(CGImageSourceCreateWithURL(r.outputURL as CFURL, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let h = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
        #expect(w == r.pixelWidth && h == r.pixelHeight, "BigTIFF reads back \(w)×\(h), expected \(r.pixelWidth)×\(r.pixelHeight)")
    }

    /// HDR layer stitching: three exposure layers composed with shared geometry, streaming-fused,
    /// encoded 16-bit. Layers here are the same frames (geometry/plumbing test, not tone test).
    @Test("iOS: HDR exposure-layer stitch completes and stays within budget")
    func hdrLayers() async throws {
        guard let (peakMB, baseMB, r) = try await KitchenHarness.run(budgetMB: 2500, hdrLayers: 3) else { return }
        print("MEMTEST-HDR: \(r.pixelWidth)x\(r.pixelHeight) PEAK Δ\(peakMB)MB (baseline \(baseMB)MB) -> .\(r.outputURL.pathExtension)")
        #expect(r.pixelWidth * r.pixelHeight > 20_000_000)
        // Every stage of the HDR path streams (per-layer compose → raw16 files on disk →
        // strip-wise fuse → strip-wise BigTIFF), so the peak is just one compose working
        // set (sim Δ197 measured). Before the fuse/TIFF loops drained their autoreleased
        // strip reads this measured Δ3054 — past the 2500 MB simulated availability, i.e.
        // a device OOM — which is exactly the regression this bar exists to catch.
        #expect(peakMB < KitchenHarness.cap(device: 2400, sim: 600), "PEAK Δ\(peakMB)MB exceeds the HDR streaming budget")
        let src = try #require(CGImageSourceCreateWithURL(r.outputURL as CFURL, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
        #expect(w == r.pixelWidth, "HDR output reads back \(w), expected \(r.pixelWidth)")
    }
}
