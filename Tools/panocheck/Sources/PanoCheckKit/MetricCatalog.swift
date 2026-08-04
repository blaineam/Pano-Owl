import Foundation

/// One measured value. Metrics are either numbers or short enumerated strings
/// (`grade`, `projectionActual`, `outcome`), and both must round-trip through the
/// scorecard JSON unchanged so a baseline can be diffed field-by-field.
public enum MetricValue: Sendable, Equatable, Hashable, Codable {
    case number(Double)
    case text(String)

    public var number: Double? { if case .number(let d) = self { return d } else { return nil } }
    public var text: String? { if case .text(let s) = self { return s } else { return nil } }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let d = try? c.decode(Double.self) { self = .number(d); return }
        if let s = try? c.decode(String.self) { self = .text(s); return }
        if let b = try? c.decode(Bool.self) { self = .text(b ? "true" : "false"); return }
        throw DecodingError.dataCorruptedError(in: c, debugDescription: "expected a number or a string")
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .number(let d): try c.encode(d)
        case .text(let s): try c.encode(s)
        }
    }

    /// Rendering that never loses precision the way `String(describing:)` would
    /// for integral doubles (`14.0` reads as a frame count of `14`).
    public func formatted(decimals: Int) -> String {
        switch self {
        case .text(let s): return s
        case .number(let d):
            if !d.isFinite { return "n/a" }
            return String(format: "%.\(decimals)f", d)
        }
    }
}

/// Which way is "better" for a metric — the only thing that lets the baseline
/// gate tell a regression from an improvement without hardcoding field names.
public enum MetricDirection: String, Sendable, Codable, Equatable {
    /// Smaller is better (residuals, ghost energy, seam step).
    case lowerIsBetter
    /// Larger is better (overlap agreement, coverage, frames used).
    case higherIsBetter
    /// Numeric but not a quality signal (canvas size, frames supplied).
    case informational
    /// An enumerated string. A *change* is the signal; there is no ordering
    /// (except `grade`, which additionally exposes the ordered `gradeRank`).
    case categorical
}

/// Everything the harness knows about one metric: how to compare it, how much
/// run-to-run movement is noise, and how to explain it in the report.
public struct MetricDescriptor: Sendable, Equatable {
    public let key: String
    public let title: String
    public let direction: MetricDirection
    /// Absolute movement, in the metric's own units, that is treated as noise.
    public let absoluteTolerance: Double
    /// Additional movement proportional to the baseline value. The effective
    /// tolerance is `max(absolute, relative × |baseline|)`, so a metric that has
    /// legitimately grown large does not trip on a proportionally tiny wobble.
    public let relativeTolerance: Double
    /// Whether a bad-direction move past tolerance fails the run. Non-gated
    /// metrics are still reported and coloured — they just do not set the exit
    /// code (canvas dimensions, wall-clock time, frames supplied).
    public let gated: Bool
    public let decimals: Int
    public let summary: String

    public init(key: String, title: String, direction: MetricDirection,
                absoluteTolerance: Double = 0, relativeTolerance: Double = 0,
                gated: Bool = false, decimals: Int = 3, summary: String = "") {
        self.key = key; self.title = title; self.direction = direction
        self.absoluteTolerance = absoluteTolerance
        self.relativeTolerance = relativeTolerance
        self.gated = gated; self.decimals = decimals; self.summary = summary
    }

    /// The movement that counts as noise for this metric given a baseline value.
    public func tolerance(baseline: Double, scale: Double = 1) -> Double {
        max(absoluteTolerance, relativeTolerance * abs(baseline)) * scale
    }
}

/// The single source of truth for metric names, directions and tolerances.
///
/// `expect` expressions and baseline deltas are both resolved through here, so
/// adding a field to `StitchQuality` is a one-line change and a misspelled field
/// in a manifest is a hard error rather than a silently-skipped assertion.
public enum MetricCatalog {

