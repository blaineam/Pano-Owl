import Darwin
import Foundation
import Testing
import simd
import PanoTypes
@testable import PanoStitch

/// Hopps disk-write diagnostic (2.5.6): `StreamingTIFF.write` accounted for 4.5 GB of
/// writes. The out-of-core compose streamed the whole canvas to a `.raw16` file and then
/// wrote it all a SECOND time into the BigTIFF.
///
/// Measured with `ri_logical_writes`, the kernel's own per-process count of bytes
/// written. It is process-wide, so (like the footprint suites) this needs the package's
/// `--no-parallel` run and the shared measurement gate.
@Suite("Streaming TIFF disk writes", .serialized)
struct DiskWriteTests {

    static let w = 1600, h = 1200

    static func logicalWrites() -> Int {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        precondition(rc == 0)
        return Int(info.ri_logical_writes)
    }

    /// A gradient with a margin no source covers, so the canvas has both painted and
    /// never-written pixels, painted across several tiles.
    static func compose(to out: URL, bitDepth: BitDepth, encodeOutput: Bool,
                        xmp: Data? = nil) throws {
        let sw = w - 200, sh = h - 120
        var comp = OutOfCoreCompositor(compute: .cpu)
        comp.tileSize = 1024
        comp.inMemory = false
        var shift = matrix_identity_float3x3
        shift.columns.2 = SIMD3(-100, -60, 1)
        let job = OutOfCoreCompositor.WarpJob(footprint: (x: 100, y: 60, w: sw, h: sh),
                                              index: 0, srcW: sw, srcH: sh,
                                              feather: 32, weightExponent: 1,
                                              hInv: shift, canvasRefOrigin: SIMD2(0, 0))
        var px = [UInt8](repeating: 255, count: sw * sh * 4)
        for y in 0..<sh {
            for x in 0..<sw {
                let i = (y * sw + x) * 4
                px[i] = UInt8(x % 256); px[i + 1] = UInt8(y % 256); px[i + 2] = UInt8((x + y) % 256)
            }
        }
        _ = try comp.compositeStreaming(
            jobs: [job], canvasW: w, canvasH: h, bitDepth: bitDepth,
            textureBudget: 1 << 30, mapBudget: 0, multiBand: false, encodeOutput: encodeOutput,
            xmpPacket: xmp,
            loadSource: { _ in (.cpu(CPUCompute.Image(pixels: px, width: sw, height: sh)), sw, sh) },
            loadMap: nil, report: { _ in }, to: out)
    }

    static func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-writes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Forces the streaming-TIFF route, as a canvas too big for ImageIO takes on device.
    static func withNoEncodeHeadroom<T>(_ body: () throws -> T) rethrows -> T {
        let saved = Stitcher.availMemoryOverrideMB
        Stitcher.availMemoryOverrideMB = 1
        defer { Stitcher.availMemoryOverrideMB = saved }
        return try body()
    }

