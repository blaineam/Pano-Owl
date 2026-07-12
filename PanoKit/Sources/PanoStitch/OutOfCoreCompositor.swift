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
///    in-memory budget would be blown.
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

    init(compute: Compute) {
        self.compute = compute
    }

    enum CompError: Error { case io(String) }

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

    func compositeStreaming(jobs: [WarpJob], canvasW: Int, canvasH: Int, bitDepth: BitDepth,
                            textureBudget: Int, mapBudget: Int, multiBand: Bool = false, deghost: Bool = false,
                            encodeOutput: Bool = true, xmpPacket: Data? = nil,
                            loadSource: (Int) -> (source: Source, width: Int, height: Int)?,
                            loadMap: ((Int) -> WarpMap?)?,
                            report: (Double) -> Void,
                            to outputURL: URL) throws -> (w: Int, h: Int) {
        precondition(encodeOutput || !inMemory, "encodeOutput:false requires the out-of-core path (raw file)")
        let outRowBytes = canvasW * 8
        var rawData = inMemory ? [UInt8](repeating: 0, count: outRowBytes * canvasH) : []
        let rawURL = outputURL.deletingPathExtension().appendingPathExtension("raw16")
        var outFH: FileHandle?
        if !inMemory {
            FileManager.default.createFile(atPath: rawURL.path, contents: nil)
            guard let h = try? FileHandle(forWritingTo: rawURL) else { throw CompError.io("out open") }
            try h.truncate(atOffset: UInt64(outRowBytes * canvasH)); outFH = h
        }

        // Metal pipelines, created once when that backend drives the tiles.
        struct MetalPipes {
            let ctx: MetalContext
            let clear, warpH, warpM, normalize: MTLComputePipelineState
            let warpColorH, warpColorM, downsample, bandAcc, bandRes: MTLComputePipelineState?
        }
        let pipes: MetalPipes?
        switch compute {
        case .metal(let ctx):
            pipes = MetalPipes(ctx: ctx,
                               clear: try ctx.pipeline("clear_rgba"),
                               warpH: try ctx.pipeline("warp_accumulate_homography"),
                               warpM: try ctx.pipeline("warp_maps_accumulate"),
                               normalize: try ctx.pipeline("normalize_accum"),
                               warpColorH: multiBand ? try ctx.pipeline("warp_color_homography") : nil,
                               warpColorM: multiBand ? try ctx.pipeline("warp_color_maps") : nil,
                               downsample: multiBand ? try ctx.pipeline("downsample_box") : nil,
                               bandAcc: multiBand ? try ctx.pipeline(deghost ? "band_accumulate_deghost" : "band_accumulate") : nil,
                               bandRes: multiBand ? try ctx.pipeline(deghost ? "band_resolve_deghost" : "band_resolve") : nil)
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
        let bandFactor = 8, halo = 96

        // LRU caches keyed by source index.
        var texCache: [Int: (source: Source, w: Int, h: Int, bytes: Int)] = [:]
        var texOrder: [Int] = [], texBytes = 0
        func source(_ i: Int) -> (Source, Int, Int)? {
            if let e = texCache[i] { texOrder.removeAll { $0 == i }; texOrder.append(i); return (e.source, e.w, e.h) }
            guard let l = loadSource(i) else { return nil }
            let bytes = l.width * l.height * 4
            texCache[i] = (l.source, l.width, l.height, bytes); texOrder.append(i); texBytes += bytes
            while texBytes > textureBudget, texOrder.count > 1, let old = texOrder.first {
                texOrder.removeFirst(); if let e = texCache.removeValue(forKey: old) { texBytes -= e.bytes }
            }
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
        let totalTiles = max(1, ((canvasW + tileSize - 1) / tileSize) * ((canvasH + tileSize - 1) / tileSize))
        var doneTiles = 0

        // Column-major tile order: a source loaded for an x-band is reused down its
        // whole height before it's evicted (good cache locality for wide panoramas).
        var tx = 0
        while tx < canvasW {
            let tw = min(tileSize, canvasW - tx)
            var ty = 0
            while ty < canvasH {
                let th = min(tileSize, canvasH - ty)
                try Task.checkCancellation()   // user aborted the stitch → stop promptly
                let tileBase = Double(doneTiles) / Double(totalTiles)
                try autoreleasepool {
                    let hits = jobs.filter { rectsIntersect(($0.footprint.x, $0.footprint.y, $0.footprint.w, $0.footprint.h), (tx, ty, tw, th)) }
                    if hits.isEmpty { return }
                    Stitcher.diag("  tile \(tx),\(ty) \(tw)x\(th) hits=\(hits.count) inMem=\(inMemory) cpu=\(pipes == nil) fp=\(Stitcher.footprintBytes() / 1_048_576)MB avail=\(Stitcher.availMB())MB texCacheMB=\(texBytes / 1_048_576) mapCacheMB=\(mapBytes / 1_048_576)")

                    if multiBand {
                        // Process the tile + a halo so the low-frequency band is
                        // continuous across tile boundaries; write only the tile back.
                        let px0 = max(0, tx - halo), py0 = max(0, ty - halo)
                        let px1 = min(canvasW, tx + tw + halo), py1 = min(canvasH, ty + th + halo)
                        let pw = px1 - px0, ph = py1 - py0
                        let lw = (pw + bandFactor - 1) / bandFactor, lh = (ph + bandFactor - 1) / bandFactor

                        if let pipes, let warpColorH = pipes.warpColorH, let warpColorM = pipes.warpColorM,
                           let downsample = pipes.downsample, let bandAcc = pipes.bandAcc, let bandRes = pipes.bandRes {
                            let ctx = pipes.ctx
                            guard let color = ctx.makeWorkingTexture(width: pw, height: ph),
                                  let lowSmall = ctx.makeWorkingTexture(width: lw, height: lh),
                                  let lowAcc = ctx.makeWorkingTexture(width: pw, height: ph),
                                  let highAcc = ctx.makeWorkingTexture(width: pw, height: ph),
                                  let outTex = ctx.makeWorkingTexture(width: pw, height: ph, cpuReadable: true),
                                  let cmd = ctx.commandQueue.makeCommandBuffer() else { throw CompError.io("gpu") }
                            // Deghost keeps the winner's own low band as the precision
                            // fallback for the resolve (see band_resolve_deghost).
                            let lowBest = deghost ? ctx.makeWorkingTexture(width: pw, height: ph) : nil
                            if deghost && lowBest == nil { throw CompError.io("gpu") }
                            for acc in [lowAcc, highAcc] + (lowBest.map { [$0] } ?? []) {
                                if let enc = cmd.makeComputeCommandEncoder() {
                                    enc.setTexture(acc, index: 0); ctx.dispatch2D(enc, pipeline: pipes.clear, width: pw, height: ph); enc.endEncoding()
                                }
                            }
                            // High band is blended near-winner-take-all (sharp detail, no
                            // cross-blur ghosting); the low band stays smooth (exposure).
                            var band = BandParams(factor: Int32(bandFactor), exponent: 8)
                            for job in hits {
                                guard case .metal(let src)? = source(job.index)?.0 else { continue }
                                if let hInv = job.hInv {
                                    guard let enc = cmd.makeComputeCommandEncoder() else { continue }
                                    var p = WarpHomographyParams(hInv: hInv,
                                        canvasOrigin: SIMD2(job.canvasRefOrigin.x + Int32(px0), job.canvasRefOrigin.y + Int32(py0)),
                                        srcW: Int32(job.srcW), srcH: Int32(job.srcH), featherMargin: job.feather, weightExponent: 1)
                                    enc.setTexture(src, index: 0); enc.setTexture(color, index: 1)
                                    enc.setBytes(&p, length: MemoryLayout<WarpHomographyParams>.stride, index: 0)
                                    ctx.dispatch2D(enc, pipeline: warpColorH, width: pw, height: ph); enc.endEncoding()
                                } else {
                                    guard let m = map(job.index) else { continue }
                                    let (xs, ys) = Self.sliceMap(m, px0: px0, py0: py0, pw: pw, ph: ph)
                                    guard let xt = floatTexture(xs, width: pw, height: ph),
                                          let yt = floatTexture(ys, width: pw, height: ph),
                                          let enc = cmd.makeComputeCommandEncoder() else { continue }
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
                            }
                            if let enc = cmd.makeComputeCommandEncoder() {
                                enc.setTexture(lowAcc, index: 0); enc.setTexture(highAcc, index: 1); enc.setTexture(outTex, index: 2)
                                if let lowBest { enc.setTexture(lowBest, index: 3) }
                                ctx.dispatch2D(enc, pipeline: bandRes, width: pw, height: ph); enc.endEncoding()
                            }
                            cmd.commit(); cmd.waitUntilCompleted()
                            if let e = cmd.error { throw CompError.io("band \(e.localizedDescription)") }
                            try writeTile(outTex, srcX: tx - px0, srcY: ty - py0, tx: tx, ty: ty, tw: tw, th: th,
                                          canvasH: canvasH, outRowBytes: outRowBytes, rawData: &rawData, useMemory: inMemory, file: outFH)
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
                                             canvasH: canvasH, outRowBytes: outRowBytes, rawData: &rawData, useMemory: inMemory, file: outFH)
                        }
                        return
                    }

                    if let pipes {
                        let ctx = pipes.ctx
                        guard let accum = ctx.makeWorkingTexture(width: tw, height: th),
                              let outTex = ctx.makeWorkingTexture(width: tw, height: th, cpuReadable: true),
                              let cmd = ctx.commandQueue.makeCommandBuffer() else { throw CompError.io("gpu") }
                        if let enc = cmd.makeComputeCommandEncoder() {
                            enc.setTexture(accum, index: 0)
                            ctx.dispatch2D(enc, pipeline: pipes.clear, width: tw, height: th); enc.endEncoding()
                        }
                        for job in hits {
                            guard case .metal(let src)? = source(job.index)?.0 else { continue }
                            if let hInv = job.hInv {
                                guard let enc = cmd.makeComputeCommandEncoder() else { continue }
                                var p = WarpHomographyParams(hInv: hInv,
                                    canvasOrigin: SIMD2(job.canvasRefOrigin.x + Int32(tx), job.canvasRefOrigin.y + Int32(ty)),
                                    srcW: Int32(job.srcW), srcH: Int32(job.srcH), featherMargin: job.feather,
                                    weightExponent: job.weightExponent)
                                enc.setTexture(src, index: 0); enc.setTexture(accum, index: 1)
                                enc.setBytes(&p, length: MemoryLayout<WarpHomographyParams>.stride, index: 0)
                                ctx.dispatch2D(enc, pipeline: pipes.warpH, width: tw, height: th); enc.endEncoding()
                            } else {
                                guard let m = map(job.index) else { continue }
                                // Index by the map's OWN rect (buildMaps), not job.footprint (warpRoi):
                                // those ROIs differ for spherical warps → array overrun + row shift.
                                guard let r = Self.intersectMap(m, tx: tx, ty: ty, tw: tw, th: th) else { continue }
                                guard let xt = floatTexture(r.xs, width: r.iw, height: r.ih),
                                      let yt = floatTexture(r.ys, width: r.iw, height: r.ih),
                                      let enc = cmd.makeComputeCommandEncoder() else { continue }
                                var p = WarpMapParams(tileOrigin: SIMD2(Int32(r.ox), Int32(r.oy)),
                                                      tileW: Int32(r.iw), tileH: Int32(r.ih), srcW: Int32(job.srcW), srcH: Int32(job.srcH),
                                                      featherMargin: job.feather, weightExponent: job.weightExponent)
                                enc.setTexture(src, index: 0); enc.setTexture(xt, index: 1); enc.setTexture(yt, index: 2)
                                enc.setTexture(accum, index: 3)
                                enc.setBytes(&p, length: MemoryLayout<WarpMapParams>.stride, index: 0)
                                ctx.dispatch2D(enc, pipeline: pipes.warpM, width: r.iw, height: r.ih); enc.endEncoding()
                            }
                        }
                        if let enc = cmd.makeComputeCommandEncoder() {
                            enc.setTexture(accum, index: 0); enc.setTexture(outTex, index: 1)
                            ctx.dispatch2D(enc, pipeline: pipes.normalize, width: tw, height: th); enc.endEncoding()
                        }
                        cmd.commit(); cmd.waitUntilCompleted()
                        if let e = cmd.error { throw CompError.io("stream \(e.localizedDescription)") }
                        try writeTile(outTex, tx: tx, ty: ty, tw: tw, th: th, canvasH: canvasH, outRowBytes: outRowBytes,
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
                                         canvasH: canvasH, outRowBytes: outRowBytes, rawData: &rawData, useMemory: inMemory, file: outFH)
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
        texCache.removeAll(); texOrder.removeAll(); texBytes = 0
        mapCache.removeAll(); mapOrder.removeAll(); mapBytes = 0
        if inMemory {
            try encodeRaw(data: rawData, width: canvasW, height: canvasH, to: outputURL, bitDepth: bitDepth)
        } else {
            try? outFH?.close()
            if encodeOutput {
                try encodeRaw(rawURL: rawURL, width: canvasW, height: canvasH, to: outputURL,
                              bitDepth: bitDepth, xmpPacket: xmpPacket)
                try? FileManager.default.removeItem(at: rawURL)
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

    /// Read a normalized tile (rgba16Float) and convert half→uint16 into the output
    /// (RAM buffer or raw file).
    private func writeTile(_ tex: MTLTexture, srcX: Int = 0, srcY: Int = 0, tx: Int, ty: Int, tw: Int, th: Int,
                           canvasH: Int, outRowBytes: Int, rawData: inout [UInt8], useMemory: Bool,
                           file outFH: FileHandle?) throws {
        var halfBytes = [UInt16](repeating: 0, count: tw * th * 4)
        halfBytes.withUnsafeMutableBytes { raw in
            tex.getBytes(raw.baseAddress!, bytesPerRow: tw * 8,
                         from: MTLRegionMake2D(srcX, srcY, tw, th), mipmapLevel: 0)
        }
        var u16 = [UInt16](repeating: 0, count: tw * 4)
        for ry in 0..<th {
            for rx in 0..<(tw * 4) {
                let h = Float(Float16(bitPattern: halfBytes[ry * tw * 4 + rx]))
                u16[rx] = UInt16(max(0, min(1, h)) * 65535 + 0.5)
            }
            try writeTileRow(u16, ry: ry, tx: tx, ty: ty, tw: tw, canvasH: canvasH,
                             outRowBytes: outRowBytes, rawData: &rawData, useMemory: useMemory, file: outFH)
        }
    }

    /// CPU-backend twin of `writeTile`: a normalized straight-alpha float tile
    /// (row stride `stride`), converted float→uint16 with the same clamp.
    private func writeTileCPU(_ tile: CPUCompute.Tile, stride: Int, srcX: Int = 0, srcY: Int = 0,
                              tx: Int, ty: Int, tw: Int, th: Int,
                              canvasH: Int, outRowBytes: Int, rawData: inout [UInt8], useMemory: Bool,
                              file outFH: FileHandle?) throws {
        var u16 = [UInt16](repeating: 0, count: tw * 4)
        try tile.withUnsafeBufferPointer { tp in
            let t = tp.baseAddress!
            for ry in 0..<th {
                let row = ((srcY + ry) * stride + srcX) * 4
                for rx in 0..<(tw * 4) {
                    u16[rx] = UInt16(max(0, min(1, t[row + rx])) * 65535 + 0.5)
                }
                try writeTileRow(u16, ry: ry, tx: tx, ty: ty, tw: tw, canvasH: canvasH,
                                 outRowBytes: outRowBytes, rawData: &rawData, useMemory: useMemory, file: outFH)
            }
        }
    }

    /// Land one converted row in the output. Written bottom-up: the warp→CGImage
    /// pipeline nets one vertical inversion, so flipping the destination row
    /// here makes the file upright.
    private func writeTileRow(_ u16: [UInt16], ry: Int, tx: Int, ty: Int, tw: Int, canvasH: Int,
                              outRowBytes: Int, rawData: inout [UInt8], useMemory: Bool,
                              file outFH: FileHandle?) throws {
        let off = (canvasH - 1 - (ty + ry)) * outRowBytes + tx * 8
        if useMemory {
            u16.withUnsafeBytes { src in
                rawData.withUnsafeMutableBytes { dst in
                    memcpy(dst.baseAddress!.advanced(by: off), src.baseAddress!, tw * 8)
                }
            }
        } else if let outFH {
            try outFH.seek(toOffset: UInt64(off))
            u16.withUnsafeBytes { outFH.write(Data($0)) }
        }
    }

    func encodeRaw(rawURL: URL, width: Int, height: Int, to url: URL, bitDepth: BitDepth,
                   xmpPacket: Data? = nil) throws {
        // Encoding a CGImage realizes the WHOLE canvas (~width·height·(8 raw + ~4 out) bytes).
        // Above what memory can hold, stream a BigTIFF strip-by-strip instead (peak ≈ one
        // strip) — this is what lets a gigapixel pano export on a phone without an OOM. The
        // TIFF goes to the .tiff sibling; the caller uses whichever file exists.
        // 16-bit PNG output buffers more than HEIC and doubles the on-disk size, so the
        // 16-bit path streams at a quarter of available memory instead of half.
        let cost = width * height * 12
        if cost > Stitcher.availBytes() / 2 || (bitDepth == .sixteen && cost > Stitcher.availBytes() / 4) {
            let tiffURL = url.deletingPathExtension().appendingPathExtension("tiff")
            try StreamingTIFF.write(raw16URL: rawURL, width: width, height: height, bitDepth: bitDepth,
                                    to: tiffURL, xmpPacket: xmpPacket)
            return
        }
        guard let provider = CGDataProvider(url: rawURL as CFURL) else { throw CompError.io("provider") }
        try encode(provider: provider, width: width, height: height, to: url, bitDepth: bitDepth)
    }

    private func encodeRaw(data: [UInt8], width: Int, height: Int, to url: URL, bitDepth: BitDepth) throws {
        // Zero-copy: wrap the existing buffer (no second multi-hundred-MB allocation
        // at peak memory). The buffer outlives the synchronous encode.
        try data.withUnsafeBytes { raw in
            let base = raw.bindMemory(to: UInt8.self).baseAddress
            guard let cf = CFDataCreateWithBytesNoCopy(nil, base, raw.count, kCFAllocatorNull),
                  let provider = CGDataProvider(data: cf) else { throw CompError.io("provider") }
            try encode(provider: provider, width: width, height: height, to: url, bitDepth: bitDepth)
        }
    }

    private func encode(provider: CGDataProvider, width: Int, height: Int, to url: URL, bitDepth: BitDepth) throws {
        let info: CGBitmapInfo = [CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                  CGBitmapInfo.byteOrder16Little]
        guard let cg = CGImage(width: width, height: height,
                               bitsPerComponent: 16, bitsPerPixel: 64,
                               bytesPerRow: width * 8, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: info, provider: provider, decode: nil,
                               shouldInterpolate: false, intent: .defaultIntent) else {
            throw CompError.io("cgimage")
        }
        let type = (bitDepth == .sixteen ? UTType.png : UTType.heic).identifier as CFString
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, type, 1, nil) else {
            throw CompError.io("dest")
        }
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
