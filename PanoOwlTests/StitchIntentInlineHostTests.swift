#if os(macOS)
import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import AppIntents
import PanoCore
@testable import Pano_Owl

/// Native macOS runs the Stitch Panorama intent inline in the app process (iOS must hop to
/// the foreground, which a unit test can't do). This drives the whole Shortcuts path with
/// real photo bytes: files in, a stitched panorama out of `perform()`, with the options the
/// intent's parameters promise reaching the engine.
@Suite("Stitch Panorama intent, macOS inline path", .serialized)
@MainActor
struct StitchIntentInlineHostTests {

    private static func textured(_ w: Int, _ h: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        var s: UInt64 = 0x9E3779B97F4A7C15
        func rnd() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(UInt64(1) << 53) }
        for _ in 0..<140 {
            ctx.setFillColor(CGColor(red: rnd(), green: rnd(), blue: rnd(), alpha: 1))
            let x = rnd() * Double(w), y = rnd() * Double(h), sz = 12 + rnd() * 48
            if rnd() > 0.5 { ctx.fillEllipse(in: CGRect(x: x, y: y, width: sz, height: sz)) }
            else { ctx.fill(CGRect(x: x, y: y, width: sz, height: sz)) }
        }
        return ctx.makeImage()!
    }

    private static func png(_ image: CGImage) -> Data {
        let out = NSMutableData()
        let dst = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, image, nil)
        CGImageDestinationFinalize(dst)
        return out as Data
    }

    private static func halves() -> [IntentFile] {
        let full = textured(900, 400), halfW = (900 + 220) / 2
        let l = full.cropping(to: CGRect(x: 0, y: 0, width: halfW, height: 400))!
        let r = full.cropping(to: CGRect(x: 900 - halfW, y: 0, width: halfW, height: 400))!
        return [IntentFile(data: png(l), filename: "l.png"), IntentFile(data: png(r), filename: "r.png")]
    }

    @Test("Two overlapping photos come back as one panorama file")
    func stitchesInline() async throws {
        guard PanoEngine().isEngineOnline else { return }
        let intent = StitchPanoramaIntent()
        intent.images = Self.halves()
        intent.projection = .planar
        intent.preset = .maximum
        intent.deghost = true
        intent.autoCrop = false
        let result = try await intent.perform()
        let maybeFile = try #require(result.value)
        let file = try #require(maybeFile)
        #expect(file.filename.hasPrefix("Panorama."))
        let url = try #require(file.fileURL)
        defer { try? FileManager.default.removeItem(at: url) }
        let src = try #require(CGImageSourceCreateWithURL(url as CFURL, nil), "returned file is not an image")
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        let w = try #require(props[kCGImagePropertyPixelWidth] as? Int)
        #expect(w > 760 && w < 1100, "two halves of a 900 px scene gave width \(w)")
        #expect(IntentStitchActivity.shared.phase == .idle, "the progress overlay must be dismissed afterwards")
    }

    @Test("Photos the engine cannot read surface as an engine error with text")
    func unreadablePhotos() async throws {
        guard PanoEngine().isEngineOnline else { return }
        let intent = StitchPanoramaIntent()
        intent.images = [IntentFile(data: Data(repeating: 7, count: 64), filename: "a.jpg"),
                         IntentFile(data: Data(repeating: 9, count: 64), filename: "b.jpg")]
        do {
            _ = try await intent.perform()
            Issue.record("garbage photos stitched")
        } catch PanoIntentError.engine(let message) {
            #expect(!message.isEmpty)
        } catch {
            Issue.record("expected an engine error, got \(error)")
        }
        #expect(IntentStitchActivity.shared.phase == .idle)
    }
}
#endif