    public static let all: [MetricDescriptor] = [
        // ── Geometric alignment (held out of the mesh fit, so honest) ──────────
        .init(key: "residualP50", title: "Residual p50", direction: .lowerIsBetter,
              absoluteTolerance: 0.25, relativeTolerance: 0.10, gated: true, decimals: 2,
              summary: "Median held-out alignment residual, canvas px."),
        .init(key: "residualP90", title: "Residual p90", direction: .lowerIsBetter,
              absoluteTolerance: 0.35, relativeTolerance: 0.10, gated: true, decimals: 2,
              summary: "90th-percentile held-out residual, canvas px. The misalignment signal."),
        .init(key: "residualMax", title: "Residual max", direction: .lowerIsBetter,
              absoluteTolerance: 1.00, relativeTolerance: 0.20, gated: true, decimals: 2,
              summary: "Worst held-out residual — a single torn frame shows up here first."),
        .init(key: "residualSampleCount", title: "Residual samples", direction: .higherIsBetter,
              absoluteTolerance: .greatestFiniteMagnitude, gated: false, decimals: 0,
              summary: "Held-out correspondences the percentiles are computed over; < 30 is noisy."),

        // ── Photometric agreement ─────────────────────────────────────────────
        //
        // `overlapAgreementP10` and `ghostEnergy` are INFORMATIONAL for the user-facing
        // grade — `PanoQuality.grade` measures them but no longer lets them vote or
        // warn (see `PanoQuality.ghostEnergyGrades` / `overlapAgreementGrades`). They
        // stay `gated: true` here on purpose: an absolute value that cannot be
        // thresholded is still a number whose MOVEMENT means something, and catching
        // "the blender changed and ghost energy jumped 40 %" is exactly what a
        // baseline is for.
        //
        // Note they are NOT given `direction: .informational`. That enum case means
        // "numeric but not a quality signal" and `BaselineGate` skips it entirely
        // (`descriptor.direction != .informational`), so using it here would silently
        // switch the regression gate OFF — the opposite of the intent.
        .init(key: "overlapAgreementP10", title: "Overlap agreement p10", direction: .higherIsBetter,
              absoluteTolerance: 0.010, relativeTolerance: 0.02, gated: true, decimals: 3,
              summary: "Worst-decile pair NCC on final geometry. Informational (does not grade); regression-gated."),
        .init(key: "overlapAgreementMedian", title: "Overlap agreement median", direction: .higherIsBetter,
              absoluteTolerance: 0.010, relativeTolerance: 0.02, gated: true, decimals: 3,
              summary: "Median pair NCC on final geometry."),
        .init(key: "ghostEnergy", title: "Ghost energy", direction: .lowerIsBetter,
              absoluteTolerance: 0.020, relativeTolerance: 0.15, gated: true, decimals: 3,
              summary: "Gradient-field decorrelation in overlaps. Informational (does not grade; clean and defective distributions overlap); regression-gated. Retained bands 0.35 / 0.60."),
        // Tolerance tightened from 0.20 when this stopped being absolute luma: the
        // metric is now a contrast-relative ratio whose whole clean range is 0.2–0.65,
        // so a ±0.20 band spanned it end to end and no regression could ever trip.
        .init(key: "seamStepP95", title: "Seam step p95", direction: .lowerIsBetter,
              absoluteTolerance: 0.05, relativeTolerance: 0.10, gated: true, decimals: 3,
              summary: "Contrast-relative seam step (Weber-style ratio, not luma). Warns 1.3, severe 3.5."),

        // ── Completeness ──────────────────────────────────────────────────────
        .init(key: "framesUsed", title: "Frames used", direction: .higherIsBetter,
              absoluteTolerance: 0, gated: true, decimals: 0,
              summary: "Frames actually placed in this panorama."),
        .init(key: "framesSupplied", title: "Frames supplied", direction: .informational,
              gated: false, decimals: 0, summary: "Frames handed to the engine."),
        .init(key: "framesDropped", title: "Frames dropped", direction: .lowerIsBetter,
              absoluteTolerance: 0, gated: true, decimals: 0,
              summary: "supplied − used. Any increase is a regression."),
        .init(key: "frameUseRatio", title: "Frame use ratio", direction: .higherIsBetter,
              absoluteTolerance: 0.001, gated: true, decimals: 3,
              summary: "used / supplied."),
        // Informational for grading, regression-gated here — same treatment, and the
        // same reason for not using `direction: .informational`, as the two above.
        // A rect-union over a bounding-box canvas cannot be thresholded (a complete
        // capture reads 0.894 / 0.753), but a DROP in it against the same case's
        // baseline still means the canvas or the footprints changed.
        .init(key: "coverage", title: "Coverage", direction: .higherIsBetter,
              absoluteTolerance: 0.005, relativeTolerance: 0.01, gated: true, decimals: 3,
              summary: "Fraction of the canvas covered by at least one frame. Informational (does not grade); regression-gated."),

        // ── Verdict ───────────────────────────────────────────────────────────
        .init(key: "grade", title: "Grade", direction: .categorical, gated: false, decimals: 0,
              summary: "excellent / good / fair / poor. Ordered comparisons are allowed."),
        .init(key: "gradeRank", title: "Grade rank", direction: .higherIsBetter,
              absoluteTolerance: 0, gated: true, decimals: 0,
              summary: "poor=0, fair=1, good=2, excellent=3. Any drop fails the run."),
        .init(key: "warningCount", title: "Warnings", direction: .lowerIsBetter,
              absoluteTolerance: 0, gated: false, decimals: 0,
              summary: "Number of StitchQuality warnings (each is also its own metric signal)."),
        .init(key: "projectionRequested", title: "Projection requested", direction: .categorical,
              gated: false, decimals: 0, summary: "What the manifest asked for."),
        .init(key: "projectionActual", title: "Projection actual", direction: .categorical,
              gated: true, decimals: 0,
              summary: "What actually composed. A silent fallback to planar is the classic bad ship."),

        // ── Run facts (not quality, but worth diffing) ─────────────────────────
        .init(key: "outcome", title: "Outcome", direction: .categorical, gated: true, decimals: 0,
              summary: "success or failure."),
        .init(key: "error", title: "Error", direction: .categorical, gated: true, decimals: 0,
              summary: "PanoError case name when the stitch failed."),
        .init(key: "panoramaCount", title: "Panoramas", direction: .informational, gated: false, decimals: 0,
              summary: "How many panoramas the engine split the set into."),
        .init(key: "pixelWidth", title: "Width", direction: .informational, gated: false, decimals: 0,
              summary: "Canvas width of the primary panorama."),
        .init(key: "pixelHeight", title: "Height", direction: .informational, gated: false, decimals: 0,
              summary: "Canvas height of the primary panorama."),
        .init(key: "megapixels", title: "Megapixels", direction: .informational, gated: false, decimals: 2,
              summary: "Canvas area of the primary panorama."),
        // Wall clock is real signal but it is machine- and thermal-dependent, so
        // it is ungated unless --gate-timing is passed.
        .init(key: "durationSeconds", title: "Duration", direction: .lowerIsBetter,
              absoluteTolerance: 5.0, relativeTolerance: 0.50, gated: false, decimals: 2,
              summary: "Wall-clock stitch time. Ungated by default: machine-dependent."),
    ]

