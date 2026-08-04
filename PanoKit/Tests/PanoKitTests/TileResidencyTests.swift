import Testing
import Foundation
import CryptoKit
import simd
@preconcurrency import Metal
@testable import PanoStitch
import PanoCore
import PanoMetal
import PanoTypes

/// Pins the compositor's **per-tile peak residency** to the tile, not to the number
/// of frames that overlap it.
///
/// The hole this closes: `OutOfCoreCompositor` was written to keep peak RAM ∝ tile²
/// and independent of panorama resolution, and the tile-boundary tests pin that the
/// *pixels* are right — but nothing measured what one tile actually costs. A Metal
/// command buffer retains every resource its encoders bind until it completes, so
/// encoding a tile's whole source loop into one buffer pinned every overlapping
/// frame's full-resolution texture at the same instant. A 232 MP / 16-frame capture
/// at 48.8 MP per frame reached 11 overlapping sources on the densest tiles —
/// ~2.1 GB of source textures alone — and iOS jetsam killed it mid-blend. Tile size
/// was capped to 1024 as a mitigation, which does not touch the O(overlap) term at
/// all: a denser capture dies at any tile size.
///
/// So these tests assert two different things, and both are load-bearing:
///
///  1. **Peak does not scale with overlap** (`peakIsFlatInOverlapCount`) — the
///     property whose absence let the crash ship.
///  2. **Batching changes nothing but memory** (`batchingIsBitIdentical`) — because
///     a memory fix that quietly alters the blend is not a fix. Both the smooth
///     pyramid and the deghost winner-take-all path are covered; deghost is the
///     interesting one, since a *per-batch* winner would be a different image than
///     a global one.
///
/// `.serialized` and delta-based for the same reason `StreamingFuseMemoryTests` is:
/// Swift Testing runs suites concurrently in one process and `phys_footprint` is
/// per-process, so an absolute reading carries every other suite's allocations — and
/// `tileStatsSink` is process-wide, so two composes at once would interleave their
/// telemetry into each other's assertions.
@Suite("Per-tile residency", .serialized)
struct TileResidencyTests {

    // MARK: - Fixtures

