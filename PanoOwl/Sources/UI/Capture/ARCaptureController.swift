#if os(iOS)
import SwiftUI
import ARKit
import AVFoundation
import simd
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import Photos
import CoreMotion
import PanoCore
import PanoCapture

/// A captured panorama frame + the grid cell + look direction it was shot at.
struct ARCapturedFrame: Identifiable {
    let id = UUID()
    let cellID: Int
    let url: URL                 // 0 EV / single frame (registration layer)
    let yaw: Double
    let pitch: Double
    let thumbnail: PlatformImage?
    /// HDR: the raw bracket frames (dark→bright), kept for exposure-layer stitching.
    var brackets: [URL]? = nil
    /// Full capture-time camera state (rotation, intrinsics, gravity) measured by ARKit
    /// for THIS frame, in the delivered image's own orientation. nil when the AR frame
    /// wasn't available at the shutter. See `CaptureCameraGeometry`.
    var camera: SourceCamera? = nil
}

/// ARKit-based panorama capture. World tracking gives a rock-solid, drift-free frame
/// of reference, so the guide grid is anchored in space (placed with the camera's own
/// `projectPoint`, not hand-rolled attitude math) and continuous autofocus keeps frames
/// sharp. Full-resolution stills are grabbed with `captureHighResolutionFrame` *while*
/// tracking continues. All UI state is on the main actor.
@MainActor
@Observable
final class ARCaptureController: NSObject {

    /// One controller per process. `ARCaptureView` holds it in `@State`, and
    /// SwiftUI evaluates `@State` DEFAULT values on every view init — so a
    /// `= ARCaptureController()` default built (and immediately released) a
    /// whole controller, with its CMMotionManager, ARSession and AVCapture
    /// session, on EVERY RootView body evaluation (every tab switch). On a
    /// Mac (Designed-for-iPad) that create/release churn raced UIKit's
    /// virtual-motion-device teardown → SIGSEGV (QA .ips ×2, 2026-06-12).
    /// A single shared instance makes view-init churn allocation-free and
    /// the controller's lifecycle idempotent: nothing is ever torn down.
    static let shared = ARCaptureController()

    let session = ARSession()
    var running = false
    var trackingNormal = false
    /// Tap the shutter to anchor the start cell; the guide + auto-capture begin after.
    var started = false
    /// True while the Settings sheet is presented — the per-frame handler goes quiet so the
    /// sheet's controls (mode Picker etc.) aren't starved by 60 Hz observable churn.
    var settingsOpen = false
    var statusText = "Move the phone slowly to start tracking"
    var captures: [ARCapturedFrame] = []
    var capturedURLs: [URL] { captures.map(\.url) }
    /// Per-frame measured camera state, parallel to `capturedURLs`. nil when NO frame
    /// carries one (so the caller falls back to the legacy look-direction array);
    /// individual entries stay optional by design.
    var capturedCameras: [SourceCamera?]? {
        let cams = captures.map(\.camera)
        return cams.contains(where: { $0 != nil }) ? cams : nil
    }
    var autoCapture = true
    var lastWasBlurry = false
    /// Brief white flash when a frame is grabbed (masks the high-res capture hitch).
    var flash = false

    // MARK: Hybrid AVCapture (full-res / lens / locked settings per still)
    /// Each still is taken by AVCapture: ARKit pauses, AVCapture grabs a full-resolution
    /// (up to 48MP) frame on the chosen lens with locked focus/exposure, then ARKit
    /// resumes — all under the flash so the swap is invisible. ARKit only tracks/guides.
    private let avcam = CameraSession()
    var currentLens: CameraLens = .wide
    var availableLenses: [CameraLens] = [.wide]
    var settingsLocked = true
    private var avConfigured = false
    private var arConfig: ARWorldTrackingConfiguration?

    /// Grid topology (frontier growth, captured set). Direction math is done here in 3D.
    var guidance = CaptureGuidance(plan: CapturePlan(geometry: .rotational, projection: .spherical,
                                                     horizontalFOV: 50, verticalFOV: 64,
                                                     horizontalSweep: 360, verticalSweep: 140))
    var aimTargetID: Int?
    var onTargetNow = false

    /// Capture geometry: PIVOT (rotate in place → spherical), PLANAR (slide the camera
    /// along a flat surface → flat mosaic), or GUIDE (pro rig-aid: the phone is mounted on
    /// a DSLR/mirrorless rig and only draws an angular grid sized to the operator's chosen
    /// lens — they pan/tilt, fire their own camera, and tap to check off each cell; no
    /// frames are captured from the phone).
    enum Mode: String, CaseIterable, Identifiable {
        case pivot = "Pivot", planar = "Planar", guide = "Rig Guide"
        var id: String { rawValue }
    }
    var captureMode: Mode = .pivot
    var isGuide: Bool { captureMode == .guide }
    /// Rig Guide style: false = pivot (pan/tilt sphere grid), true = planar (slide along a
    /// flat surface — artwork repro, façades). Planar guide reuses the plane anchor + grid.
    var guidePlanar = false
    /// True when the active mode lays cells out on a plane (Planar, or planar Rig Guide).
    var usesPlane: Bool { captureMode == .planar || (isGuide && guidePlanar) }

    // MARK: Still resolution (12 / 24 / 48 MP …) — operator-selectable, default = max.
    var photoResolutions: [PhotoResolutionOption] = []
    var selectedResolution: PhotoResolutionOption?

    // MARK: ProRAW — capture DNGs (true sensor data) instead of HEIC. ~75 MB per 48 MP
    // frame; the originals are kept with the session and exportable via Files/Photos.
    var rawCapture = false
    func setRAWCapture(_ on: Bool) { rawCapture = on; avcam.setRAWCapture(on) }

    // MARK: Auto-save frames — copy each pre-stitch frame to Photos as it's captured.
    // Off until the user turns it on; their choice persists until they change it.
    nonisolated static let autoSaveFramesKey = "capture.autoSaveFrames"
    private static var settingsStore: UserDefaults {
        #if DEBUG
        if let d = UITestMode.defaults { return d }
        #endif
        return .standard
    }
    var autoSaveFrames = ARCaptureController.settingsStore.bool(forKey: ARCaptureController.autoSaveFramesKey) {
        didSet { Self.settingsStore.set(autoSaveFrames, forKey: Self.autoSaveFramesKey) }
    }
    let frameAutoSaver = FrameAutoSaver()
    /// The settings toggle. Turning it on asks for Photos access first, and stays off
    /// without it.
    func setAutoSaveFrames(_ on: Bool) {
        autoSaveFrames = on
        guard on else { return }
        Task {
            if await !frameAutoSaver.requestAccess() { autoSaveFrames = false }
        }
    }

    // MARK: HDR bracketing (pivot / planar) — keep the raw 3-shot bracket per cell; the
    // stitcher composes each exposure layer and fuses the canvases (full bit depth).
    var hdrMode: HDRBracket = .off
    /// True when the current lens/output can take a real exposure bracket.
    var hdrAvailable: Bool { avcam.supportsBracketing }
    /// HDR exposure layers, parallel to `capturedURLs` (layer i = every cell's i-th bracket
    /// frame, dark→bright). Cells captured without HDR reuse their single frame in every
    /// layer; nil when no cell carries brackets.
    var capturedExposureLayers: [[URL]]? {
        let counts = captures.compactMap { $0.brackets?.count }
        guard let n = counts.max(), n >= 2 else { return nil }
        return (0..<n).map { i in
            captures.map { f in (f.brackets?.count == n) ? f.brackets![i] : f.url }
        }
    }

    // MARK: Rig Guide config (pro mode) — custom lens FOV drives the grid spacing.
    var guideFocalMM: Double = 35
    var guideSensor: SensorFormat = .fullFrame
    var guideSensorCustomW: Double = 36
    var guideSensorCustomH: Double = 24
    var guideOverlap: Double = 0.3            // 30% frame overlap between adjacent cells
    var guideLandscape = true                 // rig shooting landscape vs portrait
    var guideCount = 0                        // cells checked off
    /// Checked-off guide cells (id + look direction) for rendering green confirm dots.
    private var guideCells: [(id: Int, yaw: Double, pitch: Double)] = []
    var guideCapturedPoints: [(id: Int, point: CGPoint)] = []
    /// Planar: true when too close to the surface for a reliable capture.
    var tooClose = false
    /// Planar plane frame (set on the first capture from a raycast against the surface).
    private var planeOrigin = simd_float3(0, 0, 0)
    private var planeNormal = simd_float3(0, 0, 1)
    private var planeU = simd_float3(1, 0, 0)
    private var planeV = simd_float3(0, 1, 0)
    private var planeSpacing: Float = 0.2     // metres between adjacent cells (from FOV × distance)
    private var planeDistance: Float = 1       // camera→surface distance at anchor time
    private let planarCols = 41               // big centred grid; only the frontier renders
    private var planeReady = false

