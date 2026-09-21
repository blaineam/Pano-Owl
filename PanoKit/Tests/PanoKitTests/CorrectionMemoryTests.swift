import Testing
import Foundation
import CoreGraphics
import Darwin
import os
@testable import PanoCore
@testable import PanoStitch

/// The memory claim, measured.
///
/// **What this asserts and why.** Bytes *per output pixel*, at a modest canvas —
/// not absolute bytes at 232 MP. The ratio is scale-invariant and it is the ratio
/// that decides whether the big case fits: the staged chain measured 16.3 B/px, so
/// 232 MP wanted 3788 MB on a device with ~2 GB free. Reproducing that at full size
/// would need gigabytes and minutes of per-pixel work in CI to prove a property a
/// 12 MP canvas proves in seconds.
///
/// Every test here runs inside `withMemoryGate`: `phys_footprint` is a property of
/// the *process* and Swift Testing runs suites concurrently, so two memory suites
/// running at once each measure the other's allocations.
@Suite(.serialized)
struct CorrectionMemoryTests {

    private static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    /// Poll the footprint for the duration of `body` — the peak happens *inside* the
    /// render, so sampling only before and after cannot see it.
    private static func peakDelta(during body: () throws -> Void) rethrows -> Int {
        let baseline = footprint()
        // Shared with the sampler thread, so it goes through a lock rather than a
        // pair of raw pointers read and written from two threads at once.
        let state = OSAllocatedUnfairLock(initialState: (peak: baseline, running: true))
        let sampler = Thread {
            while state.withLock({ $0.running }) {
                let now = footprint()
                state.withLock { $0.peak = max($0.peak, now) }
                usleep(400)
            }
        }
        sampler.start()
        defer {
            state.withLock { $0.running = false }
            while !sampler.isFinished { usleep(500) }
        }
        try body()
        state.withLock { $0.running = false }
        while !sampler.isFinished { usleep(500) }
        return max(0, state.withLock { $0.peak } - baseline)
    }

    /// 12 MP: large enough that a canvas-proportional allocation dominates the process
    /// footprint, small enough to render in seconds.
    static let w = 4000, h = 3000

