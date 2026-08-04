import Foundation
import PanoTypes

/// The parsed `expect` block of a case manifest.
///
/// There are deliberately **no reserved keys**: `outcome` and `error` are
/// ordinary metrics in `MetricCatalog`, so `{"outcome": "failure", "error":
/// "needMoreImages"}` is parsed and evaluated by exactly the same code path as
/// `{"seamStepP95": "<3.5"}`. One evaluator, one place to get it wrong, one
/// place covered by tests.
public struct ExpectBlock: Sendable, Equatable, Codable {

    public var expectations: [Expectation]

    public init(expectations: [Expectation]) { self.expectations = expectations }

    /// `PanoError` case names a manifest may name in `expect.error`.
    /// Mirrors `PanoTypes.PanoError`; validated at parse time so a renamed case
    /// surfaces as a manifest error rather than as an assertion that can never
    /// be satisfied.
    public static let knownErrorNames: Set<String> = [
        "engineOffline", "needMoreImages", "homographyFailed",
        "cameraParamsFailed", "invalidInput", "metal", "io",
    ]

    /// Keys that remain meaningful when the stitch is expected to fail. Anything
    /// else (a residual, a coverage) cannot exist for a stitch that produced no
    /// panorama, so asserting on it is a manifest bug.
    static let keysValidUnderExpectedFailure: Set<String> = ["outcome", "error", "durationSeconds"]

    /// True when the manifest asserts the engine must refuse the set.
    public var expectsFailure: Bool {
        if let e = expectations.first(where: { $0.key == "outcome" && $0.comparison == .eq }) {
            return e.operand.text == "failure"
        }
        // Naming an expected error implies expecting a failure.
        return expectations.contains { $0.key == "error" && $0.comparison == .eq }
    }

    public var expectedError: String? {
        expectations.first { $0.key == "error" && $0.comparison == .eq }?.operand.text
    }

    /// Build from the raw `{key: scalar}` map, validating every entry.
    ///
    /// Adds an implicit `outcome == success` when the manifest says nothing about
    /// the outcome, so a case whose engine call throws can never come out green
    /// just because its expect block happened to be empty.
    public static func parse(_ raw: [String: JSONScalar], caseID: String) throws -> ExpectBlock {
        var parsed: [Expectation] = []
        for key in raw.keys.sorted() {                    // sorted → deterministic reports
            parsed.append(try Expectation.parse(rawKey: key, value: raw[key]!, caseID: caseID))
        }

        // `expect.error` must name a real PanoError case.
        for e in parsed where e.key == "error" {
            if let name = e.operand.text, !knownErrorNames.contains(name) {
                throw CorpusError.unknownExpectedError(name: name, caseID: caseID)
            }
        }
        // `expect.outcome` must be success|failure.
        for e in parsed where e.key == "outcome" {
            if let v = e.operand.text, v != "success", v != "failure" {
                throw CorpusError.expressionTypeMismatch(
                    key: e.rawKey, raw: e.rawValue, caseID: caseID,
                    detail: "outcome must be \"success\" or \"failure\"")
            }
        }

        var block = ExpectBlock(expectations: parsed)

        if block.expectsFailure {
            // Guard the most dangerous manifest mistake: an expect-failure case
            // that also asserts quality numbers. Those can never be measured, so
            // silently dropping them would make the case unfalsifiable.
            if let stray = parsed.first(where: { !keysValidUnderExpectedFailure.contains($0.key) }) {
                throw CorpusError.expressionTypeMismatch(
                    key: stray.rawKey, raw: stray.rawValue, caseID: caseID,
                    detail: "this case expects the stitch to FAIL, so no quality metric can be "
                          + "measured; only \(keysValidUnderExpectedFailure.sorted().joined(separator: ", ")) "
                          + "may be asserted")
            }
            if !parsed.contains(where: { $0.key == "outcome" }) {
                block.expectations.insert(
                    Expectation(rawKey: "outcome", key: "outcome", comparison: .eq,
                                operand: .text("failure"), rawValue: "failure"), at: 0)
            }
        } else if !parsed.contains(where: { $0.key == "outcome" }) {
            block.expectations.insert(
                Expectation(rawKey: "outcome", key: "outcome", comparison: .eq,
                            operand: .text("success"), rawValue: "success"), at: 0)
        }
        return block
    }
}

