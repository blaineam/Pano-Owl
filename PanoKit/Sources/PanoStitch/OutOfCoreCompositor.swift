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
struct OutOfCoreCompositor {

    let ctx: MetalContext
    var tileSize = 1024      // output composite tile
    var chunkSize = 1024     // Phase-A warp chunk
    /// Keep scratch in RAM and encode from memory (no temp files) — set by the
    /// Stitcher when the job fits the budget.
    var inMemory = false

    /// A warped source: raw premultiplied rgba16Float, width*height*8 bytes, held in
    /// `data` (in-memory mode) or in the temp file at `url` (out-of-core mode).
    struct Footprint {
        let x: Int, y: Int, width: Int, height: Int
        let url: URL
        var data: [UInt8]? = nil
    }

    enum CompError: Error { case io(String) }

    // MARK: - Streaming compositor (no footprint scratch — bounded RAM AND disk)

    /// One source's contribution: where it lands on the canvas + how to warp it.
    struct WarpJob {
        let footprint: (x: Int, y: Int, w: Int, h: Int)   // canvas coords (0-based)
        let index: Int                                    // source index for the loaders
        let srcW: Int, srcH: Int
        let feather: Float, weightExponent: Float
        let hInv: simd_float3x3?                          // planar (nil ⇒ projection via loadMap)
        let canvasRefOrigin: SIMD2<Int32>                // planar: reference coord of canvas (0,0)
    }

