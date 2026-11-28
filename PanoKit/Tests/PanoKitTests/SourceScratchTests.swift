import Testing
import Foundation
import CoreGraphics
import simd
@testable import PanoStitch
import PanoTypes

/// Pins the **decode-once source scratch** (`SourceScratch`).
///
/// The hole it closes: `compositeStreaming` walks every source once per output
/// TILE, and the LRU below it is far smaller than one full-resolution frame, so a
/// cyclic access pattern gives a ~0% hit rate. The 232 MP / 16-frame capture that
/// overheated an iPhone 17 Pro Max measured **1069 full-resolution decodes for 1090
/// source-visits across 227 tiles** — 67× the decoding the job contains, every one
/// of them a 48.8 MP JPEG decode + RGBA8 conversion + texture upload. That sustained
/// ISP/CPU load, not the blend arithmetic, was the heat and most of the ~15 minutes.
///
/// The fix decodes and exposure-corrects each frame once into a scratch file and
/// maps it back per tile. Because that is an optimisation of *when* pixels are
/// produced and never of *which* pixels, the load-bearing test here is an equality
/// one: the same stitch, run with the scratch and without it, must agree byte for
/// byte. A faster blend that is a different image is not a fix — the same standard
/// `TileResidencyTests.batchingIsBitIdentical` holds the batching change to.
///
/// `withMemoryGate` for the same reason the residency suite uses it: these tests
/// assert on `ImageIngest.fullDecodes`, which — like `phys_footprint` — is a
/// PROCESS-wide counter, and Swift Testing runs suites concurrently. An ungated
/// neighbour that stitches anything at all lands in this suite's arithmetic.
@Suite("Decode-once source scratch", .serialized)
struct SourceScratchTests {

    // MARK: - Fixtures

    /// A handful of overlapping perspective views of one synthetic equirectangular
    /// scene, with **deliberately mismatched exposure** between them.
    ///
    /// The exposure spread is not decoration: it makes the estimated per-frame gains
    /// differ from 1, so `applyExposure` actually does something, and the scratch is
    /// therefore holding POST-gain pixels rather than trivially-unchanged ones. If
    /// the scratch stored pre-gain pixels — or applied the gain twice on reload — the
    /// byte comparison below would fail.
    static func writeViews(to dir: URL, count: Int, viewW: Int, viewH: Int) throws -> [URL] {
        let eqW = 2048, eqH = 1024
        let src = SphericalStitchTests.equirectSource(eqW, eqH)
        let focal = Double(viewW) / (2 * tan(30.0 * .pi / 180))
        let span = 22.0
        var urls: [URL] = []
        for i in 0..<count {
            let yaw = (Double(i) - Double(count - 1) / 2) * span
            let view = SphericalStitchTests.renderView(src: src, eqW: eqW, eqH: eqH,
                                                       yawDeg: yaw, viewW: viewW, viewH: viewH,
                                                       focal: focal)
            // ±12% exposure ripple across the set.
            let gain = 1.0 + 0.12 * sin(Double(i) * 1.7)
            let u = dir.appendingPathComponent("v\(i).png")
            try SphericalStitchTests.writePNG(scale(view, by: gain), u)
            urls.append(u)
        }
        return urls
    }

    /// Multiply every colour channel by `g` (clamped), preserving the RGBA8 layout.
    static func scale(_ image: CGImage, by g: Double) -> CGImage {
        let w = image.width, h = image.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8,
                            bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        for i in stride(from: 0, to: px.count, by: 4) {
            for c in 0..<3 { px[i + c] = UInt8(max(0, min(255, Double(px[i + c]) * g))) }
        }
        let out = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8,
                            bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return out.makeImage()!
    }

    struct Run {
        var bytes: Data
        var stats: Stitcher.SourceStats
        var width: Int, height: Int
        var seconds: Double
        var decodes: Int { stats.decodes }
    }

    /// `sourceStatsSink` is `@Sendable`, so the collector has to be a reference type
    /// with its own lock rather than a captured `var`.
    final class StatsBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Stitcher.SourceStats?
        func set(_ s: Stitcher.SourceStats) { lock.lock(); value = s; lock.unlock() }
        var get: Stitcher.SourceStats? { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// Stitch `urls` out-of-core with small tiles (so every source is visited many
    /// times) under the given scratch mode, and report the output bytes plus the
    /// full-resolution decodes it cost.
    ///
    /// `inMemoryBudgetBytes = 1` forces the out-of-core path — the in-memory path
    /// composes from RAM and deliberately never writes scratch (see
    /// `Stitcher.enabledScratch`), so it is not what is under test here. `cacheBytes`
    /// pins the LRU to about one frame, reproducing the device (350 MB cache, 195 MB
    /// frames); left at its 150 MB floor, every synthetic frame fits and the cache
    /// hides the very behaviour under test.
    static func stitch(_ urls: [URL], mode: Stitcher.ScratchMode, tile: Int,
                       cacheBytes: Int? = nil) async throws -> Run {
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outDir) }

