import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import PanoMetadata
@testable import PanoStitch
import PanoTypes

/// The output containers the exporter actually produces: HEIC for the 8/10-bit
/// paths, 16-bit PNG for `.sixteen`. (The gigapixel BigTIFF path deliberately
/// skips metadata injection — a rewrite there would re-realize the whole image
/// and defeat the streaming — so it isn't covered here.)
enum ExportFormat: String, CaseIterable, Sendable, CustomStringConvertible {
    case heic, png8, png16
    var description: String { rawValue }
    var utType: UTType { self == .heic ? .heic : .png }
    var ext: String { self == .heic ? "heic" : "png" }
    var bitsPerComponent: Int { self == .png16 ? 16 : 8 }
}

/// File fixtures + the read-backs the geotag/metadata tests assert on.
enum ExportFixture {

    /// Gradient + deterministic noise. Content matters: a flat fill survives a
    /// lossy re-encode almost unchanged, which would hide exactly the damage
    /// these tests exist to catch.
    static func image(width: Int, height: Int, bitsPerComponent: Int) -> CGImage {
        let space = CGColorSpaceCreateDeviceRGB()
        var seed: UInt64 = 0x1234_5678
        func next() -> UInt64 { seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return seed }
        if bitsPerComponent == 16 {
            let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 16,
                                bytesPerRow: width * 8, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                    | CGBitmapInfo.byteOrder16Little.rawValue)!
            let buf = ctx.data!.bindMemory(to: UInt16.self, capacity: width * height * 4)
            for y in 0..<height {
                for x in 0..<width {
                    let o = (y * width + x) * 4, r = next()
                    buf[o] = UInt16(truncatingIfNeeded: Int(Double(x) / Double(width) * 60000) + Int(r % 2048))
                    buf[o + 1] = UInt16(truncatingIfNeeded: Int(Double(y) / Double(height) * 60000) + Int((r >> 16) % 2048))
                    buf[o + 2] = UInt16(truncatingIfNeeded: 30000 + Int((r >> 32) % 4096))
                    buf[o + 3] = 0xFFFF
                }
            }
            return ctx.makeImage()!
        }
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let buf = ctx.data!.bindMemory(to: UInt8.self, capacity: ctx.bytesPerRow * height)
        for y in 0..<height {
            for x in 0..<width {
                let o = y * ctx.bytesPerRow + x * 4, r = next()
                buf[o] = UInt8(clamping: Int(Double(x) / Double(width) * 255) + Int(r % 24) - 12)
                buf[o + 1] = UInt8(clamping: Int(Double(y) / Double(height) * 255) + Int((r >> 16) % 24) - 12)
                buf[o + 2] = UInt8(clamping: 128 + Int((r >> 32) % 40) - 20)
                buf[o + 3] = 255
            }
        }
        return ctx.makeImage()!
    }

    /// Returns false when this host lacks the encoder (HEIC is absent on some CI
    /// boxes), so callers can skip honestly instead of failing.
    @discardableResult
    static func write(_ format: ExportFormat, width: Int = 512, height: Int = 256, to url: URL) -> Bool {
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, format.utType.identifier as CFString, 1, nil)
        else { return false }
        let img = image(width: width, height: height, bitsPerComponent: format.bitsPerComponent)
        CGImageDestinationAddImage(dst, img, nil)
        return CGImageDestinationFinalize(dst)
    }

    /// Decoded samples at 16 bits/component. Both sides of a comparison go through
    /// the identical conversion, so equal encoded pixels stay equal here and any
    /// re-compression shows up as a difference.
    static func pixels(_ url: URL) -> [UInt16]? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = img.width, h = img.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 16, bytesPerRow: w * 8,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                      | CGBitmapInfo.byteOrder16Little.rawValue) else { return nil }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let p = ctx.data!.bindMemory(to: UInt16.self, capacity: w * h * 4)
        return Array(UnsafeBufferPointer(start: p, count: w * h * 4))
    }

    /// Max per-sample difference between two files' decoded pixels, in 16-bit units.
    /// `0` is bit-identical.
    static func maxPixelDelta(_ a: URL, _ b: URL) -> Int? {
        guard let x = pixels(a), let y = pixels(b), x.count == y.count else { return nil }
        var maxDelta = 0
        for i in 0..<x.count { maxDelta = max(maxDelta, abs(Int(x[i]) - Int(y[i]))) }
        return maxDelta
    }

    static func properties(_ url: URL) -> [CFString: Any] {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return [:] }
        return props
    }

    static func gps(_ url: URL) -> [CFString: Any]? {
        properties(url)[kCGImagePropertyGPSDictionary] as? [CFString: Any]
    }

    static func xmp(_ url: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let md = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
              let data = CGImageMetadataCreateXMPData(md, nil) else { return nil }
        return String(data: data as Data, encoding: .utf8)
    }

    static func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

