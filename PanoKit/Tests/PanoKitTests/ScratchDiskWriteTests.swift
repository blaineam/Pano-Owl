import Testing
import Foundation
import simd
@preconcurrency import Metal
import CoreGraphics
import ImageIO
@testable import PanoStitch
import PanoMetal
import PanoTypes
@testable import PanoCore

/// Pins what the out-of-core canvas scratch **costs the disk**.
///
/// The report this closes: an App Store disk-writes diagnostic billing 10.6 GB to
/// `OutOfCoreCompositor.writeTile`. The canvas was stored row-major while tiles are
/// composed column-major, so every tile landed as `th` separate ≤ 8 KB writes, each
/// only partly filling the file-system blocks it touched. Once the kernel flushed
/// those blocks — which it does between tiles when a tile takes seconds, as on a
/// phone — the neighbouring tile column dirtied and billed them all over again.
///
/// The measurement is `ri_logical_writes`, the counter iOS's disk-write limit is
/// charged against. The per-tile `fsync` stands in for the writeback a slow compose
/// gets on device; without it a Mac finishes the whole canvas inside one writeback
/// window and under-reports the cost.
///
/// The counter is per-PROCESS, hence `withMemoryGate` (and `--no-parallel`).
@Suite("Out-of-core scratch disk writes", .serialized)
struct ScratchDiskWriteTests {

    static func logicalBytesWritten() -> Int {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        precondition(rc == 0)
        return Int(info.ri_logical_writes)
    }

