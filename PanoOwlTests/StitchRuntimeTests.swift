import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PanoCore

/// Runs ON the iOS simulator (the app test target) to validate the iOS OpenCV
/// slice + Metal pipeline at runtime — not just the host macOS slice that
/// PanoKitTests exercises. Same self-reconstruction idea: split a textured image
/// into two overlapping halves and stitch them back.
struct StitchRuntimeTests {

    @Test("iOS runtime: two overlapping halves reconstruct the full width")
    func runtimeReconstruct() async throws {
        let fullW = 900, fullH = 400
        let original = Self.texturedImage(fullW, fullH)
        let halfW = (fullW + 220) / 2
        let left = original.cropping(to: CGRect(x: 0, y: 0, width: halfW, height: fullH))!
        let right = original.cropping(to: CGRect(x: fullW - halfW, y: 0, width: halfW, height: fullH))!

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lURL = dir.appendingPathComponent("l.png"), rURL = dir.appendingPathComponent("r.png")
        try Self.write(left, lURL); try Self.write(right, rURL)

        let engine = PanoEngine()
        let req = StitchRequest(images: [PanoSourceImage(url: lURL), PanoSourceImage(url: rURL)],
                                options: StitchOptions(projection: .planar, geometry: .planar, bitDepth: .eight),
                                outputDirectory: dir.appendingPathComponent("out"))

        guard engine.isEngineOnline else {
            await #expect(throws: PanoError.self) { _ = try await engine.stitch(req) }
            return
        }
        let results = try await engine.stitch(req)
        let r = try #require(results.first)
        #expect(r.pixelWidth > 760 && r.pixelWidth < 1040, "width \(r.pixelWidth) ~ \(fullW)")
        #expect(r.pixelHeight > 330 && r.pixelHeight < 470)
    }

