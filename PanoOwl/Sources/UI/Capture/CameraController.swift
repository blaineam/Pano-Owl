import SwiftUI
import AVFoundation
import CoreMotion
import CoreLocation
import ImageIO
import simd
import PanoCore
import PanoCapture

/// Owns the AVFoundation capture session on its OWN serial queue, completely off
/// the main actor. (Running `AVCaptureSession` configuration from main-actor code
/// dispatched to a background queue traps on real devices under Swift 6 — this
/// keeps all session work non-isolated and only hands plain values back to the UI.)
final class CameraSession: NSObject, @unchecked Sendable {
    let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "owl.capture.session")
    private var device: AVCaptureDevice?
    private var delegates: [PhotoDelegate] = []
    /// Operator-chosen still resolution (nil = capture at the sensor maximum). Applied as
    /// `photoOutput.maxPhotoDimensions` per shot so the user can pick e.g. 12/24/48 MP.
    private var preferredDimension: (w: Int, h: Int)?
    /// Capture Apple ProRAW DNGs instead of HEIC (true sensor data, ~75 MB per 48 MP frame).
    private var rawCapture = false
    /// Last applied configuration, for the capture diagnostics log (best-effort read).
    private(set) var lastConfigSummary = ""
    /// The format the camera carried when WE acquired it (i.e. ARKit's video format).
    /// Restored before handing the camera back — leaving our 48 MP photo format active
    /// crashes ARKit's own reconfigure (observed: NSException in ARImageSensor →
    /// setMaxPhotoDimensions on resume).
    private var externalFormat: AVCaptureDevice.Format?


    func setRAWCapture(_ on: Bool) { queue.async { [self] in rawCapture = on } }

    /// Still settings honouring the RAW toggle + chosen resolution. ProRAW falls back to
    /// HEIC silently when the device/lens doesn't support it.
    private func makeStillSettings() -> AVCapturePhotoSettings {
        let s: AVCapturePhotoSettings
        if rawCapture, #available(iOS 14.3, *), photoOutput.isAppleProRAWEnabled,
           let fmt = photoOutput.availableRawPhotoPixelFormatTypes
               .first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }) {
            // ProRAW REQUIRES a processed companion format — a RAW-only request silently
            // degrades to a ~10 MP video-res JPEG (observed on device). The delegate keeps
            // the DNG and drops the HEVC companion.
            s = AVCapturePhotoSettings(rawPixelFormatType: fmt,
                                       processedFormat: [AVVideoCodecKey: AVVideoCodecType.hevc])
        } else {
            s = AVCapturePhotoSettings()
        }
        s.photoQualityPrioritization = .quality
        if #available(iOS 16.0, *) { s.maxPhotoDimensions = photoOutput.maxPhotoDimensions }
        return s
    }

    /// Still resolutions this camera can produce, largest first — for a capture-menu
    /// picker (12/24/48 MP …). Unions across ALL formats (no single format lists every
    /// size); applyMaxPhotoDimensions switches format to honour the choice.
    func availablePhotoResolutions() -> [(w: Int, h: Int)] {
        guard #available(iOS 16.0, *) else { return [] }
        let dims = (device?.formats ?? []).flatMap(\.supportedMaxPhotoDimensions)
            .filter { Int($0.width) * Int($0.height) >= 10_000_000
                && abs(Double($0.width) / Double($0.height) - 4.0 / 3.0) < 0.05 }
            .map { (w: Int($0.width), h: Int($0.height)) }
        // De-dup by megapixel bucket and sort high→low.
        var seen = Set<Int>(); var out: [(w: Int, h: Int)] = []
        for d in dims.sorted(by: { $0.w * $0.h > $1.w * $1.h }) {
            let mp = Int((Double(d.w * d.h) / 1_000_000).rounded())
            if seen.insert(mp).inserted { out.append(d) }
        }
        return out
    }

    /// Choose the still resolution for subsequent captures (nil = sensor max). Re-applies
    /// immediately if the session is already configured.
    func setPreferredDimension(_ dim: (w: Int, h: Int)?) {
        queue.async { [self] in
            preferredDimension = dim
            if isConfigured { applyMaxPhotoDimensions() }
        }
    }

    /// Configure inputs/outputs and start running. `onReady` reports which lenses
    /// the device actually has + the active field of view. Invoked off-main.
    func configure(preferred: AVCaptureDevice.DeviceType,
                   candidates: [AVCaptureDevice.DeviceType],
                   onReady: @escaping @Sendable ([AVCaptureDevice.DeviceType], Double) -> Void) {
        queue.async { [self] in
            session.beginConfiguration()
            let present = AVCaptureDevice.DiscoverySession(
                deviceTypes: candidates, mediaType: .video, position: .back).devices.map(\.deviceType)
            if !addInput(preferred) { _ = addInput(.builtInWideAngleCamera) }
            externalFormat = device?.activeFormat   // ARKit's format — restored on stop()
            if session.canAddOutput(photoOutput) {
                session.addOutput(photoOutput)
                photoOutput.maxPhotoQualityPrioritization = .quality
            }
            // Drive the format ourselves so we can pick the 48MP one (the .photo preset
            // often binds a binned ~12MP format).
            session.sessionPreset = .inputPriority
            applyMaxPhotoDimensions()
            session.commitConfiguration()
            session.startRunning()
            applyMaxPhotoDimensions()   // re-assert on the RUNNING session (belt & braces)
            onReady(present, Double(device?.activeFormat.videoFieldOfView ?? 65))
        }
    }

    func selectLens(_ type: AVCaptureDevice.DeviceType,
                    onReady: @escaping @Sendable (Double) -> Void) {
        queue.async { [self] in
            session.beginConfiguration()
            if !addInput(type) { _ = addInput(.builtInWideAngleCamera) }
            applyMaxPhotoDimensions()
            session.commitConfiguration()
            onReady(Double(device?.activeFormat.videoFieldOfView ?? 65))
        }
    }

    /// Capture at the operator's chosen still resolution (or the sensor maximum) — and
    /// switch to a device FORMAT that actually supports that dimension. No single format
    /// lists every size (on some devices the 48 MP format omits 24 MP, which lives on other
    /// formats), so honouring e.g. 24 MP means changing format, not just maxPhotoDimensions.
    private func applyMaxPhotoDimensions() {
        guard #available(iOS 16.0, *), let dev = device else { return }
        func maxArea(_ f: AVCaptureDevice.Format) -> Int {
            f.supportedMaxPhotoDimensions.map { Int($0.width) * Int($0.height) }.max() ?? 0
        }
        func supports(_ f: AVCaptureDevice.Format, _ pref: (w: Int, h: Int)) -> Bool {
            f.supportedMaxPhotoDimensions.contains { Int($0.width) == pref.w && Int($0.height) == pref.h }
        }
        // Among the formats that can produce the preferred dimension, take the most capable
        // (highest max still). With no preference, the format with the sensor maximum — the
        // default/binned format caps photos at ~12MP.
        let want: AVCaptureDevice.Format?
        if let pref = preferredDimension {
            let candidates = dev.formats.filter { supports($0, pref) }
            want = candidates.contains(where: { $0 === dev.activeFormat }) ? nil
                 : candidates.max(by: { maxArea($0) < maxArea($1) })
        } else {
            want = dev.formats.max(by: { maxArea($0) < maxArea($1) })
        }
        if let want, want !== dev.activeFormat, (try? dev.lockForConfiguration()) != nil {
            dev.activeFormat = want
            dev.unlockForConfiguration()
        }
        // CRITICAL ORDER — these must follow the format switch and precede the dimension
        // assignment (toggling either invalidates previously-set photo dimensions):
        // 1) Deferred delivery OFF: with it on (the modern default), the immediately
        //    delivered photo is a ~12 MP PROXY and the full-res render arrives via a
        //    delegate callback we don't use — every "48 MP" frame was saved at proxy size.
        if #available(iOS 17.0, *), photoOutput.isAutoDeferredPhotoDeliverySupported {
            photoOutput.isAutoDeferredPhotoDeliveryEnabled = false
        }
        // 2) ProRAW ON now that the (48 MP-capable) format is active — enabling it right
        //    after addOutput, before the format switch, reported unsupported and the DNG
        //    toggle silently fell back to HEIC.
        if #available(iOS 14.3, *), photoOutput.isAppleProRAWSupported,
           !photoOutput.isAppleProRAWEnabled {
            photoOutput.isAppleProRAWEnabled = true
        }
        let supported = dev.activeFormat.supportedMaxPhotoDimensions
        // Honour the operator's chosen resolution if the active format supports it; else max.
        if let pref = preferredDimension,
           let match = supported.first(where: { Int($0.width) == pref.w && Int($0.height) == pref.h }) {
            photoOutput.maxPhotoDimensions = match
        } else if let maxDim = supported.max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }) {
            photoOutput.maxPhotoDimensions = maxDim
        }
        var proRAW = false
        if #available(iOS 14.3, *) { proRAW = photoOutput.isAppleProRAWEnabled }
        lastConfigSummary = "format=\(dev.activeFormat.formatDescription.dimensions.width)x\(dev.activeFormat.formatDescription.dimensions.height)" +
            " stillMax=\(photoOutput.maxPhotoDimensions.width)x\(photoOutput.maxPhotoDimensions.height) proRAW=\(proRAW)" +
            " pref=\(preferredDimension.map { "\($0.w)x\($0.h)" } ?? "nil")"
        print("CameraSession: \(lastConfigSummary)")
    }

    func capture(targetID: Int, onPhoto: @escaping @Sendable (Data?, Int) -> Void) {
        queue.async { [self] in
            guard session.isRunning, !session.inputs.isEmpty else { onPhoto(nil, targetID); return }
            let settings = makeStillSettings()
            let delegate = PhotoDelegate(targetID: targetID) { [weak self] data, tid in
                onPhoto(data, tid)
                guard let self else { return }
                self.queue.async { self.delegates.removeAll { $0.targetID == tid } }
            }
            delegates.append(delegate)
            photoOutput.capturePhoto(with: settings, delegate: delegate)
        }
    }

    /// True bracketed HDR is available on this device/lens.
    var supportsBracketing: Bool { photoOutput.maxBracketedCapturePhotoCount >= 3 }

    /// Sequential exposure-biased FULL-RESOLUTION bracket. AVCapturePhotoBracketSettings
    /// silently caps at the format's VIDEO resolution (16:9, ~10 MP — observed 4224×2376
    /// regardless of maxPhotoDimensions), so true 24/48 MP HDR takes N separate stills,
    /// stepping `exposureTargetBias` between shots. Needs AUTO exposure (bias is an AE
    /// offset); the bias is restored afterwards. Frames arrive dark→bright in bias order.
    func captureSequentialBracket(targetID: Int, biases: [Float],
                                  onPhotos: @escaping @Sendable ([Data], Int) -> Void) {
        queue.async { [self] in
            guard session.isRunning, !session.inputs.isEmpty, let dev = device, !biases.isEmpty else {
                onPhotos([], targetID); return
            }
            sequentialShot(dev: dev, targetID: targetID, biases: biases, index: 0, acc: [],
                           originalBias: dev.exposureTargetBias, onPhotos: onPhotos)
        }
    }

    private func sequentialShot(dev: AVCaptureDevice, targetID: Int, biases: [Float], index: Int,
                                acc: [Data], originalBias: Float,
                                onPhotos: @escaping @Sendable ([Data], Int) -> Void) {
        guard index < biases.count else {
            if (try? dev.lockForConfiguration()) != nil {
                dev.setExposureTargetBias(originalBias, completionHandler: nil)
                dev.unlockForConfiguration()
            }
            onPhotos(acc, targetID); return
        }
        let bias = max(dev.minExposureTargetBias, min(dev.maxExposureTargetBias, biases[index]))
        if (try? dev.lockForConfiguration()) != nil {
            dev.setExposureTargetBias(bias, completionHandler: nil)
            dev.unlockForConfiguration()
        }
        // Let AE converge on the new bias before the still.
        queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { onPhotos(acc, targetID); return }
            let settings = self.makeStillSettings()
            let delegate = PhotoDelegate(targetID: targetID) { [weak self] data, tid in
                guard let self else { onPhotos(acc, targetID); return }
                self.queue.async {
                    self.delegates.removeAll { $0.targetID == tid }
                    // Re-read the device from `self` (the same AVCaptureDevice we
                    // acquired) rather than capturing the non-Sendable `dev`
                    // parameter across the @Sendable delegate closure — all of
                    // this runs on the serial capture queue, so it is safe.
                    guard let dev = self.device else { onPhotos(acc, targetID); return }
                    self.sequentialShot(dev: dev, targetID: tid, biases: biases, index: index + 1,
                                        acc: data.map { acc + [$0] } ?? acc,
                                        originalBias: originalBias, onPhotos: onPhotos)
                }
            }
            self.delegates.append(delegate)
            self.photoOutput.capturePhoto(with: settings, delegate: delegate)
        }
    }

    /// HDR variant of `lockForPanorama`: focus + white balance lock, but exposure stays
    /// AUTO so the sequential bias bracket can step it.
    func lockFocusWhiteBalanceOnly() {
        queue.async { [self] in
            guard let dev = device, (try? dev.lockForConfiguration()) != nil else { return }
            if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }
            if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
            dev.unlockForConfiguration()
        }
    }

    /// Capture an exposure bracket (e.g. −2 / 0 / +2 EV) and return all frames once
    /// the set completes — fused later into one well-exposed HDR frame.
    func captureBracket(targetID: Int, biases: [Float], onPhotos: @escaping @Sendable ([Data], Int) -> Void) {
        queue.async { [self] in
            guard session.isRunning, !session.inputs.isEmpty, photoOutput.maxBracketedCapturePhotoCount >= biases.count else {
                onPhotos([], targetID); return
            }
            let exposures = biases.map { AVCaptureAutoExposureBracketedStillImageSettings.autoExposureSettings(exposureTargetBias: $0) }
            let fmt: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.hevc]
            let settings = AVCapturePhotoBracketSettings(
                rawPixelFormatType: 0, processedFormat: fmt, bracketedSettings: exposures)
            // Without this, brackets capture at the format DEFAULT (~12 MP) regardless of
            // the operator's 24/48 MP selection — single captures set it; brackets must too.
            if #available(iOS 16.0, *) { settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions }
            settings.isLensStabilizationEnabled = photoOutput.isLensStabilizationDuringBracketedCaptureSupported
            let delegate = BracketDelegate(targetID: targetID, expected: biases.count) { [weak self] datas, tid in
                onPhotos(datas, tid)
                guard let self else { return }
                self.queue.async { self.bracketDelegates.removeAll { $0.targetID == tid } }
            }
            bracketDelegates.append(delegate)
            photoOutput.capturePhoto(with: settings, delegate: delegate)
        }
    }
    private var bracketDelegates: [BracketDelegate] = []

    /// `done` fires AFTER the format restore + stop complete — resuming ARKit before the
    /// restore has executed reproduces its setMaxPhotoDimensions crash (the restore is
    /// queued; an immediate ARKit resume races it).
    func stop(_ done: (@Sendable () -> Void)? = nil) {
        queue.async { [self] in
            // Hand the camera back the way ARKit left it — its reconfigure throws if the
            // device wakes up on our 48 MP photo format.
            if let dev = device, let f = externalFormat, dev.activeFormat !== f,
               (try? dev.lockForConfiguration()) != nil {
                dev.activeFormat = f
                dev.unlockForConfiguration()
            }
            if session.isRunning { session.stopRunning() }
            done?()
        }
    }

    /// Restart an already-configured session (for the ARKit hybrid: AVCapture is
    /// started only for the brief moment of each still, then stopped).
    func resume(_ done: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            if !session.isRunning { session.startRunning() }
            externalFormat = device?.activeFormat   // ARKit's format — restored on stop()
            // CRITICAL: the physical camera is SHARED with ARKit, which sets its own
            // ~10 MP 16:9 video format whenever it has the camera. Without re-applying
            // ours on every re-acquire, only the session's FIRST capture is 48 MP and
            // every later still gets clamped to ARKit's format (observed on device:
            // 8064×6048 then 4224×2376 forever — including "ProRAW" frames).
            applyMaxPhotoDimensions()
            done()
        }
    }
    var isConfigured: Bool { !session.inputs.isEmpty }

    /// Lock exposure, white balance, and focus at their current (auto-metered)
    /// values so every frame of the pano matches — the single biggest win for
    /// reliable stitching. Call once the preview has settled.
    func lockForPanorama() {
        queue.async { [self] in
            guard let dev = device, (try? dev.lockForConfiguration()) != nil else { return }
            if dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
            if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }
            if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
            dev.unlockForConfiguration()
        }
    }

    /// Return to continuous auto (if the user unlocks).
    func unlockSettings() {
        queue.async { [self] in
            guard let dev = device, (try? dev.lockForConfiguration()) != nil else { return }
            if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { dev.whiteBalanceMode = .continuousAutoWhiteBalance }
            if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            dev.unlockForConfiguration()
        }
    }

    @discardableResult
    private func addInput(_ type: AVCaptureDevice.DeviceType) -> Bool {
        guard let dev = AVCaptureDevice.default(type, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: dev) else { return false }
        // Remove the existing video input FIRST. A session only accepts one video
        // input, so checking canAddInput while the old lens is still attached always
        // fails — which is why switching to 0.5×/Tele silently did nothing.
        let previous = session.inputs
        previous.forEach { session.removeInput($0) }
        if session.canAddInput(input) {
            session.addInput(input)
            device = dev
            return true
        }
        // Couldn't switch — restore whatever was attached before.
        previous.forEach { if session.canAddInput($0) { session.addInput($0) } }
        return false
    }
}

