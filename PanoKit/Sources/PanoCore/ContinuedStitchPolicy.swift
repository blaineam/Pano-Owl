import Foundation

/// Policy for handing a Shortcuts-invoked stitch to an iOS 26
/// `BGContinuedProcessingTask` — the sibling of `IntentForegroundGate`, and
/// like it deliberately free of AppIntents/BackgroundTasks imports so every
/// decision is hermetically testable on any host.
///
/// Why this exists — Shortcuts QA failure, 2026-06-12 (build 130): the
/// foreground hop landed (the app came forward), but an 18 × 12 MP stitch
/// still died with "an unknown error" — Shortcuts will not wait out a
/// multi-minute `perform()`, and the moment the user leaves the app the GPU
/// work is reclaimed again. The fix is to stop making Shortcuts wait at all:
///
///   - small jobs  → stitch inline and return the file (today's behavior);
///   - big jobs    → submit a continued-processing task (system progress
///                   pill UI, survives backgrounding, GPU keeps running with
///                   the `continued-processing.gpu` entitlement), return to
///                   Shortcuts immediately, and deliver the panorama to the
///                   Photos library + a local notification when it finishes.
///
/// Build 134 (hop-first, daemon reality): build 132 read the SDK header note
/// — the request is created "on behalf of the currently foregrounded app" —
/// as permission for a background-launched intent process to submit directly.
/// On-device the scheduler daemon (`dasd`) enforces the opposite: it checks
/// that the SUBMITTING app is among the foregrounded apps and rejects
/// otherwise — "Foregrounded apps (…) don't include expected identifier" —
/// sometimes silently (submit returns, the launch handler never fires;
/// Apple forums 807370/801126, FB21052216). A Shortcuts invocation
/// foregrounds *Shortcuts*, not Pano Owl, so a background submission can
/// never start. Submission is therefore only attempted from the foreground:
/// background invocations hop forward first (`IntentForegroundGate`), then
/// follow the foreground split — and the silent-rejection bug is covered by
/// a fired-within-deadline watchdog on the launch handler.
public enum ContinuedStitchPolicy {

    // MARK: Entry routing (where does a stitch run, given the process mode?)

    /// The first decision of a stitch intent run, before any file
    /// materialization or engine work.
    public enum EntryRoute: Equatable, Sendable {
        /// Submit a `BGContinuedProcessingTask` from the FOREGROUND app
        /// process (the only place the daemon accepts one).
        case continued
        /// Stitch inside `perform()` and return the file (fast path).
        /// Foreground runs use Metal; a BACKGROUND run uses the CPU compute
        /// backend (Metal dies in a background-launched process — build 129;
        /// CPU work is what iOS permits there), so no hop and no app opening.
        case inline
        /// Background with a big job: hop to the foreground first, then
        /// re-route with `route(imageCount:supportsContinuedProcessing:)` —
        /// big jobs submit the continued task, small jobs stitch inline.
        case foregroundHop
    }

    /// Background invocations can neither run Metal inline (build 129: iOS
    /// reclaims background GPU work) nor submit a continued-processing task
    /// (the daemon rejects submissions from apps that aren't foregrounded —
    /// the build-132/133 QA failure). What they CAN do is CPU work: a small
    /// job stitches inline on the CPU backend right in the background-
    /// launched process — no hop, no app opening, file returned to Shortcuts.
    /// Big jobs exceed the runtime a background intent is granted, so they
    /// hop forward and submit the continued task from the foreground.
    /// Foreground invocations keep the build-131 split: small inline (Metal,
    /// Shortcuts gets the file back for chaining), big continued.
    public static func entryRoute(isForeground: Bool,
                                  imageCount: Int,
                                  supportsContinuedProcessing: Bool,
                                  inlineThreshold: Int = inlineImageThreshold) -> EntryRoute {
        if isForeground {
            guard supportsContinuedProcessing else { return .inline }
            return imageCount <= inlineThreshold ? .inline : .continued
        }
        return imageCount <= inlineThreshold ? .inline : .foregroundHop
    }

    /// Where to go when the scheduler refused every rung of the submission
    /// ladder. Submission only ever happens from the foreground now, so the
    /// answer is always the bounded inline run (build 130 behavior) — never
    /// another submission (that would loop).
    public static func fallbackAfterExhaustedSubmission() -> EntryRoute {
        .inline
    }

    // MARK: Launch-handler watchdog

    /// How long after a successful immediate (`.fail` strategy) submission
    /// the launch handler may take to fire before the submission is treated
    /// as silently rejected (the daemon bug above: submit returns success,
    /// the handler never runs, no error anywhere). Queued submissions are
    /// exempt — waiting in the scheduler's queue is their entire point.
    public static let handlerWatchdogSeconds: TimeInterval = 2.0

    /// True when `attempt` should be abandoned if its launch handler hasn't
    /// fired within `handlerWatchdogSeconds`.
    public static func shouldWatchdog(_ attempt: Attempt) -> Bool {
        !attempt.queued
    }

    // MARK: Routing

    /// Jobs up to this many frames stitch inline and return the finished file
    /// directly to Shortcuts — measured well inside the window Shortcuts
    /// tolerates for a foreground intent. Anything larger (the 18-frame QA
    /// job, full 360 rings) goes continued-processing.
    public static let inlineImageThreshold = 6