    static func flush(_ url: URL) {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return }
        fsync(fd)
        close(fd)
    }

    @Test("The canvas scratch is billed about once, even with writeback between tiles",
          arguments: [false, true])
    func scratchWritesAreNotAmplified(useMetal: Bool) async throws {
        try await withMemoryGate {
            let compute: OutOfCoreCompositor.Compute
            if useMetal {
                guard let ctx = try? MetalContext() else { print("DISKWRITES: no Metal — skipping"); return }
                compute = .metal(ctx)
            } else {
                compute = .cpu
            }

            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let out = dir.appendingPathComponent("pano.heic")
            let raw = dir.appendingPathComponent("pano.raw16")

            // An odd width, so no row segment happens to start on a block boundary.
            let canvasW = 6007, canvasH = 3001
            var compositor = OutOfCoreCompositor(compute: compute)
            compositor.tileSize = 1024      // the on-device tile
            compositor.statsTag = useMetal ? 0x0D15C1 : 0x0D15C0
            let tag = compositor.statsTag
            OutOfCoreCompositor.tileStatsSink = { if $0.tag == tag { Self.flush(raw) } }
            defer { OutOfCoreCompositor.tileStatsSink = nil }

            // One small source stretched over the whole canvas: every tile is covered,
            // and nothing but the canvas scratch is written.
            let side = 64
            let pixels = [UInt8](repeating: 200, count: side * side * 4)
            let hInv = simd_float3x3(diagonal: SIMD3(Float(side - 1) / Float(canvasW),
                                                     Float(side - 1) / Float(canvasH), 1))
            let job = OutOfCoreCompositor.WarpJob(footprint: (0, 0, canvasW, canvasH), index: 0,
                                                  srcW: side, srcH: side, feather: 4, weightExponent: 1,
                                                  hInv: hInv, canvasRefOrigin: SIMD2(0, 0))
            let source: OutOfCoreCompositor.Source
            switch compute {
            case .cpu:
                source = .cpu(CPUCompute.Image(pixels: pixels, width: side, height: side))
            case .metal(let ctx):
                let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                                    width: side, height: side, mipmapped: false)
                desc.usage = [.shaderRead]; desc.storageMode = .shared
                let tex = try #require(ctx.device.makeTexture(descriptor: desc))
                tex.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0,
                            withBytes: pixels, bytesPerRow: side * 4)
                source = .metal(tex)
            }

            let before = Self.logicalBytesWritten()
            // encodeOutput: false leaves exactly the canvas scratch on disk.
            _ = try compositor.compositeStreaming(jobs: [job], canvasW: canvasW, canvasH: canvasH,
                                                  bitDepth: .sixteen, textureBudget: 1 << 20, mapBudget: 0,
                                                  encodeOutput: false,
                                                  loadSource: { _ in (source, side, side) },
                                                  loadMap: nil, report: { _ in }, to: out)
            Self.flush(raw)
            let billed = Self.logicalBytesWritten() - before

            let payload = canvasW * canvasH * 8
            let ratio = Double(billed) / Double(payload)
            print("DISKWRITES: metal=\(useMetal) payload \(payload / 1_000_000) MB, "
                  + "billed \(billed / 1_000_000) MB, ×\(String(format: "%.2f", ratio))")
            #expect(ratio >= 0.9, "the counter missed the scratch — this measurement is vacuous")
            #expect(ratio <= 1.15, "the canvas scratch cost ×\(String(format: "%.2f", ratio)) its own size in logical writes")
        }
    }

    // MARK: - The whole encode, not just the compose

    /// One out-of-core stitch from compose to the finished file, per output route.
    /// `streamsTIFF` forces the memory budget under what a single-image encode needs.
    ///
    /// `allowance` is what the route legitimately has to write besides the finished
    /// file, in bytes per canvas pixel: the HEIC encode needs one 8-bit canvas to read
    /// from; the BigTIFF needs nothing, because the canvas can be composed into it.
    @Test("An out-of-core stitch writes only what its output route needs",
          arguments: [Route(bitDepth: .eight, streamsTIFF: false, allowance: 4),
                      Route(bitDepth: .eight, streamsTIFF: true, allowance: 0),
                      Route(bitDepth: .sixteen, streamsTIFF: true, allowance: 0),
                      Route(bitDepth: .sixteen, streamsTIFF: false, allowance: 8),
                      Route(bitDepth: .ten, streamsTIFF: false, allowance: 8)])
    func encodeWritesAreBounded(route: Route) async throws {
        try await withMemoryGate {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let saved = Stitcher.availMemoryOverrideMB
            defer { Stitcher.availMemoryOverrideMB = saved }
            Stitcher.availMemoryOverrideMB = route.streamsTIFF ? 64 : 8192

            let tag = 0x0D15D0
            OutOfCoreCompositor.tileStatsSink = { if $0.tag == tag { Self.flushAll(in: dir) } }
            defer { OutOfCoreCompositor.tileStatsSink = nil }

            // Wide, like the canvases that reach the BigTIFF route.
            let canvasW = 12007, canvasH = 1501
            let out = dir.appendingPathComponent(route.bitDepth == .sixteen ? "pano.png" : "pano.heic")
            let before = Self.logicalBytesWritten()
            try Self.compose(inMemory: false, bitDepth: route.bitDepth, canvasW: canvasW,
                             canvasH: canvasH, statsTag: tag, to: out)
            Self.flushAll(in: dir)
            let billed = Self.logicalBytesWritten() - before

            let tiff = out.deletingPathExtension().appendingPathExtension("tiff")
            let final = route.streamsTIFF ? tiff : out
            let finalBytes = try #require(try final.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(leftovers == [final.lastPathComponent], "scratch left behind: \(leftovers)")

            let pixels = canvasW * canvasH
            print("DISKWRITES-ENCODE: \(route) billed \(billed / 1_000_000) MB = "
                  + "\(String(format: "%.2f", Double(billed) / Double(pixels))) B/px, "
                  + "file \(finalBytes / 1_000_000) MB")
            let bound = Int(Double(pixels * route.allowance + finalBytes) * 1.15)
            #expect(billed <= bound, "billed \(billed / 1_000_000) MB, bound \(bound / 1_000_000) MB")
            // The BigTIFF may pad rows, but only by a little at these widths.
            if route.streamsTIFF {
                let tight = pixels * (route.bitDepth == .sixteen ? 8 : 4)
                #expect(Double(finalBytes) <= Double(tight) * 1.4)
            }
        }
    }

    struct Route: Sendable, CustomStringConvertible {
        let bitDepth: BitDepth
        let streamsTIFF: Bool
        let allowance: Int
        var description: String {
            "\(bitDepth) \(streamsTIFF ? "BigTIFF" : "ImageIO")"
        }
    }

    static func flushAll(in dir: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] {
            flush(dir.appendingPathComponent(name))
        }
    }

    // MARK: - Padded rows must not change a single pixel

    /// Compose one structured frame over an odd-sized canvas that spans several
    /// block-aligned tiles. Structured, so a wrong stride or offset cannot pass.
    static func compose(inMemory: Bool, bitDepth: BitDepth, canvasW: Int = 4501, canvasH: Int = 1103,
                        statsTag: Int = 0, encodeOutput: Bool = true, to out: URL) throws {
        let side = 256
        var pixels = [UInt8](repeating: 255, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                let i = (y * side + x) * 4
                pixels[i] = UInt8(x); pixels[i + 1] = UInt8(y); pixels[i + 2] = UInt8((x ^ y) & 255)
            }
        }
        var compositor = OutOfCoreCompositor(compute: .cpu)
        compositor.tileSize = 1024
        compositor.inMemory = inMemory
        compositor.statsTag = statsTag
        let hInv = simd_float3x3(diagonal: SIMD3(Float(side - 1) / Float(canvasW),
                                                 Float(side - 1) / Float(canvasH), 1))
        let job = OutOfCoreCompositor.WarpJob(footprint: (0, 0, canvasW, canvasH), index: 0,
                                              srcW: side, srcH: side, feather: 4, weightExponent: 1,
                                              hInv: hInv, canvasRefOrigin: SIMD2(0, 0))
        _ = try compositor.compositeStreaming(jobs: [job], canvasW: canvasW, canvasH: canvasH,
                                              bitDepth: bitDepth, textureBudget: 1 << 20, mapBudget: 0,
                                              encodeOutput: encodeOutput,
                                              loadSource: { _ in
                                                  (.cpu(CPUCompute.Image(pixels: pixels, width: side, height: side)), side, side)
                                              },
                                              loadMap: nil, report: { _ in }, to: out)
    }

    /// The image file's samples redrawn as RGBA16, so containers compare by pixel.
    static func decoded(_ url: URL) throws -> Data {
        let src = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        let w = image.width, h = image.height
        var data = Data(count: w * h * 8)
        try data.withUnsafeMutableBytes { buffer in
            let ctx = try #require(CGContext(data: buffer.baseAddress, width: w, height: h,
                                             bitsPerComponent: 16, bytesPerRow: w * 8,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                                 | CGBitmapInfo.byteOrder16Little.rawValue))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return data
    }

    /// 8-bit goes through `narrowTo8`, 10- and 16-bit hand ImageIO the padded file
    /// itself; the in-memory path composes the same canvas with tight rows.
    @Test("Out-of-core output matches the in-memory canvas",
          arguments: [BitDepth.eight, .ten, .sixteen])
    func paddedScratchEncodesTheSameImage(bitDepth: BitDepth) async throws {
        try await withMemoryGate {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let ext = bitDepth == .sixteen ? "png" : "heic"
            let ram = dir.appendingPathComponent("ram.\(ext)")
            let disk = dir.appendingPathComponent("disk.\(ext)")
            try Self.compose(inMemory: true, bitDepth: bitDepth, to: ram)
            try Self.compose(inMemory: false, bitDepth: bitDepth, to: disk)
            #expect(try Self.decoded(disk) == Self.decoded(ram))
        }
    }

    @Test("A BigTIFF composed in place matches the converted scratch and maps in place",
          arguments: [BitDepth.eight, .sixteen])
    func composedBigTIFFMatches(bitDepth: BitDepth) async throws {
        try await withMemoryGate {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let saved = Stitcher.availMemoryOverrideMB
            defer { Stitcher.availMemoryOverrideMB = saved }
            // Wider than one tile at either depth.
            let w = 9001, h = 1103

            Stitcher.availMemoryOverrideMB = 8
            let direct = dir.appendingPathComponent("direct.heic")
            try Self.compose(inMemory: false, bitDepth: bitDepth, canvasW: w, canvasH: h, to: direct)
            let directTIFF = dir.appendingPathComponent("direct.tiff")

            // The reference: a tight canvas from RAM, through the strip converter.
            let raw = dir.appendingPathComponent("ref.raw16")
            try Self.compose(inMemory: false, bitDepth: .sixteen, canvasW: w, canvasH: h,
                             encodeOutput: false, to: raw)
            let ref = dir.appendingPathComponent("ref.tiff")
            try StreamingTIFF.write(raw16URL: raw, width: w, height: h, bitDepth: bitDepth, to: ref,
                                    sourceRowBytes: OutOfCoreCompositor.scratchRowBytes(width: w))
            #expect(try Self.decoded(directTIFF) == Self.decoded(ref))

            #expect(CorrectionSource.tiffLayout(directTIFF) != nil, "the editor must map it in place")
            let a = try CorrectionSource.open(directTIFF, scratchDirectory: dir)
            let b = try CorrectionSource.open(ref, scratchDirectory: dir)
            var differing = 0
            for row in 0..<h {
                for col in 0..<w where a.pixel(col: col, row: row) != b.pixel(col: col, row: row) {
                    differing += 1
                }
            }
            #expect(differing == 0)
        }
    }

    @Test("The streaming TIFF drops the row padding", arguments: [BitDepth.eight, .sixteen])
    func streamingTIFFIgnoresPadding(bitDepth: BitDepth) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (tight, padded, rowBytes) = try Self.rawPair(in: dir, name: "c", seed: 1)
        let a = dir.appendingPathComponent("tight.tiff"), b = dir.appendingPathComponent("padded.tiff")
        try StreamingTIFF.write(raw16URL: tight, width: Self.rawW, height: Self.rawH,
                                bitDepth: bitDepth, to: a)
        try StreamingTIFF.write(raw16URL: padded, width: Self.rawW, height: Self.rawH,
                                bitDepth: bitDepth, to: b, sourceRowBytes: rowBytes)
        #expect(try Data(contentsOf: a) == Data(contentsOf: b))
    }

    @Test("The HDR fuse reads padded layers and writes a tight canvas")
    func fuseIgnoresPadding() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let one = try Self.rawPair(in: dir, name: "a", seed: 1)
        let two = try Self.rawPair(in: dir, name: "b", seed: 7)
        let a = dir.appendingPathComponent("tight.fused"), b = dir.appendingPathComponent("padded.fused")
        try StreamingFuse.fuseRaw16(layerURLs: [one.tight, two.tight], width: Self.rawW,
                                    height: Self.rawH, to: a)
        try StreamingFuse.fuseRaw16(layerURLs: [one.padded, two.padded], width: Self.rawW,
                                    height: Self.rawH, layerRowBytes: one.rowBytes, to: b)
        let fused = try Data(contentsOf: b)
        #expect(fused.count == Self.rawW * Self.rawH * 8)
        #expect(try Data(contentsOf: a) == fused)
    }

    /// Wide enough that both the TIFF and the fuse take more than one strip.
    static let rawW = 1201, rawH = 1801

    /// The same pseudo-random canvas twice: tightly packed, and padded the way the
    /// compositor writes it (with junk in the padding, so reading it shows).
    static func rawPair(in dir: URL, name: String, seed: Int) throws
        -> (tight: URL, padded: URL, rowBytes: Int) {
        let rowBytes = OutOfCoreCompositor.scratchRowBytes(width: rawW)
        precondition(rowBytes > rawW * 8, "this width must need padding")
        var tight = Data(count: rawW * rawH * 8)
        var padded = Data(repeating: 0xAB, count: rowBytes * rawH)
        for y in 0..<rawH {
            var row = [UInt16](repeating: 65535, count: rawW * 4)
            for i in 0..<(rawW * 4) where i % 4 != 3 {
                row[i] = UInt16(truncatingIfNeeded: (y &* 31 &+ i &+ seed) &* 2654435761)
            }
            let bytes = row.withUnsafeBytes { Data($0) }
            tight.replaceSubrange((y * rawW * 8)..<((y + 1) * rawW * 8), with: bytes)
            padded.replaceSubrange((y * rowBytes)..<(y * rowBytes + rawW * 8), with: bytes)
        }
        let a = dir.appendingPathComponent("\(name)-tight.raw16")
        let b = dir.appendingPathComponent("\(name)-padded.raw16")
        try tight.write(to: a)
        try padded.write(to: b)
        return (a, b, rowBytes)
    }
}