    /// Composite by warping each source **directly into each output tile** — sources
    /// are warped on demand from an LRU texture/map cache, and only the final image
    /// touches disk. Peak RAM ≈ one tile + a few cached sources, independent of the
    /// panorama's size; no per-source footprint scratch (which spilled gigabytes).
    /// `encodeOutput: false` (HDR layers) leaves the composed canvas as the `.raw16` sibling of
    /// `outputURL` and skips the image encode — the caller fuses the layer raws afterwards.
    /// Forces the out-of-core path so the raw file always exists.
    func compositeStreaming(jobs: [WarpJob], canvasW: Int, canvasH: Int, bitDepth: BitDepth,
                            textureBudget: Int, mapBudget: Int, multiBand: Bool = false, deghost: Bool = false,
                            encodeOutput: Bool = true, xmpPacket: Data? = nil,
                            loadTexture: (Int) -> (texture: MTLTexture, width: Int, height: Int)?,
                            loadMap: ((Int) -> (x: [Float], y: [Float], w: Int, h: Int, cx: Int, cy: Int)?)?,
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

        let clear = try ctx.pipeline("clear_rgba")
        let warpH = try ctx.pipeline("warp_accumulate_homography")
        let warpM = try ctx.pipeline("warp_maps_accumulate")
        let normalize = try ctx.pipeline("normalize_accum")
        // Two-band (multi-band-style) blend pipelines — only when requested.
        let warpColorH = multiBand ? try ctx.pipeline("warp_color_homography") : nil
        let warpColorM = multiBand ? try ctx.pipeline("warp_color_maps") : nil
        let downsample = multiBand ? try ctx.pipeline("downsample_box") : nil
        let bandAcc = multiBand ? try ctx.pipeline(deghost ? "band_accumulate_deghost" : "band_accumulate") : nil
        let bandRes = multiBand ? try ctx.pipeline(deghost ? "band_resolve_deghost" : "band_resolve") : nil
        let bandFactor = 8, halo = 96

        // LRU caches keyed by source index.
        var texCache: [Int: (tex: MTLTexture, w: Int, h: Int, bytes: Int)] = [:]
        var texOrder: [Int] = [], texBytes = 0
        func texture(_ i: Int) -> (MTLTexture, Int, Int)? {
            if let e = texCache[i] { texOrder.removeAll { $0 == i }; texOrder.append(i); return (e.tex, e.w, e.h) }
            guard let l = loadTexture(i) else { return nil }
            let bytes = l.width * l.height * 4
            texCache[i] = (l.texture, l.width, l.height, bytes); texOrder.append(i); texBytes += bytes
            while texBytes > textureBudget, texOrder.count > 1, let old = texOrder.first {
                texOrder.removeFirst(); if let e = texCache.removeValue(forKey: old) { texBytes -= e.bytes }
            }
            return (l.texture, l.width, l.height)
        }
        var mapCache: [Int: (x: [Float], y: [Float], w: Int, h: Int, cx: Int, cy: Int, bytes: Int)] = [:]
        var mapOrder: [Int] = [], mapBytes = 0
        func map(_ i: Int) -> (x: [Float], y: [Float], w: Int, h: Int, cx: Int, cy: Int)? {
            if let e = mapCache[i] { mapOrder.removeAll { $0 == i }; mapOrder.append(i); return (e.x, e.y, e.w, e.h, e.cx, e.cy) }
            guard let m = loadMap?(i) else { return nil }
            let bytes = m.x.count * 8
            mapCache[i] = (m.x, m.y, m.w, m.h, m.cx, m.cy, bytes); mapOrder.append(i); mapBytes += bytes
            while mapBytes > mapBudget, mapOrder.count > 1, let old = mapOrder.first {
                mapOrder.removeFirst(); if let e = mapCache.removeValue(forKey: old) { mapBytes -= e.bytes }
            }
            return (m.x, m.y, m.w, m.h, m.cx, m.cy)
        }

        // Column-major tile order: a source loaded for an x-band is reused down its
        // whole height before it's evicted (good cache locality for wide panoramas).
        var tx = 0
        while tx < canvasW {
            let tw = min(tileSize, canvasW - tx)
            var ty = 0
            while ty < canvasH {
                let th = min(tileSize, canvasH - ty)
                try Task.checkCancellation()   // user aborted the stitch → stop promptly
                try autoreleasepool {
                    let hits = jobs.filter { rectsIntersect(($0.footprint.x, $0.footprint.y, $0.footprint.w, $0.footprint.h), (tx, ty, tw, th)) }
                    if hits.isEmpty { return }
                    Stitcher.diag("  tile \(tx),\(ty) \(tw)x\(th) hits=\(hits.count) inMem=\(inMemory) fp=\(Stitcher.footprintBytes() / 1_048_576)MB texCacheMB=\(texBytes / 1_048_576) mapCacheMB=\(mapBytes / 1_048_576)")

                    if multiBand, let warpColorH, let warpColorM, let downsample, let bandAcc, let bandRes {
                        // Process the tile + a halo so the low-frequency band is
                        // continuous across tile boundaries; write only the tile back.
                        let px0 = max(0, tx - halo), py0 = max(0, ty - halo)
                        let px1 = min(canvasW, tx + tw + halo), py1 = min(canvasH, ty + th + halo)
                        let pw = px1 - px0, ph = py1 - py0
                        let lw = (pw + bandFactor - 1) / bandFactor, lh = (ph + bandFactor - 1) / bandFactor
                        guard let color = ctx.makeWorkingTexture(width: pw, height: ph),
                              let lowSmall = ctx.makeWorkingTexture(width: lw, height: lh),
                              let lowAcc = ctx.makeWorkingTexture(width: pw, height: ph),
                              let highAcc = ctx.makeWorkingTexture(width: pw, height: ph),
                              let outTex = ctx.makeWorkingTexture(width: pw, height: ph, cpuReadable: true),
                              let cmd = ctx.commandQueue.makeCommandBuffer() else { throw CompError.io("gpu") }
                        for acc in [lowAcc, highAcc] {
                            if let enc = cmd.makeComputeCommandEncoder() {
                                enc.setTexture(acc, index: 0); ctx.dispatch2D(enc, pipeline: clear, width: pw, height: ph); enc.endEncoding()
                            }
                        }
                        // High band is blended near-winner-take-all (sharp detail, no
                        // cross-blur ghosting); the low band stays smooth (exposure).
                        var band = BandParams(factor: Int32(bandFactor), exponent: 8)
                        for job in hits {
                            guard let (src, _, _) = texture(job.index) else { continue }
                            if let hInv = job.hInv {
                                guard let enc = cmd.makeComputeCommandEncoder() else { continue }
                                var p = WarpHomographyParams(hInv: hInv,
                                    canvasOrigin: SIMD2(job.canvasRefOrigin.x + Int32(px0), job.canvasRefOrigin.y + Int32(py0)),
                                    srcW: Int32(job.srcW), srcH: Int32(job.srcH), featherMargin: job.feather, weightExponent: 1)
                                enc.setTexture(src, index: 0); enc.setTexture(color, index: 1)
                                enc.setBytes(&p, length: MemoryLayout<WarpHomographyParams>.stride, index: 0)
                                ctx.dispatch2D(enc, pipeline: warpColorH, width: pw, height: ph); enc.endEncoding()
                            } else {
                                guard let (mx, my, mw, mh, mcx, mcy) = map(job.index) else { continue }
                                // Index the map by ITS OWN rect (corner + dims) — NOT the job's
                                // footprint. The footprint comes from warpRoi (border-sampled)
                                // while the map comes from buildMaps (full-sampled); for spherical
                                // warps those ROIs can differ, so using the footprint stride here
                                // overruns the map array (the "Index out of range" crash) AND reads
                                // shifted rows. The map's own dims are authoritative.
                                var xs = [Float](repeating: -1, count: pw * ph), ys = [Float](repeating: -1, count: pw * ph)
                                for ry in 0..<ph { let fy = (py0 + ry) - mcy
                                    if fy >= 0, fy < mh { let srow = fy * mw, drow = ry * pw
                                        for rx in 0..<pw { let fx = (px0 + rx) - mcx
                                            if fx >= 0, fx < mw { xs[drow + rx] = mx[srow + fx]; ys[drow + rx] = my[srow + fx] } } } }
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
                                enc.setBytes(&band, length: MemoryLayout<BandParams>.stride, index: 0)
                                ctx.dispatch2D(enc, pipeline: bandAcc, width: pw, height: ph); enc.endEncoding()
                            }
                        }
                        if let enc = cmd.makeComputeCommandEncoder() {
                            enc.setTexture(lowAcc, index: 0); enc.setTexture(highAcc, index: 1); enc.setTexture(outTex, index: 2)
                            ctx.dispatch2D(enc, pipeline: bandRes, width: pw, height: ph); enc.endEncoding()
                        }
                        cmd.commit(); cmd.waitUntilCompleted()
                        if let e = cmd.error { throw CompError.io("band \(e.localizedDescription)") }
                        try writeTile(outTex, srcX: tx - px0, srcY: ty - py0, tx: tx, ty: ty, tw: tw, th: th,
                                      canvasH: canvasH, outRowBytes: outRowBytes, rawData: &rawData, useMemory: inMemory, file: outFH)
                        return
                    }

                    guard let accum = ctx.makeWorkingTexture(width: tw, height: th),
                          let outTex = ctx.makeWorkingTexture(width: tw, height: th, cpuReadable: true),
                          let cmd = ctx.commandQueue.makeCommandBuffer() else { throw CompError.io("gpu") }
                    if let enc = cmd.makeComputeCommandEncoder() {
                        enc.setTexture(accum, index: 0)
                        ctx.dispatch2D(enc, pipeline: clear, width: tw, height: th); enc.endEncoding()
                    }
                    for job in hits {
                        guard let (src, _, _) = texture(job.index) else { continue }
                        if let hInv = job.hInv {
                            guard let enc = cmd.makeComputeCommandEncoder() else { continue }
                            var p = WarpHomographyParams(hInv: hInv,
                                canvasOrigin: SIMD2(job.canvasRefOrigin.x + Int32(tx), job.canvasRefOrigin.y + Int32(ty)),
                                srcW: Int32(job.srcW), srcH: Int32(job.srcH), featherMargin: job.feather,
                                weightExponent: job.weightExponent)
                            enc.setTexture(src, index: 0); enc.setTexture(accum, index: 1)
                            enc.setBytes(&p, length: MemoryLayout<WarpHomographyParams>.stride, index: 0)
                            ctx.dispatch2D(enc, pipeline: warpH, width: tw, height: th); enc.endEncoding()
                        } else {
                            guard let (mx, my, mw, mh, mcx, mcy) = map(job.index) else { continue }
                            // Index by the map's OWN rect (buildMaps), not job.footprint (warpRoi):
                            // those ROIs differ for spherical warps → array overrun + row shift.
                            let ix = max(tx, mcx), iy = max(ty, mcy)
                            let iw = min(tx + tw, mcx + mw) - ix, ih = min(ty + th, mcy + mh) - iy
                            guard iw > 0, ih > 0 else { continue }
                            let offX = ix - mcx, offY = iy - mcy
                            var xs = [Float](repeating: -1, count: iw * ih), ys = [Float](repeating: -1, count: iw * ih)
                            for ry in 0..<ih { let s = (offY + ry) * mw + offX, d = ry * iw
                                for rx in 0..<iw { xs[d + rx] = mx[s + rx]; ys[d + rx] = my[s + rx] } }
                            guard let xt = floatTexture(xs, width: iw, height: ih),
                                  let yt = floatTexture(ys, width: iw, height: ih),
                                  let enc = cmd.makeComputeCommandEncoder() else { continue }
                            var p = WarpMapParams(tileOrigin: SIMD2(Int32(ix - tx), Int32(iy - ty)),
                                                  tileW: Int32(iw), tileH: Int32(ih), srcW: Int32(job.srcW), srcH: Int32(job.srcH),
                                                  featherMargin: job.feather, weightExponent: job.weightExponent)
                            enc.setTexture(src, index: 0); enc.setTexture(xt, index: 1); enc.setTexture(yt, index: 2)
                            enc.setTexture(accum, index: 3)
                            enc.setBytes(&p, length: MemoryLayout<WarpMapParams>.stride, index: 0)
                            ctx.dispatch2D(enc, pipeline: warpM, width: iw, height: ih); enc.endEncoding()
                        }
                    }
                    if let enc = cmd.makeComputeCommandEncoder() {
                        enc.setTexture(accum, index: 0); enc.setTexture(outTex, index: 1)
                        ctx.dispatch2D(enc, pipeline: normalize, width: tw, height: th); enc.endEncoding()
                    }
                    cmd.commit(); cmd.waitUntilCompleted()
                    if let e = cmd.error { throw CompError.io("stream \(e.localizedDescription)") }
                    try writeTile(outTex, tx: tx, ty: ty, tw: tw, th: th, canvasH: canvasH, outRowBytes: outRowBytes,
                                  rawData: &rawData, useMemory: inMemory, file: outFH)
                }
                ty += th
            }
            tx += tw
            report(Double(tx) / Double(canvasW))
        }

        // Release the source-texture + warp-map caches (can be ~GB of GPU textures + map
        // arrays) BEFORE the encode, which itself realizes the full canvas — otherwise the
        // two peak together and OOM. Nothing past here needs them.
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

    // MARK: - Phase A: warp one full-res source → footprint (chunked)

    func warpHomography(source: MTLTexture, hInv: simd_float3x3,
                        footprint fp: (x: Int, y: Int, w: Int, h: Int),
                        srcW: Int, srcH: Int, feather: Float, weightExponent: Float = 1,
                        to url: URL) throws -> Footprint {
        try writeFootprint(fp: fp, to: url) { chunkAccum, chunkOriginX, chunkOriginY, cmd in
            let pipe = try ctx.pipeline("warp_accumulate_homography")
            guard let enc = cmd.makeComputeCommandEncoder() else { return }
            var params = WarpHomographyParams(
                hInv: hInv,
                canvasOrigin: SIMD2(Int32(chunkOriginX), Int32(chunkOriginY)),
                srcW: Int32(srcW), srcH: Int32(srcH), featherMargin: feather,
                weightExponent: weightExponent)
            enc.setTexture(source, index: 0)
            enc.setTexture(chunkAccum, index: 1)
            enc.setBytes(&params, length: MemoryLayout<WarpHomographyParams>.stride, index: 0)
            ctx.dispatch2D(enc, pipeline: pipe, width: chunkAccum.width, height: chunkAccum.height)
            enc.endEncoding()
        }
    }

    func warpMaps(source: MTLTexture, xmap: [Float], ymap: [Float],
                  footprint fp: (x: Int, y: Int, w: Int, h: Int),
                  srcW: Int, srcH: Int, feather: Float, weightExponent: Float = 1,
                  to url: URL) throws -> Footprint {
        try writeFootprint(fp: fp, to: url) { chunkAccum, chunkOriginX, chunkOriginY, cmd in
            let pipe = try ctx.pipeline("warp_maps_accumulate")
            let cw = chunkAccum.width, ch = chunkAccum.height
            let offX = chunkOriginX - fp.x, offY = chunkOriginY - fp.y
            var xs = [Float](repeating: -1, count: cw * ch)
            var ys = [Float](repeating: -1, count: cw * ch)
            for ry in 0..<ch {
                let srcRow = (offY + ry) * fp.w + offX
                let dstRow = ry * cw
                for rx in 0..<cw {
                    xs[dstRow + rx] = xmap[srcRow + rx]
                    ys[dstRow + rx] = ymap[srcRow + rx]
                }
            }
            guard let xt = floatTexture(xs, width: cw, height: ch),
                  let yt = floatTexture(ys, width: cw, height: ch),
                  let enc = cmd.makeComputeCommandEncoder() else { return }
            var params = WarpMapParams(tileOrigin: SIMD2(0, 0), tileW: Int32(cw), tileH: Int32(ch),
                                       srcW: Int32(srcW), srcH: Int32(srcH), featherMargin: feather,
                                       weightExponent: weightExponent)
            enc.setTexture(source, index: 0)
            enc.setTexture(xt, index: 1)
            enc.setTexture(yt, index: 2)
            enc.setTexture(chunkAccum, index: 3)
            enc.setBytes(&params, length: MemoryLayout<WarpMapParams>.stride, index: 0)
            ctx.dispatch2D(enc, pipeline: pipe, width: cw, height: ch)
            enc.endEncoding()
        }
    }

    /// Drive Phase-A chunking: for each chunk, clear an accum, let `warp` fill it
    /// (premultiplied), read it back, and write into the footprint (RAM or file).
    private func writeFootprint(fp: (x: Int, y: Int, w: Int, h: Int), to url: URL,
                                warp: (MTLTexture, Int, Int, MTLCommandBuffer) throws -> Void) throws -> Footprint {
        let rowBytes = fp.w * 8
        let useMemory = inMemory
        var memBuf = useMemory ? [UInt8](repeating: 0, count: rowBytes * fp.h) : []
        var fh: FileHandle?
        if !inMemory {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            guard let h = try? FileHandle(forWritingTo: url) else { throw CompError.io("temp open") }
            try h.truncate(atOffset: UInt64(rowBytes * fp.h))
            fh = h
        }
        defer { try? fh?.close() }
        let clear = try ctx.pipeline("clear_rgba")

        var cy = 0
        while cy < fp.h {
            let ch = min(chunkSize, fp.h - cy)
            var cx = 0
            while cx < fp.w {
                let cw = min(chunkSize, fp.w - cx)
                try autoreleasepool {
                    guard let accum = ctx.makeWorkingTexture(width: cw, height: ch, cpuReadable: true),
                          let cmd = ctx.commandQueue.makeCommandBuffer() else { throw CompError.io("gpu") }
                    if let enc = cmd.makeComputeCommandEncoder() {
                        enc.setTexture(accum, index: 0)
                        ctx.dispatch2D(enc, pipeline: clear, width: cw, height: ch)
                        enc.endEncoding()
                    }
                    try warp(accum, fp.x + cx, fp.y + cy, cmd)
                    cmd.commit(); cmd.waitUntilCompleted()
                    if let e = cmd.error { throw CompError.io("warp \(e.localizedDescription)") }

                    var bytes = [UInt8](repeating: 0, count: cw * ch * 8)
                    bytes.withUnsafeMutableBytes { raw in
                        accum.getBytes(raw.baseAddress!, bytesPerRow: cw * 8,
                                       from: MTLRegionMake2D(0, 0, cw, ch), mipmapLevel: 0)
                    }
                    if useMemory {
                        bytes.withUnsafeBytes { src in
                            memBuf.withUnsafeMutableBytes { dst in
                                for ry in 0..<ch {
                                    memcpy(dst.baseAddress!.advanced(by: (cy + ry) * rowBytes + cx * 8),
                                           src.baseAddress!.advanced(by: ry * cw * 8), cw * 8)
                                }
                            }
                        }
                    } else {
                        for ry in 0..<ch {
                            try fh!.seek(toOffset: UInt64((cy + ry) * rowBytes + cx * 8))
                            fh!.write(Data(bytes[ry * cw * 8 ..< ry * cw * 8 + cw * 8]))
                        }
                    }
                }
                cx += cw
            }
            cy += ch
        }
        return Footprint(x: fp.x, y: fp.y, width: fp.w, height: fp.h, url: url, data: useMemory ? memBuf : nil)
    }

    // MARK: - Phase B: composite footprints → output (tiled) → encode

    func composite(footprints: [Footprint], canvasW: Int, canvasH: Int,
                   bitDepth: BitDepth, to outputURL: URL) throws -> (w: Int, h: Int) {
        let outRowBytes = canvasW * 8
        var rawData = inMemory ? [UInt8](repeating: 0, count: outRowBytes * canvasH) : []
        let rawURL = outputURL.deletingPathExtension().appendingPathExtension("raw16")
        var outFH: FileHandle?
        if !inMemory {
            FileManager.default.createFile(atPath: rawURL.path, contents: nil)
            guard let h = try? FileHandle(forWritingTo: rawURL) else { throw CompError.io("out open") }
            try h.truncate(atOffset: UInt64(outRowBytes * canvasH))
            outFH = h
        }

        let clear = try ctx.pipeline("clear_rgba")
        let add = try ctx.pipeline("add_premult_crop")
        let normalize = try ctx.pipeline("normalize_accum")

        var ty = 0
        while ty < canvasH {
            let th = min(tileSize, canvasH - ty)
            var tx = 0
            while tx < canvasW {
                let tw = min(tileSize, canvasW - tx)
                try autoreleasepool {
                    let overlapping = footprints.filter {
                        rectsIntersect(($0.x, $0.y, $0.width, $0.height), (tx, ty, tw, th))
                    }
                    if overlapping.isEmpty { return }

                    guard let accum = ctx.makeWorkingTexture(width: tw, height: th),
                          let outTex = ctx.makeWorkingTexture(width: tw, height: th, cpuReadable: true),
                          let cmd = ctx.commandQueue.makeCommandBuffer() else { throw CompError.io("gpu") }
                    if let enc = cmd.makeComputeCommandEncoder() {
                        enc.setTexture(accum, index: 0)
                        ctx.dispatch2D(enc, pipeline: clear, width: tw, height: th)
                        enc.endEncoding()
                    }
                    for fp in overlapping {
                        let ix = max(tx, fp.x), iy = max(ty, fp.y)
                        let iw = min(tx + tw, fp.x + fp.width) - ix
                        let ih = min(ty + th, fp.y + fp.height) - iy
                        guard iw > 0, ih > 0, let crop = readCrop(fp, x: ix, y: iy, w: iw, h: ih),
                              let enc = cmd.makeComputeCommandEncoder() else { continue }
                        enc.setTexture(crop, index: 0)
                        enc.setTexture(accum, index: 1)
                        var origin = SIMD2<Int32>(Int32(ix - tx), Int32(iy - ty))
                        enc.setBytes(&origin, length: MemoryLayout<SIMD2<Int32>>.stride, index: 0)
                        ctx.dispatch2D(enc, pipeline: add, width: iw, height: ih)
                        enc.endEncoding()
                    }
                    if let enc = cmd.makeComputeCommandEncoder() {
                        enc.setTexture(accum, index: 0)
                        enc.setTexture(outTex, index: 1)
                        ctx.dispatch2D(enc, pipeline: normalize, width: tw, height: th)
                        enc.endEncoding()
                    }
                    cmd.commit(); cmd.waitUntilCompleted()
                    if let e = cmd.error { throw CompError.io("composite \(e.localizedDescription)") }

                    try writeTile(outTex, tx: tx, ty: ty, tw: tw, th: th, canvasH: canvasH,
                                  outRowBytes: outRowBytes, rawData: &rawData,
                                  useMemory: inMemory, file: outFH)
                }
                tx += tw
            }
            ty += th
        }

        if inMemory {
            try encodeRaw(data: rawData, width: canvasW, height: canvasH, to: outputURL, bitDepth: bitDepth)
        } else {
            try? outFH?.close()
            try encodeRaw(rawURL: rawURL, width: canvasW, height: canvasH, to: outputURL, bitDepth: bitDepth)
            try? FileManager.default.removeItem(at: rawURL)
        }
        return (canvasW, canvasH)
    }

    // MARK: - IO helpers

    /// Read a crop from a footprint (RAM buffer or temp file) into an rgba16Float texture.
    private func readCrop(_ fp: Footprint, x: Int, y: Int, w: Int, h: Int) -> MTLTexture? {
        let fpRowBytes = fp.width * 8
        var bytes = [UInt8](repeating: 0, count: w * h * 8)
        if let data = fp.data {
            for ry in 0..<h {
                let off = (y - fp.y + ry) * fpRowBytes + (x - fp.x) * 8
                bytes.replaceSubrange(ry * w * 8 ..< ry * w * 8 + w * 8, with: data[off ..< off + w * 8])
            }
        } else {
            guard let fh = try? FileHandle(forReadingFrom: fp.url) else { return nil }
            defer { try? fh.close() }
            for ry in 0..<h {
                let off = (y - fp.y + ry) * fpRowBytes + (x - fp.x) * 8
                guard (try? fh.seek(toOffset: UInt64(off))) != nil,
                      let row = try? fh.read(upToCount: w * 8), row.count == w * 8 else { return nil }
                bytes.replaceSubrange(ry * w * 8 ..< ry * w * 8 + w * 8, with: row)
            }
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
                                                            width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]; desc.storageMode = .shared
        guard let tex = ctx.device.makeTexture(descriptor: desc) else { return nil }
        bytes.withUnsafeBytes { raw in
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                        withBytes: raw.baseAddress!, bytesPerRow: w * 8)
        }
        return tex
    }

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
            // Write bottom-up: the warp/Metal→CGImage pipeline nets one vertical
            // inversion, so flipping the destination row here makes the file upright.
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
