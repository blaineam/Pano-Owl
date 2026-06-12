import Testing
import Foundation
@testable import PanoCore

/// Pins for the 2026-06-12 build-130 Shortcuts QA failure: the foreground hop
/// landed but an 18 × 12 MP stitch still died — Shortcuts won't wait out a
/// multi-minute `perform()`. Big jobs must hand off to a continued-processing
/// task and return promptly; small jobs keep today's return-the-file fast
/// path. These tests pin the routing threshold, the submission recovery
/// ladder, the identifier/wildcard invariant, and the progress clamping that
/// keeps the system pill from stalling (stalled tasks get force-expired).
struct ContinuedStitchPolicyTests {

    // MARK: Entry routing (build 132 — TRUE background)

    /// THE build-132 contract: a background invocation submits the
    /// continued-processing task directly — no foreground hop, no app
    /// opening — regardless of job size (Metal can never run inline in a
    /// background-launched process; build 129's failure).
    @Test func backgroundInvocationsAlwaysSubmitContinuedProcessing() {
        for count in [2, ContinuedStitchPolicy.inlineImageThreshold, 18, 50] {
            #expect(ContinuedStitchPolicy.entryRoute(isForeground: false,
                                                     imageCount: count,
                                                     supportsContinuedProcessing: true,
                                                     gpuAvailable: true) == .continued,
                    "\(count) frames in the background must submit, never stitch inline")
        }
    }

    /// Foreground keeps the build-131 split: small inline (file returned to
    /// Shortcuts for chaining), big continued.
    @Test func foregroundKeepsInlineFastPathForSmallJobs() {
        #expect(ContinuedStitchPolicy.entryRoute(isForeground: true,
                                                 imageCount: ContinuedStitchPolicy.inlineImageThreshold,
                                                 supportsContinuedProcessing: true,
                                                 gpuAvailable: true) == .inline)
        #expect(ContinuedStitchPolicy.entryRoute(isForeground: true,
                                                 imageCount: ContinuedStitchPolicy.inlineImageThreshold + 1,
                                                 supportsContinuedProcessing: true,
                                                 gpuAvailable: true) == .continued)
    }

    /// No continued-processing support: foreground stitches inline; a
    /// background process must hop forward first — it can never run Metal
    /// where it is.
    @Test func withoutContinuedProcessingBackgroundMustHop() {
        #expect(ContinuedStitchPolicy.entryRoute(isForeground: true,
                                                 imageCount: 50,
                                                 supportsContinuedProcessing: false,
                                                 gpuAvailable: true) == .inline)
        #expect(ContinuedStitchPolicy.entryRoute(isForeground: false,
                                                 imageCount: 2,
                                                 supportsContinuedProcessing: false,
                                                 gpuAvailable: true) == .foregroundHop)
    }

    /// Exhausted submission ladder: foreground falls straight to the bounded
    /// inline run; background still needs the hop before any inline run.
    @Test func exhaustedSubmissionFallsBackByMode() {
        #expect(ContinuedStitchPolicy.fallbackAfterExhaustedSubmission(isForeground: true) == .inline)
        #expect(ContinuedStitchPolicy.fallbackAfterExhaustedSubmission(isForeground: false) == .foregroundHop)
    }

    /// The fallback NEVER recurses into another submission — that would loop.
    @Test func fallbackNeverResubmits() {
        for fg in [true, false] {
            #expect(ContinuedStitchPolicy.fallbackAfterExhaustedSubmission(isForeground: fg) != .continued)
        }
    }

    // MARK: Routing

    /// THE regression shape: 18 frames must never run inline again.
    @Test func eighteenFrameJobGoesContinuedProcessing() {
        #expect(ContinuedStitchPolicy.route(imageCount: 18, supportsContinuedProcessing: true) == .continued)
    }

    /// Small jobs keep the fast path — Shortcuts gets the file directly.
    @Test func smallJobsStayInline() {
        for count in 2...ContinuedStitchPolicy.inlineImageThreshold {
            #expect(ContinuedStitchPolicy.route(imageCount: count, supportsContinuedProcessing: true) == .inline,
                    "\(count) frames should stitch inline")
        }
        #expect(ContinuedStitchPolicy.route(imageCount: ContinuedStitchPolicy.inlineImageThreshold + 1,
                                            supportsContinuedProcessing: true) == .continued)
    }

    /// No continued-processing support (macOS, older OS) → inline, never an
    /// unsubmittable handoff.
    @Test func withoutContinuedProcessingEverythingRunsInline() {
        #expect(ContinuedStitchPolicy.route(imageCount: 50, supportsContinuedProcessing: false) == .inline)
    }

    /// A caller-tuned threshold is honored (predicted-duration heuristics).
    @Test func customThresholdIsHonored() {
        #expect(ContinuedStitchPolicy.route(imageCount: 4, supportsContinuedProcessing: true, inlineThreshold: 3) == .continued)
        #expect(ContinuedStitchPolicy.route(imageCount: 3, supportsContinuedProcessing: true, inlineThreshold: 3) == .inline)
    }

    // MARK: Identifiers

    /// Every generated identifier must fall under the Info.plist wildcard —
    /// the invariant that keeps submissions permitted.
    @Test func taskIdentifiersMatchTheInfoPlistWildcard() {
        let bundle = "com.blainemiller.OwlPano"
        #expect(ContinuedStitchPolicy.wildcardIdentifier(bundleID: bundle) == "com.blainemiller.OwlPano.stitch.*")
        let id = ContinuedStitchPolicy.taskIdentifier(bundleID: bundle)
        #expect(ContinuedStitchPolicy.identifierMatchesWildcard(id, bundleID: bundle))
        // Unique per submission — registering the same identifier twice kills the app.
        #expect(id != ContinuedStitchPolicy.taskIdentifier(bundleID: bundle))
        // The bare wildcard prefix (no token) is NOT a valid concrete identifier.
        #expect(!ContinuedStitchPolicy.identifierMatchesWildcard("\(bundle).stitch.", bundleID: bundle))
        #expect(!ContinuedStitchPolicy.identifierMatchesWildcard("com.other.app.stitch.x", bundleID: bundle))
    }

    // MARK: Submission ladder

    /// First attempt asks for the GPU only when the device + entitlement both
    /// allow it, and always uses `.fail` so contention is a visible error.
    @Test func firstAttemptRequestsGPUOnlyWhenAvailable() {
        #expect(ContinuedStitchPolicy.firstAttempt(deviceSupportsGPU: true, hasGPUEntitlement: true)
                == .init(useGPU: true, queued: false))
        #expect(ContinuedStitchPolicy.firstAttempt(deviceSupportsGPU: false, hasGPUEntitlement: true)
                == .init(useGPU: false, queued: false))
        #expect(ContinuedStitchPolicy.firstAttempt(deviceSupportsGPU: true, hasGPUEntitlement: false)
                == .init(useGPU: false, queued: false))
    }

    /// FOREGROUND GPU rejection drops the GPU resource (entitlement missing
    /// from the profile, or unsupported hardware) but keeps submitting — the
    /// user keeping the app open keeps Metal alive for a CPU-only task.
    @Test func gpuRejectionDropsGPUAndRetriesInForeground() {
        let next = ContinuedStitchPolicy.nextAttempt(after: .init(useGPU: true, queued: false),
                                                     failure: .notPermitted,
                                                     canRunWithoutGPU: true)
        #expect(next == .init(useGPU: false, queued: false))
    }

    /// BACKGROUND GPU rejection is terminal — a Metal stitch inside a
    /// CPU-only continued task in a backgrounded process is build 129 inside
    /// the pill. The hop fallback is strictly better.
    @Test func backgroundGPURejectionNeverDropsToCPUOnly() {
        #expect(ContinuedStitchPolicy.nextAttempt(after: .init(useGPU: true, queued: false),
                                                  failure: .notPermitted,
                                                  canRunWithoutGPU: false) == nil)
    }

    /// Background invocation without GPU availability (device unsupported or
    /// entitlement absent) must hop, never submit a doomed CPU-only task.
    @Test func backgroundWithoutGPUAvailabilityHopsForeground() {
        #expect(ContinuedStitchPolicy.entryRoute(isForeground: false,
                                                 imageCount: 18,
                                                 supportsContinuedProcessing: true,
                                                 gpuAvailable: false) == .foregroundHop)
        // Foreground is unaffected: big jobs still submit (CPU-only is fine
        // while the user stays in the app).
        #expect(ContinuedStitchPolicy.entryRoute(isForeground: true,
                                                 imageCount: 18,
                                                 supportsContinuedProcessing: true,
                                                 gpuAvailable: false) == .continued)
    }

    /// notPermitted WITHOUT the GPU resource is terminal — identifier or user
    /// settings; resubmitting can't fix it. Run inline (bounded).
    @Test func nonGPUNotPermittedFallsBackInline() {
        #expect(ContinuedStitchPolicy.nextAttempt(after: .init(useGPU: false, queued: false),
                                                  failure: .notPermitted,
                                                  canRunWithoutGPU: true) == nil)
    }

    /// System busy under `.fail` → retry queued (keeping the GPU ask).
    @Test func busySystemFallsBackToQueueStrategy() {
        let next = ContinuedStitchPolicy.nextAttempt(after: .init(useGPU: true, queued: false),
                                                     failure: .immediateRunIneligible,
                                                     canRunWithoutGPU: true)
        #expect(next == .init(useGPU: true, queued: true))
    }

    /// Busy even when queued, scheduler full, or unknown errors → inline.
    @Test func terminalFailuresFallBackInline() {
        #expect(ContinuedStitchPolicy.nextAttempt(after: .init(useGPU: false, queued: true),
                                                  failure: .immediateRunIneligible,
                                                  canRunWithoutGPU: true) == nil)
        #expect(ContinuedStitchPolicy.nextAttempt(after: .init(useGPU: true, queued: false),
                                                  failure: .tooManyPendingTaskRequests,
                                                  canRunWithoutGPU: true) == nil)
        #expect(ContinuedStitchPolicy.nextAttempt(after: .init(useGPU: true, queued: false),
                                                  failure: .unavailable,
                                                  canRunWithoutGPU: false) == nil)
        #expect(ContinuedStitchPolicy.nextAttempt(after: .init(useGPU: false, queued: false),
                                                  failure: .other,
                                                  canRunWithoutGPU: true) == nil)
    }

    /// The ladder terminates: from any attempt, any failure sequence reaches
    /// `nil` (inline) within a bounded number of steps — no submit loop.
    @Test func ladderAlwaysTerminates() {
        let failures: [ContinuedStitchPolicy.SubmissionFailure] =
            [.notPermitted, .immediateRunIneligible, .tooManyPendingTaskRequests, .unavailable, .other]
        for gpu in [true, false] {
            for queued in [true, false] {
                for canRunWithoutGPU in [true, false] {
                    for failure in failures {
                        var attempt: ContinuedStitchPolicy.Attempt? = .init(useGPU: gpu, queued: queued)
                        var steps = 0
                        while let a = attempt, steps < 10 {
                            attempt = ContinuedStitchPolicy.nextAttempt(after: a, failure: failure,
                                                                        canRunWithoutGPU: canRunWithoutGPU)
                            // A "next attempt" must always be a different shape —
                            // resubmitting the identical request would loop.
                            #expect(attempt != a)
                            steps += 1
                        }
                        #expect(attempt == nil,
                                "ladder must end at fallback for \(gpu)/\(queued)/\(canRunWithoutGPU)/\(failure)")
                    }
                }
            }
        }
    }

    // MARK: Progress mapping

    /// The pill must move monotonically and never read garbage — stalled or
    /// rewinding progress gets the task force-expired by the scheduler.
    @Test func progressUnitsClampGarbage() {
        #expect(ContinuedStitchPolicy.progressUnits(fraction: 0) == 0)
        #expect(ContinuedStitchPolicy.progressUnits(fraction: 0.5) == 50)
        #expect(ContinuedStitchPolicy.progressUnits(fraction: 1) == 100)
        #expect(ContinuedStitchPolicy.progressUnits(fraction: -0.2) == 0)
        #expect(ContinuedStitchPolicy.progressUnits(fraction: 1.7) == 100)
        #expect(ContinuedStitchPolicy.progressUnits(fraction: .nan) == 0)
        #expect(ContinuedStitchPolicy.progressUnits(fraction: .infinity) == 100)
        #expect(ContinuedStitchPolicy.progressUnits(fraction: 0.5, total: 0) == 0)
        #expect(ContinuedStitchPolicy.progressUnits(fraction: 0.337, total: 1000) == 337)
    }
}
