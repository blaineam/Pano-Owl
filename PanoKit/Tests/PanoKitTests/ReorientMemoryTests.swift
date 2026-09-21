import Testing
import Foundation
import CoreGraphics
import Darwin
import os
@testable import PanoCore

/// Regression cover for the **Apply crash**: editing a 20301×11436 (232 MP) stitch
/// killed the app the moment Done was tapped.
///
/// The cause was allocation volume, not a bad pointer. Instrumenting the Apply path
/// against a real 16-bit panorama TIFF showed the peak scaling linearly with the
/// canvas, and `EquirectReorient.apply` was responsible for three full RGBA8
/// canvases, not two: `src`, `dst`, and then `Data(dst)` — a COPY made purely to
/// hand the bytes to `CGDataProvider`. At 232 MP that is 3 × 928 MB:
///
///     before: 232 MP → 2879 MB peak (12.4 B/px)
///     after : 232 MP → 1926 MB peak ( 8.3 B/px)
///
/// on a device whose own stitch log reports ~2 GB of headroom.
///
/// **What this test trades.** It asserts *bytes per pixel*, which is scale-invariant,
/// at 24 MP instead of 232 MP. A 232 MP test would need ~2 GB and minutes of
/// per-pixel Double math in CI to prove the same ratio. 24 MP is large enough that
/// the canvases dominate the process footprint and small enough to run in seconds —
/// and the ratio is precisely the property that decides whether 232 MP fits.
@Suite(.serialized)
struct ReorientMemoryTests {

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

    /// Poll the footprint on a background thread for the duration of `body` — the peak
    /// happens *inside* `apply`, so sampling only before and after cannot see it.
    private static func peakDelta(during body: () -> Void) -> Int {
        let baseline = footprint()
        // Shared with the sampler thread, so it goes through a lock rather than a
        // pair of raw pointers read and written from two threads at once.
        let state = OSAllocatedUnfairLock(initialState: (peak: baseline, running: true))

        let sampler = Thread {
            while state.withLock({ $0.running }) {
                let now = footprint()
                state.withLock { $0.peak = max($0.peak, now) }
                usleep(500)
            }
        }
        sampler.start()
        body()
        state.withLock { $0.running = false }
        while !sampler.isFinished { usleep(500) }
        return max(0, state.withLock { $0.peak } - baseline)
    }

    @Test("Reorient's peak scratch stays near 8 bytes/pixel (no third full canvas)")
    func reorientScratchStaysBounded() async {
        await withMemoryGate {
            let w = 6000, h = 4000                  // 24 MP
            let pixels = w * h
            // The fixture must be FULLY materialised before the measurement window, and
            // must not free a canvas-sized block just before it. Both mistakes corrupt
            // the reading: a `[UInt8]` thrown away leaves its pages in malloc's cache for
            // `apply` to reuse (delta under-reads by exactly the amount under test), and a
            // `CGContext.makeImage()` fixture defers a copy of its buffer until first draw
            // (delta over-reads by a whole canvas). A raw allocation handed straight to
            // the provider has neither problem.
            let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            //
            // The content is pseudo-RANDOM, and that is load-bearing too. macOS compresses
            // idle dirty pages, and `phys_footprint` counts them at their COMPRESSED size —
            // a smooth synthetic gradient compresses to almost nothing, so whole canvases
            // vanish from the reading and the test silently measures nothing. Noise is
            // incompressible, so every canvas is accounted for.
            let fixture = UnsafeMutableRawPointer.allocate(byteCount: pixels * 4, alignment: 64)
            let fp = fixture.assumingMemoryBound(to: UInt8.self)
            var rng: UInt64 = 0x9E3779B97F4A7C15
            for i in 0..<pixels {
                rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17      // xorshift64
                fp[i * 4] = UInt8(truncatingIfNeeded: rng)
                fp[i * 4 + 1] = UInt8(truncatingIfNeeded: rng >> 8)
                fp[i * 4 + 2] = UInt8(truncatingIfNeeded: rng >> 16)
                fp[i * 4 + 3] = 255
            }
            let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                             bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                             bitmapInfo: CGBitmapInfo(rawValue: bitmap),
                             provider: CGDataProvider(dataInfo: nil, data: fixture, size: pixels * 4,
                                                      releaseData: { _, d, _ in
                                                          UnsafeMutableRawPointer(mutating: d).deallocate()
                                                      })!,
                             decode: nil, shouldInterpolate: false, intent: .defaultIntent)!

            // Let the fixture's own transients settle so they aren't in the baseline.
            try? await Task.sleep(nanoseconds: 400_000_000)

            var out: CGImage?
            let delta = Self.peakDelta {
                out = EquirectReorient.apply(cg, yawDeg: 25, pitchDeg: 6, rollDeg: 0)
            }
            #expect(out?.width == w && out?.height == h)

            let perPixel = Double(delta) / Double(pixels)
            print("REORIENT SCRATCH: \(delta / 1_048_576) MB over \(pixels / 1_000_000) MP "
                  + "= \(String(format: "%.1f", perPixel)) B/px")
            // The floor is 8 B/px (one source canvas + one destination canvas, both of
            // which must be resident because the resample is a global rotation). 11 gives
            // slack for allocator behaviour while still failing the 12.4 B/px that the
            // `Data(dst)` copy cost — the allocation that jetsammed the device.
            let detail = "reorient scratch regressed to \(String(format: "%.1f", perPixel)) B/px "
                + "(\(delta / 1_048_576) MB over \(pixels / 1_000_000) MP); budget is "
                + "\(EquirectReorient.scratchBytesPerPixel) B/px + slack. A third full canvas "
                + "here is what crashed Apply on a 232 MP stitch."
            #expect(perPixel <= 11, "\(detail)")
            _ = out
        }
    }

    /// The declared budget must keep matching the implementation, or a caller sizing a
    /// canvas against it under-protects. Nothing in the *edit* path divides by it any
    /// more — `CorrectionRenderer` composes the whole chain into one inverse map and
    /// never realises a canvas, so its peak is O(band) rather than a multiple of this —
    /// but `EquirectReorient.apply` is still the reference implementation the composed
    /// reorient is checked against, and it still costs two full canvases when called.
    @Test("Declared scratch budget matches the two-canvas implementation")
    func declaredBudgetIsTwoCanvases() {
        #expect(EquirectReorient.scratchBytesPerPixel == 8)
    }
}