    /// Device roll (deg) from CoreMotion — drives the "hold still" level during the
    /// black capture pause (ARKit is paused then, so it can't provide it).
    var roll = 0.0
    // MARK: Hold-still drift (capture pause). ARKit is paused during the still, so
    // translation comes from integrating CoreMotion user-acceleration — drifty over long
    // spans but plenty accurate across the ~1s capture window to show gross movement and
    // veto a frame the user pulled away. Exceeding the limits cancels the frame and drops
    // back to AR; the cell stays on the frontier so it recaptures on re-aim (auto or manual).
    var captureDriftCM = SIMD2<Double>(0, 0)   // device-frame x/y drift, cm
    var captureTiltDeg = 0.0                    // attitude delta from the capture baseline
    /// Drift mapped into the capture orientation's SCREEN axes (x right, y down, cm) —
    /// the bubble must follow the phone's real motion in landscape too.
    var captureDriftScreenCM: SIMD2<Double> {
        let d = captureDriftCM
        switch interfaceOrientation {
        case .landscapeLeft:      return SIMD2(d.y, d.x)
        case .landscapeRight:     return SIMD2(-d.y, -d.x)
        case .portraitUpsideDown: return SIMD2(-d.x, d.y)
        default:                  return SIMD2(d.x, -d.y)   // portrait
        }
    }
    nonisolated static let driftLimitCM = 3.0
    nonisolated static let tiltLimitDeg = 5.0

    // MARK: Pivot-drift coaching (whole session, ARKit-tracked — distinct from the
    // CoreMotion hold-still drift above, which only covers the ~1 s capture pause).
    /// Camera distance from the pivot anchor (cm), updated every AR frame in pivot mode.
    var pivotDriftCM = 0.0
    /// Unit direction the user should MOVE to return to the pivot, in current-orientation
    /// screen axes (x right, y down). Zero when the offset is along the view axis.
    var pivotDriftScreenDir = SIMD2<Double>(0, 0)
    /// Coaching appears past the soft limit; past the hard limit auto-capture pauses so
    /// parallax isn't silently baked into the frames (manual shutter still works).
    nonisolated static let pivotDriftSoftCM = 8.0
    nonisolated static let pivotDriftHardCM = 20.0
    /// True when the drift coaching UI should show (pivot capture in progress, drifted).
    var pivotDriftActive: Bool {
        started && !usesPlane && !isGuide && pivotDriftCM > Self.pivotDriftSoftCM
    }

    // MARK: Scene-derived drift budget
    //
    // THE FIXED 8/20 cm LIMITS ABOVE ARE SCENE-BLIND, AND DRIFT IS NOT.
    // Parallax between two viewpoints separated by baseline b, at subject depth d,
    // seen through a lens of focal f pixels, is f·b/d pixels. Depth is in the
    // denominator, so the SAME drift is invisible or ruinous depending purely on how
    // close the nearest thing is. At f = 5376 px (48 MP still), 8 cm of drift gives:
    //
    //     nearest 50 m (landscape) →   8.6 px   invisible, yet the old limit nagged
    //     nearest 15 m             →    29 px   marginal
    //     nearest  3 m (a fence)   →   143 px   ruinous, yet the old limit allowed it
    //
    // The field report that started this — "I moved less than 9 cm, it should not
    // affect it this badly" — is that third row: 9 cm against a 3 m retaining wall is
    // ~161 px of misalignment, which no rotation-only warp can undo, because the two
    // frames genuinely saw different sides of the object. The capture was already lost
    // before the stitcher ran, and the app said almost nothing because 9 cm is barely
    // past a threshold tuned for landscapes.
    //
    // So the budget is derived instead of assumed. ARKit already carries scene depth
    // (frameSemantics.sceneDepth is enabled in makeConfig), which is the missing term.
    //
    // The target is expressed as a FRACTION of frame width, not a pixel count, so it
    // means the same thing on every sensor and at every output size: f/W is the focal
    // in widths, and the whole expression is resolution-free.
    /// Parallax we're willing to accept at a seam, as a fraction of frame width.
    /// 0.25 % ≈ 20 px on a 48 MP still — about where the seam finder stops being able
    /// to route disagreement out of the blend and it starts reading as a visible step.
    nonisolated static let acceptableParallaxFrac = 0.0025
    /// Focal length in pixels ÷ image width, from the AR camera intrinsics. Unitless
    /// ("focal in widths"), so it transfers to the still camera without knowing its
    /// resolution. ~0.67 for the main lens; 0 until the first frame arrives.
    var focalPerWidth = 0.0
    /// Robust near depth of the scene in metres — the 5th percentile of the LiDAR
    /// depth map, held as a running minimum across the capture. Percentile rather than
    /// true minimum so one noisy pixel (or a passing hand) can't collapse the budget.
    /// `nil` until measured, or on devices with no scene depth.
    var nearestDepthM: Double?
    /// How far the stance may drift before parallax exceeds `acceptableParallaxFrac`,
    /// for the scene actually in front of the camera. Falls back to the old fixed soft
    /// limit when depth is unavailable, so non-LiDAR devices behave exactly as before.
    var pivotDriftBudgetCM: Double {
        guard let d = nearestDepthM, d > 0.2, focalPerWidth > 0 else { return Self.pivotDriftSoftCM }
        return 100.0 * d * Self.acceptableParallaxFrac / focalPerWidth
    }
    /// Estimated seam misalignment at the current drift, in pixels of a stitched frame
    /// `width` px across. This is the number the user is actually looking at.
    func pivotParallaxPx(frameWidth: Double) -> Double? {
        guard let d = nearestDepthM, d > 0.2, focalPerWidth > 0 else { return nil }
        return focalPerWidth * frameWidth * (pivotDriftCM / 100.0) / d
    }
    /// True when the scene is close enough that the honest budget is tighter than the
    /// fixed limit — i.e. when showing the budget tells the user something new.
    var pivotBudgetIsBinding: Bool {
        nearestDepthM != nil && pivotDriftBudgetCM < Self.pivotDriftSoftCM
    }

    /// Pivot grid overlap between adjacent cells. Was 0.5; 0.62 shrinks the angular step
    /// to ~0.38×FOV (portrait yaw ≈ 21° instead of ~28°, ~1.4× the frames for the same
    /// sweep). Denser cells mean adjacent frames are captured closer together in time
    /// and stance, so each seam hides LESS translation parallax — the dominant remaining
    /// stitch artifact on close objects — and every seam has more overlap to route
    /// around what parallax remains.
    nonisolated static let pivotGridOverlap = 0.62
    private var driftBaseline: CMAttitude?
    /// Translation dead-reckoning for the hold-still window. ZUPT-based — see
    /// DriftIntegrator; stillness can no longer accumulate phantom centimeters
    /// (the 2.1.1 "moved too much while rock-still" first-capture cancels).
    private var drift = DriftIntegrator()
    private var lastMotionT: TimeInterval = 0
    private var captureCancelled = false
    /// Movement veto only applies from shutter to photo-in-hand — once the still (or
    /// bracket) has been captured, moving is harmless (e.g. during the HDR fuse).
    private var holdStillActive = false
    /// Generation counter: bumped per capture AND on a movement-cancel, so stale
    /// settle timers / photo completions from a cancelled frame are discarded.
    private var captureGen = 0
    /// True when auto-capture should be firing but isn't (on-target but not steady), so
    /// the UI can nudge the user to tap the shutter manually.
    var suggestManualShutter = false
    private var onTargetFrames = 0
    /// nil on a Mac (Designed-for-iPad): the CoreMotion shim must never be
    /// instantiated there — see `MotionGate` (2026-06-12 tab-switch crash).
    private let motion = MotionGate.makeMotionManager()

    // Projected overlay (view coords), recomputed every frame.
    var activeRing: CGPoint?
    var frontierPoints: [(id: Int, point: CGPoint)] = []
    var capturedPoints: [(frame: ARCapturedFrame, point: CGPoint)] = []
    // Seeded from the active window scene's screen (UIScreen.main is deprecated
    // in iOS 26). The hosting ARCaptureView overwrites this with the real view
    // bounds as soon as it lays out, so this is only the pre-layout placeholder.
    var viewportSize: CGSize = ARCaptureController.initialViewportSize()

    private static func initialViewportSize() -> CGSize {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.screen.bounds.size ?? .zero
    }
    /// Live interface orientation (kept in sync by the hosting view). Before capture starts
    /// the grid/projection follow this so the preview is correct in any orientation.
    var interfaceOrientation: UIInterfaceOrientation = .portrait
    /// The orientation the capture is locked to — frozen the moment the user starts so the
    /// world grid keeps a consistent cell spacing (landscape needs more rows than portrait).
    private var captureOrientation: UIInterfaceOrientation = .portrait

    // World frame anchored at the start.
    private var centerPos = simd_float3(0, 0, 0)
    private var hFwd0 = simd_float3(0, 0, -1)   // horizontal start forward (azimuth 0)
    private var hRight0 = simd_float3(1, 0, 0)
    private let worldUp = simd_float3(0, 1, 0)
    private let radius: Float = 4
    private var planBuilt = false

