import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@preconcurrency import Metal
import simd
import PanoTypes
import PanoMetal

/// Memory-bounded, arbitrarily-large stitching. Instead of holding the whole
/// panorama canvas in memory (the old "downscale to fit" approach), it:
///   Phase A — warps each FULL-RES source into a premultiplied footprint, written
///             to a temp file in chunks (RAM bounded by one chunk).
///   Phase B — composes the output one TILE at a time into a raw file, reading
///             only the footprint crops that overlap each tile (RAM bounded by
///             one tile + its overlaps).
///   Encode  — streams the raw file to PNG/HEIF via a data provider (the OS pages
///             it in row-by-row, so encode RAM is bounded too).
/// Peak RAM is governed by tile/chunk size, NOT by the panorama's resolution.
struct OutOfCoreCompositor {

    let ctx: MetalContext
    var tileSize = 1024      // output composite tile
    var chunkSize = 1024     // Phase-A warp chunk

    /// A warped source on disk: raw premultiplied rgba16Float, width*height*8 bytes.
    struct Footprint {
        let x: Int, y: Int, width: Int, height: Int
        let url: URL
    }

    enum CompError: Error { case io(String) }

    // MARK: - Phase A: warp one full-res source → footprint temp (chunked)

    /// Planar homography warp. `hInv` maps canvas(pano) coords → full-res source.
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

    /// Projection warp (equirectangular / cylindrical) from OpenCV-built maps.
    func warpMaps(source: MTLTexture, xmap: [Float], ymap: [Float],
                  footprint fp: (x: Int, y: Int, w: Int, h: Int),
                  srcW: Int, srcH: Int, feather: Float, weightExponent: Float = 1,
                  to url: URL) throws -> Footprint {
        try writeFootprint(fp: fp, to: url) { chunkAccum, chunkOriginX, chunkOriginY, cmd in
            let pipe = try ctx.pipeline("warp_maps_accumulate")
            // Upload only this chunk's slice of the maps.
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
    /// (premultiplied), read it back, and append to the footprint temp file.
    private func writeFootprint(fp: (x: Int, y: Int, w: Int, h: Int), to url: URL,
                                warp: (MTLTexture, Int, Int, MTLCommandBuffer) throws -> Void) throws -> Footprint {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: url) else { throw CompError.io("temp open") }
        defer { try? fh.close() }
        let rowBytes = fp.w * 8
        try fh.truncate(atOffset: UInt64(rowBytes * fp.h))
        let clear = try ctx.pipeline("clear_rgba")

        var cy = 0
        while cy < fp.h {
            let ch = min(chunkSize, fp.h - cy)
            var cx = 0
            while cx < fp.w {
                let cw = min(chunkSize, fp.w - cx)
                // Drain Metal textures/command buffers every chunk — without this
                // they accumulate until the function returns (OOM on big sources).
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

                    // Read chunk back (rgba16Float = 8 bytes/px) and scatter into the
                    // footprint file row by row.
                    var bytes = [UInt8](repeating: 0, count: cw * ch * 8)
                    bytes.withUnsafeMutableBytes { raw in
                        accum.getBytes(raw.baseAddress!, bytesPerRow: cw * 8,
                                       from: MTLRegionMake2D(0, 0, cw, ch), mipmapLevel: 0)
                    }
                    for ry in 0..<ch {
                        let offset = (cy + ry) * rowBytes + cx * 8
                        try fh.seek(toOffset: UInt64(offset))
                        let rowStart = ry * cw * 8
                        fh.write(Data(bytes[rowStart..<rowStart + cw * 8]))
                    }
                }
                cx += cw
            }
            cy += ch
        }
        return Footprint(x: fp.x, y: fp.y, width: fp.w, height: fp.h, url: url)
    }

    // MARK: - Phase B: composite footprints → output (tiled) → encode

