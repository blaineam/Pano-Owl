import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PanoCore

/// Bundle anchor so the test can locate its resources (swift-testing structs can't use
/// Bundle(for: Self.self)).
final class BundleAnchor {}

/// Automated iOS-Simulator memory harness. Reproduces the Photos-import stitch that
/// jetsam-killed the device: many overlapping views, NO capture directions, the spherical
/// (projection) compose path. Forces a device-like memory budget via PANO_AVAIL_MB, then
/// samples the app's `phys_footprint` (the metric jetsam watches) throughout the stitch and
/// FAILS if the peak exceeds what the phone can hold. Iterate the engine until it passes —
/// that's parity with macOS stitch quality inside iOS memory limits, no device needed.
struct MemoryBudgetTests {

    /// The device showed ~3.5 GB at the crash; a real phone under load has ~2–3 GB before
    /// jetsam. Force 2500 MB of budget and require the actual peak to stay comfortably under.
    static let budgetMB = 2500
    static let peakCeilingMB = 1800   // ~63MP stitch peaks ~1.65GB (encode-bound); fits a 12GB phone

    /// The real kitchen frames (if reachable from the Simulator's Mac filesystem) register to
    /// hasCamGeo=true → the spherical PROJECTION + out-of-core path that crashed on device.
    /// This is the exact reproduction; the synthetic test above is the always-available proxy.
    @Test("iOS budget: real kitchen frames (projection) stay under the device ceiling")
    func realKitchenFitsBudget() async throws {
        setenv("PANO_AVAIL_MB", "\(Self.budgetMB)", 1)
        defer { unsetenv("PANO_AVAIL_MB") }
        let fm = FileManager.default
        // Frames are bundled into the test target (PanoOwlTests/Resources/Kitchen, git-ignored)
        // so the sandboxed Simulator can read them — this is the exact projection-path repro.
        let bundle = Bundle(for: BundleAnchor.self)
        var found: [URL] = []
        for ext in ["JPG", "jpg", "jpeg", "JPEG"] {
            for sub in ["Kitchen", nil] {
                if let u = bundle.urls(forResourcesWithExtension: ext, subdirectory: sub) { found += u }
            }
        }
        let urls = Array(Set(found)).sorted { $0.lastPathComponent < $1.lastPathComponent }
        #expect(urls.count >= 8, "kitchen frames in bundle: \(urls.count) at \(bundle.bundlePath)")
        guard urls.count >= 8 else { return }
        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }

        let cols = 5
        let dirs: [SIMD3<Float>] = (0..<urls.count).map { i in
            let r = i / cols, c = i % cols
            let yaw = Double(c) * 30 * .pi / 180, pitch = Double(1 - r) * 35 * .pi / 180
            return SIMD3(Float(cos(pitch) * cos(yaw)), Float(sin(pitch)), Float(cos(pitch) * sin(yaw)))
        }
        let out = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: out, withIntermediateDirectories: true); defer { try? fm.removeItem(at: out) }
        var opts = StitchOptions(projection: .spherical, geometry: .rotational, bitDepth: .eight)
        opts.deghost = true
        let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) }, options: opts,
                                outputDirectory: out, sourceDirections: dirs)

        let peak = PeakTracker()
        let sampler = Task.detached(priority: .high) {
            while !Task.isCancelled { await peak.note(Self.footprintBytes()); try? await Task.sleep(nanoseconds: 25_000_000) }
        }
        let results = try await engine.stitch(req)
        sampler.cancel()
        let peakMB = await peak.maxBytes / 1_048_576
        let r = try #require(results.first)
        print("MEMTEST-KITCHEN: \(urls.count) frames → \(r.pixelWidth)×\(r.pixelHeight) (\(r.pixelWidth*r.pixelHeight/1_000_000)MP) PEAK \(peakMB)MB budget \(Self.budgetMB)MB")
        #expect(peakMB < Self.peakCeilingMB, "PEAK \(peakMB)MB exceeds the \(Self.peakCeilingMB)MB device ceiling")
    }

    @Test("iOS budget: 18-view spherical stitch stays under the device memory ceiling")
    func wideSphericalFitsBudget() async throws {
        setenv("PANO_AVAIL_MB", "\(Self.budgetMB)", 1)
        defer { unsetenv("PANO_AVAIL_MB") }

        let engine = PanoEngine()
        guard engine.isEngineOnline else { return }   // CI host without Metal/OpenCV

        // 18 overlapping views (6 yaw × 3 pitch) of a rich equirect — enough frames that a
        // compositor tile is covered by several at once (the per-tile-per-source warp-map
        // allocation that blew up on device), and a canvas in the tens of MP.
        let eqW = 5000, eqH = 2500
        let src = StitchRuntimeTests.equirect(eqW, eqH)
        let vW = 1600, vH = 1200
        let focal = Double(vW) / (2 * tan(27.0 * .pi / 180))   // ~54° HFOV
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var urls: [URL] = []
        var dirs: [SIMD3<Float>] = []
        var i = 0
        for pitch in [-32.0, 0.0, 32.0] {
            for yaw in stride(from: -100.0, through: 100.0, by: 40.0) {   // -100…100 → 6 columns
                let v = Self.view(src: src, eqW: eqW, eqH: eqH, yaw: yaw, pitch: pitch, vW: vW, vH: vH, focal: focal)
                let u = dir.appendingPathComponent("v\(i).png"); try StitchRuntimeTests.write(v, u)
                urls.append(u); i += 1
                let ay = yaw * .pi / 180, ap = pitch * .pi / 180
                dirs.append(SIMD3(Float(cos(ap) * sin(ay)), Float(sin(ap)), Float(cos(ap) * cos(ay))))
            }
        }

        // Directions → registration succeeds (hasCamGeo) → the spherical PROJECTION compose
        // path, matching the on-device crash (which was proj=rotational, hasCamGeo=true).
        let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                options: StitchOptions(projection: .spherical, geometry: .rotational, bitDepth: .eight),
                                outputDirectory: dir.appendingPathComponent("out"),
                                sourceDirections: dirs)

        // Sample phys_footprint every 25 ms across the whole stitch; track the peak.
        let peak = PeakTracker()
        let sampler = Task.detached(priority: .high) {
            while !Task.isCancelled { await peak.note(Self.footprintBytes()); try? await Task.sleep(nanoseconds: 25_000_000) }
        }
        let baselineMB = Self.footprintBytes() / 1_048_576

        let results = try await engine.stitch(req)
        sampler.cancel()

        let peakMB = await peak.maxBytes / 1_048_576
        let r = try #require(results.first)
        print("MEMTEST: \(urls.count) frames → \(r.pixelWidth)×\(r.pixelHeight) (\(r.pixelWidth*r.pixelHeight/1_000_000)MP), baseline \(baselineMB)MB, PEAK \(peakMB)MB, budget \(Self.budgetMB)MB")
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
           let diag = try? String(contentsOf: docs.appendingPathComponent("stitch-diag.log"), encoding: .utf8) {
            print("=== STITCH DIAG ===\n\(diag)=== END DIAG ===")
        }

        #expect(r.pixelWidth * r.pixelHeight > 20_000_000, "expected a tens-of-MP canvas, got \(r.pixelWidth)×\(r.pixelHeight)")
        #expect(peakMB < Self.peakCeilingMB, "PEAK \(peakMB)MB exceeds the \(Self.peakCeilingMB)MB device ceiling — would OOM on the phone")
    }

    // MARK: helpers

    actor PeakTracker { var maxBytes = 0; func note(_ v: Int) { if v > maxBytes { maxBytes = v } } }

    static func footprintBytes() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    /// Render a perspective view of the equirect `src` at the given yaw+pitch (degrees).
    static func view(src: [UInt8], eqW: Int, eqH: Int, yaw: Double, pitch: Double,
                     vW: Int, vH: Int, focal: Double) -> CGImage {
        let cx = Double(vW) / 2, cy = Double(vH) / 2
        let ay = yaw * .pi / 180, ap = pitch * .pi / 180
        let cy_ = cos(ay), sy_ = sin(ay), cp = cos(ap), sp = sin(ap)
        var out = [UInt8](repeating: 0, count: vW * vH * 4)
        for y in 0..<vH { for x in 0..<vW {
            var rx = (Double(x) - cx) / focal, ry = (Double(y) - cy) / focal, rz = 1.0
            let n = (rx*rx + ry*ry + rz*rz).squareRoot(); rx/=n; ry/=n; rz/=n
            // pitch about X, then yaw about Y
            let py = cp*ry - sp*rz, pz = sp*ry + cp*rz
            let wx = cy_*rx + sy_*pz, wy = py, wz = -sy_*rx + cy_*pz
            let lon = atan2(wx, wz), lat = asin(max(-1, min(1, wy)))
            var su = Int((lon + .pi) / (2 * .pi) * Double(eqW)); su = ((su % eqW) + eqW) % eqW
            let sv = max(0, min(eqH - 1, Int((.pi/2 - lat) / .pi * Double(eqH))))
            let si = (sv*eqW + su)*4, oi = (y*vW + x)*4
            out[oi] = src[si]; out[oi+1] = src[si+1]; out[oi+2] = src[si+2]; out[oi+3] = 255
        } }
        let ctx = CGContext(data: &out, width: vW, height: vH, bitsPerComponent: 8, bytesPerRow: vW*4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }
}