/// One corpus case: a directory of frames plus the `case.json` that says what the
/// engine is supposed to do with them.
public struct CaseManifest: Sendable, Equatable {

    // Identity / documentation ------------------------------------------------
    public var id: String
    public var camera: String?
    /// Free-form tags (`parallax-near`, `low-texture-wall`, …). Also what
    /// `--filter` matches against, so the scenario matrix in docs/corpus.md is
    /// runnable: `panocheck --filter repetitive-texture`.
    public var scenario: [String]
    /// Frame count the manifest claims. Cross-checked against what is on disk —
    /// a case that quietly lost a frame would otherwise shift every metric and
    /// look like an engine regression.
    public var declaredFrameCount: Int?
    public var notes: String?
    /// Set false to park a case without deleting it (still listed, never run).
    public var enabled: Bool

    // Stitch configuration ----------------------------------------------------
    public var geometry: CaptureGeometry
    public var projection: PanoProjection
    public var bitDepth: BitDepth
    public var deghost: Bool
    public var hdrMerge: Bool
    public var exposureCompensation: Bool
    public var autoCrop: Bool
    public var matchConfidence: Float
    public var detectMultiplePanoramas: Bool
    /// Optional subdirectory holding the frames (default: the case directory).
    public var framesDirectory: String?

    // Harness behaviour -------------------------------------------------------
    /// Stitch twice and require identical scores and identical pixels. `nil`
    /// inherits the run-level `--determinism` flag.
    public var determinism: Bool?
    /// Fail the case if it has not finished in this long. `nil` = no limit.
    public var timeoutSeconds: Double?
    /// Per-metric baseline tolerance overrides for this case — for the cases the
    /// engine is legitimately noisy on (heavy parallax, near-degenerate sets).
    public var toleranceOverrides: [String: Double]

    public var expect: ExpectBlock

    /// Where the manifest was read from (not serialised).
    public var directory: URL

    public init(id: String, directory: URL,
                camera: String? = nil, scenario: [String] = [],
                declaredFrameCount: Int? = nil, notes: String? = nil, enabled: Bool = true,
                geometry: CaptureGeometry = .rotational,
                projection: PanoProjection = .spherical,
                bitDepth: BitDepth = .eight,
                deghost: Bool = false, hdrMerge: Bool = false,
                exposureCompensation: Bool = true, autoCrop: Bool = true,
                matchConfidence: Float = 0.5, detectMultiplePanoramas: Bool = false,
                framesDirectory: String? = nil,
                determinism: Bool? = nil, timeoutSeconds: Double? = nil,
                toleranceOverrides: [String: Double] = [:],
                expect: ExpectBlock = ExpectBlock(expectations: [])) {
        self.id = id; self.directory = directory
        self.camera = camera; self.scenario = scenario
        self.declaredFrameCount = declaredFrameCount; self.notes = notes; self.enabled = enabled
        self.geometry = geometry; self.projection = projection; self.bitDepth = bitDepth
        self.deghost = deghost; self.hdrMerge = hdrMerge
        self.exposureCompensation = exposureCompensation; self.autoCrop = autoCrop
        self.matchConfidence = matchConfidence
        self.detectMultiplePanoramas = detectMultiplePanoramas
        self.framesDirectory = framesDirectory
        self.determinism = determinism; self.timeoutSeconds = timeoutSeconds
        self.toleranceOverrides = toleranceOverrides
        self.expect = expect
    }

    /// The `StitchOptions` this case asks for.
    public var stitchOptions: StitchOptions {
        var o = StitchOptions(projection: projection, geometry: geometry, bitDepth: bitDepth,
                              hdrMerge: hdrMerge, deghost: deghost,
                              exposureCompensation: exposureCompensation,
                              autoCrop: autoCrop, matchConfidence: matchConfidence,
                              detectMultiplePanoramas: detectMultiplePanoramas)
        o.compute = .metal
        return o
    }

