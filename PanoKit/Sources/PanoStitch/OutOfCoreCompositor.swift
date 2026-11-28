import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@preconcurrency import Metal
import simd
import PanoTypes
import PanoMetal

/// Memory-bounded, arbitrarily-large stitching. Two modes:
///
///  • **In-memory** (`inMemory == true`, chosen when the job fits a RAM budget):
///    warped source footprints and the output canvas live in RAM, and the image is
///    encoded straight from memory — so the ONLY thing written to disk is the final
///    PNG/HEIC. This avoids the multi-gigabyte scratch writes that made iOS kill the
///    app for excessive disk I/O ("diskWrites" jetsam).
///
///  • **Out-of-core** (`inMemory == false`, for jobs too large for RAM): footprints
///    and the raw canvas stream through temp files so peak RAM stays ≈ one tile,
///    letting panoramas exceed device memory. Heavier on disk; used only when the
///    in-memory budget would be blown. The canvas is written to disk ONCE: at 8 bit
///    for an 8-bit HEIC, and straight into the final file when that is a BigTIFF.
///
/// Either way peak RAM is governed by tile/chunk size (out-of-core) or the budget
/// gate (in-memory), never the unbounded panorama resolution.
///
/// Two compute backends drive the per-tile pixel work — `.metal` (the GPU
/// kernels in Shaders.metal) and `.cpu` (their mirror in `CPUCompute`, for
/// CPU-only continued-processing tasks where iOS reclaims GPU work). The tile
/// loop, caches, IO, and encode are shared, so the backends cannot drift
/// structurally; per-pixel parity is pinned by `CPUBackendTests`.
struct OutOfCoreCompositor {

    /// Which engine runs the per-pixel work.
    enum Compute {
        case metal(MetalContext)
        case cpu
    }

    /// One cached source frame, in whichever representation the backend uses.
    enum Source {
        case metal(MTLTexture)
        case cpu(CPUCompute.Image)
    }

    let compute: Compute
    var tileSize = 1024      // output composite tile
    var chunkSize = 1024     // (kept: callers tune it alongside tileSize)
    /// Keep scratch in RAM and encode from memory (no temp files) — set by the
    /// Stitcher when the job fits the budget.
    var inMemory = false
    /// Fall back to the retired TWO-band split (one low/high separation at 1/8
    /// scale) instead of the Laplacian pyramid. Kept only so tests can measure
    /// the pyramid against what it replaced — never set in production.
    var legacyTwoBand = false

    /// Ceiling on the source + warp-map texture bytes ONE tile may hold live at once.
    ///
    /// A command buffer retains every resource its encoders bind until it *completes*,
    /// so encoding a whole tile's source loop into one buffer pins every overlapping
    /// frame's full-resolution texture simultaneously: peak RAM O(hits), not O(tile²).
    /// On the 232 MP / 16-frame capture that shipped this crash, a 48.8 MP source is
    /// ~195 MB as RGBA8 and the densest tiles overlapped 11 of them — 2.1 GB of source
    /// textures alone, on a device with 2.8 GB to spend. Splitting the loop into
    /// byte-bounded batches (commit + wait between them, see `SourceBatch`) lets Metal
    /// drop each batch before the next is built, which is what makes peak residency
    /// O(this) instead of O(hits).
    ///
    /// The default is a desktop-ish figure; `Stitcher` lowers it from LIVE available
    /// memory on device. It is a *residency* bound, never a quality or resolution
    /// bound — the arithmetic is identical at any batch size (accumulation is
    /// associative and every accumulator outlives the batch).
    var sourceResidencyBytes: Int = 384 * 1_048_576

    init(compute: Compute) {
        self.compute = compute
    }

    // MARK: - Laplacian pyramid geometry
    //
    // Five levels: the coarsest band is 1/16 of canvas resolution, so exposure /
    // colour cross-fade over ~32 canvas px (and with C1 continuity, through the
    // bilinear collapse chain) instead of the two-band split's single ~8 px step
    // — which is what removes the visible tone transition where a seam crosses a
    // smooth high-contrast gradient.

    static let pyramidLevels = 5

    /// Adjacent tiles must agree EXACTLY where they meet, and a pyramid is not
    /// shift-invariant: level k's sample grid is the padded origin plus multiples
    /// of 2^k. Flooring every tile's padded origin to a multiple of 2^(L−1)
    /// makes all tiles share one absolute grid, so overlapping padded regions
    /// decompose identically.
    static let pyramidAlign = 1 << (pyramidLevels - 1)          // 16

    /// Halo — canvas processed around each tile but not written back — derived
    /// from the pyramid's reach rather than guessed:
    ///   • analysis: G_k(p) gathers G_(k−1) over ±2 nodes around 2p, so the
    ///     level-0 footprint of a level-k node has radius ρ_k = ρ_(k−1) + 2^k,
    ///     i.e. ρ_k = 2^(k+1) − 2 → 30 px at level 4;
    ///   • synthesis: each bilinear upsample step pulls in ±1 coarser node, a
    ///     further τ_k = 2^(k+1) − 2 → another 30 px.
    /// An output pixel therefore depends on the warped canvas within
    /// ρ + τ = 2·(2^L − 2) = 60 px. 64 is that bound rounded up to a multiple of
    /// `pyramidAlign`; sweeping the halo against `tileBoundaryIdentity` shows
    /// tiles diverge at 32 and are bit-identical from 48 up, so this ships with
    /// ~16 px of measured margin on top of the analytic bound.
    ///
    /// Note the halo is only half the story: sources are also selected against
    /// the PADDED rect (see the tile loop), because a halo built from different
    /// content than the neighbour's is no halo at all.
    static let pyramidHalo = 64

    /// Constant multiplier on every blend weight (see `PyramidParams.scale`).
    static let pyramidWeightScale: Float = 256

    /// Level 0's detail steepness; halved per level so the blend widens as the
    /// band coarsens (level 0 near winner-take-all → base a plain weighted mean).
    static let pyramidBeta: Float = 8

    /// Coverage gate on the finest level's accumulated weight, chosen to trim the
    /// same sub-1%-coverage tail the two-band path's `Σw > 0.01` did: it is the
    /// level-0 weight a lone source with w = 0.01 contributes.
    static let pyramidGate: Float = pyramidWeightScale * 0.01 * expf(-pyramidBeta * 0.99)

    /// Deghost base-band trust floor — the scaled twin of the two-band path's
    /// 6.5e-5, below which the collapsed `pow(w,8)` sum stops being meaningful
    /// and the winner's own base is used instead.
    static let pyramidDeghostGate: Float = pyramidWeightScale * 6.5e-5

    /// Pixel dimensions of every pyramid level of a `w × h` padded tile.
    /// Successive halving with `ceil` means level k covers absolute canvas
    /// columns [origin + 2^k·i, origin + 2^k·(i+1)) — a function of the ALIGNED
    /// padded origin only, never of the tile's width, which is what lets two
    /// tiles of different sizes agree.
    static func levelSizes(_ w: Int, _ h: Int) -> [(w: Int, h: Int)] {
        var out: [(w: Int, h: Int)] = []
        var cw = max(1, w), ch = max(1, h)
        for _ in 0..<pyramidLevels {
            out.append((cw, ch))
            cw = max(1, (cw + 1) / 2); ch = max(1, (ch + 1) / 2)
        }
        return out
    }

    enum CompError: Error { case io(String) }

    // MARK: - Out-of-core scratch geometry
    //
    // Tiles are composed column-major into a row-major canvas file, so a tile lands
    // as one write per row. iOS charges disk writes by the blocks dirtied, not the
    // bytes passed in: a block that two tiles share is billed again for the second
    // tile if the kernel flushed it in between, which a seconds-per-tile compose on a
    // phone gives it every chance to do. The old 1024 px tiles (≤ 8 KB per row, at
    // arbitrary offsets) cost about twice the canvas that way — 10.6 GB in one
    // disk-writes report. So every row segment starts and ends on a block boundary:
    // scratch rows are padded to a whole number of blocks, and tiles are a whole
    // number of blocks wide. Only the last column's segment ends early, into padding
    // no other tile touches.

    /// arm64 page size — the coarsest granularity the writes have to respect.
    static let scratchBlockBytes = 16_384

    /// Row stride of the canvas this compositor writes to disk: `width` RGBA pixels
    /// of `bytesPerPixel` (8 for the `.raw16` scratch), padded to a whole number of
    /// blocks. Every reader of that file must stride by this, not by
    /// `width * bytesPerPixel`.
    static func scratchRowBytes(width: Int, bytesPerPixel: Int = 8) -> Int {
        (width * bytesPerPixel + scratchBlockBytes - 1) / scratchBlockBytes * scratchBlockBytes
    }

    /// Where composed rows land: the tight RGBA16 canvas in RAM, or a padded canvas on
    /// disk at 16 or 8 bits, optionally after a file header.
    struct CanvasLayout {
        var rowBytes: Int
        var bytesPerPixel = 8
        /// File offset of row 0 (a whole block, so rows stay aligned).
        var dataOffset = 0
    }

    /// The tile actually composed. Out of core, a production-sized tile is widened to
    /// a whole number of blocks and shortened to keep its AREA, which is what the
    /// per-tile working set scales with (1024² → 2048×512; 2048² is unchanged).
    /// Smaller tiles are only ever chosen by tests, and keep their shape.
    /// An 8-bit canvas fits twice the pixels in a block, so its tiles are twice as wide.
    func tileShape(bytesPerPixel: Int) -> (width: Int, height: Int) {
        guard !inMemory, tileSize >= 1024 else { return (tileSize, tileSize) }
        let blockPixels = Self.scratchBlockBytes / bytesPerPixel
        let width = (tileSize + blockPixels - 1) / blockPixels * blockPixels
        return (width, max(1, tileSize * tileSize / width))
    }

    // MARK: - Per-tile telemetry

    /// What one output tile cost. `peakBytes` is a POLLED maximum (see
    /// `FootprintProbe.Sampler`), not a point sample: the tile's working set is
    /// allocated and released inside the tile body, so reading `phys_footprint`
    /// after the tile returns reports the baseline and hides the spike entirely.
    struct TileStat: Sendable {
        var tx: Int, ty: Int, tw: Int, th: Int
        /// Sources overlapping this tile's PADDED rect — the overlap count the
        /// per-tile working set used to scale with.
        var hits: Int
        /// Footprint entering the tile. Tests assert on `peakBytes - startBytes`:
        /// `phys_footprint` is per-PROCESS, so an absolute number carries whatever
        /// every other concurrently-running suite has allocated.
        var startBytes: Int
        var peakBytes: Int
        var endBytes: Int
        /// Source decodes charged to this tile (LRU misses). `hits` of these per
        /// tile means every overlapping frame is re-decoded for every tile.
        var sourceLoads: Int
        /// Command-buffer flushes inside the tile (batch boundaries).
        var batchFlushes: Int
        /// Which compositor emitted this. The sink is process-wide but composes
        /// are not: Swift Testing runs suites concurrently, so a neighbouring
        /// suite's tiles land in whatever collector is installed. That is not
        /// theoretical — it read `maxHits` as 3 and then 5 on a fixture built to
        /// produce exactly 2, which looks precisely like a real residency
        /// regression. Readers MUST filter on their own tag.
        var tag: Int
    }

    /// Tag stamped onto every `TileStat` this compositor emits. A test sets a
    /// unique value and ignores everything else, which makes its measurement
    /// immune to any concurrent compose anywhere in the package.
    var statsTag: Int = 0

    /// Test hook: receives one `TileStat` per composed tile, from EVERY compositor
    /// in the process. Never set in production. Filter on `TileStat.tag`.
    nonisolated(unsafe) static var tileStatsSink: (@Sendable (TileStat) -> Void)?

