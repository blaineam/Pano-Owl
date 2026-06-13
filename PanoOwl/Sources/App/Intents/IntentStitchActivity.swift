import Foundation
import Observation

/// Live state of a Shortcuts-initiated stitch running in THIS app process —
/// the in-app twin of the system progress pill. Both intent execution paths
/// publish here (the continued-processing task in `ContinuedStitchRunner` and
/// the inline run in `StitchPanoramaIntent.stitchInline`), and `RootView`
/// overlays the owl progress screen while a stitch is active — so when the
/// foreground hop opens Pano Owl, the user sees the stitch happening instead
/// of a silent tab.
@MainActor @Observable
final class IntentStitchActivity {
    static let shared = IntentStitchActivity()

    enum Phase: Equatable {
        case idle
        case stitching(stage: String, fraction: Double, photoCount: Int)
    }

    private(set) var phase: Phase = .idle
    /// User tapped Hide — stay out of the way for the rest of this job (the
    /// system pill still tracks a continued task).
    var hidden = false

    /// An interrupted job found on disk (iOS expires continued tasks when
    /// the device locks) — RootView offers a one-tap resume.
    struct PausedJob: Equatable {
        let id: String
        let photoCount: Int
    }
    var pausedJob: PausedJob?

    private var photoCount = 0

    func begin(photoCount: Int) {
        self.photoCount = photoCount
        hidden = false
        phase = .stitching(stage: String(localized: "Preparing"), fraction: 0, photoCount: photoCount)
    }

    func update(stage: String, fraction: Double) {
        guard case .stitching = phase else { return }
        phase = .stitching(stage: stage, fraction: fraction, photoCount: photoCount)
    }

    func end() {
        phase = .idle
        hidden = false
    }

    // Nonisolated conveniences for the engine's progress callbacks (arbitrary
    // executor) — hop to the main actor without each call site spelling it out.
    nonisolated static func beginActivity(photoCount: Int) {
        Task { @MainActor in shared.begin(photoCount: photoCount) }
    }
    nonisolated static func updateActivity(stage: String, fraction: Double) {
        Task { @MainActor in shared.update(stage: stage, fraction: fraction) }
    }
    nonisolated static func endActivity() {
        Task { @MainActor in shared.end() }
    }
}