    @Test("iOS runtime: rotational views make an equirectangular equatorial band")
    func runtimeSpherical() async throws {
        // Rich, well-overlapped views so registration keeps the whole set and the
        // projection (warp-maps) Metal kernel actually runs on the device GPU.
        let eqW = 1600, eqH = 800
        let src = Self.equirect(eqW, eqH)
        let vW = 480, vH = 360
        let focal = Double(vW) / (2 * tan(30.0 * .pi / 180))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var urls: [URL] = []
        for (i, yaw) in [-40.0, -20.0, 0.0, 20.0, 40.0].enumerated() {
            let v = Self.view(src: src, eqW: eqW, eqH: eqH, yaw: yaw, vW: vW, vH: vH, focal: focal)
            let u = dir.appendingPathComponent("s\(i).png"); try Self.write(v, u); urls.append(u)
        }
        let engine = PanoEngine()
        let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                options: StitchOptions(projection: .spherical, geometry: .rotational, bitDepth: .eight),
                                outputDirectory: dir.appendingPathComponent("out"))
        guard engine.isEngineOnline else { return }
        // Gated: the elapsed bound below flakes if this runs while a kitchen memory
        // stitch is saturating the machine (and PANO_AVAIL_MB may be overridden).
        let (results, elapsed) = try await withStitchGate { () async throws -> ([PanoResult], TimeInterval) in
            let t0 = Date()
            let results = try await engine.stitch(req)
            return (results, Date().timeIntervalSince(t0))
        }
        let r = try #require(results.first)
        // PanoResult.projection reports the geometry that actually composed (.planar
        // when the projection compose fell back), so this asserts camera geometry +
        // the spherical warp really ran — it is NOT an echo of the request. This set
        // once silently fell back to planar (grid-aliased ORB matches between
        // non-overlapping frames NaN'd the bundle adjuster) and "passed" on loose
        // dimension checks alone.
        #expect(r.projection == .spherical, "projection path did not run (planar fallback?)")
        // The projection path is also the only one that tags GPano/equirect XMP.
        if let xmp = Self.readXMP(r.outputURL) {
            #expect(xmp.contains("equirectangular"), "output missing equirect GPano tag")
        }
        // Perf guard: this small stitch is ~1s. A blown-up time means a hot-loop
        // regression (e.g. copying the whole canvas buffer per row). Generous bound.
        #expect(elapsed < 20, "spherical stitch took \(elapsed)s — perf regression?")
        // Equatorial band from ~140° of yaw+FOV: wider than tall, well past one frame.
        #expect(r.pixelWidth > r.pixelHeight, "band w \(r.pixelWidth) h \(r.pixelHeight)")
        #expect(r.pixelWidth > 600, "band w \(r.pixelWidth) should span multiple frames")
    }

    /// THE device-correctness test: stitch a red-left / blue-right image and read
    /// the OUTPUT PIXELS back. Asserts the colours land on the right channels (a
    /// BGRA/RGBA swap on the device GPU — the "only the blue channel" bug — makes
    /// this fail) and that the panorama is not blank. Dimensions alone never caught
    /// this; pixels do.
    @Test("iOS runtime: stitched output has correct colour channels (not swapped/blank)")
    func runtimeColorChannelsPreserved() async throws {
        let fullW = 900, fullH = 400
        let original = Self.colorSignatureImage(fullW, fullH)   // red→blue left→right + features
        let halfW = (fullW + 240) / 2
        let left = original.cropping(to: CGRect(x: 0, y: 0, width: halfW, height: fullH))!
        let right = original.cropping(to: CGRect(x: fullW - halfW, y: 0, width: halfW, height: fullH))!

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lURL = dir.appendingPathComponent("l.png"), rURL = dir.appendingPathComponent("r.png")
        try Self.write(left, lURL); try Self.write(right, rURL)

        let engine = PanoEngine()
        let req = StitchRequest(images: [PanoSourceImage(url: lURL), PanoSourceImage(url: rURL)],
                                options: StitchOptions(projection: .planar, geometry: .planar, bitDepth: .eight),
                                outputDirectory: dir.appendingPathComponent("out"))
        guard engine.isEngineOnline else { return }
        let results = try await engine.stitch(req)
        let r = try #require(results.first)

        let stats = try #require(Self.readRGBA(of: r.outputURL))
        // Not blank: a real fraction of the canvas is opaque.
        #expect(stats.coverage > 0.5, "panorama is mostly empty (coverage \(stats.coverage))")

        // Channel correctness is checked STRUCTURALLY, not by absolute saturation:
        // the pipeline attenuates absolute colour (exposure-gain compensation +
        // smoothly-feathered low band + HEIC chroma subsampling), so a "saturated"
        // 0.85 input lands around ~0.55 with the opposite channel near ~0.49. What a
        // BGRA/RGBA swap CANNOT survive is the ordering: the red end stays red-leaning
        // and redder than the blue end; the blue end stays blue-leaning and bluer than
        // the red end. A swap inverts every one of these; a rotate trips the green guard.
        let lhs = stats.regionAverage(xFrac: 0.0...0.2)   // far-left = red end
        let rhs = stats.regionAverage(xFrac: 0.8...1.0)   // far-right = blue end
        #expect(lhs.r > lhs.b + 0.02, "left should be RED-leaning, got r=\(lhs.r) b=\(lhs.b) (channel swap?)")
        #expect(rhs.b > rhs.r + 0.02, "right should be BLUE-leaning, got r=\(rhs.r) b=\(rhs.b) (channel swap?)")
        #expect(lhs.r > rhs.r + 0.02, "left not redder than right (r \(lhs.r) vs \(rhs.r)) — channel swap?")
        #expect(rhs.b > lhs.b + 0.02, "right not bluer than left (b \(rhs.b) vs \(lhs.b)) — channel swap?")
        // Green is the untouched mid-channel (~0.23 in the gradient); a dominant green
        // would mean a BRG-style channel rotate put a primary into the green slot.
        #expect(lhs.g < 0.45 && rhs.g < 0.45, "green unexpectedly dominant — channels rotated")
    }

    /// Decoded RGBA pixels of an output file, drawn into an explicit
    /// premultipliedLast/byteOrder32Big context so the READER is channel-correct
    /// regardless of the file's internal format — any swap is in the stitch, not here.
    struct RGBAStats {
        let px: [UInt8]; let w: Int; let h: Int
        var coverage: Double {
            var opaque = 0
            var i = 3; while i < px.count { if px[i] > 8 { opaque += 1 }; i += 4 }
            return Double(opaque) / Double(w * h)
        }
        /// Average normalized (r,g,b) over opaque pixels in an x-fraction band.
        func regionAverage(xFrac: ClosedRange<Double>) -> (r: Double, g: Double, b: Double) {
            let x0 = Int(xFrac.lowerBound * Double(w)), x1 = Int(xFrac.upperBound * Double(w))
            var sr = 0.0, sg = 0.0, sb = 0.0, n = 0.0
            for y in 0..<h { for x in x0..<max(x0 + 1, x1) {
                let i = (y * w + x) * 4
                if px[i + 3] > 8 { sr += Double(px[i]); sg += Double(px[i+1]); sb += Double(px[i+2]); n += 1 }
            } }
            guard n > 0 else { return (0, 0, 0) }
            return (sr / n / 255, sg / n / 255, sb / n / 255)
        }
    }

    static func readRGBA(of url: URL) -> RGBAStats? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmap) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return RGBAStats(px: px, w: w, h: h)
    }

    /// Textured image with a strong RED→BLUE horizontal gradient (so each end carries
    /// an unambiguous channel signature) plus bright features for registration to lock.
    /// The stitch pipeline deliberately attenuates absolute saturation — spatial
    /// exposure-gain compensation equalises tone across frames, the multi-band blend's
    /// low band is smoothly feathered, and HEIC chroma is subsampled — so the channel
    /// CHECK below is structural (red end vs blue end ordering), not an absolute level.
    static func colorSignatureImage(_ w: Int, _ h: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [CGColor(red: 0.85, green: 0.12, blue: 0.12, alpha: 1),
                                       CGColor(red: 0.12, green: 0.12, blue: 0.85, alpha: 1)] as CFArray,
                              locations: [0, 1])!
        ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: w, y: 0), options: [])
        var seed: UInt64 = 0x2545F4914F6CDD1D
        func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 11) / Double(UInt64(1) << 53) }
        for _ in 0..<120 {   // sparse bright features — enough to register, not enough to wash out the gradient
            ctx.setFillColor(CGColor(gray: rnd() > 0.5 ? 0.95 : 0.05, alpha: 1))
            let x = rnd() * Double(w), y = rnd() * Double(h), s = 6 + rnd() * 16
            ctx.fillEllipse(in: CGRect(x: x, y: y, width: s, height: s))
        }
        return ctx.makeImage()!
    }

    /// Proves a LARGE (~90 MP) panorama actually composites on device — the case the
    /// out-of-core compositor must handle without an OOM/disk-writes kill. Splits a
    /// big textured image into overlapping halves and reconstructs it.
    @Test("iOS runtime: a ~90 MP panorama stitches without crashing")
    func runtimeLargeCanvas() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }
        let fullW = 12000, fullH = 7500          // ≈ 90 megapixels
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lURL = dir.appendingPathComponent("l.png"), rURL = dir.appendingPathComponent("r.png")

        // Generate + write the halves in their own scope so the big source CGImages
        // are released BEFORE stitching (a real capture has frames on disk, not a
        // 90 MP image resident in RAM) — isolates the engine's true peak memory.
        try autoreleasepool {
            let original = Self.densePattern(fullW, fullH)
            let halfW = (fullW + 2600) / 2
            let left = original.cropping(to: CGRect(x: 0, y: 0, width: halfW, height: fullH))!
            let right = original.cropping(to: CGRect(x: fullW - halfW, y: 0, width: halfW, height: fullH))!
            try Self.write(left, lURL); try Self.write(right, rURL)
        }

        let req = StitchRequest(images: [PanoSourceImage(url: lURL), PanoSourceImage(url: rURL)],
                                options: StitchOptions(projection: .planar, geometry: .planar, bitDepth: .eight),
                                outputDirectory: dir.appendingPathComponent("out"))
        // Gated: a ~90 MP stitch adds gigabytes of footprint — overlapping it with the
        // kitchen memory budgets (or their PANO_AVAIL_MB override) corrupts both tests.
        let (results, elapsed) = try await withStitchGate { () async throws -> ([PanoResult], TimeInterval) in
            let t0 = Date()
            let results = try await engine.stitch(req)
            return (results, Date().timeIntervalSince(t0))
        }
        let r = try #require(results.first)
        #expect(r.pixelWidth > 9000, "wide \(r.pixelWidth)x\(r.pixelHeight)")
        #expect(Int(r.pixelWidth) * Int(r.pixelHeight) > 50_000_000, "should be tens of MP")
        #expect(FileManager.default.fileExists(atPath: r.outputURL.path), "output written")
        // Coarse hot-loop guard only: a real regression (e.g. recopying the whole
        // canvas per row) blows this into many minutes. On the simulator a healthy
        // 90 MP stitch is ~115 s and varies with host load/thermals, so the bound is
        // generous — 120 s was right at the noise floor and flaked.
        #expect(elapsed < 240, "90 MP stitch took \(elapsed)s — perf regression?")
    }

    /// A dense pattern (gradient + fine grid + many blobs) so registration finds
    /// plenty of features even after the big image is downscaled for matching.
    static func densePattern(_ w: Int, _ h: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [CGColor(red: 0.15, green: 0.2, blue: 0.3, alpha: 1),
                                       CGColor(red: 0.4, green: 0.3, blue: 0.2, alpha: 1)] as CFArray,
                              locations: [0, 1])!
        ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: w, y: h), options: [])
        ctx.setStrokeColor(CGColor(gray: 0.85, alpha: 0.5)); ctx.setLineWidth(2)
        let step = max(40, w / 200)
        for x in stride(from: 0, to: w, by: step) { ctx.move(to: CGPoint(x: x, y: 0)); ctx.addLine(to: CGPoint(x: x, y: h)) }
        for y in stride(from: 0, to: h, by: step) { ctx.move(to: CGPoint(x: 0, y: y)); ctx.addLine(to: CGPoint(x: w, y: y)) }
        ctx.strokePath()
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 11) / Double(UInt64(1) << 53) }
        for _ in 0..<2000 {
            ctx.setFillColor(CGColor(red: rnd(), green: rnd(), blue: rnd(), alpha: 1))
            ctx.fillEllipse(in: CGRect(x: rnd() * Double(w), y: rnd() * Double(h), width: 10 + rnd() * 30, height: 10 + rnd() * 30))
        }
        return ctx.makeImage()!
    }

    static func equirect(_ w: Int, _ h: Int) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: w * h * 4)
        var seed: UInt64 = 0xD1B54A32D192ED03
        func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 11) / Double(UInt64(1) << 53) }
        // NO repeating grid: every crossing of a regular grid yields the same ORB
        // descriptor, and those aliased matches pair NON-overlapping frames — this
        // fixture once NaN'd the bundle adjuster that way, and with the CVBridge RNGs
        // now seeded (deterministic matching) an unlucky aliasing outcome would fail
        // EVERY run instead of flaking. Gradient + dense unique blobs only.
        for y in 0..<h { for x in 0..<w { let i = (y*w+x)*4
            px[i] = UInt8(min(255, 30 + x*200/w)); px[i+1] = UInt8(min(255, 30 + y*200/h)); px[i+2] = 80; px[i+3] = 255 } }
        for _ in 0..<800 { let cx = Int(rnd()*Double(w)), cy = Int(rnd()*Double(h)), rad = 4+Int(rnd()*12)
            let rr = UInt8(rnd()*255), gg = UInt8(rnd()*255), bb = UInt8(rnd()*255)
            for dy in -rad...rad { for dx in -rad...rad where dx*dx+dy*dy <= rad*rad {
                let xx = cx+dx, yy = cy+dy; if xx>=0, xx<w, yy>=0, yy<h { let i=(yy*w+xx)*4; px[i]=rr; px[i+1]=gg; px[i+2]=bb } } } }
        return px
    }

    static func view(src: [UInt8], eqW: Int, eqH: Int, yaw: Double, vW: Int, vH: Int, focal: Double) -> CGImage {
        let cx = Double(vW)/2, cy = Double(vH)/2, t = yaw * .pi/180, ct = cos(t), st = sin(t)
        var out = [UInt8](repeating: 0, count: vW*vH*4)
        for y in 0..<vH { for x in 0..<vW {
            var rx = (Double(x)-cx)/focal, ry = (Double(y)-cy)/focal, rz = 1.0
            let n = (rx*rx+ry*ry+rz*rz).squareRoot(); rx/=n; ry/=n; rz/=n
            let wx = ct*rx + st*rz, wy = ry, wz = -st*rx + ct*rz
            let lon = atan2(wx, wz), lat = asin(max(-1, min(1, wy)))
            var su = Int((lon + .pi)/(2 * .pi)*Double(eqW)); su = ((su % eqW)+eqW)%eqW
            let sv = max(0, min(eqH-1, Int((.pi/2 - lat)/( .pi)*Double(eqH))))
            let si = (sv*eqW+su)*4, oi = (y*vW+x)*4
            out[oi]=src[si]; out[oi+1]=src[si+1]; out[oi+2]=src[si+2]; out[oi+3]=255 } }
        let ctx = CGContext(data: &out, width: vW, height: vH, bitsPerComponent: 8, bytesPerRow: vW*4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    static func texturedImage(_ w: Int, _ h: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 11) / Double(UInt64(1) << 53) }
        for _ in 0..<140 {
            ctx.setFillColor(CGColor(red: rnd(), green: rnd(), blue: rnd(), alpha: 1))
            let x = rnd() * Double(w), y = rnd() * Double(h), s = 12 + rnd() * 48
            if rnd() > 0.5 { ctx.fillEllipse(in: CGRect(x: x, y: y, width: s, height: s)) }
            else { ctx.fill(CGRect(x: x, y: y, width: s, height: s)) }
        }
        return ctx.makeImage()!
    }

    static func write(_ image: CGImage, _ url: URL) throws {
        let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, image, nil)
        _ = CGImageDestinationFinalize(dst)
    }

    static func readXMP(_ url: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let md = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
              let data = CGImageMetadataCreateXMPData(md, nil) as Data? else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