    /// Deterministic RGBA8 source content — structured, not flat, so the pyramid's
    /// detail bands actually carry signal and a wrong blend cannot pass by looking
    /// like a uniform field.
    static func pixels(side: Int, seed: Int) -> [UInt8] {
        var px = [UInt8](repeating: 255, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                let i = (y * side + x) * 4
                px[i] = UInt8((x &+ seed &* 37) & 255)
                px[i + 1] = UInt8((y &+ seed &* 91) & 255)
                px[i + 2] = UInt8(((x ^ y) &+ seed &* 13) & 255)
            }
        }
        return px
    }

    static func texture(_ px: [UInt8], side: Int, _ device: MTLDevice) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                         width: side, height: side, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]; d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        px.withUnsafeBytes {
            t.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0,
                      withBytes: $0.baseAddress!, bytesPerRow: side * 4)
        }
        return t
    }

    /// Canvas→source translation for a frame whose top-left sits at (ox, oy).
    static func placement(_ ox: Int, _ oy: Int) -> simd_float3x3 {
        simd_float3x3(columns: (SIMD3<Float>(1, 0, 0),
                                SIMD3<Float>(0, 1, 0),
                                SIMD3<Float>(-Float(ox), -Float(oy), 1)))
    }

    struct Run {
        var raw: Data
        var stats: [OutOfCoreCompositor.TileStat]
        /// Worst per-tile TRANSIENT: peak minus the footprint that tile started from.
        /// The absolute peak is meaningless across suites; the rise inside one tile is
        /// the quantity that scaled with overlap and killed the device.
        /// MEDIAN per-tile transient, not max.
        ///
        /// Per-tile transient is `peak − start`, which was meant to be immune to a
        /// neighbouring suite's baseline — and it is, for the baseline. It is NOT
        /// immune to a neighbour ALLOCATING during the tile: that inflates `peak`
        /// while `start` was already sampled, and the foreign bytes land in the
        /// delta. `phys_footprint` is per-process and Swift Testing runs suites
        /// concurrently, so this happens.
        ///
        /// Taking the max then lets ONE contaminated tile out of hundreds decide
        /// the result, which is how this read 79 MB against a 36 MB control in a
        /// full run and passed comfortably in isolation. The property under test —
        /// does residency scale with overlap, does cropping raise peak — is
        /// systematic and present in EVERY tile, so the median estimates it at
        /// least as well and shrugs off sporadic neighbours.
        /// MAX, deliberately — do not "fix" this to a median.
        ///
        /// I tried that to shake off cross-suite noise and it silently broke the
        /// CONTROL: the O(hits) failure this suite exists to detect only appears on
        /// HIGH-overlap tiles, which are a minority, so the median is dominated by
        /// cheap tiles and the unbounded control read 25 MB where it must read
        /// hundreds. A robust statistic is right when the effect is systematic
        /// (see `AutoCropTests`, where a whole-canvas allocation raises every tile)
        /// and wrong when the effect lives in the tail, as it does here.
        ///
        /// Cross-suite contamination is handled by running this package serially —
        /// see `soren.config.mjs` — not by weakening the estimator.
        var transient: Int { stats.map { $0.peakBytes - $0.startBytes }.max() ?? 0 }
        static func median(_ v: [Int]) -> Int {
            guard !v.isEmpty else { return 0 }
            let s = v.sorted()
            return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
        }
        var loads: Int { stats.reduce(0) { $0 + $1.sourceLoads } }
        var maxHits: Int { stats.map(\.hits).max() ?? 0 }
    }

    /// Compose `count` full-canvas sources into a ONE-tile canvas and return the raw16
    /// bytes plus the per-tile telemetry.
    ///
    /// Every source is decoded/uploaded by the loader on demand (never pre-built and
    /// held by the test), so the compositor's own LRU and its command buffers are the
    /// only things keeping source memory alive — which is exactly what is being
    /// measured. `textureBudget` is deliberately smaller than one source, reproducing
    /// the device, where a 186 MB cache could hold one 195 MB frame.
    static func compose(count: Int, srcSide: Int, canvas: Int,
                        residencyBytes: Int, textureBudget: Int,
                        deghost: Bool, multiBand: Bool = true) throws -> Run? {
        guard let ctx = try? MetalContext() else { return nil }
        var comp = OutOfCoreCompositor(compute: .metal(ctx))
        comp.tileSize = canvas
        comp.chunkSize = canvas
        comp.inMemory = false
        comp.sourceResidencyBytes = residencyBytes

        // Each frame covers the whole canvas from a slightly different origin, so all
        // `count` of them are hits on the single tile and the blend has real overlap.
        let jobs = (0..<count).map { i -> OutOfCoreCompositor.WarpJob in
            let ox = -(srcSide - canvas) / 2 + (i % 4) - 2
            let oy = -(srcSide - canvas) / 2 + (i / 4) - 2
            return OutOfCoreCompositor.WarpJob(
                footprint: (x: ox, y: oy, w: srcSide, h: srcSide),
                index: i, srcW: srcSide, srcH: srcSide,
                feather: 32, weightExponent: 1,
                hInv: placement(ox, oy), canvasRefOrigin: SIMD2(0, 0))
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("out.png")

        // The sink is process-wide and Swift Testing runs suites concurrently, so a
        // neighbouring suite's compose lands here too. Stamp this compositor and drop
        // everything else — otherwise `maxHits` reads whatever the loudest concurrent
        // fixture happened to produce (observed as 3, then 5, on a 2-source fixture).
        let tag = Self.nextStatsTag()
        comp.statsTag = tag
        let sink = StatSink()
        OutOfCoreCompositor.tileStatsSink = { st in if st.tag == tag { sink.add(st) } }
        defer { OutOfCoreCompositor.tileStatsSink = nil }

        _ = try comp.compositeStreaming(
            jobs: jobs, canvasW: canvas, canvasH: canvas, bitDepth: .sixteen,
            textureBudget: textureBudget, mapBudget: 0,
            multiBand: multiBand, deghost: deghost, encodeOutput: false,
            loadSource: { i in
                // Fresh every call: the compositor owns the only reference.
                autoreleasepool {
                    guard let t = texture(pixels(side: srcSide, seed: i), side: srcSide, ctx.device)
                    else { return nil }
                    return (.metal(t), srcSide, srcSide)
                }
            },
            loadMap: nil, report: { _ in }, to: out)

        let raw = try Data(contentsOf: out.deletingPathExtension().appendingPathExtension("raw16"))
        return Run(raw: raw, stats: sink.all)
    }

    /// `tileStatsSink` is a `@Sendable` closure, so the collector has to be a reference
    /// type with its own lock rather than a captured `var`.
    final class StatSink: @unchecked Sendable {
        private let lock = NSLock()
        private var stats: [OutOfCoreCompositor.TileStat] = []
        func add(_ s: OutOfCoreCompositor.TileStat) { lock.lock(); stats.append(s); lock.unlock() }
        var all: [OutOfCoreCompositor.TileStat] { lock.lock(); defer { lock.unlock() }; return stats }
    }

    /// Monotonic, process-unique tag so concurrently-running composes cannot be
    /// mistaken for this test's own. Atomic because suites run in parallel.
    private static let statsTagCounter = ManagedAtomicCounter()
    static func nextStatsTag() -> Int { statsTagCounter.next() }

    final class ManagedAtomicCounter: @unchecked Sendable {
        private var value = 0
        private let lock = NSLock()
        func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
    }

    static func mb(_ b: Int) -> Int { b / 1_048_576 }

    // MARK: - The regression this shipped without

    @Test("Per-tile peak memory does not scale with the number of overlapping sources")
    func peakIsFlatInOverlapCount() async throws {
        // Gated: `phys_footprint` is per-process and Swift Testing runs suites
        // concurrently, so an ungated neighbour lands in this test's measurement.
        try await withMemoryGate {
            let srcSide = 2600                       // 27.0 MB as RGBA8 — a scale model of 48.8 MP
            let srcBytes = srcSide * srcSide * 4
            let canvas = 1024
            // One source fits the cache; two do not — the device's ratio (186 MB cache,
            // 195 MB frames), which is what makes the LRU unable to hide the problem.
            let texBudget = srcBytes + srcBytes / 2
            let residency = srcBytes + srcBytes / 2   // ⇒ one source per batch

            guard let few = try Self.compose(count: 2, srcSide: srcSide, canvas: canvas,
                                             residencyBytes: residency, textureBudget: texBudget,
                                             deghost: false),
                  let many = try Self.compose(count: 12, srcSide: srcSide, canvas: canvas,
                                              residencyBytes: residency, textureBudget: texBudget,
                                              deghost: false)
            else { print("RESIDENCY: no Metal device — skipping"); return }

            #expect(few.maxHits == 2)
            #expect(many.maxHits == 12)

            let growth = many.transient - few.transient
            print("RESIDENCY bounded: hits=2 Δ\(Self.mb(few.transient))MB  hits=12 Δ\(Self.mb(many.transient))MB "
                  + "growth=\(Self.mb(growth))MB (one source = \(Self.mb(srcBytes))MB, "
                  + "O(hits) would be +\(Self.mb(10 * srcBytes))MB)")

            // The whole point: ten extra overlapping frames must not cost ten extra frames
            // of RAM. Two frames' worth of slack absorbs allocator noise and the one source
            // the LRU legitimately holds.
            #expect(growth < 2 * srcBytes,
                    "per-tile transient grew \(Self.mb(growth))MB for 10 extra sources — residency is scaling with overlap again")

            // …and prove the measurement is capable of seeing the failure, rather than
            // being flat because it measures nothing: with residency unbounded (one command
            // buffer per tile, the pre-fix shape) the SAME compose holds every source at
            // once and the transient jumps.
            guard let unbounded = try Self.compose(count: 12, srcSide: srcSide, canvas: canvas,
                                                   residencyBytes: 1 << 40, textureBudget: texBudget,
                                                   deghost: false) else { return }
            print("RESIDENCY unbounded: hits=12 Δ\(Self.mb(unbounded.transient))MB "
                  + "(bounded Δ\(Self.mb(many.transient))MB, saved \(Self.mb(unbounded.transient - many.transient))MB)")
            #expect(unbounded.transient > many.transient + 4 * srcBytes,
                    "the unbounded control did not stack sources — this test can no longer detect the regression")

            // Bounding residency must not change a pixel (same run, both budgets).
            #expect(unbounded.raw == many.raw)
        }
    }

    @Test("Batch size changes memory only — the blend is bit-identical")
    func batchingIsBitIdentical() async throws {
        // Gated: `phys_footprint` is per-process and Swift Testing runs suites
        // concurrently, so an ungated neighbour lands in this test's measurement.
        try await withMemoryGate {
            let srcSide = 1400
            let srcBytes = srcSide * srcSide * 4
            let canvas = 768

            for deghost in [false, true] {
                // Deghost's detail bands are a running `wSel > best.a` argmax. It survives
                // batching only because the accumulator that holds it lives for the whole
                // tile; a winner recomputed per batch would give a different (and wrong)
                // image, so this comparison is the real check on that design.
                guard let single = try Self.compose(count: 9, srcSide: srcSide, canvas: canvas,
                                                    residencyBytes: 1 << 40,
                                                    textureBudget: 16 * srcBytes, deghost: deghost),
                      let batched = try Self.compose(count: 9, srcSide: srcSide, canvas: canvas,
                                                     residencyBytes: srcBytes,       // one per batch
                                                     textureBudget: 16 * srcBytes, deghost: deghost),
                      let paired = try Self.compose(count: 9, srcSide: srcSide, canvas: canvas,
                                                    residencyBytes: 2 * srcBytes,    // two per batch
                                                    textureBudget: 16 * srcBytes, deghost: deghost)
                else { print("BATCH: no Metal device — skipping"); return }

                #expect(batched.stats.first?.batchFlushes == 8, "expected one source per command buffer")
                #expect(paired.stats.first?.batchFlushes == 4, "expected two sources per command buffer")
                #expect(single.stats.first?.batchFlushes == 0, "expected a single command buffer")

                #expect(batched.raw == single.raw, "1-per-batch differs from unbatched (deghost=\(deghost))")
                #expect(paired.raw == single.raw, "2-per-batch differs from unbatched (deghost=\(deghost))")
            }
        }
    }

    @Test("A batch always admits at least one source, however large")
    func oversizedSourceStillProgresses() async throws {
        // Gated: `phys_footprint` is per-process and Swift Testing runs suites
        // concurrently, so an ungated neighbour lands in this test's measurement.
        try await withMemoryGate {
            let srcSide = 1200
            guard let run = try Self.compose(count: 4, srcSide: srcSide, canvas: 512,
                                             residencyBytes: 1,          // absurdly small
                                             textureBudget: 1, deghost: false)
            else { print("BATCH: no Metal device — skipping"); return }
            // 4 sources, one per batch ⇒ 3 flushes, and the canvas is composed (non-empty).
            #expect(run.stats.first?.batchFlushes == 3)
            #expect(run.raw.contains { $0 != 0 })
        }
    }

    // MARK: - The real capture that crashed

    /// The 16-frame, 48.8 MP capture that jetsam-killed a Release build on an iPhone
    /// 17 Pro Max, replayed on this machine with the device's memory budget forced via
    /// `PANO_AVAIL_MB` / `availMemoryOverrideMB`, and with the ARKit `SourceCamera`
    /// priors the device had — without those, registration lands a different canvas
    /// and never reproduces the high-overlap tiles that did the killing.
    ///
    /// Gated on the corpus being present (it is the user's own photographs, kept
    /// outside the repo and never redistributed) and on `POPPY_CRASH_CASE=1`, because
    /// it is a multi-minute full-resolution stitch.
    @Test("Device crash capture: per-tile peak stays bounded at every overlap count")
    func deviceCrashCapture() async throws {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("PanoOwlCorpus/device/crash-232mp-16frame")
        guard ProcessInfo.processInfo.environment["POPPY_CRASH_CASE"] == "1",
              FileManager.default.fileExists(atPath: dir.path), Stitcher.isOnline else {
            print("CRASHCASE: set POPPY_CRASH_CASE=1 with the corpus present — skipping"); return
        }
        let frames = try Self.loadManifest(dir)
        print("CRASHCASE: \(frames.count) frames")

        // The device reported avail=2838MB at run-start; force every budget decision
        // (in-memory gate, LRU sizes, residency) onto that number.
        Stitcher.availMemoryOverrideMB = 2838
        defer { Stitcher.availMemoryOverrideMB = nil }
        // POPPY_RESIDENCY_MB=<huge> replays the pre-fix shape (one command buffer per
        // tile) so the before/after numbers come from the same capture and binary.
        let unbounded = ProcessInfo.processInfo.environment["POPPY_RESIDENCY_MB"].flatMap(Int.init)
        Stitcher.sourceResidencyOverrideBytes = unbounded.map { $0 * 1_048_576 }
        defer { Stitcher.sourceResidencyOverrideBytes = nil }
        print("CRASHCASE: residency budget = "
              + (unbounded.map { "\($0)MB (override)" } ?? "\(Self.mb(Stitcher.sourceResidencyBudget()))MB"))

        // No tag filter here, unlike `compose(...)` above: this test drives the whole
        // engine, so the compositor is created inside `Stitcher` and cannot be stamped
        // from out here. It is safe because this case is opt-in (POPPY_CRASH_CASE=1)
        // and takes minutes on a 232 MP capture — it is never run alongside the
        // synthetic fixtures whose tiles would otherwise pollute it. If it ever
        // becomes part of the default run, `Stitcher` needs to forward a tag.
        let sink = StatSink()
        OutOfCoreCompositor.tileStatsSink = { sink.add($0) }
        defer { OutOfCoreCompositor.tileStatsSink = nil }

        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outDir) }

        var opts = StitchOptions(projection: .spherical, geometry: .rotational, bitDepth: .eight)
        opts.deghost = true
        let req = StitchRequest(images: frames.map { PanoSourceImage(url: $0.url) },
                                options: opts, outputDirectory: outDir,
                                sourceCameras: frames.map { $0.camera })
        // POPPY_SCRATCH=off replays the decode-per-tile-visit shape, so the decode count
        // and wall-clock before/after come from the same capture and the same binary.
        if ProcessInfo.processInfo.environment["POPPY_SCRATCH"] == "off" { Stitcher.scratchMode = .disabled }
        defer { Stitcher.scratchMode = .auto }
        Stitcher.lastSourceStats = nil
        let t0 = Date()
        let results = try await PanoEngine().stitch(req) { _ in }
        let secs = Date().timeIntervalSince(t0)
        // The thermal number: full-resolution JPEG decodes + RGBA8 conversions actually
        // performed. The compositor's `sourceLoads` counts LRU misses, which the
        // decode-once scratch turns into memory-maps rather than removing. This test
        // stitches through `PanoEngine`, so it reads the process-wide twin of the
        // stats hook — safe because it runs alone (POPPY_CRASH_CASE + a `--filter`).
        let src = Stitcher.lastSourceStats
        let decodes = src?.decodes ?? -1
        let r = try #require(results.first)
        // Output digest, so the decode-once and decode-per-visit replays of this
        // capture can be compared byte for byte across two separate runs (the
        // synthetic twin of this check is `SourceScratchTests`).
        let digest = SHA256.hash(data: try Data(contentsOf: r.outputURL))
            .map { String(format: "%02x", $0) }.joined()
        print("CRASHCASE: \(r.pixelWidth)x\(r.pixelHeight) "
              + "(\(r.pixelWidth * r.pixelHeight / 1_000_000) MP) in \(Int(secs))s, "
              + "\(decodes) full-resolution decodes for \(frames.count) frames, "
              + "scratch \(src?.scratchEnabled == true ? "on (\(src!.scratchFrames) frames, \(src!.scratchReuses) reloads, \(src!.scratchBytes / 1_048_576)MB)" : "off")")
        print("CRASHCASE: sha256 \(digest)  \(r.outputURL.lastPathComponent)")

        let stats = sink.all
        try #require(!stats.isEmpty, "no tiles were composed")
        Self.report(stats)

        guard unbounded == nil else { return }   // control run: measure, don't assert

        // Decode-once: on this capture the compose used to perform 1069 full-resolution
        // decodes for 16 frames (98% LRU miss rate — see `SourceScratch`). With room on
        // disk the scratch collapses that to one per frame; without room the gate falls
        // back to decoding per visit, which is slower but still correct, so the
        // assertion is conditioned on the same free-space check the gate makes.
        if ProcessInfo.processInfo.environment["POPPY_SCRATCH"] != "off",
           let free = SourceScratch.availableDiskBytes(at: outDir),
           free > 8 * SourceScratch.minimumFreeReserveBytes {
            #expect(decodes == frames.count,
                    "\(decodes) decodes for \(frames.count) frames — sources are being re-decoded per tile again")
        }

        // The property under test: the densest tiles must not cost meaningfully more
        // than the sparsest. Compare the worst tile at high overlap against the worst
        // at low overlap; on the device this gap was 1.5 GB → 3.1 GB.
        let low = stats.filter { $0.hits <= 3 }.map { $0.peakBytes - $0.startBytes }.max() ?? 0
        let high = stats.filter { $0.hits >= 7 }.map { $0.peakBytes - $0.startBytes }.max() ?? 0
        if high > 0, low > 0 {
            print("CRASHCASE: transient hits<=3 \(Self.mb(low))MB vs hits>=7 \(Self.mb(high))MB")
            #expect(high < low + 500 * 1_048_576,
                    "high-overlap tiles still cost \(Self.mb(high - low))MB more than low-overlap ones")
        }
        // Absolute ceiling: the device had 2838 MB of headroom and died at 3136 MB.
        let peak = stats.map(\.peakBytes).max() ?? 0
        #expect(peak < 2_400 * 1_048_576, "peak footprint \(Self.mb(peak))MB — still within jetsam range")
    }

    /// Per-overlap-count table, in the same shape as the device evidence.
    static func report(_ stats: [OutOfCoreCompositor.TileStat]) {
        print("CRASHCASE  hits | tiles | avg peak | max peak | avg Δ | max Δ | loads")
        for (lo, hi) in [(1, 3), (4, 6), (7, 8), (9, 99)] {
            let g = stats.filter { $0.hits >= lo && $0.hits <= hi }
            guard !g.isEmpty else { continue }
            let d = g.map { $0.peakBytes - $0.startBytes }
            let label = hi == 99 ? "\(lo)+" : "\(lo)-\(hi)"
            print(String(format: "CRASHCASE  %5@ | %5d | %5d MB | %5d MB | %4d MB | %4d MB | %5d",
                         label as NSString, g.count,
                         mb(g.reduce(0) { $0 + $1.peakBytes } / g.count),
                         mb(g.map(\.peakBytes).max() ?? 0),
                         mb(d.reduce(0, +) / d.count), mb(d.max() ?? 0),
                         g.reduce(0) { $0 + $1.sourceLoads }))
        }
        print("CRASHCASE  total source decodes: \(stats.reduce(0) { $0 + $1.sourceLoads }) "
              + "over \(stats.count) tiles, \(stats.reduce(0) { $0 + $1.hits }) source-visits")
    }

    /// Parse the capture manifest's per-frame ARKit camera priors.
    static func loadManifest(_ dir: URL) throws -> [(url: URL, camera: SourceCamera?)] {
        let data = try Data(contentsOf: dir.appendingPathComponent("manifest.json"))
        let entries = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        return entries.compactMap { e in
            guard let file = e["file"] as? String else { return nil }
            let url = dir.appendingPathComponent(file)
            guard let c = e["camera"] as? [String: Any],
                  let rot = (c["rotation"] as? [Double]).map({ $0.map(Float.init) }), rot.count == 9,
                  let f = (c["focalPx"] as? Double).map(Float.init),
                  let pp = (c["principalPoint"] as? [Double]).map({ $0.map(Float.init) }), pp.count == 2,
                  let rs = (c["referenceSize"] as? [Double]).map({ $0.map(Float.init) }), rs.count == 2
            else { return (url, nil) }
            // JSON stores the matrix in the same column-major order simd_float3x3 takes.
            let m = simd_float3x3(columns: (SIMD3(rot[0], rot[1], rot[2]),
                                            SIMD3(rot[3], rot[4], rot[5]),
                                            SIMD3(rot[6], rot[7], rot[8])))
            let g = (c["gravity"] as? [Double]).map { v -> SIMD3<Float> in
                SIMD3(Float(v[0]), Float(v[1]), Float(v[2]))
            }
            return (url, SourceCamera(rotation: m, focalPx: f,
                                      aspect: Float((c["aspect"] as? Double) ?? 1),
                                      principalPoint: SIMD2(pp[0], pp[1]),
                                      referenceSize: SIMD2(rs[0], rs[1]),
                                      gravity: g))
        }
    }
}