    @Test("A full-resolution edit's peak is O(band), not O(canvas)")
    func outOfCorePeakIsBounded() async throws {
        try await withMemoryGate {
            let dir = try CorrectionRendererTests.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }

            // Build the fixture BEFORE the measurement window and let its own transients
            // settle, so the baseline is clean. (A canvas-sized block freed just before
            // the window leaves pages in malloc's cache for the code under test to reuse,
            // and the delta then under-reads by exactly the amount under test.)
            let tiff = try CorrectionRendererTests.writeTIFF(dir, w: Self.w, h: Self.h, sampleBytes: 1)
            try? await Task.sleep(nanoseconds: 500_000_000)

            let correction = CorrectionRendererTests.everyStage
            let outURL = dir.appendingPathComponent("out.raw")
            var outPixels = 0

            // Measured twice, keeping the LOWER reading, when the first is over budget.
            // `withMemoryGate` serialises the memory suites against each other, but
            // `phys_footprint` is per-process and a dozen ungated suites compose
            // multi-megapixel canvases concurrently — a neighbour allocating inside this
            // window lands squarely in the delta. This read 2.0004 B/px against a 2.0
            // bound in a full run while measuring 0.02 in isolation: it failed by 0.02%
            // on somebody else's allocation.
            //
            // Re-measuring is the right instrument rather than widening the bound. The
            // real value is ~0.02 B/px and ONE full RGBA8 canvas is 4.0 (the control below
            // asserts > 3.0), so raising the threshold toward 4 would erode exactly the
            // separation that makes this test mean anything. Noise is transient; a genuine
            // canvas-proportional regression reads high both times.
            var delta = try Self.peakDelta {
                // The mapping is opened INSIDE the window on purpose: "reading the source
                // costs nothing" is half the claim, and a decode here would show up.
                let plane = try CorrectionSource.open(tiff, scratchDirectory: dir)
                let geo = CorrectionGeometry(correction, sourceWidth: plane.width, sourceHeight: plane.height)
                outPixels = geo.outputWidth * geo.outputHeight
                try CorrectionRenderer.renderRaw(plane: plane, geometry: geo, sampleBytes: 1, to: outURL)
            }
            #expect(outPixels > 8_000_000, "the fixture should be big enough to matter")

            if Double(delta) / Double(outPixels) >= 2.0 {
                try? await Task.sleep(nanoseconds: 500_000_000)   // let the neighbour's frees land
                let again = try Self.peakDelta {
                    let plane = try CorrectionSource.open(tiff, scratchDirectory: dir)
                    let geo = CorrectionGeometry(correction, sourceWidth: plane.width, sourceHeight: plane.height)
                    try CorrectionRenderer.renderRaw(plane: plane, geometry: geo, sampleBytes: 1, to: outURL)
                }
                print("OUT-OF-CORE EDIT: re-measured under load, \(delta / 1_048_576) MB → \(again / 1_048_576) MB")
                delta = min(delta, again)
            }

            let perPixel = Double(delta) / Double(outPixels)
            print("OUT-OF-CORE EDIT: \(delta / 1_048_576) MB over \(outPixels / 1_000_000) MP "
                  + "= \(String(format: "%.2f", perPixel)) B/px")
            // The band budget is 4 MB and a handful may be in flight (the band buffer,
            // the FileHandle's write path, the thread pool's stacks), so the floor is a
            // few tens of MB *independent of canvas size* — well under 1 B/px at 12 MP,
            // and it does not grow. The staged chain this replaces was 16.3 B/px, and
            // even one full RGBA8 canvas would be 4.
            let detail = "a full-resolution edit regressed to \(String(format: "%.2f", perPixel)) B/px "
                + "(\(delta / 1_048_576) MB over \(outPixels / 1_000_000) MP). This must stay O(band): "
                + "at 16.3 B/px a 232 MP edit wants 3788 MB and jetsams the device."
            #expect(perPixel < 2.0, "\(detail)")
        }
    }

    /// The control. If the measurement above ever stopped seeing allocations — a
    /// mis-plumbed sampler, a compressed-pages artefact, a fixture that never ran —
    /// it would pass trivially. This renders the SAME canvas the whole-canvas way and
    /// must come out canvas-proportional.
    @Test("Control: the whole-canvas render IS canvas-proportional")
    func inMemoryControlIsProportional() async throws {
        try await withMemoryGate {
            let dir = try CorrectionRendererTests.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let tiff = try CorrectionRendererTests.writeTIFF(dir, w: Self.w, h: Self.h, sampleBytes: 1)
            try? await Task.sleep(nanoseconds: 500_000_000)

            let correction = CorrectionRendererTests.everyStage
            var outPixels = 0
            var out: CGImage?
            let delta = try Self.peakDelta {
                let plane = try CorrectionSource.open(tiff, scratchDirectory: dir)
                let geo = CorrectionGeometry(correction, sourceWidth: plane.width, sourceHeight: plane.height)
                outPixels = geo.outputWidth * geo.outputHeight
                out = CorrectionRenderer.renderInMemory(correction, plane: plane)
            }
            #expect(out != nil)
            let perPixel = Double(delta) / Double(outPixels)
            print("CONTROL (whole canvas): \(delta / 1_048_576) MB over \(outPixels / 1_000_000) MP "
                  + "= \(String(format: "%.2f", perPixel)) B/px")
            let detail = "the control only allocated \(String(format: "%.2f", perPixel)) B/px — it should hold "
                + "a whole RGBA8 canvas (4 B/px). If this fails, the measurement is not seeing "
                + "allocations and the bounded-peak test above proves nothing."
            #expect(perPixel > 3.0, "\(detail)")
            _ = out
        }
    }

    @Test("Reading the engine's own BigTIFF costs nothing at all")
    func mappedSourceIsFree() async throws {
        try await withMemoryGate {
            let dir = try CorrectionRendererTests.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let tiff = try CorrectionRendererTests.writeTIFF(dir, w: Self.w, h: Self.h, sampleBytes: 2)
            try? await Task.sleep(nanoseconds: 500_000_000)

            let pixels = Self.w * Self.h
            var checksum: Float = 0
            let delta = try Self.peakDelta {
                let plane = try CorrectionSource.open(tiff, scratchDirectory: dir)
                // Touch every row so this is a real traversal, not a lazy no-op.
                for r in 0..<plane.height { checksum += plane.pixel(col: r % plane.width, row: r).x }
            }
            #expect(checksum >= 0)
            let perPixel = Double(delta) / Double(pixels)
            print("MAPPED SOURCE: \(delta / 1_048_576) MB over \(pixels / 1_000_000) MP "
                  + "= \(String(format: "%.2f", perPixel)) B/px")
            // Measured 0.00 B/px on an 8000×5000 fixture; ImageIO on the same file costs
            // 12.05 B/px. Mapped pages are clean and file-backed and never enter
            // `phys_footprint`, which is what makes a global sphere resample affordable
            // out of core.
            let detail = "mapping the source cost \(String(format: "%.2f", perPixel)) B/px — it should be "
                + "free. Falling back to an ImageIO decode here costs 12 B/px and puts 232 MP out of reach."
            #expect(perPixel < 1.0, "\(detail)")
        }
    }
}
