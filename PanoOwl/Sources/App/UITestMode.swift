#if DEBUG
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PanoCore
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Deterministic mode for the XCUITest suites (`PanoOwlUITests`), switched on by the
/// `-UITestMode` launch argument. **DEBUG builds only** — this whole file compiles to
/// nothing in Release, and every call site is fenced with `#if DEBUG` too, so the
/// shipping binary is untouched.
///
/// What it guarantees for a UI test launch:
///   • storage is a fresh scratch folder per launch (`root`) — the pending-capture store
///     and the Shortcuts job folder both point into it, nothing in Application Support;
///   • preferences (stitch defaults, the rating gate) live in a volatile suite that is
///     wiped at launch, so no review prompt and no leftovers from the previous test;
///   • no Photos access at all — the library is a fixed set of generated panoramas, and
///     "Save to Photos" is recorded instead of written;
///   • "From Files" feeds generated, overlapping fixture frames straight into the real
///     engine instead of presenting the out-of-process document picker;
///   • animations off.
///
/// Pass it as a pair (`-UITestMode YES`): launch arguments are parsed as `-key value`, and
/// on macOS a bare flag leaves the next word over to be opened as a document.
///
/// `-UITestScenario a,b,…` seeds extra state (see `Scenario`). The screenshot rig's
/// `-PanoOwlTab` / `-PanoOwlDemo` arguments are separate and keep their exact behaviour.
enum UITestMode {

    static let isActive = ProcessInfo.processInfo.arguments.contains("-UITestMode")

    enum Scenario: String, CaseIterable {
        /// Library: Photos access denied (empty state with "Allow Photo Access").
        case photosDenied = "photos-denied"
        /// Library: authorized, but no panoramas in the library.
        case photosEmpty = "photos-empty"
        /// An interrupted capture on disk: the Stitch tab's resume card, and (with
        /// `capture-controls`) the Capture tab's "Resume last capture?" prompt.
        case resume
        /// The Stitch tab opens on a finished 2:1 spherical result whose quality is FAIR
        /// (a dropped frame + misalignment) — the quality gate, banner and report.
        case resultWarn = "result-warn"
        /// The Stitch tab opens on a finished 2:1 spherical result with unknown quality.
        case result
        /// A Shortcuts stitch is "running" in this process: the owl overlay + chip.
        case intentOverlay = "intent-overlay"
        /// An interrupted Shortcuts job on disk → the "Finish your panorama?" alert (iOS).
        case pausedJob = "paused-job"
        /// Capture tab: render the live overlay (status, shutter, settings) over a black
        /// backdrop on the simulator, with ARKit/AVCapture never started.
        case captureControls = "capture-controls"
        /// Capture tab (with `capture-controls`): two frames already captured.
        case captureFrames = "capture-frames"
        /// Every stitch holds at its first stage until aborted — makes Abort deterministic.
        case slowStitch = "slow-stitch"
        /// The free tier with this month's panorama still to use. Every other launch has Pro, so the
        /// limits never get in the way of a test about something else.
        case free
        /// The free tier with this month's panorama already kept (from another set).
        case freeUsed = "free-used"
        /// Bought Pano Owl before it was free: Pro, and thanked on the plans screen.
        case earlierBuyer = "earlier-buyer"
        /// The free tier, asking the real purchase code: for the plans screen against a local
        /// StoreKit configuration.
        case store
        /// "From Files" feeds a single frame → the "Couldn't Stitch" failure screen.
        case filesOne = "files-one"
    }

