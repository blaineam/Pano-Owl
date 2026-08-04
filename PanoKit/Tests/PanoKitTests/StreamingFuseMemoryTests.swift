import Testing
import Foundation
import CoreGraphics
import ImageIO
import PanoTypes
@testable import PanoStitch

/// Memory shape of the compose TAIL — the phases that run after the last tile and were,
/// until this suite existed, completely uninstrumented: the multi-layer HDR fuse, the
/// 16→8 bit narrowing, and the final encode.
///
/// Why these need their own tests: the out-of-core compositor's whole premise is that
/// peak RAM tracks a TILE, not the panorama. The tile loop proves that for itself (it
/// logs a flat ~100 MB footprint composing a 100 MP canvas), but everything after it is
/// one long opaque call each, so a whole-canvas realization in there is invisible to any
/// point sample — a `CGImageDestinationFinalize` that transiently allocated 1.6 GB read
/// as 94 MB before and 95 MB after. `FootprintProbe.sample` polls from another thread,
/// which is the only way these peaks are observable at all.
///
/// Measurement is a per-phase DELTA (peak minus the footprint the phase started from),
/// for the same reason `MemoryBudgetTests` uses deltas: Swift Testing runs suites
/// concurrently in one process, so absolute footprints carry every other suite's
/// allocations. The suite is `.serialized` and gated so its own tests never overlap, and
/// the canvas is sized so a canvas-proportional regression clears the bar by a wide
/// margin in either direction rather than relying on a tight number.
@Suite("Streaming fuse/encode memory", .serialized)
struct StreamingFuseMemoryTests {

    /// One canvas layer is 4096·4096·8 B = 128 MB.
    ///
    /// The strip-bounded working set is CONSTANT and does not move with these dimensions:
    /// `StreamingFuse` sizes its strip at ~8 MB of canvas, so the float accumulator
    /// (16 MB), the output strip (8 MB), one read strip per layer, and the written strip
    /// are the same whether the canvas is 16 MP or a gigapixel. Measured alone that is
    /// Δ38 MB; measured with the rest of the package running it read Δ92 MB, the extra
    /// being other suites' allocations landing inside a process-wide sample.
    ///
    /// A canvas-proportional regression adds a whole canvas ON TOP of that: ≥166 MB for
    /// one retained canvas, ≥420 MB for the three layers (losing a strip loop's
    /// autorelease drain, or reading a layer with `Data(contentsOf:)`, costs the latter).
    ///
    /// The bar is therefore ONE CANVAS, less a little: 120 MB. That is 3x the isolated
    /// reading, above the noisiest reading seen in a full-package run (92 MB), and still
    /// below the cheapest regression it has to catch. `measureQuiet` re-measures once
    /// before failing so cross-suite noise cannot turn that gap into a flake.
    static let w = 4096, h = 4096
    static var canvasBytes: Int { w * h * 8 }
    static let peakBarBytes = 120 * 1_048_576

    /// Peak-footprint delta of `body`, re-measured once if the first reading is over
    /// `bar`. `phys_footprint` is per-PROCESS, so a concurrently-running suite's
    /// allocation lands in our sample; the phase's own cost is the reproducible part, so
    /// the smaller of two readings is the one that means something. A genuine
    /// canvas-proportional regression reproduces and still fails.
    @discardableResult
    static func measureQuiet(_ label: String, bar: Int, _ body: () throws -> Void) rethrows -> Int {
        let (_, s1, p1) = try FootprintProbe.sample(label, body)
        let d1 = p1 - s1
        guard d1 >= bar else { return d1 }
        let (_, s2, p2) = try FootprintProbe.sample("\(label)-retry", body)
        return min(d1, p2 - s2)
    }

    // MARK: - Fixtures