/// A captured panorama frame + where it was shot, for the spatial overlay/redo.
struct CapturedFrame: Identifiable {
    let id = UUID()
    let targetID: Int
    let url: URL
    let yaw: Double        // capture direction (degrees, relative to start)
    let pitch: Double
    /// The camera look direction in the world (reference) frame at the moment of
    /// capture. Placement projects THIS into the current view, so the thumbnail
    /// stays world-locked and gimbal-free (no drift when you tilt toward vertical).
    let worldDir: SIMD3<Double>
    let thumbnail: PlatformImage?
    /// Measured capture-time camera state, as far as this (non-AR) path can measure it:
    /// rotation + gravity from CoreMotion, focal/principal point from the lens' field of
    /// view. No lens distortion profile — see `CameraController.appendCapture`.
    var camera: SourceCamera? = nil
}

private final class PhotoDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    let targetID: Int
    private let completion: @Sendable (Data?, Int) -> Void
    private var rawData: Data?
    private var processedData: Data?
    init(targetID: Int, completion: @escaping @Sendable (Data?, Int) -> Void) {
        self.targetID = targetID; self.completion = completion
    }
    // ProRAW requests deliver TWO photos (DNG + processed companion) — collect both and
    // prefer the RAW; completing on the FIRST delivery returned whichever arrived first.
    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil else { return }
        if photo.isRawPhoto { rawData = photo.fileDataRepresentation() }
        else { processedData = photo.fileDataRepresentation() }
    }
    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        completion(rawData ?? processedData, targetID)
    }
}

