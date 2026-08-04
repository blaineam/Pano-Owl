import Foundation
import PanoTypes

/// How a case came out.
public enum CaseStatus: String, Sendable, Codable, Equatable {
    /// Every expectation held and (if a baseline was supplied) nothing regressed.
    case passed
    /// The engine ran but an expectation or a baseline tolerance was violated.
    case failed
    /// The harness could not run the case (no frames, manifest disabled by
    /// `--filter`, unreadable directory). Never counted as a pass.
    case skipped
    /// The harness itself blew up on this case — distinguished from `failed` so
    /// a broken harness cannot masquerade as an engine regression, or vice versa.
    case errored
}

/// Result of stitching the same case twice.
///
/// The engine seeds its RNGs on purpose (OpenCV's FLANN-LSH and `theRNG()` are
/// per-thread, and non-determinism here was a real shipped bug), but until now
/// nothing asserted it. Pixel identity is the gate; raw file-byte identity is
/// reported too but treated as advisory, because container metadata can carry a
/// timestamp without the image differing by a single pixel.
public struct DeterminismReport: Sendable, Codable, Equatable {
    public var runs: Int
    public var qualityIdentical: Bool
    public var pixelsIdentical: Bool
    public var bytesIdentical: Bool
    public var pixelDigestA: String
    public var pixelDigestB: String
    public var byteDigestA: String
    public var byteDigestB: String
    public var detail: String?

    public init(runs: Int, qualityIdentical: Bool, pixelsIdentical: Bool, bytesIdentical: Bool,
                pixelDigestA: String, pixelDigestB: String,
                byteDigestA: String, byteDigestB: String, detail: String? = nil) {
        self.runs = runs
        self.qualityIdentical = qualityIdentical
        self.pixelsIdentical = pixelsIdentical
        self.bytesIdentical = bytesIdentical
        self.pixelDigestA = pixelDigestA; self.pixelDigestB = pixelDigestB
        self.byteDigestA = byteDigestA; self.byteDigestB = byteDigestB
        self.detail = detail
    }

    /// Quality identity and pixel identity are both required.
    public var passed: Bool { qualityIdentical && pixelsIdentical }
}

/// One case's entry in the scorecard.
public struct CaseRecord: Sendable, Codable, Equatable {
    public var id: String
    public var status: CaseStatus
    public var manifest: CaseManifestSummary?
    /// "success" or "failure" — whether the engine produced a panorama at all.
    public var outcome: String
    /// `PanoError` case name when `outcome == "failure"`.
    public var error: String?
    public var errorDetail: String?
    /// The engine's own score. `nil` means scoring was skipped or the stitch
    /// failed; it is NEVER interpreted as "good".
    public var quality: StitchQuality?
    /// Flattened, catalog-keyed view of everything measurable — what the expect
    /// evaluator and the baseline differ both read.
    public var metrics: MetricSet
    public var expectations: [ExpectationResult]
    /// Human-readable reasons this case is not `passed`.
    public var failures: [String]
    public var frameCount: Int
    public var durationSeconds: Double
    public var determinism: DeterminismReport?
    /// Only set with `--keep-outputs`.
    public var outputPath: String?

    public init(id: String, status: CaseStatus, manifest: CaseManifestSummary? = nil,
                outcome: String = "failure", error: String? = nil, errorDetail: String? = nil,
                quality: StitchQuality? = nil, metrics: MetricSet = MetricSet(),
                expectations: [ExpectationResult] = [], failures: [String] = [],
                frameCount: Int = 0, durationSeconds: Double = 0,
                determinism: DeterminismReport? = nil, outputPath: String? = nil) {
        self.id = id; self.status = status; self.manifest = manifest
        self.outcome = outcome; self.error = error; self.errorDetail = errorDetail
        self.quality = quality; self.metrics = metrics
        self.expectations = expectations; self.failures = failures
        self.frameCount = frameCount; self.durationSeconds = durationSeconds
        self.determinism = determinism; self.outputPath = outputPath
    }

    public var grade: String? { metrics["grade"]?.text }
}

/// What produced a scorecard — enough to tell "the engine changed" from "the
/// machine changed" when two scorecards disagree.
public struct EngineInfo: Sendable, Codable, Equatable {
    public var gitRevision: String?
    public var gitDirty: Bool
    public var gitBranch: String?
    public var backendDescription: String?
    public var host: String
    public var osVersion: String

    public init(gitRevision: String?, gitDirty: Bool, gitBranch: String?,
                backendDescription: String?, host: String, osVersion: String) {
        self.gitRevision = gitRevision; self.gitDirty = gitDirty; self.gitBranch = gitBranch
        self.backendDescription = backendDescription; self.host = host; self.osVersion = osVersion
    }
}

public struct ScorecardSummary: Sendable, Codable, Equatable {
    public var total: Int
    public var passed: Int
    public var failed: Int
    public var skipped: Int
    public var errored: Int
    public var regressions: Int
    public var improvements: Int
    public var worstGrade: String?
    public var totalDurationSeconds: Double

    public init(total: Int = 0, passed: Int = 0, failed: Int = 0, skipped: Int = 0,
                errored: Int = 0, regressions: Int = 0, improvements: Int = 0,
                worstGrade: String? = nil, totalDurationSeconds: Double = 0) {
        self.total = total; self.passed = passed; self.failed = failed
        self.skipped = skipped; self.errored = errored
        self.regressions = regressions; self.improvements = improvements
        self.worstGrade = worstGrade; self.totalDurationSeconds = totalDurationSeconds
    }
}

/// The machine-readable run artefact. Also the baseline format — a baseline is
/// simply a scorecard that was good enough to freeze, which is why the gate can
/// diff any two runs without a second file format to keep in sync.
public struct Scorecard: Sendable, Codable, Equatable {
    public static let schemaVersion = 1