    /// Write a `w`×`h` RGBA16-LE layer at the given exposure gain, strip by strip, so
    /// building the fixture is itself strip-bounded (a fixture that allocated the whole
    /// canvas would poison the very measurement it feeds). One strip of pattern is
    /// generated and re-written down the canvas — the fuse only cares that luma varies.
    static func writeLayer(to url: URL, gain: Double, stripRows: Int = 256) throws {
        var strip = [UInt16](repeating: 0, count: stripRows * w * 4)
        for y in 0..<stripRows {
            for x in 0..<w {
                // Diagonal ramp + a coarse checker so neighbouring pixels differ.
                let t = (Double(x) / Double(w) + Double(y) / Double(stripRows)) * 0.5
                let checker = ((x / 64) + (y / 64)) % 2 == 0 ? 0.85 : 0.35
                let v = min(1.0, max(0.0, t * checker * 1.6 * gain))
                let s = UInt16(v * 65535)
                let i = (y * w + x) * 4
                strip[i] = s
                strip[i + 1] = UInt16(Double(s) * 0.92)
                strip[i + 2] = UInt16(Double(s) * 0.80)
                strip[i + 3] = 65535
            }
        }
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        var row = 0
        while row < h {
            let rows = min(stripRows, h - row)
            autoreleasepool {
                strip.withUnsafeBufferPointer { p in
                    fh.write(Data(bytes: p.baseAddress!, count: rows * w * 4 * 2))
                }
            }
            row += rows
        }
    }

    static func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("fusemem-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func fileSize(_ url: URL) -> Int {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.intValue ?? 0
    }