/// Collects every frame of an exposure bracket, firing once the whole set arrives.
private final class BracketDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    let targetID: Int
    private let expected: Int
    private let completion: @Sendable ([Data], Int) -> Void
    private var datas: [Data] = []
    init(targetID: Int, expected: Int, completion: @escaping @Sendable ([Data], Int) -> Void) {
        self.targetID = targetID; self.expected = expected; self.completion = completion
    }
    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let d = photo.fileDataRepresentation() { datas.append(d) }
        if datas.count >= expected { completion(datas, targetID) }
    }
}

/// Motion-guided panorama capture: drives the `CameraSession`, tracks aim with
/// CoreMotion against a `CaptureGuidance` plan, auto-captures on target, rejects
/// blurry frames, and records GPS/heading. All UI state lives on the main actor.
@MainActor
@Observable
final class CameraController: NSObject {

    enum Lens: String, CaseIterable, Identifiable {
        case ultraWide = "0.5×", wide = "1×", telephoto = "Tele"
        var id: String { rawValue }
        var deviceType: AVCaptureDevice.DeviceType {
            switch self {
            case .ultraWide: return .builtInUltraWideCamera
            case .wide: return .builtInWideAngleCamera
            case .telephoto: return .builtInTelephotoCamera
            }
        }
    }

