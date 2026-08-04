import Testing
import Foundation
import PanoTypes

// MARK: - Why this file duplicates logic

/// A **mirror** of the corpus harness's manifest parser, `expect` evaluator and
/// baseline gate — the three pieces of `Tools/panocheck` that, if wrong, make the
/// regression corpus report green forever. A corpus that always says "fine" is
/// strictly worse than no corpus: it converts "we don't know" into "we're sure".
///
/// The authoritative implementation lives in `Tools/panocheck/Sources/PanoCheckKit`
/// and is covered by `Tools/panocheck/Tests/PanoCheckKitTests/CorpusManifestTests.swift`.
/// It is duplicated here rather than imported because it CANNOT be imported:
/// `panocheck` depends on PanoKit, so PanoKit's test target depending on
/// `panocheck` would be a SwiftPM dependency cycle. There is no manifest edit
/// that fixes that — the cycle is real, not a packaging accident.
///
/// The two copies are kept honest from the other side: the panocheck suite has a
/// `mirrorStaysInSync` test that reads THIS file and fails when
/// `mirroredSchemaVersion` below no longer matches `CaseManifest.schemaVersion`,
/// and when a metric named here has vanished from the real catalog. So the drift
/// failure mode is "panocheck's own tests go red", not "both copies quietly rot".
enum CorpusMirror {

    /// Must equal `PanoCheckKit.CaseManifest.schemaVersion`. The panocheck suite
    /// greps for this exact assignment.
    static let mirroredSchemaVersion = 1

    // MARK: Metric catalog

    enum Direction: Equatable { case lowerIsBetter, higherIsBetter, informational, categorical }

    struct Descriptor: Equatable {
        var direction: Direction
        var absoluteTolerance: Double = 0
        var relativeTolerance: Double = 0
        var gated: Bool = false
        func tolerance(baseline: Double, scale: Double = 1) -> Double {
            max(absoluteTolerance, relativeTolerance * abs(baseline)) * scale
        }
    }

    static let catalog: [String: Descriptor] = [
        "residualP50": .init(direction: .lowerIsBetter, absoluteTolerance: 0.25, relativeTolerance: 0.10, gated: true),
        "residualP90": .init(direction: .lowerIsBetter, absoluteTolerance: 0.35, relativeTolerance: 0.10, gated: true),
        "residualMax": .init(direction: .lowerIsBetter, absoluteTolerance: 1.00, relativeTolerance: 0.20, gated: true),
        "residualSampleCount": .init(direction: .higherIsBetter, absoluteTolerance: .greatestFiniteMagnitude),
        "overlapAgreementP10": .init(direction: .higherIsBetter, absoluteTolerance: 0.010, relativeTolerance: 0.02, gated: true),
        "overlapAgreementMedian": .init(direction: .higherIsBetter, absoluteTolerance: 0.010, relativeTolerance: 0.02, gated: true),
        "ghostEnergy": .init(direction: .lowerIsBetter, absoluteTolerance: 0.020, relativeTolerance: 0.15, gated: true),
        "seamStepP95": .init(direction: .lowerIsBetter, absoluteTolerance: 0.20, relativeTolerance: 0.10, gated: true),
        "framesUsed": .init(direction: .higherIsBetter, gated: true),
        "framesSupplied": .init(direction: .informational),
        "framesDropped": .init(direction: .lowerIsBetter, gated: true),
        "frameUseRatio": .init(direction: .higherIsBetter, absoluteTolerance: 0.001, gated: true),
        "coverage": .init(direction: .higherIsBetter, absoluteTolerance: 0.005, relativeTolerance: 0.01, gated: true),
        "grade": .init(direction: .categorical),
        "gradeRank": .init(direction: .higherIsBetter, gated: true),
        "warningCount": .init(direction: .lowerIsBetter),
        "projectionRequested": .init(direction: .categorical),
        "projectionActual": .init(direction: .categorical, gated: true),
        "outcome": .init(direction: .categorical, gated: true),
        "error": .init(direction: .categorical, gated: true),
        "panoramaCount": .init(direction: .informational),
        "pixelWidth": .init(direction: .informational),
        "pixelHeight": .init(direction: .informational),
        "megapixels": .init(direction: .informational),
        "durationSeconds": .init(direction: .lowerIsBetter, absoluteTolerance: 5.0, relativeTolerance: 0.50),
    ]

    static let aliases: [String: String] = ["projection": "projectionActual"]

    static func canonicalKey(_ key: String) -> String? {
        if catalog[key] != nil { return key }
        if let a = aliases[key], catalog[a] != nil { return a }
        return nil
    }

    static func gradeRank(_ name: String) -> Double? {
        switch name {
        case "poor": return 0
        case "fair": return 1
        case "good": return 2
        case "excellent": return 3
        default: return nil
        }
    }

    // MARK: Values

