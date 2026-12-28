#if os(iOS)
import BackgroundTasks
import Foundation
import os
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
/// glue around them. Submission REQUIRES the app to be foregrounded: the
/// scheduler daemon rejects requests from apps that aren't among the
/// foregrounded ones — sometimes silently, with submit() returning success
/// and the launch handler never firing (Apple forums 807370/801126) — which
/// is why `submit` registers on the main queue and arms a fired-within-
/// deadline watchdog on `.fail`-strategy submissions.
enum ContinuedStitchRunner {

    static let log = Logger(subsystem: "com.blainemiller.OwlPano", category: "IntentStitch")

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

    /// Must stay in lockstep with the
    /// `com.apple.developer.background-tasks.continued-processing.gpu` key in
    /// PanoOwl.entitlements. When false, background invocations route to the
    /// foreground hop (build-131 flow) instead of submitting a GPU task the
    /// scheduler would reject.
    static let hasGPUEntitlement = true

    /// True when a submitted task may carry the Metal stitch after the user
    /// leaves the app: the device supports the background-GPU resource AND
    /// the binary has the entitlement. Shapes the submission request (the
    /// ladder's GPU rung) — routing no longer depends on it. As of iOS 26
    /// `supportedResources.contains(.gpu)` is false on every iPhone (iPad
    /// M3+ only — DTS-confirmed, forums 801229/816774); check the
    /// IntentStitch os_log category on device for ground truth.
    static var gpuResourceAvailable: Bool {
        hasGPUEntitlement && BGTaskScheduler.supportedResources.contains(.gpu)
    }

    private static var bundleID: String {
        Bundle.main.bundleIdentifier ?? "com.blainemiller.OwlPano"
    }

    // MARK: Job directories

    /// Durable home for in-flight jobs — Application Support, not /tmp: a
    /// queued task may start after iOS purges temporary files.
    static var jobsRoot: URL {
        jobsRootOverride ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("IntentStitchJobs", isDirectory: true)
    }
    /// Test seam: point job storage at a scratch folder. Always nil in the app.
    nonisolated(unsafe) static var jobsRootOverride: URL?

