import Foundation

/// A JSON scalar as it appears on the right-hand side of an `expect` entry.
/// `expect` mixes types on purpose — `"framesUsed": 14` and
/// `"seamStepP95": "<3.5"` and `"projection": "spherical"` all read naturally —
/// so the decoder has to accept any scalar and let `Expectation` interpret it.
public enum JSONScalar: Sendable, Equatable, Codable {
    case number(Double)
    case string(String)
    case bool(Bool)

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let d = try? c.decode(Double.self) { self = .number(d); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        throw DecodingError.dataCorruptedError(
            in: c, debugDescription: "expect values must be a number, string or bool")
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .number(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .bool(let b): try c.encode(b)
        }
    }

    /// How the value was written, for echoing back in reports and errors.
    public var raw: String {
        switch self {
        case .number(let d): return d == d.rounded() && abs(d) < 1e15
            ? String(Int(d)) : String(d)
        case .string(let s): return s
        case .bool(let b): return b ? "true" : "false"
        }
    }
}

/// The comparison operators an `expect` expression may use.
public enum Comparison: String, Sendable, Codable, CaseIterable, Equatable {
    case ge = ">="
    case le = "<="
    case eq = "=="
    case ne = "!="
    case gt = ">"
    case lt = "<"

    /// Two-character operators first — otherwise ">=" parses as ">" plus a
    /// garbage operand "=0.88", which would then fail to parse as a number and
    /// (in a sloppier implementation) get skipped.
    static let parseOrder: [Comparison] = [.ge, .le, .eq, .ne, .gt, .lt]

    public func apply(_ lhs: Double, _ rhs: Double) -> Bool {
        switch self {
        case .gt: return lhs > rhs
        case .lt: return lhs < rhs
        case .ge: return lhs >= rhs
        case .le: return lhs <= rhs
        case .eq: return lhs == rhs
        case .ne: return lhs != rhs
        }
    }

    public var isOrdering: Bool { self != .eq && self != .ne }
}

/// One parsed assertion from a manifest's `expect` block.
///
/// Parsing is separated from evaluation so that a typo fails at load time, for
/// every case, before any stitching happens — rather than at evaluation time on
/// one case, where it could be mistaken for a pass.
public struct Expectation: Sendable, Equatable, Codable {
    /// The key exactly as written in the manifest (may be an alias).
    public let rawKey: String
    /// The canonical metric key it resolves to.
    public let key: String
    public let comparison: Comparison
    public let operand: MetricValue
    /// The right-hand side exactly as written.
    public let rawValue: String

    public var expression: String {
        switch operand {
        case .number(let d):
            let n = d == d.rounded() && abs(d) < 1e15 ? String(Int(d)) : String(d)
            return "\(comparison.rawValue) \(n)"
        case .text(let s):
            return "\(comparison.rawValue) \(s)"
        }
    }

    // MARK: Parsing