    /// Does this case match a `--filter` term? Matches the id, any scenario tag,
    /// the camera string, or the geometry/projection names — so both
    /// `--filter parallax` and `--filter spherical` do something sensible.
    public func matches(filter: String) -> Bool {
        let f = filter.lowercased()
        if id.lowercased().contains(f) { return true }
        if scenario.contains(where: { $0.lowercased().contains(f) }) { return true }
        if let camera, camera.lowercased().contains(f) { return true }
        if geometry.rawValue.lowercased() == f || projection.rawValue.lowercased() == f { return true }
        return false
    }

    // MARK: - Parsing

    /// Top-level keys a manifest may contain. Anything else is an error, not a
    /// shrug: `"expects"` instead of `"expect"` would otherwise turn a case into
    /// a permanently-green no-op.
    static let knownTopLevelKeys: Set<String> = [
        "id", "camera", "scenario", "frames", "notes", "enabled",
        "geometry", "projection", "bitDepth", "deghost", "hdrMerge",
        "exposureCompensation", "autoCrop", "matchConfidence", "detectMultiplePanoramas",
        "framesDirectory", "determinism", "timeoutSeconds", "tolerance", "expect",
        "schemaVersion", "$schema",
    ]

    /// Manifest schema version. Bump when the shape changes incompatibly; the
    /// mirrored parser test in PanoKit asserts on this so the two copies cannot
    /// silently drift apart.
    public static let schemaVersion = 1

    public static func decode(data: Data, path: URL, defaultID: String) throws -> CaseManifest {
        let any: Any
        do { any = try JSONSerialization.jsonObject(with: data) }
        catch { throw CorpusError.malformedManifest(path: path.path, detail: "not valid JSON — \(error.localizedDescription)") }
        guard let dict = any as? [String: Any] else {
            throw CorpusError.malformedManifest(path: path.path, detail: "top level must be a JSON object")
        }
        return try decode(dict: dict, path: path, defaultID: defaultID)
    }