    // MARK: - Streaming compositor (no footprint scratch — bounded RAM AND disk)

    /// One source's content-aware seam ownership (deghost path): pre-blurred mask at
    /// seam-canvas scale. Canvas px → mask px is `canvasPx·ratio + base` (base folds
    /// the canvas origin and the mask's warper corner together).
    struct SeamInfo {
        let bytes: [UInt8]
        let width: Int, height: Int
        let base: SIMD2<Float>
        let ratio: Float
    }

    /// One source's contribution: where it lands on the canvas + how to warp it.
    struct WarpJob {
        let footprint: (x: Int, y: Int, w: Int, h: Int)   // canvas coords (0-based)
        let index: Int                                    // source index for the loaders
        let srcW: Int, srcH: Int
        let feather: Float, weightExponent: Float
        let hInv: simd_float3x3?                          // planar (nil ⇒ projection via loadMap)
        let canvasRefOrigin: SIMD2<Int32>                // planar: reference coord of canvas (0,0)
        var seam: SeamInfo? = nil                        // deghost: seam-ownership modulation
    }

    /// A tile's source loop, split into byte-bounded command buffers.
    ///
    /// **Why this exists.** Metal command buffers retain every resource bound to them
    /// until completion. Encoding N overlapping sources into one buffer therefore holds
    /// N full-resolution source textures (plus N pairs of warp-map textures) live at the
    /// same instant, even though the tile only ever *reads* one at a time and even
    /// though the LRU source cache has long since evicted them. That is the O(hits)
    /// term that jetsam-killed a 232 MP stitch.
    ///
    /// **Why it is exact, not an approximation.** A batch boundary is a `commit` +
    /// `waitUntilCompleted` between two sources, and nothing else:
    ///
    ///  * every accumulator (`apyr`, `baseAcc`, `lowAcc`/`highAcc`/`lowBest`, `accum`)
    ///    is a `.private` texture created ONCE per tile and outlives every batch, so
    ///    partial results carry across untouched;
    ///  * the smooth-blend accumulate is `acc += v·w` — the sources are visited in the
    ///    same order as before, and the same additions are performed in the same
    ///    sequence, so even the floating-point rounding is unchanged;
    ///  * the deghost accumulate is a running `if (wSel > best.a)` argmax held in that
    ///    same persistent accumulator. It is therefore *already* global: the winner is
    ///    whichever source has won so far across all batches, not a per-batch winner.
    ///    (A per-batch winner WOULD be wrong — it would need a second pass to reconcile
    ///    — which is exactly why the winner state must stay in the tile-lifetime
    ///    accumulator and must never be re-created at a batch boundary.)
    ///  * the resolve / collapse / finish passes run after the loop, on the final batch.
    ///
    /// So a batch split changes when memory is released and nothing else. `bit-identical`
    /// here is a claim the tile-boundary and CPU/Metal-parity tests already enforce.
    final class SourceBatch {
        private let ctx: MetalContext
        private let budget: Int
        private(set) var cmd: MTLCommandBuffer
        private var liveBytes = 0
        private(set) var flushes = 0

        init(ctx: MetalContext, budget: Int) throws {
            self.ctx = ctx; self.budget = max(1, budget)
            self.cmd = try Self.makeBuffer(ctx)
        }

        /// Create a command buffer whose ONLY strong reference is the one returned.
        ///
        /// `makeCommandBuffer()` hands back an autoreleased object, so a buffer we
        /// retire mid-tile would otherwise stay alive — along with every source texture
        /// it retains — until the enclosing tile's pool drains, which is precisely the
        /// lifetime batching exists to shorten. Draining here makes `cmd = next` an
        /// actual deallocation.
        private static func makeBuffer(_ ctx: MetalContext) throws -> MTLCommandBuffer {
            try autoreleasepool {
                guard let c = ctx.commandQueue.makeCommandBuffer() else { throw CompError.io("gpu") }
                return c
            }
        }

        /// Call immediately BEFORE encoding a source's passes, with the bytes that
        /// source will pin (its texture + any per-tile map textures). Flushes first when
        /// the batch would exceed the budget — always admitting at least one source, so
        /// a single frame larger than the whole budget still makes progress instead of
        /// spinning.
        func admit(bytes: Int) throws {
            if liveBytes > 0, liveBytes + bytes > budget { try flush() }
            liveBytes += bytes
        }

        /// Commit + wait, then start a fresh buffer. The wait is what actually frees the
        /// batch: `commit` alone leaves the resources retained until the GPU is done.
        private func flush() throws {
            try complete()
            cmd = try Self.makeBuffer(ctx)   // releases the retired buffer + its resources
            liveBytes = 0; flushes += 1
        }

        /// Commit + wait the final buffer (the one carrying the resolve/collapse passes).
        func complete() throws {
            cmd.commit()
            cmd.waitUntilCompleted()
            if let e = cmd.error { throw CompError.io("batch \(e.localizedDescription)") }
        }
    }

    /// Composite by warping each source **directly into each output tile** — sources
    /// are warped on demand from an LRU source/map cache, and only the final image
    /// touches disk. Peak RAM ≈ one tile + a few cached sources, independent of the
    /// panorama's size; no per-source footprint scratch (which spilled gigabytes).
    /// `encodeOutput: false` (HDR layers) leaves the composed canvas as the `.raw16` sibling of
    /// `outputURL` and skips the image encode — the caller fuses the layer raws afterwards.
    /// Forces the out-of-core path so the raw file always exists.
    /// A source's warp map: per pano pixel, where to sample the source.
    /// `step` is the grid pitch in canvas pixels — 1 for the full-resolution
    /// maps the Metal path uses; the CPU path uses subsampled grids (the
    /// projection is smooth, so bilinear interpolation recovers full-res
    /// coordinates) so ALL sources' maps stay resident instead of a 256 MB
    /// map thrashing the cache on every tile.
    typealias WarpMap = (x: [Float], y: [Float], w: Int, h: Int, cx: Int, cy: Int, step: Int)

    /// What the canvas on disk has to be. A canvas too big for ImageIO goes out as a
    /// BigTIFF, and is composed straight into that file — writing a scratch first and
    /// converting it would put the whole canvas on disk twice. An 8-bit HEIC reads an
    /// 8-bit canvas, so it is composed at 8 bit. Everything else (16-bit PNG, 10-bit
    /// HEIC, HDR layers) needs the 16-bit scratch. The depth also decides the tile
    /// shape, which is why the compose and `reloadedSources` both ask here.
    func diskCanvas(width: Int, height: Int, bitDepth: BitDepth,
                    encodeOutput: Bool) -> (directTIFF: Bool, bytesPerPixel: Int) {
        let directTIFF = !inMemory && encodeOutput
            && Self.needsStreamingEncode(width: width, height: height, bitDepth: bitDepth)
        let narrow = !inMemory && encodeOutput
            && (bitDepth == .eight || (directTIFF && bitDepth != .sixteen))
        return (directTIFF, narrow ? 4 : 8)
    }

    /// Which sources `compositeStreaming` will ask `loadSource` for MORE THAN ONCE —
    /// the only ones worth keeping a decoded copy of on disk (see `SourceScratch`).
    ///
    /// Knowable before the first tile because nothing about the visit order depends on
    /// pixels: tiles run column-major, each asks for every job in `tileHits`, and the
    /// source cache is a `SourceLRU`. This replays that walk through the same three
    /// pieces the compose uses, without loading anything.
    func reloadedSources(jobs: [WarpJob], canvasW: Int, canvasH: Int,
                         bitDepth: BitDepth, encodeOutput: Bool,
                         textureBudget: Int, multiBand: Bool) -> Set<Int> {
        var lru = SourceLRU(budget: textureBudget)
        var loaded: Set<Int> = [], reloaded: Set<Int> = []
        let bytesPerPixel = diskCanvas(width: canvasW, height: canvasH, bitDepth: bitDepth,
                                       encodeOutput: encodeOutput).bytesPerPixel
        let (tileW, tileH) = tileShape(bytesPerPixel: bytesPerPixel)
        for tx in Swift.stride(from: 0, to: canvasW, by: tileW) {
            for ty in Swift.stride(from: 0, to: canvasH, by: tileH) {
                let hits = tileHits(jobs, tx: tx, ty: ty,
                                    tw: min(tileW, canvasW - tx), th: min(tileH, canvasH - ty),
                                    canvasW: canvasW, canvasH: canvasH, multiBand: multiBand)
                for job in hits {
                    if lru.contains(job.index) { lru.touch(job.index); continue }
                    if !loaded.insert(job.index).inserted { reloaded.insert(job.index) }
                    _ = lru.insert(job.index, bytes: job.srcW * job.srcH * 4)
                }
            }
        }
        return reloaded
    }

    /// The tile plus its blend halo, as canvas-clipped edges.
    private func paddedTile(tx: Int, ty: Int, tw: Int, th: Int, canvasW: Int, canvasH: Int,
                            multiBand: Bool) -> (x0: Int, y0: Int, x1: Int, y1: Int) {
        let halo = legacyTwoBand ? 96 : Self.pyramidHalo
        var x0 = max(0, tx - halo), y0 = max(0, ty - halo)
        if multiBand && !legacyTwoBand {
            x0 -= x0 % Self.pyramidAlign; y0 -= y0 % Self.pyramidAlign
        }
        return (x0, y0, min(canvasW, tx + tw + halo), min(canvasH, ty + th + halo))
    }

    /// The jobs one tile samples, in the order it asks for their sources.
    private func tileHits(_ jobs: [WarpJob], tx: Int, ty: Int, tw: Int, th: Int,
                          canvasW: Int, canvasH: Int, multiBand: Bool) -> [WarpJob] {
        let p = paddedTile(tx: tx, ty: ty, tw: tw, th: th, canvasW: canvasW, canvasH: canvasH, multiBand: multiBand)
        let region = multiBand ? (p.x0, p.y0, p.x1 - p.x0, p.y1 - p.y0) : (tx, ty, tw, th)
        return jobs.filter { rectsIntersect(($0.footprint.x, $0.footprint.y, $0.footprint.w, $0.footprint.h), region) }
    }

    /// Least-recently-used bookkeeping for the source cache. The newest entry is never
    /// evicted, so one source larger than the whole budget still loads.
    struct SourceLRU {
        let budget: Int
        private(set) var bytes = 0
        private var order: [Int] = []
        private var sizes: [Int: Int] = [:]

        init(budget: Int) { self.budget = budget }

        func contains(_ i: Int) -> Bool { sizes[i] != nil }

        mutating func touch(_ i: Int) { order.removeAll { $0 == i }; order.append(i) }

        /// Add a source; returns the ones evicted to make room.
        mutating func insert(_ i: Int, bytes n: Int) -> [Int] {
            sizes[i] = n; order.append(i); bytes += n
            var evicted: [Int] = []
            while bytes > budget, order.count > 1 {
                let old = order.removeFirst()
                bytes -= sizes.removeValue(forKey: old) ?? 0
                evicted.append(old)
            }
            return evicted
        }
    }