    public var schemaVersion: Int
    public var tool: String
    public var generatedAt: String        // ISO-8601, so the JSON stays diffable
    public var corpusRoot: String
    public var engine: EngineInfo
    public var cases: [CaseRecord]
    public var summary: ScorecardSummary
    /// Present only when the run was given `--baseline`. Stripped before a
    /// scorecard is written out AS a baseline, so baselines stay flat.
    public var comparison: [CaseComparison]?
    public var baselinePath: String?

    public init(tool: String = "panocheck", generatedAt: String, corpusRoot: String,
                engine: EngineInfo, cases: [CaseRecord], summary: ScorecardSummary,
                comparison: [CaseComparison]? = nil, baselinePath: String? = nil) {
        self.schemaVersion = Scorecard.schemaVersion
        self.tool = tool; self.generatedAt = generatedAt; self.corpusRoot = corpusRoot
        self.engine = engine; self.cases = cases; self.summary = summary
        self.comparison = comparison; self.baselinePath = baselinePath
    }

    public func caseRecord(_ id: String) -> CaseRecord? { cases.first { $0.id == id } }

    /// A copy suitable for freezing as a baseline.
    public var asBaseline: Scorecard {
        var c = self
        c.comparison = nil
        c.baselinePath = nil
        return c
    }

    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return e
    }

    public func write(to url: URL) throws {
        try Scorecard.encoder().encode(self).write(to: url, options: .atomic)
    }

    public static func read(_ url: URL) throws -> Scorecard {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch { throw CorpusError.badBaseline(path: url.path, detail: error.localizedDescription) }
        do { return try JSONDecoder().decode(Scorecard.self, from: data) }
        catch { throw CorpusError.badBaseline(path: url.path, detail: "not a panocheck scorecard — \(error)") }
    }
}

// MARK: - StitchQuality → MetricSet

public extension MetricSet {

    /// Flatten a finished stitch into catalog-keyed metrics.
    ///
    /// Everything downstream (expect evaluation, baseline deltas, the HTML report)
    /// reads only this, which is what makes adding a `StitchQuality` field a
    /// two-line change rather than a sweep through the harness.
    ///
    /// `quality == nil` intentionally produces NO *scored* keys at all rather
    /// than neutral defaults: an absent metric fails any expectation that names
    /// it, whereas a defaulted `coverage: 1` would pass one.
    ///
    /// The `measured…` parameters are the exception, and they are not a
    /// weakening of that rule: `PanoResult` reports the projection that actually
    /// composed and the source indices that contributed, unconditionally. Those
    /// are known facts, not defaults, so `framesUsed` / `projectionActual` stay
    /// assertable — which is what lets the two most important expectations in a
    /// typical manifest work before the scoring pass is finished. Anything the
    /// engine genuinely did not measure stays absent.
    static func make(quality: StitchQuality?,
                     outcome: String,
                     error: String? = nil,
                     framesSupplied: Int,
                     panoramaCount: Int = 0,
                     pixelWidth: Int? = nil,
                     pixelHeight: Int? = nil,
                     measuredFramesUsed: Int? = nil,
                     measuredProjectionActual: PanoProjection? = nil,
                     requestedProjection: PanoProjection? = nil,
                     durationSeconds: Double) -> MetricSet {
        var m = MetricSet()
        m.set("outcome", outcome)
        if let error { m.set("error", error) }
        m.set("framesSupplied", framesSupplied)
        m.set("panoramaCount", panoramaCount)
        m.set("durationSeconds", durationSeconds)
        if let pixelWidth { m.set("pixelWidth", pixelWidth) }
        if let pixelHeight { m.set("pixelHeight", pixelHeight) }
        if let w = pixelWidth, let h = pixelHeight {
            m.set("megapixels", Double(w * h) / 1e6)
        }
        if let measuredFramesUsed {
            m.set("framesUsed", measuredFramesUsed)
            m.set("framesDropped", max(0, framesSupplied - measuredFramesUsed))
            m.set("frameUseRatio", framesSupplied > 0
                  ? Double(measuredFramesUsed) / Double(framesSupplied) : 0)
        }
        if let measuredProjectionActual { m.set("projectionActual", measuredProjectionActual.rawValue) }
        if let requestedProjection { m.set("projectionRequested", requestedProjection.rawValue) }

        guard let q = quality else { return m }

        m.set("residualP50", q.residualP50)
        m.set("residualP90", q.residualP90)
        m.set("residualMax", q.residualMax)
        m.set("residualSampleCount", q.residualSampleCount)
        m.set("overlapAgreementP10", q.overlapAgreementP10)
        m.set("overlapAgreementMedian", q.overlapAgreementMedian)
        m.set("ghostEnergy", q.ghostEnergy)
        m.set("seamStepP95", q.seamStepP95)
        m.set("framesUsed", q.framesUsed)
        // The engine's own view of how many frames it was given wins over the
        // harness's count when both exist — they should agree, and if they do
        // not, the scorecard shows both.
        if q.framesSupplied > 0 { m.set("framesSupplied", q.framesSupplied) }
        let supplied = q.framesSupplied > 0 ? q.framesSupplied : framesSupplied
        m.set("framesDropped", max(0, supplied - q.framesUsed))
        m.set("frameUseRatio", supplied > 0 ? Double(q.framesUsed) / Double(supplied) : 0)
        m.set("coverage", q.coverage)
        m.set("projectionRequested", q.projectionRequested.rawValue)
        m.set("projectionActual", q.projectionActual.rawValue)
        m.set("grade", q.grade.rawValue)
        m.set("gradeRank", MetricCatalog.gradeRank(q.grade.rawValue) ?? 0)
        m.set("warningCount", q.warnings.count)
        return m
    }
}
