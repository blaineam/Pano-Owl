import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PanoCore

/// Runs real stitches through the app host for every compute backend, bit depth and
/// post-processing option the Stitch screen can request. The engine's own package suite
/// (`swift test`) pins the math; this bundle is where the app's coverage figure is
/// measured, and these are the option combinations the UI actually drives: the CPU-only
/// continued-processing backend, deghost, 16-bit output, HDR layer fusion, GPS tagging,
/// multi-panorama splitting. Each test asserts an observable property of the output file
/// (dimensions, container, metadata, content similarity), never just "did not throw".
///
/// Serialized inside the suite, and gated against the memory-budget suites on iOS (they
/// measure per-process footprint, which a neighbouring stitch would contaminate).
@Suite(.serialized)
struct StitchBackendVariantTests {

    // MARK: Gate

    private static func gated<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        #if os(iOS)
        return try await withStitchGate(body)
        #else
        return try await body()
        #endif
    }

    // MARK: Fixtures

    private struct Scratch {
        let dir: URL
        init() throws {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("variant-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        func remove() { try? FileManager.default.removeItem(at: dir) }
    }

    /// A feature-rich equirect (gradient + unique blobs, NO regular grid — see
    /// StitchRuntimeTests.equirect for why) rendered into overlapping rotational views.
    private static func equirect(_ w: Int, _ h: Int, seed: UInt64 = 0xD1B54A32D192ED03) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: w * h * 4)
        var s = seed
        func rnd() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(UInt64(1) << 53) }
        for y in 0..<h { for x in 0..<w { let i = (y * w + x) * 4
            px[i] = UInt8(min(255, 30 + x * 200 / w)); px[i + 1] = UInt8(min(255, 30 + y * 200 / h)); px[i + 2] = 80; px[i + 3] = 255 } }
        for _ in 0..<800 {
            let cx = Int(rnd() * Double(w)), cy = Int(rnd() * Double(h)), rad = 4 + Int(rnd() * 12)
            let rr = UInt8(rnd() * 255), gg = UInt8(rnd() * 255), bb = UInt8(rnd() * 255)
            for dy in -rad...rad { for dx in -rad...rad where dx * dx + dy * dy <= rad * rad {
                let xx = cx + dx, yy = cy + dy
                if xx >= 0, xx < w, yy >= 0, yy < h { let i = (yy * w + xx) * 4; px[i] = rr; px[i + 1] = gg; px[i + 2] = bb }
            } }
        }
        return px
    }

    private static func view(src: [UInt8], eqW: Int, eqH: Int, yaw: Double, vW: Int, vH: Int,
                             focal: Double, gain: Double = 1) -> CGImage {
        let cx = Double(vW) / 2, cy = Double(vH) / 2, t = yaw * .pi / 180, ct = cos(t), st = sin(t)
        var out = [UInt8](repeating: 0, count: vW * vH * 4)
        for y in 0..<vH { for x in 0..<vW {
            var rx = (Double(x) - cx) / focal, ry = (Double(y) - cy) / focal, rz = 1.0
            let n = (rx * rx + ry * ry + rz * rz).squareRoot(); rx /= n; ry /= n; rz /= n
            let wx = ct * rx + st * rz, wy = ry, wz = -st * rx + ct * rz
            let lon = atan2(wx, wz), lat = asin(max(-1, min(1, wy)))
            var su = Int((lon + .pi) / (2 * .pi) * Double(eqW)); su = ((su % eqW) + eqW) % eqW
            let sv = max(0, min(eqH - 1, Int((.pi / 2 - lat) / .pi * Double(eqH))))
            let si = (sv * eqW + su) * 4, oi = (y * vW + x) * 4
            out[oi] = UInt8(min(255, Double(src[si]) * gain)); out[oi + 1] = UInt8(min(255, Double(src[si + 1]) * gain))
            out[oi + 2] = UInt8(min(255, Double(src[si + 2]) * gain)); out[oi + 3] = 255
        } }
        let ctx = CGContext(data: &out, width: vW, height: vH, bitsPerComponent: 8, bytesPerRow: vW * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    private static func texturedImage(_ w: Int, _ h: Int, seed: UInt64 = 0x9E3779B97F4A7C15) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        var s = seed
        func rnd() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(UInt64(1) << 53) }
        for _ in 0..<140 {
            ctx.setFillColor(CGColor(red: rnd(), green: rnd(), blue: rnd(), alpha: 1))
            let x = rnd() * Double(w), y = rnd() * Double(h), sz = 12 + rnd() * 48
            if rnd() > 0.5 { ctx.fillEllipse(in: CGRect(x: x, y: y, width: sz, height: sz)) }
            else { ctx.fill(CGRect(x: x, y: y, width: sz, height: sz)) }
        }
        return ctx.makeImage()!
    }

    private static func writePNG(_ image: CGImage, _ url: URL) throws {
        let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, image, nil)
        #expect(CGImageDestinationFinalize(dst))
    }

    /// Two overlapping halves of one textured scene -> a planar fixture.
    private static func planarHalves(in dir: URL, seed: UInt64 = 0x9E3779B97F4A7C15,
                                     tag: String = "p") throws -> [URL] {
        let fullW = 900, fullH = 400, halfW = (fullW + 220) / 2
        let original = texturedImage(fullW, fullH, seed: seed)
        let left = original.cropping(to: CGRect(x: 0, y: 0, width: halfW, height: fullH))!
        let right = original.cropping(to: CGRect(x: fullW - halfW, y: 0, width: halfW, height: fullH))!
        let l = dir.appendingPathComponent("\(tag)-l.png"), r = dir.appendingPathComponent("\(tag)-r.png")
        try writePNG(left, l); try writePNG(right, r)
        return [l, r]
    }

    /// Five rotational views over an equirect -> a spherical fixture. `gain` dims or
    /// brightens every frame (HDR bracket layers).
    private static func sphericalViews(in dir: URL, tag: String = "s", gain: Double = 1) throws -> [URL] {
        let eqW = 1600, eqH = 800, vW = 480, vH = 360
        let src = equirect(eqW, eqH)
        let focal = Double(vW) / (2 * tan(30.0 * .pi / 180))
        var urls: [URL] = []
        for (i, yaw) in [-40.0, -20.0, 0.0, 20.0, 40.0].enumerated() {
            let img = view(src: src, eqW: eqW, eqH: eqH, yaw: yaw, vW: vW, vH: vH, focal: focal, gain: gain)
            let u = dir.appendingPathComponent("\(tag)\(i).png"); try writePNG(img, u); urls.append(u)
        }
        return urls
    }

    private static func request(_ urls: [URL], dir: URL, label: String,
                                projection: PanoProjection, geometry: CaptureGeometry,
                                bitDepth: BitDepth = .eight, compute: ComputeBackend = .metal,
                                tweak: (inout StitchOptions) -> Void = { _ in },
                                geoTag: PanoGeoTag = .init(),
                                layers: [[URL]]? = nil) -> StitchRequest {
        var o = StitchOptions(projection: projection, geometry: geometry, bitDepth: bitDepth)
        o.compute = compute
        tweak(&o)
        return StitchRequest(images: urls.map { PanoSourceImage(url: $0) }, options: o,
                             outputDirectory: dir.appendingPathComponent(label),
                             geoTag: geoTag, exposureLayers: layers)
    }

    private static func luminance(_ url: URL) -> Double? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = 64, h = 32
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0.0, n = 0.0
        for i in stride(from: 0, to: px.count, by: 4) where px[i + 3] > 8 {
            sum += (0.299 * Double(px[i]) + 0.587 * Double(px[i + 1]) + 0.114 * Double(px[i + 2])) / 255; n += 1
        }
        return n > 0 ? sum / n : nil
    }

    private static func properties(_ url: URL) -> [CFString: Any]? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
    }

    // MARK: Compute backends

    @Test("CPU backend composes the planar panorama like the GPU backend")
    func cpuPlanarMatchesMetal() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let s = try Scratch(); defer { s.remove() }
        let urls = try Self.planarHalves(in: s.dir)
        let (metal, cpu) = try await Self.gated { () async throws -> (PanoResult, PanoResult) in
            let m = try await engine.stitch(Self.request(urls, dir: s.dir, label: "m", projection: .planar, geometry: .planar, compute: .metal))
            let c = try await engine.stitch(Self.request(urls, dir: s.dir, label: "c", projection: .planar, geometry: .planar, compute: .cpu))
            return (try #require(m.first), try #require(c.first))
        }
        #expect(abs(metal.pixelWidth - cpu.pixelWidth) <= 6, "w \(metal.pixelWidth) vs \(cpu.pixelWidth)")
        #expect(abs(metal.pixelHeight - cpu.pixelHeight) <= 6)
        #expect(cpu.pixelWidth > 760 && cpu.pixelWidth < 1040)
        let lm = try #require(Self.luminance(metal.outputURL)), lc = try #require(Self.luminance(cpu.outputURL))
        #expect(lc > 0.03, "CPU output is blank")
        #expect(abs(lm - lc) < 0.03, "backends drifted apart: \(lm) vs \(lc)")
    }

    @Test("CPU backend composes the spherical band through warp maps")
    func cpuSpherical() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let s = try Scratch(); defer { s.remove() }
        let urls = try Self.sphericalViews(in: s.dir)
        let r = try await Self.gated { () async throws -> PanoResult in
            let out = try await engine.stitch(Self.request(urls, dir: s.dir, label: "c", projection: .spherical, geometry: .rotational, compute: .cpu))
            return try #require(out.first)
        }
        #expect(r.projection == .spherical, "spherical compose fell back to planar")
        #expect(r.pixelWidth > r.pixelHeight && r.pixelWidth > 600)
        #expect((Self.luminance(r.outputURL) ?? 0) > 0.03, "CPU spherical output is blank")
    }

    @Test("Deghost runs on both backends and keeps the scene")
    func deghostBothBackends() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let s = try Scratch(); defer { s.remove() }
        let urls = try Self.planarHalves(in: s.dir)
        let results = try await Self.gated { () async throws -> [PanoResult] in
            var out: [PanoResult] = []
            for compute in [ComputeBackend.metal, .cpu] {
                let req = Self.request(urls, dir: s.dir, label: "dg-\(compute.rawValue)", projection: .planar, geometry: .planar,
                                       compute: compute, tweak: { $0.deghost = true })
                out.append(try #require(try await engine.stitch(req).first))
            }
            return out
        }
        let lums = results.compactMap { Self.luminance($0.outputURL) }
        #expect(lums.count == 2 && lums.allSatisfy { $0 > 0.03 }, "a deghosted output is blank: \(lums)")
        #expect(abs(lums[0] - lums[1]) < 0.04, "deghost diverged across backends: \(lums)")
        for r in results { #expect(r.pixelWidth > 760 && r.pixelWidth < 1040) }
    }

    @Test("Deghost on the spherical path (CPU and GPU) tags equirect and keeps width")
    func deghostSpherical() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let s = try Scratch(); defer { s.remove() }
        let urls = try Self.sphericalViews(in: s.dir)
        let results = try await Self.gated { () async throws -> [PanoResult] in
            var out: [PanoResult] = []
            for compute in [ComputeBackend.metal, .cpu] {
                let req = Self.request(urls, dir: s.dir, label: "dgs-\(compute.rawValue)", projection: .spherical,
                                       geometry: .rotational, compute: compute, tweak: { $0.deghost = true })
                out.append(try #require(try await engine.stitch(req).first))
            }
            return out
        }
        for r in results {
            #expect(r.projection == .spherical)
            #expect(r.pixelWidth > 600)
            #expect((Self.luminance(r.outputURL) ?? 0) > 0.03)
        }
    }

    // MARK: Options

    @Test("Switching off exposure compensation and auto-crop still stitches both layouts")
    func compensationAndCropOff() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let s = try Scratch(); defer { s.remove() }
        let planar = try Self.planarHalves(in: s.dir)
        let spherical = try Self.sphericalViews(in: s.dir)
        let (p, sp) = try await Self.gated { () async throws -> (PanoResult, PanoResult) in
            let a = try await engine.stitch(Self.request(planar, dir: s.dir, label: "a", projection: .planar, geometry: .planar,
                                                         tweak: { $0.exposureCompensation = false; $0.autoCrop = false }))
            let b = try await engine.stitch(Self.request(spherical, dir: s.dir, label: "b", projection: .spherical, geometry: .rotational,
                                                         compute: .cpu, tweak: { $0.exposureCompensation = false; $0.autoCrop = false }))
            return (try #require(a.first), try #require(b.first))
        }
        #expect(p.pixelWidth > 760 && p.pixelHeight > 330)
        #expect(sp.pixelWidth > 600)
        // Without auto-crop the canvas keeps its empty corners: a spherical band is never smaller
        // than its cropped twin.
        let cropped = try await Self.gated { () async throws -> PanoResult in
            try #require(try await engine.stitch(Self.request(spherical, dir: s.dir, label: "c", projection: .spherical,
                                                              geometry: .rotational, compute: .cpu)).first)
        }
        #expect(sp.pixelWidth * sp.pixelHeight >= cropped.pixelWidth * cropped.pixelHeight)
    }

    @Test("16-bit output is a 16-bit file, planar and spherical")
    func sixteenBitOutput() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let s = try Scratch(); defer { s.remove() }
        let planar = try Self.planarHalves(in: s.dir)
        let spherical = try Self.sphericalViews(in: s.dir)
        let results = try await Self.gated { () async throws -> [PanoResult] in
            [try #require(try await engine.stitch(Self.request(planar, dir: s.dir, label: "p16", projection: .planar, geometry: .planar, bitDepth: .sixteen)).first),
             try #require(try await engine.stitch(Self.request(spherical, dir: s.dir, label: "s16", projection: .spherical, geometry: .rotational, bitDepth: .sixteen)).first),
             try #require(try await engine.stitch(Self.request(planar, dir: s.dir, label: "c16", projection: .planar, geometry: .planar, bitDepth: .sixteen, compute: .cpu)).first)]
        }
        for r in results {
            #expect(r.bitDepth == .sixteen)
            let depth = Self.properties(r.outputURL)?[kCGImagePropertyDepth] as? Int
            #expect(depth == 16, "\(r.outputURL.lastPathComponent) depth \(String(describing: depth))")
            #expect((Self.luminance(r.outputURL) ?? 0) > 0.03)
        }
    }

    @Test("A geo tag is written into the output as GPS metadata")
    func geoTagEmbedded() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let s = try Scratch(); defer { s.remove() }
        let urls = try Self.planarHalves(in: s.dir)
        let tag = PanoGeoTag(latitude: 37.3349, longitude: -122.0090, altitude: 12.5, headingDegrees: 271)
        let results = try await Self.gated { () async throws -> [PanoResult] in
            [try #require(try await engine.stitch(Self.request(urls, dir: s.dir, label: "g8", projection: .planar, geometry: .planar, geoTag: tag)).first),
             try #require(try await engine.stitch(Self.request(urls, dir: s.dir, label: "g16", projection: .planar, geometry: .planar, bitDepth: .sixteen, geoTag: tag)).first)]
        }
        for r in results {
            let gps = try #require(Self.properties(r.outputURL)?[kCGImagePropertyGPSDictionary] as? [CFString: Any],
                                   "\(r.outputURL.lastPathComponent) has no GPS dictionary")
            let lat = try #require(gps[kCGImagePropertyGPSLatitude] as? Double)
            let lon = try #require(gps[kCGImagePropertyGPSLongitude] as? Double)
            #expect(abs(lat - 37.3349) < 0.001 && abs(lon - 122.0090) < 0.001, "lat \(lat) lon \(lon)")
            #expect(gps[kCGImagePropertyGPSLatitudeRef] as? String == "N")
            #expect(gps[kCGImagePropertyGPSLongitudeRef] as? String == "W")
        }
    }

    @Test("A mixed set of two scenes is split into two panoramas")
    func multiplePanoramas() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let s = try Scratch(); defer { s.remove() }
        let a = try Self.planarHalves(in: s.dir, seed: 0x1111_2222_3333_4444, tag: "A")
        let b = try Self.planarHalves(in: s.dir, seed: 0xAAAA_BBBB_CCCC_DDDD, tag: "B")
        let results = try await Self.gated { () async throws -> [PanoResult] in
            try await engine.stitch(Self.request([a[0], b[0], a[1], b[1]], dir: s.dir, label: "multi",
                                                 projection: .planar, geometry: .planar,
                                                 tweak: { $0.detectMultiplePanoramas = true }))
        }
        #expect(results.count == 2, "expected two panoramas, got \(results.count)")
        #expect(Set(results.map(\.outputURL)).count == results.count, "panoramas share an output file")
        for r in results { #expect(r.pixelWidth > 760 && FileManager.default.fileExists(atPath: r.outputURL.path)) }
    }

    @Test("Exposure layers are fused into a bit-depth-preserving panorama")
    func exposureLayerFusion() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let s = try Scratch(); defer { s.remove() }
        let base = try Self.sphericalViews(in: s.dir, tag: "e0-", gain: 1.0)
        let dark = try Self.sphericalViews(in: s.dir, tag: "e1-", gain: 0.45)
        let bright = try Self.sphericalViews(in: s.dir, tag: "e2-", gain: 1.0)
        let r = try await Self.gated { () async throws -> PanoResult in
            let req = Self.request(base, dir: s.dir, label: "hdr", projection: .spherical, geometry: .rotational,
                                   bitDepth: .sixteen, tweak: { $0.hdrMerge = true }, layers: [base, dark, bright])
            return try #require(try await engine.stitch(req).first)
        }
        #expect(r.bitDepth == .sixteen)
        #expect(r.pixelWidth > 600 && r.pixelWidth > r.pixelHeight)
        #expect((Self.luminance(r.outputURL) ?? 0) > 0.03, "fused output is blank")
    }

    @Test("Fusing two brackets directly returns one image of the same size")
    func fuseExposuresDirect() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let s = try Scratch(); defer { s.remove() }
        let a = s.dir.appendingPathComponent("a.png"), b = s.dir.appendingPathComponent("b.png")
        let img = Self.texturedImage(400, 300)
        try Self.writePNG(img, a)
        let darker = Self.view(src: [UInt8](repeating: 200, count: 8 * 8 * 4), eqW: 8, eqH: 8, yaw: 0, vW: 400, vH: 300, focal: 300, gain: 0.5)
        try Self.writePNG(darker, b)
        for depth in [BitDepth.eight, .sixteen] {
            let r = try await engine.fuseExposures([PanoSourceImage(url: a), PanoSourceImage(url: b)],
                                                    outputDirectory: s.dir.appendingPathComponent("fuse-\(depth.rawValue)"), bitDepth: depth)
            #expect(r.pixelWidth == 400 && r.pixelHeight == 300)
            #expect(r.bitDepth == depth)
            #expect(FileManager.default.fileExists(atPath: r.outputURL.path))
        }
        await #expect(throws: PanoError.self) {
            _ = try await engine.fuseExposures([PanoSourceImage(url: a)], outputDirectory: s.dir)
        }
    }

    @Test("Progress is reported from first stage to completion in order")
    func progressIsMonotonic() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let s = try Scratch(); defer { s.remove() }
        let urls = try Self.planarHalves(in: s.dir)
        final class Box: @unchecked Sendable {
            private let lock = NSLock(); private var items: [Double] = []
            func add(_ v: Double) { lock.lock(); items.append(v); lock.unlock() }
            var all: [Double] { lock.lock(); defer { lock.unlock() }; return items }
        }
        let box = Box()
        _ = try await Self.gated { () async throws -> [PanoResult] in
            try await engine.stitch(Self.request(urls, dir: s.dir, label: "prog", projection: .planar, geometry: .planar),
                                    progress: { box.add($0.fraction) })
        }
        let fr = box.all
        #expect(fr.count >= 3, "expected several progress updates, got \(fr.count)")
        #expect(fr.allSatisfy { $0 >= 0 && $0 <= 1 })
        #expect(zip(fr, fr.dropFirst()).allSatisfy { $0 <= $1 + 1e-9 }, "progress went backwards: \(fr)")
        #expect((fr.last ?? 0) > 0.9)
    }

    @Test("An empty request is rejected; a single frame is a deliberate passthrough")
    func emptyAndSingleFrame() async throws {
        let engine = PanoEngine()
        let s = try Scratch(); defer { s.remove() }
        await #expect(throws: PanoError.self) {
            _ = try await engine.stitch(StitchRequest(images: [], outputDirectory: s.dir))
        }
        guard engine.isEngineOnline else { return }
        let one = s.dir.appendingPathComponent("one.png")
        try Self.writePNG(Self.texturedImage(300, 200), one)
        let r = try await Self.gated { () async throws -> PanoResult in
            try #require(try await engine.stitch(Self.request([one], dir: s.dir, label: "one", projection: .planar, geometry: .planar)).first)
        }
        #expect(r.pixelWidth == 300 && r.pixelHeight == 200, "passthrough resized the frame: \(r.pixelWidth)x\(r.pixelHeight)")
        #expect(r.sourceImageIndices == [0])
    }
}
