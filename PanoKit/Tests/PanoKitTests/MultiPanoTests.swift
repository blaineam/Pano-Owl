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
        func halves(_ seed: UInt64, _ tag: String) throws -> (urls: [URL], full: CGImage) {
            let full = SyntheticStitchTests.makeTexturedImage(width: 800, height: 360, seedValue: seed)
            let hw = 500
            let l = SyntheticStitchTests.crop(full, CGRect(x: 0, y: 0, width: hw, height: 360))
            let r = SyntheticStitchTests.crop(full, CGRect(x: 800 - hw, y: 0, width: hw, height: 360))
            let lu = dir.appendingPathComponent("\(tag)-l.png"), ru = dir.appendingPathComponent("\(tag)-r.png")
            try SyntheticStitchTests.writePNG(l, to: lu); try SyntheticStitchTests.writePNG(r, to: ru)
            return ([lu, ru], full)
        }
        let a = try halves(0x1111_2222_3333_4444, "A")
        let b = try halves(0xAAAA_BBBB_CCCC_DDDD, "B")
        let sceneA = a.urls, sceneB = b.urls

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

        // Each panorama must land in its OWN file. The output name was a
        // second-resolution timestamp and the multi-panorama split runs its groups
        // back to back, so both results used to name the same file and the second
        // silently overwrote the first — invisible to the assertions above, because
        // each PanoResult still reported its own (correct) canvas size.
        #expect(Set(results.map { $0.outputURL }).count == results.count,
                "panoramas share an output file: \(results.map { $0.outputURL.lastPathComponent })")

        // CONTENT, not just count and width. "Two results of roughly the right size"
        // is satisfied just as well by two mosaics whose halves are misplaced — the
        // failure mode that hid in this file's dimension-only assertions. Each result
        // must reconstruct one of the two scenes, and the two must not pick the same
        // one (which would mean the split assigned the frames wrongly).
        var matched: [Int] = []
        for r in results {
            let scores = [a.full, b.full].map { src -> Double in
                (try? AffineMosaicTests.reconstructionNCC(r, source: src))?.ncc ?? -1
            }
            let best = scores.firstIndex(of: scores.max()!)!
            #expect(scores[best] >= AffineMosaicTests.nccFloor,
                    "a result reconstructs neither scene (NCC A=\(scores[0]) B=\(scores[1]))")
            matched.append(best)
        }
        #expect(Set(matched).count == 2,
                "both panoramas matched the same scene — the multi-pano split mixed the frames")
    }
}
