#if os(iOS)
import BackgroundTasks
import Foundation
import Photos
import UserNotifications
import PanoCore

/// Runs a Shortcuts-submitted stitch as an iOS 26 `BGContinuedProcessingTask`
/// — the system progress-pill UI keeps the user informed, the task keeps the
/// process (and, with the `continued-processing.gpu` entitlement, the Metal
/// pipeline) alive after the user leaves the app, and the intent returns to
/// Shortcuts immediately instead of dying at the runner's limits (the build
/// 129/130 "unknown error").
///
/// All *decisions* live in `PanoCore.ContinuedStitchPolicy` (hermetically
/// tested); this type is the thin BackgroundTasks/Photos/UserNotifications
/// glue around them. Submission does NOT require the app process to be
/// foreground: `BGContinuedProcessingTaskRequest` is created "on behalf of
/// the currently foregrounded app" — the *invoking* context (Shortcuts) —
/// so the background-launched intent process submits directly (build 132).
enum ContinuedStitchRunner {

    /// One handed-off stitch. The job directory owns the materialized input
    /// frames and the engine's output; it is deleted when the task finishes
    /// (success, failure, or expiration) so no half-written file ever leaks
    /// into a user-visible place — delivery happens strictly *after* the
    /// engine completes.
    struct Job: Sendable {
        let id: String
        let imageURLs: [URL]
        let options: StitchOptions
        let directory: URL
    }

    /// BUILD 132: **false** — the binary shipped WITHOUT the
    /// `com.apple.developer.background-tasks.continued-processing.gpu`
    /// entitlement (see the loud block in PanoOwl.entitlements: the App ID
    /// capability is enabled, but the App Store profile predates it and the
    /// CI key can't regenerate it). With this false, background invocations
    /// route to the foreground hop (build-131 flow) instead of submitting a
    /// GPU task the scheduler would reject. FLIP BACK TO `true` the moment
    /// the entitlement is restored in PanoOwl.entitlements.
    static let hasGPUEntitlement = false

    /// True when a background submission can actually carry the Metal stitch:
    /// the device supports the background-GPU resource AND the binary has the
    /// entitlement. Drives `ContinuedStitchPolicy.entryRoute(gpuAvailable:)`.
    static var gpuResourceAvailable: Bool {
        hasGPUEntitlement && BGTaskScheduler.supportedResources.contains(.gpu)
    }

    private static var bundleID: String {
        Bundle.main.bundleIdentifier ?? "com.blainemiller.OwlPano"
    }

    // MARK: Job directories

