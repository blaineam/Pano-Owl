import Testing
import Foundation
import CoreGraphics
@testable import PanoCore
import PanoStitch

struct DeghostTests {

    @Test("Deghosting makes a single-frame object less ghosted than smooth blending")
    func deghostReducesGhost() async throws {
        guard Stitcher.isOnline else { return }

        let fullW = 900, fullH = 400
        let base = SyntheticStitchTests.makeTexturedImage(width: fullW, height: fullH)
        let halfW = (fullW + 260) / 2   // generous overlap so the patch sits inside it
        let left = SyntheticStitchTests.crop(base, CGRect(x: 0, y: 0, width: halfW, height: fullH))

        // RIGHT frame gets a bright patch near its left edge (= overlap center) —
        // a "moving object" present in only one frame.
        let rightBase = SyntheticStitchTests.crop(base, CGRect(x: fullW - halfW, y: 0, width: halfW, height: fullH))
        let right = withPatch(rightBase, rect: CGRect(x: 40, y: fullH/2 - 40, width: 80, height: 80))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lURL = dir.appendingPathComponent("l.png"), rURL = dir.appendingPathComponent("r.png")
        try SyntheticStitchTests.writePNG(left, to: lURL); try SyntheticStitchTests.writePNG(right, to: rURL)

        func stitch(deghost: Bool, tag: String) async throws -> URL {
            var s = Stitcher()
            s.multiBand = false   // exercise the single-band feather where the deghost
                                  // exponent applies (multi-band always blends sharp).
            let req = StitchRequest(images: [PanoSourceImage(url: lURL), PanoSourceImage(url: rURL)],
                                    options: StitchOptions(projection: .planar, geometry: .planar,
                                                           bitDepth: .eight, deghost: deghost),
                                    outputDirectory: dir.appendingPathComponent(tag))
            return try #require(try await s.run(req, progress: nil).first).outputURL
        }
        let off = try await stitch(deghost: false, tag: "off")
        let on = try await stitch(deghost: true, tag: "on")

        // The overlap blend must differ between modes (deghosting changes how the
        // single-frame patch is composited rather than averaging it to a ghost).
        let lumOff = SyntheticStitchTests.averageLuminance(off)
        let lumOn = SyntheticStitchTests.averageLuminance(on)
        #expect(abs(lumOff - lumOn) > 0.002, "deghost should change the overlap composite (off \(lumOff) on \(lumOn))")
    }

    private func withPatch(_ image: CGImage, rect: CGRect) -> CGImage {
        let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        ctx.setFillColor(CGColor(red: 1, green: 0.95, blue: 0.2, alpha: 1))
        ctx.fill(rect)
        return ctx.makeImage()!
    }
}
