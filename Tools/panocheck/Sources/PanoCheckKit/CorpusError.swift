import Foundation

/// Every way the corpus harness can refuse to run.
///
/// These are all *operator* errors — a bad manifest, a missing corpus root, an
/// expectation naming a metric that does not exist. They are deliberately loud
/// and specific: the failure mode this whole tool exists to prevent is a harness
/// that silently reports green, and the second-most-likely way to get there
/// (after a broken evaluator) is a typo in `case.json` that is quietly ignored.
public enum CorpusError: Error, CustomStringConvertible, Equatable, Sendable {

    /// `--corpus` was not given and `PANO_CORPUS` is unset.
    case corpusRootUnspecified
    /// The corpus root exists in the arguments but not on disk.
    case corpusRootMissing(path: String)
    /// The corpus root is a real directory but contains no `case.json` anywhere.
    case corpusEmpty(path: String)
    /// A `case.json` could not be read or decoded.
    case malformedManifest(path: String, detail: String)
    /// An `expect` key that is not a known `StitchQuality` metric (or alias).
    /// This must be an error and never a silent skip.
    case unknownMetric(key: String, caseID: String, didYouMean: String?)
    /// An `expect` value that is not a parseable comparison expression.
    case badExpression(key: String, raw: String, caseID: String, detail: String)
    /// An `expect` expression whose operand type does not match its metric
    /// (e.g. `"coverage": "spherical"` or `"projection": ">2"`).
    case expressionTypeMismatch(key: String, raw: String, caseID: String, detail: String)
    /// `expect.error` naming something that is not a `PanoError` case.
    case unknownExpectedError(name: String, caseID: String)
    /// A case directory with a manifest but no frames.
    case noFrames(caseID: String, path: String)
    /// `--baseline` pointed at something that is not a scorecard.
    case badBaseline(path: String, detail: String)
    /// A CLI argument problem.
    case usage(String)

    public var description: String {
        switch self {
        case .corpusRootUnspecified:
            return """
            No corpus root. The corpus images are NOT in this repository (they are \
            gigabytes and are versioned separately) — point the tool at your local \
            copy with --corpus <dir> or by exporting PANO_CORPUS=<dir>. \
            See docs/corpus.md for what the corpus must contain and how to build one.
            """
        case .corpusRootMissing(let path):
            return """
            Corpus root does not exist: \(path)
            The corpus is external to the repo on purpose. Either mount/sync your \
            copy at that path, or pass --corpus <dir> / export PANO_CORPUS=<dir> \
            pointing at where it actually lives. `panocheck corpus-init <frames-dir>` \
            will scaffold the first case for you.
            """
        case .corpusEmpty(let path):
            return """
            No cases found under \(path) — a case is any directory containing a \
            case.json manifest. Scaffold one with:
                panocheck corpus-init <folder-of-frames> --corpus \(path)
            """
        case .malformedManifest(let path, let detail):
            return "Malformed manifest \(path): \(detail)"
        case .unknownMetric(let key, let caseID, let hint):
            let suffix = hint.map { " Did you mean \"\($0)\"?" } ?? ""
            return """
            Unknown metric \"\(key)\" in expect block of case \"\(caseID)\".\(suffix) \
            Valid metrics: \(MetricCatalog.allKeys.joined(separator: ", ")).
            """
        case .badExpression(let key, let raw, let caseID, let detail):
            return "Bad expect expression for \"\(key)\" in case \"\(caseID)\": \"\(raw)\" — \(detail)"
        case .expressionTypeMismatch(let key, let raw, let caseID, let detail):
            return "Type mismatch for \"\(key)\" in case \"\(caseID)\": \"\(raw)\" — \(detail)"
        case .unknownExpectedError(let name, let caseID):
            return """
            Unknown expected error \"\(name)\" in case \"\(caseID)\". Valid: \
            \(ExpectBlock.knownErrorNames.sorted().joined(separator: ", ")).
            """
        case .noFrames(let caseID, let path):
            return "Case \"\(caseID)\" has a manifest but no source frames in \(path)."
        case .badBaseline(let path, let detail):
            return "Cannot read baseline \(path): \(detail)"
        case .usage(let m):
            return m
        }
    }
}