    /// Capture coverage: a single level row (most common — a horizontal pano you can
    /// end whenever, no full 360 required) or a full multi-row sphere.
    enum Shape: String, CaseIterable, Identifiable { case levelRow = "Level Row", sphere = "Sphere"; var id: String { rawValue } }

    /// How the camera moves: PIVOT in place (rotational → spherical pano, the snapping
    /// FOV grid guide) or SLIDE along a flat surface (translational → planar pano, e.g.
    /// a wall/overhead/ground; keep the phone parallel and pan steadily).
    enum CaptureMode: String, CaseIterable, Identifiable {
        case pivot = "Pivot", slide = "Slide"
        var id: String { rawValue }
    }
    var captureMode: CaptureMode = .pivot

    var authorized = false
    var running = false
    /// The user hasn't tapped the shutter yet. Before this: continuous autofocus, no
    /// guide shown. On first tap: lock focus/exposure, drop the first frame here, and
    /// the guide + auto-capture begin (anchored around that start position).
    var started = false
    var yaw = 0.0
    var pitch = 0.0
    var roll = 0.0                       // device roll (deg) — drives the level indicator
    var settingsLocked = true            // lock AE/AWB/focus at start for matched frames
    var shape: Shape = .levelRow
    var guidance = CaptureGuidance(plan: CapturePlan(geometry: .rotational, projection: .spherical,
                                                     horizontalFOV: 65, verticalFOV: 48, horizontalSweep: 360,
                                                     overlap: ARCaptureController.pivotGridOverlap))
    /// Captured frames with capture direction + thumbnail — drives the spatial
    /// (AR-style) overlay and per-frame redo. `capturedURLs` stays for the stitch flow.
    var captures: [CapturedFrame] = []
    var capturedURLs: [URL] { captures.map(\.url) }
    /// Measured cameras parallel to `capturedURLs`, or nil when none could be measured
    /// (no CoreMotion — e.g. a Mac — or no usable field of view for the active format).
    var capturedCameras: [SourceCamera?]? {
        let cams = captures.map(\.camera)
        return cams.contains(where: { $0 != nil }) ? cams : nil
    }
    /// Bracketed HDR capture (−2/0/+2 EV fused per frame).
    var hdrCapture = false
    var supportsBracketing: Bool { cam.supportsBracketing }
    /// Injected by the capture view (which owns the engine) to fuse a bracket → 1 frame.
    var fuseBracket: (@MainActor ([URL]) async -> URL?)?
    var currentLens: Lens = .wide
    var availableLenses: [Lens] = [.wide]
    var onTargetNow = false
    /// The target the reticle is currently guiding toward. Sticky (see `evaluate`)
    /// so it doesn't flip between neighbours when you're hovering near one.
    var aimTargetID: Int?
    var aimTarget: CapturePlan.Target? {
        aimTargetID.flatMap { id in guidance.plan.targets.first { $0.id == id } }
    }
    /// Auto-capture when you hold steady on a target. Can be turned off to shoot
    /// every frame manually with the shutter.
    var autoCapture = true
    /// Current pan speed (deg/frame) — used to gate auto-capture to steady aim.
    var angularSpeed = 0.0
    var lastWasBlurry = false
    var statusText = "Pan slowly to the highlighted target"
    var heading: Double?
    var coordinate: CLLocationCoordinate2D?
    var altitude: Double?