    @Test("A streamed TIFF compose writes each output pixel to disk once",
          arguments: [BitDepth.eight, .sixteen])
    func writesTheCanvasOnce(bitDepth: BitDepth) async throws {
        try await withMemoryGate {
            let dir = try Self.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            // The yardstick: ONE pass over the 8 B/px canvas with the same tile pattern.
            // Scattered tile rows are counted at ~1.4× their bytes, so file size alone
            // isn't a usable bound.
            let rawStart = Self.logicalWrites()
            try Self.compose(to: dir.appendingPathComponent("ref.heic"), bitDepth: bitDepth,
                             encodeOutput: false)
            let onePass = Self.logicalWrites() - rawStart
            try FileManager.default.removeItem(at: dir.appendingPathComponent("ref.raw16"))
            // The counter must be live, or the bound below passes vacuously.
            #expect(onePass >= Self.w * Self.h * 8 / 2, "logical-write counter didn't move: \(onePass)")

            let written = try Self.withNoEncodeHeadroom {
                let before = Self.logicalWrites()
                try Self.compose(to: dir.appendingPathComponent("pano.heic"), bitDepth: bitDepth,
                                 encodeOutput: true)
                return Self.logicalWrites() - before
            }

            let tiff = dir.appendingPathComponent("pano.tiff")
            let size = try #require(try FileManager.default.attributesOfItem(atPath: tiff.path)[.size] as? Int)
            #expect(size >= Self.w * Self.h * 4 * (bitDepth == .sixteen ? 2 : 1))
            // One pass at the OUTPUT depth (half the bytes at 8-bit), plus 25% slack. A
            // second copy of the canvas cannot fit in it.
            let onePassAtDepth = bitDepth == .sixteen ? onePass : onePass / 2
            #expect(written <= onePassAtDepth * 5 / 4 + 1_048_576,
                    "\(written / 1_048_576) MB written for a \(size / 1_048_576) MB TIFF; one pass is \(onePassAtDepth / 1_048_576) MB")
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["pano.tiff"])
        }
    }

    @Test("A cancelled TIFF compose leaves no half-written panorama behind")
    func cancelledComposeLeavesNothing() async throws {
        try await withMemoryGate {
            let dir = try Self.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try Self.withNoEncodeHeadroom {
                    try Self.compose(to: dir.appendingPathComponent("pano.heic"), bitDepth: .eight,
                                     encodeOutput: true)
                }
            }
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [])
        }
    }

    @Test("An HDR fuse bound for TIFF goes straight into it, byte-identical",
          arguments: [BitDepth.eight, .sixteen])
    func fuseWritesStraightIntoTheTIFF(bitDepth: BitDepth) async throws {
        try await withMemoryGate {
            let dir = try Self.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            try Self.compose(to: dir.appendingPathComponent("a.heic"), bitDepth: bitDepth,
                             encodeOutput: false)
            let layer = dir.appendingPathComponent("a.raw16")
            let second = dir.appendingPathComponent("b.raw16")
            try FileManager.default.copyItem(at: layer, to: second)

            let fused = dir.appendingPathComponent("ref.raw16")
            try StreamingFuse.fuseRaw16(layerURLs: [layer, second], width: Self.w, height: Self.h, to: fused)
            let reference = dir.appendingPathComponent("ref.tiff")
            try StreamingTIFF.write(raw16URL: fused, width: Self.w, height: Self.h,
                                    bitDepth: bitDepth, to: reference)
            try FileManager.default.removeItem(at: fused)

            let (written, size) = try Self.withNoEncodeHeadroom {
                let before = Self.logicalWrites()
                try OutOfCoreCompositor(compute: .cpu).fuseAndEncode(
                    layerURLs: [layer, second], width: Self.w, height: Self.h,
                    to: dir.appendingPathComponent("direct.heic"), bitDepth: bitDepth)
                let written = Self.logicalWrites() - before
                let size = try Data(contentsOf: dir.appendingPathComponent("direct.tiff")).count
                return (written, size)
            }
            // Sequential strips are counted ~1:1, so here the file size IS the bound.
            #expect(written <= size * 5 / 4 + 1_048_576,
                    "\(written / 1_048_576) MB written to produce a \(size / 1_048_576) MB file")
            #expect(try Data(contentsOf: dir.appendingPathComponent("direct.tiff"))
                    == (try Data(contentsOf: reference)))
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
                    == ["direct.tiff", "ref.tiff"])
        }
    }

    @Test("The directly composed TIFF is byte-identical to re-encoding the raw canvas",
          arguments: [BitDepth.eight, .sixteen])
    func matchesTheCopyingEncoder(bitDepth: BitDepth) async throws {
        try await withMemoryGate {
            let dir = try Self.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let xmp = Data("<x:xmpmeta>pano</x:xmpmeta>".utf8)   // odd length: pins the padding

            try Self.compose(to: dir.appendingPathComponent("ref.heic"), bitDepth: bitDepth,
                             encodeOutput: false)
            let reference = dir.appendingPathComponent("ref.tiff")
            try StreamingTIFF.write(raw16URL: dir.appendingPathComponent("ref.raw16"),
                                    width: Self.w, height: Self.h, bitDepth: bitDepth,
                                    to: reference, xmpPacket: xmp)

            try Self.withNoEncodeHeadroom {
                try Self.compose(to: dir.appendingPathComponent("direct.heic"), bitDepth: bitDepth,
                                 encodeOutput: true, xmp: xmp)
            }
            let direct = try Data(contentsOf: dir.appendingPathComponent("direct.tiff"))
            #expect(direct == (try Data(contentsOf: reference)))
        }
    }
}
