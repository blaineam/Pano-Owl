import Testing
import Foundation
import CoreGraphics
@testable import PanoCore

struct MultiPanoTests {

    @Test("A mixed set of two disjoint scenes yields two panoramas")
    func twoPanoramas() async throws {
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Two DIFFERENT textured scenes; each split into two overlapping halves.
        func halves(_ seed: UInt64, _ tag: String) throws -> [URL] {
            let full = SyntheticStitchTests.makeTexturedImage(width: 800, height: 360, seedValue: seed)
            let hw = 500
            let l = SyntheticStitchTests.crop(full, CGRect(x: 0, y: 0, width: hw, height: 360))
            let r = SyntheticStitchTests.crop(full, CGRect(x: 800 - hw, y: 0, width: hw, height: 360))
            let lu = dir.appendingPathComponent("\(tag)-l.png"), ru = dir.appendingPathComponent("\(tag)-r.png")
            try SyntheticStitchTests.writePNG(l, to: lu); try SyntheticStitchTests.writePNG(r, to: ru)
            return [lu, ru]
        }
        let sceneA = try halves(0x1111_2222_3333_4444, "A")
        let sceneB = try halves(0xAAAA_BBBB_CCCC_DDDD, "B")

        // Interleave so grouping (not order) is what separates them.
        let mixed = [sceneA[0], sceneB[0], sceneA[1], sceneB[1]]
        let request = StitchRequest(
            images: mixed.map { PanoSourceImage(url: $0) },
            options: StitchOptions(projection: .planar, geometry: .planar, bitDepth: .eight,
                                   detectMultiplePanoramas: true),
            outputDirectory: dir.appendingPathComponent("out"))

        let results = try await engine.stitch(request)
        #expect(results.count == 2, "expected 2 panoramas, got \(results.count)")
        for r in results {
            #expect(r.pixelWidth > 600)   // each reconstructs ~800-wide scene
            #expect(FileManager.default.fileExists(atPath: r.outputURL.path))
        }
    }
}