    var session: AVCaptureSession { cam.session }

    private let cam = CameraSession()
    /// nil on a Mac (Designed-for-iPad): the CoreMotion shim must never be
    /// instantiated there — see `MotionGate` (2026-06-12 tab-switch crash).
    private let motion = MotionGate.makeMotionManager()
    private let location = CLLocationManager()
    private var startYaw: Double?
    /// Live device→world rotation (from CoreMotion attitude), the start rotation, and
    /// the start heading azimuth — the basis for gimbal-free 3D overlay placement.
    private var currentRotation = matrix_identity_double3x3
    private var startAzimuth = 0.0
    private var smoothedYaw: Double?     // low-pass filtered aim (kills reticle jitter)
    private var smoothedPitch = 0.0
    private var prevYaw: Double?         // previous raw sample, for pan-speed
    private var prevPitch = 0.0
    private var cooldownFrames = 0       // brief auto-capture pause after a shot
    private var capturing = false
    private var sceneBaseline = 0.0
    private var blurAttempts: [Int: Int] = [:]   // per-target re-shoot count
    private let maxBlurAttempts = 3              // …then accept whatever we can get
    private let captureDir: URL = {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("PanoCapture-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    override init() {
        super.init()
        location.delegate = self
    }

    // MARK: - Lifecycle

    func start() async {
        let granted = await requestCameraAccess()
        authorized = granted
        guard granted else { statusText = "Camera access is needed to capture."; return }
        location.requestWhenInUseAuthorization()
        cam.configure(preferred: currentLens.deviceType, candidates: Lens.allCases.map(\.deviceType)) { [weak self] present, fov in
            Task { @MainActor in self?.onConfigured(present: present, fov: fov) }
        }
        startMotion()
    }

    func stop() {
        motion?.stopDeviceMotionUpdates()
        location.stopUpdatingLocation()
        location.stopUpdatingHeading()
        cam.stop()
        running = false
    }

    private func onConfigured(present: [AVCaptureDevice.DeviceType], fov: Double) {
        let lenses = Lens.allCases.filter { present.contains($0.deviceType) }
        availableLenses = lenses.isEmpty ? [.wide] : lenses
        running = true
        rebuildPlan(fov: fov)
        // Keep continuous autofocus/exposure BEFORE the user starts — lock only on the
        // first shutter tap (in `startCapture`). Locking at startup left focus stuck.
        statusText = "Autofocusing — tap the shutter to start"
    }

    /// First shutter tap: anchor here, lock AE/AWB/focus so every frame matches, drop
    /// the first frame, and begin the guided/auto-capture flow.
    func startCapture() {
        guard running, !started else { return }
        started = true
        startYaw = nil; smoothedYaw = nil   // re-anchor the grid to where capture begins
        if settingsLocked { cam.lockForPanorama() }
        captureManually()
    }

    /// Shutter button: starts the capture on the first tap, then takes manual frames.
    func shutterTapped() { started ? captureManually() : startCapture() }

    func selectLens(_ lens: Lens) {
        currentLens = lens
        cam.selectLens(lens.deviceType) { [weak self] fov in
            Task { @MainActor in
                self?.rebuildPlan(fov: fov)
                if self?.settingsLocked == true { self?.cam.lockForPanorama() }
            }
        }
    }

    /// Toggle exposure/focus lock (locked = matched frames; unlocked = re-meter).
    func setSettingsLocked(_ locked: Bool) {
        settingsLocked = locked
        locked ? cam.lockForPanorama() : cam.unlockSettings()
    }

    func setShape(_ s: Shape) { shape = s; rebuildPlan(fov: lastFOV); reset() }
    func setCaptureMode(_ m: CaptureMode) {
        guard m != captureMode else { return }
        captureMode = m            // commit the selection synchronously so the Picker flips on the first tap
        Task { @MainActor in self.reset() }   // defer the heavy reset off the binding setter
    }
    private var lastFOV = 65.0

    private func rebuildPlan(fov: Double) {
        lastFOV = fov
        // A generous 2D grid (full 360° around, ±~70° up/down). You never have to fill
        // it — the guide only offers the FRONTIER (cells touching what you've captured),
        // so it grows outward from your start and you stop whenever (tap Stitch).
        guidance = CaptureGuidance(plan: CapturePlan(geometry: .rotational, projection: .spherical,
                                                     horizontalFOV: fov, verticalFOV: fov * 0.75,
                                                     horizontalSweep: 360, verticalSweep: 140,
                                                     overlap: ARCaptureController.pivotGridOverlap))
        aimTargetID = nil
    }

    // MARK: - Spatial (gimbal-free) overlay placement

    /// CoreMotion's rotation matrix as a column-major simd matrix. CMAttitude's matrix
    /// maps reference→device (`v_device = R · v_world`), so `R · v_world` gives the
    /// vector in the device frame and `Rᵀ · v_device` recovers the world vector.
    static func simdMatrix(from m: CMRotationMatrix) -> simd_double3x3 {
        simd_double3x3(columns: (SIMD3(m.m11, m.m21, m.m31),
                                 SIMD3(m.m12, m.m22, m.m32),
                                 SIMD3(m.m13, m.m23, m.m33)))
    }

    /// World look-direction of the camera right now (used to stamp a captured frame).
    /// Camera forward is −z in the device frame → Rᵀ · (0,0,−1) in world coords.
    func currentWorldDir() -> SIMD3<Double> { currentRotation.transpose * SIMD3<Double>(0, 0, -1) }

    /// World direction of a grid target at (yaw, pitch) relative to the start heading —
    /// azimuth/elevation around the world vertical, so it's correct at any device tilt.
    func targetWorldDir(yawDegrees: Double, pitchDegrees: Double) -> SIMD3<Double> {
        let az = startAzimuth + yawDegrees * .pi / 180
        let el = pitchDegrees * .pi / 180
        return SIMD3(cos(el) * cos(az), cos(el) * sin(az), sin(el))
    }

    /// Re-express a world direction in the CURRENT device frame (camera looks down −z).
    /// Reference→device is `R · v_world`.
    func deviceDirection(forWorld w: SIMD3<Double>) -> SIMD3<Double> {
        currentRotation * w
    }

    /// Approx. vertical field of view (deg) of the active lens, for projection scaling.
    var verticalFOVDegrees: Double { lastFOV }

    private func requestCameraAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    // MARK: - Motion → guidance → auto-capture

    private func startMotion() {
        // Mac (D4iPad) has no real motion hardware, and UIKit's CoreMotion shim
        // (UINSVirtualMotionDevice) crashes on teardown — `motion` is nil there
        // (MotionGate), so the shim is never created, let alone started.
        guard let motion, motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 30.0
        motion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] m, _ in
            guard let self, let m else { return }
            let a = m.attitude
            let yawDeg = a.yaw * 180 / .pi, pitchDeg = a.pitch * 180 / .pi
            // Left/right tilt from GRAVITY (stable, gimbal-free) — 0 when the phone is
            // held upright and level; ± when rolled. Raw attitude.roll spins in this pose.
            let g = m.gravity
            let rollDeg = atan2(g.x, -g.y) * 180 / .pi
            let R = Self.simdMatrix(from: a.rotationMatrix)   // reference → device
            MainActor.assumeIsolated {   // CoreMotion delivers on the main thread
                self.roll = rollDeg
                self.currentRotation = R
                if self.startYaw == nil {
                    self.startYaw = yawDeg; self.smoothedYaw = nil
                    // Heading azimuth of the initial aim — the yaw=0 reference for the
                    // target grid, so it grows relative to where capture started.
                    let f0 = R.transpose * SIMD3<Double>(0, 0, -1)   // world forward
                    self.startAzimuth = atan2(f0.y, f0.x)
                }
                let rel = self.guidance.wrapDegrees(yawDeg - (self.startYaw ?? 0))
                // Pan speed (deg/frame) from the RAW samples, before smoothing.
                self.angularSpeed = hypot(self.guidance.wrapDegrees(rel - (self.prevYaw ?? rel)),
                                          pitchDeg - self.prevPitch)
                self.prevYaw = rel; self.prevPitch = pitchDeg
                // Wrap-aware exponential low-pass so the reticle tracks intent, not
                // sensor noise (raw 30 Hz attitude makes it vibrate near a target).
                let alpha = 0.12
                if let prev = self.smoothedYaw {
                    self.smoothedYaw = self.guidance.wrapDegrees(prev + alpha * self.guidance.wrapDegrees(rel - prev))
                    self.smoothedPitch += alpha * (pitchDeg - self.smoothedPitch)
                } else {
                    self.smoothedYaw = rel; self.smoothedPitch = pitchDeg
                }
                self.yaw = self.smoothedYaw ?? rel
                self.pitch = self.smoothedPitch
                self.evaluate()
            }
        }
    }

    private func evaluate() {
        if cooldownFrames > 0 { cooldownFrames -= 1 }
        // No guide and no auto-capture until the user starts (tap shutter to anchor).
        guard started else { onTargetNow = false; aimTargetID = nil; return }
        if captureMode == .slide { evaluateSlide(); return }
        updateAimTarget()
        guard running, !capturing, let target = aimTarget else {
            onTargetNow = false
            if guidance.isComplete { statusText = "All frames captured — tap Stitch." }
            return
        }
        onTargetNow = guidance.isOnTarget(target, yaw: yaw, pitch: pitch)
        let steady = angularSpeed < 0.9        // ~27°/s — hold still to lock
        statusText = onTargetNow ? (steady ? "Hold steady…" : "Slow down to lock") : "Pan to the highlighted target"
        // Auto-capture only when ON target, STEADY, and not just after a shot — this
        // stops the rapid-fire-and-jump that made the reticle impossible to catch.
        if onTargetNow && steady && autoCapture && cooldownFrames == 0 { capture(for: target.id) }
    }

    /// Slide (planar) capture: there's no fixed direction grid (the phone translates,
    /// which device motion can't measure), so auto-capture frames at a steady cadence
    /// while sliding — overlap comes from a comfortable pace; the stitcher aligns by
    /// features. Manual shutter also works. `cooldownFrames` (set after each shot) sets
    /// the spacing (~0.6 s), and the blur gate drops smeared frames.
    private func evaluateSlide() {
        onTargetNow = false
        statusText = "Slide SLOWLY — overlap each frame ~⅔ · \(captures.count) captured"
        guard running, !capturing, autoCapture, cooldownFrames == 0 else { return }
        capture(for: captures.count)
    }

    /// Manual shutter — always captures the current frame against the nearest
    /// target, so the user is never stuck waiting on auto-capture.
    func captureManually() {
        if captureMode == .slide {   // no grid target in slide mode
            guard running, !capturing else { return }
            capture(for: captures.count)
            return
        }
        guard running, !capturing,
              let t = aimTarget ?? guidance.nextTarget(yaw: yaw, pitch: pitch, contiguous: true) else { return }
        capture(for: t.id)
    }

    /// Sticky guidance target (hysteresis lives in `CaptureGuidance.stableTarget`),
    /// so the reticle doesn't flip between neighbours while you hover near one.
    private func updateAimTarget() {
        // Snap to the frontier cell you're aiming nearest (mild hysteresis to avoid
        // flicker at a midpoint) — so you can grow the grid in whatever order you like.
        aimTargetID = guidance.stableTarget(current: aimTargetID, yaw: yaw, pitch: pitch,
                                            switchRatio: 0.85, contiguous: true)?.id
    }

    private func capture(for targetID: Int) {
        guard !capturing else { return }
        capturing = true
        // Freeze the attitude at the shutter — the photo (and, for HDR, the whole bracket)
        // arrives asynchronously, by which time the user has usually started panning again.
        pendingCaptureRotation = hasMotion ? currentRotation : nil
        if hdrCapture && cam.supportsBracketing {
            cam.captureBracket(targetID: targetID, biases: [-2, 0, 2]) { [weak self] datas, tid in
                Task { @MainActor in await self?.handleBracket(datas: datas, targetID: tid) }
            }
        } else {
            cam.capture(targetID: targetID) { [weak self] data, tid in
                Task { @MainActor in self?.handleCaptured(data: data, targetID: tid) }
            }
        }
    }

    /// Remove a captured frame and free its target so the user can re-shoot that spot.
    func redo(_ frameID: UUID) {
        guard let idx = captures.firstIndex(where: { $0.id == frameID }) else { return }
        let f = captures.remove(at: idx)
        try? FileManager.default.removeItem(at: f.url)
        guidance.unmarkCaptured(f.targetID)
        aimTargetID = nil
        statusText = "Redo — pan back to recapture that spot."
    }

    /// Blur gate shared by single + HDR capture. Returns whether to proceed (and
    /// whether the accepted frame is "soft"); handles the retry-then-accept counter.
    private func qualityGate(sharpnessSource cg: CGImage, targetID: Int) -> (proceed: Bool, soft: Bool) {
        let sharp = BlurDetector.sharpness(of: cg)
        sceneBaseline = sceneBaseline == 0 ? sharp : (sceneBaseline * 0.7 + sharp * 0.3)
        let acceptable = FrameQuality.confidence(sharpness: sharp, baseline: sceneBaseline).isAcceptable
        if !acceptable {
            let attempts = (blurAttempts[targetID] ?? 0) + 1
            if attempts < maxBlurAttempts {
                blurAttempts[targetID] = attempts
                lastWasBlurry = true; cooldownFrames = 10
                statusText = "Soft focus — retrying (\(attempts)/\(maxBlurAttempts))…"
                return (false, false)
            }
        }
        blurAttempts[targetID] = nil
        lastWasBlurry = !acceptable
        cooldownFrames = 18
        return (true, !acceptable)
    }

    /// Unit "down" in CoreMotion's `.xArbitraryZVertical` reference frame: that frame is
    /// defined with **Z vertical** (up, opposing gravity) and X pointing somewhere
    /// arbitrary but fixed — so down is exactly (0, 0, −1), in the same world frame
    /// `CMAttitude.rotationMatrix` (and therefore the rotation below) is expressed in.
    private static let motionWorldDown = SIMD3<Float>(0, 0, -1)
    /// Attitude sampled at the shutter, so the pose belongs to the frame that was shot.
    private var pendingCaptureRotation: simd_double3x3?
    private var hasMotion: Bool { motion?.isDeviceMotionActive == true }

    /// Everything this path can measure about the camera for one delivered still.
    /// Returns nil rather than guessing when the attitude or the lens FOV is unavailable.
    private func measuredCamera(for url: URL) -> SourceCamera? {
        guard let attitude = pendingCaptureRotation,
              let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let pw = props[kCGImagePropertyPixelWidth] as? Int,
              let ph = props[kCGImagePropertyPixelHeight] as? Int, pw > 0, ph > 0,
              // Focal comes from the active format's horizontal field of view — the only
              // intrinsic AVCaptureDevice volunteers. There is no lens distortion profile
              // here either: `lensDistortionLookupTable` arrives only with camera-
              // calibration-data delivery, which needs a virtual/dual-camera capture.
              let intr = CaptureCameraGeometry.intrinsics(horizontalFieldOfViewDegrees: lastFOV,
                                                          size: SIMD2(Float(pw), Float(ph)))
        else { return nil }
        return CaptureCameraGeometry.sourceCamera(
            openCVCameraToWorld: CaptureCameraGeometry.openCVRotation(fromCoreMotionReferenceToDevice: attitude),
            intrinsics: intr,
            storedPixelSize: SIMD2(Float(pw), Float(ph)),
            exifOrientation: (props[kCGImagePropertyOrientation] as? UInt32) ?? 1,
            gravity: Self.motionWorldDown,
            radialDistortion: nil)
    }

    /// Record a finished frame: thumbnail + capture direction, mark the target done.
    private func appendCapture(url: URL, targetID: Int, soft: Bool) {
        let target = guidance.plan.targets.first { $0.id == targetID }
        let measured = measuredCamera(for: url)
        pendingCaptureRotation = nil
        captures.append(CapturedFrame(targetID: targetID, url: url,
                                      yaw: target?.yawDegrees ?? yaw, pitch: target?.pitchDegrees ?? pitch,
                                      worldDir: currentWorldDir(),
                                      thumbnail: PlatformImage.downsampled(contentsOf: url, maxPixel: 240),
                                      camera: measured))
        guidance.markCaptured(targetID)
        let softNote = soft ? " (soft — kept anyway)" : ""
        statusText = guidance.isComplete ? "All frames captured — ready to stitch."
                                         : "Captured \(guidance.capturedCount)/\(guidance.total)\(softNote)"
    }

    /// HDR path: blur-gate the mid exposure, fuse the bracket → one frame.
    private func handleBracket(datas: [Data], targetID: Int) async {
        defer { capturing = false }
        guard !datas.isEmpty,
              let src = CGImageSourceCreateWithData(datas[datas.count / 2] as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
        let gate = qualityGate(sharpnessSource: cg, targetID: targetID)
        guard gate.proceed else { return }

        var urls: [URL] = []
        for (i, d) in datas.enumerated() {
            let u = captureDir.appendingPathComponent("br-\(targetID)-\(i)-\(UUID().uuidString).heic")
            if (try? d.write(to: u)) != nil { urls.append(u) }
        }
        let merged = (urls.count >= 2 ? await fuseBracket?(urls) : nil) ?? urls.first
        guard let finalURL = merged else { statusText = "Couldn't merge the HDR frame."; return }
        appendCapture(url: finalURL, targetID: targetID, soft: gate.soft)
    }

    private func handleCaptured(data: Data?, targetID: Int) {
        defer { capturing = false }
        guard let data, let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
        let gate = qualityGate(sharpnessSource: cg, targetID: targetID)
        guard gate.proceed else { return }
        let url = captureDir.appendingPathComponent("frame-\(targetID)-\(UUID().uuidString).heic")
        do {
            try data.write(to: url)
            appendCapture(url: url, targetID: targetID, soft: gate.soft)
        } catch { statusText = "Couldn't save the frame." }
    }

    func reset() {
        captures.removeAll()
        guidance = CaptureGuidance(plan: guidance.plan)
        started = false
        if settingsLocked { cam.unlockSettings() }   // back to continuous AF for re-aim
        statusText = "Autofocusing — tap the shutter to start"
        startYaw = nil
        smoothedYaw = nil
        prevYaw = nil
        cooldownFrames = 0
        blurAttempts.removeAll()
        aimTargetID = nil
        lastWasBlurry = false
    }
}

extension CameraController: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        if status == .authorizedWhenInUse || status == .authorizedAlways {
            manager.startUpdatingLocation()
            if CLLocationManager.headingAvailable() { manager.startUpdatingHeading() }
        }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        let coord = loc.coordinate, alt = loc.altitude
        Task { @MainActor in self.coordinate = coord; self.altitude = alt }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let h = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        Task { @MainActor in self.heading = h }
    }
}
