import Testing
import Foundation
import PanoTypes
import PanoCapture
import PanoCore

/// The guided-capture grid, the target-picking logic that drives the reticle, and the
/// routing/submission policy for continued stitching. All pure decisions, but they are what
/// the capture screen and the Shortcuts runner act on, so each is pinned by the concrete
/// answer a user would see (which dot is next, which route a job takes, which retry follows).
struct CaptureLogicHostTests {

    // MARK: CapturePlan

    @Test("A 360 sweep divides the circle evenly and closes the ring")
    func fullCircleGrid() {
        let plan = CapturePlan(geometry: .rotational, projection: .spherical,
                               horizontalFOV: 60, verticalFOV: 45)
        // step = 60 * 0.7 = 42 deg -> round(360/42) = 9 columns, evenly 40 deg apart.
        #expect(plan.columns == 9 && plan.rows == 1)
        #expect(plan.wrapsHorizontally)
        #expect(plan.targets.count == 9)
        let yaws = plan.targets.map(\.yawDegrees)
        #expect(yaws.first == 0 && abs((yaws.last ?? 0) - 320) < 1e-9)
        #expect(zip(yaws, yaws.dropFirst()).allSatisfy { abs($1 - $0 - 40) < 1e-9 })
        #expect(plan.targets.map(\.id) == Array(0..<9))
        #expect(plan.targets.allSatisfy { $0.pitchDegrees == 0 })
    }

    @Test("A partial sweep rounds up and stays open; extra rows centre on the horizon")
    func partialAndMultiRow() {
        let plan = CapturePlan(geometry: .rotational, projection: .cylindrical,
                               horizontalFOV: 60, verticalFOV: 40,
                               horizontalSweep: 120, verticalSweep: 56, overlap: 0.3, tolerance: 6)
        #expect(!plan.wrapsHorizontally)
        #expect(plan.columns == 3, "ceil(120 / 42)")
        // stepY = 28 -> ceil(56/28) + 1 = 3 rows at -28, 0, +28.
        #expect(plan.rows == 3 && plan.targets.count == 9)
        let pitches = Set(plan.targets.map(\.pitchDegrees))
        #expect(pitches == [-28, 0, 28])
        #expect(plan.tolerance == 6)
        #expect(plan.projection == .cylindrical && plan.geometry == .rotational)
    }

    @Test("A tiny field of view cannot produce a degenerate grid")
    func degenerateFOV() {
        let plan = CapturePlan(geometry: .rotational, projection: .spherical,
                               horizontalFOV: 0.1, verticalFOV: 0.1, horizontalSweep: 10, verticalSweep: 0)
        #expect(plan.columns >= 1 && plan.rows >= 1)
        #expect(!plan.targets.isEmpty)
        let wide = CapturePlan(geometry: .rotational, projection: .spherical, horizontalFOV: 400, verticalFOV: 400)
        #expect(wide.columns >= 2, "a closed ring needs at least two cells")
    }

    @Test("A planar grid is a plain cols x rows lattice in row-major order")
    func planarGrid() {
        let plan = CapturePlan(planarGrid: 4, rows: 2)
        #expect(plan.geometry == .planar && plan.projection == .planar)
        #expect(plan.columns == 4 && plan.rows == 2 && plan.targets.count == 8)
        #expect(!plan.wrapsHorizontally)
        #expect(plan.targets[5].yawDegrees == 1 && plan.targets[5].pitchDegrees == 1)
        #expect(plan.targets[3].yawDegrees == 3 && plan.targets[3].pitchDegrees == 0)
    }

    // MARK: CaptureGuidance

    private func ring() -> CaptureGuidance {
        CaptureGuidance(plan: CapturePlan(geometry: .rotational, projection: .spherical,
                                          horizontalFOV: 60, verticalFOV: 45))
    }

    @Test("Progress counts captured cells and completes only when all are done")
    func progress() {
        var g = ring()
        #expect(g.total == 9 && g.capturedCount == 0 && !g.isComplete && g.fraction == 0)
        g.markCaptured(0); g.markCaptured(0); g.markCaptured(4)
        #expect(g.capturedCount == 2, "marking twice must not double count")
        #expect(g.isCaptured(4) && !g.isCaptured(5))
        g.unmarkCaptured(4)
        #expect(!g.isCaptured(4) && g.capturedCount == 1)
        for id in 0..<9 { g.markCaptured(id) }
        #expect(g.isComplete && g.fraction == 1)
        #expect(g.nextTarget(yaw: 0, pitch: 0) == nil, "nothing left to aim at")
    }

