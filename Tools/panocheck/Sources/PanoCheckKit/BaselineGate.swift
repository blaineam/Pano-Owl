import Foundation

/// One metric's movement between the baseline run and this run.
public struct MetricDelta: Sendable, Codable, Equatable {
    public var key: String
    public var direction: MetricDirection
    public var baseline: MetricValue?
    public var current: MetricValue?
    /// `current − baseline` for numeric metrics; nil for categorical ones.
    public var delta: Double?
    /// The movement that was treated as noise (`max(abs, rel × |baseline|) × scale`).
    public var tolerance: Double
    public var isRegression: Bool
    public var isImprovement: Bool
    /// Whether this delta can fail the run, or is reported for information only.
    public var gated: Bool
    public var detail: String?

    public init(key: String, direction: MetricDirection, baseline: MetricValue?, current: MetricValue?,
                delta: Double?, tolerance: Double, isRegression: Bool, isImprovement: Bool,
                gated: Bool, detail: String? = nil) {
        self.key = key; self.direction = direction
        self.baseline = baseline; self.current = current
        self.delta = delta; self.tolerance = tolerance
        self.isRegression = isRegression; self.isImprovement = isImprovement
        self.gated = gated; self.detail = detail
    }
}

/// The full baseline comparison for one case.
public struct CaseComparison: Sendable, Codable, Equatable {
    public var id: String
    public var deltas: [MetricDelta]
    /// In the baseline this case stitched; now it does not.
    public var newFailure: Bool
    /// In the baseline it failed; now it stitches. Reported, never gated.
    public var newlyPassing: Bool
    /// Not in the baseline at all — reported as new, never gated (otherwise
    /// adding a case to the corpus would break the build).
    public var missingFromBaseline: Bool
    /// In the baseline but not in this run — usually `--filter`, so it is only
    /// gated when the run was unfiltered.
    public var missingFromCurrent: Bool

    public init(id: String, deltas: [MetricDelta] = [], newFailure: Bool = false,
                newlyPassing: Bool = false, missingFromBaseline: Bool = false,
                missingFromCurrent: Bool = false) {
        self.id = id; self.deltas = deltas
        self.newFailure = newFailure; self.newlyPassing = newlyPassing
        self.missingFromBaseline = missingFromBaseline
        self.missingFromCurrent = missingFromCurrent
    }

    /// Gated regressions only — this is what sets the exit code.
    public var gatingRegressions: [MetricDelta] { deltas.filter { $0.isRegression && $0.gated } }

    public var regressed: Bool { newFailure || !gatingRegressions.isEmpty }

    /// One-line reasons, for the console and for `CaseRecord.failures`.
    public var failureReasons: [String] {
        var out: [String] = []
        if newFailure { out.append("regression: the stitch now FAILS where the baseline succeeded") }
        for d in gatingRegressions {
            out.append("regression: \(d.key) \(d.detail ?? "moved past tolerance")")
        }
        return out
    }
}

/// Compares a run against a frozen baseline scorecard.
///
/// This — not a table of absolute thresholds — is the primary gate. Absolute
/// numbers move every time the engine's blender, seam finder or mesh warp is
/// touched, so a threshold table would either be permanently stale or
/// permanently loosened. What does NOT legitimately change is "this case got
/// worse than it was yesterday", so that is what fails the build. Per-case
/// `expect` blocks are the secondary gate: they encode the properties that must
/// hold no matter what the numbers drift to (this set must place all 14 frames;
/// that set must be refused outright).
public struct BaselineGate: Sendable {

    /// Multiplies every tolerance. Loosen on a noisy/thermally-throttled machine
    /// (`--tolerance-scale 2`); never below 1 in CI.
    public var toleranceScale: Double
    /// Include the ungated informational metrics (timing, canvas size) in the
    /// gate as well.
    public var gateTiming: Bool
    /// True when `--filter` was used, which makes "missing from this run"
    /// expected rather than suspicious.
    public var runWasFiltered: Bool

    public init(toleranceScale: Double = 1, gateTiming: Bool = false, runWasFiltered: Bool = false) {
        self.toleranceScale = max(toleranceScale, 0)
        self.gateTiming = gateTiming
        self.runWasFiltered = runWasFiltered
    }

