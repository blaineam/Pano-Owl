import Foundation
import PanoCheckKit
import PanoTypes

/// Hand-rolled argument parsing.
///
/// No swift-argument-parser on purpose: this tool has to build from a cold
/// checkout with no network (the machine that runs the corpus is the machine
/// that builds OpenCV), and the flag surface is small enough that a dependency
/// would cost more than it saves.
struct Options {

    enum Command {
        case run
        case corpusInit(framesDirectory: String)
        case help
        case listMetrics
    }

    var command: Command = .run

    // Corpus / output
    var corpus: String?
    var out: String = "panocheck-out"
    var filters: [String] = []
    var jobs: Int = 1

    // Gates
    var baseline: String?
    var updateBaseline = false
    var failOn: String?
    var toleranceScale: Double = 1
    var gateTiming = false

    // Behaviour
    var determinism: Bool?           // nil = per-case manifest decides
    var keepOutputs = false
    var writeHTML = true
    var previewPixels = 900
    var quiet = false

    // corpus-init
    var initID: String?
    var initProjection: PanoProjection = .spherical
    var initGeometry: CaptureGeometry = .rotational
    var initScenario: [String] = []
    var initCopy = false
    var initForce = false

    static func parse(_ argv: [String]) throws -> Options {
        var o = Options()
        var args = argv
        var positional: [String] = []

        if let first = args.first, !first.hasPrefix("-") {
            switch first {
            case "run":
                args.removeFirst()
            case "corpus-init":
                args.removeFirst()
                o.command = .corpusInit(framesDirectory: "")
            case "list-metrics":
                args.removeFirst()
                o.command = .listMetrics
            case "help":
                args.removeFirst()
                o.command = .help
            default:
                break   // bare invocation with positional args
            }
        }

        var i = 0
        func next(_ flag: String) throws -> String {
            i += 1
            guard i < args.count else { throw CorpusError.usage("\(flag) needs a value") }
            return args[i]
        }

        while i < args.count {
            let a = args[i]
            switch a {
            case "-h", "--help": o.command = .help
            case "--corpus": o.corpus = try next(a)
            case "--out", "-o": o.out = try next(a)
            case "--filter", "-f": o.filters.append(try next(a))
            case "--jobs", "-j":
                let v = try next(a)
                guard let n = Int(v), n >= 1 else { throw CorpusError.usage("--jobs needs a positive integer") }
                o.jobs = n
            case "--baseline", "-b": o.baseline = try next(a)
            case "--update-baseline": o.updateBaseline = true
            case "--fail-on":
                let v = try next(a)
                guard MetricCatalog.gradeRank(v) != nil else {
                    throw CorpusError.usage("--fail-on needs one of: excellent, good, fair, poor")
                }
                o.failOn = v
            case "--tolerance-scale":
                let v = try next(a)
                guard let d = Double(v), d > 0 else { throw CorpusError.usage("--tolerance-scale needs a positive number") }
                o.toleranceScale = d
            case "--gate-timing": o.gateTiming = true
            case "--determinism": o.determinism = true
            case "--no-determinism": o.determinism = false
            case "--keep-outputs": o.keepOutputs = true
            case "--no-html": o.writeHTML = false
            case "--preview-pixels":
                let v = try next(a)
                guard let n = Int(v), n >= 64 else { throw CorpusError.usage("--preview-pixels needs an integer ≥ 64") }
                o.previewPixels = n
            case "--quiet", "-q": o.quiet = true
            case "--id": o.initID = try next(a)
            case "--projection":
                let v = try next(a)
                guard let p = PanoProjection(rawValue: v) else {
                    throw CorpusError.usage("--projection needs one of: \(PanoProjection.allCases.map(\.rawValue).joined(separator: ", "))")
                }
                o.initProjection = p
            case "--geometry":
                let v = try next(a)
                guard let g = CaptureGeometry(rawValue: v) else {
                    throw CorpusError.usage("--geometry needs one of: \(CaptureGeometry.allCases.map(\.rawValue).joined(separator: ", "))")
                }
                o.initGeometry = g
            case "--scenario": o.initScenario.append(contentsOf: try next(a).split(separator: ",").map(String.init))
            case "--copy": o.initCopy = true
            case "--force": o.initForce = true
            default:
                if a.hasPrefix("-") { throw CorpusError.usage("Unknown option \(a). Try --help.") }
                positional.append(a)
            }
            i += 1
        }

        if case .corpusInit = o.command {
            guard let dir = positional.first else {
                throw CorpusError.usage("corpus-init needs a folder of frames: panocheck corpus-init <dir>")
            }
            o.command = .corpusInit(framesDirectory: dir)
        } else if case .run = o.command, let stray = positional.first {
            throw CorpusError.usage("Unexpected argument \"\(stray)\". Try --help.")
        }
        return o
    }

    static let helpText = """
    panocheck — Pano Owl stitch-quality regression corpus runner

    USAGE
      panocheck [run] [options]              stitch every corpus case and gate on quality
      panocheck corpus-init <frames-dir>     scaffold a new case directory + case.json
      panocheck list-metrics                 print every metric name usable in expect/tolerance
      panocheck --help

    THE CORPUS IS NOT IN THIS REPO. It is gigabytes of camera originals, versioned
    separately. Point the tool at your copy with --corpus <dir> or PANO_CORPUS=<dir>.
    See docs/corpus.md for the scenario matrix the corpus is meant to cover.

    RUN OPTIONS
      --corpus <dir>        Corpus root (default: $PANO_CORPUS)
      --out, -o <dir>       Where scorecard.json / report.html go (default: ./panocheck-out)
      --filter, -f <term>   Only cases whose id / scenario tag / camera / projection
                            contains <term>. Repeatable (OR).
      --jobs, -j <n>        Cases to stitch concurrently (default 1 — the engine is
                            GPU-bound, and concurrency perturbs timings)
      --baseline, -b <f>    Scorecard to diff against. THE PRIMARY GATE.
      --update-baseline     Write this run's scorecard over the baseline path and do
                            not fail on regressions (expect blocks are still enforced)
      --fail-on <grade>     Also fail if any case grades at or below this
                            (excellent|good|fair|poor)
      --tolerance-scale <f> Multiply every baseline tolerance (default 1; >1 loosens)
      --gate-timing         Also gate the ungated metrics (wall clock, canvas size)
      --determinism         Stitch every case twice; require identical scores + pixels
      --no-determinism      Never do the double run, even where a manifest asks for it
      --keep-outputs        Keep the stitched panoramas under <out>/results/
      --no-html             Skip the contact sheet
      --preview-pixels <n>  Long side of the inlined previews (default 900)
      --quiet, -q           Only print the summary

    CORPUS-INIT OPTIONS
      --corpus <dir>        Create the case under this root (links the frames in).
                            Omit to turn the frames folder itself into the case.
      --id <name>           Case id (default: slug of the folder name)
      --projection <p>      planar | cylindrical | spherical (default spherical)
      --geometry <g>        rotational | planar (default rotational)
      --scenario a,b,c      Scenario tags from the docs/corpus.md matrix
      --copy                Copy frames instead of symlinking them
      --force               Overwrite an existing case.json

    EXIT CODES
      0  every case passed its expect block, nothing regressed past tolerance
      1  a gate failed (expect violation, baseline regression, --fail-on, determinism)
      2  usage / configuration problem (no corpus, bad manifest, engine offline)
      3  the harness itself errored
    """
}