    @Test("Contiguous mode grows the captured region and wraps across the seam")
    func contiguousGrowth() {
        var g = ring()
        #expect(g.frontierTargets().isEmpty)
        g.markCaptured(0)
        // On a closed ring, cell 0 neighbours both 1 and 8.
        #expect(Set(g.frontierTargets().map(\.id)) == [1, 8])
        // Aiming at 160 deg (cell 4) but contiguous: the pick must still be adjacent to what is done.
        let free = (g.nextTarget(yaw: 160, pitch: 0))
        let tied = (g.nextTarget(yaw: 160, pitch: 0, contiguous: true))
        #expect(free?.id == 4)
        #expect([1, 8].contains(tied?.id ?? -1), "contiguous pick \(tied?.id ?? -1) is not next to a captured cell")

        // An open (planar) grid does not wrap: corner cells only see their lattice neighbours.
        var flat = CaptureGuidance(plan: CapturePlan(planarGrid: 3, rows: 3))
        flat.markCaptured(0)
        #expect(Set(flat.frontierTargets().map(\.id)) == [1, 3])
        // When nothing is adjacent (everything adjacent already taken) it falls back to any uncaptured cell.
        var corner = CaptureGuidance(plan: CapturePlan(planarGrid: 2, rows: 1))
        corner.markCaptured(0)
        corner.markCaptured(1)
        #expect(corner.nextTarget(yaw: 0, pitch: 0, contiguous: true) == nil)
    }

    @Test("Angles wrap through the seam in both directions")
    func wrapping() {
        let g = ring()
        #expect(g.wrapDegrees(190) == -170)
        #expect(g.wrapDegrees(-190) == 170)
        #expect(g.wrapDegrees(180) == 180)
        #expect(g.wrapDegrees(-180) == 180)
        #expect(g.wrapDegrees(720) == 0)
        // Standing at yaw 355 the nearest cell is cell 0 (5 deg away), not cell 8 at 320.
        #expect(g.nextTarget(yaw: 355, pitch: 0)?.id == 0)
        #expect(g.isOnTarget(g.plan.targets[0], yaw: 358, pitch: 1))
        #expect(!g.isOnTarget(g.plan.targets[0], yaw: 20, pitch: 0))
    }

    @Test("The nudge points the short way round and saturates")
    func nudgeDirection() {
        let g = ring()
        let t0 = g.plan.targets[0]
        let left = g.nudge(to: t0, yaw: 10, pitch: 0)
        #expect(left.x < 0 && left.y == 0, "target is to the left of yaw 10")
        let wrapped = g.nudge(to: t0, yaw: 350, pitch: 0)
        #expect(wrapped.x > 0, "from 350 the short way to 0 is right, got \(wrapped.x)")
        let far = g.nudge(to: g.plan.targets[4], yaw: 0, pitch: 40)
        #expect(far.x == 1 && far.y == -1, "saturates at +-1: \(far)")
        let on = g.nudge(to: t0, yaw: 0, pitch: 0)
        #expect(on.x == 0 && on.y == 0)
    }

    @Test("The sticky target keeps the current dot until another is clearly closer")
    func stickyTargetHysteresis() {
        var g = ring()
        let a = g.plan.targets[0], b = g.plan.targets[1]
        let mid = (a.yawDegrees + b.yawDegrees) / 2
        #expect(g.stableTarget(current: nil, yaw: a.yawDegrees, pitch: 0)?.id == a.id)
        #expect(g.stableTarget(current: a.id, yaw: mid + 1, pitch: 0)?.id == a.id, "held through a small drift")
        #expect(g.stableTarget(current: a.id, yaw: b.yawDegrees - 2, pitch: 0)?.id == b.id, "switches once B is clearly closer")
        g.markCaptured(a.id)
        #expect(g.stableTarget(current: a.id, yaw: a.yawDegrees, pitch: 0)?.id != a.id, "a captured current is dropped")
    }

    // MARK: ContinuedStitchPolicy