    /// Read one RGBA16-LE pixel out of a raw canvas file without mapping the canvas.
    static func pixel(_ url: URL, x: Int, y: Int, width: Int) throws -> (UInt16, UInt16, UInt16, UInt16) {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64((y * width + x) * 8))
        let d = fh.readData(ofLength: 8)
        return d.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt16.self)
            return (p[0], p[1], p[2], p[3])
        }
    }

    // MARK: - Tests

    /// The HDR case specifically: N exposure layers on disk fused into one canvas. A
    /// regression here (reading a layer with `Data(contentsOf:)`, mapping the layers, or
    /// losing the per-strip autorelease drain) is proportional to layers × canvas.
    @Test("HDR multi-layer fuse peaks at a strip, not at the canvas")
    func hdrFuseIsStripBounded() async throws {
        try await withFuseMemoryGate {
            let dir = try Self.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }

            let layers = try [0.45, 1.0, 1.9].enumerated().map { (i, gain) -> URL in
                let u = dir.appendingPathComponent("layer\(i).raw16")
                try Self.writeLayer(to: u, gain: gain)
                return u
            }
            let fused = dir.appendingPathComponent("fused.raw16")

            let delta = try Self.measureQuiet("test-fuse", bar: Self.peakBarBytes) {
                try StreamingFuse.fuseRaw16(layerURLs: layers, width: Self.w, height: Self.h, to: fused)
            }
            print("FUSEMEM-HDR: \(layers.count) layers \(Self.w)x\(Self.h) peak Δ\(delta / 1_048_576)MB "
                + "(one canvas \(Self.canvasBytes / 1_048_576)MB, all layers \(layers.count * Self.canvasBytes / 1_048_576)MB)")

            #expect(Self.fileSize(fused) == Self.canvasBytes)
            #expect(delta < Self.peakBarBytes,
                    "fuse peak Δ\(delta / 1_048_576)MB tracks the canvas, not a strip")
            // Correctness guard so a "fix" can't buy memory by not fusing: the fuse is a
            // well-exposedness weighted mean, so a covered pixel is opaque and non-black.
            let px = try Self.pixel(fused, x: Self.w - 40, y: Self.h - 40, width: Self.w)
            #expect(px.3 == 65535, "fused alpha should be opaque where every layer covers")
            #expect(px.0 > 0, "fused pixel should not be black")
        }
    }

    /// The 16→8 narrowing the 8-bit encode path runs before handing ImageIO a source.
    /// It exists precisely to be strip-bounded; if it ever realizes the canvas it costs
    /// more than the conversion it was added to avoid.
    @Test("16→8 narrowing peaks at a strip and keeps the high byte")
    func narrowTo8IsStripBounded() async throws {
        try await withFuseMemoryGate {
            let dir = try Self.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let src = dir.appendingPathComponent("canvas.raw16")
            try Self.writeLayer(to: src, gain: 1.0)
            let dst = dir.appendingPathComponent("canvas.raw8")

            let delta = try Self.measureQuiet("test-narrow8", bar: Self.peakBarBytes) {
                try OutOfCoreCompositor.narrowTo8(raw16URL: src, width: Self.w, height: Self.h, to: dst)
            }
            print("FUSEMEM-NARROW8: \(Self.w)x\(Self.h) peak Δ\(delta / 1_048_576)MB "
                + "(source canvas \(Self.canvasBytes / 1_048_576)MB)")

            #expect(Self.fileSize(dst) == Self.w * Self.h * 4)
            #expect(delta < Self.peakBarBytes,
                    "narrowing peak Δ\(delta / 1_048_576)MB tracks the canvas, not a strip")
            // High byte of each 16-bit channel, at a pixel that isn't 0 or saturated.
            let x = Self.w - 40, y = Self.h - 40
            let src16 = try Self.pixel(src, x: x, y: y, width: Self.w)
            let fh = try FileHandle(forReadingFrom: dst)
            defer { try? fh.close() }
            try fh.seek(toOffset: UInt64((y * Self.w + x) * 4))
            let bytes = [UInt8](fh.readData(ofLength: 4))
            #expect(bytes[0] == UInt8(src16.0 >> 8))
            #expect(bytes[1] == UInt8(src16.1 >> 8))
            #expect(bytes[2] == UInt8(src16.2 >> 8))
            #expect(bytes[3] == UInt8(src16.3 >> 8))
        }
    }

    /// The whole HDR tail end to end — fuse the layers, then encode — under a budget too
    /// small for a single-image ImageIO encode, which is the case the streaming BigTIFF
    /// exists for. Both phases must stay strip-bounded, and the result must be a real,
    /// readable image (a streaming encoder that writes a corrupt file is not cheaper).
    @Test("HDR fuse then streaming encode stays strip-bounded end to end")
    func hdrFuseThenStreamingEncodeIsStripBounded() async throws {
        try await withFuseMemoryGate {
            let dir = try Self.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let layers = try [0.5, 1.0, 1.8].enumerated().map { (i, gain) -> URL in
                let u = dir.appendingPathComponent("l\(i).raw16")
                try Self.writeLayer(to: u, gain: gain)
                return u
            }
            let fused = dir.appendingPathComponent("fused.raw16")
            let out = dir.appendingPathComponent("pano.heic")
            let tiff = out.deletingPathExtension().appendingPathExtension("tiff")

            let fuseDelta = try Self.measureQuiet("test-hdr-fuse", bar: Self.peakBarBytes) {
                try StreamingFuse.fuseRaw16(layerURLs: layers, width: Self.w, height: Self.h, to: fused)
            }
            let compositor = OutOfCoreCompositor(compute: .cpu)
            // Force the streaming branch: a budget under 2·cost is exactly the condition
            // `encodeRaw` routes on, and this is the path that must be canvas-independent.
            let saved = Stitcher.availMemoryOverrideMB
            defer { Stitcher.availMemoryOverrideMB = saved }
            Stitcher.availMemoryOverrideMB = 64
            let encodeDelta = try Self.measureQuiet("test-hdr-encode", bar: Self.peakBarBytes) {
                try compositor.encodeRaw(rawURL: fused, width: Self.w, height: Self.h,
                                         to: out, bitDepth: .eight)
            }

            print("FUSEMEM-HDRTAIL: fuse Δ\(fuseDelta / 1_048_576)MB encode Δ\(encodeDelta / 1_048_576)MB "
                + "(one canvas \(Self.canvasBytes / 1_048_576)MB)")

            #expect(fuseDelta < Self.peakBarBytes, "fuse peak Δ\(fuseDelta / 1_048_576)MB is canvas-proportional")
            #expect(encodeDelta < Self.peakBarBytes, "encode peak Δ\(encodeDelta / 1_048_576)MB is canvas-proportional")
            #expect(FileManager.default.fileExists(atPath: tiff.path),
                    "an oversized canvas must route to the streaming encoder")
            let src = try #require(CGImageSourceCreateWithURL(tiff as CFURL, nil))
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
            #expect(props?[kCGImagePropertyPixelWidth] as? Int == Self.w)
            #expect(props?[kCGImagePropertyPixelHeight] as? Int == Self.h)
        }
    }

    /// Pins the ROUTING itself. `encodeRaw`'s cost model is what decides between the
    /// bounded streaming encoder and the canvas-proportional ImageIO one, and it is the
    /// thing that silently mis-routed a 100 MP canvas into a 1.6 GB encode by assuming a
    /// flat 12 B/px. Under-counting again would put the peak back where it was, and no
    /// test on the small in-memory path would notice.
    @Test("Encode routing follows the measured per-pixel cost")
    func encodeRoutingHonoursTheMeasuredCost() async throws {
        try await withFuseMemoryGate {
            let dir = try Self.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let w = 512, h = 384
            let raw = dir.appendingPathComponent("small.raw16")
            FileManager.default.createFile(atPath: raw.path, contents: Data(count: w * h * 8))
            let compositor = OutOfCoreCompositor(compute: .cpu)
            let saved = Stitcher.availMemoryOverrideMB
            defer { Stitcher.availMemoryOverrideMB = saved }

            // Costs in MB for this canvas under each depth's measured constant.
            let cost8 = w * h * OutOfCoreCompositor.imageIOBytesPerPixel8
            let cost16 = w * h * OutOfCoreCompositor.imageIOBytesPerPixel16
            #expect(OutOfCoreCompositor.imageIOBytesPerPixel8 >= 10,
                    "the measured 8-bit encode cost is ~10 B/px — lowering this re-opens the 1.6 GB encode")
            #expect(OutOfCoreCompositor.imageIOBytesPerPixel16 > OutOfCoreCompositor.imageIOBytesPerPixel8,
                    "16-bit PNG buffers more than 8-bit HEIC")

            // Comfortably above 2× cost → the single-image encoder, no .tiff sibling.
            let big = dir.appendingPathComponent("big.heic")
            Stitcher.availMemoryOverrideMB = max(16, cost8 * 4 / 1_048_576 + 8)
            try compositor.encodeRaw(rawURL: raw, width: w, height: h, to: big, bitDepth: .eight)
            #expect(FileManager.default.fileExists(atPath: big.path))
            #expect(!FileManager.default.fileExists(atPath: big.deletingPathExtension()
                .appendingPathExtension("tiff").path), "a canvas that fits must not stream")
            // …and the narrowing scratch must not be left behind next to the output.
            #expect(!FileManager.default.fileExists(atPath: big.deletingPathExtension()
                .appendingPathExtension("raw8").path), "narrowing scratch leaked")

            // Below 2× cost → the streaming encoder.
            let small = dir.appendingPathComponent("small.heic")
            Stitcher.availMemoryOverrideMB = max(1, cost16 / 1_048_576)
            try compositor.encodeRaw(rawURL: raw, width: w, height: h, to: small, bitDepth: .sixteen)
            #expect(FileManager.default.fileExists(atPath: small.deletingPathExtension()
                .appendingPathExtension("tiff").path), "a canvas over budget must stream")
        }
    }
}

/// These tests measure process-wide `phys_footprint` and briefly mutate the global
/// `Stitcher.availMemoryOverrideMB`, so they must not overlap EACH OTHER even though
/// `.serialized` already orders them within the suite — the gate also gives the previous
/// test's frees a moment to land before the next baseline is taken.
private actor FuseMemoryGate {
    static let shared = FuseMemoryGate()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

private func withFuseMemoryGate(_ body: () async throws -> Void) async throws {
    await FuseMemoryGate.shared.acquire()
    try? await Task.sleep(nanoseconds: 200_000_000)   // let the previous test's frees land
    do { try await body() } catch { await FuseMemoryGate.shared.release(); throw error }
    await FuseMemoryGate.shared.release()
}