    func compositeStreaming(jobs: [WarpJob], canvasW: Int, canvasH: Int, bitDepth: BitDepth,
                            textureBudget: Int, mapBudget: Int, multiBand: Bool = false, deghost: Bool = false,
                            encodeOutput: Bool = true, xmpPacket: Data? = nil,
                            loadSource: (Int) -> (source: Source, width: Int, height: Int)?,
                            loadMap: ((Int) -> WarpMap?)?,
                            report: (Double) -> Void,
                            to outputURL: URL) throws -> (w: Int, h: Int) {
        precondition(encodeOutput || !inMemory, "encodeOutput:false requires the out-of-core path (raw file)")
        let (directTIFF, bytesPerPixel) = diskCanvas(width: canvasW, height: canvasH,
                                                     bitDepth: bitDepth, encodeOutput: encodeOutput)
        // In RAM the canvas is tight (it is handed to the encoder as is); on disk its
        // rows are padded so tile writes stay block-aligned.
        let layout = CanvasLayout(
            rowBytes: inMemory ? canvasW * 8 : Self.scratchRowBytes(width: canvasW, bytesPerPixel: bytesPerPixel),
            bytesPerPixel: bytesPerPixel,
            dataOffset: directTIFF ? Self.scratchBlockBytes : 0)
        let (tileW, tileH) = tileShape(bytesPerPixel: bytesPerPixel)
        var rawData = inMemory ? [UInt8](repeating: 0, count: layout.rowBytes * canvasH) : []
        let base = outputURL.deletingPathExtension()
        let tiffURL = base.appendingPathExtension("tiff")
        // The BigTIFF takes its final name only once complete: the caller treats a
        // `.tiff` sibling as the finished panorama.
        let canvasURL = base.appendingPathExtension(
            directTIFF ? "tiff.partial" : bytesPerPixel == 4 ? "raw8" : "raw16")
        let pixelBytes = layout.rowBytes * canvasH
        var outFH: FileHandle?
        // The HDR layer raw outlives this call; every other file here is scratch (a
        // finished BigTIFF has been renamed away by then).
        defer { if !inMemory && encodeOutput { try? FileManager.default.removeItem(at: canvasURL) } }
        if !inMemory {
            FileManager.default.createFile(atPath: canvasURL.path, contents: nil)
            guard let h = try? FileHandle(forWritingTo: canvasURL) else { throw CompError.io("out open") }
            try h.truncate(atOffset: UInt64(layout.dataOffset + pixelBytes)); outFH = h
            if directTIFF {
                try h.seek(toOffset: 0)          // truncate leaves the position at the end
                h.write(StreamingTIFF.header)
            }
        }

        // Metal pipelines, created once when that backend drives the tiles.
        struct MetalPipes {
            let ctx: MetalContext
            let clear, warpH, warpM, normalize: MTLComputePipelineState
            let warpColorH, warpColorM: MTLComputePipelineState?
            let downsample, bandAcc, bandRes: MTLComputePipelineState?          // legacy two-band
            let pyrDown, pyrAcc, pyrBase, pyrCollapse, pyrFinish: MTLComputePipelineState?
        }
        let pipes: MetalPipes?
        switch compute {
        case .metal(let ctx):
            let pyramid = multiBand && !legacyTwoBand
            let twoBand = multiBand && legacyTwoBand
            pipes = MetalPipes(ctx: ctx,
                               clear: try ctx.pipeline("clear_rgba"),
                               warpH: try ctx.pipeline("warp_accumulate_homography"),
                               warpM: try ctx.pipeline("warp_maps_accumulate"),
                               normalize: try ctx.pipeline("normalize_accum"),
                               warpColorH: multiBand ? try ctx.pipeline("warp_color_homography") : nil,
                               warpColorM: multiBand ? try ctx.pipeline("warp_color_maps") : nil,
                               downsample: twoBand ? try ctx.pipeline("downsample_box") : nil,
                               bandAcc: twoBand ? try ctx.pipeline(deghost ? "band_accumulate_deghost" : "band_accumulate") : nil,
                               bandRes: twoBand ? try ctx.pipeline(deghost ? "band_resolve_deghost" : "band_resolve") : nil,
                               pyrDown: pyramid ? try ctx.pipeline("pyr_down") : nil,
                               pyrAcc: pyramid ? try ctx.pipeline(deghost ? "pyr_accumulate_deghost" : "pyr_accumulate") : nil,
                               pyrBase: pyramid && deghost ? try ctx.pipeline("pyr_resolve_base_deghost") : nil,
                               pyrCollapse: pyramid ? try ctx.pipeline("pyr_collapse") : nil,
                               pyrFinish: pyramid ? try ctx.pipeline("pyr_finish") : nil)
        case .cpu:
            pipes = nil
        }
        // Seam-ownership masks as R8 textures, one per source that has one (small —
        // seam-canvas scale — so they all stay resident for the whole compose).
        // `dummySeamTex` (1×1 white) satisfies the kernel's binding for seam-less
        // jobs; SeamParams.ratio <= 0 makes the kernel skip sampling it.
        var seamTextures: [Int: MTLTexture] = [:]
        var dummySeamTex: MTLTexture?
        if case .metal(let ctx) = compute, multiBand, deghost {
            let dDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 1, height: 1, mipmapped: false)
            dDesc.usage = [.shaderRead]; dDesc.storageMode = .shared
            dummySeamTex = ctx.device.makeTexture(descriptor: dDesc)
            var white: UInt8 = 255
            dummySeamTex?.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &white, bytesPerRow: 1)
            for job in jobs {
                guard let s = job.seam, seamTextures[job.index] == nil else { continue }
                let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm,
                                                                    width: s.width, height: s.height,
                                                                    mipmapped: false)
                desc.usage = [.shaderRead]; desc.storageMode = .shared
                guard let tex = ctx.device.makeTexture(descriptor: desc) else { continue }
                s.bytes.withUnsafeBufferPointer { bp in
                    tex.replace(region: MTLRegionMake2D(0, 0, s.width, s.height), mipmapLevel: 0,
                                withBytes: bp.baseAddress!, bytesPerRow: s.width)
                }
                seamTextures[job.index] = tex
            }
        }
        let bandFactor = 8
        let levels = Self.pyramidLevels

        // LRU caches keyed by source index.
        var texCache: [Int: (source: Source, w: Int, h: Int)] = [:]
        var texLRU = SourceLRU(budget: textureBudget)
        // Decode counter. A tile whose `sourceLoads` equals its `hits` re-decoded EVERY
        // overlapping frame — which is both the wall-clock and the thermal cost of a
        // cache too small to hold a tile's working set (see the tiles-done diag).
        var sourceLoads = 0
        func source(_ i: Int) -> (Source, Int, Int)? {
            if let e = texCache[i] { texLRU.touch(i); return (e.source, e.w, e.h) }
            guard let l = loadSource(i) else { return nil }
            sourceLoads += 1
            texCache[i] = (l.source, l.width, l.height)
            for old in texLRU.insert(i, bytes: l.width * l.height * 4) { texCache[old] = nil }
            return (l.source, l.width, l.height)
        }
        var mapCache: [Int: (map: WarpMap, bytes: Int)] = [:]
        var mapOrder: [Int] = [], mapBytes = 0
        func map(_ i: Int) -> WarpMap? {
            if let e = mapCache[i] { mapOrder.removeAll { $0 == i }; mapOrder.append(i); return e.map }
            guard let m = loadMap?(i) else { return nil }
            let bytes = m.x.count * 8
            mapCache[i] = (m, bytes); mapOrder.append(i); mapBytes += bytes
            while mapBytes > mapBudget, mapOrder.count > 1, let old = mapOrder.first {
                mapOrder.removeFirst(); if let e = mapCache.removeValue(forKey: old) { mapBytes -= e.bytes }
            }
            return m
        }

        // Fine-grained progress: the system force-expires continued-processing
        // tasks that look stalled, and a CPU compose can spend MINUTES per
        // tile column — so report per tile (and per source within a tile on
        // the CPU branches), never per column.
        let totalTiles = max(1, ((canvasW + tileW - 1) / tileW) * ((canvasH + tileH - 1) / tileH))
        var doneTiles = 0

        // One polling thread for the whole tile loop: the per-tile transient lives and
        // dies inside the tile body, so a point sample taken between tiles reads the
        // baseline and reports no spike at all.
        let tilePeak = FootprintProbe.Sampler()
        defer { tilePeak.stop() }
        _ = tilePeak.takePeak()   // arm from the pre-loop baseline

        // Column-major tile order: a source loaded for an x-band is reused down its
        // whole height before it's evicted (good cache locality for wide panoramas).
        var tx = 0
        while tx < canvasW {
            let tw = min(tileW, canvasW - tx)
            var ty = 0
            while ty < canvasH {
                let th = min(tileH, canvasH - ty)
                try Task.checkCancellation()   // user aborted the stitch → stop promptly
                let tileBase = Double(doneTiles) / Double(totalTiles)
                try autoreleasepool {
                    // Multi-band composes the tile PLUS a halo, and the halo is only
                    // useful if it holds the same canvas the neighbouring tile sees —
                    // so sources are selected against the PADDED rect. (Filtering on
                    // the bare tile silently dropped any frame that missed the tile
                    // but overlapped its halo, so the bands near that edge were built
                    // from different content than next door: a seam at the tile edge
                    // that no amount of halo could fix.)
                    let (px0, py0, px1, py1) = paddedTile(tx: tx, ty: ty, tw: tw, th: th,
                                                          canvasW: canvasW, canvasH: canvasH, multiBand: multiBand)
                    let hits = tileHits(jobs, tx: tx, ty: ty, tw: tw, th: th,
                                        canvasW: canvasW, canvasH: canvasH, multiBand: multiBand)
                    if hits.isEmpty { return }
                    let loads0 = sourceLoads
                    let fp0 = Stitcher.footprintBytes()
                    var batchFlushes = 0
                    defer {
                        // Report the POLLED peak for this tile, not the footprint left
                        // standing after it — the working set is gone by the time the
                        // tile returns, which is how an O(hits) spike hid in a log that
                        // showed a flat cache the whole run.
                        let peak = tilePeak.takePeak(), end = Stitcher.footprintBytes()
                        let mb = { (b: Int) in b / 1_048_576 }
                        Self.tileStatsSink?(TileStat(tx: tx, ty: ty, tw: tw, th: th, hits: hits.count,
                                                     startBytes: fp0, peakBytes: peak, endBytes: end,
                                                     sourceLoads: sourceLoads - loads0,
                                                     batchFlushes: batchFlushes, tag: statsTag))
                        Stitcher.diag("  tile \(tx),\(ty) \(tw)x\(th) hits=\(hits.count) inMem=\(inMemory) cpu=\(pipes == nil) peak=\(mb(peak))MB (+\(mb(peak - fp0))MB) fp=\(mb(end))MB avail=\(Stitcher.availMB())MB texCacheMB=\(mb(texLRU.bytes)) mapCacheMB=\(mb(mapBytes)) loads=\(sourceLoads - loads0) batches=\(batchFlushes + 1)")
                    }

                    if multiBand {
                        // Process the tile + a halo so the low-frequency bands are
                        // continuous across tile boundaries; write only the tile back.
                        // The padded ORIGIN is floored to the pyramid's alignment so
                        // every tile decomposes the canvas on one shared grid — with a
                        // sufficient halo that makes overlapping padded regions agree
                        // to the last bit, which is what keeps tile seams invisible.
                        let pw = px1 - px0, ph = py1 - py0
                        let lw = (pw + bandFactor - 1) / bandFactor, lh = (ph + bandFactor - 1) / bandFactor

                        if !legacyTwoBand {
                            let sizes = Self.levelSizes(pw, ph)
                            if let pipes, let warpColorH = pipes.warpColorH, let warpColorM = pipes.warpColorM,
                               let pyrDown = pipes.pyrDown, let pyrAcc = pipes.pyrAcc,
                               let pyrCollapse = pipes.pyrCollapse, let pyrFinish = pipes.pyrFinish {
                                let ctx = pipes.ctx
                                // gpyr: the CURRENT source's Gaussian pyramid (gpyr[0] is its
                                // warped colour). apyr: the shared blend accumulator pyramid —
                                // apyr[0] is CPU-readable and receives the collapsed result IN
                                // PLACE, so there is no separate output texture. Total per-tile
                                // working set ≈ 2·(4/3) tiles + the tiny deghost base, i.e. LESS
                                // than the two-band path's five full-tile textures.
                                var gpyr: [MTLTexture] = [], apyr: [MTLTexture] = []
                                for (i, s) in sizes.enumerated() {
                                    guard let g = ctx.makeWorkingTexture(width: s.w, height: s.h),
                                          let a = ctx.makeWorkingTexture(width: s.w, height: s.h, cpuReadable: i == 0)
                                    else { throw CompError.io("gpu") }
                                    gpyr.append(g); apyr.append(a)
                                }
                                let base = sizes[levels - 1]
                                let baseAcc = deghost ? ctx.makeWorkingTexture(width: base.w, height: base.h) : nil
                                if deghost && baseAcc == nil { throw CompError.io("gpu") }
                                // All accumulators above are created ONCE and outlive every
                                // batch — including the deghost `best`/`baseAcc` state, which
                                // is what keeps the winner-take-all argmax global rather than
                                // per-batch. Only the SOURCE-side textures are batched.
                                let batch = try SourceBatch(ctx: ctx, budget: sourceResidencyBytes)
                                defer { batchFlushes = batch.flushes }
                                for (i, a) in (apyr + (baseAcc.map { [$0] } ?? [])).enumerated() {
                                    let s = i < levels ? sizes[i] : base
                                    if let enc = batch.cmd.makeComputeCommandEncoder() {
                                        enc.setTexture(a, index: 0)
                                        ctx.dispatch2D(enc, pipeline: pipes.clear, width: s.w, height: s.h); enc.endEncoding()
                                    }
                                }
                                // Bytes this source pins in the command buffer until it
                                // completes: its full-resolution texture plus, on the
                                // warp-map path, the pair of r32Float map textures.
                                let mapTexBytes = pw * ph * 4 * 2
                                for job in hits {
                                    try batch.admit(bytes: job.srcW * job.srcH * 4
                                                         + (job.hInv == nil ? mapTexBytes : 0))
                                    // Per-source pool: Metal hands back AUTORELEASED textures and
                                    // encoders, so without a drain here a source evicted from the
                                    // LRU still lives until the whole TILE's pool drains — the
                                    // batching above would then bound nothing. (`continue` cannot
                                    // cross a closure, so the guards below return instead.)
                                    autoreleasepool {
                                    let cmd = batch.cmd
                                    guard case .metal(let src)? = source(job.index)?.0 else { return }
                                    if let hInv = job.hInv {
                                        guard let enc = cmd.makeComputeCommandEncoder() else { return }
                                        var p = WarpHomographyParams(hInv: hInv,
                                            canvasOrigin: SIMD2(job.canvasRefOrigin.x + Int32(px0), job.canvasRefOrigin.y + Int32(py0)),
                                            srcW: Int32(job.srcW), srcH: Int32(job.srcH), featherMargin: job.feather, weightExponent: 1)
                                        enc.setTexture(src, index: 0); enc.setTexture(gpyr[0], index: 1)
                                        enc.setBytes(&p, length: MemoryLayout<WarpHomographyParams>.stride, index: 0)
                                        ctx.dispatch2D(enc, pipeline: warpColorH, width: pw, height: ph); enc.endEncoding()
                                    } else {
                                        guard let m = map(job.index) else { return }
                                        let (xs, ys) = Self.sliceMap(m, px0: px0, py0: py0, pw: pw, ph: ph)
                                        guard let xt = floatTexture(xs, width: pw, height: ph),
                                              let yt = floatTexture(ys, width: pw, height: ph),
                                              let enc = cmd.makeComputeCommandEncoder() else { return }
                                        var p = WarpMapParams(tileOrigin: SIMD2(0, 0), tileW: Int32(pw), tileH: Int32(ph),
                                                              srcW: Int32(job.srcW), srcH: Int32(job.srcH), featherMargin: job.feather, weightExponent: 1)
                                        enc.setTexture(src, index: 0); enc.setTexture(xt, index: 1); enc.setTexture(yt, index: 2); enc.setTexture(gpyr[0], index: 3)
                                        enc.setBytes(&p, length: MemoryLayout<WarpMapParams>.stride, index: 0)
                                        ctx.dispatch2D(enc, pipeline: warpColorM, width: pw, height: ph); enc.endEncoding()
                                    }
                                    for k in 1..<levels {
                                        guard let enc = cmd.makeComputeCommandEncoder() else { continue }
                                        enc.setTexture(gpyr[k - 1], index: 0); enc.setTexture(gpyr[k], index: 1)
                                        ctx.dispatch2D(enc, pipeline: pyrDown, width: sizes[k].w, height: sizes[k].h); enc.endEncoding()
                                    }
                                    for k in 0..<levels {
                                        guard let enc = cmd.makeComputeCommandEncoder() else { continue }
                                        let isBase = k == levels - 1
                                        var p = PyramidParams(isBase: isBase, hasCoarser: !isBase,
                                                              beta: Self.pyramidBeta / Float(1 << k),
                                                              scale: Self.pyramidWeightScale)
                                        enc.setTexture(gpyr[k], index: 0)
                                        enc.setTexture(gpyr[min(k + 1, levels - 1)], index: 1)
                                        enc.setTexture(apyr[k], index: 2)
                                        if deghost {
                                            enc.setTexture(baseAcc, index: 3)
                                            enc.setTexture(seamTextures[job.index] ?? dummySeamTex, index: 4)
                                            // Level-k pixel gid ↔ padded-tile pixel gid·2^k, so the
                                            // canvas→mask ratio scales with the level; the offset
                                            // (which already folds in the padded origin) does not.
                                            var sp = job.seam.map {
                                                SeamParams(offset: $0.base + SIMD2(Float(px0), Float(py0)) * $0.ratio,
                                                           ratio: $0.ratio * Float(1 << k))
                                            } ?? SeamParams(offset: .zero, ratio: 0)
                                            enc.setBytes(&sp, length: MemoryLayout<SeamParams>.stride, index: 1)
                                        }
                                        enc.setBytes(&p, length: MemoryLayout<PyramidParams>.stride, index: 0)
                                        ctx.dispatch2D(enc, pipeline: pyrAcc, width: sizes[k].w, height: sizes[k].h); enc.endEncoding()
                                    }
                                    }   // autoreleasepool (one source)
                                }
                                if deghost, let pyrBase = pipes.pyrBase, let baseAcc,
                                   let enc = batch.cmd.makeComputeCommandEncoder() {
                                    var p = PyramidParams(gate: Self.pyramidDeghostGate)
                                    enc.setTexture(baseAcc, index: 0); enc.setTexture(apyr[levels - 1], index: 1)
                                    enc.setBytes(&p, length: MemoryLayout<PyramidParams>.stride, index: 0)
                                    ctx.dispatch2D(enc, pipeline: pyrBase, width: base.w, height: base.h); enc.endEncoding()
                                }
                                // Collapse coarse → fine. Deghost's detail levels hold the
                                // winner's own coefficients (already single-source), so only
                                // the smooth-blend path normalizes by the weight sum.
                                for k in stride(from: levels - 1, through: 0, by: -1) {
                                    guard let enc = batch.cmd.makeComputeCommandEncoder() else { continue }
                                    var p = PyramidParams(normalize: !deghost, hasCoarser: k < levels - 1)
                                    enc.setTexture(apyr[k], index: 0)
                                    // Never bind apyr[k] to both slots (read_write + sample);
                                    // the coarser slot is unused at the base level.
                                    enc.setTexture(k < levels - 1 ? apyr[k + 1] : gpyr[k], index: 1)
                                    enc.setBytes(&p, length: MemoryLayout<PyramidParams>.stride, index: 0)
                                    ctx.dispatch2D(enc, pipeline: pyrCollapse, width: sizes[k].w, height: sizes[k].h); enc.endEncoding()
                                }
                                if let enc = batch.cmd.makeComputeCommandEncoder() {
                                    // Deghost gates on the winner's RAW coverage weight (the same
                                    // 0.01 the two-band resolve used); the smooth path on the
                                    // finest level's accumulated weight.
                                    var p = PyramidParams(gate: deghost ? 0.01 : Self.pyramidGate)
                                    enc.setTexture(apyr[0], index: 0)
                                    enc.setBytes(&p, length: MemoryLayout<PyramidParams>.stride, index: 0)
                                    ctx.dispatch2D(enc, pipeline: pyrFinish, width: pw, height: ph); enc.endEncoding()
                                }
                                try batch.complete()
                                try writeTile(apyr[0], srcX: tx - px0, srcY: ty - py0, tx: tx, ty: ty, tw: tw, th: th,
                                              canvasH: canvasH, layout: layout, rawData: &rawData, useMemory: inMemory, file: outFH)
                            } else {
                                // CPU twin of the Metal pyramid tile above — same passes,
                                // same order, CPUCompute mirrors of the same kernels.
                                var gpyr = sizes.map { CPUCompute.makeTile(width: $0.w, height: $0.h) }
                                var apyr = sizes.map { CPUCompute.makeTile(width: $0.w, height: $0.h) }
                                let base = sizes[levels - 1]
                                var baseAcc = deghost ? CPUCompute.makeTile(width: base.w, height: base.h) : []
                                let empty = CPUCompute.Tile()
                                for (jn, job) in hits.enumerated() {
                                    defer { report(tileBase + Double(jn + 1) / Double(hits.count) / Double(totalTiles)) }
                                    guard case .cpu(let src)? = source(job.index)?.0 else { continue }
                                    if let hInv = job.hInv {
                                        CPUCompute.warpColorHomography(src: src, dst: &gpyr[0], tw: pw, th: ph,
                                                                       hInv: hInv,
                                                                       canvasOrigin: SIMD2(job.canvasRefOrigin.x + Int32(px0), job.canvasRefOrigin.y + Int32(py0)),
                                                                       srcW: job.srcW, srcH: job.srcH)
                                    } else {
                                        guard let m = map(job.index) else { continue }
                                        let (xs, ys) = Self.sliceMap(m, px0: px0, py0: py0, pw: pw, ph: ph)
                                        CPUCompute.warpColorMaps(src: src, dst: &gpyr[0], tw: pw, th: ph,
                                                                 xs: xs, ys: ys, srcW: job.srcW, srcH: job.srcH)
                                    }
                                    for k in 1..<levels {
                                        let prev = gpyr[k - 1]
                                        CPUCompute.pyrDown(src: prev, sw: sizes[k - 1].w, sh: sizes[k - 1].h,
                                                           dst: &gpyr[k], dw: sizes[k].w, dh: sizes[k].h)
                                    }
                                    for k in 0..<levels {
                                        let isBase = k == levels - 1
                                        let coarser = isBase ? empty : gpyr[k + 1]
                                        let cs = sizes[min(k + 1, levels - 1)]
                                        if deghost {
                                            CPUCompute.pyrAccumulateDeghost(cur: gpyr[k], w: sizes[k].w, h: sizes[k].h,
                                                                            coarser: coarser, cw: cs.w, ch: cs.h,
                                                                            best: &apyr[k], baseAcc: &baseAcc,
                                                                            isBase: isBase, hasCoarser: !isBase,
                                                                            scale: Self.pyramidWeightScale,
                                                                            seamMask: job.seam?.bytes,
                                                                            seamW: job.seam?.width ?? 0, seamH: job.seam?.height ?? 0,
                                                                            seamOffset: (job.seam?.base ?? .zero) + SIMD2(Float(px0), Float(py0)) * (job.seam?.ratio ?? 0),
                                                                            seamRatio: (job.seam?.ratio ?? 0) * Float(1 << k))
                                        } else {
                                            CPUCompute.pyrAccumulate(cur: gpyr[k], w: sizes[k].w, h: sizes[k].h,
                                                                     coarser: coarser, cw: cs.w, ch: cs.h,
                                                                     acc: &apyr[k], isBase: isBase, hasCoarser: !isBase,
                                                                     beta: Self.pyramidBeta / Float(1 << k),
                                                                     scale: Self.pyramidWeightScale)
                                        }
                                    }
                                }
                                if deghost {
                                    CPUCompute.pyrResolveBaseDeghost(baseAcc: baseAcc, best: &apyr[levels - 1],
                                                                     width: base.w, height: base.h,
                                                                     gate: Self.pyramidDeghostGate)
                                }
                                for k in stride(from: levels - 1, through: 0, by: -1) {
                                    let coarser = k < levels - 1 ? apyr[k + 1] : empty
                                    let cs = sizes[min(k + 1, levels - 1)]
                                    CPUCompute.pyrCollapse(acc: &apyr[k], width: sizes[k].w, height: sizes[k].h,
                                                           coarser: coarser, cw: cs.w, ch: cs.h,
                                                           normalize: !deghost, hasCoarser: k < levels - 1)
                                }
                                CPUCompute.pyrFinish(&apyr[0], width: pw, height: ph,
                                                     gate: deghost ? 0.01 : Self.pyramidGate)
                                try writeTileCPU(apyr[0], stride: pw, srcX: tx - px0, srcY: ty - py0, tx: tx, ty: ty, tw: tw, th: th,
                                                 canvasH: canvasH, layout: layout, rawData: &rawData, useMemory: inMemory, file: outFH)
                            }
                            return
                        }

                        if let pipes, let warpColorH = pipes.warpColorH, let warpColorM = pipes.warpColorM,
                           let downsample = pipes.downsample, let bandAcc = pipes.bandAcc, let bandRes = pipes.bandRes {
                            let ctx = pipes.ctx
                            guard let color = ctx.makeWorkingTexture(width: pw, height: ph),
                                  let lowSmall = ctx.makeWorkingTexture(width: lw, height: lh),
                                  let lowAcc = ctx.makeWorkingTexture(width: pw, height: ph),
                                  let highAcc = ctx.makeWorkingTexture(width: pw, height: ph),
                                  let outTex = ctx.makeWorkingTexture(width: pw, height: ph, cpuReadable: true)
                            else { throw CompError.io("gpu") }
                            // Deghost keeps the winner's own low band as the precision
                            // fallback for the resolve (see band_resolve_deghost).
                            let lowBest = deghost ? ctx.makeWorkingTexture(width: pw, height: ph) : nil
                            if deghost && lowBest == nil { throw CompError.io("gpu") }
                            let batch = try SourceBatch(ctx: ctx, budget: sourceResidencyBytes)
                            defer { batchFlushes = batch.flushes }
                            for acc in [lowAcc, highAcc] + (lowBest.map { [$0] } ?? []) {
                                if let enc = batch.cmd.makeComputeCommandEncoder() {
                                    enc.setTexture(acc, index: 0); ctx.dispatch2D(enc, pipeline: pipes.clear, width: pw, height: ph); enc.endEncoding()
                                }
                            }
                            // High band is blended near-winner-take-all (sharp detail, no
                            // cross-blur ghosting); the low band stays smooth (exposure).
                            var band = BandParams(factor: Int32(bandFactor), exponent: 8)
                            let mapTexBytes = pw * ph * 4 * 2
                            for job in hits {
                                try batch.admit(bytes: job.srcW * job.srcH * 4
                                                     + (job.hInv == nil ? mapTexBytes : 0))
                                // Per-source pool — see the pyramid path.
                                autoreleasepool {
                                let cmd = batch.cmd
                                guard case .metal(let src)? = source(job.index)?.0 else { return }
                                if let hInv = job.hInv {
                                    guard let enc = cmd.makeComputeCommandEncoder() else { return }
                                    var p = WarpHomographyParams(hInv: hInv,
                                        canvasOrigin: SIMD2(job.canvasRefOrigin.x + Int32(px0), job.canvasRefOrigin.y + Int32(py0)),
                                        srcW: Int32(job.srcW), srcH: Int32(job.srcH), featherMargin: job.feather, weightExponent: 1)
                                    enc.setTexture(src, index: 0); enc.setTexture(color, index: 1)
                                    enc.setBytes(&p, length: MemoryLayout<WarpHomographyParams>.stride, index: 0)
                                    ctx.dispatch2D(enc, pipeline: warpColorH, width: pw, height: ph); enc.endEncoding()
                                } else {
                                    guard let m = map(job.index) else { return }
                                    let (xs, ys) = Self.sliceMap(m, px0: px0, py0: py0, pw: pw, ph: ph)
                                    guard let xt = floatTexture(xs, width: pw, height: ph),
                                          let yt = floatTexture(ys, width: pw, height: ph),
                                          let enc = cmd.makeComputeCommandEncoder() else { return }
                                    var p = WarpMapParams(tileOrigin: SIMD2(0, 0), tileW: Int32(pw), tileH: Int32(ph),
                                                          srcW: Int32(job.srcW), srcH: Int32(job.srcH), featherMargin: job.feather, weightExponent: 1)
                                    enc.setTexture(src, index: 0); enc.setTexture(xt, index: 1); enc.setTexture(yt, index: 2); enc.setTexture(color, index: 3)
                                    enc.setBytes(&p, length: MemoryLayout<WarpMapParams>.stride, index: 0)
                                    ctx.dispatch2D(enc, pipeline: warpColorM, width: pw, height: ph); enc.endEncoding()
                                }
                                if let enc = cmd.makeComputeCommandEncoder() {
                                    enc.setTexture(color, index: 0); enc.setTexture(lowSmall, index: 1)
                                    enc.setBytes(&band, length: MemoryLayout<BandParams>.stride, index: 0)
                                    ctx.dispatch2D(enc, pipeline: downsample, width: lw, height: lh); enc.endEncoding()
                                }
                                if let enc = cmd.makeComputeCommandEncoder() {
                                    enc.setTexture(color, index: 0); enc.setTexture(lowSmall, index: 1)
                                    enc.setTexture(lowAcc, index: 2); enc.setTexture(highAcc, index: 3)
                                    if let lowBest { enc.setTexture(lowBest, index: 4) }
                                    enc.setBytes(&band, length: MemoryLayout<BandParams>.stride, index: 0)
                                    if deghost {
                                        // Seam ownership is sampled inside band_accumulate_deghost:
                                        // crisp winner switch for detail, soft wide cross-fade for
                                        // the low band. ratio<=0 (dummy) ⇒ ownership 1 everywhere.
                                        var sp = job.seam.map {
                                            SeamParams(offset: $0.base + SIMD2(Float(px0), Float(py0)) * $0.ratio,
                                                       ratio: $0.ratio)
                                        } ?? SeamParams(offset: .zero, ratio: 0)
                                        enc.setTexture(seamTextures[job.index] ?? dummySeamTex, index: 5)
                                        enc.setBytes(&sp, length: MemoryLayout<SeamParams>.stride, index: 1)
                                    }
                                    ctx.dispatch2D(enc, pipeline: bandAcc, width: pw, height: ph); enc.endEncoding()
                                }
                                }   // autoreleasepool (one source)
                            }
                            if let enc = batch.cmd.makeComputeCommandEncoder() {
                                enc.setTexture(lowAcc, index: 0); enc.setTexture(highAcc, index: 1); enc.setTexture(outTex, index: 2)
                                if let lowBest { enc.setTexture(lowBest, index: 3) }
                                ctx.dispatch2D(enc, pipeline: bandRes, width: pw, height: ph); enc.endEncoding()
                            }
                            try batch.complete()
                            try writeTile(outTex, srcX: tx - px0, srcY: ty - py0, tx: tx, ty: ty, tw: tw, th: th,
                                          canvasH: canvasH, layout: layout, rawData: &rawData, useMemory: inMemory, file: outFH)
                        } else {
                            // CPU twin of the Metal two-band tile above — same passes,
                            // same order, CPUCompute mirrors of the same kernels.
                            var lowAcc = CPUCompute.makeTile(width: pw, height: ph)
                            var lowBest = deghost ? CPUCompute.makeTile(width: pw, height: ph) : []
                            var highAcc = CPUCompute.makeTile(width: pw, height: ph)
                            for (jn, job) in hits.enumerated() {
                                defer { report(tileBase + Double(jn + 1) / Double(hits.count) / Double(totalTiles)) }
                                guard case .cpu(let src)? = source(job.index)?.0 else { continue }
                                var color = CPUCompute.makeTile(width: pw, height: ph)
                                if let hInv = job.hInv {
                                    CPUCompute.warpColorHomography(src: src, dst: &color, tw: pw, th: ph,
                                                                   hInv: hInv,
                                                                   canvasOrigin: SIMD2(job.canvasRefOrigin.x + Int32(px0), job.canvasRefOrigin.y + Int32(py0)),
                                                                   srcW: job.srcW, srcH: job.srcH)
                                } else {
                                    guard let m = map(job.index) else { continue }
                                    let (xs, ys) = Self.sliceMap(m, px0: px0, py0: py0, pw: pw, ph: ph)
                                    CPUCompute.warpColorMaps(src: src, dst: &color, tw: pw, th: ph,
                                                             xs: xs, ys: ys, srcW: job.srcW, srcH: job.srcH)
                                }
                                var lowSmall = CPUCompute.makeTile(width: lw, height: lh)
                                CPUCompute.downsampleBox(src: color, sw: pw, sh: ph,
                                                         dst: &lowSmall, dw: lw, dh: lh, factor: bandFactor)
                                if deghost {
                                    CPUCompute.bandAccumulateDeghost(color: color, tw: pw, th: ph,
                                                                     lowSmall: lowSmall, lw: lw, lh: lh,
                                                                     lowAcc: &lowAcc, highBest: &highAcc, lowBest: &lowBest,
                                                                     seamMask: job.seam?.bytes,
                                                                     seamW: job.seam?.width ?? 0, seamH: job.seam?.height ?? 0,
                                                                     seamOffset: (job.seam?.base ?? .zero) + SIMD2(Float(px0), Float(py0)) * (job.seam?.ratio ?? 0),
                                                                     seamRatio: job.seam?.ratio ?? 0)
                                } else {
                                    CPUCompute.bandAccumulate(color: color, tw: pw, th: ph,
                                                              lowSmall: lowSmall, lw: lw, lh: lh,
                                                              lowAcc: &lowAcc, highAcc: &highAcc, exponent: 8)
                                }
                            }
                            var out = CPUCompute.makeTile(width: pw, height: ph)
                            if deghost {
                                CPUCompute.bandResolveDeghost(lowAcc: lowAcc, highBest: highAcc, lowBest: lowBest,
                                                              dst: &out, width: pw, height: ph)
                            } else {
                                CPUCompute.bandResolve(lowAcc: lowAcc, highAcc: highAcc, dst: &out, width: pw, height: ph)
                            }
                            try writeTileCPU(out, stride: pw, srcX: tx - px0, srcY: ty - py0, tx: tx, ty: ty, tw: tw, th: th,
                                             canvasH: canvasH, layout: layout, rawData: &rawData, useMemory: inMemory, file: outFH)
                        }
                        return
                    }

                    if let pipes {
                        let ctx = pipes.ctx
                        guard let accum = ctx.makeWorkingTexture(width: tw, height: th),
                              let outTex = ctx.makeWorkingTexture(width: tw, height: th, cpuReadable: true)
                        else { throw CompError.io("gpu") }
                        let batch = try SourceBatch(ctx: ctx, budget: sourceResidencyBytes)
                        defer { batchFlushes = batch.flushes }
                        if let enc = batch.cmd.makeComputeCommandEncoder() {
                            enc.setTexture(accum, index: 0)
                            ctx.dispatch2D(enc, pipeline: pipes.clear, width: tw, height: th); enc.endEncoding()
                        }
                        let mapTexBytes = tw * th * 4 * 2
                        for job in hits {
                            try batch.admit(bytes: job.srcW * job.srcH * 4
                                                 + (job.hInv == nil ? mapTexBytes : 0))
                            // Per-source pool — see the pyramid path.
                            autoreleasepool {
                            let cmd = batch.cmd
                            guard case .metal(let src)? = source(job.index)?.0 else { return }
                            if let hInv = job.hInv {
                                guard let enc = cmd.makeComputeCommandEncoder() else { return }
                                var p = WarpHomographyParams(hInv: hInv,
                                    canvasOrigin: SIMD2(job.canvasRefOrigin.x + Int32(tx), job.canvasRefOrigin.y + Int32(ty)),
                                    srcW: Int32(job.srcW), srcH: Int32(job.srcH), featherMargin: job.feather,
                                    weightExponent: job.weightExponent)
                                enc.setTexture(src, index: 0); enc.setTexture(accum, index: 1)
                                enc.setBytes(&p, length: MemoryLayout<WarpHomographyParams>.stride, index: 0)
                                ctx.dispatch2D(enc, pipeline: pipes.warpH, width: tw, height: th); enc.endEncoding()
                            } else {
                                guard let m = map(job.index) else { return }
                                // Index by the map's OWN rect (buildMaps), not job.footprint (warpRoi):
                                // those ROIs differ for spherical warps → array overrun + row shift.
                                guard let r = Self.intersectMap(m, tx: tx, ty: ty, tw: tw, th: th) else { return }
                                guard let xt = floatTexture(r.xs, width: r.iw, height: r.ih),
                                      let yt = floatTexture(r.ys, width: r.iw, height: r.ih),
                                      let enc = cmd.makeComputeCommandEncoder() else { return }
                                var p = WarpMapParams(tileOrigin: SIMD2(Int32(r.ox), Int32(r.oy)),
                                                      tileW: Int32(r.iw), tileH: Int32(r.ih), srcW: Int32(job.srcW), srcH: Int32(job.srcH),
                                                      featherMargin: job.feather, weightExponent: job.weightExponent)
                                enc.setTexture(src, index: 0); enc.setTexture(xt, index: 1); enc.setTexture(yt, index: 2)
                                enc.setTexture(accum, index: 3)
                                enc.setBytes(&p, length: MemoryLayout<WarpMapParams>.stride, index: 0)
                                ctx.dispatch2D(enc, pipeline: pipes.warpM, width: r.iw, height: r.ih); enc.endEncoding()
                            }
                            }   // autoreleasepool (one source)
                        }
                        if let enc = batch.cmd.makeComputeCommandEncoder() {
                            enc.setTexture(accum, index: 0); enc.setTexture(outTex, index: 1)
                            ctx.dispatch2D(enc, pipeline: pipes.normalize, width: tw, height: th); enc.endEncoding()
                        }
                        try batch.complete()
                        try writeTile(outTex, tx: tx, ty: ty, tw: tw, th: th, canvasH: canvasH, layout: layout,
                                      rawData: &rawData, useMemory: inMemory, file: outFH)
                    } else {
                        // CPU twin of the Metal feather tile above.
                        var accum = CPUCompute.makeTile(width: tw, height: th)
                        for (jn, job) in hits.enumerated() {
                            defer { report(tileBase + Double(jn + 1) / Double(hits.count) / Double(totalTiles)) }
                            guard case .cpu(let src)? = source(job.index)?.0 else { continue }
                            if let hInv = job.hInv {
                                CPUCompute.warpAccumulateHomography(src: src, accum: &accum, tw: tw, th: th,
                                                                    hInv: hInv,
                                                                    canvasOrigin: SIMD2(job.canvasRefOrigin.x + Int32(tx), job.canvasRefOrigin.y + Int32(ty)),
                                                                    srcW: job.srcW, srcH: job.srcH,
                                                                    feather: job.feather, weightExponent: job.weightExponent)
                            } else {
                                guard let m = map(job.index),
                                      let r = Self.intersectMap(m, tx: tx, ty: ty, tw: tw, th: th) else { continue }
                                CPUCompute.warpMapsAccumulate(src: src, accum: &accum, accW: tw, accH: th,
                                                              xs: r.xs, ys: r.ys, regionW: r.iw, regionH: r.ih,
                                                              tileOrigin: SIMD2(Int32(r.ox), Int32(r.oy)),
                                                              srcW: job.srcW, srcH: job.srcH,
                                                              feather: job.feather, weightExponent: job.weightExponent)
                            }
                        }
                        CPUCompute.normalizeAccum(&accum, width: tw, height: th)
                        try writeTileCPU(accum, stride: tw, tx: tx, ty: ty, tw: tw, th: th,
                                         canvasH: canvasH, layout: layout, rawData: &rawData, useMemory: inMemory, file: outFH)
                    }
                }
                doneTiles += 1
                report(Double(doneTiles) / Double(totalTiles))
                ty += th
            }
            tx += tw
        }

        // Release the source + warp-map caches (can be ~GB) BEFORE the encode, which
        // itself realizes the full canvas — otherwise the two peak together and OOM.
        texCache.removeAll(); texLRU = SourceLRU(budget: textureBudget)
        mapCache.removeAll(); mapOrder.removeAll(); mapBytes = 0
        tilePeak.stop()
        // `loads` far above the source count means the LRU is smaller than a tile's
        // working set, so every tile re-decodes every frame it overlaps. That is a
        // wall-clock AND a thermal cost (sustained JPEG decode + texture upload), and
        // it is invisible in a footprint trace because each decode is transient.
        // `sourceLoads` counts LRU MISSES — calls into `loadSource`. It does NOT count
        // decodes: with the decode-once scratch (see `SourceScratch`) a miss is a
        // memory-map, not a JPEG decode. The decode count is reported by the
        // `STAGE source-scratch` line the Stitcher emits right after this one.
        Stitcher.diag("STAGE tiles-done: fp=\(Stitcher.footprintBytes() / 1_048_576)MB inMem=\(inMemory) encode=\(encodeOutput) sourceLoads=\(sourceLoads)")
        if inMemory {
            try FootprintProbe.measure("encode-inmemory \(canvasW)x\(canvasH)") {
                try encodeRaw(data: rawData, width: canvasW, height: canvasH, to: outputURL, bitDepth: bitDepth)
            }
        } else if directTIFF, let outFH {
            // The pixels are already in place; only the directory is missing.
            try StreamingTIFF.finish(outFH, ifdOffset: UInt64(layout.dataOffset + pixelBytes),
                                     width: canvasW, height: canvasH, sixteen: bitDepth == .sixteen,
                                     rowsPerStrip: 1,
                                     stripOffsets: (0..<canvasH).map { UInt64(layout.dataOffset + $0 * layout.rowBytes) },
                                     stripByteCounts: Array(repeating: UInt64(canvasW * bytesPerPixel), count: canvasH),
                                     xmpPacket: xmpPacket)
            try outFH.close()
            try? FileManager.default.removeItem(at: tiffURL)
            try FileManager.default.moveItem(at: canvasURL, to: tiffURL)
        } else {
            try? outFH?.close()
            if encodeOutput {
                try encodeRaw(rawURL: canvasURL, width: canvasW, height: canvasH, rowBytes: layout.rowBytes,
                              sourceBits: bytesPerPixel * 2, to: outputURL, bitDepth: bitDepth,
                              xmpPacket: xmpPacket)
            }
            // encodeOutput == false: the .raw16 stays for the HDR layer fuse.
        }
        return (canvasW, canvasH)
    }

    // MARK: - Map slicing (shared by both backends)

    /// Full-resolution extent of a map in canvas pixels. A step-1 map covers
    /// [cx, cx+w). A subsampled grid's points span (w-1)·step+1 px, plus one
    /// extra step of EXTRAPOLATION margin per side (see `sampleMap`) so the
    /// border ring the coarser corner rounding loses is recovered — without
    /// it, each source's footprint shrinks ≤ step px and the canvas's outer
    /// edges go black versus the full-map path.
    private static func mapExtent(_ m: WarpMap) -> (x: Int, y: Int, w: Int, h: Int) {
        m.step == 1
            ? (m.cx, m.cy, m.w, m.h)
            : (m.cx - m.step, m.cy - m.step, (m.w + 1) * m.step + 1, (m.h + 1) * m.step + 1)
    }

    /// Sample a (possibly subsampled) map at full-res canvas coords. The map
    /// values are raw warper source coordinates — smooth across the grid — so
    /// bilinear interpolation between grid points recovers the full-res map
    /// (measured ≤ 0.04 px at step 8), and one step of linear extrapolation
    /// past the grid border recovers the ring the coarser corner rounding
    /// lost. Out of extent is "no source" (-1); coordinates the warp kernels
    /// reject by source bounds behave exactly like the full map's.
    @inline(__always)
    private static func sampleMap(_ m: WarpMap, canvasX: Int, canvasY: Int) -> (Float, Float) {
        if m.step == 1 {
            let fx = canvasX - m.cx, fy = canvasY - m.cy
            guard fx >= 0, fx < m.w, fy >= 0, fy < m.h else { return (-1, -1) }
            let i = fy * m.w + fx
            return (m.x[i], m.y[i])
        }
        guard m.w >= 2, m.h >= 2 else { return (-1, -1) }
        let gx = Float(canvasX - m.cx) / Float(m.step)
        let gy = Float(canvasY - m.cy) / Float(m.step)
        guard gx >= -1, gy >= -1, gx <= Float(m.w), gy <= Float(m.h) else { return (-1, -1) }
        // Clamp the CELL (not the coordinate): tx/ty may leave [0,1] at the
        // borders, turning the bilinear blend into a linear extrapolation.
        let x0 = min(max(Int(gx.rounded(.down)), 0), m.w - 2)
        let y0 = min(max(Int(gy.rounded(.down)), 0), m.h - 2)
        let x1 = x0 + 1, y1 = y0 + 1
        let tx = gx - Float(x0), ty = gy - Float(y0)
        let r0 = y0 * m.w, r1 = y1 * m.w
        let xv = (m.x[r0 + x0] * (1 - tx) + m.x[r0 + x1] * tx) * (1 - ty)
               + (m.x[r1 + x0] * (1 - tx) + m.x[r1 + x1] * tx) * ty
        let yv = (m.y[r0 + x0] * (1 - tx) + m.y[r0 + x1] * tx) * (1 - ty)
               + (m.y[r1 + x0] * (1 - tx) + m.y[r1 + x1] * tx) * ty
        return (xv, yv)
    }

    /// Re-window a source's warp map into the padded tile (pw×ph at px0,py0),
    /// -1 (no source) outside the map's extent. Mirrors the Metal multiband
    /// slice loop; subsampled maps are bilinearly upsampled here.
    private static func sliceMap(_ m: WarpMap, px0: Int, py0: Int, pw: Int, ph: Int) -> ([Float], [Float]) {
        var xs = [Float](repeating: -1, count: pw * ph), ys = [Float](repeating: -1, count: pw * ph)
        for ry in 0..<ph {
            let drow = ry * pw
            for rx in 0..<pw {
                let (x, y) = sampleMap(m, canvasX: px0 + rx, canvasY: py0 + ry)
                xs[drow + rx] = x; ys[drow + rx] = y
            }
        }
        return (xs, ys)
    }

    /// Intersect a source's warp map with the (tx,ty,tw,th) tile and copy out
    /// the overlapping window. nil when they don't overlap. `ox/oy` is the
    /// window's origin within the tile. Mirrors the Metal feather-path slice;
    /// subsampled maps are bilinearly upsampled here.
    private static func intersectMap(_ m: WarpMap, tx: Int, ty: Int, tw: Int, th: Int)
        -> (xs: [Float], ys: [Float], iw: Int, ih: Int, ox: Int, oy: Int)? {
        let ext = mapExtent(m)
        let ix = max(tx, ext.x), iy = max(ty, ext.y)
        let iw = min(tx + tw, ext.x + ext.w) - ix, ih = min(ty + th, ext.y + ext.h) - iy
        guard iw > 0, ih > 0 else { return nil }
        var xs = [Float](repeating: -1, count: iw * ih), ys = [Float](repeating: -1, count: iw * ih)
        for ry in 0..<ih {
            let d = ry * iw
            for rx in 0..<iw {
                let (x, y) = sampleMap(m, canvasX: ix + rx, canvasY: iy + ry)
                xs[d + rx] = x; ys[d + rx] = y
            }
        }
        return (xs, ys, iw, ih, ix - tx, iy - ty)
    }

    // MARK: - IO helpers

    /// Read a normalized LINEAR-light tile (rgba16Float) and convert it to the
    /// canvas's 16-bit **sRGB-encoded** samples.
    ///
    /// This is the one place the pipeline leaves linear light: the raw16 canvas,
    /// the streaming BigTIFF, the CGImage encode and the HDR layer fuse all treat
    /// their samples as sRGB-encoded display values (`StreamingFuse` says so
    /// explicitly), so re-encoding here keeps every downstream consumer correct
    /// while everything upstream gets the linear arithmetic it needs.
    private func writeTile(_ tex: MTLTexture, srcX: Int = 0, srcY: Int = 0, tx: Int, ty: Int, tw: Int, th: Int,
                           canvasH: Int, layout: CanvasLayout, rawData: inout [UInt8], useMemory: Bool,
                           file outFH: FileHandle?) throws {
        var halfBytes = [UInt16](repeating: 0, count: tw * th * 4)
        halfBytes.withUnsafeMutableBytes { raw in
            tex.getBytes(raw.baseAddress!, bytesPerRow: tw * 8,
                         from: MTLRegionMake2D(srcX, srcY, tw, th), mipmapLevel: 0)
        }
        let lut = CPUCompute.linearHalfToSrgb16
        var u16 = [UInt16](repeating: 0, count: tw * 4)
        for ry in 0..<th {
            let base = ry * tw * 4
            for rx in Swift.stride(from: 0, to: tw * 4, by: 4) {
                u16[rx] = lut[Int(halfBytes[base + rx])]
                u16[rx + 1] = lut[Int(halfBytes[base + rx + 1])]
                u16[rx + 2] = lut[Int(halfBytes[base + rx + 2])]
                // Alpha is coverage, not colour — no transfer function.
                let a = Half.toFloat(halfBytes[base + rx + 3])
                u16[rx + 3] = UInt16(max(0, min(1, a)) * 65535 + 0.5)
            }
            try writeTileRow(u16, ry: ry, tx: tx, ty: ty, tw: tw, canvasH: canvasH,
                             layout: layout, rawData: &rawData, useMemory: useMemory, file: outFH)
        }
    }

    /// CPU-backend twin of `writeTile`: a normalized straight-alpha LINEAR float
    /// tile (row stride `stride`). Colour is rounded to Float16 first so both
    /// backends walk the identical sRGB table and emit bit-identical rows.
    private func writeTileCPU(_ tile: CPUCompute.Tile, stride: Int, srcX: Int = 0, srcY: Int = 0,
                              tx: Int, ty: Int, tw: Int, th: Int,
                              canvasH: Int, layout: CanvasLayout, rawData: inout [UInt8], useMemory: Bool,
                              file outFH: FileHandle?) throws {
        let lut = CPUCompute.linearHalfToSrgb16
        var u16 = [UInt16](repeating: 0, count: tw * 4)
        try tile.withUnsafeBufferPointer { tp in
            let t = tp.baseAddress!
            for ry in 0..<th {
                let row = ((srcY + ry) * stride + srcX) * 4
                for rx in Swift.stride(from: 0, to: tw * 4, by: 4) {
                    u16[rx] = lut[Int(Half.bits(t[row + rx]))]
                    u16[rx + 1] = lut[Int(Half.bits(t[row + rx + 1]))]
                    u16[rx + 2] = lut[Int(Half.bits(t[row + rx + 2]))]
                    u16[rx + 3] = UInt16(max(0, min(1, t[row + rx + 3])) * 65535 + 0.5)
                }
                try writeTileRow(u16, ry: ry, tx: tx, ty: ty, tw: tw, canvasH: canvasH,
                                 layout: layout, rawData: &rawData, useMemory: useMemory, file: outFH)
            }
        }
    }

    /// Land one converted row in the output. Written bottom-up: the warp→CGImage
    /// pipeline nets one vertical inversion, so flipping the destination row
    /// here makes the file upright.
    private func writeTileRow(_ u16: [UInt16], ry: Int, tx: Int, ty: Int, tw: Int, canvasH: Int,
                              layout: CanvasLayout, rawData: inout [UInt8], useMemory: Bool,
                              file outFH: FileHandle?) throws {
        let off = layout.dataOffset + (canvasH - 1 - (ty + ry)) * layout.rowBytes + tx * layout.bytesPerPixel
        if useMemory {
            u16.withUnsafeBytes { src in
                rawData.withUnsafeMutableBytes { dst in
                    _ = memcpy(dst.baseAddress!.advanced(by: off), src.baseAddress!, tw * 8)
                }
            }
        } else if let outFH {
            try outFH.seek(toOffset: UInt64(off))
            if layout.bytesPerPixel == 4 {
                // The high byte of each channel — the same reduction `narrowTo8` makes.
                outFH.write(Data(u16.lazy.map { UInt8(truncatingIfNeeded: $0 >> 8) }))
            } else {
                u16.withUnsafeBytes { outFH.write(Data($0)) }
            }
        }
    }

    /// Transient bytes-per-canvas-pixel the ImageIO single-image encode costs, MEASURED
    /// with `FootprintProbe` on the 12449×8091 (100 MP) kitchen canvas rather than
    /// guessed. `CGImageDestinationFinalize` realizes the whole canvas internally — the
    /// probe reads fp0=94 MB → peak 1713 MB → end 94 MB, i.e. +1619 MB = 16.1 B/px for
    /// the RGBA16 source. Narrowing the source to 8 bit first (`narrowTo8`) removes both
    /// ImageIO's own 16-bit copy and its 16→8 conversion pass.
    ///
    /// The old model said a flat 12 B/px for both depths, which UNDER-counted the 8-bit
    /// HEIC path by a third — that is how a 100 MP canvas got routed into a 1.6 GB
    /// in-memory encode on a 2.5 GB budget.
    static let imageIOBytesPerPixel8 = 10        // narrowed RGBA8 source → HEIC
    static let imageIOBytesPerPixel10 = 16       // RGBA16 source → 10-bit HEIC (measured)
    static let imageIOBytesPerPixel16 = 24       // RGBA16 source → 16-bit PNG (deflate buffers too)

    /// Measured transient cost of the ImageIO encode for a given output depth. Only
    /// `.eight` gets the narrowed 4 B/px source — `.ten` is a wide-gamut option a user
    /// deliberately picked, so it keeps the full 16-bit canvas and pays for it (and the
    /// honest number is what routes a large 10-bit canvas to the streaming encoder
    /// instead of into a 1.6 GB encode).
    static func imageIOBytesPerPixel(_ d: BitDepth) -> Int {
        switch d {
        case .eight: return imageIOBytesPerPixel8
        case .ten: return imageIOBytesPerPixel10
        case .sixteen: return imageIOBytesPerPixel16
        }
    }

    /// ImageIO has no strip-wise encoder, so a single-image PNG/HEIC realizes the WHOLE
    /// canvas inside `CGImageDestinationFinalize` (see the measured constants above).
    /// True when that is more than memory can hold, so the canvas goes out as a BigTIFF.
    static func needsStreamingEncode(width: Int, height: Int, bitDepth: BitDepth) -> Bool {
        width * height * imageIOBytesPerPixel(bitDepth) > Stitcher.availBytes() / 2
    }

    /// Exposure-fuse the HDR layer canvases into the final output. As in
    /// `compositeStreaming`, a TIFF-bound fuse writes straight into the TIFF.
    func fuseAndEncode(layerURLs: [URL], width: Int, height: Int, layerRowBytes: Int? = nil, to url: URL,
                       bitDepth: BitDepth, xmpPacket: Data? = nil,
                       progress: (Double) -> Void = { _ in }) throws {
        if Self.needsStreamingEncode(width: width, height: height, bitDepth: bitDepth) {
            let tiff = try StreamingTIFF.Canvas(url: url.deletingPathExtension().appendingPathExtension("tiff"),
                                                width: width, height: height, bitDepth: bitDepth)
            defer { tiff.discard() }
            try StreamingFuse.fuseRaw16(layerURLs: layerURLs, width: width, height: height,
                                        layerRowBytes: layerRowBytes, into: tiff.pixels, progress: progress)
            layerURLs.forEach { try? FileManager.default.removeItem(at: $0) }
            try Task.checkCancellation()
            try tiff.commit(xmpPacket: xmpPacket)
            return
        }
        let fusedRaw = url.deletingPathExtension().appendingPathExtension("fused.raw16")
        defer { try? FileManager.default.removeItem(at: fusedRaw) }
        try StreamingFuse.fuseRaw16(layerURLs: layerURLs, width: width, height: height,
                                    layerRowBytes: layerRowBytes, to: fusedRaw, progress: progress)
        layerURLs.forEach { try? FileManager.default.removeItem(at: $0) }
        try encodeRaw(rawURL: fusedRaw, width: width, height: height, to: url,
                      bitDepth: bitDepth, xmpPacket: xmpPacket)
    }

    /// `rowBytes` is the raw file's row stride; nil means tightly packed. `sourceBits`
    /// is its depth: 8 only for the canvas composed for an 8-bit output.
    func encodeRaw(rawURL: URL, width: Int, height: Int, rowBytes: Int? = nil, sourceBits rawBits: Int = 16,
                   to url: URL, bitDepth: BitDepth, xmpPacket: Data? = nil) throws {
        let rawRowBytes = rowBytes ?? width * rawBits / 2
        // Above what memory can hold, stream a BigTIFF strip-by-strip instead (peak ≈ one
        // strip) — this is what lets a gigapixel pano export on a phone without an OOM. The
        // TIFF goes to the .tiff sibling; the caller uses whichever file exists. A compose
        // normally decides this up front and never gets here; this is the HDR fuse, and a
        // compose that has less memory left than it started with.
        let cost = width * height * Self.imageIOBytesPerPixel(bitDepth)
        if Self.needsStreamingEncode(width: width, height: height, bitDepth: bitDepth) {
            let tiffURL = url.deletingPathExtension().appendingPathExtension("tiff")
            try FootprintProbe.measure("encode-tiff \(width)x\(height) d\(bitDepth == .sixteen ? 16 : 8)") {
                try StreamingTIFF.write(raw16URL: rawURL, width: width, height: height, bitDepth: bitDepth,
                                        to: tiffURL, xmpPacket: xmpPacket, sourceBits: rawBits,
                                        sourceRowBytes: rawRowBytes)
            }
            return
        }
        // 8-bit output throws away the low byte anyway, so do that narrowing OURSELVES,
        // strip by strip (peak ≈ one strip), and hand ImageIO a 4 B/px source instead of
        // an 8 B/px one. Measured on the 100 MP kitchen canvas this is the difference
        // between a +1619 MB and a ~+900 MB encode: ImageIO copies whatever it is given
        // and then converts it, so every byte removed from the source is removed twice.
        var sourceURL = rawURL, sourceBits = rawBits, sourceRowBytes = rawRowBytes
        var scratch: URL?
        defer { if let s = scratch { try? FileManager.default.removeItem(at: s) } }
        if bitDepth == .eight && rawBits == 16 {
            let raw8 = url.deletingPathExtension().appendingPathExtension("raw8")
            try FootprintProbe.measure("narrow8 \(width)x\(height)") {
                try Self.narrowTo8(raw16URL: rawURL, width: width, height: height,
                                   sourceRowBytes: rawRowBytes, to: raw8)
            }
            scratch = raw8; sourceURL = raw8; sourceBits = 8; sourceRowBytes = width * 4
        }
        try FootprintProbe.measure("encode-imageio \(width)x\(height) d\(bitDepth == .sixteen ? 16 : 8) src\(sourceBits) cost=\(cost / 1_048_576)MB avail=\(Stitcher.availMB())MB") {
            // Map the source EXPLICITLY rather than letting CoreGraphics choose: mapped
            // pages are clean and file-backed, so they never enter `phys_footprint` (the
            // metric jetsam kills on) no matter how much of the canvas ImageIO touches.
            guard let mapped = try? NSData(contentsOf: sourceURL, options: [.mappedIfSafe]),
                  let provider = CGDataProvider(data: mapped as CFData) else { throw CompError.io("provider") }
            try encode(provider: provider, width: width, height: height, to: url,
                       bitDepth: bitDepth, sourceBits: sourceBits, rowBytes: sourceRowBytes)
        }
    }

    /// Strip-wise RGBA16-LE → RGBA8 narrowing (high byte of each channel — the exact
    /// reduction `StreamingTIFF` does for 8-bit output). Peak ≈ one strip.
    /// The output is always tightly packed; `sourceRowBytes` nil means the input is too.
    static func narrowTo8(raw16URL: URL, width: Int, height: Int, sourceRowBytes: Int? = nil,
                          to outURL: URL) throws {
        let inRowBytes = sourceRowBytes ?? width * 8, outRowBytes = width * 4
        let stripRows = max(1, min(height, 4_000_000 / max(inRowBytes, 1)))
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        guard let out = try? FileHandle(forWritingTo: outURL),
              let inH = try? FileHandle(forReadingFrom: raw16URL) else { throw CompError.io("narrow8 open") }
        defer { try? out.close(); try? inH.close() }
        var row0 = 0
        while row0 < height {
            // Pool per strip: FileHandle.readData hands back AUTORELEASED NSData, so
            // without a drain the narrowing retains every strip it has read — the whole
            // raw canvas, which is precisely the cost this pass exists to avoid.
            try autoreleasepool {
                try Task.checkCancellation()
                let rows = min(stripRows, height - row0)
                try inH.seek(toOffset: UInt64(row0 * inRowBytes))
                let inData = inH.readData(ofLength: rows * inRowBytes)
                guard inData.count == rows * inRowBytes else { throw CompError.io("narrow8 read") }
                var outData = Data(count: rows * outRowBytes)
                outData.withUnsafeMutableBytes { dst in
                    inData.withUnsafeBytes { src in
                        let s16 = src.bindMemory(to: UInt16.self)
                        let d8 = dst.bindMemory(to: UInt8.self)
                        for y in 0..<rows {
                            let from = y * (inRowBytes / 2), to = y * outRowBytes
                            for i in 0..<(width * 4) { d8[to + i] = UInt8(truncatingIfNeeded: s16[from + i] >> 8) }
                        }
                    }
                }
                out.write(outData)
                row0 += rows
            }
        }
    }

    private func encodeRaw(data: [UInt8], width: Int, height: Int, to url: URL, bitDepth: BitDepth) throws {
        // 8-bit output: narrow to RGBA8 first, exactly as the file-backed path does.
        // Handed the RGBA16 canvas, ImageIO writes a 10-bit HEIC — so the Standard
        // ("8-bit HEIC, smallest files") preset produced a 10-bit file for every canvas
        // small enough to compose in memory (ExportPresetTests pins this).
        if bitDepth == .eight {
            let n = width * height * 4
            var narrow = [UInt8](repeating: 0, count: n)
            data.withUnsafeBytes { src in
                let s16 = src.bindMemory(to: UInt16.self)
                for i in 0..<n { narrow[i] = UInt8(truncatingIfNeeded: s16[i] >> 8) }
            }
            try narrow.withUnsafeBytes { raw in
                let base = raw.bindMemory(to: UInt8.self).baseAddress
                guard let cf = CFDataCreateWithBytesNoCopy(nil, base, raw.count, kCFAllocatorNull),
                      let provider = CGDataProvider(data: cf) else { throw CompError.io("provider") }
                try encode(provider: provider, width: width, height: height, to: url,
                           bitDepth: bitDepth, sourceBits: 8)
            }
            return
        }
        // Zero-copy: wrap the existing buffer (no second multi-hundred-MB allocation
        // at peak memory). The buffer outlives the synchronous encode.
        try data.withUnsafeBytes { raw in
            let base = raw.bindMemory(to: UInt8.self).baseAddress
            guard let cf = CFDataCreateWithBytesNoCopy(nil, base, raw.count, kCFAllocatorNull),
                  let provider = CGDataProvider(data: cf) else { throw CompError.io("provider") }
            try encode(provider: provider, width: width, height: height, to: url, bitDepth: bitDepth)
        }
    }

    /// `sourceBits` describes the PROVIDER's layout (16 = RGBA16-LE, 8 = RGBA8);
    /// `bitDepth` still selects the output container.
    private func encode(provider: CGDataProvider, width: Int, height: Int, to url: URL,
                        bitDepth: BitDepth, sourceBits: Int = 16, rowBytes: Int? = nil) throws {
        let info: CGBitmapInfo = sourceBits == 16
            ? [CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), CGBitmapInfo.byteOrder16Little]
            : [CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), CGBitmapInfo.byteOrder32Big]
        guard let cg = CGImage(width: width, height: height,
                               bitsPerComponent: sourceBits, bitsPerPixel: sourceBits * 4,
                               bytesPerRow: rowBytes ?? width * sourceBits / 2, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: info, provider: provider, decode: nil,
                               shouldInterpolate: false, intent: .defaultIntent) else {
            throw CompError.io("cgimage")
        }
        let type = (bitDepth == .sixteen ? UTType.png : UTType.heic).identifier as CFString
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, type, 1, nil) else {
            throw CompError.io("dest")
        }
        // NB: the cost is all in Finalize. Point samples either side of these two calls
        // read the same ~94 MB on a 100 MP canvas — only the polling FootprintProbe
        // wrapping this whole function sees the realization in between.
        CGImageDestinationAddImage(dst, cg, nil)
        guard CGImageDestinationFinalize(dst) else { throw CompError.io("finalize") }
    }

    private func floatTexture(_ data: [Float], width: Int, height: Int) -> MTLTexture? {
        guard case .metal(let ctx) = compute else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float,
                                                            width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead]; desc.storageMode = .shared
        guard let tex = ctx.device.makeTexture(descriptor: desc) else { return nil }
        data.withUnsafeBytes { raw in
            tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: raw.baseAddress!, bytesPerRow: width * 4)
        }
        return tex
    }

    private func rectsIntersect(_ a: (Int, Int, Int, Int), _ b: (Int, Int, Int, Int)) -> Bool {
        a.0 < b.0 + b.2 && b.0 < a.0 + a.2 && a.1 < b.1 + b.3 && b.1 < a.1 + a.3
    }
}