    private var capturing = false
    private var cooldown = 0
    private var prevForward = simd_float3(0, 0, -1)
    private var angularSpeed: Float = 0          // radians/frame of the camera axis
    private var blurAttempts: [Int: Int] = [:]
    private let maxBlurAttempts = 3
    private var sceneBaseline = 0.0
    private let toleranceRad = Float(8 * Double.pi / 180)   // ~8° on-target window

    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    static func captureDiag(_ msg: String) {
        guard let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("capture-diag.log") else { return }
        let line = "\(Date().formatted(date: .omitted, time: .standard)) \(msg)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8) ?? Data()); try? h.close()
        } else { try? line.data(using: .utf8)?.write(to: url) }
    }

    private func persistManifest() {
        PendingCaptureStore.save(captures.map {
            .init(cellID: $0.cellID, file: $0.url.lastPathComponent, yaw: $0.yaw, pitch: $0.pitch,
                  bracketFiles: $0.brackets?.map(\.lastPathComponent),
                  camera: $0.camera.map(PendingCaptureStore.StoredCamera.init))
        })
    }

    // MARK: - Capture-time camera state

    /// ARKit camera state sampled at the instant the shutter fires, before the session is
    /// paused for the AVCapture still. `ARFrame.camera.transform`/`.intrinsics` describe
    /// the camera's NATIVE (landscape) image; the delivered still's own pixel dimensions
    /// and EXIF orientation finish the job in `finishHybridCapture`.
    private struct CameraSnapshot {
        var rotation: simd_float3x3     // OpenCV camera→world, native-image basis
        var intrinsics: CaptureCameraGeometry.PinholeIntrinsics
    }
    private var pendingCameraSnapshot: CameraSnapshot?

    /// Unit "down" in the ARKit world frame. `makeConfig` runs `worldAlignment = .gravity`,
    /// which DEFINES world +Y as the up vector opposing gravity — so down is exactly
    /// (0, −1, 0), in the very same world frame `camera.transform` maps into. (`SourceCamera`
    /// requires gravity and rotation to share a frame; converting the camera basis, as
    /// `CaptureCameraGeometry` does, leaves the world basis untouched, so they still do.)
    private static let arWorldDown = SIMD3<Float>(0, -1, 0)

    private static func cameraSnapshot(of frame: ARFrame) -> CameraSnapshot {
        let res = frame.camera.imageResolution
        return CameraSnapshot(
            rotation: CaptureCameraGeometry.openCVRotation(fromARKitTransform: frame.camera.transform),
            intrinsics: .init(matrix: frame.camera.intrinsics,
                              referenceSize: SIMD2(Float(res.width), Float(res.height))))
    }

    // MARK: - Lifecycle

    private func makeConfig() -> ARWorldTrackingConfiguration {
        let config = ARWorldTrackingConfiguration()
        config.worldAlignment = .gravity            // +Y = up, so pitch is gravity-referenced
        config.isAutoFocusEnabled = true            // continuous AF — never gets stuck
        config.planeDetection = [.horizontal, .vertical]   // for Planar mode's surface raycast
        // LiDAR depth backs up the raycast: ARKit never estimates ceiling planes and is
        // unreliable on plain walls, so Planar mode anchors from the measured depth at the
        // screen centre when the raycast comes up empty — any of the 6 directions works.
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        // Keep the LIVE video stream at a standard (≈4K) format so the camera daemon's
        // continuous buffers stay small — the recommended high-res VIDEO format streamed
        // ~48MP buffers and jetsam-killed the app. High resolution comes instead from
        // captureHighResolutionFrame at the moment of capture (a one-shot high-res still,
        // released right after encoding). Plus the session is paused when the tab leaves.
        if let best = ARWorldTrackingConfiguration.supportedVideoFormats
            .filter({ Int($0.imageResolution.width * $0.imageResolution.height) <= 9_000_000 })
            .max(by: { $0.imageResolution.width * $0.imageResolution.height
                     < $1.imageResolution.width * $1.imageResolution.height }) {
            config.videoFormat = best
        }
        return config
    }

    func start() {
        frameAutoSaver.drain()   // finish any saves a previous run left behind
        // Hard capability gate: on a Mac running the iOS app Designed-for-iPad
        // there's no rear camera and no world tracking, yet start() still ran on
        // every switch INTO the Capture tab (the unsupported-AR placeholder only
        // changed the view). That ran an unsupported ARKit configuration AND —
        // the actual macOS QA crash, 2026-06-11 .ips — start/stop-churned
        // CoreMotion, whose Mac shim (`UINSVirtualMotionDevice`) over-resumes a
        // dispatch object in dealloc: "BUG IN CLIENT OF LIBDISPATCH" SIGTRAP on
        // tab switches. No AR support → start nothing (session, AVCapture,
        // CoreMotion); the view shows its "not available on Mac" state instead.
        guard Self.isSupported else { return }
        loadPhotoResolutions()
        let config = makeConfig()
        session.delegate = self
        session.delegateQueue = .main
        // Only reset the world the FIRST time. On a later resume (e.g. coming back to the
        // Capture tab) run without reset so the existing anchors keep their place instead
        // of shifting to a new tracking origin.
        session.run(config, options: hasRunOnce ? [] : [.resetTracking, .removeExistingAnchors])
        arConfig = config
        hasRunOnce = true
        running = true
        if let motion, motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive {
            motion.deviceMotionUpdateInterval = 1.0 / 60.0   // 60 Hz for usable drift integration
            motion.startDeviceMotionUpdates(to: .main) { [weak self] m, _ in
                guard let self, let m else { return }
                // `roll` only shows on the hold-still overlay — writing it at 60 Hz the rest
                // of the time re-rendered the whole view tree (Observation notifies on every
                // write) and kept eating the Settings sheet's Picker taps.
                if self.capturing || self.flash {
                    self.roll = self.rollDegrees(m.gravity, self.interfaceOrientation)
                }
                self.updateDrift(m)
            }
        }
    }
    /// Screen-space roll (deg) of gravity for the capture orientation, so the "hold still"
    /// level reads 0 when the phone is held flat in whichever way it's being used.
    private func rollDegrees(_ g: CMAcceleration, _ o: UIInterfaceOrientation) -> Double {
        // Interface .landscapeLeft = device top to the RIGHT → gravity sits on +x when
        // level; .landscapeRight = top LEFT → gravity on −x. (The old signs put the level
        // point at ±180°, so the bar swung wildly in landscape.)
        switch o {
        case .landscapeLeft:      return atan2(-g.y, g.x) * 180 / .pi
        case .landscapeRight:     return atan2(g.y, -g.x) * 180 / .pi
        case .portraitUpsideDown: return atan2(-g.x, g.y) * 180 / .pi
        default:                  return atan2(g.x, -g.y) * 180 / .pi   // portrait
        }
    }
    private var hasRunOnce = false
    private var pendingRestoreIDs: [Int]?    // captured cells to re-mark after the plan rebuilds
    private var worldSaveCounter = 0
    private var depthSampleCounter = 0

    /// Resume world tracking after a hybrid AVCapture still (no reset → anchors persist).
    private func resumeAR() {
        guard let config = arConfig else { start(); return }
        session.run(config, options: [])
        running = true
    }

    // MARK: - Resumable session (ARWorldMap + frame-of-reference)

    /// True when a previous live session can be re-entered (anchors + frames + world map).
    var canResume: Bool { !started && PendingCaptureStore.hasResumableSession }

    private func arr(_ v: simd_float3) -> [Float] { [v.x, v.y, v.z] }
    private func vec(_ a: [Float]) -> simd_float3 { a.count == 3 ? simd_float3(a[0], a[1], a[2]) : .zero }

    /// Snapshot the world map + frame-of-reference so the session can be re-entered later.
    /// Must run while tracking (called periodically during capture + on backgrounding).
    func persistSession() {
        guard started, !captures.isEmpty else { return }
        PendingCaptureStore.saveState(.init(
            mode: captureMode == .planar ? "planar" : "pivot",
            center: arr(centerPos), hFwd0: arr(hFwd0), hRight0: arr(hRight0),
            planeOrigin: arr(planeOrigin), planeNormal: arr(planeNormal),
            planeU: arr(planeU), planeV: arr(planeV),
            planeSpacing: planeSpacing, planeDistance: planeDistance))
        session.getCurrentWorldMap { map, _ in
            guard let map,
                  let data = try? NSKeyedArchiver.archivedData(withRootObject: map, requiringSecureCoding: true)
            else { return }
            try? data.write(to: PendingCaptureStore.worldMapURL)
        }
    }

    /// Re-enter the saved session: relocalize into the saved world map and restore the
    /// frame-of-reference + captured frames so the overlay lines up and you can continue.
    func resumeSession() {
        guard Self.isSupported else { return }   // no ARKit (e.g. Mac D4iPad) → never run the session
        guard let state = PendingCaptureStore.loadState(),
              let data = try? Data(contentsOf: PendingCaptureStore.worldMapURL),
              let map = try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: data) else { return }
        captureMode = state.mode == "planar" ? .planar : .pivot
        centerPos = vec(state.center); hFwd0 = vec(state.hFwd0); hRight0 = vec(state.hRight0)
        planeOrigin = vec(state.planeOrigin); planeNormal = vec(state.planeNormal)
        planeU = vec(state.planeU); planeV = vec(state.planeV)
        planeSpacing = state.planeSpacing; planeDistance = state.planeDistance
        planeReady = (captureMode == .planar)
        let d = PendingCaptureStore.dir
        captures = PendingCaptureStore.entries().map { e in
            let url = d.appendingPathComponent(e.file)
            return ARCapturedFrame(cellID: e.cellID, url: url, yaw: e.yaw, pitch: e.pitch,
                                   thumbnail: PlatformImage.downsampled(contentsOf: url, maxPixel: 240),
                                   brackets: e.bracketFiles.map { $0.map(d.appendingPathComponent) },
                                   camera: e.camera?.sourceCamera)
        }
        pendingRestoreIDs = captures.map(\.cellID)
        planBuilt = false   // buildPlan rebuilds the matching plan; the IDs re-mark after it
        started = true
        let config = makeConfig()
        config.initialWorldMap = map
        session.delegate = self; session.delegateQueue = .main
        session.run(config, options: [.resetTracking, .removeExistingAnchors])
        arConfig = config; hasRunOnce = true; running = true
        statusText = "Relocalizing — pan around your space so it lines up…"
    }

    /// Discard a resumable session and start clean.
    func discardSession() { PendingCaptureStore.clear(); reset() }

    func stop() { session.pause(); avcam.stop(); motion?.stopDeviceMotionUpdates(); running = false }

    static var isSupported: Bool { ARWorldTrackingConfiguration.isSupported }

    // MARK: - Shutter

    func shutterTapped() { started ? captureManually() : startCapture() }

    /// First tap: anchor the world frame here and capture the start cell.
    func startCapture() {
        guard let frame = session.currentFrame, !started, trackingNormal else { return }
        if usesPlane {
            guard setupPlane(frame) else {
                statusText = "No surface yet — move a little so it can be detected."; return
            }
            started = true
            PendingCaptureStore.clear()
            let centreID = (planarCols / 2) * guidance.plan.columns + (planarCols / 2)
            if let c = target(centreID) { capture(cell: c) }   // guide → checks the cell off
            return
        }
        started = true
        PendingCaptureStore.clear()   // a fresh session replaces any recoverable one
        anchorWorld(to: frame)
        let elevation = startElevationDegrees(frame)
        if let c = guidance.nextTarget(yaw: 0, pitch: elevation, contiguous: false) {
            capture(cell: c)
        }
    }

    /// Manual shutter — snap to the aimed cell when its ring is near the crosshair;
    /// otherwise take a FREE capture at the current pose (a synthetic cell), so frames
    /// aimed off-grid aren't mis-associated with a neighbouring target's direction.
    func captureManually() {
        guard let frame = session.currentFrame, !capturing else { return }
        if !started { startCapture(); return }
        if let id = aimTargetID, let c = target(id), let ring = activeRing {
            let centre = CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2)
            if hypot(ring.x - centre.x, ring.y - centre.y) < 80 { capture(cell: c); return }
        }
        // Rig Guide check-offs only make sense ON the grid — ignore off-grid taps.
        if isGuide { return }
        let fwd = forward(of: frame)
        let yawDeg = atan2(Double(simd_dot(fwd, hRight0)), Double(simd_dot(fwd, hFwd0))) * 180 / .pi
        let pitchDeg = asin(max(-1, min(1, Double(simd_dot(fwd, worldUp))))) * 180 / .pi
        capture(cell: CapturePlan.Target(id: freeCellID, yawDegrees: yawDeg, pitchDegrees: pitchDeg))
        freeCellID += 1
    }
    /// IDs for off-grid manual captures — far above any plan cell, so `markCaptured`
    /// is a no-op for the frontier and grid lookups simply miss.
    private var freeCellID = 1_000_000

    // MARK: Post-capture re-anchor. Pausing ARKit for the still and resuming can land with
    // a small yaw jump (relocalization), which shifted the whole grid left/right after each
    // capture and made later targets unreachable. The user is holding on the captured cell
    // through the pause (the drift veto enforces it), so once tracking settles we measure
    // the azimuth gap between "where the camera points" and "where the captured cell should
    // be" and rotate the anchor frame to close it — grid, dots, and history move together.
    /// Camera forward at the instant the still began. The AR azimuth difference at the
    /// first resumed frame mixes the tracker's relocalization jump with any REAL pan the
    /// user made during the blind window (photo-in-hand → tracking-normal) — CoreMotion
    /// below separates the two.
    private var preCaptureForward: simd_float3?
    /// Gyro-integrated azimuth pan (deg, AR-azimuth sign convention) at the shutter.
    /// The motion manager never pauses through the camera handback, so the integral's
    /// growth since this snapshot is the user's TRUE pan. Unlike an attitude-matrix
    /// yaw (whose reference-frame convention is ambiguous — a wrong reading made the
    /// correction EAT real pan and drag the guide along with the user), the integral
    /// uses only device-frame vectors: dAz = dot(rotationRate, ĝ_down)·dt, both from
    /// the same CMDeviceMotion sample. No reference frame, no sign calibration.
    private var preCaptureGyroAz: Double?
    /// Running ∫ dot(ω, ĝ_down) dt in degrees — the camera's azimuth change per the
    /// gyro. Grows without bound (only differences are used; drift ≈ 0.01°/s of
    /// fused-gyro bias is negligible over a 2 s settle window).
    private var gyroAzIntegralDeg: Double = 0

    static func wrapDeg(_ d: Double) -> Double {
        (d + 540).truncatingRemainder(dividingBy: 360) - 180
    }

    /// How much anchor rotation the current settle window has already applied — the
    /// measured jump (azimuth delta − true pan) is basis-invariant, so each frame we
    /// apply only the residual against this running total.
    private var realignApplied: Double = 0
    /// Frames left in the post-resume settle window (~2 s at 60 fps). ARKit can keep
    /// re-snapping well after the first tracking-normal frame — a one-shot correction
    /// left a visible transient (guide shifts, then snaps back much later). During
    /// the window the error is nulled EVERY frame, normal tracking or not, so the
    /// guide stays glued to content through the whole relocalization.
    private var realignFramesRemaining = 0

    private func applyRealignIfNeeded(_ fwd: simd_float3) {
        guard let pre = preCaptureForward else { return }
        guard captureMode == .pivot, started else {
            preCaptureForward = nil; preCaptureGyroAz = nil; realignFramesRemaining = 0; return
        }
        let azPre = atan2(Double(simd_dot(pre, hRight0)), Double(simd_dot(pre, hFwd0))) * 180 / .pi
        let azCur = atan2(Double(simd_dot(fwd, hRight0)), Double(simd_dot(fwd, hFwd0))) * 180 / .pi
        let d = Self.wrapDeg(azCur - azPre)
        if let preGyro = preCaptureGyroAz {
            // Gyro-referenced settle window: the integral's growth since the shutter
            // is the user's true pan (deterministic device-frame math); what remains
            // of the AR delta is purely the tracker's cumulative relocalization jump.
            // Null the residual continuously until the window expires.
            if realignFramesRemaining == 0 { realignFramesRemaining = 120; realignApplied = 0 }
            let pan = gyroAzIntegralDeg - preGyro
            let jump = Self.wrapDeg(d - pan)
            let residual = Self.wrapDeg(jump - realignApplied)
            if abs(residual) > 0.5, abs(jump) < 175 {     // ±180 is ambiguous
                rotateAnchor(byDegrees: residual)
                realignApplied += residual
            }
            realignFramesRemaining -= 1
            if realignFramesRemaining <= 0 {
                preCaptureForward = nil; preCaptureGyroAz = nil
            }
        } else {
            // No gyro snapshot (motion not yet delivering): conservative one-shot
            // rule (first normal frame; sub-degree = noise; huge = might be real pan).
            guard trackingNormal else { return }
            preCaptureForward = nil
            guard abs(d) > 0.8, abs(d) < 60 else { return }
            rotateAnchor(byDegrees: d)
        }
    }

    private func rotateAnchor(byDegrees deg: Double) {
        let r = Float(deg * .pi / 180)
        hFwd0 = simd_normalize(cos(r) * hFwd0 + sin(r) * hRight0)
        hRight0 = simd_normalize(simd_cross(hFwd0, worldUp))
    }

    func redo(_ frameID: UUID) {
        guard let i = captures.firstIndex(where: { $0.id == frameID }) else { return }
        let f = captures.remove(at: i)
        try? FileManager.default.removeItem(at: f.url)
        f.brackets?.forEach { try? FileManager.default.removeItem(at: $0) }
        guidance.unmarkCaptured(f.cellID)
        persistManifest()
        statusText = "Removed — re-aim to recapture."
    }

    func reset() {
        captures.removeAll()
        PendingCaptureStore.clear()
        guidance = CaptureGuidance(plan: guidance.plan)
        started = false
        planBuilt = false; planeReady = false; tooClose = false   // rebuild for the active mode
        blurAttempts.removeAll()
        aimTargetID = nil; onTargetNow = false; preCaptureForward = nil
        activeRing = nil; frontierPoints = []; capturedPoints = []
        pivotDriftCM = 0; pivotDriftScreenDir = .zero
        nearestDepthM = nil; depthSampleCounter = 0   // budget is per-capture, per-scene
        guideCells.removeAll(); guideCount = 0; guideCapturedPoints = []
        statusText = captureMode == .planar ? "Point at the surface to detect it"
            : (isGuide ? "Pan slowly to start tracking, then anchor your start point"
                       : "Move the phone slowly to start tracking")
    }

    // MARK: - World frame helpers

    private func anchorWorld(to frame: ARFrame) {
        let t = frame.camera.transform
        centerPos = simd_make_float3(t.columns.3)
        let f = forward(of: frame)
        let horiz = f - simd_dot(f, worldUp) * worldUp
        hFwd0 = simd_length(horiz) > 1e-4 ? simd_normalize(horiz) : simd_float3(0, 0, -1)
        hRight0 = simd_normalize(simd_cross(hFwd0, worldUp))
    }

    /// Camera look direction (−Z of the transform) in world space.
    private func forward(of frame: ARFrame) -> simd_float3 {
        simd_normalize(-simd_make_float3(frame.camera.transform.columns.2))
    }

    private func startElevationDegrees(_ frame: ARFrame) -> Double {
        Double(asin(max(-1, min(1, simd_dot(forward(of: frame), worldUp)))) * 180 / .pi)
    }

    /// World direction of a grid cell: azimuth = yaw (from start), elevation = pitch.
    private func worldDir(yaw: Double, pitch: Double) -> simd_float3 {
        let y = Float(yaw * .pi / 180), p = Float(pitch * .pi / 180)
        let horiz = cos(y) * hFwd0 + sin(y) * hRight0          // yaw around gravity
        return cos(p) * horiz + sin(p) * worldUp               // pitch toward up
    }

    private func nearestFrontier(to fwd: simd_float3) -> (cell: CapturePlan.Target, angle: Float)? {
        guidance.frontierTargets()
            .map { ($0, acos(max(-1, min(1, simd_dot(fwd, worldDir(yaw: $0.yawDegrees, pitch: $0.pitchDegrees)))))) }
            .min { $0.1 < $1.1 }
            .map { (cell: $0.0, angle: $0.1) }
    }

    func setCaptureMode(_ m: Mode) {
        guard m != captureMode else { return }
        captureMode = m            // commit the selection synchronously so the segmented Picker flips on the first tap
        // Defer the heavy reset (disk I/O via PendingCaptureStore.clear + plan teardown) off the
        // binding setter — running it inline starved the touch-driven selection commit, so the
        // mode segment only switched after several taps.
        Task { @MainActor in self.reset() }
    }

    /// Switch the Rig Guide between pivot (sphere grid) and planar (surface grid) styles.
    func setGuidePlanar(_ on: Bool) {
        guard on != guidePlanar else { return }
        guidePlanar = on
        Task { @MainActor in self.reset() }   // rebuild the plan for the new style, off the tap path
    }

    /// Re-space the Rig Guide grid after a focal / sensor / overlap / orientation change —
    /// rebuilds on the next frame (clears any in-progress check-offs since the grid moves).
    func rebuildGuidePlan() {
        guard isGuide else { return }
        guideCells.removeAll(); guideCount = 0; guideCapturedPoints = []
        guidance = CaptureGuidance(plan: guidance.plan)
        planBuilt = false
    }

    /// Field of view (deg) implied by the current Rig Guide lens + sensor — for the UI.
    var guideFOV: (h: Double, v: Double) {
        let (w, h) = guideSensor == .custom ? (guideSensorCustomW, guideSensorCustomH) : guideSensor.dimensionsMM
        return fieldOfView(focalMM: guideFocalMM, sensorWMM: w, sensorHMM: h)
    }

    /// Camera world position.
    private func position(of frame: ARFrame) -> simd_float3 { simd_make_float3(frame.camera.transform.columns.3) }

    /// World position of a grid cell. Pivot: a point on the sphere around you. Planar: a
    /// point on the detected surface, laid out on the plane's U/V axes from the anchor.
    private func cellWorldPos(_ cell: CapturePlan.Target) -> simd_float3 {
        if usesPlane {
            let cols = guidance.plan.columns
            let c = cell.id % cols, r = cell.id / cols
            let du = Float(c - planarCols / 2) * planeSpacing
            let dv = Float(r - planarCols / 2) * planeSpacing
            return planeOrigin + planeU * du + planeV * dv
        }
        return centerPos + worldDir(yaw: cell.yawDegrees, pitch: cell.pitchDegrees) * radius
    }

    /// Measured depth (metres) at the centre of the LiDAR depth map, if available.
    /// Robust NEAR depth of the whole scene, in metres — the 5th percentile of the
    /// LiDAR depth map over a coarse grid.
    ///
    /// Percentile, not `min`: a single dropout, a speck of sensor noise or the user's
    /// own thumb at the lens edge would otherwise collapse the drift budget to nothing.
    /// The 5th percentile keeps the genuinely-closest surface while ignoring outliers.
    ///
    /// The ~5 m ceiling of LiDAR is not a limitation here, it is the useful range: the
    /// budget only tightens for CLOSE subjects, and anything the sensor can't reach is
    /// far enough that parallax is small and the fixed limit is already appropriate.
    private func nearSceneDepth(_ frame: ARFrame) -> Float? {
        guard let depth = (frame.smoothedSceneDepth ?? frame.sceneDepth)?.depthMap,
              CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32 else { return nil }
        CVPixelBufferLockBaseAddress(depth, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depth, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(depth) else { return nil }
        let w = CVPixelBufferGetWidth(depth), h = CVPixelBufferGetHeight(depth)
        let stride = CVPixelBufferGetBytesPerRow(depth)
        var samples: [Float] = []
        samples.reserveCapacity((w / 4 + 1) * (h / 4 + 1))
        for y in Swift.stride(from: 0, to: h, by: 4) {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: Float32.self)
            for x in Swift.stride(from: 0, to: w, by: 4) {
                let d = row[x]
                if d.isFinite, d > 0.2, d < 8 { samples.append(d) }
            }
        }
        guard samples.count >= 32 else { return nil }
        samples.sort()
        return samples[samples.count / 20]
    }

    private func centreSceneDepth(_ frame: ARFrame) -> Float? {
        guard let depth = (frame.smoothedSceneDepth ?? frame.sceneDepth)?.depthMap,
              CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32 else { return nil }
        CVPixelBufferLockBaseAddress(depth, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depth, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(depth) else { return nil }
        let w = CVPixelBufferGetWidth(depth), h = CVPixelBufferGetHeight(depth)
        let stride = CVPixelBufferGetBytesPerRow(depth)
        let row = base.advanced(by: (h / 2) * stride).assumingMemoryBound(to: Float32.self)
        let d = row[w / 2]
        return d.isFinite && d > 0.05 && d < 20 ? d : nil
    }

    /// On the first planar capture, anchor the surface the camera is pointed at to set
    /// the plane frame (origin, normal, in-plane U/V axes) and the metric cell spacing
    /// from the lens FOV × distance. Tries, in order: an ARKit plane raycast (floors,
    /// tables, textured walls), the LiDAR depth at the screen centre (ceilings, plain
    /// walls — ARKit never estimates ceiling planes), then a fixed 0.6 m fallback, so a
    /// surface in ANY of the 6 directions can be captured. Returns false only pre-tracking.
    private func setupPlane(_ frame: ARFrame) -> Bool {
        let centre = CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2)
        let camPos = position(of: frame)
        let hitPos: simd_float3
        let query = frame.raycastQuery(from: centre, allowing: .estimatedPlane, alignment: .any)
        if let hit = session.raycast(query).first {
            hitPos = simd_make_float3(hit.worldTransform.columns.3)
        } else if let d = centreSceneDepth(frame) {
            hitPos = camPos + forward(of: frame) * d
        } else {
            hitPos = camPos + forward(of: frame) * 0.6
        }
        planeDistance = max(0.1, simd_distance(hitPos, camPos))
        planeOrigin = hitPos
        // Normal points back toward the camera (we only need it to build in-plane axes).
        planeNormal = simd_normalize(camPos - hitPos)
        var u = simd_cross(worldUp, planeNormal)            // in-plane "horizontal"
        if simd_length(u) < 1e-3 {                          // surface ⟂ gravity (floor/ceiling)
            let camRight = simd_normalize(simd_make_float3(frame.camera.transform.columns.0))
            u = simd_cross(camRight, planeNormal)
        }
        planeU = simd_normalize(u)
        planeV = simd_normalize(simd_cross(planeNormal, planeU))
        // Footprint on the surface = 2·d·tan(fov/2). Phone capture spaces cells with ~50%
        // overlap; the planar Rig Guide uses the operator's EXTERNAL lens FOV (the rig's
        // camera does the shooting) and the configured overlap.
        let hfovRad: Float
        var overlapKeep: Float = 0.5
        if isGuide {
            hfovRad = Float(min(guideFOV.h, guideFOV.v) * .pi / 180)
            overlapKeep = Float(max(0.2, 1 - guideOverlap))
        } else {
            // Use the SHORT-axis FOV: cells are spaced on a square grid, so the spacing
            // must fit the narrow side of the still no matter how the phone is held —
            // the long-axis FOV (~67°) overspaced portrait captures (~50° across the
            // screen) and the frames ended up barely overlapping.
            let res = frame.camera.imageResolution
            let h = 2 * atan(Float(res.width) / (2 * frame.camera.intrinsics.columns.0.x))
            let v = 2 * atan(Float(res.height) / (2 * frame.camera.intrinsics.columns.1.y))
            hfovRad = min(h, v)
        }
        let footprint = 2 * planeDistance * tan(hfovRad / 2)
        planeSpacing = max(0.03, footprint * overlapKeep)
        planeReady = true
        return true
    }

    // MARK: - Per-frame update (ARSessionDelegate, on main)

    private func handle(_ frame: ARFrame) {
        // While the Settings sheet is up, skip the per-frame work entirely. Every mutation of
        // an @Observable property notifies even when the value is unchanged, so the 60 Hz
        // frame handler was re-rendering the whole view tree (sheet included) every frame and
        // starving the Picker's taps — the "mode takes many taps to switch" bug.
        if settingsOpen { return }
        // Until the user starts, track the live orientation so the grid (and projected dots)
        // match how they're holding the phone; rebuild the plan when it flips. Once started,
        // captureOrientation is frozen so the cell spacing doesn't shift mid-capture.
        if !started, captureOrientation != interfaceOrientation {
            captureOrientation = interfaceOrientation
            planBuilt = false
        }
        if !planBuilt {
            buildPlan(from: frame); planBuilt = true
            // Re-mark restored captures once the (deterministic) plan exists.
            if let ids = pendingRestoreIDs { ids.forEach { guidance.markCaptured($0) }; pendingRestoreIDs = nil }
        }
        trackingNormal = { if case .normal = frame.camera.trackingState { return true } else { return false } }()

        let fwd = forward(of: frame)
        applyRealignIfNeeded(fwd)
        angularSpeed = acos(max(-1, min(1, simd_dot(fwd, prevForward))))
        prevForward = fwd
        if cooldown > 0 { cooldown -= 1 }

        guard started else {
            let idle: String
            if captureMode == .planar {
                idle = trackingNormal ? "Point at the surface, then tap the shutter to start"
                                      : "Move the phone slowly to detect the surface"
            } else {
                idle = trackingNormal ? "Tap the shutter to start" : "Move the phone slowly to start tracking"
            }
            // Only write on change — identical re-assignments still notify Observation and
            // would re-render the HUD every frame while idle.
            if statusText != idle { statusText = idle }
            if activeRing != nil { activeRing = nil }
            if !frontierPoints.isEmpty { frontierPoints = [] }
            if !capturedPoints.isEmpty { capturedPoints = [] }
            return
        }
        // Periodically snapshot the world map + state so a relaunch can resume here.
        worldSaveCounter += 1
        if !captures.isEmpty, worldSaveCounter % 180 == 0 { persistSession() }

        if usesPlane { handlePlanar(frame); return }

        // Pivot-drift coaching: every frame of a pivot capture should share ONE optical
        // centre. Stance drift between frames becomes translation the rotation-only
        // stitch model cannot represent — measured at 17–51 px of seam misalignment per
        // ~20 cm of drift on a room-scale canvas (the "sheared edges" field reports).
        // ARKit tracks the camera's world position continuously, so coach the user back
        // toward the anchor instead of silently baking parallax into the capture.
        if !isGuide {
            let d = position(of: frame) - centerPos
            pivotDriftCM = Double(simd_length(d)) * 100

            // Scene-derived drift budget. The focal is read every frame (cheap, and it
            // changes if the lens switches); depth is sampled every 15th frame because
            // it means locking and walking a pixel buffer, and the near depth of a room
            // does not change at 60 Hz. Held as a running MINIMUM over the capture: the
            // budget must reflect the closest thing any frame will see, not whatever
            // happens to be in front of the camera at the end of the sweep.
            let res = frame.camera.imageResolution.width
            if res > 0 { focalPerWidth = Double(frame.camera.intrinsics[0][0]) / Double(res) }
            depthSampleCounter += 1
            if depthSampleCounter % 15 == 0, let near = nearSceneDepth(frame) {
                nearestDepthM = min(nearestDepthM ?? .greatestFiniteMagnitude, Double(near))
            }

            // Direction the USER should move, in current-orientation screen axes
            // (x right, y down) — viewMatrix applies the interface rotation for us.
            let vm = frame.camera.viewMatrix(for: interfaceOrientation)
            let back = vm * simd_float4(-d, 0)
            let mag = simd_length(SIMD2(back.x, back.y))
            pivotDriftScreenDir = mag > 1e-4 ? SIMD2(Double(back.x / mag), Double(-back.y / mag)) : .zero
        }

        // Project captured frames + frontier dots; pick the active (nearest) frontier.
        capturedPoints = captures.compactMap { f in
            project(centerPos + worldDir(yaw: f.yaw, pitch: f.pitch) * radius, frame: frame).map { (f, $0) }
        }
        // Guide mode keeps no frames — project its checked-off cells for green confirm dots.
        guideCapturedPoints = isGuide ? guideCells.compactMap { g in
            project(centerPos + worldDir(yaw: g.yaw, pitch: g.pitch) * radius, frame: frame).map { (g.id, $0) }
        } : []
        let active = nearestFrontier(to: fwd)   // hysteresis below
        var activeID = aimTargetID
        if let a = active {
            if let cur = aimTargetID,
               let curCell = guidance.frontierTargets().first(where: { $0.id == cur }) {
                let curAng = acos(max(-1, min(1, simd_dot(fwd, worldDir(yaw: curCell.yawDegrees, pitch: curCell.pitchDegrees)))))
                activeID = (a.cell.id != cur && a.angle < curAng * 0.85) ? a.cell.id : cur
            } else { activeID = a.cell.id }
        } else { activeID = nil }
        aimTargetID = activeID

        var fronts: [(id: Int, point: CGPoint)] = []
        for t in guidance.frontierTargets() where t.id != activeID {
            if let p = project(centerPos + worldDir(yaw: t.yawDegrees, pitch: t.pitchDegrees) * radius, frame: frame) {
                fronts.append((t.id, p))
            }
        }
        frontierPoints = fronts

        if let id = activeID, let cell = guidance.frontierTargets().first(where: { $0.id == id }) {
            let dir = worldDir(yaw: cell.yawDegrees, pitch: cell.pitchDegrees)
            let ang = acos(max(-1, min(1, simd_dot(fwd, dir))))
            activeRing = project(centerPos + dir * radius, frame: frame)
            // On-target when the purple ring sits ON the white centre crosshair (the
            // intuitive "engulf" alignment), gated by the angle so it can't fire behind.
            let centre = CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2)
            let nearCentre = activeRing.map {
                hypot($0.x - centre.x, $0.y - centre.y) < 30   // purple ring inside the white guide ("engulf")
            } ?? false
            onTargetNow = nearCentre && ang < toleranceRad
            let steady = angularSpeed < 0.02   // ~1.1°/frame
            // On a dot but not firing for a while (never settling) → nudge to shoot manually.
            onTargetFrames = onTargetNow ? onTargetFrames + 1 : 0
            suggestManualShutter = onTargetNow && !steady && cooldown == 0 && onTargetFrames > 45
            let driftBlocked = !isGuide && pivotDriftCM > Self.pivotDriftHardCM
            statusText = driftBlocked
                ? "Paused — step back to your start point"
                : onTargetNow
                    ? (isGuide ? "On target — shoot your camera, then tap ✓"
                               : (steady ? "Hold steady…" : (suggestManualShutter ? "Hold still, or tap the shutter" : "Slow down to lock")))
                    : (isGuide ? "Pan / tilt to a purple dot" : "Aim at a purple dot")
            // Guide mode never auto-fires — the operator confirms each shot manually.
            // Past the hard drift limit auto-capture pauses: frames taken that far
            // off-pivot carry parallax no stitch can hide. Manual shutter still fires
            // (the operator may be dodging furniture deliberately).
            if onTargetNow, steady, autoCapture, cooldown == 0, !capturing, !isGuide, !driftBlocked { capture(cell: cell) }
        } else {
            onTargetNow = false; activeRing = nil; suggestManualShutter = false; onTargetFrames = 0
            statusText = guidance.frontierTargets().isEmpty ? "Tap Stitch when done" : "Aim at a purple dot"
        }
    }

    private func target(_ id: Int) -> CapturePlan.Target? { guidance.plan.targets.first { $0.id == id } }

    /// Planar per-frame update: cells are points on the detected surface; the user slides
    /// the camera so each cell crosses the centre crosshair. Warns when too close.
    private func handlePlanar(_ frame: ARFrame) {
        let camPos = position(of: frame)
        let d = abs(simd_dot(camPos - planeOrigin, planeNormal))   // camera→surface distance
        tooClose = d < 0.22 || d < planeDistance * 0.45

        let centre = CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2)
        func screenDist(_ cell: CapturePlan.Target) -> CGFloat {
            guard let p = project(cellWorldPos(cell), frame: frame) else { return .greatestFiniteMagnitude }
            return hypot(p.x - centre.x, p.y - centre.y)
        }
        capturedPoints = captures.compactMap { f in
            target(f.cellID).flatMap { project(cellWorldPos($0), frame: frame) }.map { (f, $0) }
        }
        // Planar Rig Guide keeps no frames — project its checked-off cells for green dots.
        guideCapturedPoints = isGuide ? guideCells.compactMap { g in
            target(g.id).flatMap { project(cellWorldPos($0), frame: frame) }.map { (g.id, $0) }
        } : []
        let frontier = guidance.frontierTargets()
        let nearest = frontier.min { screenDist($0) < screenDist($1) }
        var activeID = aimTargetID
        if let a = nearest {
            if let cur = aimTargetID, let curCell = frontier.first(where: { $0.id == cur }) {
                activeID = (a.id != cur && screenDist(a) < screenDist(curCell) * 0.85) ? a.id : cur
            } else { activeID = a.id }
        } else { activeID = nil }
        aimTargetID = activeID
        frontierPoints = frontier.filter { $0.id != activeID }.compactMap { c in
            project(cellWorldPos(c), frame: frame).map { (id: c.id, point: $0) }
        }
        if let id = activeID, let cell = frontier.first(where: { $0.id == id }) {
            activeRing = project(cellWorldPos(cell), frame: frame)
            let nearCentre = activeRing.map {
                hypot($0.x - centre.x, $0.y - centre.y) < 30   // purple ring inside the white guide ("engulf")
            } ?? false
            onTargetNow = nearCentre && !tooClose
            let steady = angularSpeed < 0.02
            onTargetFrames = onTargetNow ? onTargetFrames + 1 : 0
            suggestManualShutter = onTargetNow && !steady && cooldown == 0 && onTargetFrames > 45
            statusText = tooClose ? "Too close — back away from the surface"
                : onTargetNow ? (isGuide ? "On target — shoot your camera, then tap ✓"
                                         : (steady ? "Hold steady…" : "Slow down to lock"))
                : "Slide over a purple dot"
            // Guide never auto-fires — the operator confirms each rig shot manually.
            if onTargetNow, steady, autoCapture, cooldown == 0, !capturing, !isGuide { capture(cell: cell) }
        } else {
            onTargetNow = false; activeRing = nil; suggestManualShutter = false
            statusText = frontier.isEmpty ? "Tap Stitch when done" : "Slide over a purple dot"
        }
    }

    private func buildPlan(from frame: ARFrame) {
        if usesPlane {
            // A large centred metric grid; cells map to surface positions in cellWorldPos.
            // Used by Planar mode AND the planar Rig Guide (whose spacing comes from the
            // external lens FOV in setupPlane).
            guidance = CaptureGuidance(plan: CapturePlan(planarGrid: planarCols, rows: planarCols))
            return
        }
        if captureMode == .guide {
            // Pro mode: the grid is sized to the operator's *external* lens, not the phone.
            let (w, h) = guideSensor == .custom ? (guideSensorCustomW, guideSensorCustomH)
                                                : guideSensor.dimensionsMM
            let (hf, vf) = fieldOfView(focalMM: guideFocalMM, sensorWMM: w, sensorHMM: h)
            // Landscape: horizontal step = wide (sensor W) FOV; portrait swaps the axes.
            let screenH = guideLandscape ? hf : vf
            let screenV = guideLandscape ? vf : hf
            guidance = CaptureGuidance(plan: CapturePlan(geometry: .rotational, projection: .spherical,
                                                         horizontalFOV: max(3, screenH), verticalFOV: max(3, screenV),
                                                         horizontalSweep: 360, verticalSweep: 140,
                                                         overlap: guideOverlap))
            return
        }
        let intr = frame.camera.intrinsics
        let res = frame.camera.imageResolution
        let fx = intr.columns.0.x, fy = intr.columns.1.y
        let hfov = Double(2 * atan(Float(res.width) / (2 * fx)) * 180 / .pi)    // sensor landscape H
        let vfov = Double(2 * atan(Float(res.height) / (2 * fy)) * 180 / .pi)   // sensor landscape V
        // The sensor FOV is fixed; which axis maps to screen-horizontal vs -vertical depends
        // on how the phone is held. Portrait: screen-horizontal spans the sensor's *vertical*
        // FOV (narrow) and screen-vertical spans the *horizontal* FOV (wide). Landscape is the
        // reverse — a wider horizontal step but a narrower vertical step, so the grid grows
        // extra rows.
        let portrait = captureOrientation.isPortrait
        let screenHFOV = portrait ? vfov : hfov
        let screenVFOV = portrait ? hfov : vfov
        guidance = CaptureGuidance(plan: CapturePlan(geometry: .rotational, projection: .spherical,
                                                     horizontalFOV: max(20, screenHFOV), verticalFOV: max(20, screenVFOV),
                                                     horizontalSweep: 360, verticalSweep: 140,
                                                     overlap: Self.pivotGridOverlap))
    }

    /// World point → view-space screen point, or nil if it's behind the camera/off-screen.
    private func project(_ p: simd_float3, frame: ARFrame) -> CGPoint? {
        // LIVE orientation: the plan/grid stays frozen to captureOrientation, but the
        // screen mapping must follow the screen — projecting with the frozen orientation
        // after the user rotates the phone offsets every dot (the ring could sit near a
        // target left-right yet never reach it).
        let o = interfaceOrientation
        let view = frame.camera.viewMatrix(for: o)
        let cs = view * simd_float4(p, 1)
        guard cs.z < 0 else { return nil }   // ARKit camera looks down −Z → in front
        let pt = frame.camera.projectPoint(p, orientation: o, viewportSize: viewportSize)
        guard pt.x.isFinite, pt.y.isFinite,
              pt.x > -viewportSize.width, pt.x < viewportSize.width * 2,
              pt.y > -viewportSize.height, pt.y < viewportSize.height * 2 else { return nil }
        return pt
    }

    // MARK: - Capture

    func selectLens(_ lens: CameraLens) {
        guard lens != currentLens else { return }
        currentLens = lens
        avConfigured = false   // reconfigure AVCapture with the new lens on the next still
        avcam.stop()
    }

    /// Populate the still-resolution choices (12 / 24 / 48 MP …) from the back wide camera;
    /// default to the maximum. Unions across ALL the device's formats — no single format
    /// lists every dimension (on some devices the 48 MP format omits 24 MP, which lives on
    /// other formats); CameraSession picks a matching format at capture time.
    func loadPhotoResolutions() {
        guard photoResolutions.isEmpty else { return }
        guard #available(iOS 16.0, *),
              let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else { return }
        // Only true photo sizes (4:3, ≥ 10 MP) — video formats also list small dimensions.
        let dims = dev.formats.flatMap(\.supportedMaxPhotoDimensions).filter {
            Int($0.width) * Int($0.height) >= 10_000_000
                && abs(Double($0.width) / Double($0.height) - 4.0 / 3.0) < 0.05
        }
        var seen = Set<Int>(); var opts: [PhotoResolutionOption] = []
        for d in dims.sorted(by: { Int($0.width) * Int($0.height) > Int($1.width) * Int($1.height) }) {
            let o = PhotoResolutionOption(width: Int(d.width), height: Int(d.height))
            if seen.insert(Int(o.megapixels.rounded())).inserted { opts.append(o) }
        }
        photoResolutions = opts
        if selectedResolution == nil { selectedResolution = opts.first }   // max by default
    }

    /// Choose the still resolution for subsequent captures.
    func selectResolution(_ r: PhotoResolutionOption) {
        selectedResolution = r
        avcam.setPreferredDimension((w: r.width, h: r.height))
        avConfigured = false   // re-apply on the next still
        avcam.stop()
    }

    /// Rig Guide: mark a grid cell as shot (operator fired their own camera), grow the
    /// frontier and drop a green confirm dot. No phone capture; cooldown debounces taps.
    private func checkOffGuideCell(_ cell: CapturePlan.Target) {
        guard !guideCells.contains(where: { $0.id == cell.id }) else { return }
        guidance.markCaptured(cell.id)
        guideCells.append((cell.id, cell.yawDegrees, cell.pitchDegrees))
        guideCount = guideCells.count
        cooldown = 18
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        statusText = guidance.frontierTargets().isEmpty ? "All cells captured ✓" : "Checked off — aim at the next dot"
    }

    // MARK: - Hold-still drift (during the capture pause)

    /// Dead-reckon translation (DriftIntegrator, ZUPT-based) and attitude delta while a
    /// capture is in flight; reset between captures. Cancels the frame when genuine
    /// translation or tilt exceeds the limits.
    private func updateDrift(_ m: CMDeviceMotion) {
        // Gyro azimuth integral — runs on EVERY motion sample so it survives the
        // ARKit pause. Rotating the device by +φ about world-up moves the camera
        // azimuth by −φ, and ω = φ̇·û, so dAz = dot(ω, ĝ_down)·dt with both
        // vectors in DEVICE coordinates straight off this sample. Deterministic:
        // no attitude reference frame, no handedness guess, nothing to calibrate.
        let g = m.gravity
        let gLen = (g.x * g.x + g.y * g.y + g.z * g.z).squareRoot()
        if gLen > 1e-6 {
            let dtG = min(0.1, max(0, m.timestamp - lastMotionT))
            let dotWG = (m.rotationRate.x * g.x + m.rotationRate.y * g.y + m.rotationRate.z * g.z) / gLen
            gyroAzIntegralDeg += dotWG * dtG * 180 / .pi
        }
        guard capturing, holdStillActive else {
            driftBaseline = nil; drift = DriftIntegrator()
            if !capturing {   // keep the last reading on screen during the HDR fuse
                if captureDriftCM != .zero { captureDriftCM = .zero }
                if captureTiltDeg != 0 { captureTiltDeg = 0 }
            }
            lastMotionT = m.timestamp
            return
        }
        guard let base = driftBaseline else {
            driftBaseline = m.attitude; lastMotionT = m.timestamp; return
        }
        let dt = min(0.1, max(0, m.timestamp - lastMotionT)); lastMotionT = m.timestamp
        let raw = SIMD3(m.userAcceleration.x, m.userAcceleration.y, m.userAcceleration.z) * 9.81
        drift.ingest(acceleration: raw, dt: dt)
        captureDriftCM = SIMD2(drift.position.x, drift.position.y) * 100
        let att = m.attitude
        att.multiply(byInverseOf: base)
        captureTiltDeg = 2 * acos(min(1, abs(att.quaternion.w))) * 180 / .pi
        if !captureCancelled,
           simd_length(drift.position) * 100 > Self.driftLimitCM || captureTiltDeg > Self.tiltLimitDeg {
            cancelCaptureForMovement()
        }
    }

    /// The user moved past the hold-still limits mid-capture: discard the frame, resume AR,
    /// and leave the cell on the frontier so it recaptures on re-aim (auto or manual).
    private func cancelCaptureForMovement() {
        captureCancelled = true
        holdStillActive = false
        captureGen &+= 1            // stale settle timers / photo completions bail out
        pendingCameraSnapshot = nil // the pose it described is no longer the one shot
        avcam.stop { [weak self] in Task { @MainActor in self?.resumeAR() } }
        Task { try? await Task.sleep(nanoseconds: 220_000_000); flash = false }
        capturing = false
        cooldown = 20
        lastWasBlurry = false
        // If the discarded frame was the START frame, nothing is captured yet, so the
        // frontier is empty and the shutter would have no target — re-arm the start state
        // so the next shutter tap re-anchors and begins again (no Reset needed).
        if captures.isEmpty, guideCells.isEmpty {
            started = false
            statusText = "Moved too much — tap the shutter to start again."
        } else {
            statusText = "Moved too much — frame discarded. Re-aim and it'll recapture."
        }
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    // MARK: - Capture (ARKit pauses → AVCapture full-res still → ARKit resumes)

    private func capture(cell: CapturePlan.Target) {
        guard !capturing else { return }
        // Rig Guide mode: no phone capture — just check the cell off (the operator shoots
        // their own rig) and advance the frontier. No ARKit pause / flash / blur gate.
        if isGuide { checkOffGuideCell(cell); return }
        capturing = true
        captureGen &+= 1; captureCancelled = false; holdStillActive = true   // fresh hold-still window
        // Sample the camera BEFORE `session.pause()` — ARKit stops publishing frames for
        // the duration of the AVCapture still, so this is the last measurement available.
        // The hold-still veto (≤3 cm, ≤5°) is what makes it a fair stand-in for the pose
        // at the moment the shutter actually resolves ~0.3–0.85 s later.
        pendingCameraSnapshot = session.currentFrame.map(Self.cameraSnapshot(of:))
        if captureMode == .pivot {
            preCaptureForward = session.currentFrame.map(forward(of:))
            preCaptureGyroAz = gyroAzIntegralDeg
            realignFramesRemaining = 0; realignApplied = 0   // fresh settle window
        }
        flash = true                       // flash stays up until ARKit is back (masks the swap)
        let cellID = cell.id, yaw = cell.yawDegrees, pitch = cell.pitchDegrees
        session.pause()                    // free the camera for AVCapture
        let settle = avConfigured ? 0.30 : 0.85   // first still waits for AF/AE to converge
        if avConfigured {
            avcam.resume { [weak self] in
                Task { @MainActor in self?.hybridGrab(cellID: cellID, yaw: yaw, pitch: pitch, settle: settle) }
            }
        } else {
            avcam.configure(preferred: currentLens.deviceType,
                            candidates: CameraLens.allCases.map(\.deviceType)) { [weak self] present, _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.avConfigured = true
                    let lenses = CameraLens.allCases.filter { present.contains($0.deviceType) }
                    self.availableLenses = lenses.isEmpty ? [.wide] : lenses
                    self.hybridGrab(cellID: cellID, yaw: yaw, pitch: pitch, settle: settle)
                }
            }
        }
    }

    private func hybridGrab(cellID: Int, yaw: Double, pitch: Double, settle: Double) {
        let gen = captureGen
        DispatchQueue.main.asyncAfter(deadline: .now() + settle) { [weak self] in
            guard let self, gen == self.captureGen else { return }   // cancelled for movement
            if self.settingsLocked {
                // HDR steps exposureTargetBias per shot — that's an AE offset, so exposure
                // must stay AUTO; lock focus + white balance only.
                self.hdrMode == .off ? self.avcam.lockForPanorama() : self.avcam.lockFocusWhiteBalanceOnly()
            }
            if self.hdrMode != .off {
                // Sequential full-res stills (bracketed capture caps at video resolution).
                self.avcam.captureSequentialBracket(targetID: cellID, biases: self.hdrMode.biases) { [weak self] datas, _ in
                    Task { @MainActor in
                        guard let self, gen == self.captureGen else { return }
                        await self.finishBracketCapture(datas: datas, cellID: cellID, yaw: yaw, pitch: pitch)
                    }
                }
            } else {
                self.avcam.capture(targetID: cellID) { [weak self] data, _ in
                    Task { @MainActor in
                        guard let self, gen == self.captureGen else { return }
                        self.finishHybridCapture(data: data, cellID: cellID, yaw: yaw, pitch: pitch)
                    }
                }
            }
        }
    }

    /// HDR path: keep the RAW bracket frames (EXIF intact). The stitcher composes each
    /// exposure layer with the same geometry and fuses the canvases at the end — no
    /// per-frame pre-fusing (which stripped EXIF and broke registration's focal prior).
    private func finishBracketCapture(datas: [Data], cellID: Int, yaw: Double, pitch: Double) async {
        guard datas.count >= 2 else {
            finishHybridCapture(data: datas.first, cellID: cellID, yaw: yaw, pitch: pitch); return
        }
        finishHybridCapture(data: datas[datas.count / 2], cellID: cellID, yaw: yaw, pitch: pitch,
                            brackets: datas)
    }

    private func finishHybridCapture(data: Data?, cellID: Int, yaw: Double, pitch: Double,
                                     brackets: [Data]? = nil) {
        holdStillActive = false
        // Release the camera, then resume AR only once the format restore has completed —
        // ARKit's reconfigure crashes if it races our handback (observed twice on device).
        avcam.stop { [weak self] in Task { @MainActor in self?.resumeAR() } }
        // Fade back from black only once the AR feed is live again (not a frozen frame).
        Task { try? await Task.sleep(nanoseconds: 350_000_000); flash = false }
        defer { capturing = false }
        // Downsampled decode for the blur check — a full 48 MP develop (especially of a
        // ProRAW DNG) would stall the capture pause for seconds; sharpness is relative
        // to the session baseline, so the scale just needs to be consistent.
        let thumbOpts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                          kCGImageSourceCreateThumbnailWithTransform: true,
                                          kCGImageSourceThumbnailMaxPixelSize: 1536]
        guard let data, let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else {
            statusText = "Capture failed — try again."; return
        }
        let sharp = BlurDetector.sharpness(of: cg)
        sceneBaseline = sceneBaseline == 0 ? sharp : sceneBaseline * 0.7 + sharp * 0.3
        let ok = FrameQuality.confidence(sharpness: sharp, baseline: sceneBaseline).isAcceptable
        if !ok {
            let n = (blurAttempts[cellID] ?? 0) + 1
            if n < maxBlurAttempts { blurAttempts[cellID] = n; lastWasBlurry = true; cooldown = 12
                statusText = "Soft — re-aiming (\(n)/\(maxBlurAttempts))…"; return }
        }
        blurAttempts[cellID] = nil
        lastWasBlurry = !ok
        cooldown = 14
        // Crash-surviving capture trace: actual delivered dimensions vs the configuration —
        // pullable off-device (Documents/capture-diag.log) to pin resolution problems.
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let pw = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let ph = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
        // EXIF orientation matters as much as the dimensions: PanoKit decodes sources with
        // the orientation BAKED IN, so the camera we describe must be the one for the
        // DISPLAYED image, not the stored buffer.
        let exifOrientation = (props?[kCGImagePropertyOrientation] as? UInt32) ?? 1
        // Build the measured camera for this frame. The AR intrinsics refer to the (much
        // smaller, sometimes differently-shaped) video stream, so they are rescaled onto
        // the still's own pixel dimensions and then turned into the display orientation.
        let snapshot = pendingCameraSnapshot
        pendingCameraSnapshot = nil
        var measuredCamera: SourceCamera?
        if let snapshot, pw > 0, ph > 0 {
            measuredCamera = CaptureCameraGeometry.sourceCamera(
                openCVCameraToWorld: snapshot.rotation,
                intrinsics: snapshot.intrinsics,
                storedPixelSize: SIMD2(Float(pw), Float(ph)),
                exifOrientation: exifOrientation,
                gravity: Self.arWorldDown,
                // No lens profile is available on this path: camera-calibration-data
                // delivery (the only source of `lensDistortionLookupTable`) requires a
                // virtual/dual-camera capture, and every lens here is a physical device.
                // nil means "unknown", which lets the engine estimate k1 itself; inventing
                // coefficients would be worse than measuring none.
                radialDistortion: nil)
        }
        Self.captureDiag("cell=\(cellID) \(pw)x\(ph) exif=\(exifOrientation) "
            + "arRef=\(snapshot.map { "\(Int($0.intrinsics.size.x))x\(Int($0.intrinsics.size.y))" } ?? "none") "
            + "cam=\(measuredCamera != nil) bytes=\(data.count) raw=\(rawCapture) hdr=\(hdrMode.rawValue) [\(avcam.lastConfigSummary)]")
        // The AVCapture file already carries correct EXIF orientation — save the bytes.
        // Extension from the ACTUAL container (a silent ProRAW fallback delivers HEIC —
        // never name those .dng again).
        let ext: String = {
            guard let t = CGImageSourceGetType(src) as String? else { return "heic" }
            if t == "com.adobe.raw-image" || t.hasSuffix(".dng") { return "dng" }
            return UTType(t)?.preferredFilenameExtension ?? "heic"
        }()
        let url: URL, bracketURLs: [URL]?
        do { (url, bracketURLs) = try PendingCaptureStore.writeFrame(data, brackets: brackets, cellID: cellID, ext: ext) }
        catch { statusText = "Couldn't save the frame."; return }
        let thumb = PlatformImage.downsampled(contentsOf: url, maxPixel: 240)
        captures.append(ARCapturedFrame(cellID: cellID, url: url, yaw: yaw, pitch: pitch,
                                        thumbnail: thumb, brackets: bracketURLs,
                                        camera: measuredCamera))
        guidance.markCaptured(cellID)
        persistManifest()   // durable → recoverable after a relaunch
        // Every exposure of an HDR cell (the registration frame is one of them).
        if autoSaveFrames { frameAutoSaver.enqueue(bracketURLs ?? [url]) }
        statusText = "Captured \(captures.count) — keep going, or tap Stitch."
    }
}

extension ARCaptureController: ARSessionDelegate {
    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        MainActor.assumeIsolated { self.handle(frame) }
    }
}
#endif
