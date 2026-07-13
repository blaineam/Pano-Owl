import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import PanoCore

/// Regression: repetitive texture (here a 48px grid) aliases ORB matches into
/// spurious low-confidence edges between NON-overlapping frames. At the default
/// match confidence those contradictory constraints make BundleAdjusterRay's LM
/// solve singular (NaN) → OpenCV reports failure → camera geometry used to be
/// discarded wholesale and the stitch silently fell back to a wildly-stretched
/// planar mosaic (the runtimeSpherical 6499×3192-from-0.9MP incident). The
/// bridge now retries the adjustment trusting only confident (≥1.0) edges, and
/// keeps the estimator's cameras as best effort if even that can't run — so this
/// set must take the spherical projection path. (This texture is the iOS
/// runtime test's; SphericalStitchTests' 64px grid never triggered the NaN.)
struct AdjusterRetryTests {

    @Test("grid-aliased 5-view set still registers with camera geometry")
    func simTextureCamGeo() async throws {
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
        guard engine.isEngineOnline else { return }
        let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                options: StitchOptions(projection: .spherical, geometry: .rotational, bitDepth: .eight),
                                outputDirectory: dir.appendingPathComponent("out"))
        let results = try await engine.stitch(req)
        let r = try #require(results.first)
        // PanoResult.projection reports the geometry that actually composed, so
        // this fails if the stitch fell back to the planar mosaic.
        #expect(r.projection == .spherical, "projection path did not run (planar fallback?)")
        #expect(r.pixelWidth > 600, "band w \(r.pixelWidth) should span multiple frames")
        #expect(r.pixelWidth > r.pixelHeight, "band w \(r.pixelWidth) h \(r.pixelHeight)")
    }

    // Texture generators shared verbatim with StitchRuntimeTests.runtimeSpherical
    // (the iOS runtime test that first exposed the NaN) — the 48px grid spacing is
    // the load-bearing detail.
    static func equirect(_ w: Int, _ h: Int) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: w * h * 4)
        var seed: UInt64 = 0xD1B54A32D192ED03
        func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 11) / Double(UInt64(1) << 53) }
        for y in 0..<h { for x in 0..<w { let i = (y*w+x)*4
            let g = (x % 48 < 3 || y % 48 < 3) ? 60 : 0
            px[i] = UInt8(min(255, 30 + x*200/w + g)); px[i+1] = UInt8(min(255, 30 + y*200/h + g)); px[i+2] = UInt8(min(255,80+g)); px[i+3] = 255 } }
        for _ in 0..<400 { let cx = Int(rnd()*Double(w)), cy = Int(rnd()*Double(h)), rad = 4+Int(rnd()*12)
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

    static func write(_ image: CGImage, _ url: URL) throws {
        let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, image, nil)
        _ = CGImageDestinationFinalize(dst)
    }
}