struct GeoTagTests {

    @Test("GPS + heading round-trip through HEIC export")
    func gpsRoundTrip() throws {
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("geo.heic")
        guard ExportFixture.write(.heic, to: url) else { return }   // no HEIC encoder here

        let mode = PanoExporter.injectGPS(PanoGeoTag(latitude: 37.3349, longitude: -122.009,
                                                     altitude: 50, headingDegrees: 217), into: url)
        #expect(mode == .lossless)

        let gps = try #require(ExportFixture.gps(url))
        #expect((gps[kCGImagePropertyGPSLatitude] as? Double).map { abs($0 - 37.3349) < 0.01 } ?? false)
        #expect((gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W")
        #expect((gps[kCGImagePropertyGPSImgDirection] as? Double).map { abs($0 - 217) < 1 } ?? false)
    }

    /// The point of the whole exercise: attaching a geotag must not cost the user a
    /// single bit of image. It used to — see `reencodingIsTheLossItLooks`.
    @Test("Geotagging leaves the pixels bit-identical", arguments: ExportFormat.allCases)
    func pixelsAreUntouched(format: ExportFormat) throws {
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = dir.appendingPathComponent("before.\(format.ext)")
        let after = dir.appendingPathComponent("after.\(format.ext)")
        guard ExportFixture.write(format, to: before) else { return }
        try FileManager.default.copyItem(at: before, to: after)

        let mode = PanoExporter.injectGPS(PanoGeoTag(latitude: 37.3349, longitude: -122.009,
                                                     altitude: 50, headingDegrees: 217), into: after)
        #expect(mode == .lossless, "\(format) should take a metadata-only path, took \(mode)")

        let delta = try #require(ExportFixture.maxPixelDelta(before, after))
        #expect(delta == 0, "\(format) geotagging changed pixels by up to \(delta)/65535")

        // …and the geotag is really there, in the form Photos/Finder read.
        let gps = try #require(ExportFixture.gps(after), "\(format) lost the geotag")
        #expect((gps[kCGImagePropertyGPSLatitude] as? Double).map { abs($0 - 37.3349) < 0.001 } ?? false)
        #expect((gps[kCGImagePropertyGPSLatitudeRef] as? String) == "N")
        #expect((gps[kCGImagePropertyGPSLongitude] as? Double).map { abs($0 - 122.009) < 0.001 } ?? false)
        #expect((gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W")
        #expect((gps[kCGImagePropertyGPSAltitude] as? Double).map { abs($0 - 50) < 0.02 } ?? false)
        #expect((gps[kCGImagePropertyGPSImgDirection] as? Double).map { abs($0 - 217) < 0.02 } ?? false)

        // Bit depth and dimensions survive the rewrite.
        let props = ExportFixture.properties(after)
        #expect(props[kCGImagePropertyPixelWidth] as? Int == 512)
        #expect(props[kCGImagePropertyPixelHeight] as? Int == 256)
        #expect(props[kCGImagePropertyDepth] as? Int == format.bitsPerComponent)
    }

    /// Southern/western hemisphere and below-sea-level, which exercise every sign
    /// branch of the hand-rolled EXIF GPS encoder (the PNG path builds the IFD itself).
    @Test("Negative coordinates and altitude round-trip", arguments: ExportFormat.allCases)
    func southWestBelowSeaLevel(format: ExportFormat) throws {
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("geo.\(format.ext)")
        guard ExportFixture.write(format, to: url) else { return }

        let mode = PanoExporter.injectGPS(PanoGeoTag(latitude: -33.8688, longitude: 151.2093,
                                                     altitude: -12.5, headingDegrees: 359.5), into: url)
        #expect(mode == .lossless)
        let gps = try #require(ExportFixture.gps(url))
        #expect((gps[kCGImagePropertyGPSLatitude] as? Double).map { abs($0 - 33.8688) < 0.001 } ?? false)
        #expect((gps[kCGImagePropertyGPSLatitudeRef] as? String) == "S")
        #expect((gps[kCGImagePropertyGPSLongitude] as? Double).map { abs($0 - 151.2093) < 0.001 } ?? false)
        #expect((gps[kCGImagePropertyGPSLongitudeRef] as? String) == "E")
        #expect((gps[kCGImagePropertyGPSAltitude] as? Double).map { abs($0 - 12.5) < 0.02 } ?? false)
        #expect(gps[kCGImagePropertyGPSAltitudeRef] as? Int == 1)          // below sea level
        #expect((gps[kCGImagePropertyGPSImgDirection] as? Double).map { abs($0 - 359.5) < 0.02 } ?? false)
    }

