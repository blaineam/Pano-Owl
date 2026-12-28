import Testing
import Foundation
import PanoTypes
@testable import PanoStitch

/// `StitchOptions.maxOutputPixels`: a big panorama comes back smaller, framed the same, and a
/// small one isn't touched.
struct OutputLimitTests {

    // MARK: Arithmetic

    @Test("A canvas that fits is left alone")
    func fits() {
        #expect(OutputLimit.factor(width: 10_000, height: 10_000, limit: 100_000_000) == 1)
        #expect(OutputLimit.factor(width: 900, height: 400, limit: 100_000_000) == 1)
        #expect(OutputLimit.factor(width: 90_000, height: 40_000, limit: 0) == 1, "no limit set")
    }

    @Test("A larger canvas lands just under the limit", arguments: [
        (20_000, 10_000), (65_536, 32_768), (45_000, 3_000), (10_001, 10_000)])
    func landsUnder(size: (Int, Int)) {
        let limit = 100_000_000
        let f = OutputLimit.factor(width: size.0, height: size.1, limit: limit)
        let area = (Double(size.0) * f).rounded(.up) * (Double(size.1) * f).rounded(.up)
        #expect(area <= Double(limit))
        #expect(area > Double(limit) * 0.99, "lost more than 1%: \(area)")
    }

    @Test("Trimming takes rows evenly and never narrows")
    func trims() {
        let r = OutputLimit.trim((x: 5, y: 10, w: 1_000, h: 110), limit: 100_000)
        #expect(r.x == 5 && r.w == 1_000 && r.h == 100 && r.y == 15)
        let same = OutputLimit.trim((x: 5, y: 10, w: 1_000, h: 100), limit: 100_000)
        #expect(same.h == 100 && same.y == 10)
    }

    @Test("Frames are decoded smaller only for a strong reduction")
    func sourceSize() {
        #expect(OutputLimit.sourceLongSide(current: 8_064, scale: 1, minimum: 1_200) == nil)
        #expect(OutputLimit.sourceLongSide(current: 8_064, scale: 0.8, minimum: 1_200) == nil)
        #expect(OutputLimit.sourceLongSide(current: 8_064, scale: 0.5, minimum: 1_200) == 4_637)
        #expect(OutputLimit.sourceLongSide(current: 8_064, scale: 0.05, minimum: 1_200) == 1_200)
        #expect(OutputLimit.sourceLongSide(current: 1_000, scale: 0.5, minimum: 1_200) == nil)
    }

    @Test("The limit is never written into a saved job")
    func notPersisted() throws {
        var options = StitchOptions()
        options.maxOutputPixels = 100_000_000
        let data = try JSONEncoder().encode(options)
        #expect(!String(decoding: data, as: UTF8.self).contains("maxOutputPixels"))
        #expect(try JSONDecoder().decode(StitchOptions.self, from: data).maxOutputPixels == nil)
    }

    // MARK: Through the engine

    private func stitch(_ projection: PanoProjection, limit: Int?, sourceFloor: Int = 1_200,
                        autoCrop: Bool = true) async throws -> (result: PanoResult, dir: URL)? {
        guard Stitcher.isOnline else { return nil }
        let full = SyntheticStitchTests.makeTexturedImage(width: 900, height: 400)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("limit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let l = dir.appendingPathComponent("l.png"), r = dir.appendingPathComponent("r.png")
        try SyntheticStitchTests.writePNG(SyntheticStitchTests.crop(full, .init(x: 0, y: 0, width: 560, height: 400)), to: l)
        try SyntheticStitchTests.writePNG(SyntheticStitchTests.crop(full, .init(x: 340, y: 0, width: 560, height: 400)), to: r)
        var options = StitchOptions(projection: projection, geometry: projection == .planar ? .planar : .rotational,
                                    bitDepth: .eight, autoCrop: autoCrop)
        options.maxOutputPixels = limit
        var stitcher = Stitcher()
        stitcher.limitedSourceFloor = sourceFloor
        let request = StitchRequest(images: [PanoSourceImage(url: l), PanoSourceImage(url: r)],
                                    options: options, outputDirectory: dir.appendingPathComponent("out"))
        return (try #require(try await stitcher.run(request, progress: nil).first), dir)
    }

    @Test("The engine keeps the framing and lands under the limit",
          arguments: [PanoProjection.planar, .spherical], [1_200, 100])
    func engineLimits(projection: PanoProjection, sourceFloor: Int) async throws {
        guard let whole = try await stitch(projection, limit: nil) else { return }
        defer { try? FileManager.default.removeItem(at: whole.dir) }
        #expect(!whole.result.isReduced)
        let area = whole.result.pixelWidth * whole.result.pixelHeight
        let limit = area / 4

        let small = try #require(try await stitch(projection, limit: limit, sourceFloor: sourceFloor))
        defer { try? FileManager.default.removeItem(at: small.dir) }
        let r = small.result
        #expect(r.isReduced)
        #expect(r.pixelWidth * r.pixelHeight <= limit, "\(r.pixelWidth)x\(r.pixelHeight) is over \(limit)")
        #expect(r.pixelWidth * r.pixelHeight > limit * 9 / 10, "\(r.pixelWidth)x\(r.pixelHeight) wastes the limit \(limit)")
        #expect(abs(r.fullPixelWidth - whole.result.pixelWidth) <= 4 && abs(r.fullPixelHeight - whole.result.pixelHeight) <= 4,
                "reports the size it would have had")
        let aspect = Double(r.pixelWidth) / Double(r.pixelHeight)
        let wholeAspect = Double(whole.result.pixelWidth) / Double(whole.result.pixelHeight)
        #expect(abs(aspect / wholeAspect - 1) < 0.04, "framing changed: \(aspect) vs \(wholeAspect)")
        #expect(r.projection == whole.result.projection)
        let lum = SyntheticStitchTests.averageLuminance(r.outputURL)
        let wholeLum = SyntheticStitchTests.averageLuminance(whole.result.outputURL)
        #expect(abs(lum - wholeLum) < 0.03, "content changed: \(lum) vs \(wholeLum)")
    }

    @Test("A limit above the natural size changes nothing")
    func generousLimit() async throws {
        guard let r = try await stitch(.planar, limit: 100_000_000) else { return }
        defer { try? FileManager.default.removeItem(at: r.dir) }
        #expect(!r.result.isReduced)
        #expect(r.result.pixelWidth > 760)
    }
}
