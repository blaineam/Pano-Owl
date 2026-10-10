import SwiftUI
import AVFoundation
import CoreMotion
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

/// The back-camera lenses an AVCapture still can be taken with (the AR capture's lens
/// picker). Formerly nested in the pre-ARKit `CameraController`.
enum CameraLens: String, CaseIterable, Identifiable {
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
