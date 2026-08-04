import Testing
import Foundation
import PanoTypes
@testable import PanoCheckKit

/// Tests for the parts of the corpus harness that can silently pass everything.
///
/// The manifest parser and the `expect` evaluator are the load-bearing pieces:
/// if either is wrong, the corpus reports green forever, which is strictly worse
/// than having no corpus at all (it converts "we don't know" into "we're fine").
/// The baseline gate is the third — a gate that never trips is the same failure.
///
/// This is the authoritative copy. `PanoKit/Tests/PanoKitTests/CorpusManifestTests.swift`
/// mirrors the contract (SwiftPM cannot let PanoKit's test target depend on this
/// package — it would be a dependency cycle), and `mirrorStaysInSync` below fails
/// if that mirror drifts away from this schema version.
struct CorpusManifestTests {

    // MARK: - Helpers

    static let manifestURL = URL(fileURLWithPath: "/corpus/example/case.json")

    func manifest(_ dict: [String: Any], id: String = "example") throws -> CaseManifest {
        try CaseManifest.decode(dict: dict, path: Self.manifestURL, defaultID: id)
    }

    /// A metric set standing in for a healthy stitch.
    func metrics(residualP90: Double = 4.0,
                 overlapP10: Double = 0.91,
                 seamStep: Double = 2.4,
                 framesUsed: Int = 14,
                 framesSupplied: Int = 14,
                 coverage: Double = 0.98,
                 grade: StitchQuality.Grade = .good,
                 projection: PanoProjection = .spherical) -> MetricSet {
        let q = StitchQuality(residualP50: residualP90 * 0.5, residualP90: residualP90,
                              residualMax: residualP90 * 2, residualSampleCount: 120,
                              overlapAgreementP10: overlapP10, overlapAgreementMedian: overlapP10 + 0.04,
                              ghostEnergy: 0.08, seamStepP95: seamStep,
                              framesUsed: framesUsed, framesSupplied: framesSupplied,
                              coverage: coverage,
                              projectionRequested: projection, projectionActual: projection,
                              grade: grade, warnings: [])
        return MetricSet.make(quality: q, outcome: "success", framesSupplied: framesSupplied,
                              panoramaCount: 1, pixelWidth: 12000, pixelHeight: 6000,
                              durationSeconds: 42)
    }

    // MARK: - Comparison operators

    @Test("Every comparison operator parses and evaluates both ways")
    func everyOperator() throws {
        let m = metrics(residualP90: 4.0)

        // (expression, expected result) — each operator asserted true AND false so
        // an operator that always returns true cannot hide.
        let cases: [(String, Bool)] = [
            ("<6.0", true), ("<3.0", false),
            (">3.0", true), (">6.0", false),
            (">=4.0", true), (">=4.5", false),
            ("<=4.0", true), ("<=3.5", false),
            ("==4.0", true), ("==4.5", false),
            ("!=4.5", true), ("!=4.0", false),
        ]
        for (expr, expected) in cases {
            let e = try Expectation.parse(rawKey: "residualP90", value: .string(expr), caseID: "c")
            #expect(e.evaluate(m).passed == expected, "residualP90 \(expr) should be \(expected)")
        }
    }

    @Test("Whitespace around the operator is tolerated")
    func whitespaceTolerated() throws {
        let m = metrics(residualP90: 4.0)
        for expr in ["<  6.0", " < 6.0 ", "<6.0"] {
            let e = try Expectation.parse(rawKey: "residualP90", value: .string(expr), caseID: "c")
            #expect(e.evaluate(m).passed)
        }
    }

    @Test(">= is not mis-parsed as > followed by =")
    func twoCharacterOperatorsWinTheParse() throws {
        let e = try Expectation.parse(rawKey: "overlapAgreementP10", value: .string(">=0.88"), caseID: "c")
        #expect(e.comparison == .ge)
        #expect(e.operand == .number(0.88))
        let le = try Expectation.parse(rawKey: "seamStepP95", value: .string("<=3.5"), caseID: "c")
        #expect(le.comparison == .le)
    }