    /// A partial geotag (no altitude, no heading) must not fabricate fields.
    @Test("Latitude/longitude only", arguments: ExportFormat.allCases)
    func coordinatesOnly(format: ExportFormat) throws {
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("geo.\(format.ext)")
        guard ExportFixture.write(format, to: url) else { return }

        #expect(PanoExporter.injectGPS(PanoGeoTag(latitude: 51.5007, longitude: -0.1246), into: url) == .lossless)
        let gps = try #require(ExportFixture.gps(url))
        #expect((gps[kCGImagePropertyGPSLatitude] as? Double).map { abs($0 - 51.5007) < 0.001 } ?? false)
        #expect(gps[kCGImagePropertyGPSAltitude] == nil)
        #expect(gps[kCGImagePropertyGPSImgDirection] == nil)
    }

    /// An empty geotag is a no-op, not a rewrite.
    @Test("No coordinates writes nothing")
    func emptyGeoTagDoesNothing() throws {
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("plain.heic")
        guard ExportFixture.write(.heic, to: url) else { return }
        let stamp = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        #expect(PanoExporter.injectGPS(PanoGeoTag(altitude: 3), into: url) == .failed)
        #expect(ExportFixture.gps(url) == nil)
        #expect((try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) == stamp)
    }

    /// The regression this change fixes, pinned from the other side: the old
    /// technique (decode + re-encode) really does add a second generation of lossy
    /// compression to a HEIC. If this ever stops being true the lossless paths are
    /// still correct — but the comment explaining why they exist would be wrong.
    @Test("Re-encoding a HEIC to attach GPS is measurably lossy")
    func reencodingIsTheLossItLooks() throws {
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = dir.appendingPathComponent("before.heic")
        let after = dir.appendingPathComponent("after.heic")
        guard ExportFixture.write(.heic, width: 1024, height: 512, to: before) else { return }
        try FileManager.default.copyItem(at: before, to: after)

        #expect(PanoExporter.reencodeWithGPS(lat: 37.3349, lon: -122.009,
                                             geo: PanoGeoTag(latitude: 37.3349, longitude: -122.009),
                                             into: after))
        let delta = try #require(ExportFixture.maxPixelDelta(before, after))
        #expect(delta > 0, "the re-encode fallback was expected to alter pixels; got none")
        // PNG is a lossless codec, so the same fallback is pixel-exact there — the
        // cost it carries on PNG is memory, not quality.
        let pngBefore = dir.appendingPathComponent("b.png"), pngAfter = dir.appendingPathComponent("a.png")
        #expect(ExportFixture.write(.png16, to: pngBefore))
        try FileManager.default.copyItem(at: pngBefore, to: pngAfter)
        #expect(PanoExporter.reencodeWithGPS(lat: 1, lon: 2, geo: PanoGeoTag(latitude: 1, longitude: 2),
                                             into: pngAfter))
        #expect(ExportFixture.maxPixelDelta(pngBefore, pngAfter) == 0)
    }

    /// Not a gate — the bench behind the numbers quoted in `injectGPS`'s comment.
    /// Prints mean/max per-channel delta and PSNR of a geotagged file against its
    /// pre-injection self, for both techniques. `PANO_GEOTAG_BENCH=1`.
    @Test("Bench: geotag injection quality (PANO_GEOTAG_BENCH=1)")
    func benchQuality() throws {
        guard ProcessInfo.processInfo.environment["PANO_GEOTAG_BENCH"] == "1" else { return }
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let geo = PanoGeoTag(latitude: 37.3349, longitude: -122.009, altitude: 50, headingDegrees: 217)

        for format in ExportFormat.allCases {
            let pristine = dir.appendingPathComponent("p-\(format).\(format.ext)")
            guard ExportFixture.write(format, width: 2048, height: 1024, to: pristine) else { continue }
            for technique in ["lossless", "re-encode"] {
                let work = dir.appendingPathComponent("w-\(format)-\(technique).\(format.ext)")
                try? FileManager.default.removeItem(at: work)
                try FileManager.default.copyItem(at: pristine, to: work)
                if technique == "lossless" {
                    print("BENCH \(format) mode=\(PanoExporter.injectGPS(geo, into: work))")
                } else {
                    _ = PanoExporter.reencodeWithGPS(lat: 37.3349, lon: -122.009, geo: geo, into: work)
                }
                guard let a = ExportFixture.pixels(pristine), let b = ExportFixture.pixels(work) else { continue }
                var sum = 0.0, sq = 0.0, maxDelta = 0, n = 0
                for i in stride(from: 0, to: a.count, by: 4) {
                    for c in 0..<3 {
                        // Report in 8-bit units, the scale the encoders actually work in.
                        let d = abs(Int(a[i + c]) - Int(b[i + c])) / 257
                        sum += Double(d); sq += Double(d * d); maxDelta = max(maxDelta, d); n += 1
                    }
                }
                let mse = sq / Double(n)
                let psnr = mse == 0 ? "INF (bit-identical)" : String(format: "%.2f dB", 10 * log10(255 * 255 / mse))
                print("BENCH \(format) \(technique): mean|Δ|=\(String(format: "%.4f", sum / Double(n))) "
                      + "max|Δ|=\(maxDelta) psnr=\(psnr) bytes=\((try? Data(contentsOf: work).count) ?? -1)")
            }
        }
    }
}