    /// Create the directory for a new job (and sweep abandoned ones — e.g.
    /// queued tasks cancelled by the user swiping the app away).
    static func makeJobDirectory(id: String) throws -> URL {
        sweepStaleJobs()
        let dir = jobsRoot.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func sweepStaleJobs(olderThan age: TimeInterval = 24 * 3600) {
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

    // MARK: Job persistence + resume (lock survival)

    /// Locking the device EXPIRES a running continued-processing task (device
    /// QA, build 135 — steady progress, 3 GB free, expired the moment the
    /// phone locked) and nothing in the API prevents that. So jobs are
    /// persisted: the manifest survives expiration, the inputs stay in the
    /// job directory, and the next time Pano Owl comes to the foreground the
    /// user is offered a one-tap resume (a fresh submission is legal there).
    private struct JobManifest: Codable {
        let id: String
        let frames: [String]   // ordered filenames within the job directory
        let options: StitchOptions
    }

    /// Write the job manifest — called right after materialization, so any
    /// interruption (expiration, jetsam, app kill) leaves a resumable job.
    static func persist(_ job: Job) {
        let manifest = JobManifest(id: job.id,
                                   frames: job.imageURLs.map(\.lastPathComponent),
                                   options: job.options)
        let url = job.directory.appendingPathComponent("job.json")
        try? JSONEncoder().encode(manifest).write(to: url)
    }

    static func loadJob(id: String) -> Job? {
        let dir = jobsRoot.appendingPathComponent(id, isDirectory: true)
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("job.json")),
              let m = try? JSONDecoder().decode(JobManifest.self, from: data) else { return nil }
        // Manifest names are plain filenames inside the job directory; never follow a path.
        guard m.frames.allSatisfy({ PendingCaptureStore.isPlainFilename($0) }) else { return nil }
        let urls = m.frames.map { dir.appendingPathComponent($0) }
        guard !urls.isEmpty, urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { return nil }
        return Job(id: m.id, imageURLs: urls, options: m.options, directory: dir)
    }

    /// Surface the most recent interrupted job (if any) for the resume
    /// prompt. Skipped while a stitch is live — a running job's directory
    /// also exists. Called when the app becomes active.
    static func checkForPausedJob() {
        Task { @MainActor in scanForPausedJob() }
    }

    /// The body of `checkForPausedJob`, synchronous on the main actor.
    @MainActor
    static func scanForPausedJob() {
        guard case .idle = IntentStitchActivity.shared.phase else { return }
        sweepStaleJobs()
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: jobsRoot, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let candidates = entries
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("job.json").path) }
            .sorted { a, b in
                let ma = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let mb = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return ma > mb
            }
        guard let dir = candidates.first, let job = loadJob(id: dir.lastPathComponent) else { return }
        log.info("found paused job \(job.id, privacy: .public) (\(job.imageURLs.count) frames)")
        IntentStitchActivity.shared.pausedJob = .init(id: job.id, photoCount: job.imageURLs.count)
    }

    /// Resume a paused job: the app is foregrounded (the prompt lives there),
    /// so a fresh continued-processing submission is legal — pill, owl
    /// screen, the works. If the scheduler refuses every shape, fall back to
    /// running the engine directly in-app (Metal — we're foreground).
    static func resume(id: String) {
        guard let job = loadJob(id: id) else { return }
        Task {
            do {
                try await submit(job)
                log.info("resumed job \(id, privacy: .public) as a continued task")
            } catch {
                log.warning("resume submission refused (\(error.localizedDescription, privacy: .public)) — running in-app")
                runInApp(job)
            }
        }
    }

    /// Discard a paused job (the user said no — e.g. they had cancelled it
    /// from the pill on purpose).
    static func discard(id: String) {
        try? FileManager.default.removeItem(at: jobsRoot.appendingPathComponent(id, isDirectory: true))
    }

    /// In-app fallback for a resume whose submission was refused: run the
    /// engine directly (foreground keeps Metal alive), with the owl screen
    /// tracking progress and the same delivery as the continued task. The
    /// job directory survives any interruption — the next foreground pass
    /// re-offers the resume.
    private static func runInApp(_ job: Job) {
        Task(priority: .userInitiated) {
            IntentStitchActivity.beginActivity(photoCount: job.imageURLs.count)
            defer { IntentStitchActivity.endActivity() }
            do {
                var options = job.options
                options.compute = .metal
                options.maxOutputPixels = await PanoGate.shared.maxOutputPixels
                let request = StitchRequest(images: job.imageURLs.map { PanoSourceImage(url: $0) },
                                            options: options,
                                            outputDirectory: job.directory.appendingPathComponent("out", isDirectory: true))
                let results = try await PanoEngine().stitch(request) { p in
                    IntentStitchActivity.updateActivity(stage: p.detail ?? p.stage.rawValue.capitalized,
                                                        fraction: p.fraction)
                }
                guard let pano = results.first else { throw PanoError.invalidInput("The engine produced no panorama.") }
                let destination = try await deliver(pano.outputURL)
                // Counted once it's delivered. The free tier was checked when the shortcut started;
                // a paused job always finishes, even if another panorama was kept since.
                await PanoGate.shared.keep(PanoSetID.make(for: job.imageURLs))
                await notify(title: String(localized: "Panorama ready"), body: destination)
                try? FileManager.default.removeItem(at: job.directory)
            } catch is CancellationError {
                // App went away mid-run — the job dir survives; next
                // foreground pass offers the resume again.
            } catch {
                await notify(title: String(localized: "Stitch failed"),
                             body: String(localized: "\(error.localizedDescription)"))
                try? FileManager.default.removeItem(at: job.directory)
            }
        }
    }

    // MARK: Submission

    enum SubmitError: Error {
        /// `register(forTaskWithIdentifier:)` refused — identifier outside the
        /// Info.plist wildcard.
        case registrationFailed
        /// submit() returned success but the launch handler never fired within
        /// the watchdog deadline — the daemon silently rejected the request
        /// (typically: the app wasn't the foregrounded one at submit time).
        case handlerNeverFired
    }

    /// Tracks whether a submitted task's launch handler actually fired —
    /// the silent-rejection daemon bug leaves submissions in limbo otherwise.
    /// Transitions are one-way: waiting → fired (handler runs the job) or
    /// waiting → abandoned (watchdog expired; a late-firing handler must
    /// complete the task immediately and do NO work — the caller already
    /// fell back to the inline path).
    private final class HandlerState: @unchecked Sendable {
        private let lock = NSLock()
        private var state = State.waiting
        enum State { case waiting, fired, abandoned }

        /// waiting → fired. False means the watchdog got there first.
        func markFired() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard state == .waiting else { return false }
            state = .fired
            return true
        }

        /// waiting → abandoned. False means the handler got there first.
        func markAbandoned() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard state == .waiting else { return false }
            state = .abandoned
            return true
        }

        var hasFired: Bool {
            lock.lock(); defer { lock.unlock() }
            return state == .fired
        }
    }

    /// Register + submit the continued-processing task for `job`. MUST be
    /// called with the app foregrounded — the scheduler daemon rejects
    /// submissions from non-foregrounded apps (the build-132/133 QA failure),
    /// so callers route through `IntentForegroundGate` first. The GPU
    /// resource is requested whenever the device + entitlement allow it;
    /// rejection drops to a CPU request (safe: the submission context is
    /// foreground, so Metal stays alive while the user stays in the app).
    /// Throws when the ladder is exhausted or the watchdog catches a silent
    /// rejection — the caller falls back to the bounded inline run.
    /// What the scheduler actually granted the accepted submission — read by
    /// the launch handler (which fires only after acceptance) to pick the
    /// stitch's compute backend.
    private final class GrantBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _useGPU = false
        var useGPU: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _useGPU }
            set { lock.lock(); defer { lock.unlock() }; _useGPU = newValue }
        }
    }

    static func submit(_ job: Job) async throws {
        let identifier = ContinuedStitchPolicy.taskIdentifier(bundleID: bundleID, token: job.id)
        let state = HandlerState()
        let grant = GrantBox()

        // Register BEFORE submitting, on the main queue (the DTS-sample
        // shape). Continued-processing registrations are exempt from the
        // register-before-didFinishLaunching rule; the identifier is unique
        // per job because registering the same one twice kills the app.
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            guard state.markFired() else {
                // Watchdog already abandoned this submission; the stitch is
                // running inline. Retire the zombie task without working.
                log.warning("launch handler fired AFTER watchdog abandonment — completing without work")
                task.setTaskCompleted(success: false)
                return
            }
            guard let task = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            log.info("launch handler fired for \(identifier, privacy: .public) gpuGranted=\(grant.useGPU)")
            run(job, task: task, gpuGranted: grant.useGPU)
        }
        guard registered else {
            log.error("register refused for \(identifier, privacy: .public) — identifier outside the Info.plist wildcard?")
            throw SubmitError.registrationFailed
        }

        let supportsGPU = BGTaskScheduler.supportedResources.contains(.gpu)
        log.info("submitting \(identifier, privacy: .public): supportedResources.gpu=\(supportsGPU) entitlement=\(hasGPUEntitlement)")
        var attempt = ContinuedStitchPolicy.firstAttempt(
            deviceSupportsGPU: supportsGPU,
            hasGPUEntitlement: hasGPUEntitlement)
        while true {
            let request = BGContinuedProcessingTaskRequest(
                identifier: identifier,
                title: String(localized: "Stitching panorama"),
                subtitle: String(localized: "\(job.imageURLs.count) photos — starting…"))
            request.strategy = attempt.queued ? .queue : .fail
            request.requiredResources = attempt.useGPU ? .gpu : []
            grant.useGPU = attempt.useGPU   // the handler fires only after acceptance
            do {
                try BGTaskScheduler.shared.submit(request)
                log.info("submit accepted (gpu=\(attempt.useGPU) queued=\(attempt.queued))")
                try await confirmHandlerFired(identifier: identifier, attempt: attempt, state: state)
                return
            } catch let error as SubmitError {
                throw error
            } catch {
                let failure = ContinuedStitchPolicy.SubmissionFailure(error)
                log.error("submit rejected (gpu=\(attempt.useGPU) queued=\(attempt.queued)): \(String(describing: failure), privacy: .public) — \(error.localizedDescription, privacy: .public)")
                guard let next = ContinuedStitchPolicy.nextAttempt(after: attempt,
                                                                   failure: failure,
                                                                   canRunWithoutGPU: true) else {
                    throw error
                }
                attempt = next
            }
        }
    }

    /// The silent-rejection watchdog: a `.fail`-strategy submission either
    /// starts within ~a second or was rejected — but the daemon bug swallows
    /// the rejection (submit returns success, the handler never fires). Wait
    /// out the policy deadline; on expiry cancel the request and throw so the
    /// caller falls back. Queued submissions are exempt (waiting is their
    /// entire point).
    private static func confirmHandlerFired(identifier: String,
                                            attempt: ContinuedStitchPolicy.Attempt,
                                            state: HandlerState) async throws {
        guard ContinuedStitchPolicy.shouldWatchdog(attempt) else { return }
        let deadline = ContinuousClock.now + .seconds(ContinuedStitchPolicy.handlerWatchdogSeconds)
        while ContinuousClock.now < deadline {
            if state.hasFired { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        if state.hasFired { return }
        guard state.markAbandoned() else { return }   // handler won the race
        log.error("launch handler never fired within \(ContinuedStitchPolicy.handlerWatchdogSeconds)s — silent daemon rejection; cancelling \(identifier, privacy: .public)")
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        throw SubmitError.handlerNeverFired
    }

    // MARK: Running

    /// `BGContinuedProcessingTask` is thread-safe but not `Sendable`-annotated;
    /// this box lets the async stitch update the live-activity pill.
    private final class TaskBox: @unchecked Sendable {
        let task: BGContinuedProcessingTask
        init(_ task: BGContinuedProcessingTask) { self.task = task }
    }

    private static func run(_ job: Job, task: BGContinuedProcessingTask, gpuGranted: Bool) {
        // 1000 units, not 100: the scheduler force-expires tasks that look
        // stalled, and a multi-minute CPU compose moving 80→100 starves the
        // pill of visible unit changes. Finer units = steady forward motion.
        task.progress.totalUnitCount = 1000
        task.progress.completedUnitCount = 0
        let box = TaskBox(task)
        // In-app twin of the pill: when the hop opened Pano Owl, the owl
        // progress screen tracks this task (RootView overlays on it).
        IntentStitchActivity.beginActivity(photoCount: job.imageURLs.count)

        // Cadence keepalive: dasd marks a task stalled after ~30 s without
        // progress movement (DTS, forums 805554), and long single stages
        // (registration across many frames) legitimately go quiet that long.
        // One unit (of 1000) every 20 s is a ≤0.3% white lie that keeps the
        // task visibly alive; real updates only ever move it further forward.
        let keepalive = Task {
            while true {
                try await Task.sleep(for: .seconds(20))
                let p = box.task.progress
                if p.completedUnitCount < 995 { p.completedUnitCount += 1 }
            }
        }

        let work = Task(priority: .userInitiated) {
            defer {
                keepalive.cancel()
                IntentStitchActivity.endActivity()
            }
            do {
                // Compute backend follows the GRANT, not the device: a Metal
                // stitch inside a CPU-only task dies the moment the user
                // leaves the app (build 129), so without the background-GPU
                // resource the engine runs its CPU compositor — slower, but
                // it survives backgrounding and finishes under the pill.
                var options = job.options
                options.compute = gpuGranted ? .metal : .cpu
                options.maxOutputPixels = await PanoGate.shared.maxOutputPixels
                let request = StitchRequest(images: job.imageURLs.map { PanoSourceImage(url: $0) },
                                            options: options,
                                            outputDirectory: job.directory.appendingPathComponent("out", isDirectory: true))
                let progress = box.task.progress
                let results = try await PanoEngine().stitch(request) { p in
                    // Never rewind the pill — stalled/regressing tasks get
                    // force-expired by the scheduler.
                    let units = ContinuedStitchPolicy.progressUnits(fraction: p.fraction, total: 1000)
                    if units > progress.completedUnitCount { progress.completedUnitCount = units }
                    let stage = p.detail ?? p.stage.rawValue.capitalized
                    box.task.updateTitle(String(localized: "Stitching panorama"), subtitle: stage)
                    IntentStitchActivity.updateActivity(stage: stage, fraction: p.fraction)
                }
                guard let pano = results.first else {
                    throw PanoError.invalidInput("The engine produced no panorama.")
                }
                try Task.checkCancellation()
                let destination = try await deliver(pano.outputURL)
                // Counted once it's delivered. The free tier was checked when the shortcut started;
                // a paused job always finishes, even if another panorama was kept since.
                await PanoGate.shared.keep(PanoSetID.make(for: job.imageURLs))
                box.task.progress.completedUnitCount = 1000
                await notify(title: String(localized: "Panorama ready"),
                             body: destination)
                box.task.setTaskCompleted(success: true)
                try? FileManager.default.removeItem(at: job.directory)
            } catch is CancellationError {
                // Expired by the system (locking the device does this!) or
                // cancelled from the pill. The job directory — inputs +
                // manifest — SURVIVES: the next time Pano Owl is opened the
                // user gets a one-tap resume (or discard, if the cancel was
                // deliberate). Partial engine output stays inside the job
                // dir, so nothing corrupt can land in Photos/Files.
                await notify(title: String(localized: "Stitch paused"),
                             body: String(localized: "iOS paused the stitch (locking the phone does this). Open Pano Owl to resume where it left off."))
                box.task.setTaskCompleted(success: false)
            } catch {
                await notify(title: String(localized: "Stitch failed"),
                             body: String(localized: "\(error.localizedDescription)"))
                box.task.setTaskCompleted(success: false)
                try? FileManager.default.removeItem(at: job.directory)
            }
        }
        task.expirationHandler = {
            // Pin the kill reason for QA: expiration = the SYSTEM (or the
            // user via the pill) stopped the task — distinct from an engine
            // error or a jetsam (which never runs this handler).
            log.warning("continued task EXPIRED (system/user) — cancelling stitch")
            work.cancel()
        }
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
        let dest = deliveryDestination(for: output, in: panoramas)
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

    /// "Panorama <timestamp>.<ext>" inside `folder` — the Files-app copy's name —
    /// suffixed " 2", " 3", … when that name is taken. The stamp has one-second
    /// resolution, and two jobs finishing in the same second used to collide:
    /// `copyItem` threw, the job was reported failed and its directory deleted,
    /// taking the finished panorama with it.
    static func deliveryDestination(for output: URL, in folder: URL, now: Date = .now) -> URL {
        let stamp = now.formatted(.iso8601.year().month().day()
            .time(includingFractionalSeconds: false).dateTimeSeparator(.space))
            .replacingOccurrences(of: ":", with: ".")
        let ext = output.pathExtension.isEmpty ? "img" : output.pathExtension
        var dest = folder.appendingPathComponent("Panorama \(stamp).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = folder.appendingPathComponent("Panorama \(stamp) \(n).\(ext)")
            n += 1
        }
        return dest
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