    enum Value: Equatable {
        case number(Double)
        case text(String)
        var number: Double? { if case .number(let d) = self { return d } else { return nil } }
        var text: String? { if case .text(let s) = self { return s } else { return nil } }
    }

    /// A JSON scalar as written on the right of an `expect` entry.
    enum Scalar: Equatable {
        case number(Double)
        case string(String)
        case bool(Bool)
    }

    struct MirrorError: Error, CustomStringConvertible, Equatable {
        enum Kind: Equatable { case unknownMetric, badExpression, typeMismatch, malformed, unknownError }
        var kind: Kind
        var detail: String
        var description: String { "\(kind): \(detail)" }
    }

    // MARK: Expectation

    enum Op: String, CaseIterable, Equatable {
        case ge = ">=", le = "<=", eq = "==", ne = "!=", gt = ">", lt = "<"
        /// Two-character operators MUST be tried first, or ">=0.88" parses as
        /// ">" with the operand "=0.88".
        static let parseOrder: [Op] = [.ge, .le, .eq, .ne, .gt, .lt]
        var isOrdering: Bool { self != .eq && self != .ne }
        func apply(_ a: Double, _ b: Double) -> Bool {
            switch self {
            case .gt: return a > b
            case .lt: return a < b
            case .ge: return a >= b
            case .le: return a <= b
            case .eq: return a == b
            case .ne: return a != b
            }
        }
    }

    struct Expectation: Equatable {
        var rawKey: String
        var key: String
        var op: Op
        var operand: Value
    }