    /// Shorthands accepted in manifests. Kept deliberately tiny — every alias is
    /// a chance to write an assertion that means something other than it reads.
    public static let aliases: [String: String] = [
        // The example manifest (and the way people think) says "projection";
        // what actually matters is what COMPOSED, not what was asked for.
        "projection": "projectionActual",
    ]

    public static let byKey: [String: MetricDescriptor] = {
        Dictionary(uniqueKeysWithValues: all.map { ($0.key, $0) })
    }()

    public static var allKeys: [String] { all.map(\.key).sorted() }

    /// Resolve an alias to its canonical key. Returns nil for unknown names —
    /// callers must treat that as an error, never as "skip this assertion".
    public static func canonicalKey(_ key: String) -> String? {
        if byKey[key] != nil { return key }
        if let a = aliases[key], byKey[a] != nil { return a }
        return nil
    }

    public static func descriptor(for key: String) -> MetricDescriptor? {
        canonicalKey(key).flatMap { byKey[$0] }
    }

    /// Cheap edit-distance suggestion so a typo'd manifest says what to fix.
    public static func suggestion(for key: String) -> String? {
        let candidates = all.map(\.key) + Array(aliases.keys)
        let lowered = key.lowercased()
        var best: (String, Int)? = nil
        for c in candidates {
            let d = editDistance(lowered, c.lowercased())
            if d <= max(2, c.count / 3), best == nil || d < best!.1 { best = (c, d) }
        }
        return best?.0
    }

    /// Ordered rank for `grade`, so `">=good"` is expressible.
    public static func gradeRank(_ name: String) -> Double? {
        switch name {
        case "poor": return 0
        case "fair": return 1
        case "good": return 2
        case "excellent": return 3
        default: return nil
        }
    }

    public static func gradeName(rank: Double) -> String {
        switch Int(rank.rounded()) {
        case 0: return "poor"
        case 1: return "fair"
        case 2: return "good"
        default: return "excellent"
        }
    }

    private static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }
}

/// The measured values for one case, keyed by canonical metric name.
///
/// Deliberately a flat bag rather than a mirror of `StitchQuality`: the expect
/// evaluator and the baseline differ both walk it generically, so a new quality
/// field costs one catalog entry and one line in `MetricSet.init(quality:…)` and
/// is then usable in manifests and baselines with no further plumbing.
public struct MetricSet: Sendable, Equatable, Codable {
    public private(set) var values: [String: MetricValue]

    public init(_ values: [String: MetricValue] = [:]) { self.values = values }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        values = try c.decode([String: MetricValue].self)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(values)
    }

    /// Alias-resolving access. Unknown keys are simply absent — validation that
    /// a key *exists* happens at manifest-parse time, on purpose, so a bad
    /// manifest fails before a single frame is stitched.
    public subscript(key: String) -> MetricValue? {
        get { values[MetricCatalog.canonicalKey(key) ?? key] }
        set { values[MetricCatalog.canonicalKey(key) ?? key] = newValue }
    }

    public mutating func set(_ key: String, _ v: Double) { self[key] = .number(v) }
    public mutating func set(_ key: String, _ v: Int) { self[key] = .number(Double(v)) }
    public mutating func set(_ key: String, _ v: String) { self[key] = .text(v) }

    public var keys: [String] { values.keys.sorted() }
}
