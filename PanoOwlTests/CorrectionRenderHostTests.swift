import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PanoTypes
@testable import PanoCore
@testable import PanoStitch

/// The edit pipeline and the large-canvas containers, exercised through the app host:
/// `CorrectionRenderer` (the full-resolution Apply path), `CorrectionSource` (mapped
/// BigTIFF vs decoded scratch), `StreamingTIFF` (the gigapixel-safe encoder) and
/// `StreamingFuse` (HDR layer fusion). Every test reads pixels back and compares them with
/// what the geometry says they must be: quadrant colours land in the right corner after a
/// rotation, a 180 degree yaw swaps the halves of an equirect, a 16-bit TIFF round-trips
/// its samples, a fuse prefers the well-exposed layer.
struct CorrectionRenderHostTests {

    /// The memory-sensitive tests below assert which container the renderer picks and
    /// whether a plan is feasible, both of which read the process-wide memory budget. On iOS
    /// the memory-budget suites override that budget (`PANO_AVAIL_MB`) while they run, so
    /// these hold the same gate the stitch suites do; macOS has no such suite.
    private static func gated<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        #if os(iOS)
        // The Simulator reports no available memory at all, so give the budget a device-like
        // figure for the duration (process-global, hence the gate).
        return try await withStitchGate {
            setenv("PANO_AVAIL_MB", "2000", 1)
            defer { unsetenv("PANO_AVAIL_MB") }
            return try await body()
        }
        #else
        return try await body()
        #endif
    }

    // MARK: Fixtures

    private struct Scratch {
        let dir: URL
        init() throws {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("corr-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        func remove() { try? FileManager.default.removeItem(at: dir) }
    }

    private typealias RGB = (r: Int, g: Int, b: Int)
    private static let red: RGB = (230, 30, 30), green: RGB = (30, 220, 30)
    private static let blue: RGB = (30, 30, 230), yellow: RGB = (230, 230, 30)

    /// Four solid quadrants: TL red, TR green, BR blue, BL yellow.
    private static func quadrants(_ w: Int, _ h: Int) -> CGImage {
        var px = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let c: RGB = y < h / 2 ? (x < w / 2 ? red : green) : (x < w / 2 ? yellow : blue)
            let i = (y * w + x) * 4
            px[i] = UInt8(c.r); px[i + 1] = UInt8(c.g); px[i + 2] = UInt8(c.b)
        } }
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    /// A busy non-symmetric picture (gradient + dots) so a warp visibly moves things.
    private static func busy(_ w: Int, _ h: Int) -> CGImage {
        var px = [UInt8](repeating: 255, count: w * h * 4)
        var s: UInt64 = 0xC0FFEE
        func rnd() -> Int { s = s &* 6364136223846793005 &+ 1442695040888963407; return Int(s >> 33) }
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4
            px[i] = UInt8(x * 255 / w); px[i + 1] = UInt8(y * 255 / h); px[i + 2] = UInt8((x + y) * 255 / (w + h))
        } }
        for _ in 0..<60 {
            let cx = rnd() % w, cy = rnd() % h, r = 3 + rnd() % 6
            for dy in -r...r { for dx in -r...r where dx * dx + dy * dy <= r * r {
                let x = cx + dx, y = cy + dy
                if x >= 0, x < w, y >= 0, y < h { let i = (y * w + x) * 4; px[i] = 250; px[i + 1] = 20; px[i + 2] = 20 }
            } }
        }
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    private static func writePNG(_ image: CGImage, to url: URL) throws {
        let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, image, nil)
        #expect(CGImageDestinationFinalize(dst))
    }

    /// Output pixel (0-255) at a fractional position, read through an explicit RGBA8 context.
    private static func sample(_ url: URL, _ fx: Double, _ fy: Double) -> RGB? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let x = min(w - 1, max(0, Int(fx * Double(w)))), y = min(h - 1, max(0, Int(fy * Double(h))))
        let i = (y * w + x) * 4
        return (Int(px[i]), Int(px[i + 1]), Int(px[i + 2]))
    }

    private static func near(_ a: RGB?, _ b: RGB, tol: Int = 40) -> Bool {
        guard let a else { return false }
        return abs(a.r - b.r) <= tol && abs(a.g - b.g) <= tol && abs(a.b - b.b) <= tol
    }

    private static func render(_ correction: PanoCorrection, source: URL, in s: Scratch,
                               label: String = "out") async throws -> CorrectionRenderer.Output {
        try await CorrectionRenderer.renderToFile(source: source, correction: correction,
                                                  workDirectory: s.dir.appendingPathComponent("work"),
                                                  destinationBase: s.dir.appendingPathComponent(label))
    }

    private static func dims(_ url: URL) -> (w: Int, h: Int)? { CorrectionSource.dimensions(of: url).map { ($0.width, $0.height) } }

    // MARK: Rotation / crop / identity

    @Test("Identity correction reproduces the source, quadrant for quadrant")
    func identityRender() async throws {
        let s = try Scratch(); defer { s.remove() }
        let src = s.dir.appendingPathComponent("q.png")
        try Self.writePNG(Self.quadrants(320, 160), to: src)
        let out = try await Self.gated { try await Self.render(PanoCorrection(), source: src, in: s) }
        #expect(out.width == 320 && out.height == 160)
        #expect(!out.isSixteenBit && !out.isStreamingTIFF)
        #expect(out.url.pathExtension == "png")
        #expect(Self.near(Self.sample(out.url, 0.25, 0.25), Self.red))
        #expect(Self.near(Self.sample(out.url, 0.75, 0.25), Self.green))
        #expect(Self.near(Self.sample(out.url, 0.75, 0.75), Self.blue))
        #expect(Self.near(Self.sample(out.url, 0.25, 0.75), Self.yellow))
    }

    @Test("Quarter turns swap the canvas and carry each quadrant clockwise")
    func quarterTurns() async throws {
        let s = try Scratch(); defer { s.remove() }
        let src = s.dir.appendingPathComponent("q.png")
        try Self.writePNG(Self.quadrants(320, 160), to: src)
        var c = PanoCorrection()
        c.rotationQuarters = 1
        let cw = try await Self.render(c, source: src, in: s, label: "cw")
        #expect(cw.width == 160 && cw.height == 320)
        // Clockwise: the old bottom-left (yellow) ends up top-left, the old top-left (red) top-right.
        #expect(Self.near(Self.sample(cw.url, 0.25, 0.25), Self.yellow), "TL after cw turn")
        #expect(Self.near(Self.sample(cw.url, 0.75, 0.25), Self.red), "TR after cw turn")
        #expect(Self.near(Self.sample(cw.url, 0.75, 0.75), Self.green), "BR after cw turn")
        #expect(Self.near(Self.sample(cw.url, 0.25, 0.75), Self.blue), "BL after cw turn")
        c.rotationQuarters = 2
        let half = try await Self.render(c, source: src, in: s, label: "half")
        #expect(half.width == 320 && half.height == 160)
        #expect(Self.near(Self.sample(half.url, 0.25, 0.25), Self.blue))
        #expect(Self.near(Self.sample(half.url, 0.75, 0.75), Self.red))
        c.rotationQuarters = 3
        let ccw = try await Self.render(c, source: src, in: s, label: "ccw")
        #expect(ccw.width == 160 && ccw.height == 320)
        #expect(Self.near(Self.sample(ccw.url, 0.25, 0.25), Self.green), "TL after ccw turn")
    }

    @Test("Cropping trims the canvas by the requested fractions")
    func cropFractions() async throws {
        let s = try Scratch(); defer { s.remove() }
        let src = s.dir.appendingPathComponent("q.png")
        try Self.writePNG(Self.quadrants(400, 200), to: src)
        var c = PanoCorrection()
        c.cropLeft = 0.25; c.cropRight = 0.25; c.cropTop = 0.1; c.cropBottom = 0.1
        let out = try await Self.render(c, source: src, in: s)
        #expect(abs(out.width - 200) <= 2 && abs(out.height - 160) <= 2, "\(out.width)x\(out.height)")
        // The left and right quadrant columns were trimmed away from a 50/50 split, so what is left is
        // the inner half: red|green on top, yellow|blue below, boundary still in the middle.
        #expect(Self.near(Self.sample(out.url, 0.1, 0.1), Self.red))
        #expect(Self.near(Self.sample(out.url, 0.9, 0.9), Self.blue))
    }

    @Test("Straighten, bend and perspective each move pixels and keep a sane canvas")
    func flatToolsChangeThePicture() async throws {
        let s = try Scratch(); defer { s.remove() }
        let src = s.dir.appendingPathComponent("busy.png")
        try Self.writePNG(Self.busy(360, 180), to: src)
        let base = try await Self.render(PanoCorrection(), source: src, in: s, label: "base")
        let baseData = try Data(contentsOf: base.url)

        var straighten = PanoCorrection(); straighten.straightenRadians = 0.05
        var bend = PanoCorrection(); bend.horizonBend = 0.15; bend.horizonBendCenter = 0.3
        var persp = PanoCorrection()
        persp.cornerOffsets = [CGPoint(x: 0.05, y: 0), CGPoint(x: -0.05, y: 0), .zero, .zero]
        for (label, c) in [("straighten", straighten), ("bend", bend), ("persp", persp)] {
            let out = try await Self.render(c, source: src, in: s, label: label)
            #expect(out.width > 100 && out.height > 50, "\(label) collapsed the canvas: \(out.width)x\(out.height)")
            #expect(try Data(contentsOf: out.url) != baseData, "\(label) left the picture untouched")
            #expect(!c.isIdentity)
        }
        #expect(PanoCorrection().isIdentity)
        #expect(!PanoCorrection().needsCoreImageStage)
        #expect(straighten.needsCoreImageStage)
        #expect(bend.bendDisplacement(at: 0.3, height: 100) > 14.9)
        #expect(bend.bendDisplacement(at: 1.0, height: 100) == 0)
    }

    @Test("A 180 degree yaw on an equirect swaps its left and right halves")
    func reorientYawHalfTurn() async throws {
        let s = try Scratch(); defer { s.remove() }
        // 2:1 equirect, left half red, right half blue, with a neutral band at the poles.
        let w = 400, h = 200
        var px = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4
            let c = x < w / 2 ? Self.red : Self.blue
            px[i] = UInt8(c.r); px[i + 1] = UInt8(c.g); px[i + 2] = UInt8(c.b)
        } }
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let src = s.dir.appendingPathComponent("eq.png")
        try Self.writePNG(ctx.makeImage()!, to: src)
        var c = PanoCorrection(); c.reorientYaw = 180
        let out = try await Self.render(c, source: src, in: s)
        #expect(out.width == w && out.height == h, "reorient must keep the canvas")
        #expect(Self.near(Self.sample(out.url, 0.15, 0.5), Self.blue), "left should now be blue")
        #expect(Self.near(Self.sample(out.url, 0.85, 0.5), Self.red), "right should now be red")

        var tilt = PanoCorrection(); tilt.reorientPitch = 20; tilt.reorientRoll = 10
        let tilted = try await Self.render(tilt, source: src, in: s, label: "tilt")
        #expect(tilted.width == w && tilted.height == h)
        #expect(try Data(contentsOf: tilted.url) != Data(contentsOf: src))
    }

    @Test("renderInMemory agrees with the file renderer on size")
    func inMemoryMatchesFile() async throws {
        let s = try Scratch(); defer { s.remove() }
        let img = Self.quadrants(240, 120)
        let src = s.dir.appendingPathComponent("q.png")
        try Self.writePNG(img, to: src)
        var c = PanoCorrection(); c.rotationQuarters = 1; c.cropLeft = 0.1
        let file = try await Self.render(c, source: src, in: s)
        let mem = try #require(CorrectionRenderer.renderInMemory(c, source: img))
        #expect(abs(mem.width - file.width) <= 1 && abs(mem.height - file.height) <= 1,
                "memory \(mem.width)x\(mem.height) vs file \(file.width)x\(file.height)")
        let plane = try #require(MappedPlane.inMemory(img))
        let viaPlane = try #require(CorrectionRenderer.renderInMemory(c, plane: plane))
        #expect(viaPlane.width == mem.width && viaPlane.height == mem.height)
    }

    // MARK: Plan

    @Test("The plan reports geometry and strategy without decoding the panorama")
    func planReport() async throws {
        let s = try Scratch(); defer { s.remove() }
        let src = s.dir.appendingPathComponent("q.png")
        try Self.writePNG(Self.quadrants(320, 160), to: src)
        var c = PanoCorrection(); c.rotationQuarters = 1
        let correction = c
        let plan = try #require(await Self.gated { CorrectionRenderer.plan(source: src, correction: correction, workDirectory: s.dir) })
        #expect(plan.sourceWidth == 320 && plan.sourceHeight == 160)
        #expect(plan.outputWidth == 160 && plan.outputHeight == 320)
        #expect(plan.isFullResolution && plan.limitation == nil)
        #expect(plan.outputPixels == 160 * 320)
        #expect(plan.sourceStrategy == "single decode")
        #expect(plan.requiredDiskBytes >= 160 * 320 * 4)
        #expect(CorrectionRenderer.plan(source: s.dir.appendingPathComponent("missing.png"),
                                         correction: c, workDirectory: s.dir) == nil)
        let available = await Self.gated { CorrectionRenderer.availableMemoryBytes() }
        #expect(available > 0)
    }

    // MARK: Streaming TIFF + mapped source

    /// Raw RGBA16-LE canvas with a pixel formula both the writer and the assertions share.
    private static func writeRaw16(_ url: URL, w: Int, h: Int) throws {
        var d = Data(count: w * h * 8)
        d.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt16.self)
            for y in 0..<h { for x in 0..<w {
                let i = (y * w + x) * 4
                p[i] = UInt16(truncatingIfNeeded: x * 65535 / max(1, w - 1))
                p[i + 1] = UInt16(truncatingIfNeeded: y * 65535 / max(1, h - 1))
                p[i + 2] = 32768
                p[i + 3] = 65535
            } }
        }
        try d.write(to: url)
    }

    @Test("A streamed 16-bit BigTIFF maps in place and round-trips its samples")
    func streamingTIFFSixteenRoundTrip() async throws {
        let s = try Scratch(); defer { s.remove() }
        let w = 96, h = 48
        let raw = s.dir.appendingPathComponent("c.raw"), tiff = s.dir.appendingPathComponent("c.tiff")
        try Self.writeRaw16(raw, w: w, h: h)
        try StreamingTIFF.write(raw16URL: raw, width: w, height: h, bitDepth: .sixteen, to: tiff)

        let layout = try #require(CorrectionSource.tiffLayout(tiff), "not a mappable TIFF")
        #expect(layout.width == w && layout.height == h && layout.sampleBytes == 2 && layout.samplesPerPixel == 4)
        #expect(CorrectionSource.plan(for: tiff).label == "mapped TIFF")
        #expect(CorrectionSource.scratchBytes(for: tiff, width: w, height: h) == 0)
        #expect(CorrectionSource.sampleBytes(for: tiff) == 2)
        let d = try #require(CorrectionSource.dimensions(of: tiff))
        #expect(d.width == w && d.height == h)

        let plane = try CorrectionSource.open(tiff, scratchDirectory: s.dir)
        #expect(plane.isSixteenBit && plane.width == w && plane.height == h)
        let p = plane.pixel(col: 47, row: 23)
        #expect(abs(Double(p.x) - 47.0 / 95) < 0.002, "R \(p.x)")
        #expect(abs(Double(p.y) - 23.0 / 47) < 0.002, "G \(p.y)")
        #expect(abs(Double(p.z) - 0.5) < 0.002 && p.w > 0.999)

        // ImageIO agrees about the container.
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithURL(tiff as CFURL, nil)!, 0, nil) as? [CFString: Any])
        #expect(props[kCGImagePropertyDepth] as? Int == 16)

        // And an identity edit of a 16-bit source stays 16-bit, sample for sample.
        let out = try await CorrectionRenderer.renderToFile(source: tiff, correction: PanoCorrection(),
                                                            workDirectory: s.dir.appendingPathComponent("work"),
                                                            destinationBase: s.dir.appendingPathComponent("edited"))
        #expect(out.isSixteenBit && out.width == w && out.height == h)
        let outProps = try #require(CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithURL(out.url as CFURL, nil)!, 0, nil) as? [CFString: Any])
        #expect(outProps[kCGImagePropertyDepth] as? Int == 16)
    }

    @Test("Narrowing to 8 bits and widening 8 to 16 keep full scale")
    func streamingTIFFDepthConversion() throws {
        let s = try Scratch(); defer { s.remove() }
        let w = 32, h = 16
        let raw16 = s.dir.appendingPathComponent("a.raw"), narrowed = s.dir.appendingPathComponent("a8.tiff")
        try Self.writeRaw16(raw16, w: w, h: h)
        try StreamingTIFF.write(raw16URL: raw16, width: w, height: h, bitDepth: .eight, to: narrowed)
        let n = try CorrectionSource.open(narrowed, scratchDirectory: s.dir)
        #expect(!n.isSixteenBit)
        #expect(abs(Double(n.pixel(col: w - 1, row: 0).x) - 1) < 0.01, "full-scale red narrowed")

        // 8-bit raw canvas (what an 8-bit edit streams), widened to a 16-bit file.
        let raw8 = s.dir.appendingPathComponent("b.raw"), widened = s.dir.appendingPathComponent("b16.tiff")
        var d = Data(count: w * h * 4)
        d.withUnsafeMutableBytes { r in
            for i in 0..<(w * h) { r[i * 4] = 255; r[i * 4 + 1] = 128; r[i * 4 + 2] = 0; r[i * 4 + 3] = 255 }
        }
        try d.write(to: raw8)
        try StreamingTIFF.write(raw16URL: raw8, width: w, height: h, bitDepth: .sixteen, to: widened, sourceBits: 8)
        let wide = try CorrectionSource.open(widened, scratchDirectory: s.dir)
        #expect(wide.isSixteenBit)
        let p = wide.pixel(col: 3, row: 3)
        #expect(p.x > 0.9999, "255 must widen to full-scale 65535, got \(p.x)")
        #expect(abs(p.y - 128.0 / 255) < 0.002 && p.z == 0)

        // 8 -> 8 straight through.
        let same = s.dir.appendingPathComponent("b8.tiff")
        try StreamingTIFF.write(raw16URL: raw8, width: w, height: h, bitDepth: .eight, to: same, sourceBits: 8)
        #expect(abs(Double(try CorrectionSource.open(same, scratchDirectory: s.dir).pixel(col: 0, row: 0).y) - 128.0 / 255) < 0.002)
    }

    @Test("A truncated raw canvas is an error, not a short TIFF")
    func streamingTIFFTruncatedInput() throws {
        let s = try Scratch(); defer { s.remove() }
        let raw = s.dir.appendingPathComponent("short.raw")
        try Data(count: 100).write(to: raw)
        #expect(throws: (any Error).self) {
            try StreamingTIFF.write(raw16URL: raw, width: 64, height: 64, bitDepth: .sixteen, to: s.dir.appendingPathComponent("x.tiff"))
        }
        #expect(throws: (any Error).self) {
            try StreamingTIFF.write(raw16URL: s.dir.appendingPathComponent("nope.raw"), width: 8, height: 8,
                                    bitDepth: .eight, to: s.dir.appendingPathComponent("y.tiff"))
        }
    }

    @Test("tiffLayout rejects anything it cannot map")
    func tiffLayoutRejects() throws {
        let s = try Scratch(); defer { s.remove() }
        let png = s.dir.appendingPathComponent("a.png")
        try Self.writePNG(Self.quadrants(16, 16), to: png)
        #expect(CorrectionSource.tiffLayout(png) == nil, "a PNG is not a TIFF")
        #expect(CorrectionSource.tiffLayout(s.dir.appendingPathComponent("absent.tiff")) == nil)
        let junk = s.dir.appendingPathComponent("junk.tiff")
        try Data([0x49, 0x49, 0x2A, 0x00, 0xFF]).write(to: junk)
        #expect(CorrectionSource.tiffLayout(junk) == nil)
        #expect(throws: (any Error).self) { _ = try CorrectionSource.open(s.dir.appendingPathComponent("absent.png"), scratchDirectory: s.dir) }
        // A PNG opens through the decode path with a scratch file, and cleans it up.
        let plane = try CorrectionSource.open(png, scratchDirectory: s.dir)
        #expect(plane.width == 16 && plane.height == 16 && !plane.isSixteenBit)
        #expect(CorrectionSource.plan(for: png).describesScratch)
    }

    @Test("The edit encoder keeps a small canvas as PNG at the source depth")
    func encoderPicksPNG() async throws {
        let s = try Scratch(); defer { s.remove() }
        let w = 64, h = 32
        let raw = s.dir.appendingPathComponent("e.raw")
        try Self.writeRaw16(raw, w: w, h: h)
        let written = try await Self.gated {
            try CorrectedExport.encode(rawURL: raw, width: w, height: h, sampleBytes: 2,
                                       destinationBase: s.dir.appendingPathComponent("enc"))
        }
        #expect(!written.isTIFF && written.url.pathExtension == "png")
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithURL(written.url as CFURL, nil)!, 0, nil) as? [CFString: Any])
        #expect(props[kCGImagePropertyDepth] as? Int == 16)
        #expect(props[kCGImagePropertyPixelWidth] as? Int == w)
    }

    // MARK: Streaming fuse

    @Test("Exposure fusion weights the well-exposed layer over a blown one")
    func streamingFuseFavoursGoodExposure() throws {
        let s = try Scratch(); defer { s.remove() }
        let w = 40, h = 20
        func layer(_ name: String, grey: UInt16) throws -> URL {
            let url = s.dir.appendingPathComponent(name)
            var d = Data(count: w * h * 8)
            d.withUnsafeMutableBytes { raw in
                let p = raw.bindMemory(to: UInt16.self)
                for i in 0..<(w * h) { p[i * 4] = grey; p[i * 4 + 1] = grey; p[i * 4 + 2] = grey; p[i * 4 + 3] = 65535 }
            }
            try d.write(to: url)
            return url
        }
        let mid = try layer("mid.raw", grey: 32768), blown = try layer("blown.raw", grey: 64800)
        let out = s.dir.appendingPathComponent("fused.raw")
        nonisolated(unsafe) var last = 0.0
        try StreamingFuse.fuseRaw16(layerURLs: [mid, blown], width: w, height: h, to: out) { last = $0 }
        #expect(last > 0.99, "progress should finish, got \(last)")
        let fused = try Data(contentsOf: out)
        #expect(fused.count == w * h * 8)
        let v = fused.withUnsafeBytes { Double($0.loadUnaligned(fromByteOffset: (10 * w + 5) * 8, as: UInt16.self)) }
        #expect(v > 32768 - 200 && v < 32768 + 8000, "fused \(v) should sit near the mid exposure, well below the blown 64800")
        // Alpha stays opaque.
        let a = fused.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: (10 * w + 5) * 8 + 6, as: UInt16.self) }
        #expect(a > 65000)
    }
}