    /// Parse one `"<metric>": <scalar>` entry.
    ///
    /// Accepted forms:
    ///   * `"framesUsed": 14`              → `== 14`
    ///   * `"framesUsed": "14"`            → `== 14`
    ///   * `"residualP90": "<6.0"`         → `< 6.0`
    ///   * `"overlapAgreementP10": ">=0.88"`
    ///   * `"projection": "spherical"`     → `== spherical`
    ///   * `"grade": ">=good"`             → ordered on the grade rank
    ///
    /// Throws — never silently ignores — on unknown metrics, unparseable
    /// operands, and operator/type mismatches.
    public static func parse(rawKey: String, value: JSONScalar, caseID: String) throws -> Expectation {
        guard let canonical = MetricCatalog.canonicalKey(rawKey),
              let descriptor = MetricCatalog.byKey[canonical] else {
            throw CorpusError.unknownMetric(key: rawKey, caseID: caseID,
                                            didYouMean: MetricCatalog.suggestion(for: rawKey))
        }

        let raw = value.raw
        var comparison: Comparison = .eq
        var operandText: String

        switch value {
        case .number(let d):
            guard descriptor.direction != .categorical else {
                throw CorpusError.expressionTypeMismatch(
                    key: rawKey, raw: raw, caseID: caseID,
                    detail: "\"\(canonical)\" is an enumerated value, not a number")
            }
            return Expectation(rawKey: rawKey, key: canonical, comparison: .eq,
                               operand: .number(d), rawValue: raw)
        case .bool:
            throw CorpusError.expressionTypeMismatch(
                key: rawKey, raw: raw, caseID: caseID,
                detail: "booleans are not comparable; write an explicit value or use expect.outcome")
        case .string(let s):
            let trimmed = s.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else {
                throw CorpusError.badExpression(key: rawKey, raw: raw, caseID: caseID,
                                                detail: "empty expression")
            }
            if let op = Comparison.parseOrder.first(where: { trimmed.hasPrefix($0.rawValue) }) {
                comparison = op
                operandText = String(trimmed.dropFirst(op.rawValue.count))
                    .trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("=") {
                // Tolerate a single "=" — it can only mean equality.
                comparison = .eq
                operandText = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            } else {
                comparison = .eq
                operandText = trimmed
            }
            guard !operandText.isEmpty else {
                throw CorpusError.badExpression(key: rawKey, raw: raw, caseID: caseID,
                                                detail: "operator \"\(comparison.rawValue)\" with no value")
            }
        }

        // Type / operator legality, decided by the metric's own kind.
        if descriptor.direction == .categorical {
            if canonical == "grade" {
                guard MetricCatalog.gradeRank(operandText) != nil else {
                    throw CorpusError.expressionTypeMismatch(
                        key: rawKey, raw: raw, caseID: caseID,
                        detail: "\"\(operandText)\" is not a grade (excellent, good, fair, poor)")
                }
            } else if comparison.isOrdering {
                throw CorpusError.expressionTypeMismatch(
                    key: rawKey, raw: raw, caseID: caseID,
                    detail: "\"\(canonical)\" is an enumerated value — only == and != apply")
            } else if Double(operandText) != nil {
                throw CorpusError.expressionTypeMismatch(
                    key: rawKey, raw: raw, caseID: caseID,
                    detail: "\"\(canonical)\" is an enumerated value, not a number")
            }
            return Expectation(rawKey: rawKey, key: canonical, comparison: comparison,
                               operand: .text(operandText), rawValue: raw)
        }

        guard let number = Double(operandText), number.isFinite else {
            throw CorpusError.expressionTypeMismatch(
                key: rawKey, raw: raw, caseID: caseID,
                detail: "\"\(canonical)\" is numeric — \"\(operandText)\" is not a finite number")
        }
        return Expectation(rawKey: rawKey, key: canonical, comparison: comparison,
                           operand: .number(number), rawValue: raw)
    }

    // MARK: Evaluation

    /// Evaluate against a measured set.
    ///
    /// A metric that is absent — which is exactly what happens when
    /// `PanoResult.quality` is nil because scoring was skipped — FAILS. `nil`
    /// quality means "unknown", and an unknown must never satisfy an assertion.
    public func evaluate(_ metrics: MetricSet) -> ExpectationResult {
        guard let actual = metrics[key] else {
            return ExpectationResult(
                key: key, rawKey: rawKey, expression: expression, actual: nil, passed: false,
                detail: "not reported — the engine returned no quality for this stitch "
                      + "(nil quality is \"unknown\", never \"good\")")
        }

        switch (actual, operand) {
        case (.number(let a), .number(let b)):
            let ok = comparison.apply(a, b)
            return ExpectationResult(key: key, rawKey: rawKey, expression: expression,
                                     actual: actual, passed: ok,
                                     detail: ok ? nil : "measured \(fmt(a)), expected \(expression)")

        case (.text(let a), .text(let b)):
            if key == "grade", comparison.isOrdering {
                guard let ra = MetricCatalog.gradeRank(a), let rb = MetricCatalog.gradeRank(b) else {
                    return ExpectationResult(key: key, rawKey: rawKey, expression: expression,
                                             actual: actual, passed: false,
                                             detail: "unrecognised grade \"\(a)\"")
                }
                let ok = comparison.apply(ra, rb)
                return ExpectationResult(key: key, rawKey: rawKey, expression: expression,
                                         actual: actual, passed: ok,
                                         detail: ok ? nil : "measured \(a), expected \(expression)")
            }
            let ok = (comparison == .ne) ? (a != b) : (a == b)
            return ExpectationResult(key: key, rawKey: rawKey, expression: expression,
                                     actual: actual, passed: ok,
                                     detail: ok ? nil : "measured \(a), expected \(expression)")

        default:
            // Can only happen if the catalog and the producer disagree about a
            // metric's kind — a bug, so it fails loudly rather than passing.
            return ExpectationResult(key: key, rawKey: rawKey, expression: expression,
                                     actual: actual, passed: false,
                                     detail: "measured value type does not match the expectation")
        }
    }

    private func fmt(_ d: Double) -> String {
        let decimals = MetricCatalog.byKey[key]?.decimals ?? 3
        return String(format: "%.\(decimals)f", d)
    }
}

/// The outcome of one assertion, carried into the scorecard so a failure is
/// explicable from the JSON alone without re-running.
public struct ExpectationResult: Sendable, Equatable, Codable {
    public var key: String
    public var rawKey: String
    public var expression: String
    public var actual: MetricValue?
    public var passed: Bool
    public var detail: String?

    public init(key: String, rawKey: String, expression: String,
                actual: MetricValue?, passed: Bool, detail: String?) {
        self.key = key; self.rawKey = rawKey; self.expression = expression
        self.actual = actual; self.passed = passed; self.detail = detail
    }
}
