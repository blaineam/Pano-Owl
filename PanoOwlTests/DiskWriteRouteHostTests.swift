import Testing
import Foundation
import CoreGraphics
import ImageIO
import simd
import PanoTypes
@testable import PanoCore
@testable import PanoStitch

/// The 2.5.7 disk-write routes through the app host: composing and fusing straight into
/// the file that ships. What they cost the disk is measured in the package suites; here
/// the requirement is that they produce the same picture, that the editor can still open
/// it, and that an abandoned export leaves nothing behind.
///
/// None of these forces the low-memory route: the budget is process-wide, and the macOS
/// bundle has no gate to keep it from reaching a test running alongside.
struct DiskWriteRouteHostTests {

    /// The Simulator reports no available memory, which would send every on-disk compose
    /// to the BigTIFF. As in `CorrectionRenderHostTests`, give it a device-like budget
    /// for the duration, under the gate because the budget is process-wide.
    private static func gated<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        #if os(iOS)
        return try await withStitchGate {
            setenv("PANO_AVAIL_MB", "2000", 1)
            defer { unsetenv("PANO_AVAIL_MB") }
            return try await body()
        }
        #else
        return try await body()
        #endif
    }

    private static func scratchDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("routes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Opaque RGBA16 rows that differ everywhere, so a wrong offset or stride cannot pass.
    private static func row(_ y: Int, width: Int, seed: Int) -> [UInt16] {
        var out = [UInt16](repeating: 65535, count: width * 4)
        for i in 0..<(width * 4) where i % 4 != 3 {
            out[i] = UInt16(truncatingIfNeeded: (y &* 31 &+ i &+ seed) &* 2654435761)
        }
        return out
    }

    @Test("An HDR fuse into a TIFF canvas matches fusing, then copying, and leaves no extra files",
          arguments: [BitDepth.eight, .sixteen])
    func fuseStraightIntoACanvas(bitDepth: BitDepth) throws {
        let dir = try Self.scratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Tall enough that both the fuse and the TIFF take more than one strip.
        let w = 701, h = 1601
        let layers = try [1, 9].map { seed -> URL in
            var data = Data()
            for y in 0..<h { Self.row(y, width: w, seed: seed).withUnsafeBytes { data.append(contentsOf: $0) } }
            let url = dir.appendingPathComponent("layer\(seed).raw16")
            try data.write(to: url)
            return url
        }

        let fused = dir.appendingPathComponent("fused.raw16")
        try StreamingFuse.fuseRaw16(layerURLs: layers, width: w, height: h, to: fused)
        let reference = dir.appendingPathComponent("reference.tiff")
        try StreamingTIFF.write(raw16URL: fused, width: w, height: h, bitDepth: bitDepth, to: reference)
        try FileManager.default.removeItem(at: fused)

        let direct = dir.appendingPathComponent("direct.tiff")
        let canvas = try StreamingTIFF.Canvas(url: direct, width: w, height: h, bitDepth: bitDepth)
        #expect(!FileManager.default.fileExists(atPath: direct.path), "unfinished output must not look finished")
        try StreamingFuse.fuseRaw16(layerURLs: layers, width: w, height: h, into: canvas.pixels)
        try canvas.commit(xmpPacket: nil)
        canvas.discard()                       // a no-op once committed
        #expect(try Data(contentsOf: direct) == Data(contentsOf: reference))

        // An abandoned canvas takes its half-written file with it.
        let abandoned = try StreamingTIFF.Canvas(url: dir.appendingPathComponent("abandoned.tiff"),
                                                 width: w, height: h, bitDepth: bitDepth)
        abandoned.discard()
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(left == ["direct.tiff", "layer1.raw16", "layer9.raw16", "reference.tiff"])
    }

    @Test("A BigTIFF with padded rows, one per strip, maps in place with every sample intact")
    func paddedBigTIFFMapsInPlace() throws {
        let dir = try Self.scratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = 701, h = 64
        let rowBytes = OutOfCoreCompositor.scratchRowBytes(width: w)
        let dataOffset = OutOfCoreCompositor.scratchBlockBytes
        let url = dir.appendingPathComponent("padded.tiff")
        // Junk wherever no pixel goes, so reading the padding shows.
        var contents = Data(repeating: 0xAB, count: dataOffset + rowBytes * h)
        contents.replaceSubrange(0..<StreamingTIFF.header.count, with: StreamingTIFF.header)
        for y in 0..<h {
            let start = dataOffset + y * rowBytes
            Self.row(y, width: w, seed: 3).withUnsafeBytes {
                contents.replaceSubrange(start..<(start + $0.count), with: $0)
            }
        }
        try contents.write(to: url)
        let handle = try FileHandle(forUpdating: url)
        try StreamingTIFF.finish(handle, ifdOffset: UInt64(contents.count), width: w, height: h,
                                 sixteen: true, rowsPerStrip: 1,
                                 stripOffsets: (0..<h).map { UInt64(dataOffset + $0 * rowBytes) },
                                 stripByteCounts: Array(repeating: UInt64(w * 8), count: h),
                                 xmpPacket: nil)
        try handle.close()

        let layout = try #require(CorrectionSource.tiffLayout(url), "the editor must map it in place")
        #expect(layout.rowStride == rowBytes)
        let plane = try CorrectionSource.open(url, scratchDirectory: dir)
        // The same samples from a tightly packed TIFF are the reference.
        var tight = Data()
        for y in 0..<h { Self.row(y, width: w, seed: 3).withUnsafeBytes { tight.append(contentsOf: $0) } }
        let raw = dir.appendingPathComponent("tight.raw16")
        try tight.write(to: raw)
        let reference = dir.appendingPathComponent("tight.tiff")
        try StreamingTIFF.write(raw16URL: raw, width: w, height: h, bitDepth: .sixteen, to: reference)
        let expected = try CorrectionSource.open(reference, scratchDirectory: dir)
        var differing = 0
        for y in 0..<h {
            for x in 0..<w where plane.pixel(col: x, row: y) != expected.pixel(col: x, row: y) { differing += 1 }
        }
        #expect(differing == 0)
    }

    @Test("A stitch composed on disk matches the one composed in memory",
          arguments: [BitDepth.eight, .sixteen])
    func outOfCoreMatchesInMemory(bitDepth: BitDepth) async throws {
        try await Self.gated { try Self.compareRoutes(bitDepth: bitDepth) }
    }

    private static func compareRoutes(bitDepth: BitDepth) throws {
        let dir = try Self.scratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let side = 128, w = 2301, h = 617
        var source = [UInt8](repeating: 255, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                let i = (y * side + x) * 4
                source[i] = UInt8(x * 2); source[i + 1] = UInt8(y * 2); source[i + 2] = UInt8((x ^ y) & 255)
            }
        }
        func compose(inMemory: Bool) throws -> Data {
            var compositor = OutOfCoreCompositor(compute: .cpu)
            compositor.tileSize = 1024
            compositor.inMemory = inMemory
            let hInv = simd_float3x3(diagonal: SIMD3(Float(side - 1) / Float(w), Float(side - 1) / Float(h), 1))
            let job = OutOfCoreCompositor.WarpJob(footprint: (0, 0, w, h), index: 0, srcW: side, srcH: side,
                                                  feather: 4, weightExponent: 1, hInv: hInv,
                                                  canvasRefOrigin: SIMD2(0, 0))
            let out = dir.appendingPathComponent("\(inMemory ? "ram" : "disk").\(bitDepth == .sixteen ? "png" : "heic")")
            _ = try compositor.compositeStreaming(
                jobs: [job], canvasW: w, canvasH: h, bitDepth: bitDepth,
                textureBudget: 1 << 20, mapBudget: 0,
                loadSource: { _ in (.cpu(CPUCompute.Image(pixels: source, width: side, height: side)), side, side) },
                loadMap: nil, report: { _ in }, to: out)
            let image = try #require(CGImageSourceCreateWithURL(out as CFURL, nil)
                .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
            #expect(image.width == w && image.height == h)
            var pixels = Data(count: w * h * 4)
            try pixels.withUnsafeMutableBytes { buffer in
                let context = try #require(CGContext(data: buffer.baseAddress, width: w, height: h,
                                                     bitsPerComponent: 8, bytesPerRow: w * 4,
                                                     space: CGColorSpaceCreateDeviceRGB(),
                                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            return pixels
        }
        let onDisk = try compose(inMemory: false)
        #expect(try onDisk == compose(inMemory: true))
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(left.allSatisfy { !$0.contains("raw") }, "scratch left behind: \(left)")
    }
}
