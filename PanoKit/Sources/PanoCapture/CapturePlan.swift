import Foundation
import PanoTypes

/// A grid of capture targets the assistant guides the user through. The reticle
/// overlay (Step 4 UI) walks these in order; CoreMotion attitude is matched
/// against each target's yaw/pitch to decide when a frame is "on target".
public struct CapturePlan: Sendable, Equatable {

    /// One aim point, in degrees relative to the start orientation.
    public struct Target: Sendable, Equatable, Identifiable {
        public let id: Int
        public let yawDegrees: Double   // left/right
        public let pitchDegrees: Double // up/down
        public init(id: Int, yawDegrees: Double, pitchDegrees: Double) {
            self.id = id; self.yawDegrees = yawDegrees; self.pitchDegrees = pitchDegrees
        }
    }

    public let geometry: CaptureGeometry
    public let projection: PanoProjection
    public let rows: Int
    public let columns: Int
    public let targets: [Target]
    /// Required attitude proximity (deg) for a target to count as captured.
    public let tolerance: Double
    /// True for a full-circle sweep: the last column is adjacent to the first, so the
    /// grid closes into a ring (dots appear in both directions and don't pop up forever).
    public let wrapsHorizontally: Bool

    /// Build a row×column grid sized to the desired horizontal/vertical sweep,
    /// honoring ~`overlap` fraction between adjacent frames at the given FOV.
    public init(geometry: CaptureGeometry,
                projection: PanoProjection,
                horizontalFOV: Double,
                verticalFOV: Double,
                horizontalSweep: Double = 360,
                verticalSweep: Double = 0,
                overlap: Double = 0.3,
                tolerance: Double = 4) {
        self.geometry = geometry
        self.projection = projection
        self.tolerance = tolerance

        let rawStepX = max(1, horizontalFOV * (1 - overlap))
        let stepY = max(1, verticalFOV * (1 - overlap))
        let wraps = horizontalSweep >= 359
        let cols: Int
        let stepX: Double
        if wraps {
            // Divide the full circle EVENLY so the last cell + step lands back on the
            // first (no overlapping near-duplicate cell at the seam).
            cols = max(2, Int((360.0 / rawStepX).rounded()))
            stepX = 360.0 / Double(cols)
        } else {
            cols = max(1, Int((horizontalSweep / rawStepX).rounded(.up)))
            stepX = rawStepX
        }
        let rws = max(1, Int((verticalSweep / stepY).rounded(.up)) + 1)
        self.rows = rws
        self.columns = cols
        self.wrapsHorizontally = wraps

        var t: [Target] = []
        var id = 0
        for r in 0..<rws {
            let pitch = (Double(r) - Double(rws - 1) / 2) * stepY
            for c in 0..<cols {
                let yaw = Double(c) * stepX
                t.append(Target(id: id, yawDegrees: yaw, pitchDegrees: pitch))
                id += 1
            }
        }
        self.targets = t
    }

    /// A plain `cols × rows` grid (no angular meaning) for PLANAR capture — the caller
    /// maps each cell id to a metric position on the detected surface. Cell coordinates
    /// are stored as the (column, row) index in yaw/pitch.
    public init(planarGrid cols: Int, rows: Int, tolerance: Double = 4) {
        self.geometry = .planar
        self.projection = .planar
        self.tolerance = tolerance
        self.rows = rows
        self.columns = cols
        self.wrapsHorizontally = false
        var t: [Target] = []
        var id = 0
        for r in 0..<rows {
            for c in 0..<cols {
                t.append(Target(id: id, yawDegrees: Double(c), pitchDegrees: Double(r)))
                id += 1
            }
        }
        self.targets = t
    }
}