/// Memory shape of the geotag injection.
///
/// Same reasoning as `StreamingFuseMemoryTests`: the old path's peak lived and died
/// inside one opaque ImageIO call, so only a polling sample can see it, and the
/// assertion is a DELTA (peak minus the footprint the phase started from) because
/// Swift Testing runs suites concurrently in one process. Serialized, and measured as
/// the best of several runs so another suite's allocation landing inside a sample
/// can't fail it.
@Suite("Geotag injection memory", .serialized)
struct GeoTagMemoryTests {

    private static let width = 6000, height = 3000        // 18 MP

    private func bestDelta(runs: Int, from pristine: URL, work: URL,
                           _ body: (URL) -> Void) throws -> Int {
        var best = Int.max
        for _ in 0..<runs {
            try? FileManager.default.removeItem(at: work)
            try FileManager.default.copyItem(at: pristine, to: work)
            let s = FootprintProbe.sample("geotag-inject") { body(work) }
            best = min(best, max(0, s.peak - s.start))
        }
        return best
    }

    @Test("Injection is metadata-bounded, not canvas-bounded")
    func injectionIsBounded() throws {
        let dir = try ExportFixture.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pristine = dir.appendingPathComponent("pristine.heic")
        guard ExportFixture.write(.heic, width: Self.width, height: Self.height, to: pristine) else { return }
        let work = dir.appendingPathComponent("work.heic")
        let pixels = Self.width * Self.height
        let geo = PanoGeoTag(latitude: 37.3349, longitude: -122.009, altitude: 50, headingDegrees: 217)

        let lossless = try bestDelta(runs: 3, from: pristine, work: work) {
            #expect(PanoExporter.injectGPS(geo, into: $0) == .lossless)
        }
        let reencoded = try bestDelta(runs: 2, from: pristine, work: work) {
            _ = PanoExporter.reencodeWithGPS(lat: 37.3349, lon: -122.009, geo: geo, into: $0)
        }

        // Measured on this canvas: lossless ≈0.33 B/px, re-encode ≈3.9 B/px (the old
        // path realized the whole 8-bit canvas plus ImageIO's working copy). One
        // byte per pixel sits an order of magnitude below the canvas-proportional
        // regression and well above the constant the metadata rewrite actually costs.
        let perPixel = String(format: "%.2f", Double(lossless) / Double(pixels))
        print("GEOTAG MEM \(pixels / 1_000_000)MP: lossless=\(lossless / 1_048_576)MB (\(perPixel) B/px) "
              + "re-encode=\(reencoded / 1_048_576)MB "
              + "(\(String(format: "%.2f", Double(reencoded) / Double(pixels))) B/px)")
        #expect(lossless < pixels,
                "geotag injection cost \(lossless / 1_048_576)MB on an \(pixels / 1_000_000)MP canvas (\(perPixel) B/px) — canvas-proportional")
        #expect(lossless * 2 < reencoded,
                "lossless=\(lossless / 1_048_576)MB vs re-encode=\(reencoded / 1_048_576)MB")
    }
}