    public static func decode(dict: [String: Any], path: URL, defaultID: String) throws -> CaseManifest {
        func fail(_ detail: String) -> CorpusError {
            .malformedManifest(path: path.path, detail: detail)
        }

        for key in dict.keys where !knownTopLevelKeys.contains(key) {
            throw fail("unknown key \"\(key)\". Valid keys: \(knownTopLevelKeys.sorted().joined(separator: ", "))")
        }

        let id = (dict["id"] as? String) ?? defaultID
        guard !id.isEmpty else { throw fail("\"id\" must be a non-empty string") }

        func string(_ k: String) throws -> String? {
            guard let v = dict[k] else { return nil }
            guard let s = v as? String else { throw fail("\"\(k)\" must be a string") }
            return s
        }
        func bool(_ k: String, _ dflt: Bool) throws -> Bool {
            guard let v = dict[k] else { return dflt }
            guard let b = v as? Bool else { throw fail("\"\(k)\" must be true or false") }
            return b
        }
        func optionalBool(_ k: String) throws -> Bool? {
            guard let v = dict[k] else { return nil }
            guard let b = v as? Bool else { throw fail("\"\(k)\" must be true or false") }
            return b
        }
        func number(_ k: String) throws -> Double? {
            guard let v = dict[k] else { return nil }
            guard let n = v as? NSNumber, !(v is Bool) else { throw fail("\"\(k)\" must be a number") }
            return n.doubleValue
        }

        var scenario: [String] = []
        if let v = dict["scenario"] {
            if let arr = v as? [String] { scenario = arr }
            else if let s = v as? String { scenario = [s] }
            else { throw fail("\"scenario\" must be a string or an array of strings") }
        }

        var frames: Int? = nil
        if let f = try number("frames") {
            guard f >= 0, f == f.rounded() else { throw fail("\"frames\" must be a whole number") }
            frames = Int(f)
        }

        let geometryName = try string("geometry") ?? CaptureGeometry.rotational.rawValue
        guard let geometry = CaptureGeometry(rawValue: geometryName) else {
            throw fail("\"geometry\" must be one of: \(CaptureGeometry.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        let projectionName = try string("projection") ?? PanoProjection.spherical.rawValue
        guard let projection = PanoProjection(rawValue: projectionName) else {
            throw fail("\"projection\" must be one of: \(PanoProjection.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        // 8-bit by default: the corpus scores geometry and blending, and a
        // 16-bit TIFF corpus is needlessly enormous on disk.
        let bitDepthName = try string("bitDepth") ?? BitDepth.eight.rawValue
        guard let bitDepth = BitDepth(rawValue: bitDepthName) else {
            throw fail("\"bitDepth\" must be one of: \(BitDepth.allCases.map(\.rawValue).joined(separator: ", "))")
        }

        var matchConfidence: Float = 0.5
        if let m = try number("matchConfidence") {
            guard m > 0, m <= 1 else { throw fail("\"matchConfidence\" must be in (0, 1]") }
            matchConfidence = Float(m)
        }

        var timeout: Double? = nil
        if let t = try number("timeoutSeconds") {
            guard t > 0 else { throw fail("\"timeoutSeconds\" must be positive") }
            timeout = t
        }

        var tolerance: [String: Double] = [:]
        if let v = dict["tolerance"] {
            guard let t = v as? [String: Any] else { throw fail("\"tolerance\" must be an object") }
            for (k, raw) in t {
                guard let canonical = MetricCatalog.canonicalKey(k) else {
                    throw CorpusError.unknownMetric(key: k, caseID: id,
                                                    didYouMean: MetricCatalog.suggestion(for: k))
                }
                guard let n = raw as? NSNumber, !(raw is Bool), n.doubleValue >= 0 else {
                    throw fail("\"tolerance.\(k)\" must be a non-negative number")
                }
                tolerance[canonical] = n.doubleValue
            }
        }

        var expectRaw: [String: JSONScalar] = [:]
        if let v = dict["expect"] {
            guard let e = v as? [String: Any] else { throw fail("\"expect\" must be an object") }
            for (k, raw) in e {
                if let b = raw as? Bool { expectRaw[k] = .bool(b) }
                else if let n = raw as? NSNumber { expectRaw[k] = .number(n.doubleValue) }
                else if let s = raw as? String { expectRaw[k] = .string(s) }
                else { throw fail("\"expect.\(k)\" must be a number, string or bool") }
            }
        }
        let expect = try ExpectBlock.parse(expectRaw, caseID: id)

        return CaseManifest(
            id: id,
            directory: path.deletingLastPathComponent(),
            camera: try string("camera"),
            scenario: scenario,
            declaredFrameCount: frames,
            notes: try string("notes"),
            enabled: try bool("enabled", true),
            geometry: geometry,
            projection: projection,
            bitDepth: bitDepth,
            deghost: try bool("deghost", false),
            hdrMerge: try bool("hdrMerge", false),
            exposureCompensation: try bool("exposureCompensation", true),
            autoCrop: try bool("autoCrop", true),
            matchConfidence: matchConfidence,
            detectMultiplePanoramas: try bool("detectMultiplePanoramas", false),
            framesDirectory: try string("framesDirectory"),
            determinism: try optionalBool("determinism"),
            timeoutSeconds: timeout,
            toleranceOverrides: tolerance,
            expect: expect)
    }
}

/// The compact manifest facts carried into the scorecard, so a scorecard is
/// self-describing when read months later next to a corpus that has moved on.
public struct CaseManifestSummary: Sendable, Equatable, Codable {
    public var camera: String?
    public var scenario: [String]
    public var geometry: String
    public var projection: String
    public var deghost: Bool
    public var notes: String?

    public init(_ m: CaseManifest) {
        camera = m.camera; scenario = m.scenario
        geometry = m.geometry.rawValue; projection = m.projection.rawValue
        deghost = m.deghost; notes = m.notes
    }
}
