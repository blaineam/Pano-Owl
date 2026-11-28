import Darwin
import Foundation
import Testing
import simd
import PanoTypes
@testable import PanoCore
@testable import PanoStitch

/// Disk writes outside the tile loop: the HDR fuse and the edit export write a TIFF
/// straight into place (full rows, in order), and neither a cancelled stitch nor a
/// cancelled edit leaves a half-written panorama behind. What the compose itself costs
/// is pinned by `ScratchDiskWriteTests`.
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
            let layerRowBytes = OutOfCoreCompositor.scratchRowBytes(width: Self.w)
            let second = dir.appendingPathComponent("b.raw16")
            try FileManager.default.copyItem(at: layer, to: second)

            let fused = dir.appendingPathComponent("ref.raw16")
            try StreamingFuse.fuseRaw16(layerURLs: [layer, second], width: Self.w, height: Self.h,
                                        layerRowBytes: layerRowBytes, to: fused)
            let reference = dir.appendingPathComponent("ref.tiff")
            try StreamingTIFF.write(raw16URL: fused, width: Self.w, height: Self.h,
                                    bitDepth: bitDepth, to: reference)
            try FileManager.default.removeItem(at: fused)

            let (written, size) = try Self.withNoEncodeHeadroom {
                let before = Self.logicalWrites()
                try OutOfCoreCompositor(compute: .cpu).fuseAndEncode(
                    layerURLs: [layer, second], width: Self.w, height: Self.h,
                    layerRowBytes: layerRowBytes, to: dir.appendingPathComponent("direct.heic"), bitDepth: bitDepth)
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

    // MARK: - The edit export (`CorrectionRenderer.renderToFile`)

    /// A mapped-TIFF source in `dir/src` and an empty `dir/work`, so everything the
    /// export creates (or leaves behind) is visible on its own.
    static func editFixture(_ dir: URL, sampleBytes: Int) throws -> (source: URL, work: URL) {
        let src = dir.appendingPathComponent("src", isDirectory: true)
        let work = dir.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        return (try CorrectionRendererTests.writeTIFF(src, w: w, h: h, sampleBytes: sampleBytes), work)
    }

    @Test("An edit exported as TIFF writes each output pixel to disk once",
          arguments: [1, 2])
    func editExportWritesOnce(sampleBytes: Int) async throws {
        try await withMemoryGate {
            let dir = try Self.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let (source, work) = try Self.editFixture(dir, sampleBytes: sampleBytes)

            let saved = Stitcher.availMemoryOverrideMB
            Stitcher.availMemoryOverrideMB = 1
            defer { Stitcher.availMemoryOverrideMB = saved }
            let before = Self.logicalWrites()
            let out = try await CorrectionRenderer.renderToFile(
                source: source, correction: PanoCorrection(), workDirectory: work,
                destinationBase: work.appendingPathComponent("corrected-a"))
            let written = Self.logicalWrites() - before

            let size = try Data(contentsOf: out.url).count
            #expect(out.isStreamingTIFF)
            #expect(size >= Self.w * Self.h * 4 * sampleBytes)
            #expect(written >= size / 2, "logical-write counter didn't move: \(written)")
            // Bands go out sequentially, which is counted ~1:1: the file size is the bound.
            #expect(written <= size * 5 / 4 + 1_048_576,
                    "\(written / 1_048_576) MB written to produce a \(size / 1_048_576) MB file")
            #expect(try FileManager.default.contentsOfDirectory(atPath: work.path) == ["corrected-a.tiff"])
        }
    }

    @Test("The directly rendered edit TIFF is byte-identical to re-encoding a raw render",
          arguments: [1, 2])
    func editExportMatchesTheCopyingEncoder(sampleBytes: Int) async throws {
        try await withMemoryGate {
            let dir = try Self.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let (source, work) = try Self.editFixture(dir, sampleBytes: sampleBytes)
            let correction = CorrectionRendererTests.everyStage

            let plane = try CorrectionSource.open(source, scratchDirectory: work)
            let geo = CorrectionGeometry(correction, sourceWidth: plane.width, sourceHeight: plane.height)
            let raw = dir.appendingPathComponent("ref.raw")
            try CorrectionRenderer.renderRaw(plane: plane, geometry: geo, sampleBytes: sampleBytes, to: raw)
            let reference = dir.appendingPathComponent("ref.tiff")
            try StreamingTIFF.write(raw16URL: raw, width: geo.outputWidth, height: geo.outputHeight,
                                    bitDepth: sampleBytes == 2 ? .sixteen : .eight,
                                    to: reference, sourceBits: sampleBytes * 8)

            let saved = Stitcher.availMemoryOverrideMB
            Stitcher.availMemoryOverrideMB = 1
            defer { Stitcher.availMemoryOverrideMB = saved }
            let out = try await CorrectionRenderer.renderToFile(
                source: source, correction: correction, workDirectory: work,
                destinationBase: work.appendingPathComponent("corrected-b"))
            #expect(try Data(contentsOf: out.url) == (try Data(contentsOf: reference)))
        }
    }

    @Test("An edit export cancelled mid-render leaves no files behind")
    func cancelledEditExportLeavesNothing() async throws {
        try await withMemoryGate {
            let dir = try Self.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            // 16-bit, so the render spans several 4 MB bands and can be stopped between them.
            let (source, work) = try Self.editFixture(dir, sampleBytes: 2)

            let saved = Stitcher.availMemoryOverrideMB
            Stitcher.availMemoryOverrideMB = 1
            defer { Stitcher.availMemoryOverrideMB = saved }
            let seen = ProgressLog()
            let task = Task {
                _ = try await CorrectionRenderer.renderToFile(
                    source: source, correction: PanoCorrection(), workDirectory: work,
                    destinationBase: work.appendingPathComponent("corrected-c"),
                    progress: { f in
                        seen.append(f)
                        withUnsafeCurrentTask { $0?.cancel() }   // after the first band
                    })
            }
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(seen.values.count == 1, "cancelled too late to prove anything: \(seen.values)")
            #expect(try FileManager.default.contentsOfDirectory(atPath: work.path) == [])
        }
    }

    @Test("An unfinished edit TIFF left by a killed app is swept; finished edits are kept")
    func staleUnfinishedEditIsSwept() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = Date().addingTimeInterval(-7200)
        for name in ["corrected-dead.tiff.partial", "corrected-live.tiff.partial", "corrected-done.tiff"] {
            let url = dir.appendingPathComponent(name)
            try Data([0]).write(to: url)
            if name != "corrected-live.tiff.partial" {
                try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
            }
        }
        CorrectionRenderer.sweepStaleScratch(in: dir)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
                == ["corrected-done.tiff", "corrected-live.tiff.partial"])
    }
}