    static func parseExpectation(rawKey: String, value: Scalar) throws -> Expectation {
        guard let canonical = canonicalKey(rawKey), let descriptor = catalog[canonical] else {
            throw MirrorError(kind: .unknownMetric, detail: "unknown metric \"\(rawKey)\"")
        }

        var op: Op = .eq
        var operandText: String

        switch value {
        case .bool:
            throw MirrorError(kind: .typeMismatch, detail: "\"\(rawKey)\": booleans are not comparable")
        case .number(let d):
            guard descriptor.direction != .categorical else {
                throw MirrorError(kind: .typeMismatch, detail: "\"\(rawKey)\" is enumerated, not numeric")
            }
            return Expectation(rawKey: rawKey, key: canonical, op: .eq, operand: .number(d))
        case .string(let s):
            let trimmed = s.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else {
                throw MirrorError(kind: .badExpression, detail: "\"\(rawKey)\": empty expression")
            }
            if let found = Op.parseOrder.first(where: { trimmed.hasPrefix($0.rawValue) }) {
                op = found
                operandText = String(trimmed.dropFirst(found.rawValue.count)).trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("=") {
                op = .eq
                operandText = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            } else {
                op = .eq
                operandText = trimmed
            }
            guard !operandText.isEmpty else {
                throw MirrorError(kind: .badExpression, detail: "\"\(rawKey)\": operator with no value")
            }
        }

        if descriptor.direction == .categorical {
            if canonical == "grade" {
                guard gradeRank(operandText) != nil else {
                    throw MirrorError(kind: .typeMismatch, detail: "\"\(operandText)\" is not a grade")
                }
            } else if op.isOrdering {
                throw MirrorError(kind: .typeMismatch, detail: "\"\(canonical)\" is enumerated — only == / !=")
            } else if Double(operandText) != nil {
                throw MirrorError(kind: .typeMismatch, detail: "\"\(canonical)\" is enumerated, not numeric")
            }
            return Expectation(rawKey: rawKey, key: canonical, op: op, operand: .text(operandText))
        }

        guard let n = Double(operandText), n.isFinite else {
            throw MirrorError(kind: .typeMismatch, detail: "\"\(canonical)\" is numeric — \"\(operandText)\" is not")
        }
        return Expectation(rawKey: rawKey, key: canonical, op: op, operand: .number(n))
    }

    /// An ABSENT metric fails. `PanoResult.quality == nil` means "unknown", and
    /// an unknown must never satisfy an assertion.
    static func evaluate(_ e: Expectation, _ metrics: [String: Value]) -> Bool {
        guard let actual = metrics[e.key] else { return false }
        switch (actual, e.operand) {
        case (.number(let a), .number(let b)):
            return e.op.apply(a, b)
        case (.text(let a), .text(let b)):
            if e.key == "grade", e.op.isOrdering {
                guard let ra = gradeRank(a), let rb = gradeRank(b) else { return false }
                return e.op.apply(ra, rb)
            }
            return e.op == .ne ? (a != b) : (a == b)
        default:
            return false
        }
    }

    // MARK: Manifest

    static let knownTopLevelKeys: Set<String> = [
        "id", "camera", "scenario", "frames", "notes", "enabled",
        "geometry", "projection", "bitDepth", "deghost", "hdrMerge",
        "exposureCompensation", "autoCrop", "matchConfidence", "detectMultiplePanoramas",
        "framesDirectory", "determinism", "timeoutSeconds", "tolerance", "expect",
        "schemaVersion", "$schema",
    ]

    static let knownErrorNames: Set<String> = [
        "engineOffline", "needMoreImages", "homographyFailed",
        "cameraParamsFailed", "invalidInput", "metal", "io",
    ]

    static let keysValidUnderExpectedFailure: Set<String> = ["outcome", "error", "durationSeconds"]

    struct Manifest: Equatable {
        var id: String
        var geometry: CaptureGeometry
        var projection: PanoProjection
        var declaredFrameCount: Int?
        var toleranceOverrides: [String: Double]
        var expectations: [Expectation]
        var expectsFailure: Bool
    }

    static func parseManifest(_ dict: [String: Any], defaultID: String = "case") throws -> Manifest {
        for key in dict.keys where !knownTopLevelKeys.contains(key) {
            throw MirrorError(kind: .malformed, detail: "unknown key \"\(key)\"")
        }
        let id = (dict["id"] as? String) ?? defaultID
        guard !id.isEmpty else { throw MirrorError(kind: .malformed, detail: "empty id") }

        let geometryName = (dict["geometry"] as? String) ?? CaptureGeometry.rotational.rawValue
        guard let geometry = CaptureGeometry(rawValue: geometryName) else {
            throw MirrorError(kind: .malformed, detail: "bad geometry \"\(geometryName)\"")
        }
        let projectionName = (dict["projection"] as? String) ?? PanoProjection.spherical.rawValue
        guard let projection = PanoProjection(rawValue: projectionName) else {
            throw MirrorError(kind: .malformed, detail: "bad projection \"\(projectionName)\"")
        }

        var frames: Int? = nil
        if let v = dict["frames"] {
            guard let n = v as? NSNumber, !(v is Bool), n.doubleValue == n.doubleValue.rounded(), n.doubleValue >= 0 else {
                throw MirrorError(kind: .malformed, detail: "\"frames\" must be a whole number")
            }
            frames = n.intValue
        }

        var tolerance: [String: Double] = [:]
        if let v = dict["tolerance"] {
            guard let t = v as? [String: Any] else {
                throw MirrorError(kind: .malformed, detail: "\"tolerance\" must be an object")
            }
            for (k, raw) in t {
                guard let canonical = canonicalKey(k) else {
                    throw MirrorError(kind: .unknownMetric, detail: "tolerance names unknown metric \"\(k)\"")
                }
                guard let n = raw as? NSNumber, !(raw is Bool), n.doubleValue >= 0 else {
                    throw MirrorError(kind: .malformed, detail: "tolerance.\(k) must be ≥ 0")
                }
                tolerance[canonical] = n.doubleValue
            }
        }

        var expectations: [Expectation] = []
        if let v = dict["expect"] {
            guard let e = v as? [String: Any] else {
                throw MirrorError(kind: .malformed, detail: "\"expect\" must be an object")
            }
            for key in e.keys.sorted() {
                let raw = e[key]!
                let scalar: Scalar
                if let b = raw as? Bool { scalar = .bool(b) }
                else if let n = raw as? NSNumber { scalar = .number(n.doubleValue) }
                else if let s = raw as? String { scalar = .string(s) }
                else { throw MirrorError(kind: .malformed, detail: "expect.\(key) must be a scalar") }
                expectations.append(try parseExpectation(rawKey: key, value: scalar))
            }
        }

        for e in expectations where e.key == "error" {
            if let name = e.operand.text, !knownErrorNames.contains(name) {
                throw MirrorError(kind: .unknownError, detail: "unknown PanoError \"\(name)\"")
            }
        }
        for e in expectations where e.key == "outcome" {
            if let v = e.operand.text, v != "success", v != "failure" {
                throw MirrorError(kind: .typeMismatch, detail: "outcome must be success|failure")
            }
        }

        var expectsFailure = false
        if let outcome = expectations.first(where: { $0.key == "outcome" && $0.op == .eq }) {
            expectsFailure = outcome.operand.text == "failure"
        } else {
            expectsFailure = expectations.contains { $0.key == "error" && $0.op == .eq }
        }

        if expectsFailure {
            if let stray = expectations.first(where: { !keysValidUnderExpectedFailure.contains($0.key) }) {
                throw MirrorError(kind: .typeMismatch,
                                  detail: "\"\(stray.rawKey)\" cannot be measured on a case that must fail")
            }
            if !expectations.contains(where: { $0.key == "outcome" }) {
                expectations.insert(Expectation(rawKey: "outcome", key: "outcome", op: .eq,
                                                operand: .text("failure")), at: 0)
            }
        } else if !expectations.contains(where: { $0.key == "outcome" }) {
            // An empty expect block still means "this must stitch".
            expectations.insert(Expectation(rawKey: "outcome", key: "outcome", op: .eq,
                                            operand: .text("success")), at: 0)
        }

        return Manifest(id: id, geometry: geometry, projection: projection,
                        declaredFrameCount: frames, toleranceOverrides: tolerance,
                        expectations: expectations, expectsFailure: expectsFailure)
    }

    // MARK: Baseline gate

    struct Delta: Equatable {
        var key: String
        var tolerance: Double
        var isRegression: Bool
        var isImprovement: Bool
        var gated: Bool
    }

    static func compare(current: [String: Value], baseline: [String: Value],
                        overrides: [String: Double] = [:],
                        toleranceScale: Double = 1, gateTiming: Bool = false) -> [Delta] {
        var out: [Delta] = []
        for key in Set(current.keys).union(baseline.keys).sorted() {
            guard let d = catalog[key] else { continue }
            let gated = (d.gated || (gateTiming && d.direction != .informational))
                && d.direction != .informational
            let b = baseline[key], c = current[key]

            switch (b, c) {
            case (nil, nil): continue
            case (.some, nil):
                // Scoring silently stopped happening — the exact hole the corpus exists to close.
                out.append(Delta(key: key, tolerance: 0, isRegression: gated, isImprovement: false, gated: gated))
            case (nil, .some):
                out.append(Delta(key: key, tolerance: 0, isRegression: false, isImprovement: false, gated: false))
            case (.some(let bv), .some(let cv)):
                if d.direction == .categorical {
                    out.append(Delta(key: key, tolerance: 0, isRegression: bv != cv && gated,
                                     isImprovement: false, gated: gated))
                    continue
                }
                guard let bn = bv.number, let cn = cv.number else { continue }
                let tol = overrides[key].map { $0 * toleranceScale }
                    ?? d.tolerance(baseline: bn, scale: toleranceScale)
                let worseBy: Double
                switch d.direction {
                case .lowerIsBetter: worseBy = cn - bn
                case .higherIsBetter: worseBy = bn - cn
                case .informational, .categorical: worseBy = 0
                }
                out.append(Delta(key: key, tolerance: tol,
                                 isRegression: worseBy > tol && gated,
                                 isImprovement: worseBy < -max(tol, .leastNonzeroMagnitude),
                                 gated: gated))
            }
        }
        return out
    }

    /// The exit-code rule `panocheck` implements: a case with any failed
    /// expectation, or any gated regression, or a new outright failure, is a
    /// failed case — and any failed case means exit 1.
    static func exitCode(expectationFailures: Int, gatedRegressions: Int, newFailure: Bool) -> Int32 {
        (expectationFailures > 0 || gatedRegressions > 0 || newFailure) ? 1 : 0
    }

    // MARK: Fixtures

    /// A healthy stitch's metric set, in the same shape `MetricSet.make` builds.
    static func metrics(residualP90: Double = 4.0, overlapP10: Double = 0.91,
                        seamStep: Double = 2.4, framesUsed: Int = 14, framesSupplied: Int = 14,
                        coverage: Double = 0.98, grade: StitchQuality.Grade = .good,
                        projection: PanoProjection = .spherical,
                        durationSeconds: Double = 42) -> [String: Value] {
        [
            "outcome": .text("success"),
            "residualP50": .number(residualP90 * 0.5),
            "residualP90": .number(residualP90),
            "residualMax": .number(residualP90 * 2),
            "residualSampleCount": .number(120),
            "overlapAgreementP10": .number(overlapP10),
            "overlapAgreementMedian": .number(overlapP10 + 0.04),
            "ghostEnergy": .number(0.08),
            "seamStepP95": .number(seamStep),
            "framesUsed": .number(Double(framesUsed)),
            "framesSupplied": .number(Double(framesSupplied)),
            "framesDropped": .number(Double(max(0, framesSupplied - framesUsed))),
            "frameUseRatio": .number(Double(framesUsed) / Double(max(framesSupplied, 1))),
            "coverage": .number(coverage),
            "projectionRequested": .text(projection.rawValue),
            "projectionActual": .text(projection.rawValue),
            "grade": .text(grade.rawValue),
            "gradeRank": .number(gradeRank(grade.rawValue) ?? 0),
            "warningCount": .number(0),
            "durationSeconds": .number(durationSeconds),
        ]
    }

    /// What the harness sees when `PanoResult.quality` is nil — no quality keys
    /// at all, deliberately, rather than neutral defaults.
    static func metricsWithoutQuality(outcome: String = "success", error: String? = nil) -> [String: Value] {
        var m: [String: Value] = ["outcome": .text(outcome), "framesSupplied": .number(14),
                                  "durationSeconds": .number(3)]
        if let error { m["error"] = .text(error) }
        return m
    }
}

// MARK: - Tests

/// Contract tests for the corpus harness's parser / evaluator / gate.
/// See the comment on `CorpusMirror` for why the logic is mirrored here.
struct CorpusManifestTests {

