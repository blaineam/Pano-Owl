import Testing
@testable import PanoCapture

struct CaptureGuidanceTests {

    private func plan() -> CapturePlan {
        CapturePlan(geometry: .rotational, projection: .spherical,
                    horizontalFOV: 60, verticalFOV: 45,
                    horizontalSweep: 360, verticalSweep: 0, overlap: 0.3, tolerance: 4)
    }

    @Test("Wrap handles the 360° seam")
    func wrap() {
        let g = CaptureGuidance(plan: plan())
        #expect(abs(g.wrapDegrees(350) - (-10)) < 1e-6)
        #expect(abs(g.wrapDegrees(-350) - 10) < 1e-6)
        #expect(abs(g.wrapDegrees(10) - 10) < 1e-6)
    }

    @Test("Next target is the nearest uncaptured; on-target within tolerance")
    func nextAndOnTarget() {
        var g = CaptureGuidance(plan: plan())
        let first = try! #require(g.nextTarget(yaw: 1, pitch: 0))
        #expect(first.yawDegrees == 0)
        #expect(g.isOnTarget(first, yaw: 2, pitch: 1))      // within 4°
        #expect(!g.isOnTarget(first, yaw: 30, pitch: 0))    // far off

        g.markCaptured(first.id)
        let second = try! #require(g.nextTarget(yaw: 1, pitch: 0))
        #expect(second.id != first.id)                       // skips captured
    }

    @Test("Nudge points toward the target and clamps")
    func nudge() {
        let g = CaptureGuidance(plan: plan())
        let targets = g.plan.targets
        let t = targets[2]                                   // some yaw to the right
        let n = g.nudge(to: t, yaw: 0, pitch: 0)
        #expect(n.x > 0)                                     // move right toward it
        #expect(n.x <= 1 && n.x >= -1)
    }

    @Test("Sticky target: doesn't flip to a neighbour on a small nudge past midpoint")
    func stickyTarget() {
        let g = CaptureGuidance(plan: plan())
        let ts = g.plan.targets.sorted { $0.yawDegrees < $1.yawDegrees }
        let a = ts[0], b = ts[1]                       // two adjacent targets
        let mid = (a.yawDegrees + b.yawDegrees) / 2

        // Aiming at A, A is the choice.
        #expect(g.stableTarget(current: nil, yaw: a.yawDegrees, pitch: 0)?.id == a.id)
        // Drift just past the midpoint toward B: without hysteresis the nearest flips
        // to B; with it, A is held (B isn't 30% closer yet).
        let held = g.stableTarget(current: a.id, yaw: mid + 1, pitch: 0)
        #expect(held?.id == a.id, "should hold A, got \(held?.id ?? -1)")
        // Move clearly into B's basin: now it switches.
        let switched = g.stableTarget(current: a.id, yaw: b.yawDegrees - 2, pitch: 0)
        #expect(switched?.id == b.id)
    }

    @Test("Sticky target skips the current once it's captured")
    func stickyAfterCapture() {
        var g = CaptureGuidance(plan: plan())
        let ts = g.plan.targets.sorted { $0.yawDegrees < $1.yawDegrees }
        g.markCaptured(ts[0].id)
        // Even aiming right at the captured target, it won't be chosen again.
        #expect(g.stableTarget(current: ts[0].id, yaw: ts[0].yawDegrees, pitch: 0)?.id != ts[0].id)
    }

    @Test("Contiguous targeting grows from captured cells (king-move), not nearest-to-aim")
    func contiguous() {
        var g = CaptureGuidance(plan: plan())   // single 360° row, columns in id order
        let lastCol = g.plan.columns - 1
        g.markCaptured(0)                        // captured the first column
        // Aiming at a FAR column: plain nearest jumps there…
        let near = try! #require(g.nextTarget(yaw: 200, pitch: 0, contiguous: false))
        #expect(near.id != 1 && near.id != lastCol)
        // …but contiguous restricts to a cell adjacent to a captured one. On a wrapping
        // 360° row, column 0's neighbours are column 1 AND the last column (seam wrap).
        let grown = try! #require(g.nextTarget(yaw: 200, pitch: 0, contiguous: true))
        #expect(grown.id == 1 || grown.id == lastCol)
    }

    @Test("Frontier is the 4-neighbour perimeter (vertical/horizontal), not diagonals")
    func frontier() {
        var g = CaptureGuidance(plan: CapturePlan(geometry: .rotational, projection: .spherical,
            horizontalFOV: 60, verticalFOV: 60, horizontalSweep: 90, verticalSweep: 90,
            overlap: 0.3, tolerance: 4))
        #expect(g.plan.columns == 3)        // id = row*3 + col for the math below
        #expect(g.frontierTargets().isEmpty) // nothing offered until something is captured
        g.markCaptured(4)                    // a middle cell (row 1, col 1)
        let ids = Set(g.frontierTargets().map(\.id))
        #expect(ids == [1, 3, 5, 7])         // up/down/left/right only — no diagonals
    }

    @Test("Completion tracks captured set")
    func completion() {
        var g = CaptureGuidance(plan: plan())
        #expect(!g.isComplete)
        for t in g.plan.targets { g.markCaptured(t.id) }
        #expect(g.isComplete)
        #expect(g.fraction == 1)
    }

    @Test("Un-mark (redo) frees a target again")
    func unmark() {
        var g = CaptureGuidance(plan: plan())
        let id = g.plan.targets[0].id
        g.markCaptured(id); #expect(g.isCaptured(id))
        g.unmarkCaptured(id)
        #expect(!g.isCaptured(id))
        #expect(g.capturedCount == 0)
    }
}