    /// Metric-by-metric diff of two measured sets.
    ///
    /// Pure and free of any I/O — this is the function the unit tests hammer,
    /// because a gate that never trips is the failure mode this whole tool is
    /// meant to prevent.
    public func compare(current: MetricSet, baseline: MetricSet,
                        overrides: [String: Double] = [:]) -> [MetricDelta] {
        var out: [MetricDelta] = []
        let keys = Set(current.keys).union(baseline.keys).sorted()

        for key in keys {
            guard let descriptor = MetricCatalog.byKey[key] else { continue }
            let b = baseline[key], c = current[key]
            let gated = (descriptor.gated || (gateTiming && descriptor.direction != .informational))
                && descriptor.direction != .informational

            switch (b, c) {
            case (nil, nil):
                continue

            case (.some(let bv), nil):
                // A metric the baseline reported and this run did not. For a
                // quality metric that means scoring stopped happening — which is
                // exactly the "silently shipped bad stitch" hole, so it fails.
                out.append(MetricDelta(
                    key: key, direction: descriptor.direction, baseline: bv, current: nil,
                    delta: nil, tolerance: 0, isRegression: gated, isImprovement: false,
                    gated: gated, detail: "no longer reported (baseline had \(bv.formatted(decimals: descriptor.decimals)))"))

            case (nil, .some(let cv)):
                out.append(MetricDelta(
                    key: key, direction: descriptor.direction, baseline: nil, current: cv,
                    delta: nil, tolerance: 0, isRegression: false, isImprovement: false,
                    gated: false, detail: "new metric, not present in the baseline"))

            case (.some(let bv), .some(let cv)):
                if descriptor.direction == .categorical {
                    let changed = bv != cv
                    let regressed = changed && gated
                    out.append(MetricDelta(
                        key: key, direction: .categorical, baseline: bv, current: cv,
                        delta: nil, tolerance: 0, isRegression: regressed,
                        isImprovement: false, gated: gated,
                        detail: changed ? "changed \(bv.formatted(decimals: 0)) → \(cv.formatted(decimals: 0))" : nil))
                    continue
                }
                guard let bn = bv.number, let cn = cv.number else { continue }
                let delta = cn - bn
                let tol = overrides[key].map { $0 * toleranceScale }
                    ?? descriptor.tolerance(baseline: bn, scale: toleranceScale)

                // How far the metric moved in the direction that is WORSE.
                let worseBy: Double
                switch descriptor.direction {
                case .lowerIsBetter:  worseBy = delta
                case .higherIsBetter: worseBy = -delta
                case .informational, .categorical: worseBy = 0
                }
                let regression = worseBy > tol && gated
                let improvement = worseBy < -max(tol, .leastNonzeroMagnitude)

                let dec = descriptor.decimals
                let detail = String(format: "%.\(dec)f → %.\(dec)f (%+.\(dec)f, tolerance ±%.\(dec)f)",
                                    bn, cn, delta, tol)
                out.append(MetricDelta(
                    key: key, direction: descriptor.direction, baseline: bv, current: cv,
                    delta: delta, tolerance: tol, isRegression: regression,
                    isImprovement: improvement, gated: gated, detail: detail))
            }
        }
        return out
    }

    /// Full comparison for one case, including the outcome-level checks that no
    /// single metric expresses.
    public func compare(current: CaseRecord?, baseline: CaseRecord?,
                        overrides: [String: Double] = [:]) -> CaseComparison? {
        switch (current, baseline) {
        case (nil, nil):
            return nil
        case (.some(let c), nil):
            return CaseComparison(id: c.id, missingFromBaseline: true)
        case (nil, .some(let b)):
            return CaseComparison(id: b.id, missingFromCurrent: true)
        case (.some(let c), .some(let b)):
            var cmp = CaseComparison(id: c.id,
                                     deltas: compare(current: c.metrics, baseline: b.metrics,
                                                     overrides: overrides))
            let baselineSucceeded = b.outcome == "success"
            let currentSucceeded = c.outcome == "success"
            cmp.newFailure = baselineSucceeded && !currentSucceeded
            cmp.newlyPassing = !baselineSucceeded && currentSucceeded
            if cmp.newFailure || cmp.newlyPassing {
                // The outcome flip is reported once, at case level; drop the
                // duplicate categorical delta so the report reads cleanly.
                cmp.deltas.removeAll { $0.key == "outcome" || $0.key == "error" }
            }
            return cmp
        }
    }

    /// Compare two whole scorecards.
    public func compare(current: Scorecard, baseline: Scorecard,
                        overrides: [String: [String: Double]] = [:]) -> [CaseComparison] {
        var ids: [String] = current.cases.map(\.id)
        for c in baseline.cases where !ids.contains(c.id) { ids.append(c.id) }
        return ids.compactMap { id in
            var cmp = compare(current: current.caseRecord(id), baseline: baseline.caseRecord(id),
                              overrides: overrides[id] ?? [:])
            // Filtering a run must not fail it just because the baseline is wider.
            if cmp?.missingFromCurrent == true, runWasFiltered { cmp = nil }
            return cmp
        }
    }
}
