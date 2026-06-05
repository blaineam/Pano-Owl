import SwiftUI
import AVFoundation
import CoreMotion
import CoreLocation
import ImageIO
import PanoCore
import PanoCapture

/// Drives motion-guided panorama capture: camera session + lens selection,
/// CoreMotion aim tracking against a `CaptureGuidance` plan, auto-capture when
/// on-target, on-device blur rejection, and GPS/heading for metadata.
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

    // Published UI state
    var authorized = false
    var running = false
    var yaw = 0.0
    var pitch = 0.0
    var guidance = CaptureGuidance(plan: CapturePlan(geometry: .rotational, projection: .spherical,
                                                     horizontalFOV: 65, verticalFOV: 48,
                                                     horizontalSweep: 360))
    var capturedURLs: [URL] = []
    var currentLens: Lens = .wide
    var availableLenses: [Lens] = [.wide]
    var onTargetNow = false
    var lastWasBlurry = false
    var statusText = "Pan slowly to the highlighted target"
    var heading: Double?
    var coordinate: CLLocationCoordinate2D?
    var altitude: Double?

    let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let sessionQueue = DispatchQueue(label: "owl.capture.session")
    private let motion = CMMotionManager()
    private let location = CLLocationManager()
    private var device: AVCaptureDevice?
    private var startYaw: Double?
    private var capturing = false
    private var sceneBaseline = 0.0
    private var captureDir: URL = {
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
        sessionQueue.async { [weak self] in self?.configure() }
        startMotion()
    }

    func stop() {
        motion.stopDeviceMotionUpdates()
        location.stopUpdatingLocation()
        location.stopUpdatingHeading()
        sessionQueue.async { [weak self] in
            if self?.session.isRunning == true { self?.session.stopRunning() }
        }
        running = false
    }

    private func requestCameraAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    // MARK: - Session

    private func configure() {
        session.beginConfiguration()
        session.sessionPreset = .photo
        // Which lenses does this device actually have?
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: Lens.allCases.map(\.deviceType), mediaType: .video, position: .back)
        let present = discovery.devices.map(\.deviceType)
        let lenses = Lens.allCases.filter { present.contains($0.deviceType) }
        Task { @MainActor in self.availableLenses = lenses.isEmpty ? [.wide] : lenses }

        addInput(for: currentLens.deviceType) ?? addInput(for: .builtInWideAngleCamera)
        if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        photoOutput.maxPhotoQualityPrioritization = .quality
        session.commitConfiguration()
        session.startRunning()
        Task { @MainActor in
            self.running = true
            self.rebuildPlanFromLens()
        }
    }

    @discardableResult
    private func addInput(for type: AVCaptureDevice.DeviceType) -> Void? {
        guard let dev = AVCaptureDevice.default(type, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: dev),
              session.canAddInput(input) else { return nil }
        session.inputs.forEach { session.removeInput($0) }
        session.addInput(input)
        device = dev
        return ()
    }

    func selectLens(_ lens: Lens) {
        currentLens = lens
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.session.beginConfiguration()
            self.addInput(for: lens.deviceType) ?? self.addInput(for: .builtInWideAngleCamera)
            self.session.commitConfiguration()
            Task { @MainActor in self.rebuildPlanFromLens() }
        }
    }

    /// Size the capture plan to the active lens' field of view.
    private func rebuildPlanFromLens() {
        let hfov = Double(device?.activeFormat.videoFieldOfView ?? 65)
        let vfov = hfov * 0.75
        guidance = CaptureGuidance(plan: CapturePlan(geometry: .rotational, projection: .spherical,
                                                     horizontalFOV: hfov, verticalFOV: vfov,
                                                     horizontalSweep: 360))
    }

    // MARK: - Motion → guidance → auto-capture

    private func startMotion() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 30.0
        motion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] m, _ in
            guard let self, let a = m?.attitude else { return }
            let yawDeg = a.yaw * 180 / .pi
            if self.startYaw == nil { self.startYaw = yawDeg }
            self.yaw = self.guidance.wrapDegrees(yawDeg - (self.startYaw ?? 0))
            self.pitch = a.pitch * 180 / .pi
            self.evaluate()
        }
    }

    private func evaluate() {
        guard running, !capturing, let target = guidance.nextTarget(yaw: yaw, pitch: pitch) else {
            onTargetNow = false
            if guidance.isComplete { statusText = "All frames captured — ready to stitch." }
            return
        }
        onTargetNow = guidance.isOnTarget(target, yaw: yaw, pitch: pitch)
        statusText = onTargetNow ? "Hold steady…" : "Pan to the highlighted target"
        if onTargetNow { capture(for: target.id) }
    }

    // MARK: - Capture

    func capture(for targetID: Int) {
        guard !capturing else { return }
        capturing = true
        let settings = AVCapturePhotoSettings()
        settings.photoQualityPrioritization = .quality
        let delegate = PhotoDelegate(targetID: targetID) { [weak self] data, tid in
            Task { @MainActor in self?.handleCaptured(data: data, targetID: tid) }
        }
        retainedDelegates.append(delegate)
        photoOutput.capturePhoto(with: settings, delegate: delegate)
    }
    private var retainedDelegates: [PhotoDelegate] = []

    private func handleCaptured(data: Data?, targetID: Int) {
        defer { capturing = false; retainedDelegates.removeAll { $0.targetID == targetID } }
        guard let data, let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }

        // Blur gate against the rolling scene baseline.
        let sharp = BlurDetector.sharpness(of: cg)
        sceneBaseline = sceneBaseline == 0 ? sharp : (sceneBaseline * 0.7 + sharp * 0.3)
        let quality = FrameQuality.confidence(sharpness: sharp, baseline: sceneBaseline)
        if !quality.isAcceptable {
            lastWasBlurry = true
            statusText = "That frame looked blurry — hold steadier and try again."
            return
        }
        lastWasBlurry = false

        let url = captureDir.appendingPathComponent("frame-\(targetID)-\(UUID().uuidString).heic")
        do {
            try data.write(to: url)
            capturedURLs.append(url)
            guidance.markCaptured(targetID)
            statusText = guidance.isComplete ? "All frames captured — ready to stitch."
                                             : "Captured \(guidance.capturedCount)/\(guidance.total)"
        } catch { statusText = "Couldn't save the frame." }
    }

    func reset() {
        capturedURLs.removeAll()
        guidance = CaptureGuidance(plan: guidance.plan)
        startYaw = nil
        lastWasBlurry = false
    }
}

// MARK: - Photo delegate

private final class PhotoDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    let targetID: Int
    private let completion: (Data?, Int) -> Void
    init(targetID: Int, completion: @escaping (Data?, Int) -> Void) {
        self.targetID = targetID; self.completion = completion
    }
    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        completion(photo.fileDataRepresentation(), targetID)
    }
}

// MARK: - Location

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
        let coord = loc.coordinate, alt = loc.altitude    // extract Sendable values
        Task { @MainActor in self.coordinate = coord; self.altitude = alt }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let h = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        Task { @MainActor in self.heading = h }
    }
}