    typealias M = CorpusMirror

    // MARK: Comparison operators

    @Test("Every comparison operator parses and evaluates, in both directions")
    func everyOperator() throws {
        let m = M.metrics(residualP90: 4.0)
        let cases: [(String, Bool)] = [
            ("<6.0", true), ("<3.0", false),
            (">3.0", true), (">6.0", false),
            (">=4.0", true), (">=4.5", false),
            ("<=4.0", true), ("<=3.5", false),
            ("==4.0", true), ("==4.5", false),
            ("!=4.5", true), ("!=4.0", false),
        ]
        for (expr, expected) in cases {
            let e = try M.parseExpectation(rawKey: "residualP90", value: .string(expr))
            #expect(M.evaluate(e, m) == expected, "residualP90 \(expr) should evaluate \(expected)")
        }
    }

    @Test("Two-character operators are not shredded into one-character ones")
    func twoCharacterOperators() throws {
        #expect(try M.parseExpectation(rawKey: "overlapAgreementP10", value: .string(">=0.88")).op == .ge)
        #expect(try M.parseExpectation(rawKey: "seamStepP95", value: .string("<=3.5")).op == .le)
        #expect(try M.parseExpectation(rawKey: "coverage", value: .string("!=0.5")).op == .ne)
        #expect(try M.parseExpectation(rawKey: "coverage", value: .string("==0.5")).op == .eq)
    }

