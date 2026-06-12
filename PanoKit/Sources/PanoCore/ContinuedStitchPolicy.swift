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
/// `IntentForegroundGate` still runs FIRST — continued-processing tasks can
/// only be submitted on behalf of the *foregrounded* app, so the hop remains
/// the entry ticket; this policy decides what happens once we're forward.
public enum ContinuedStitchPolicy {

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
    /// submission should stop and the stitch must run inline (bounded — the
    /// foreground hop already happened, so this is exactly build 130's
    /// behavior as the last resort).
    ///
    ///   gpu rejected (`notPermitted`)        → drop the GPU resource
    ///   busy under `.fail`                   → retry with `.queue`
    ///   busy under `.queue` / anything else  → give up, run inline
    public static func nextAttempt(after attempt: Attempt,
                                   failure: SubmissionFailure) -> Attempt? {
        switch failure {
        case .notPermitted:
            // Only the GPU resource is recoverable; without it, notPermitted
            // means the identifier/user settings — resubmitting can't help.
            return attempt.useGPU ? Attempt(useGPU: false, queued: attempt.queued) : nil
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