/// Peak-footprint probe for the phases that are ONE long opaque call (the ImageIO
/// encode, the strip loops) rather than a loop we can trace per iteration. The stage
/// diags elsewhere sample `phys_footprint` at points; a peak that lives entirely
/// inside `CGImageDestinationFinalize` is invisible to those, which is exactly how a
/// 1.6 GB encode hid behind a compose loop that never exceeded ~100 MB.
enum FootprintProbe {

    /// Thread-safe max accumulator.
    final class Peak: @unchecked Sendable {
        private let lock = NSLock()
        private var maxV = 0
        private var running = true
        func note(_ v: Int) { lock.lock(); if v > maxV { maxV = v }; lock.unlock() }
        func stop() { lock.lock(); running = false; lock.unlock() }
        var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
        var value: Int { lock.lock(); defer { lock.unlock() }; return maxV }
    }

    /// Run `body`, polling `phys_footprint` on a background thread, and emit
    /// `PHASE <label>: fp0=… peak=… (+Δ) end=…` to the crash-surviving stitch diag.
    @discardableResult
    static func measure<T>(_ label: String, _ body: () throws -> T) rethrows -> T {
        try sample(label, body).value
    }

    /// Continuous peak sampler for a LOOP whose individual iterations are too short
    /// to wrap in `measure` (spawning a thread per out-of-core tile would cost more
    /// than it measures) but whose per-iteration transient is the whole story.
    ///
    /// One polling thread runs for the loop; `takePeak()` returns the maximum seen
    /// since the previous call and re-arms from the current footprint. That turns the
    /// per-tile diag from a point sample — which reads whatever happens to be resident
    /// when the tile ENDS, i.e. after the tile's working set has already been released
    /// — into the peak the tile actually reached. The device log that led here was
    /// point-sampled, which is why the per-tile transient had to be inferred from
    /// `hits` instead of read off directly.
    final class Sampler: @unchecked Sendable {
        private let lock = NSLock()
        private var maxV = 0
        private var running = true
        private var thread: Thread?