    static let scenarios: Set<Scenario> = {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: "-UITestScenario"), i + 1 < a.count else { return [] }
        return Set(a[i + 1].split(separator: ",").compactMap { Scenario(rawValue: String($0)) })
    }()

    static func has(_ s: Scenario) -> Bool { isActive && scenarios.contains(s) }

    /// Per-launch scratch folder; everything this mode writes lives under it.
    nonisolated(unsafe) static private(set) var root = FileManager.default.temporaryDirectory
        .appendingPathComponent("PanoOwlUITest", isDirectory: true)

    /// Volatile preferences for the stitch defaults and the rating gate — emptied on first
    /// use each launch. nil outside UI-test mode.
    nonisolated(unsafe) static let defaults: UserDefaults? = {
        guard isActive, let d = UserDefaults(suiteName: suiteName) else { return nil }
        d.removePersistentDomain(forName: suiteName)
        return d
    }()

    /// "Save to Photos" taps recorded instead of written.
    nonisolated(unsafe) static private(set) var photosSaveCount = 0
    static func recordPhotosSave() { photosSaveCount += 1 }

    static let suiteName = "PanoOwlUITestDefaults"

    /// The seeded Stitch result is shown once per launch — "New" must really go back.
    nonisolated(unsafe) static var resultSeedConsumed = false

    // MARK: - Launch

    /// Called once from `PanoOwlApp.init` — before any view (and so any model) exists.
    @MainActor
    static func configure() {
        guard isActive else { return }
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("PanoOwlUITest", isDirectory: true)
        try? fm.removeItem(at: base)   // previous launches' scratch
        root = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        for sub in ["pending", "jobs", "frames", "library", "results"] {
            try? fm.createDirectory(at: root.appendingPathComponent(sub, isDirectory: true),
                                    withIntermediateDirectories: true)
        }
        PendingCaptureStore.directoryOverride = root.appendingPathComponent("pending", isDirectory: true)
        #if os(iOS)
        ContinuedStitchRunner.jobsRootOverride = root.appendingPathComponent("jobs", isDirectory: true)
        #endif

        if let defaults { StitchDefaults.store = defaults }

        #if os(iOS)
        UIView.setAnimationsEnabled(false)
        #endif

        seed()
    }

    @MainActor
    private static func seed() {
        PanoGate.shared.apply(isPro: !(has(.free) || has(.freeUsed) || has(.store)))
        if has(.freeUsed) { PanoGate.shared.keep("uitest-earlier-set") }
        if has(.earlierBuyer) { PanoSuite.shared.seedForUITest(PanoOwned(boughtEarlier: true)) }
        else if PanoGate.shared.isPro { PanoSuite.shared.seedForUITest(PanoOwned(products: [PanoSuiteConfig.lifetimeID])) }
        if has(.resume) { seedPendingCapture() }
        if has(.intentOverlay) {
            IntentStitchActivity.shared.begin(photoCount: 6)
            IntentStitchActivity.shared.update(stage: "Blending", fraction: 0.42)
        }
        #if os(iOS)
        if has(.pausedJob) { seedPausedJob() }
        if has(.captureFrames) {
            // As if the shutter had fired twice: the frames the hand-off button stitches.
            ARCaptureController.shared.captures = frameURLs().enumerated().map { i, url in
                ARCapturedFrame(cellID: i, url: url, yaw: Double(i) * 30, pitch: 0,
                                thumbnail: PlatformImage.downsampled(contentsOf: url, maxPixel: 240))
            }
        }
        #endif
    }

    // MARK: - Fixtures

    /// Dark background with deterministic coloured blobs — plenty of unique features to
    /// register, and no regular grid (identical descriptors at grid crossings alias-match).
    static func texturedImage(_ w: Int, _ h: Int, seed: UInt64 = 0x9E3779B97F4A7C15) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        var s = seed
        func rnd() -> Double {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Double(s >> 11) / Double(UInt64(1) << 53)
        }
        let count = max(140, w * h / 2600)
        for _ in 0..<count {
            ctx.setFillColor(CGColor(red: rnd(), green: rnd(), blue: rnd(), alpha: 1))
            let x = rnd() * Double(w), y = rnd() * Double(h), sz = 12 + rnd() * 48
            if rnd() > 0.5 { ctx.fillEllipse(in: CGRect(x: x, y: y, width: sz, height: sz)) }
            else { ctx.fill(CGRect(x: x, y: y, width: sz, height: sz)) }
        }
        return ctx.makeImage()
    }

    @discardableResult
    static func writePNG(_ image: CGImage, to url: URL) -> Bool {
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(dst, image, nil)
        return CGImageDestinationFinalize(dst)
    }

    /// Two overlapping halves of one textured 900×400 scene (220 px of overlap) — the
    /// same pair the unit suite stitches — written once per launch.
    static func frameURLs() -> [URL] {
        let dir = root.appendingPathComponent("frames", isDirectory: true)
        let urls = [dir.appendingPathComponent("frame-1.png"), dir.appendingPathComponent("frame-2.png")]
        if !urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }),
           let full = texturedImage(900, 400) {
            let halfW = (900 + 220) / 2
            if let l = full.cropping(to: CGRect(x: 0, y: 0, width: halfW, height: 400)) { writePNG(l, to: urls[0]) }
            if let r = full.cropping(to: CGRect(x: 900 - halfW, y: 0, width: halfW, height: 400)) { writePNG(r, to: urls[1]) }
        }
        return has(.filesOne) ? [urls[0]] : urls
    }

    /// The fake photo library: one 2:1 (360-shaped) panorama and one 3:1 flat one.
    static let libraryIDs = ["uitest-equirect", "uitest-wide"]

    static func libraryImage(_ id: String) -> PlatformImage? {
        switch id {
        case "uitest-equirect": return smallEquirect().map(platformImage)
        case "uitest-wide":     return texturedImage(1200, 400).map(platformImage)
        default:                return nil
        }
    }

    /// A folder standing in for a Files selection: the flat panorama sorts first, so
    /// opening the folder opens it (the library's folder-expansion path).
    static func libraryFolder() -> URL {
        let dir = root.appendingPathComponent("library", isDirectory: true)
        let wide = dir.appendingPathComponent("a-wide.png")
        if !FileManager.default.fileExists(atPath: wide.path), let cg = texturedImage(1200, 400, seed: 7) {
            writePNG(cg, to: wide)
            try? Data("not an image".utf8).write(to: dir.appendingPathComponent("notes.txt"))
        }
        return dir
    }

    /// The bundled demo 360 (4096×2048) at 1024×512 — small enough that encoding and
    /// re-rendering it in a test costs milliseconds.
    static func smallEquirect() -> CGImage? {
        guard let cg = DemoPanorama.equirect().cgImageValue,
              let ctx = CGContext(data: nil, width: 1024, height: 512, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1024, height: 512))
        return ctx.makeImage()
    }

    /// A finished 2:1 spherical panorama on disk, for the seeded result scenarios.
    static func resultURL() -> URL? {
        let url = root.appendingPathComponent("results", isDirectory: true).appendingPathComponent("seeded.png")
        if !FileManager.default.fileExists(atPath: url.path) {
            guard let cg = smallEquirect(), writePNG(cg, to: url) else { return nil }
        }
        return url
    }

    /// The quality the `result-warn` scenario reports: fair, one of three frames dropped,
    /// and a visible misalignment.
    static let warnQuality = StitchQuality(framesUsed: 2, framesSupplied: 3, grade: .fair,
                                           warnings: [.framesDropped(dropped: 1, supplied: 3),
                                                      .misalignment(pixels: 9.5)])

    /// An interrupted capture: the two fixture frames in the pending store, plus a
    /// session state + world-map file so the live view's resume prompt can offer it.
    private static func seedPendingCapture() {
        var entries: [PendingCaptureStore.Entry] = []
        for (i, src) in frameURLs().enumerated() {
            guard let data = try? Data(contentsOf: src),
                  let out = try? PendingCaptureStore.writeFrame(data, brackets: nil, cellID: i, ext: "png")
            else { continue }
            entries.append(.init(cellID: i, file: out.url.lastPathComponent, yaw: Double(i) * 30, pitch: 0))
        }
        PendingCaptureStore.save(entries)
        PendingCaptureStore.saveState(.init(mode: "pivot", center: [0, 0, 0], hFwd0: [0, 0, -1], hRight0: [1, 0, 0],
                                            planeOrigin: [0, 0, 0], planeNormal: [0, 0, 1],
                                            planeU: [1, 0, 0], planeV: [0, 1, 0],
                                            planeSpacing: 0, planeDistance: 0))
        try? Data("uitest".utf8).write(to: PendingCaptureStore.worldMapURL)
    }

    #if os(iOS)
    /// A Shortcuts job left on disk by an expired continued-processing task.
    private static func seedPausedJob() {
        let id = "uitest-paused-job"
        guard let dir = try? ContinuedStitchRunner.makeJobDirectory(id: id) else { return }
        var urls: [URL] = []
        for (i, src) in frameURLs().enumerated() {
            let dest = dir.appendingPathComponent("frame-\(i).png")
            try? FileManager.default.copyItem(at: src, to: dest)
            urls.append(dest)
        }
        ContinuedStitchRunner.persist(.init(id: id, imageURLs: urls, options: StitchOptions(), directory: dir))
    }
    #endif

    static func platformImage(_ cg: CGImage) -> PlatformImage {
        #if os(iOS)
        return UIImage(cgImage: cg)
        #else
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
    }
}
#endif
