import SwiftUI
import AVFoundation
import CoreMotion
import CoreLocation
import ImageIO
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

    /// Configure inputs/outputs and start running. `onReady` reports which lenses
    /// the device actually has + the active field of view. Invoked off-main.
    func configure(preferred: AVCaptureDevice.DeviceType,
                   candidates: [AVCaptureDevice.DeviceType],
                   onReady: @escaping @Sendable ([AVCaptureDevice.DeviceType], Double) -> Void) {
        queue.async { [self] in
            session.beginConfiguration()
            session.sessionPreset = .photo
            let present = AVCaptureDevice.DiscoverySession(
                deviceTypes: candidates, mediaType: .video, position: .back).devices.map(\.deviceType)
            if !addInput(preferred) { _ = addInput(.builtInWideAngleCamera) }
            if session.canAddOutput(photoOutput) {
                session.addOutput(photoOutput)
                photoOutput.maxPhotoQualityPrioritization = .quality
            }
            session.commitConfiguration()
            session.startRunning()
            onReady(present, Double(device?.activeFormat.videoFieldOfView ?? 65))
        }
    }

    func selectLens(_ type: AVCaptureDevice.DeviceType,
                    onReady: @escaping @Sendable (Double) -> Void) {
        queue.async { [self] in
            session.beginConfiguration()
            if !addInput(type) { _ = addInput(.builtInWideAngleCamera) }
            session.commitConfiguration()
            onReady(Double(device?.activeFormat.videoFieldOfView ?? 65))
        }
    }

    func capture(targetID: Int, onPhoto: @escaping @Sendable (Data?, Int) -> Void) {
        queue.async { [self] in
            guard session.isRunning, !session.inputs.isEmpty else { onPhoto(nil, targetID); return }
            let settings = AVCapturePhotoSettings()
            settings.photoQualityPrioritization = .quality
            let delegate = PhotoDelegate(targetID: targetID) { [weak self] data, tid in
                onPhoto(data, tid)
                self?.queue.async { self?.delegates.removeAll { $0.targetID == tid } }
            }
            delegates.append(delegate)
            photoOutput.capturePhoto(with: settings, delegate: delegate)
        }
    }

    func stop() { queue.async { [self] in if session.isRunning { session.stopRunning() } } }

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

private final class PhotoDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    let targetID: Int
    private let completion: @Sendable (Data?, Int) -> Void
    init(targetID: Int, completion: @escaping @Sendable (Data?, Int) -> Void) {
        self.targetID = targetID; self.completion = completion
    }
    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        completion(photo.fileDataRepresentation(), targetID)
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

    var authorized = false
    var running = false
    var yaw = 0.0
    var pitch = 0.0
    var roll = 0.0                       // device roll (deg) — drives the level indicator
    var settingsLocked = true            // lock AE/AWB/focus at start for matched frames
    var shape: Shape = .levelRow
    var guidance = CaptureGuidance(plan: CapturePlan(geometry: .rotational, projection: .spherical,
                                                     horizontalFOV: 65, verticalFOV: 48, horizontalSweep: 360))
    var capturedURLs: [URL] = []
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
    private let motion = CMMotionManager()
    private let location = CLLocationManager()
    private var startYaw: Double?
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
        motion.stopDeviceMotionUpdates()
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
        if settingsLocked { cam.lockForPanorama() }   // match every frame's AE/AWB/focus
    }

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
    private var lastFOV = 65.0

    private func rebuildPlan(fov: Double) {
        lastFOV = fov
        // Level row = a single horizontal sweep (finish whenever); Sphere = stacked
        // rows covering ±verticalSweep.
        let verticalSweep = shape == .sphere ? fov * 1.5 : 0
        guidance = CaptureGuidance(plan: CapturePlan(geometry: .rotational, projection: .spherical,
                                                     horizontalFOV: fov, verticalFOV: fov * 0.75,
                                                     horizontalSweep: 360, verticalSweep: verticalSweep))
        aimTargetID = nil
    }

    private func requestCameraAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    // MARK: - Motion → guidance → auto-capture

    private func startMotion() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 30.0
        motion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] m, _ in
            guard let self, let a = m?.attitude else { return }
            let yawDeg = a.yaw * 180 / .pi, pitchDeg = a.pitch * 180 / .pi, rollDeg = a.roll * 180 / .pi
            MainActor.assumeIsolated {   // CoreMotion delivers on the main thread
                self.roll = rollDeg
                if self.startYaw == nil { self.startYaw = yawDeg; self.smoothedYaw = nil }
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

    /// Manual shutter — always captures the current frame against the nearest
    /// target, so the user is never stuck waiting on auto-capture.
    func captureManually() {
        guard running, !capturing,
              let t = aimTarget ?? guidance.nextTarget(yaw: yaw, pitch: pitch) else { return }
        capture(for: t.id)
    }

    /// Sticky guidance target (hysteresis lives in `CaptureGuidance.stableTarget`),
    /// so the reticle doesn't flip between neighbours while you hover near one.
    private func updateAimTarget() {
        aimTargetID = guidance.stableTarget(current: aimTargetID, yaw: yaw, pitch: pitch)?.id
    }

    private func capture(for targetID: Int) {
        guard !capturing else { return }
        capturing = true
        cam.capture(targetID: targetID) { [weak self] data, tid in
            Task { @MainActor in self?.handleCaptured(data: data, targetID: tid) }
        }
    }

    private func handleCaptured(data: Data?, targetID: Int) {
        defer { capturing = false }
        guard let data, let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }

        let sharp = BlurDetector.sharpness(of: cg)
        sceneBaseline = sceneBaseline == 0 ? sharp : (sceneBaseline * 0.7 + sharp * 0.3)
        let acceptable = FrameQuality.confidence(sharpness: sharp, baseline: sceneBaseline).isAcceptable
        if !acceptable {
            let attempts = (blurAttempts[targetID] ?? 0) + 1
            // Re-shoot a soft frame a few times… then accept the best we can get so the
            // user is never blocked on one stubborn spot.
            if attempts < maxBlurAttempts {
                blurAttempts[targetID] = attempts
                lastWasBlurry = true
                cooldownFrames = 10
                statusText = "Soft focus — retrying (\(attempts)/\(maxBlurAttempts))…"
                return
            }
        }
        blurAttempts[targetID] = nil
        lastWasBlurry = !acceptable
        cooldownFrames = 18   // brief pause so the next target doesn't instantly fire
        let url = captureDir.appendingPathComponent("frame-\(targetID)-\(UUID().uuidString).heic")
        do {
            try data.write(to: url)
            capturedURLs.append(url)
            guidance.markCaptured(targetID)
            let soft = acceptable ? "" : " (soft — kept anyway)"
            statusText = guidance.isComplete ? "All frames captured — ready to stitch."
                                             : "Captured \(guidance.capturedCount)/\(guidance.total)\(soft)"
        } catch { statusText = "Couldn't save the frame." }
    }

    func reset() {
        capturedURLs.removeAll()
        guidance = CaptureGuidance(plan: guidance.plan)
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
