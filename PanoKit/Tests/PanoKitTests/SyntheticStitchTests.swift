import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import PanoCore
import PanoStitch

/// End-to-end pipeline validation without a camera: synthesize a feature-rich
/// image, cut two horizontally-overlapping halves, stitch them, and assert the
/// reconstruction recovers ~the original width. This proves ingest → Vision
/// registration (incl. its coordinate convention) → canvas geometry → Metal
/// warp/blend → export all agree.
struct SyntheticStitchTests {

    @Test("Two overlapping halves reconstruct the full width")
    func reconstructFromHalves() async throws {
        let fullW = 900, fullH = 400
        let original = Self.makeTexturedImage(width: fullW, height: fullH)

        // Left covers x∈[0,560], right covers x∈[340,900] → 220px overlap.
        let overlap = 220
        let halfW = (fullW + overlap) / 2  // 560
        let left = Self.crop(original, CGRect(x: 0, y: 0, width: halfW, height: fullH))
        let right = Self.crop(original, CGRect(x: fullW - halfW, y: 0, width: halfW, height: fullH))

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("panotest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let leftURL = dir.appendingPathComponent("left.png")
        let rightURL = dir.appendingPathComponent("right.png")
        try Self.writePNG(left, to: leftURL)
        try Self.writePNG(right, to: rightURL)

        let engine = PanoEngine()
        let request = StitchRequest(
            images: [PanoSourceImage(url: leftURL), PanoSourceImage(url: rightURL)],
            options: StitchOptions(projection: .planar, geometry: .planar, bitDepth: .eight),
            outputDirectory: dir.appendingPathComponent("out"))

        // The full stitch needs the OpenCV registration backend. When it isn't
        // linked (stub build), assert the honest offline behavior instead.
        guard engine.isEngineOnline else {
            await #expect(throws: PanoError.self) { _ = try await engine.stitch(request) }
            return
        }

        let results = try await engine.stitch(request)
        let r = try #require(results.first)

        // The union of the two halves is the original width; allow for feather,
        // sub-pixel warp, and rounding.
        #expect(r.pixelWidth > 760 && r.pixelWidth < 1040,
                "reconstructed width \(r.pixelWidth) should be ~\(fullW)")
        #expect(r.pixelHeight > 330 && r.pixelHeight < 470,
                "reconstructed height \(r.pixelHeight) should be ~\(fullH)")
        #expect(FileManager.default.fileExists(atPath: r.outputURL.path))