    public enum Route: Equatable, Sendable {
        /// Stitch inside `perform()` and return the file (fast path).
        case inline
        /// Submit a `BGContinuedProcessingTask`; the intent returns promptly.
        case continued
    }

    public static func route(imageCount: Int,
                             supportsContinuedProcessing: Bool,
                             inlineThreshold: Int = inlineImageThreshold) -> Route {
        guard supportsContinuedProcessing else { return .inline }
        return imageCount <= inlineThreshold ? .inline : .continued
    }

    // MARK: Task identifiers

    /// The Info.plist `BGTaskSchedulerPermittedIdentifiers` entry — wildcard
    /// notation, as continued-processing identifiers must be unique per
    /// submission (registering the same identifier twice kills the app).
    public static func wildcardIdentifier(bundleID: String) -> String {
        "\(bundleID).stitch.*"
    }

    /// A concrete per-job identifier under the wildcard.
    public static func taskIdentifier(bundleID: String, token: String = UUID().uuidString) -> String {
        "\(bundleID).stitch.\(token)"
    }

    /// True when `identifier` falls under `wildcardIdentifier(bundleID:)` —
    /// the invariant that keeps submissions permitted by the Info.plist.
    public static func identifierMatchesWildcard(_ identifier: String, bundleID: String) -> Bool {
        let prefix = "\(bundleID).stitch."
        return identifier.hasPrefix(prefix) && identifier.count > prefix.count
    }

    // MARK: Submission ladder

    /// One concrete submission shape: which resources to request and which
    /// scheduler strategy to use (`queued == false` → `.fail`, the strategy
    /// that reports contention as an error instead of silently deferring).
    public struct Attempt: Equatable, Sendable {
        /// Request the background-GPU resource (`.gpu`); needs the
        /// `com.apple.developer.background-tasks.continued-processing.gpu`
        /// entitlement and device support.
        public var useGPU: Bool
        /// `.queue` strategy — wait in the scheduler's queue under load —
        /// instead of `.fail`.
        public var queued: Bool
        public init(useGPU: Bool, queued: Bool) {
            self.useGPU = useGPU
            self.queued = queued
        }
    }

    /// The scheduler's rejection reasons (mirrors `BGTaskSchedulerErrorCode`
    /// without importing BackgroundTasks).
    public enum SubmissionFailure: Equatable, Sendable {
        /// Identifier/entitlement/user-denied (`notPermitted`). When the
        /// attempt asked for the GPU this usually means the GPU resource
        /// specifically (no entitlement, or unsupported hardware).
        case notPermitted
        /// `.fail` strategy under system load (`immediateRunIneligible`).
        case immediateRunIneligible
        case tooManyPendingTaskRequests
        case unavailable
        case other
    }

    /// First submission: ask for everything that's plausibly available —
    /// GPU when the device + entitlement allow it, `.fail` strategy so
    /// contention surfaces as a recoverable error rather than a silent queue.
    public static func firstAttempt(deviceSupportsGPU: Bool, hasGPUEntitlement: Bool) -> Attempt {
        Attempt(useGPU: deviceSupportsGPU && hasGPUEntitlement, queued: false)
    }

    /// The recovery ladder. Returns the next submission to try, or `nil` when
    /// submission should stop and the caller falls back
    /// (`fallbackAfterExhaustedSubmission`).
    ///
    ///   gpu rejected (`notPermitted`)        → drop the GPU resource, but
    ///                                          ONLY when the workload can
    ///                                          survive without it (see
    ///                                          `canRunWithoutGPU`)
    ///   busy under `.fail`                   → retry with `.queue`
    ///   busy under `.queue` / anything else  → give up, fall back
    ///
    /// `canRunWithoutGPU`: a foreground submission tolerates a CPU-only task
    /// (the engine keeps the GPU while the user stays in the app); a
    /// BACKGROUND submission must not drop the GPU ask — a Metal stitch in a
    /// CPU-only continued task is guaranteed to die (build 129 inside the
    /// pill), so the hop fallback is strictly better.
    public static func nextAttempt(after attempt: Attempt,
                                   failure: SubmissionFailure,
                                   canRunWithoutGPU: Bool) -> Attempt? {
        switch failure {
        case .notPermitted:
            // Only the GPU resource is recoverable; without it, notPermitted
            // means the identifier/user settings — resubmitting can't help.
            return (attempt.useGPU && canRunWithoutGPU)
                ? Attempt(useGPU: false, queued: attempt.queued) : nil
        case .immediateRunIneligible:
            return attempt.queued ? nil : Attempt(useGPU: attempt.useGPU, queued: true)
        case .tooManyPendingTaskRequests, .unavailable, .other:
            return nil
        }
    }

    // MARK: Progress

    /// Map a pipeline fraction (0…1) onto an `NSProgress` unit count.
    /// Continued-processing tasks that look stalled are force-expired by the
    /// scheduler, so the mapping clamps garbage (NaN/negative/overshoot)
    /// instead of ever rewinding the pill.
    public static func progressUnits(fraction: Double, total: Int64 = 100) -> Int64 {
        guard total > 0, fraction > 0 else { return 0 }   // NaN/negative → 0
        guard fraction < 1 else { return total }          // overshoot/+inf → done
        return min(total, Int64((fraction * Double(total)).rounded()))
    }
}
