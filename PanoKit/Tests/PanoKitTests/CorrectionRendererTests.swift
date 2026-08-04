import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Darwin
@testable import PanoCore
@testable import PanoStitch

/// Progress arrives from whichever thread the band loop is on, so the test collects it
/// behind a lock rather than mutating a captured array.
final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Double] = []
    func append(_ v: Double) { lock.lock(); seen.append(v); lock.unlock() }
    var values: [Double] { lock.lock(); defer { lock.unlock() }; return seen }
}

/// The out-of-core half: that rendering an edit band by band from a mapped source
/// gives **exactly** the same bytes as rendering it in one piece, and that the peak
/// footprint is a constant rather than a fraction of the canvas.
@Suite struct CorrectionRendererTests {

    // MARK: - Fixtures

    /// Noise, deliberately: macOS compresses idle dirty pages and `phys_footprint`
    /// counts them at their *compressed* size, so a smooth synthetic gradient can make a
    /// whole canvas vanish from a memory reading. It also makes a bilinear resample
    /// discriminating — a mirrored or transposed read is obvious rather than plausible.
    static func noise(_ w: Int, _ h: Int, sampleBytes: Int, seed: UInt64 = 0x9E3779B97F4A7C15) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: w * h * 4 * sampleBytes)
        var rng = seed
        for i in 0..<(w * h) {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17
            for c in 0..<4 {
                let v: UInt64 = c == 3 ? .max : rng >> (UInt64(c) * 11)
                if sampleBytes == 2 {
                    let o = (i * 4 + c) * 2
                    out[o] = UInt8(truncatingIfNeeded: v)
                    out[o + 1] = UInt8(truncatingIfNeeded: v >> 8)
                } else {
                    out[i * 4 + c] = UInt8(truncatingIfNeeded: v)
                }
            }
        }
        return out
    }

    /// A panorama on disk in the container the engine actually produces for large
    /// canvases: an uncompressed strip BigTIFF written by `StreamingTIFF`.
    ///
    /// The raw canvas is generated **band by band**, and that is not tidiness. A fixture
    /// that allocates a canvas-sized `[UInt8]` and drops it leaves those pages in
    /// malloc's cache for the code under test to reuse, so a later measurement's delta
    /// under-reads by exactly the amount under test — which is how
    /// `CorrectionMemoryTests`' control first "passed" at 0.02 B/px while allocating a
    /// whole 40 MB canvas. Streaming the fixture keeps the allocator quiet.
    static func writeTIFF(_ dir: URL, w: Int, h: Int, sampleBytes: Int) throws -> URL {
        let raw = dir.appendingPathComponent("fixture.raw")
        let rowBytes = w * 4 * sampleBytes
        let bandRows = max(1, min(h, 1_048_576 / max(rowBytes, 1)))
        FileManager.default.createFile(atPath: raw.path, contents: nil)
        let fh = try FileHandle(forWritingTo: raw)
        var rng: UInt64 = 0x9E3779B97F4A7C15
        var band = [UInt8](repeating: 0, count: bandRows * rowBytes)
        var y = 0
        while y < h {
            let rows = min(bandRows, h - y)
            for i in 0..<(rows * w) {
                rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17
                for c in 0..<4 {
                    let v: UInt64 = c == 3 ? .max : rng >> (UInt64(c) * 11)
                    if sampleBytes == 2 {
                        let o = (i * 4 + c) * 2
                        band[o] = UInt8(truncatingIfNeeded: v)
                        band[o + 1] = UInt8(truncatingIfNeeded: v >> 8)
                    } else {
                        band[i * 4 + c] = UInt8(truncatingIfNeeded: v)
                    }
                }
            }
            try band.withUnsafeBytes {
                try fh.write(contentsOf: UnsafeRawBufferPointer(start: $0.baseAddress!, count: rows * rowBytes))
            }
            y += rows
        }
        try fh.close()
        let tiff = dir.appendingPathComponent("fixture.tiff")
        try StreamingTIFF.write(raw16URL: raw, width: w, height: h,
                                bitDepth: sampleBytes == 2 ? .sixteen : .eight,
                                to: tiff, sourceBits: sampleBytes * 8)
        try? FileManager.default.removeItem(at: raw)
        return tiff
    }

    static func tempDir() throws -> URL {
        let d = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ooc-edit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// A correction that exercises every stage at once — the composition is where the
    /// bugs live, not the stages.
    static var everyStage: PanoCorrection {
        var c = PanoCorrection()
        c.rotationQuarters = 2
        c.reorientYaw = 23; c.reorientPitch = -7; c.reorientRoll = 4
        c.horizonBend = 0.08; c.horizonBendCenter = 0.4
        c.straightenRadians = 0.09
        c.cornerOffsets = [CGPoint(x: 0.03, y: -0.02), CGPoint(x: -0.02, y: 0.01),
                           CGPoint(x: 0.01, y: 0.02), CGPoint(x: -0.03, y: -0.01)]
        c.cropLeft = 0.05; c.cropRight = 0.07; c.cropTop = 0.04; c.cropBottom = 0.06
        return c
    }

    // MARK: - The source strategies

    @Test("The engine's own BigTIFF maps in place; a PNG does not")
    func tiffMapsInPlace() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        for sampleBytes in [1, 2] {
            let tiff = try Self.writeTIFF(dir, w: 64, h: 40, sampleBytes: sampleBytes)
            // StreamingTIFF's own output must be mappable: it is the container every
            // large canvas is written to, and going through ImageIO instead costs 12 B/px.
            let layout = try #require(CorrectionSource.tiffLayout(tiff))
            #expect(layout.width == 64 && layout.height == 40)
            #expect(layout.sampleBytes == sampleBytes)
            #expect(layout.samplesPerPixel == 4)
            #expect(CorrectionSource.plan(for: tiff).bytesPerPixel == 0)
            try? FileManager.default.removeItem(at: tiff)
        }

        // A PNG has no mappable layout and must be planned as a decode.
        let png = dir.appendingPathComponent("x.png")
        let bytes = Self.noise(64, 40, sampleBytes: 1)
        let cg = CGImage(width: 64, height: 40, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 64 * 4,
                         space: CGColorSpaceCreateDeviceRGB(),
                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                                                  | CGBitmapInfo.byteOrder32Big.rawValue),
                         provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
                         shouldInterpolate: false, intent: .defaultIntent)!
        let dst = CGImageDestinationCreateWithURL(png as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, cg, nil)
        #expect(CGImageDestinationFinalize(dst))
        #expect(CorrectionSource.tiffLayout(png) == nil)
        #expect(CorrectionSource.plan(for: png).bytesPerPixel > 0)
    }

    @Test("A mapped TIFF plane holds the same pixels the file was built from")
    func mappedPlaneReadsBackCorrectly() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = 40, h = 24
        let src = Self.noise(w, h, sampleBytes: 1)
        let raw = dir.appendingPathComponent("f.raw")
        try Data(src).write(to: raw)
        let tiff = dir.appendingPathComponent("f.tiff")
        try StreamingTIFF.write(raw16URL: raw, width: w, height: h, bitDepth: .eight,
                                to: tiff, sourceBits: 8)

        let plane = try CorrectionSource.open(tiff, scratchDirectory: dir)
        #expect(plane.width == w && plane.height == h)
        for (c, r) in [(0, 0), (1, 0), (0, 1), (39, 23), (17, 11)] {
            let px = plane.pixel(col: c, row: r)
            let o = (r * w + c) * 4
            #expect(abs(px.x - Float(src[o]) / 255) < 1e-6, "R at (\(c),\(r))")
            #expect(abs(px.y - Float(src[o + 1]) / 255) < 1e-6, "G at (\(c),\(r))")
            #expect(abs(px.z - Float(src[o + 2]) / 255) < 1e-6, "B at (\(c),\(r))")
        }
    }

    // MARK: - Tiling is exact

    @Test("Band size cannot change a single output byte", arguments: [1, 2])
    func bandSizeIsIrrelevant(sampleBytes: Int) throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = 200, h = 120
        let tiff = try Self.writeTIFF(dir, w: w, h: h, sampleBytes: sampleBytes)
        let plane = try CorrectionSource.open(tiff, scratchDirectory: dir)
        let geo = CorrectionGeometry(Self.everyStage, sourceWidth: plane.width, sourceHeight: plane.height)
        #expect(geo.outputWidth > 100 && geo.outputHeight > 60)

        // One band = the whole canvas; then a realistic band; then the pathological
        // single row. All three must be byte-for-byte identical, which is precisely the
        // claim "peak is O(band), and band is free to shrink".
        var outputs: [Data] = []
        for rows in [geo.outputHeight, 17, 1] {
            let url = dir.appendingPathComponent("out-\(rows).raw")
            try CorrectionRenderer.renderRaw(plane: plane, geometry: geo, sampleBytes: sampleBytes,
                                             to: url, rowsPerBand: rows)
            outputs.append(try Data(contentsOf: url))
        }
        #expect(outputs[0].count == geo.outputWidth * geo.outputHeight * 4 * sampleBytes)
        #expect(outputs[0] == outputs[1], "a \(sampleBytes * 8)-bit edit changed when banded at 17 rows")
        #expect(outputs[0] == outputs[2], "a \(sampleBytes * 8)-bit edit changed when banded at 1 row")
        // Guard against the trivial pass where everything came out transparent.
        let nonZero = outputs[0].reduce(0) { $0 + ($1 != 0 ? 1 : 0) }
        #expect(nonZero > outputs[0].count / 4, "the render produced almost nothing — nothing was proven")
    }

    @Test("The out-of-core render matches the whole-canvas render pixel for pixel")
    func outOfCoreMatchesInMemory() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = 160, h = 96
        let tiff = try Self.writeTIFF(dir, w: w, h: h, sampleBytes: 1)
        let plane = try CorrectionSource.open(tiff, scratchDirectory: dir)
        let correction = Self.everyStage
        let geo = CorrectionGeometry(correction, sourceWidth: w, sourceHeight: h)

        let bandURL = dir.appendingPathComponent("band.raw")
        try CorrectionRenderer.renderRaw(plane: plane, geometry: geo, sampleBytes: 1,
                                         to: bandURL, rowsPerBand: 7)
        let banded = try Data(contentsOf: bandURL)

        // `renderInMemory` is the same map over a resident plane in one shot — the path
        // the live preview uses, so this also pins preview/apply agreement.
        let whole = try #require(CorrectionRenderer.renderInMemory(correction, plane: plane))
        #expect(whole.width == geo.outputWidth && whole.height == geo.outputHeight)
        let wholePlane = try #require(MappedPlane.inMemory(whole))

        var mismatches = 0
        for r in 0..<geo.outputHeight {
            for c in 0..<geo.outputWidth {
                let o = (r * geo.outputWidth + c) * 4
                let got = wholePlane.pixel(col: c, row: r)
                for k in 0..<4 where UInt8(max(0, min(255, (got[k] * 255).rounded()))) != banded[o + k] {
                    mismatches += 1
                }
            }
        }
        // Bit-identical: both paths run the identical arithmetic, only the loop bounds
        // differ. (`MappedPlane.inMemory` round-trips premultiplied RGBA8 exactly, so the
        // comparison is not laundering anything through a second conversion.)
        #expect(mismatches == 0, "\(mismatches) samples differ between the tiled and whole-canvas renders")
    }

    // MARK: - End to end, to a real file

    @Test("A full-resolution edit round-trips through a file at the source's bit depth",
          arguments: [1, 2])
    func renderToFileRoundTrips(sampleBytes: Int) async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = 128, h = 80
        let tiff = try Self.writeTIFF(dir, w: w, h: h, sampleBytes: sampleBytes)
        var correction = PanoCorrection()
        correction.reorientYaw = 31
        correction.cropLeft = 0.125; correction.cropRight = 0.125

        let seen = ProgressLog()
        let out = try await CorrectionRenderer.renderToFile(
            source: tiff, correction: correction, workDirectory: dir,
            destinationBase: dir.appendingPathComponent("edited"),
            progress: { f in seen.append(f) })

        let geo = CorrectionGeometry(correction, sourceWidth: w, sourceHeight: h)
        #expect(out.width == geo.outputWidth && out.height == geo.outputHeight)
        #expect(out.isSixteenBit == (sampleBytes == 2),
                "a 16-bit panorama must not be quietly narrowed to 8 bits by editing it")
        #expect(FileManager.default.fileExists(atPath: out.url.path))
        #expect(seen.values.count > 1, "progress must be reported as the render proceeds, not only at the end")
        #expect(seen.values.last == 1)
        #expect(seen.values == seen.values.sorted(), "progress must not go backwards")

        // Decode the written file and compare against the in-memory render of the same
        // source. 8-bit tolerance: the file went out at the source depth and comes back
        // through ImageIO, and `renderInMemory` is 8-bit by construction.
        let plane = try CorrectionSource.open(tiff, scratchDirectory: dir)
        let want = try #require(CorrectionRenderer.renderInMemory(correction, plane: plane))
        let wantPlane = try #require(MappedPlane.inMemory(want))
        let src = try #require(CGImageSourceCreateWithURL(out.url as CFURL, nil))
        let got = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        #expect(got.width == geo.outputWidth && got.height == geo.outputHeight)
        let gotPlane = try #require(MappedPlane.inMemory(got))

        var worst: Float = 0
        for r in stride(from: 0, to: geo.outputHeight, by: 3) {
            for c in stride(from: 0, to: geo.outputWidth, by: 3) {
                let a = wantPlane.pixel(col: c, row: r), b = gotPlane.pixel(col: c, row: r)
                for k in 0..<3 { worst = max(worst, abs(a[k] - b[k])) }
            }
        }
        // 2/255: one level for the 16→8 narrowing on the 16-bit case, one for the
        // premultiply round-trip through the PNG decoder.
        #expect(worst <= 2.5 / 255, "the written file differs from the render by \(worst * 255) levels")
    }

    @Test("A canvas too large for ImageIO is written as a streaming BigTIFF, not shrunk")
    func hugeCanvasRoutesToTIFF() async throws {
        // The budget is process-wide, so this takes the same gate the memory suites do —
        // otherwise a neighbouring test reads this test's 1 MB budget as the real one.
        try await withMemoryGate {
            let dir = try Self.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let w = 600, h = 400
            let tiff = try Self.writeTIFF(dir, w: w, h: h, sampleBytes: 1)

            // Pin the budget so the routing decision is deterministic instead of depending
            // on whatever this machine happens to have free. 1 MB of headroom makes even
            // this small canvas unencodable, which is the 232 MP situation in miniature.
            let saved = Stitcher.availMemoryOverrideMB
            defer { Stitcher.availMemoryOverrideMB = saved }
            Stitcher.availMemoryOverrideMB = 1

            let out = try await CorrectionRenderer.renderToFile(
                source: tiff, correction: PanoCorrection(), workDirectory: dir,
                destinationBase: dir.appendingPathComponent("big"))
            #expect(out.isStreamingTIFF, "an unencodable canvas must stream to BigTIFF")
            #expect(out.url.pathExtension == "tiff")
            #expect(out.width == w && out.height == h,
                    "routing to TIFF must keep every pixel — the whole point is not shrinking")
            // And it must be readable back, including by our own mapper — so a TIFF edit
            // can itself be edited again without ever touching ImageIO.
            #expect(CorrectionSource.tiffLayout(out.url)?.width == w)
        }
    }

    @Test("A 16-bit source that has to be decoded keeps its depth through the edit")
    func decodedSourceKeepsItsBitDepth() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = 96, h = 64

        // A 16-bit PNG: not mappable, so it takes the decode-to-scratch path — the one
        // place a deep panorama could quietly be narrowed to 8 bits on its way through
        // the editor. It must not be.
        var px = [UInt16](repeating: 0, count: w * h * 4)
        var rng: UInt64 = 0x2545F4914F6CDD1D
        for i in 0..<(w * h) {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17
            px[i * 4] = UInt16(truncatingIfNeeded: rng)
            px[i * 4 + 1] = UInt16(truncatingIfNeeded: rng >> 16)
            px[i * 4 + 2] = UInt16(truncatingIfNeeded: rng >> 32)
            px[i * 4 + 3] = 65535
        }
        let data = px.withUnsafeBufferPointer { Data(buffer: $0) } as CFData
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        let cg = CGImage(width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: w * 8,
                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: info),
                         provider: CGDataProvider(data: data)!, decode: nil,
                         shouldInterpolate: false, intent: .defaultIntent)!
        let png = dir.appendingPathComponent("deep.png")
        let dst = CGImageDestinationCreateWithURL(png as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, cg, nil)
        #expect(CGImageDestinationFinalize(dst))

        #expect(CorrectionSource.tiffLayout(png) == nil, "a PNG cannot be mapped in place")
        #expect(CorrectionSource.sampleBytes(for: png) == 2)
        let plane = try CorrectionSource.open(png, scratchDirectory: dir)
        #expect(plane.isSixteenBit, "the decode scratch narrowed a 16-bit panorama to 8 bits")

        var c = PanoCorrection(); c.reorientYaw = 15
        let out = try await CorrectionRenderer.renderToFile(
            source: png, correction: c, workDirectory: dir,
            destinationBase: dir.appendingPathComponent("deep-edited"))
        #expect(out.isSixteenBit)
        let readBack = try #require(CGImageSourceCreateWithURL(out.url as CFURL, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(readBack, 0, nil) as? [CFString: Any])
        #expect((props[kCGImagePropertyDepth] as? Int) == 16,
                "the written edit is \(props[kCGImagePropertyDepth] ?? "?")-bit, not 16")
    }

    @Test("Planning reports the strategy, the disk cost, and whether full resolution fits")
    func planningIsHonest() async throws {
        try await withMemoryGate {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tiff = try Self.writeTIFF(dir, w: 200, h: 120, sampleBytes: 1)
        var c = PanoCorrection(); c.cropLeft = 0.25
        let saved = Stitcher.availMemoryOverrideMB
        defer { Stitcher.availMemoryOverrideMB = saved }
        Stitcher.availMemoryOverrideMB = 2838      // an iPhone 17 Pro Max's real headroom

        let plan = try #require(CorrectionRenderer.plan(source: tiff, correction: c, workDirectory: dir))
        #expect(plan.sourceWidth == 200 && plan.sourceHeight == 120)
        #expect(plan.outputWidth == 150 && plan.outputHeight == 120)
        #expect(plan.sourceStrategy == "mapped TIFF")
        // A mapped source costs no transient beyond the bands, so a full-resolution edit
        // of ANY size fits — that is the property that retires the silent downscale.
        #expect(plan.estimatedPeakBytes < 64 * 1_048_576)
        #expect(plan.isFullResolution)
        #expect(plan.requiredDiskBytes == 150 * 120 * 4)
        }
    }
}
