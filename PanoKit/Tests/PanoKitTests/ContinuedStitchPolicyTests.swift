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

    /// GPU rejection drops the GPU resource (entitlement missing from the
    /// profile, or unsupported hardware) but keeps submitting.
    @Test func gpuRejectionDropsGPUAndRetries() {
        let next = ContinuedStitchPolicy.nextAttempt(after: .init(useGPU: true, queued: false),
                                                     failure: .notPermitted)
        #expect(next == .init(useGPU: false, queued: false))
    }

    /// notPermitted WITHOUT the GPU resource is terminal — identifier or user
    /// settings; resubmitting can't fix it. Run inline (bounded).
    @Test func nonGPUNotPermittedFallsBackInline() {
        #expect(ContinuedStitchPolicy.nextAttempt(after: .init(useGPU: false, queued: false),
                                                  failure: .notPermitted) == nil)
    }

    /// System busy under `.fail` → retry queued (keeping the GPU ask).
    @Test func busySystemFallsBackToQueueStrategy() {
        let next = ContinuedStitchPolicy.nextAttempt(after: .init(useGPU: true, queued: false),
                                                     failure: .immediateRunIneligible)
        #expect(next == .init(useGPU: true, queued: true))
    }

    /// Busy even when queued, scheduler full, or unknown errors → inline.
    @Test func terminalFailuresFallBackInline() {
        #expect(ContinuedStitchPolicy.nextAttempt(after: .init(useGPU: false, queued: true),
                                                  failure: .immediateRunIneligible) == nil)
        #expect(ContinuedStitchPolicy.nextAttempt(after: .init(useGPU: true, queued: false),
                                                  failure: .tooManyPendingTaskRequests) == nil)
        #expect(ContinuedStitchPolicy.nextAttempt(after: .init(useGPU: true, queued: false),
                                                  failure: .unavailable) == nil)
        #expect(ContinuedStitchPolicy.nextAttempt(after: .init(useGPU: false, queued: false),
                                                  failure: .other) == nil)
    }

    /// The ladder terminates: from any attempt, any failure sequence reaches
    /// `nil` (inline) within a bounded number of steps — no submit loop.
    @Test func ladderAlwaysTerminates() {
        let failures: [ContinuedStitchPolicy.SubmissionFailure] =
            [.notPermitted, .immediateRunIneligible, .tooManyPendingTaskRequests, .unavailable, .other]
        for gpu in [true, false] {
            for queued in [true, false] {
                for failure in failures {
                    var attempt: ContinuedStitchPolicy.Attempt? = .init(useGPU: gpu, queued: queued)
                    var steps = 0
                    while let a = attempt, steps < 10 {
                        attempt = ContinuedStitchPolicy.nextAttempt(after: a, failure: failure)
                        // A "next attempt" must always be a different shape —
                        // resubmitting the identical request would loop.
                        #expect(attempt != a)
                        steps += 1
                    }
                    #expect(attempt == nil, "ladder must end at inline for \(gpu)/\(queued)/\(failure)")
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