    @Test("Whitespace around the operator is tolerated")
    func whitespace() throws {
        for expr in ["<  6.0", " < 6.0 ", "<6.0"] {
            let e = try M.parseExpectation(rawKey: "residualP90", value: .string(expr))
            #expect(M.evaluate(e, M.metrics(residualP90: 4.0)))
        }
    }

    @Test("A bare value means equality, whether it is a number or a string")
    func bareValueIsEquality() throws {
        let n = try M.parseExpectation(rawKey: "framesUsed", value: .number(14))
        #expect(n.op == .eq)
        #expect(M.evaluate(n, M.metrics(framesUsed: 14)))
        #expect(!M.evaluate(n, M.metrics(framesUsed: 13)))

        let s = try M.parseExpectation(rawKey: "projection", value: .string("spherical"))
        #expect(s.op == .eq)
        #expect(M.evaluate(s, M.metrics(projection: .spherical)))
        #expect(!M.evaluate(s, M.metrics(projection: .planar)))

        // A number written as a string is still a number.
        let quoted = try M.parseExpectation(rawKey: "framesUsed", value: .string("14"))
        #expect(quoted.operand == .number(14))
    }

    @Test("\"projection\" is an alias for the projection that actually composed")
    func alias() throws {
        let e = try M.parseExpectation(rawKey: "projection", value: .string("spherical"))
        #expect(e.key == "projectionActual")

        // A silent fallback to a flat mosaic must fail a spherical expectation —
        // this is one of the ways a bad stitch shipped.
        var fellBack = M.metrics(projection: .spherical)
        fellBack["projectionActual"] = .text(PanoProjection.planar.rawValue)
        #expect(!M.evaluate(e, fellBack))
    }

    @Test("Grades order excellent > good > fair > poor")
    func gradeOrdering() throws {
        let atLeastGood = try M.parseExpectation(rawKey: "grade", value: .string(">=good"))
        #expect(M.evaluate(atLeastGood, M.metrics(grade: .excellent)))
        #expect(M.evaluate(atLeastGood, M.metrics(grade: .good)))
        #expect(!M.evaluate(atLeastGood, M.metrics(grade: .fair)))
        #expect(!M.evaluate(atLeastGood, M.metrics(grade: .poor)))

        let exact = try M.parseExpectation(rawKey: "grade", value: .string("fair"))
        #expect(M.evaluate(exact, M.metrics(grade: .fair)))
        #expect(!M.evaluate(exact, M.metrics(grade: .good)))
    }

    // MARK: Unknown / malformed input