        init(intervalSeconds: Double = 0.005) {
            let t = Thread { [weak self] in
                while let s = self, s.isRunning {
                    s.note(Stitcher.footprintBytes())
                    Thread.sleep(forTimeInterval: intervalSeconds)
                }
            }
            t.stackSize = 64 * 1024
            thread = t
            t.start()
        }

        private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
        func note(_ v: Int) { lock.lock(); if v > maxV { maxV = v }; lock.unlock() }

        /// Max footprint since the previous `takePeak()`, re-arming at the current value.
        func takePeak() -> Int {
            let now = Stitcher.footprintBytes()
            lock.lock(); defer { lock.unlock() }
            let v = max(maxV, now)
            maxV = now
            return v
        }

        func stop() { lock.lock(); running = false; lock.unlock(); thread = nil }
        deinit { stop() }
    }

    /// `measure` plus the numbers: the peak `phys_footprint` seen while `body` ran and
    /// the footprint it started from. Tests assert on `peak - start` to pin a phase as
    /// strip-bounded rather than canvas-bounded — a point sample can't, because these
    /// peaks live and die entirely inside one opaque framework call.
    static func sample<T>(_ label: String, _ body: () throws -> T)
        rethrows -> (value: T, start: Int, peak: Int) {
        let fp0 = Stitcher.footprintBytes()
        let peak = Peak()
        peak.note(fp0)
        let t = Thread {
            while peak.isRunning {
                peak.note(Stitcher.footprintBytes())
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        t.stackSize = 64 * 1024
        t.start()
        defer {
            peak.stop()
            let end = Stitcher.footprintBytes()
            let mb = { (b: Int) in b / 1_048_576 }
            Stitcher.diag("PHASE \(label): fp0=\(mb(fp0))MB peak=\(mb(peak.value))MB (+\(mb(peak.value - fp0))MB) end=\(mb(end))MB")
        }
        let v = try body()
        // Sample once more on this thread before the poller stops: a short phase can
        // finish between two polls, and a peak nobody observed reads as no peak at all.
        peak.note(Stitcher.footprintBytes())
        return (v, fp0, peak.value)
    }
}
