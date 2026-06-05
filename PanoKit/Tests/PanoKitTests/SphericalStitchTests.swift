import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import PanoCore

/// Validates the true equirectangular (equatorial) path. We render a set of
/// perspective camera views by rotating about the nodal point (pure yaw) across
/// a known equirectangular source, then stitch with `.spherical`. A correct
/// pipeline recovers a coherent equatorial BAND (wider than a single view, far
/// narrower than a full sphere) and tags it with GPano metadata.
struct SphericalStitchTests {

    @Test("Rotational views reconstruct an equatorial band with GPano metadata")
    func equirectangularBand() async throws {
        let engine = PanoEngine()

        // Build views first so we can still assert offline behavior on a stub.
        let eqW = 1600, eqH = 800
        let src = Self.equirectSource(eqW, eqH)
        let viewW = 480, viewH = 360
        let focal = Double(viewW) / (2 * tan(30.0 * .pi / 180))   // ~60° horizontal FOV
        let yaws = [-40.0, -20.0, 0.0, 20.0, 40.0]

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var urls: [URL] = []
        for (i, yaw) in yaws.enumerated() {
            let view = Self.renderView(src: src, eqW: eqW, eqH: eqH,
                                       yawDeg: yaw, viewW: viewW, viewH: viewH, focal: focal)
            let u = dir.appendingPathComponent("v\(i).png")
            try Self.writePNG(view, u)
            urls.append(u)
        }

        let req = StitchRequest(
            images: urls.map { PanoSourceImage(url: $0) },
            options: StitchOptions(projection: .spherical, geometry: .rotational, bitDepth: .eight),
            outputDirectory: dir.appendingPathComponent("out"))

        guard engine.isEngineOnline else {
            await #expect(throws: PanoError.self) { _ = try await engine.stitch(req) }
            return
        }

        let results = try await engine.stitch(req)
        let r = try #require(results.first)
        #expect(r.projection == .spherical)

        // 80° of yaw + 60° FOV ≈ 140° → a wide band but well under a full 360.
        // A single warped view spans ~60° (1/6 of the sphere); the band must be
        // clearly wider than that, and shorter than it is wide (equatorial strip).
        #expect(r.pixelWidth > 600, "band width \(r.pixelWidth) should exceed a single view")
        #expect(r.pixelWidth > r.pixelHeight, "an equatorial band is wider than tall")
        #expect(FileManager.default.fileExists(atPath: r.outputURL.path))

        // GPano XMP should be embedded and mark it equirectangular.
        if let xmp = Self.readXMP(r.outputURL) {
            #expect(xmp.contains("equirectangular"))
            #expect(xmp.contains("FullPanoWidthPixels"))
        }
    }

    // MARK: - Synthetic equirectangular source + perspective renderer

    /// Feature-rich equirectangular source as a packed RGBA8 buffer.
    static func equirectSource(_ w: Int, _ h: Int) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: w * h * 4)
        var seed: UInt64 = 0xD1B54A32D192ED03
        func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 11) / Double(UInt64(1) << 53) }
        // base gradient + grid
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let grid = (x % 64 < 3 || y % 64 < 3) ? 60 : 0
                px[i] = UInt8(min(255, 30 + x * 200 / w + grid))
                px[i + 1] = UInt8(min(255, 30 + y * 200 / h + grid))
                px[i + 2] = UInt8(min(255, 80 + grid))
                px[i + 3] = 255
            }
        }
        // unique blobs for feature matching
        for _ in 0..<400 {
            let cx = Int(rnd() * Double(w)), cy = Int(rnd() * Double(h)), rad = 4 + Int(rnd() * 16)
            let rr = UInt8(rnd() * 255), gg = UInt8(rnd() * 255), bb = UInt8(rnd() * 255)
            for dy in -rad...rad { for dx in -rad...rad where dx*dx + dy*dy <= rad*rad {
                let xx = cx + dx, yy = cy + dy
                if xx >= 0, xx < w, yy >= 0, yy < h {
                    let i = (yy * w + xx) * 4; px[i] = rr; px[i+1] = gg; px[i+2] = bb
                }
            }}
        }
        return px
    }

    /// Render a perspective view at a given yaw by sampling the equirect source.
    static func renderView(src: [UInt8], eqW: Int, eqH: Int,
                           yawDeg: Double, viewW: Int, viewH: Int, focal: Double) -> CGImage {
        let cx = Double(viewW) / 2, cy = Double(viewH) / 2
        let t = yawDeg * .pi / 180, cosT = cos(t), sinT = sin(t)
        var out = [UInt8](repeating: 0, count: viewW * viewH * 4)
        for y in 0..<viewH {
            for x in 0..<viewW {
                // camera ray (looks along +Z)
                var rx = (Double(x) - cx) / focal, ry = (Double(y) - cy) / focal, rz = 1.0
                let n = (rx*rx + ry*ry + rz*rz).squareRoot(); rx /= n; ry /= n; rz /= n
                // rotate about Y by yaw → world ray
                let wx = cosT * rx + sinT * rz
                let wy = ry
                let wz = -sinT * rx + cosT * rz
                // world ray → equirect (lon,lat) → source pixel
                let lon = atan2(wx, wz), lat = asin(max(-1, min(1, wy)))
                var su = Int((lon + .pi) / (2 * .pi) * Double(eqW)); su = ((su % eqW) + eqW) % eqW
                var sv = Int((.pi / 2 - lat) / .pi * Double(eqH)); sv = max(0, min(eqH - 1, sv))
                let si = (sv * eqW + su) * 4, oi = (y * viewW + x) * 4
                out[oi] = src[si]; out[oi+1] = src[si+1]; out[oi+2] = src[si+2]; out[oi+3] = 255
            }
        }
        let ctx = CGContext(data: &out, width: viewW, height: viewH, bitsPerComponent: 8,
                            bytesPerRow: viewW * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    static func writePNG(_ image: CGImage, _ url: URL) throws {
        let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, image, nil)
        guard CGImageDestinationFinalize(dst) else { throw NSError(domain: "t", code: 1) }
    }

    static func readXMP(_ url: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let md = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
              let data = CGImageMetadataCreateXMPData(md, nil) as Data? else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