    /// Durable home for in-flight jobs — Application Support, not /tmp: a
    /// queued task may start after iOS purges temporary files.
    private static var jobsRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("IntentStitchJobs", isDirectory: true)
    }

    /// Create the directory for a new job (and sweep abandoned ones — e.g.
    /// queued tasks cancelled by the user swiping the app away).
    static func makeJobDirectory(id: String) throws -> URL {
        sweepStaleJobs()
        let dir = jobsRoot.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func sweepStaleJobs(olderThan age: TimeInterval = 24 * 3600) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: jobsRoot,
                                                        includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for url in entries {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if Date.now.timeIntervalSince(modified) > age {
                try? fm.removeItem(at: url)
            }
        }
    }

    // MARK: Submission

    enum SubmitError: Error {
        /// `register(forTaskWithIdentifier:)` refused — identifier outside the
        /// Info.plist wildcard.
        case registrationFailed
    }

    /// Register + submit the continued-processing task for `job` — callable
    /// from the background-launched intent process (the request is associated
    /// with the invoking foreground context, not this process).
    /// `isForeground` shapes the recovery ladder: only a foreground run may
    /// drop the GPU ask (the user keeping the app open keeps Metal alive).
    /// Throws when every rung of the policy ladder is exhausted — the caller
    /// then falls back (foreground: bounded inline; background: hop first).
    static func submit(_ job: Job, isForeground: Bool) throws {
        let identifier = ContinuedStitchPolicy.taskIdentifier(bundleID: bundleID, token: job.id)

        // Register BEFORE submitting. Continued-processing registrations are
        // exempt from the register-before-didFinishLaunching rule; the
        // identifier is unique per job because registering the same one twice
        // kills the app.
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            guard let task = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            run(job, task: task)
        }
        guard registered else { throw SubmitError.registrationFailed }

        var attempt = ContinuedStitchPolicy.firstAttempt(
            deviceSupportsGPU: BGTaskScheduler.supportedResources.contains(.gpu),
            hasGPUEntitlement: hasGPUEntitlement)
        while true {
            let request = BGContinuedProcessingTaskRequest(
                identifier: identifier,
                title: String(localized: "Stitching panorama"),
                subtitle: String(localized: "\(job.imageURLs.count) photos — starting…"))
            request.strategy = attempt.queued ? .queue : .fail
            request.requiredResources = attempt.useGPU ? .gpu : []
            do {
                try BGTaskScheduler.shared.submit(request)
                return
            } catch {
                guard let next = ContinuedStitchPolicy.nextAttempt(after: attempt,
                                                                   failure: .init(error),
                                                                   canRunWithoutGPU: isForeground) else {
                    throw error
                }
                attempt = next
            }
        }
    }

    // MARK: Running

    /// `BGContinuedProcessingTask` is thread-safe but not `Sendable`-annotated;
    /// this box lets the async stitch update the live-activity pill.
    private final class TaskBox: @unchecked Sendable {
        let task: BGContinuedProcessingTask
        init(_ task: BGContinuedProcessingTask) { self.task = task }
    }

    private static func run(_ job: Job, task: BGContinuedProcessingTask) {
        task.progress.totalUnitCount = 100
        task.progress.completedUnitCount = 0
        let box = TaskBox(task)

        let work = Task(priority: .userInitiated) {
            defer { try? FileManager.default.removeItem(at: job.directory) }
            do {
                let request = StitchRequest(images: job.imageURLs.map { PanoSourceImage(url: $0) },
                                            options: job.options,
                                            outputDirectory: job.directory.appendingPathComponent("out", isDirectory: true))
                let progress = box.task.progress
                let results = try await PanoEngine().stitch(request) { p in
                    // Never rewind the pill — stalled/regressing tasks get
                    // force-expired by the scheduler.
                    let units = ContinuedStitchPolicy.progressUnits(fraction: p.fraction)
                    if units > progress.completedUnitCount { progress.completedUnitCount = units }
                    box.task.updateTitle(String(localized: "Stitching panorama"),
                                         subtitle: p.detail ?? p.stage.rawValue.capitalized)
                }
                guard let pano = results.first else {
                    throw PanoError.invalidInput("The engine produced no panorama.")
                }
                try Task.checkCancellation()
                let destination = try await deliver(pano.outputURL)
                box.task.progress.completedUnitCount = 100
                await notify(title: String(localized: "Panorama ready"),
                             body: destination)
                box.task.setTaskCompleted(success: true)
            } catch is CancellationError {
                // Expired by the system/user: the job dir (only home of any
                // partial output) is removed by the defer — nothing corrupt
                // can land in Photos/Files.
                await notify(title: String(localized: "Stitch interrupted"),
                             body: String(localized: "iOS stopped the background stitch before it finished. Open Pano Owl and stitch from the Stitch tab, or re-run the shortcut."))
                box.task.setTaskCompleted(success: false)
            } catch {
                await notify(title: String(localized: "Stitch failed"),
                             body: String(localized: "\(error.localizedDescription)"))
                box.task.setTaskCompleted(success: false)
            }
        }
        task.expirationHandler = { work.cancel() }
    }

    // MARK: Delivery

    /// Where finished panoramas land. Two surfaces, in order:
    ///   1. a durable copy in Documents/Panoramas — user-visible in the Files
    ///      app (UIFileSharingEnabled + LSSupportsOpeningDocumentsInPlace),
    ///      so the result survives even when Photos access is denied;
    ///   2. the Photos library (add-only) — which is what Pano Owl's Library
    ///      tab lists.
    /// Returns the user-facing "where it went" sentence for the notification.
    private static func deliver(_ output: URL) async throws -> String {
        let fm = FileManager.default
        let panoramas = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Panoramas", isDirectory: true)
        try fm.createDirectory(at: panoramas, withIntermediateDirectories: true)
        let stamp = Date.now.formatted(.iso8601.year().month().day()
            .time(includingFractionalSeconds: false).dateTimeSeparator(.space))
            .replacingOccurrences(of: ":", with: ".")
        let ext = output.pathExtension.isEmpty ? "img" : output.pathExtension
        let dest = panoramas.appendingPathComponent("Panorama \(stamp).\(ext)")
        try fm.copyItem(at: output, to: dest)

        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        if status == .authorized || status == .limited {
            do {
                try await addToPhotoLibrary([dest])
                return String(localized: "Saved to your Photos library — see it in Pano Owl's Library tab. A copy is in Files › On My iPhone › Pano Owl › Panoramas.")
            } catch {
                // fall through to the Files-only message
            }
        }
        return String(localized: "Saved to Files › On My iPhone › Pano Owl › Panoramas. Allow Photos access in Settings to have panoramas land in your Photos library.")
    }

    // MARK: Notification

    private static func notify(title: String, body: String) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            // Provisional: delivered quietly to Notification Center, no
            // permission alert interrupting the flow.
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .provisional])
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: "stitch-\(UUID().uuidString)",
                                            content: content, trigger: nil)
        try? await center.add(request)
    }
}

private extension ContinuedStitchPolicy.SubmissionFailure {
    /// Map a `BGTaskScheduler.submit` error onto the policy's vocabulary.
    init(_ error: Error) {
        let ns = error as NSError
        guard ns.domain == BGTaskScheduler.errorDomain,
              let code = BGTaskScheduler.Error.Code(rawValue: ns.code) else {
            self = .other
            return
        }
        switch code {
        case .notPermitted: self = .notPermitted
        case .immediateRunIneligible: self = .immediateRunIneligible
        case .tooManyPendingTaskRequests: self = .tooManyPendingTaskRequests
        case .unavailable: self = .unavailable
        @unknown default: self = .other
        }
    }
}
#endif