    @Test("An unknown metric name is an ERROR, never a silently skipped assertion")
    func unknownMetricThrows() {
        #expect(throws: M.MirrorError.self) {
            _ = try M.parseExpectation(rawKey: "residualP95", value: .string("<6"))
        }
        #expect(throws: M.MirrorError.self) {
            _ = try M.parseExpectation(rawKey: "seamStep", value: .string("<3"))
        }
        #expect(throws: M.MirrorError.self) {
            _ = try M.parseExpectation(rawKey: "totallyMadeUp", value: .number(1))
        }
        // …and it takes the whole manifest down with it.
        #expect(throws: M.MirrorError.self) {
            _ = try M.parseManifest(["expect": ["framesUsed": 14, "residualP95": "<6"]])
        }
    }

    @Test("Every metric named in the corpus docs still exists in the catalog")
    func documentedMetricsExist() {
        // These are the names docs/corpus.md tells people to write. If a rename
        // lands without updating both, this fails instead of the corpus quietly
        // dropping assertions.
        for key in ["residualP50", "residualP90", "residualMax", "overlapAgreementP10",
                    "overlapAgreementMedian", "ghostEnergy", "seamStepP95", "framesUsed",
                    "framesDropped", "coverage", "grade", "projectionActual", "outcome", "error"] {
            #expect(M.canonicalKey(key) != nil, "docs reference \(key) but the catalog does not have it")
        }
        #expect(M.canonicalKey("projection") == "projectionActual")
    }

    @Test("An unknown top-level manifest key is an error (\"expects\" is a silent no-op otherwise)")
    func unknownTopLevelKey() {
        #expect(throws: M.MirrorError.self) { _ = try M.parseManifest(["expects": ["framesUsed": 14]]) }
        #expect(throws: M.MirrorError.self) { _ = try M.parseManifest(["projectin": "spherical"]) }
        #expect(throws: M.MirrorError.self) { _ = try M.parseManifest(["Frames": 12]) }
    }

    @Test("Malformed manifests are rejected")
    func malformedManifests() {
        #expect(throws: M.MirrorError.self) { _ = try M.parseManifest(["projection": "equirect"]) }
        #expect(throws: M.MirrorError.self) { _ = try M.parseManifest(["geometry": "handheld"]) }
        #expect(throws: M.MirrorError.self) { _ = try M.parseManifest(["frames": 3.5]) }
        #expect(throws: M.MirrorError.self) { _ = try M.parseManifest(["expect": "framesUsed"]) }
        #expect(throws: M.MirrorError.self) { _ = try M.parseManifest(["id": ""]) }
        #expect(throws: M.MirrorError.self) { _ = try M.parseManifest(["tolerance": ["nope": 1]]) }
        #expect(throws: M.MirrorError.self) { _ = try M.parseManifest(["tolerance": ["coverage": -1]]) }
    }

    @Test("Operand types must match the metric they are asserted against")
    func typeMismatches() {
        #expect(throws: M.MirrorError.self) {
            _ = try M.parseExpectation(rawKey: "coverage", value: .string("spherical"))
        }
        #expect(throws: M.MirrorError.self) {
            _ = try M.parseExpectation(rawKey: "projection", value: .string(">planar"))
        }
        #expect(throws: M.MirrorError.self) {
            _ = try M.parseExpectation(rawKey: "projectionActual", value: .number(3))
        }
        #expect(throws: M.MirrorError.self) {
            _ = try M.parseExpectation(rawKey: "grade", value: .string(">=great"))
        }
        #expect(throws: M.MirrorError.self) {
            _ = try M.parseExpectation(rawKey: "coverage", value: .string(">="))
        }
        #expect(throws: M.MirrorError.self) {
            _ = try M.parseExpectation(rawKey: "coverage", value: .string("   "))
        }
        #expect(throws: M.MirrorError.self) {
            _ = try M.parseExpectation(rawKey: "coverage", value: .bool(true))
        }
    }

    // MARK: nil quality

    @Test("A metric the engine did not report FAILS — nil quality is unknown, never good")
    func nilQualityFailsEveryAssertion() throws {
        let m = M.metricsWithoutQuality()
        for key in ["residualP90", "overlapAgreementP10", "seamStepP95", "coverage", "framesUsed", "grade"] {
            let expr: M.Scalar = key == "grade" ? .string(">=poor") : .string("<999999")
            let e = try M.parseExpectation(rawKey: key, value: expr)
            #expect(!M.evaluate(e, m), "\(key) must fail when quality was not reported")
        }
        // Even a tautology over the reals must fail when there is no number.
        let tautology = try M.parseExpectation(rawKey: "coverage", value: .string(">=0"))
        #expect(!M.evaluate(tautology, m))
    }

    // MARK: Expect-failure cases

    @Test("A degenerate case can require the engine to fail cleanly")
    func expectFailure() throws {
        let manifest = try M.parseManifest([
            "id": "overlap-10pct",
            "expect": ["outcome": "failure", "error": "needMoreImages"],
        ])
        #expect(manifest.expectsFailure)

        let refused = M.metricsWithoutQuality(outcome: "failure", error: "needMoreImages")
        #expect(manifest.expectations.allSatisfy { M.evaluate($0, refused) })

        // Composing garbage instead of refusing must fail the case.
        #expect(manifest.expectations.contains { !M.evaluate($0, M.metrics()) })

        // Refusing for the WRONG reason is also a failure — a crash dressed up as
        // an IO error is not "failed cleanly".
        let wrongError = M.metricsWithoutQuality(outcome: "failure", error: "io")
        #expect(manifest.expectations.contains { !M.evaluate($0, wrongError) })
    }

    @Test("Naming an expected error implies expecting a failure")
    func errorImpliesFailure() throws {
        let manifest = try M.parseManifest(["expect": ["error": "homographyFailed"]])
        #expect(manifest.expectsFailure)
        #expect(manifest.expectations.contains { $0.key == "outcome" && $0.operand == .text("failure") })
    }

    @Test("An expected error must name a real PanoError case")
    func unknownExpectedError() {
        #expect(throws: M.MirrorError.self) {
            _ = try M.parseManifest(["expect": ["error": "notEnoughOverlapMate"]])
        }
        // Every name the mirror accepts must still exist on PanoError.
        for name in M.knownErrorNames {
            let matches: Bool
            switch name {
            case "engineOffline", "needMoreImages", "homographyFailed",
                 "cameraParamsFailed", "invalidInput", "metal", "io": matches = true
            default: matches = false
            }
            #expect(matches, "PanoError case \(name) no longer exists")
        }
    }

    @Test("An expect-failure case may not assert quality numbers it can never have")
    func expectFailureRejectsQualityAssertions() {
        #expect(throws: M.MirrorError.self) {
            _ = try M.parseManifest(["expect": ["outcome": "failure", "coverage": ">0.9"]])
        }
        #expect(throws: M.MirrorError.self) {
            _ = try M.parseManifest(["expect": ["error": "needMoreImages", "framesUsed": 4]])
        }
    }

    @Test("outcome only accepts success or failure")
    func outcomeVocabulary() {
        #expect(throws: M.MirrorError.self) { _ = try M.parseManifest(["expect": ["outcome": "maybe"]]) }
    }

    @Test("An empty expect block still demands a successful stitch")
    func implicitSuccess() throws {
        let manifest = try M.parseManifest([:])
        #expect(manifest.expectations.count == 1)
        #expect(!manifest.expectsFailure)
        #expect(manifest.expectations.allSatisfy { M.evaluate($0, M.metrics()) })
        #expect(manifest.expectations.allSatisfy {
            !M.evaluate($0, M.metricsWithoutQuality(outcome: "failure", error: "needMoreImages"))
        })
    }

    @Test("The documented example manifest parses and discriminates")
    func documentedExample() throws {
        let json = """
        { "id": "ultrawide-indoor-parallax-01",
          "camera": "iPhone 15 Pro 0.5x",
          "scenario": ["parallax-near", "low-texture-wall", "mixed-wb"],
          "frames": 14,
          "geometry": "rotational",
          "projection": "spherical",
          "expect": { "framesUsed": 14, "projection": "spherical",
                      "overlapAgreementP10": ">0.88", "seamStepP95": "<3.5",
                      "residualP90": "<6.0" } }
        """
        let dict = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
        let manifest = try M.parseManifest(dict)
        #expect(manifest.id == "ultrawide-indoor-parallax-01")
        #expect(manifest.declaredFrameCount == 14)
        #expect(manifest.geometry == .rotational)
        #expect(manifest.projection == .spherical)
        #expect(manifest.expectations.count == 6)   // 5 written + implicit outcome

        #expect(manifest.expectations.allSatisfy { M.evaluate($0, M.metrics()) })
        // Each individual defect must be caught by at least one assertion.
        #expect(manifest.expectations.contains { !M.evaluate($0, M.metrics(framesUsed: 12)) })
        #expect(manifest.expectations.contains { !M.evaluate($0, M.metrics(seamStep: 3.9)) })
        #expect(manifest.expectations.contains { !M.evaluate($0, M.metrics(residualP90: 7.0)) })
        #expect(manifest.expectations.contains { !M.evaluate($0, M.metrics(overlapP10: 0.5)) })
        #expect(manifest.expectations.contains { !M.evaluate($0, M.metrics(projection: .planar)) })
    }

    // MARK: Baseline gate

    @Test("Direction decides regression vs improvement, not the sign of the delta")
    func regressionDirection() {
        let base = M.metrics(residualP90: 4.0, overlapP10: 0.91)

        let worse = M.compare(current: M.metrics(residualP90: 6.0, overlapP10: 0.91), baseline: base)
        #expect(worse.first { $0.key == "residualP90" }?.isRegression == true)

        let better = M.compare(current: M.metrics(residualP90: 2.0, overlapP10: 0.91), baseline: base)
        #expect(better.first { $0.key == "residualP90" }?.isRegression == false)
        #expect(better.first { $0.key == "residualP90" }?.isImprovement == true)

        // higher-is-better: a DROP is the regression
        let agreementDown = M.compare(current: M.metrics(residualP90: 4.0, overlapP10: 0.80), baseline: base)
        #expect(agreementDown.first { $0.key == "overlapAgreementP10" }?.isRegression == true)

        let agreementUp = M.compare(current: M.metrics(residualP90: 4.0, overlapP10: 0.97), baseline: base)
        #expect(agreementUp.first { $0.key == "overlapAgreementP10" }?.isRegression == false)
        #expect(agreementUp.first { $0.key == "overlapAgreementP10" }?.isImprovement == true)
    }

    @Test("Noise inside tolerance is not a regression; one step past it is")
    func tolerance() {
        // residualP90 tolerance = max(0.35, 10% × 4.0) = 0.4
        let inside = M.compare(current: M.metrics(residualP90: 4.3), baseline: M.metrics(residualP90: 4.0))
        #expect(inside.first { $0.key == "residualP90" }?.tolerance == 0.4)
        #expect(inside.first { $0.key == "residualP90" }?.isRegression == false)

        let outside = M.compare(current: M.metrics(residualP90: 4.5), baseline: M.metrics(residualP90: 4.0))
        #expect(outside.first { $0.key == "residualP90" }?.isRegression == true)
    }

    @Test("Per-case overrides and a global scale both widen the gate")
    func toleranceWidening() {
        let base = M.metrics(residualP90: 4.0), now = M.metrics(residualP90: 5.0)
        #expect(M.compare(current: now, baseline: base)
            .first { $0.key == "residualP90" }?.isRegression == true)
        #expect(M.compare(current: now, baseline: base, overrides: ["residualP90": 2.0])
            .first { $0.key == "residualP90" }?.isRegression == false)
        #expect(M.compare(current: now, baseline: base, toleranceScale: 5)
            .first { $0.key == "residualP90" }?.isRegression == false)
    }

    @Test("Dropped frames, grade drops and projection changes have zero tolerance")
    func zeroToleranceSignals() {
        let dropped = M.compare(current: M.metrics(framesUsed: 13), baseline: M.metrics(framesUsed: 14))
        #expect(dropped.first { $0.key == "framesUsed" }?.isRegression == true)
        #expect(dropped.first { $0.key == "framesDropped" }?.isRegression == true)

        let downgraded = M.compare(current: M.metrics(grade: .fair), baseline: M.metrics(grade: .good))
        #expect(downgraded.first { $0.key == "gradeRank" }?.isRegression == true)

        let fellBack = M.compare(current: M.metrics(projection: .planar),
                                 baseline: M.metrics(projection: .spherical))
        #expect(fellBack.first { $0.key == "projectionActual" }?.isRegression == true)
    }

    @Test("Wall-clock time is reported but ungated unless timing is gated explicitly")
    func timingUngated() {
        let slow = M.metrics(durationSeconds: 500), fast = M.metrics(durationSeconds: 40)
        #expect(M.compare(current: slow, baseline: fast)
            .first { $0.key == "durationSeconds" }?.isRegression == false)
        #expect(M.compare(current: slow, baseline: fast, gateTiming: true)
            .first { $0.key == "durationSeconds" }?.isRegression == true)
    }

    @Test("A quality metric that stops being reported is itself a regression")
    func metricDisappearance() {
        let deltas = M.compare(current: M.metricsWithoutQuality(), baseline: M.metrics())
        #expect(deltas.first { $0.key == "overlapAgreementP10" }?.isRegression == true)
        #expect(deltas.first { $0.key == "seamStepP95" }?.isRegression == true)
        // …but an ungated informational metric disappearing is not.
        #expect(deltas.first { $0.key == "pixelWidth" }?.isRegression != true)
    }

    @Test("A regression trips the non-zero exit code")
    func regressionTripsExit() {
        let deltas = M.compare(current: M.metrics(residualP90: 9.0), baseline: M.metrics(residualP90: 3.0))
        let gated = deltas.filter { $0.isRegression && $0.gated }
        #expect(!gated.isEmpty)
        #expect(M.exitCode(expectationFailures: 0, gatedRegressions: gated.count, newFailure: false) == 1)

        // A clean run exits 0…
        let clean = M.compare(current: M.metrics(), baseline: M.metrics())
        #expect(clean.allSatisfy { !$0.isRegression })
        #expect(M.exitCode(expectationFailures: 0,
                           gatedRegressions: clean.filter { $0.isRegression && $0.gated }.count,
                           newFailure: false) == 0)

        // …and a failed expectation alone is enough to fail the run.
        #expect(M.exitCode(expectationFailures: 1, gatedRegressions: 0, newFailure: false) == 1)
        // …as is a case that used to stitch and now does not.
        #expect(M.exitCode(expectationFailures: 0, gatedRegressions: 0, newFailure: true) == 1)
    }

    @Test("Improvements never fail a run")
    func improvementsDoNotFail() {
        let deltas = M.compare(current: M.metrics(residualP90: 1.0, overlapP10: 0.99, seamStep: 0.5),
                               baseline: M.metrics(residualP90: 5.0, overlapP10: 0.80, seamStep: 3.0))
        #expect(deltas.contains { $0.isImprovement })
        #expect(M.exitCode(expectationFailures: 0,
                           gatedRegressions: deltas.filter { $0.isRegression && $0.gated }.count,
                           newFailure: false) == 0)
    }
}