    @Test("A bare number or bare string means equality")
    func bareValueIsEquality() throws {
        let number = try Expectation.parse(rawKey: "framesUsed", value: .number(14), caseID: "c")
        #expect(number.comparison == .eq)
        #expect(number.evaluate(metrics(framesUsed: 14)).passed)
        #expect(!number.evaluate(metrics(framesUsed: 13, framesSupplied: 14)).passed)

        let text = try Expectation.parse(rawKey: "projection", value: .string("spherical"), caseID: "c")
        #expect(text.comparison == .eq)
        #expect(text.evaluate(metrics(projection: .spherical)).passed)
        #expect(!text.evaluate(metrics(projection: .planar)).passed)
    }

    @Test("A numeric expectation written as a string still parses")
    func numericStringParses() throws {
        let e = try Expectation.parse(rawKey: "framesUsed", value: .string("14"), caseID: "c")
        #expect(e.operand == .number(14))
        #expect(e.evaluate(metrics(framesUsed: 14)).passed)
    }

    // MARK: - Unknown / malformed keys

    @Test("An unknown metric name is an ERROR, never a silent pass")
    func unknownMetricThrows() {
        #expect(throws: CorpusError.self) {
            _ = try Expectation.parse(rawKey: "residualP95", value: .string("<6"), caseID: "c")
        }
        #expect(throws: CorpusError.self) {
            _ = try Expectation.parse(rawKey: "totallyMadeUp", value: .number(1), caseID: "c")
        }
    }

    @Test("A near-miss metric name suggests the right one")
    func typoSuggestion() throws {
        do {
            _ = try Expectation.parse(rawKey: "seamStepP96", value: .string("<3"), caseID: "c")
            Issue.record("should have thrown")
        } catch let e as CorpusError {
            guard case .unknownMetric(_, _, let hint) = e else {
                Issue.record("wrong error: \(e)"); return
            }
            #expect(hint == "seamStepP95")
        }
    }

    @Test("An unknown metric anywhere in an expect block fails the whole manifest")
    func unknownMetricInManifest() {
        #expect(throws: CorpusError.self) {
            _ = try self.manifest(["expect": ["framesUsed": 14, "residualP95": "<6"]])
        }
    }

    @Test("An unknown TOP-LEVEL key is an error (\"expects\" would be a silent no-op)")
    func unknownTopLevelKeyThrows() {
        #expect(throws: CorpusError.self) {
            _ = try self.manifest(["expects": ["framesUsed": 14]])
        }
        #expect(throws: CorpusError.self) {
            _ = try self.manifest(["projectin": "spherical"])
        }
    }

    @Test("Malformed manifests are rejected with a reason")
    func malformedManifests() {
        #expect(throws: CorpusError.self) {
            _ = try CaseManifest.decode(data: Data("{ not json".utf8),
                                        path: Self.manifestURL, defaultID: "x")
        }
        #expect(throws: CorpusError.self) {
            _ = try CaseManifest.decode(data: Data("[1,2,3]".utf8),
                                        path: Self.manifestURL, defaultID: "x")
        }
        #expect(throws: CorpusError.self) { _ = try self.manifest(["projection": "equirect"]) }
        #expect(throws: CorpusError.self) { _ = try self.manifest(["geometry": "handheld"]) }
        #expect(throws: CorpusError.self) { _ = try self.manifest(["bitDepth": "32"]) }
        #expect(throws: CorpusError.self) { _ = try self.manifest(["scenario": 5]) }
        #expect(throws: CorpusError.self) { _ = try self.manifest(["expect": "framesUsed"]) }
        #expect(throws: CorpusError.self) { _ = try self.manifest(["frames": 3.5]) }
        #expect(throws: CorpusError.self) { _ = try self.manifest(["matchConfidence": 0]) }
        #expect(throws: CorpusError.self) { _ = try self.manifest(["deghost": "yes"]) }
        #expect(throws: CorpusError.self) { _ = try self.manifest(["tolerance": ["nope": 1]]) }
        #expect(throws: CorpusError.self) { _ = try self.manifest(["tolerance": ["coverage": -1]]) }
        #expect(throws: CorpusError.self) { _ = try self.manifest(["id": ""]) }
    }

    @Test("Type mismatches between a metric and its operand are rejected")
    func typeMismatches() {
        // numeric metric, non-numeric operand
        #expect(throws: CorpusError.self) {
            _ = try Expectation.parse(rawKey: "coverage", value: .string("spherical"), caseID: "c")
        }
        // enumerated metric, ordering operator
        #expect(throws: CorpusError.self) {
            _ = try Expectation.parse(rawKey: "projection", value: .string(">planar"), caseID: "c")
        }
        // enumerated metric, numeric operand
        #expect(throws: CorpusError.self) {
            _ = try Expectation.parse(rawKey: "projectionActual", value: .number(3), caseID: "c")
        }
        // operator with nothing after it
        #expect(throws: CorpusError.self) {
            _ = try Expectation.parse(rawKey: "coverage", value: .string(">="), caseID: "c")
        }
        // empty expression
        #expect(throws: CorpusError.self) {
            _ = try Expectation.parse(rawKey: "coverage", value: .string("  "), caseID: "c")
        }
        // bool operand
        #expect(throws: CorpusError.self) {
            _ = try Expectation.parse(rawKey: "coverage", value: .bool(true), caseID: "c")
        }
    }

    // MARK: - Aliases, grades

    @Test("\"projection\" is an alias for the projection that actually composed")
    func projectionAlias() throws {
        let e = try Expectation.parse(rawKey: "projection", value: .string("spherical"), caseID: "c")
        #expect(e.key == "projectionActual")
        #expect(e.rawKey == "projection")

        // A silent fallback to a planar mosaic must fail a spherical expectation.
        var m = metrics(projection: .spherical)
        m.set("projectionActual", PanoProjection.planar.rawValue)
        #expect(!e.evaluate(m).passed)
    }

    @Test("Grades compare in order: excellent > good > fair > poor")
    func gradeOrdering() throws {
        let atLeastGood = try Expectation.parse(rawKey: "grade", value: .string(">=good"), caseID: "c")
        #expect(atLeastGood.evaluate(metrics(grade: .excellent)).passed)
        #expect(atLeastGood.evaluate(metrics(grade: .good)).passed)
        #expect(!atLeastGood.evaluate(metrics(grade: .fair)).passed)
        #expect(!atLeastGood.evaluate(metrics(grade: .poor)).passed)

        let exactly = try Expectation.parse(rawKey: "grade", value: .string("fair"), caseID: "c")
        #expect(exactly.evaluate(metrics(grade: .fair)).passed)
        #expect(!exactly.evaluate(metrics(grade: .good)).passed)
    }

    @Test("A grade that is not a grade is rejected at parse time")
    func badGradeRejected() {
        #expect(throws: CorpusError.self) {
            _ = try Expectation.parse(rawKey: "grade", value: .string(">=great"), caseID: "c")
        }
    }

    // MARK: - nil quality

    @Test("An unreported metric FAILS its expectation — nil quality is unknown, not good")
    func nilQualityFailsEverything() throws {
        let m = MetricSet.make(quality: nil, outcome: "success", framesSupplied: 14,
                               panoramaCount: 1, pixelWidth: 100, pixelHeight: 50,
                               durationSeconds: 1)
        for key in ["residualP90", "overlapAgreementP10", "seamStepP95", "coverage", "framesUsed"] {
            let e = try Expectation.parse(rawKey: key, value: .string("<999999"), caseID: "c")
            let r = e.evaluate(m)
            #expect(!r.passed, "\(key) must fail when the engine reported no quality")
            #expect(r.actual == nil)
        }
        // …even an expectation that is trivially true of any number.
        let e = try Expectation.parse(rawKey: "coverage", value: .string(">=0"), caseID: "c")
        #expect(!e.evaluate(m).passed)
    }

    @Test("Facts PanoResult reports directly stay assertable when quality is nil")
    func measuredFactsSurviveNilQuality() throws {
        // PanoResult always knows which projection composed and which source
        // indices contributed. Those are measurements, not defaults, so they
        // remain gate-able while the scoring pass is still being written.
        let m = MetricSet.make(quality: nil, outcome: "success", framesSupplied: 14,
                               panoramaCount: 1, pixelWidth: 12000, pixelHeight: 6000,
                               measuredFramesUsed: 12,
                               measuredProjectionActual: .planar,
                               requestedProjection: .spherical,
                               durationSeconds: 9)
        #expect(m["framesUsed"] == .number(12))
        #expect(m["framesDropped"] == .number(2))
        #expect(m["projectionActual"] == .text("planar"))

        // A silent fallback to a flat mosaic is caught even with no score…
        let e = try Expectation.parse(rawKey: "projection", value: .string("spherical"), caseID: "c")
        #expect(!e.evaluate(m).passed)
        // …as are dropped frames.
        let frames = try Expectation.parse(rawKey: "framesUsed", value: .number(14), caseID: "c")
        #expect(!frames.evaluate(m).passed)
        // …but nothing that actually required scoring is invented.
        for key in ["residualP90", "overlapAgreementP10", "seamStepP95", "ghostEnergy",
                    "coverage", "grade", "gradeRank"] {
            #expect(m[key] == nil, "\(key) must stay absent when the engine did not score")
        }
    }

    // MARK: - Expect-failure cases

    @Test("A case can require the engine to fail cleanly")
    func expectFailure() throws {
        let m = try manifest(["id": "overlap-10pct",
                              "expect": ["outcome": "failure", "error": "needMoreImages"]])
        #expect(m.expect.expectsFailure)
        #expect(m.expect.expectedError == "needMoreImages")

        let failed = MetricSet.make(quality: nil, outcome: "failure", error: "needMoreImages",
                                    framesSupplied: 4, durationSeconds: 2)
        for e in m.expect.expectations { #expect(e.evaluate(failed).passed) }

        // Composing garbage instead of refusing must fail the case.
        let composed = metrics()
        let results = m.expect.expectations.map { $0.evaluate(composed) }
        #expect(results.contains { !$0.passed })
    }

    @Test("Naming an expected error implies expecting a failure")
    func errorImpliesFailure() throws {
        let m = try manifest(["expect": ["error": "homographyFailed"]])
        #expect(m.expect.expectsFailure)
        #expect(m.expect.expectations.contains { $0.key == "outcome" && $0.operand == .text("failure") })
    }

    @Test("An unknown PanoError name is rejected")
    func unknownExpectedError() {
        #expect(throws: CorpusError.self) {
            _ = try self.manifest(["expect": ["error": "notEnoughOverlapMate"]])
        }
    }

    @Test("An expect-failure case may not also assert quality numbers")
    func expectFailureRejectsQualityAssertions() {
        // Those metrics can never be measured, so keeping them would make the
        // case unfalsifiable in the direction that matters.
        #expect(throws: CorpusError.self) {
            _ = try self.manifest(["expect": ["outcome": "failure", "coverage": ">0.9"]])
        }
    }

    @Test("outcome must be success or failure")
    func outcomeVocabulary() {
        #expect(throws: CorpusError.self) {
            _ = try self.manifest(["expect": ["outcome": "maybe"]])
        }
    }

    @Test("An empty expect block still requires the stitch to SUCCEED")
    func implicitSuccessExpectation() throws {
        let m = try manifest([:])
        #expect(m.expect.expectations.count == 1)
        #expect(!m.expect.expectsFailure)

        let failed = MetricSet.make(quality: nil, outcome: "failure", error: "needMoreImages",
                                    framesSupplied: 3, durationSeconds: 1)
        #expect(m.expect.expectations.allSatisfy { !$0.evaluate(failed).passed })
        #expect(m.expect.expectations.allSatisfy { $0.evaluate(metrics()).passed })
    }

    // MARK: - Full manifest, as documented

    @Test("The documented example manifest parses exactly as written")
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
        let m = try CaseManifest.decode(data: Data(json.utf8), path: Self.manifestURL, defaultID: "fallback")
        #expect(m.id == "ultrawide-indoor-parallax-01")
        #expect(m.camera == "iPhone 15 Pro 0.5x")
        #expect(m.scenario.count == 3)
        #expect(m.declaredFrameCount == 14)
        #expect(m.geometry == .rotational)
        #expect(m.projection == .spherical)
        // 5 written + the implicit outcome == success
        #expect(m.expect.expectations.count == 6)
        #expect(m.expect.expectations.allSatisfy { $0.evaluate(metrics()).passed })

        // …and it fails when the engine drops a frame.
        let dropped = metrics(framesUsed: 12, framesSupplied: 14)
        #expect(m.expect.expectations.contains { !$0.evaluate(dropped).passed })

        // …and when the seam step creeps past 3.5.
        let seamy = metrics(seamStep: 3.9)
        #expect(m.expect.expectations.contains { !$0.evaluate(seamy).passed })
    }

    @Test("Case ids default to the directory name and stay unique-checkable")
    func defaultID() throws {
        let m = try CaseManifest.decode(data: Data("{}".utf8),
                                        path: URL(fileURLWithPath: "/corpus/night-iso6400/case.json"),
                                        defaultID: "night-iso6400")
        #expect(m.id == "night-iso6400")
        #expect(m.directory.lastPathComponent == "night-iso6400")
    }

    @Test("--filter matches id, scenario tag, camera and projection")
    func filterMatching() throws {
        let m = try manifest(["id": "gopro-360-wrap", "camera": "GoPro HERO12",
                              "scenario": ["full-360", "repetitive-texture"],
                              "projection": "cylindrical"])
        #expect(m.matches(filter: "gopro"))
        #expect(m.matches(filter: "GOPRO"))
        #expect(m.matches(filter: "repetitive-texture"))
        #expect(m.matches(filter: "hero12"))
        #expect(m.matches(filter: "cylindrical"))
        #expect(!m.matches(filter: "drone"))
    }

    // MARK: - Baseline gate

    @Test("A worse number past tolerance is a regression; a better one is an improvement")
    func regressionDirection() {
        let gate = BaselineGate()
        let baseline = metrics(residualP90: 4.0, overlapP10: 0.91)

        // lower-is-better got worse by 2 px — way past ±0.4
        let worse = gate.compare(current: metrics(residualP90: 6.0, overlapP10: 0.91), baseline: baseline)
        let residual = worse.first { $0.key == "residualP90" }
        #expect(residual?.isRegression == true)
        #expect(residual?.isImprovement == false)

        // lower-is-better got better
        let better = gate.compare(current: metrics(residualP90: 2.0, overlapP10: 0.91), baseline: baseline)
        #expect(better.first { $0.key == "residualP90" }?.isRegression == false)
        #expect(better.first { $0.key == "residualP90" }?.isImprovement == true)

        // higher-is-better got worse: agreement dropped
        let agreementDown = gate.compare(current: metrics(residualP90: 4.0, overlapP10: 0.80), baseline: baseline)
        #expect(agreementDown.first { $0.key == "overlapAgreementP10" }?.isRegression == true)

        // higher-is-better got better
        let agreementUp = gate.compare(current: metrics(residualP90: 4.0, overlapP10: 0.97), baseline: baseline)
        #expect(agreementUp.first { $0.key == "overlapAgreementP10" }?.isRegression == false)
        #expect(agreementUp.first { $0.key == "overlapAgreementP10" }?.isImprovement == true)
    }

    @Test("Movement inside tolerance is not a regression")
    func withinTolerance() {
        let gate = BaselineGate()
        // residualP90 tolerance is max(0.35, 10% of 4.0) = 0.4
        let deltas = gate.compare(current: metrics(residualP90: 4.3), baseline: metrics(residualP90: 4.0))
        let d = deltas.first { $0.key == "residualP90" }
        #expect(d?.isRegression == false)
        #expect(d?.tolerance == 0.4)

        let past = gate.compare(current: metrics(residualP90: 4.5), baseline: metrics(residualP90: 4.0))
        #expect(past.first { $0.key == "residualP90" }?.isRegression == true)
    }

    @Test("Per-case tolerance overrides and --tolerance-scale both widen the gate")
    func toleranceOverrides() {
        let base = metrics(residualP90: 4.0)
        let current = metrics(residualP90: 5.0)

        #expect(BaselineGate().compare(current: current, baseline: base)
            .first { $0.key == "residualP90" }?.isRegression == true)

        #expect(BaselineGate().compare(current: current, baseline: base,
                                       overrides: ["residualP90": 2.0])
            .first { $0.key == "residualP90" }?.isRegression == false)

        #expect(BaselineGate(toleranceScale: 5).compare(current: current, baseline: base)
            .first { $0.key == "residualP90" }?.isRegression == false)
    }

    @Test("Any dropped frame or grade drop is a regression, tolerance zero")
    func zeroToleranceMetrics() {
        let gate = BaselineGate()
        let dropped = gate.compare(current: metrics(framesUsed: 13, framesSupplied: 14),
                                   baseline: metrics(framesUsed: 14, framesSupplied: 14))
        #expect(dropped.first { $0.key == "framesUsed" }?.isRegression == true)
        #expect(dropped.first { $0.key == "framesDropped" }?.isRegression == true)

        let downgraded = gate.compare(current: metrics(grade: .fair), baseline: metrics(grade: .good))
        #expect(downgraded.first { $0.key == "gradeRank" }?.isRegression == true)
        #expect(downgraded.first { $0.key == "gradeRank" }?.gated == true)
    }

    @Test("A projection that silently changed is a gated regression")
    func projectionChangeIsRegression() {
        let deltas = BaselineGate().compare(current: metrics(projection: .planar),
                                            baseline: metrics(projection: .spherical))
        let d = deltas.first { $0.key == "projectionActual" }
        #expect(d?.isRegression == true)
        #expect(d?.direction == .categorical)
    }

    @Test("Timing is reported but ungated unless --gate-timing")
    func timingUngatedByDefault() {
        var slow = metrics(); slow.set("durationSeconds", 500.0)
        var fast = metrics(); fast.set("durationSeconds", 40.0)

        let ungated = BaselineGate().compare(current: slow, baseline: fast)
        #expect(ungated.first { $0.key == "durationSeconds" }?.isRegression == false)

        let gated = BaselineGate(gateTiming: true).compare(current: slow, baseline: fast)
        #expect(gated.first { $0.key == "durationSeconds" }?.isRegression == true)
    }

    @Test("A quality metric that stops being reported is a regression")
    func metricDisappearanceIsRegression() {
        // This is the exact hole the tool exists to close: if scoring silently
        // stops happening, an absent metric must NOT read as "nothing changed".
        let noQuality = MetricSet.make(quality: nil, outcome: "success", framesSupplied: 14,
                                       panoramaCount: 1, pixelWidth: 12000, pixelHeight: 6000,
                                       durationSeconds: 42)
        let deltas = BaselineGate().compare(current: noQuality, baseline: metrics())
        let d = deltas.first { $0.key == "overlapAgreementP10" }
        #expect(d?.isRegression == true)
        #expect(d?.current == nil)
    }

    @Test("A new case is reported, not gated")
    func newCaseIsNotAGate() {
        let record = CaseRecord(id: "brand-new", status: .passed, outcome: "success", metrics: metrics())
        let cmp = BaselineGate().compare(current: record, baseline: nil)
        #expect(cmp?.missingFromBaseline == true)
        #expect(cmp?.regressed == false)
        #expect(cmp?.failureReasons.isEmpty == true)
    }

    @Test("A case that used to stitch and now fails is a regression")
    func newFailureIsARegression() {
        let before = CaseRecord(id: "kitchen", status: .passed, outcome: "success", metrics: metrics())
        let after = CaseRecord(id: "kitchen", status: .failed, outcome: "failure", error: "needMoreImages",
                               metrics: MetricSet.make(quality: nil, outcome: "failure",
                                                       error: "needMoreImages",
                                                       framesSupplied: 14, durationSeconds: 3))
        let cmp = BaselineGate().compare(current: after, baseline: before)
        #expect(cmp?.newFailure == true)
        #expect(cmp?.regressed == true)
        #expect(cmp?.failureReasons.isEmpty == false)

        // …and the reverse is reported as good news, not as a gate.
        let fixed = BaselineGate().compare(current: before, baseline: after)
        #expect(fixed?.newlyPassing == true)
        #expect(fixed?.regressed == false)
    }

    @Test("A regression sets a non-zero exit: the gate produces failure reasons")
    func regressionProducesFailureReasons() {
        let before = CaseRecord(id: "wall", status: .passed, outcome: "success",
                                metrics: metrics(residualP90: 3.0))
        let after = CaseRecord(id: "wall", status: .passed, outcome: "success",
                               metrics: metrics(residualP90: 9.0))
        let cmp = BaselineGate().compare(current: after, baseline: before)
        #expect(cmp?.regressed == true)
        let reasons = cmp?.failureReasons ?? []
        #expect(reasons.contains { $0.contains("residualP90") })
        // The exit code in Main.swift is driven by exactly this: a case whose
        // failures array is non-empty is marked .failed, and any .failed → exit 1.
        #expect(!reasons.isEmpty)
    }

    @Test("Whole-scorecard comparison lines cases up by id")
    func scorecardComparison() {
        func card(_ records: [CaseRecord]) -> Scorecard {
            Scorecard(generatedAt: "2026-08-03T00:00:00Z", corpusRoot: "/corpus",
                      engine: EngineInfo(gitRevision: "abc1234", gitDirty: false, gitBranch: "main",
                                         backendDescription: "opencv", host: "mac", osVersion: "27"),
                      cases: records, summary: ScorecardSummary())
        }
        let baseline = card([
            CaseRecord(id: "a", status: .passed, outcome: "success", metrics: metrics(residualP90: 3)),
            CaseRecord(id: "gone", status: .passed, outcome: "success", metrics: metrics()),
        ])
        let current = card([
            CaseRecord(id: "a", status: .passed, outcome: "success", metrics: metrics(residualP90: 9)),
            CaseRecord(id: "new", status: .passed, outcome: "success", metrics: metrics()),
        ])

        let cmps = BaselineGate().compare(current: current, baseline: baseline)
        #expect(cmps.count == 3)
        #expect(cmps.first { $0.id == "a" }?.regressed == true)
        #expect(cmps.first { $0.id == "new" }?.missingFromBaseline == true)
        #expect(cmps.first { $0.id == "gone" }?.missingFromCurrent == true)

        // A filtered run must not be failed by the cases it deliberately skipped.
        let filtered = BaselineGate(runWasFiltered: true).compare(current: current, baseline: baseline)
        #expect(!filtered.contains { $0.id == "gone" })
    }

    // MARK: - Scorecard round-trip

    @Test("A scorecard round-trips through JSON, so a baseline is just a frozen run")
    func scorecardRoundTrip() throws {
        let record = CaseRecord(id: "a", status: .passed, outcome: "success",
                                metrics: metrics(),
                                expectations: [ExpectationResult(key: "coverage", rawKey: "coverage",
                                                                 expression: "> 0.9",
                                                                 actual: .number(0.98), passed: true,
                                                                 detail: nil)],
                                frameCount: 14, durationSeconds: 42)
        let original = Scorecard(generatedAt: "2026-08-03T12:00:00Z", corpusRoot: "/corpus",
                                 engine: EngineInfo(gitRevision: "abc1234", gitDirty: true, gitBranch: "main",
                                                    backendDescription: "opencv 4.x", host: "mac", osVersion: "27"),
                                 cases: [record], summary: ScorecardSummary(total: 1, passed: 1),
                                 comparison: [CaseComparison(id: "a")], baselinePath: "/tmp/b.json")
        let data = try Scorecard.encoder().encode(original)
        let decoded = try JSONDecoder().decode(Scorecard.self, from: data)
        #expect(decoded == original)
        #expect(decoded.cases[0].metrics["residualP90"] == .number(4.0))

        // Frozen as a baseline, the comparison is stripped.
        #expect(original.asBaseline.comparison == nil)
        #expect(original.asBaseline.baselinePath == nil)
    }

    // MARK: - Corpus discovery

    @Test("Discovery finds cases, rejects duplicate ids and frame-count drift")
    func discovery() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("panocheck-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }

        func makeCase(_ name: String, json: String, frames: Int) throws {
            let dir = root.appendingPathComponent(name)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(json.utf8).write(to: dir.appendingPathComponent("case.json"))
            for i in 0..<frames {
                try Data([0x00]).write(to: dir.appendingPathComponent(String(format: "IMG_%04d.jpg", i)))
            }
        }

        try makeCase("alpha", json: #"{"frames": 3}"#, frames: 3)
        try makeCase("beta", json: #"{"frames": 2}"#, frames: 2)

        let manifests = try Corpus.discover(root: root)
        #expect(manifests.map(\.id) == ["alpha", "beta"])
        #expect(try Corpus.frames(for: manifests[0]).count == 3)

        // Frame-count drift is caught, not absorbed into the metrics.
        try makeCase("gamma", json: #"{"frames": 9}"#, frames: 2)
        let gamma = try Corpus.discover(root: root).first { $0.id == "gamma" }!
        #expect(throws: CorpusError.self) { _ = try Corpus.frames(for: gamma) }

        // Duplicate ids would collide in the scorecard and the baseline.
        try makeCase("delta", json: #"{"id": "alpha"}"#, frames: 1)
        #expect(throws: CorpusError.self) { _ = try Corpus.discover(root: root) }
    }

    @Test("A missing corpus root fails with an actionable message, not a stack trace")
    func missingCorpusRoot() {
        #expect(throws: CorpusError.self) {
            _ = try Corpus.resolveRoot(explicit: nil, environment: [:])
        }
        #expect(throws: CorpusError.self) {
            _ = try Corpus.resolveRoot(explicit: "/definitely/not/here", environment: [:])
        }
        // The message has to tell you what to do — the corpus is never in the repo.
        let text = CorpusError.corpusRootUnspecified.description
        #expect(text.contains("PANO_CORPUS"))
        #expect(text.contains("docs/corpus.md"))
    }

    // MARK: - Scaffolding

    @Test("corpus-init writes a manifest that parses")
    func scaffoldSkeletonParses() throws {
        let json = CorpusInit.skeleton(id: "iphone-ultrawide-wall-01", camera: "iPhone 15 Pro 13mm-equiv",
                                       frameCount: 12, projection: .spherical, geometry: .rotational,
                                       scenario: ["low-texture-wall"])
        let m = try CaseManifest.decode(data: Data(json.utf8),
                                        path: URL(fileURLWithPath: "/corpus/x/case.json"),
                                        defaultID: "x")
        #expect(m.id == "iphone-ultrawide-wall-01")
        #expect(m.declaredFrameCount == 12)
        #expect(m.scenario == ["low-texture-wall"])
        #expect(m.expect.expectations.contains { $0.key == "framesUsed" })
        #expect(!m.expect.expectsFailure)
    }

    @Test("Folder names become stable case ids")
    func slugging() {
        #expect(CorpusInit.slug("Kitchen Low Res Capture Frames") == "kitchen-low-res-capture-frames")
        #expect(CorpusInit.slug("poppy samples/") == "poppy-samples")
        #expect(CorpusInit.slug("IMG__2026-08-03") == "img-2026-08-03")
        #expect(CorpusInit.slug("!!!") == "case")
    }

    // MARK: - Mirror drift guard

    @Test("The PanoKit mirror of this contract has not drifted")
    func mirrorStaysInSync() throws {
        // PanoKit's test target cannot depend on this package (panocheck depends
        // on PanoKit, so the reverse edge would be a SwiftPM dependency cycle),
        // so the mirrored contract test there duplicates a minimal evaluator.
        // If the schema moves, that mirror has to move with it.
        let mirror = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // PanoCheckKitTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // panocheck
            .deletingLastPathComponent()  // Tools
            .deletingLastPathComponent()  // repo root
            .appendingPathComponent("PanoKit/Tests/PanoKitTests/CorpusManifestTests.swift")
        guard let text = try? String(contentsOf: mirror, encoding: .utf8) else {
            Issue.record("mirror missing at \(mirror.path)"); return
        }
        if !text.contains("mirroredSchemaVersion = \(CaseManifest.schemaVersion)") {
            let message = "PanoKit/Tests/PanoKitTests/CorpusManifestTests.swift declares a different "
                + "mirroredSchemaVersion than CaseManifest.schemaVersion "
                + "(\(CaseManifest.schemaVersion)) — update the mirror."
            Issue.record(Comment(rawValue: message))
        }
        // Every metric the mirror knows about must still exist in the catalog.
        for key in MetricCatalog.all.map(\.key) where text.contains("\"\(key)\"") {
            #expect(MetricCatalog.byKey[key] != nil)
        }
    }
}