        // CONTENT, not just size. The dimension bounds above passed for years while
        // the planar path composed the two halves on the WRONG SIDES of each other
        // (measured NCC 0.08) — a 680 px misplacement lands on the same canvas width
        // as a correct placement. Only pixels can tell those apart, so assert the
        // mosaic actually reconstructs the image it was cut from.
        let m = try AffineMosaicTests.reconstructionNCC(r, source: original)
        #expect(m.ncc >= AffineMosaicTests.nccFloor,
                "reconstruction NCC \(m.ncc) at offset (\(m.dx),\(m.dy)) — the halves are misplaced")
    }

    @Test("Out-of-core: tiny tiles compose the same panorama as one big tile")
    func tiledEquivalence() async throws {
        guard Stitcher.isOnline else { return }   // needs OpenCV registration linked

        let fullW = 900, fullH = 400
        let original = Self.makeTexturedImage(width: fullW, height: fullH)
        let halfW = (fullW + 220) / 2
        let left = Self.crop(original, CGRect(x: 0, y: 0, width: halfW, height: fullH))
        let right = Self.crop(original, CGRect(x: fullW - halfW, y: 0, width: halfW, height: fullH))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lURL = dir.appendingPathComponent("l.png"), rURL = dir.appendingPathComponent("r.png")
        try Self.writePNG(left, to: lURL); try Self.writePNG(right, to: rURL)

        func stitch(tile: Int, label: String) async throws -> PanoResult {
            var s = Stitcher()
            s.compositorTileSize = tile
            s.warpChunkSize = max(64, tile)
            let req = StitchRequest(images: [PanoSourceImage(url: lURL), PanoSourceImage(url: rURL)],
                                    options: StitchOptions(projection: .planar, geometry: .planar, bitDepth: .eight),
                                    outputDirectory: dir.appendingPathComponent(label))
            return try #require(try await s.run(req, progress: nil).first)
        }

        let big = try await stitch(tile: 4096, label: "big")    // single tile
        let small = try await stitch(tile: 96, label: "small")  // many tiles + chunked warp

        // Multi-tile output must match the single-tile output dimensionally…
        #expect(abs(big.pixelWidth - small.pixelWidth) <= 4, "w \(big.pixelWidth) vs \(small.pixelWidth)")
        #expect(abs(big.pixelHeight - small.pixelHeight) <= 4)
        // …and carry real content (no dropped/blank tiles).
        #expect(Self.averageLuminance(small.outputURL) > 0.03,
                "tiled output should not be blank")
        // "Not blank" is a much weaker claim than "correct": a misplaced mosaic is
        // just as bright as a correct one. Both tilings must reconstruct the source.
        for (label, r) in [("single-tile", big), ("multi-tile", small)] {
            let m = try AffineMosaicTests.reconstructionNCC(r, source: original)
            #expect(m.ncc >= AffineMosaicTests.nccFloor,
                    "\(label) reconstruction NCC \(m.ncc) at offset (\(m.dx),\(m.dy))")
        }
    }

    @Test("In-memory and disk compositing produce the same panorama")
    func inMemoryEquivalence() async throws {
        guard Stitcher.isOnline else { return }
        let fullW = 900, fullH = 400
        let original = Self.makeTexturedImage(width: fullW, height: fullH)
        let halfW = (fullW + 220) / 2
        let left = Self.crop(original, CGRect(x: 0, y: 0, width: halfW, height: fullH))
        let right = Self.crop(original, CGRect(x: fullW - halfW, y: 0, width: halfW, height: fullH))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lURL = dir.appendingPathComponent("l.png"), rURL = dir.appendingPathComponent("r.png")
        try Self.writePNG(left, to: lURL); try Self.writePNG(right, to: rURL)

        func stitch(budget: Int, label: String) async throws -> PanoResult {
            var s = Stitcher()
            s.inMemoryBudgetBytes = budget   // 0 → disk path; huge → in-memory path
            let req = StitchRequest(images: [PanoSourceImage(url: lURL), PanoSourceImage(url: rURL)],
                                    options: StitchOptions(projection: .planar, geometry: .planar, bitDepth: .eight),
                                    outputDirectory: dir.appendingPathComponent(label))
            return try #require(try await s.run(req, progress: nil).first)
        }

        let disk = try await stitch(budget: 0, label: "disk")
        let mem = try await stitch(budget: 1 << 34, label: "mem")
        #expect(abs(disk.pixelWidth - mem.pixelWidth) <= 2, "w \(disk.pixelWidth) vs \(mem.pixelWidth)")
        #expect(abs(disk.pixelHeight - mem.pixelHeight) <= 2)
        let lDisk = Self.averageLuminance(disk.outputURL), lMem = Self.averageLuminance(mem.outputURL)
        #expect(lMem > 0.03, "in-memory output should not be blank")
        #expect(abs(lDisk - lMem) < 0.02, "paths should match: disk \(lDisk) vs mem \(lMem)")
        // Equal luminance between two paths says nothing about either being RIGHT —
        // two identically-broken mosaics agree perfectly. Score both against the source.
        for (label, r) in [("disk", disk), ("in-memory", mem)] {
            let m = try AffineMosaicTests.reconstructionNCC(r, source: original)
            #expect(m.ncc >= AffineMosaicTests.nccFloor,
                    "\(label) reconstruction NCC \(m.ncc) at offset (\(m.dx),\(m.dy))")
        }
    }

    /// Average luminance of an image file in [0,1] — a cheap "not blank" check.
    static func averageLuminance(_ url: URL) -> Double {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return 0 }
        let w = 64, h = 64
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0.0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            sum += (0.299 * Double(bytes[i]) + 0.587 * Double(bytes[i+1]) + 0.114 * Double(bytes[i+2])) / 255
        }
        return sum / Double(w * h)
    }

    // MARK: - Deterministic synthetic image (no Date/random)

    static func makeTexturedImage(width: Int, height: Int, seedValue: UInt64 = 0x9E3779B97F4A7C15) -> CGImage {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: 0, space: cs,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Seeded LCG → unique, non-repeating local features Vision can match on.
        var seed: UInt64 = seedValue
        func rnd() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / Double(UInt64(1) << 53)
        }
        for _ in 0..<140 {
            let x = rnd() * Double(width)
            let y = rnd() * Double(height)
            let s = 12 + rnd() * 48
            ctx.setFillColor(CGColor(red: rnd(), green: rnd(), blue: rnd(), alpha: 1))
            if rnd() > 0.5 {
                ctx.fillEllipse(in: CGRect(x: x, y: y, width: s, height: s))
            } else {
                ctx.fill(CGRect(x: x, y: y, width: s, height: s * (0.4 + rnd())))
            }
        }
        // A few diagonals for orientation cues.
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.8))
        ctx.setLineWidth(2)
        for i in 0..<6 {
            ctx.move(to: CGPoint(x: Double(i) * Double(width) / 6, y: 0))
            ctx.addLine(to: CGPoint(x: Double(i) * Double(width) / 6 + 60, y: Double(height)))
        }
        ctx.strokePath()
        return ctx.makeImage()!
    }

    static func crop(_ image: CGImage, _ rect: CGRect) -> CGImage {
        image.cropping(to: rect)!
    }

    static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "test", code: 1)
        }
        CGImageDestinationAddImage(dst, image, nil)
        guard CGImageDestinationFinalize(dst) else { throw NSError(domain: "test", code: 2) }
    }
}
