import Testing
import Foundation
import CoreGraphics
import ImageIO
import PanoCore
@testable import PanoStitch

/// Local debugging harness — runs the real stitcher against the sample files on
/// disk so I can validate "works reliably" against real data. Skips when the
/// samples aren't present (CI / other machines).
struct RealSampleHarness {
    static let poppyDir = "/Users/blainemiller/Desktop/poppy samples"

    @Test("Stitch the poppy sample photos (real data)")
    func poppy() async throws {
        let fm = FileManager.default
        // Opt-in (POPPY_HARNESS=1) — it's a slow local debugging run, not a CI test.
        guard ProcessInfo.processInfo.environment["POPPY_HARNESS"] == "1",
              fm.fileExists(atPath: Self.poppyDir), Stitcher.isOnline else {
            print("REAL: set POPPY_HARNESS=1 + provide samples to run — skipping"); return
        }
        let urls = (try fm.contentsOfDirectory(atPath: Self.poppyDir))
            .filter { $0.lowercased().hasSuffix(".jpeg") || $0.lowercased().hasSuffix(".jpg") }
            .sorted()
            .map { URL(fileURLWithPath: Self.poppyDir).appendingPathComponent($0) }
        print("REAL: \(urls.count) photos")

        let engine = PanoEngine()
        let out = fm.temporaryDirectory.appendingPathComponent("poppy-out-\(UUID().uuidString)")
        let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                options: StitchOptions(projection: .cylindrical, geometry: .rotational, bitDepth: .eight),
                                outputDirectory: out)
        let t0 = Date()
        let results: [PanoResult]
        do {
            results = try await engine.stitch(req) { p in
                if p.fraction == 0 || Int(p.fraction * 20) != Int((p.fraction - 0.01) * 20) {
                    print("  [\(Int(p.fraction * 100))%] \(p.detail ?? p.stage.rawValue)")
                }
            }
        } catch {
            print("REAL: STITCH FAILED: \(error)"); throw error
        }
        let dt = Date().timeIntervalSince(t0)
        print("REAL: \(results.count) panorama(s) in \(String(format: "%.1f", dt))s")
        for (i, r) in results.enumerated() {
            print("  pano \(i): \(r.pixelWidth)×\(r.pixelHeight) (\(String(format: "%.1f", Double(r.pixelWidth * r.pixelHeight) / 1e6)) MP) from \(r.sourceImageIndices.count) frames")
            let dest = URL(fileURLWithPath: "/tmp/poppy-result\(i).png")
            try? fm.removeItem(at: dest); try? fm.copyItem(at: r.outputURL, to: dest)
            print("  -> /tmp/poppy-result\(i).png")
        }
        #expect(!results.isEmpty, "should produce at least one panorama")
    }
}