        let box = StatsBox()
        var stitcher = Stitcher()
        stitcher.inMemoryBudgetBytes = 1
        stitcher.compositorTileSize = tile
        stitcher.warpChunkSize = tile
        stitcher.sourceStatsSink = { box.set($0) }

        var opts = StitchOptions(projection: .spherical, geometry: .rotational, bitDepth: .sixteen)
        opts.deghost = true      // exercises the winner-take-all path, not just the smooth blend
        let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                options: opts, outputDirectory: outDir)

        Stitcher.scratchMode = mode
        Stitcher.cacheBudgetOverrideBytes = cacheBytes
        defer { Stitcher.scratchMode = .auto; Stitcher.cacheBudgetOverrideBytes = nil }
        let t0 = Date()
        let results = try await stitcher.run(req, progress: nil)
        let secs = Date().timeIntervalSince(t0)
        let r = try #require(results.first)
        let stats = try #require(box.get, "the compose reported no source telemetry")
        return Run(bytes: try Data(contentsOf: r.outputURL), stats: stats,
                   width: r.pixelWidth, height: r.pixelHeight, seconds: secs)
    }

    // MARK: - The property the optimisation must not break

    @Test("Decoding once and mapping per tile is bit-identical to decoding every tile")
    func decodeOnceMatchesDecodeEveryTime() async throws {
        try await withMemoryGate {
            guard Stitcher.isOnline else { print("SCRATCH: engine offline — skipping"); return }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let frames = 6
            let urls = try Self.writeViews(to: dir, count: frames, viewW: 640, viewH: 480)

            // Small tiles ⇒ many tiles ⇒ many source-visits per frame, and an LRU that
            // holds about one frame — jointly the regime the device was in (227 tiles
            // for 16 frames, a cache that fit exactly one 195 MB source).
            let cache = 640 * 480 * 4 + 640 * 480 * 2
            let off = try await Self.stitch(urls, mode: .disabled, tile: 192, cacheBytes: cache)
            let on = try await Self.stitch(urls, mode: .forced, tile: 192, cacheBytes: cache)

            print("SCRATCH: \(off.width)x\(off.height) — decode-per-tile \(off.decodes) decodes "
                  + "in \(String(format: "%.1f", off.seconds))s vs decode-once \(on.decodes) decodes "
                  + "in \(String(format: "%.1f", on.seconds))s")

            // 1. The whole point: identical output.
            #expect(on.width == off.width && on.height == off.height)
            #expect(on.bytes == off.bytes,
                    "decode-once produced a different panorama than decode-per-tile")

            // 2. …and it actually saved the decodes, rather than being identical
            //    because the scratch quietly never engaged. One decode per frame is
            //    the floor; the control must be well above it or this comparison is
            //    measuring nothing.
            #expect(on.decodes == frames,
                    "expected exactly one decode per frame, got \(on.decodes)")
            #expect(off.decodes >= 2 * frames,
                    "the control only decoded \(off.decodes) times — too few tiles to detect a regression")
            #expect(on.stats.scratchEnabled && !off.stats.scratchEnabled)
            #expect(on.stats.scratchFrames == frames)
            // Every load the control paid a decode for, the scratch served by mapping.
            #expect(on.stats.scratchReuses == off.decodes - frames,
                    "scratch served \(on.stats.scratchReuses) reloads vs \(off.decodes - frames) control re-decodes — the two paths saw different source-visit sequences")
        }
    }

    @Test("Exposure gains are applied once, not on every reload")
    func gainsCollapseToOnePerFrame() async throws {
        try await withMemoryGate {
            guard Stitcher.isOnline else { print("SCRATCH: engine offline — skipping"); return }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            // The gain pass rides the decode: it runs inside the loader, on the freshly
            // decoded frame, and the scratch stores the result. So "one decode per frame"
            // IS "one gain application per frame" — and the bit-identity above proves the
            // stored pixels are the corrected ones (these views have a ±12% exposure
            // ripple, so a scratch holding pre-gain pixels, or one that re-applied the
            // gain on reload, would produce a different panorama).
            let urls = try Self.writeViews(to: dir, count: 5, viewW: 512, viewH: 384)
            let on = try await Self.stitch(urls, mode: .forced, tile: 192,
                                           cacheBytes: 512 * 384 * 6)
            #expect(on.decodes == urls.count)
        }
    }

    @Test("Frames the compose never reloads are never written to disk")
    func neverReloadedFramesAreNotWritten() async throws {
        try await withMemoryGate {
            guard Stitcher.isOnline else { print("SCRATCH: engine offline — skipping"); return }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            // Every frame fits in the source cache at once, so each is decoded once and
            // never asked for again: a scratch copy would be written and never read.
            // The field report billed 740 MB of disk writes to `writeScratch`.
            let urls = try Self.writeViews(to: dir, count: 4, viewW: 448, viewH: 336)
            let on = try await Self.stitch(urls, mode: .forced, tile: 192,
                                           cacheBytes: 448 * 336 * 4 * 16)

            #expect(on.decodes == urls.count)
            #expect(on.stats.scratchReuses == 0, "the fixture must not reload anything")
            #expect(on.stats.scratchBytes == 0,
                    "wrote \(on.stats.scratchBytes) bytes of scratch that nothing ever read")
        }
    }

    @Test("Only sources the cache will evict and need again are planned for scratch")
    func reloadPlan() {
        var compositor = OutOfCoreCompositor(compute: .cpu)
        compositor.tileSize = 100
        func job(_ i: Int, x: Int, w: Int, h: Int) -> OutOfCoreCompositor.WarpJob {
            .init(footprint: (x: x, y: 0, w: w, h: h), index: i, srcW: 10, srcH: 10,
                  feather: 1, weightExponent: 1, hInv: nil, canvasRefOrigin: SIMD2(0, 0))
        }
        func plan(_ jobs: [OutOfCoreCompositor.WarpJob], w: Int, h: Int, frames: Int) -> Set<Int> {
            compositor.reloadedSources(jobs: jobs, canvasW: w, canvasH: h,
                                       bitDepth: .sixteen, encodeOutput: false,
                                       textureBudget: frames * 400, multiBand: false)
        }
        // A one-row sweep: each frame is finished with before it is evicted.
        let sweep = (0..<6).map { job($0, x: $0 * 100, w: 100, h: 100) }
        #expect(plan(sweep, w: 600, h: 100, frames: 1) == [])
        // Three frames under every tile: a cache one short misses on all of them…
        let stack = (0..<3).map { job($0, x: 0, w: 100, h: 200) }
        #expect(plan(stack, w: 100, h: 200, frames: 2) == [0, 1, 2])
        // …and one that holds all three never reloads.
        #expect(plan(stack, w: 100, h: 200, frames: 3) == [])
        // Mixed: only the frame that comes back after eviction is planned.
        let mixed = [job(0, x: 0, w: 300, h: 100)] + (1..<3).map { job($0, x: $0 * 100, w: 100, h: 100) }
        #expect(plan(mixed, w: 300, h: 100, frames: 1) == [0])
    }

    /// The plan replays the compose's tile walk, so it must use the tiles the compose
    /// actually cuts — out of core those are wider than `tileSize` (see `tileShape`).
    @Test("The reload plan matches what an out-of-core compose really asks for twice")
    func reloadPlanMatchesTheComposedTiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var compositor = OutOfCoreCompositor(compute: .cpu)
        compositor.tileSize = 1024
        // Frame 0 covers all of a 2048 × 1024 canvas; frame 1 is a patch near the right
        // edge. With room for one frame, the composed 2048×512 tiles ask 0,1 then 0, so
        // frame 0 comes back. Square 1024 tiles would ask 0 then 0,1: no reload at all.
        let canvasW = 2048, canvasH = 1024, side = 8
        func job(_ i: Int, _ f: (x: Int, y: Int, w: Int, h: Int)) -> OutOfCoreCompositor.WarpJob {
            .init(footprint: f, index: i, srcW: side, srcH: side, feather: 1, weightExponent: 1,
                  hInv: matrix_identity_float3x3, canvasRefOrigin: SIMD2(0, 0))
        }
        let jobs = [job(0, (0, 0, 2048, 1024)), job(1, (1500, 0, 100, 100))]
        let budget = side * side * 4                       // exactly one frame
        let plan = compositor.reloadedSources(jobs: jobs, canvasW: canvasW, canvasH: canvasH,
                                              bitDepth: .sixteen, encodeOutput: false,
                                              textureBudget: budget, multiBand: false)

        var asked: [Int: Int] = [:]
        let pixels = [UInt8](repeating: 128, count: side * side * 4)
        _ = try compositor.compositeStreaming(jobs: jobs, canvasW: canvasW, canvasH: canvasH,
                                              bitDepth: .sixteen, textureBudget: budget, mapBudget: 0,
                                              encodeOutput: false,
                                              loadSource: { i in
                                                  asked[i, default: 0] += 1
                                                  return (.cpu(CPUCompute.Image(pixels: pixels, width: side, height: side)), side, side)
                                              },
                                              loadMap: nil, report: { _ in },
                                              to: dir.appendingPathComponent("p.png"))
        let actual = Set(asked.filter { $0.value > 1 }.keys)
        #expect(actual == [0], "the fixture must reload exactly frame 0, got \(asked)")
        #expect(plan == actual)
    }

    // MARK: - The free-space gate and its fallback

    @Test("The free-space gate refuses a scratch that would not fit, and takes it when it would")
    func freeSpaceGate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let free = try #require(SourceScratch.availableDiskBytes(at: dir))
        #expect(free > 0)

        // Asking for the whole volume (and then some) must be refused — the caller
        // then simply decodes per tile, which is slower but always correct.
        #expect(SourceScratch.open(in: dir, expectedBytes: free + SourceScratch.minimumFreeReserveBytes) == nil)
        // …and so must anything that would eat into the reserve the raw canvas needs.
        #expect(SourceScratch.open(in: dir, expectedBytes: free - SourceScratch.minimumFreeReserveBytes / 2) == nil)
        // The reserve scales with the job, so a request for slightly over half the
        // volume is refused even though it would technically "fit".
        #expect(SourceScratch.open(in: dir, expectedBytes: free * 6 / 10) == nil)
        // A modest request on a volume with room is taken.
        if free > 8 * SourceScratch.minimumFreeReserveBytes {
            #expect(SourceScratch.open(in: dir, expectedBytes: 64 * 1_048_576) != nil)
        }
    }

    @Test("A refused gate still stitches — it just decodes per tile")
    func fallbackStitchesFine() async throws {
        try await withMemoryGate {
            guard Stitcher.isOnline else { print("SCRATCH: engine offline — skipping"); return }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let urls = try Self.writeViews(to: dir, count: 4, viewW: 448, viewH: 336)
            let off = try await Self.stitch(urls, mode: .disabled, tile: 256,
                                            cacheBytes: 448 * 336 * 6)
            #expect(off.width > 0 && off.height > 0)
            #expect(!off.bytes.isEmpty)
            #expect(off.decodes > urls.count, "the fallback is the decode-per-visit path")
        }
    }

    @Test("A failed scratch write is abandoned silently, not propagated")
    func writeFailureDegrades() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let scratch = try #require(SourceScratch.openUnchecked(in: dir))
        let src = dir.appendingPathComponent("frame.jpg")

        // A write that throws (here: the writer itself fails, standing in for ENOSPC)
        // must disable the scratch rather than surface — the loader's next call then
        // decodes, which is exactly the pre-existing behaviour.
        struct Boom: Error {}
        scratch.store(source: src, width: 4, height: 4) { _ in throw Boom() }
        #expect(scratch.entry(for: src) == nil)
        #expect(scratch.abandoned != nil)
        // Permanently off: a volume that just filled will not un-fill mid-tile.
        scratch.store(source: src, width: 4, height: 4) { dest in
            try Data(repeating: 7, count: 64).write(to: dest)
        }
        #expect(scratch.entry(for: src) == nil)
    }

    @Test("A truncated scratch file is re-decoded instead of poisoning the frame")
    func truncatedScratchRecovers() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let scratch = try #require(SourceScratch.openUnchecked(in: dir))
        let src = dir.appendingPathComponent("frame.jpg")
        scratch.store(source: src, width: 4, height: 4) { dest in
            try Data(repeating: 7, count: 4 * 4 * 4).write(to: dest)
        }
        let e = try #require(scratch.entry(for: src))
        #expect(scratch.writes == 1)

        // Truncate it: the loader's size check rejects the load, `invalidate` drops
        // the entry, and the frame is decoded again on the next visit.
        try Data(repeating: 7, count: 8).write(to: e.url)
        let ingest = ImageIngest(device: nil)
        #expect(throws: (any Error).self) { _ = try ingest.loadScratchCPU(url: e.url, width: 4, height: 4) }
        scratch.invalidate(source: src)
        #expect(scratch.entry(for: src) == nil)
    }

    @Test("Reset clears the layer's files so HDR cannot stack every exposure on disk")
    func resetClearsFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let scratch = try #require(SourceScratch.openUnchecked(in: dir))
        var written: [URL] = []
        for i in 0..<3 {
            let src = dir.appendingPathComponent("f\(i).jpg")
            scratch.store(source: src, width: 4, height: 4) { dest in
                try Data(repeating: UInt8(i), count: 64).write(to: dest)
                written.append(dest)
            }
        }
        #expect(written.count == 3)
        #expect(written.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        scratch.reset()
        #expect(written.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        #expect(scratch.entry(for: dir.appendingPathComponent("f0.jpg")) == nil)
    }
}