    @Test("Entry routing: foreground small jobs run inline, big ones continue, background hops")
    func entryRouting() {
        typealias P = ContinuedStitchPolicy
        #expect(P.entryRoute(isForeground: true, imageCount: 3, supportsContinuedProcessing: true) == .inline)
        #expect(P.entryRoute(isForeground: true, imageCount: 40, supportsContinuedProcessing: true) == .continued)
        #expect(P.entryRoute(isForeground: true, imageCount: 40, supportsContinuedProcessing: false) == .inline)
        #expect(P.entryRoute(isForeground: false, imageCount: 40, supportsContinuedProcessing: true) == .foregroundHop)
        #expect(P.entryRoute(isForeground: false, imageCount: 2, supportsContinuedProcessing: true) == .inline)
        #expect(P.entryRoute(isForeground: true, imageCount: 6, supportsContinuedProcessing: true) == .inline, "threshold is inclusive")
        #expect(P.entryRoute(isForeground: true, imageCount: 7, supportsContinuedProcessing: true) == .continued)
        #expect(P.entryRoute(isForeground: true, imageCount: 7, supportsContinuedProcessing: true, inlineThreshold: 10) == .inline)
        #expect(P.fallbackAfterExhaustedSubmission() == .inline)
        #expect(P.route(imageCount: 5, supportsContinuedProcessing: true) == .inline)
        #expect(P.route(imageCount: 50, supportsContinuedProcessing: true) == .continued)
        #expect(P.route(imageCount: 50, supportsContinuedProcessing: false) == .inline)
    }

    @Test("Task identifiers are scoped to the bundle and recognised by the wildcard")
    func identifiers() {
        typealias P = ContinuedStitchPolicy
        let bundle = "com.example.pano"
        #expect(P.wildcardIdentifier(bundleID: bundle) == "com.example.pano.stitch.*")
        let id = P.taskIdentifier(bundleID: bundle, token: "abc")
        #expect(id == "com.example.pano.stitch.abc")
        #expect(P.identifierMatchesWildcard(id, bundleID: bundle))
        #expect(!P.identifierMatchesWildcard("com.example.pano.stitch.", bundleID: bundle), "empty token is not a job")
        #expect(!P.identifierMatchesWildcard("com.other.stitch.abc", bundleID: bundle))
        #expect(P.taskIdentifier(bundleID: bundle) != P.taskIdentifier(bundleID: bundle), "default tokens are unique")
    }

    @Test("The submission ladder drops the GPU once, queues once, then gives up")
    func submissionLadder() {
        typealias P = ContinuedStitchPolicy
        #expect(P.firstAttempt(deviceSupportsGPU: true, hasGPUEntitlement: true) == .init(useGPU: true, queued: false))
        #expect(P.firstAttempt(deviceSupportsGPU: true, hasGPUEntitlement: false).useGPU == false)
        #expect(P.firstAttempt(deviceSupportsGPU: false, hasGPUEntitlement: true).useGPU == false)

        let gpu = P.Attempt(useGPU: true, queued: false)
        #expect(P.nextAttempt(after: gpu, failure: .notPermitted, canRunWithoutGPU: true) == .init(useGPU: false, queued: false))
        #expect(P.nextAttempt(after: gpu, failure: .notPermitted, canRunWithoutGPU: false) == nil)
        let cpu = P.Attempt(useGPU: false, queued: false)
        #expect(P.nextAttempt(after: cpu, failure: .notPermitted, canRunWithoutGPU: true) == nil, "nothing left to drop")
        #expect(P.nextAttempt(after: cpu, failure: .immediateRunIneligible, canRunWithoutGPU: true) == .init(useGPU: false, queued: true))
        #expect(P.nextAttempt(after: .init(useGPU: true, queued: true), failure: .immediateRunIneligible, canRunWithoutGPU: true) == nil)
        for failure in [P.SubmissionFailure.tooManyPendingTaskRequests, .unavailable, .other] {
            #expect(P.nextAttempt(after: gpu, failure: failure, canRunWithoutGPU: true) == nil)
        }
        #expect(P.shouldWatchdog(.init(useGPU: false, queued: false)))
        #expect(!P.shouldWatchdog(.init(useGPU: false, queued: true)), "a queued request legitimately waits")
        #expect(P.handlerWatchdogSeconds > 0)
    }

    @Test("Progress units clamp, round and survive junk input")
    func progressUnits() {
        typealias P = ContinuedStitchPolicy
        #expect(P.progressUnits(fraction: 0) == 0)
        #expect(P.progressUnits(fraction: 0.456) == 46)
        #expect(P.progressUnits(fraction: 1) == 100)
        #expect(P.progressUnits(fraction: 7) == 100)
        #expect(P.progressUnits(fraction: -3) == 0)
        #expect(P.progressUnits(fraction: .nan) == 0)
        #expect(P.progressUnits(fraction: .infinity) == 100)
        #expect(P.progressUnits(fraction: 0.5, total: 1000) == 500)
        #expect(P.progressUnits(fraction: 0.5, total: 0) == 0)
    }
}
