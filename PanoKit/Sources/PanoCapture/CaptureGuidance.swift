import Foundation

/// Pure guidance logic for the motion-guided capture overlay: given the device's
/// current aim (yaw/pitch, degrees) it picks the next target to shoot, says when
/// you're on it, and which way to move. UI-free → unit testable.
public struct CaptureGuidance: Sendable {

    public let plan: CapturePlan
    public private(set) var captured: Set<Int> = []

    public init(plan: CapturePlan) { self.plan = plan }

    public var total: Int { plan.targets.count }
    public var capturedCount: Int { captured.count }
    public var isComplete: Bool { captured.count >= plan.targets.count }
    public var fraction: Double { plan.targets.isEmpty ? 1 : Double(captured.count) / Double(total) }

    public mutating func markCaptured(_ id: Int) { captured.insert(id) }
    public mutating func unmarkCaptured(_ id: Int) { captured.remove(id) }   // redo a frame
    public func isCaptured(_ id: Int) -> Bool { captured.contains(id) }

    /// Nearest not-yet-captured target to the current aim.
    ///
    /// When `contiguous` is set and at least one frame is already captured, the
    /// candidates are restricted to the grid cells **8-adjacent** to a captured cell
    /// (a chess king-move). This makes the guide grow the panorama outward from where
    /// you started one neighbouring cell at a time, instead of sending you to a far
    /// isolated cell — i.e. the purple guide "snaps" to the next relative grid spot.
    public func nextTarget(yaw: Double, pitch: Double, contiguous: Bool = false) -> CapturePlan.Target? {
        let uncaptured = plan.targets.filter { !captured.contains($0.id) }
        let pool: [CapturePlan.Target]
        if contiguous, !captured.isEmpty {
            let adjacent = uncaptured.filter { t in captured.contains { isAdjacent($0, t.id) } }
            pool = adjacent.isEmpty ? uncaptured : adjacent
        } else {
            pool = uncaptured
        }
        return pool.min { angularDistance($0, yaw: yaw, pitch: pitch) < angularDistance($1, yaw: yaw, pitch: pitch) }
    }

    /// Grid 4-adjacency (vertical OR horizontal neighbour) between two target ids
    /// (row-major over `plan.columns`) — the panorama grows along rows/columns.
    private func isAdjacent(_ a: Int, _ b: Int) -> Bool {
        let cols = max(plan.columns, 1)
        let (ra, ca) = (a / cols, a % cols)
        let (rb, cb) = (b / cols, b % cols)
        guard a != b else { return false }
        // Column distance wraps around the seam on a full-circle plan, so column 0 and
        // the last column are neighbours (dots grow both ways and close the loop).
        var dc = abs(ca - cb)
        if plan.wrapsHorizontally { dc = min(dc, cols - dc) }
        return abs(ra - rb) + dc == 1
    }

    /// The capturable frontier: every not-yet-captured cell that's 4-adjacent to a
    /// captured one — i.e. the perimeter that grows outward as you capture. Empty until
    /// the first frame is taken (the guide only appears once capture has started).
    public func frontierTargets() -> [CapturePlan.Target] {
        guard !captured.isEmpty else { return [] }
        return plan.targets.filter { t in
            !captured.contains(t.id) && captured.contains { isAdjacent($0, t.id) }
        }
    }

    /// Hysteretic target choice for the reticle: keep `current` until it's captured
    /// or another target is clearly closer (distance < `switchRatio` × current's).
    /// This stops the reticle flipping between neighbouring targets — the "it
    /// bounces around when I get close" problem — when you hover near one.
    public func stableTarget(current: Int?, yaw: Double, pitch: Double,
                             switchRatio: Double = 0.7, contiguous: Bool = false) -> CapturePlan.Target? {
        let candidate = nextTarget(yaw: yaw, pitch: pitch, contiguous: contiguous)
        if let cur = current, !captured.contains(cur),
           let curT = plan.targets.first(where: { $0.id == cur }) {
            if let cand = candidate, cand.id != cur,
               angularDistance(cand, yaw: yaw, pitch: pitch) < angularDistance(curT, yaw: yaw, pitch: pitch) * switchRatio {
                return cand
            }
            return curT
        }
        return candidate
    }

    /// Whether the current aim is within tolerance of a target (ready to shoot).
    public func isOnTarget(_ t: CapturePlan.Target, yaw: Double, pitch: Double) -> Bool {
        angularDistance(t, yaw: yaw, pitch: pitch) <= plan.tolerance
    }

    /// Normalized (-1…1) screen-space nudge toward the target: +x = move right,
    /// +y = move down. Used to drive an on-screen arrow / reticle.
    public func nudge(to t: CapturePlan.Target, yaw: Double, pitch: Double) -> (x: Double, y: Double) {
        let dx = wrapDegrees(t.yawDegrees - yaw) / max(plan.tolerance * 4, 1)
        let dy = (t.pitchDegrees - pitch) / max(plan.tolerance * 4, 1)
        return (clamp(dx), clamp(dy))
    }

    // MARK: - Geometry

    func angularDistance(_ t: CapturePlan.Target, yaw: Double, pitch: Double) -> Double {
        let dy = wrapDegrees(t.yawDegrees - yaw)
        let dp = t.pitchDegrees - pitch
        return (dy * dy + dp * dp).squareRoot()
    }

    /// Shortest signed angular difference in degrees, in (-180, 180].
    public func wrapDegrees(_ d: Double) -> Double {
        var v = d.truncatingRemainder(dividingBy: 360)
        if v > 180 { v -= 360 } else if v <= -180 { v += 360 }
        return v
    }

    private func clamp(_ v: Double) -> Double { max(-1, min(1, v)) }
}