    func composite(footprints: [Footprint], canvasW: Int, canvasH: Int,
                   bitDepth: BitDepth, to outputURL: URL) throws -> (w: Int, h: Int) {
        // Raw 16-bit RGBA output backing file (on disk, not RAM).
        let rawURL = outputURL.deletingPathExtension().appendingPathExtension("raw16")
        FileManager.default.createFile(atPath: rawURL.path, contents: nil)
        guard let outFH = try? FileHandle(forWritingTo: rawURL) else { throw CompError.io("out open") }
        let outRowBytes = canvasW * 8
        try outFH.truncate(atOffset: UInt64(outRowBytes * canvasH))

        let clear = try ctx.pipeline("clear_rgba")
        let add = try ctx.pipeline("add_premult_crop")
        let normalize = try ctx.pipeline("normalize_accum")

        var ty = 0
        while ty < canvasH {
            let th = min(tileSize, canvasH - ty)
            var tx = 0
            while tx < canvasW {
                let tw = min(tileSize, canvasW - tx)
                // Per-tile autorelease pool — thousands of tiles each allocate
                // Metal textures/command buffers; drain them every tile or RAM
                // grows with tile count → OOM on large canvases.
                try autoreleasepool {
                    let overlapping = footprints.filter {
                        rectsIntersect(($0.x, $0.y, $0.width, $0.height), (tx, ty, tw, th))
                    }
                    if overlapping.isEmpty { return } // leaves zeros (transparent)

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

                    try writeTileToRaw(outTex, tx: tx, ty: ty, tw: tw, th: th,
                                       outFH: outFH, outRowBytes: outRowBytes)
                }
                tx += tw
            }
            ty += th
        }
        try? outFH.close()

        try encodeRaw(rawURL: rawURL, width: canvasW, height: canvasH,
                      to: outputURL, bitDepth: bitDepth)
        try? FileManager.default.removeItem(at: rawURL)
        return (canvasW, canvasH)
    }

    // MARK: - IO helpers

    /// Read a crop from a footprint temp into an rgba16Float texture.
    private func readCrop(_ fp: Footprint, x: Int, y: Int, w: Int, h: Int) -> MTLTexture? {
        guard let fh = try? FileHandle(forReadingFrom: fp.url) else { return nil }
        defer { try? fh.close() }
        let fpRowBytes = fp.width * 8
        var bytes = [UInt8](repeating: 0, count: w * h * 8)
        for ry in 0..<h {
            let off = (y - fp.y + ry) * fpRowBytes + (x - fp.x) * 8
            guard (try? fh.seek(toOffset: UInt64(off))) != nil,
                  let row = try? fh.read(upToCount: w * 8), row.count == w * 8 else { return nil }
            bytes.replaceSubrange(ry * w * 8 ..< ry * w * 8 + w * 8, with: row)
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

    /// Read a normalized tile (rgba16Float, straight alpha) and write it into the
    /// raw 16-bit-uint output file, converting half→uint16.
    private func writeTileToRaw(_ tex: MTLTexture, tx: Int, ty: Int, tw: Int, th: Int,
                                outFH: FileHandle, outRowBytes: Int) throws {
        var halfBytes = [UInt16](repeating: 0, count: tw * th * 4)
        halfBytes.withUnsafeMutableBytes { raw in
            tex.getBytes(raw.baseAddress!, bytesPerRow: tw * 8,
                         from: MTLRegionMake2D(0, 0, tw, th), mipmapLevel: 0)
        }
        var u16 = [UInt16](repeating: 0, count: tw * 4)
        for ry in 0..<th {
            for rx in 0..<(tw * 4) {
                let h = Float(Float16(bitPattern: halfBytes[ry * tw * 4 + rx]))
                u16[rx] = UInt16(max(0, min(1, h)) * 65535 + 0.5)
            }
            let off = (ty + ry) * outRowBytes + tx * 8
            try outFH.seek(toOffset: UInt64(off))
            u16.withUnsafeBytes { outFH.write(Data($0)) }
        }
    }

    /// Stream-encode the raw 16-bit file to PNG/HEIF via a data provider so the OS
    /// pages it in rather than loading the whole image into RAM.
    private func encodeRaw(rawURL: URL, width: Int, height: Int, to url: URL, bitDepth: BitDepth) throws {
        guard let provider = CGDataProvider(url: rawURL as CFURL) else { throw CompError.io("provider") }
        let bitsPerComponent = 16, bitsPerPixel = 64
        let info: CGBitmapInfo = [CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                  CGBitmapInfo.byteOrder16Little]
        guard let cg = CGImage(width: width, height: height,
                               bitsPerComponent: bitsPerComponent, bitsPerPixel: bitsPerPixel,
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
