import Foundation
import PanoCheckKit
import PanoCore
import PanoTypes

@main
struct PanoCheckCLI {

    static func main() async {
        let argv = Array(CommandLine.arguments.dropFirst())
        do {
            let options = try Options.parse(argv)
            switch options.command {
            case .help:
                print(Options.helpText)
                exit(0)
            case .listMetrics:
                listMetrics()
                exit(0)
            case .corpusInit(let dir):
                try runCorpusInit(dir, options)
                exit(0)
            case .run:
                let code = try await runCorpus(options)
                exit(code)
            }
        } catch let e as CorpusError {
            FileHandle.standardError.write(Data(("error: " + e.description + "\n").utf8))
            exit(2)
        } catch {
            FileHandle.standardError.write(Data(("internal error: \(error)\n").utf8))
            exit(3)
        }
    }

    // MARK: - list-metrics

    static func listMetrics() {
        print("Metrics usable in a manifest `expect` / `tolerance` block:\n")
        for d in MetricCatalog.all {
            let dir: String
            switch d.direction {
            case .lowerIsBetter: dir = "lower better"
            case .higherIsBetter: dir = "higher better"
            case .informational: dir = "informational"
            case .categorical: dir = "enumerated"
            }
            let tol = d.direction == .categorical ? "—"
                : String(format: "±%.3g abs / %.0f%% rel", d.absoluteTolerance, d.relativeTolerance * 100)
            print(String(format: "  %-24@  %-14@  %-9@  %@",
                         d.key as NSString, dir as NSString,
                         (d.gated ? "GATED" : "ungated") as NSString, tol as NSString))
            print("      \(d.summary)")
        }
        if !MetricCatalog.aliases.isEmpty {
            print("\nAliases:")
            for (a, k) in MetricCatalog.aliases.sorted(by: { $0.key < $1.key }) { print("  \(a) → \(k)") }
        }
    }

    // MARK: - corpus-init

    static func runCorpusInit(_ dir: String, _ o: Options) throws {
        let frames = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath).standardizedFileURL
        var root: URL? = nil
        if let c = o.corpus {
            root = URL(fileURLWithPath: (c as NSString).expandingTildeInPath).standardizedFileURL
            try FileManager.default.createDirectory(at: root!, withIntermediateDirectories: true)
        }
        let outcome = try CorpusInit.scaffold(.init(
            framesDirectory: frames, corpusRoot: root, id: o.initID,
            projection: o.initProjection, geometry: o.initGeometry,
            scenario: o.initScenario, copyFrames: o.initCopy, force: o.initForce))

        print("Created case \(outcome.caseDirectory.lastPathComponent)")
        print("  manifest : \(outcome.manifestPath.path)")
        print("  frames   : \(outcome.frameCount)\(outcome.linked ? " (symlinked)" : "")")
        if let camera = outcome.camera { print("  camera   : \(camera) (from EXIF — check it)") }
        print("""

        Next:
          1. Edit the manifest: add scenario tags from docs/corpus.md.
          2. panocheck --filter \(outcome.caseDirectory.lastPathComponent) --baseline <baseline.json> --update-baseline
          3. Eyeball <out>/report.html before you trust the frozen numbers.
        """)
    }

    // MARK: - run

    static func runCorpus(_ o: Options) async throws -> Int32 {
        let fm = FileManager.default
        let root = try Corpus.resolveRoot(explicit: o.corpus)
        let (cases, skippedManifests) = try Corpus.load(root: root, filters: o.filters)

        guard !cases.isEmpty else {
            // A filter that matches nothing must NOT exit 0 — that is precisely
            // how a corpus quietly stops running.
            throw CorpusError.usage(
                o.filters.isEmpty
                ? "Every case under \(root.path) is disabled. Nothing to run."
                : "No case matches --filter \(o.filters.joined(separator: " / ")). "
                  + "Known ids: \(skippedManifests.map(\.id).joined(separator: ", "))")
        }

        let engine = PanoEngine()
        guard engine.isEngineOnline else {
            throw CorpusError.usage("""
            The stitching engine is offline (backend: \(engine.backendDescription)). \
            PanoKit/Vendor/opencv2.xcframework is gitignored and rebuilt by \
            CVPrebuilt/build-opencv-xcframework.sh — run that first. Scoring an offline \
            engine would report every case as a clean failure, which is worse than not running.
            """)
        }

        let outDir = URL(fileURLWithPath: (o.out as NSString).expandingTildeInPath).standardizedFileURL
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
        let workRoot = outDir.appendingPathComponent("work", isDirectory: true)
        try? fm.removeItem(at: workRoot)
        try fm.createDirectory(at: workRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workRoot) }

        if !o.quiet {
            print("panocheck: \(cases.count) case(s) from \(root.path)"
                  + (skippedManifests.isEmpty ? "" : " (\(skippedManifests.count) skipped)"))
            print("           backend: \(engine.backendDescription)")
        }

        let runner = CaseRunner(workRoot: workRoot, keepOutputs: o.keepOutputs,
                                previewPixels: o.previewPixels,
                                determinismOverride: o.determinism,
                                wantsPreviews: o.writeHTML)

        var products: [CaseRunner.Product] = []
        products.reserveCapacity(cases.count)
        let startedAll = Date()

        await withTaskGroup(of: CaseRunner.Product.self) { group in
            var pending = cases.makeIterator()
            var inFlight = 0
            let limit = max(1, min(o.jobs, cases.count))
            while inFlight < limit, let next = pending.next() {
                group.addTask { await runner.run(next) }
                inFlight += 1
            }
            while let product = await group.next() {
                products.append(product)
                if !o.quiet { printLine(product.record, index: products.count, total: cases.count) }
                if let next = pending.next() { group.addTask { await runner.run(next) } }
            }
        }

        products.sort { $0.record.id.localizedStandardCompare($1.record.id) == .orderedAscending }
        var records = products.map(\.record)
        let previews = Dictionary(uniqueKeysWithValues:
            products.compactMap { p in p.preview.map { (p.record.id, $0) } })

        // Cases that were parsed but not run are recorded as `skipped`, never
        // omitted — a scorecard has to account for the whole corpus.
        for m in skippedManifests {
            records.append(CaseRecord(id: m.id, status: .skipped, manifest: CaseManifestSummary(m),
                                      outcome: "skipped",
                                      failures: [m.enabled ? "filtered out" : "disabled in the manifest"]))
        }
        records.sort { $0.id.localizedStandardCompare($1.id) == .orderedAscending }

        // ── --fail-on ────────────────────────────────────────────────────────
        if let failOn = o.failOn, let threshold = MetricCatalog.gradeRank(failOn) {
            for i in records.indices where records[i].status != .skipped {
                guard let g = records[i].metrics["gradeRank"]?.number else { continue }
                if g <= threshold {
                    records[i].failures.append(
                        "--fail-on \(failOn): graded \(MetricCatalog.gradeName(rank: g))")
                    records[i].status = .failed
                }
            }
        }

        // ── baseline gate ────────────────────────────────────────────────────
        var comparisons: [CaseComparison] = []
        var comparisonByID: [String: CaseComparison] = [:]
        var baselineScorecard: Scorecard? = nil
        if let baselinePath = o.baseline,
           fm.fileExists(atPath: (baselinePath as NSString).expandingTildeInPath) {
            baselineScorecard = try Scorecard.read(
                URL(fileURLWithPath: (baselinePath as NSString).expandingTildeInPath))
        } else if let baselinePath = o.baseline, !o.updateBaseline {
            throw CorpusError.badBaseline(path: baselinePath,
                                          detail: "no such file. Create it with --update-baseline once you trust the run.")
        }

        var summary = ScorecardSummary()
        let gate = BaselineGate(toleranceScale: o.toleranceScale, gateTiming: o.gateTiming,
                                runWasFiltered: !o.filters.isEmpty)

        if let baseline = baselineScorecard {
            let overrides = Dictionary(uniqueKeysWithValues:
                cases.map { ($0.id, $0.manifest.toleranceOverrides) })
            let scratch = Scorecard(generatedAt: "", corpusRoot: root.path,
                                    engine: EngineInfo(gitRevision: nil, gitDirty: false, gitBranch: nil,
                                                       backendDescription: nil, host: "", osVersion: ""),
                                    cases: records, summary: .init())
            comparisons = gate.compare(current: scratch, baseline: baseline, overrides: overrides)
            comparisonByID = Dictionary(uniqueKeysWithValues: comparisons.map { ($0.id, $0) })

            for i in records.indices {
                guard let cmp = comparisonByID[records[i].id] else { continue }
                guard records[i].status != .skipped else { continue }
                let reasons = cmp.failureReasons
                if !reasons.isEmpty {
                    summary.regressions += 1
                    // --update-baseline means "I accept the new numbers", so it
                    // suppresses the regression gate — but never the expect gate,
                    // which encodes properties that must hold regardless.
                    if !o.updateBaseline {
                        records[i].failures.append(contentsOf: reasons)
                        records[i].status = .failed
                    } else {
                        records[i].failures.append(contentsOf: reasons.map { "accepted into baseline — \($0)" })
                    }
                }
                if cmp.deltas.contains(where: { $0.isImprovement }) { summary.improvements += 1 }
            }
        }

        // ── summary ──────────────────────────────────────────────────────────
        summary.total = records.count
        summary.passed = records.filter { $0.status == .passed }.count
        summary.failed = records.filter { $0.status == .failed }.count
        summary.skipped = records.filter { $0.status == .skipped }.count
        summary.errored = records.filter { $0.status == .errored }.count
        summary.totalDurationSeconds = Date().timeIntervalSince(startedAll)
        let ranks = records.compactMap { $0.metrics["gradeRank"]?.number }
        summary.worstGrade = ranks.min().map { MetricCatalog.gradeName(rank: $0) }

        let scorecard = Scorecard(generatedAt: iso8601(Date()), corpusRoot: root.path,
                                  engine: engineInfo(engine),
                                  cases: records, summary: summary,
                                  comparison: comparisons.isEmpty ? nil : comparisons,
                                  baselinePath: baselineScorecard != nil ? o.baseline : nil)

        let scorecardURL = outDir.appendingPathComponent("scorecard.json")
        try scorecard.write(to: scorecardURL)

        var reportURL: URL? = nil
        if o.writeHTML {
            let html = ReportHTML.render(scorecard: scorecard, comparisons: comparisonByID, previews: previews)
            let url = outDir.appendingPathComponent("report.html")
            try Data(html.utf8).write(to: url, options: .atomic)
            reportURL = url
        }

        if o.updateBaseline {
            let target = o.baseline.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                ?? outDir.appendingPathComponent("baseline.json")
            try scorecard.asBaseline.write(to: target)
            if !o.quiet { print("baseline updated: \(target.path)") }
        }

        // ── report ───────────────────────────────────────────────────────────
        print("")
        for r in records where r.status == .failed || r.status == .errored {
            print("FAIL \(r.id)")
            for f in r.failures { print("     • \(f)") }
        }
        print("""
        \(summary.passed)/\(summary.total - summary.skipped) passed \
        (\(summary.failed) failed, \(summary.errored) errored, \(summary.skipped) skipped) \
        · \(summary.regressions) regressions · \(summary.improvements) improved \
        · worst grade \(summary.worstGrade ?? "n/a") · \(String(format: "%.1f", summary.totalDurationSeconds))s
        """)
        print("scorecard: \(scorecardURL.path)")
        if let reportURL { print("report:    \(reportURL.path)") }

        let failed = summary.failed + summary.errored
        return failed > 0 ? 1 : 0
    }

    // MARK: - Helpers

    static func printLine(_ r: CaseRecord, index: Int, total: Int) {
        let mark = r.status == .passed ? "ok  " : "FAIL"
        let grade = r.grade ?? (r.outcome == "failure" ? (r.error ?? "failed") : "no-grade")
        print(String(format: "[%2d/%2d] %@ %-38@ %-10@ %6.1fs",
                     index, total, mark as NSString, r.id as NSString,
                     grade as NSString, r.durationSeconds))
    }

    static func iso8601(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    static func engineInfo(_ engine: PanoEngine) -> EngineInfo {
        let repo = repositoryRoot()
        return EngineInfo(gitRevision: git(["rev-parse", "--short", "HEAD"], in: repo),
                          gitDirty: !(git(["status", "--porcelain"], in: repo) ?? "").isEmpty,
                          gitBranch: git(["rev-parse", "--abbrev-ref", "HEAD"], in: repo),
                          backendDescription: engine.backendDescription,
                          host: ProcessInfo.processInfo.hostName,
                          osVersion: ProcessInfo.processInfo.operatingSystemVersionString)
    }

    /// Tools/panocheck/Sources/panocheck/Main.swift → repo root.
    static func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // panocheck
            .deletingLastPathComponent()   // Sources
            .deletingLastPathComponent()   // panocheck
            .deletingLastPathComponent()   // Tools
            .deletingLastPathComponent()   // repo root
    }

    static func git(_ args: [String], in directory: URL) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", directory.path] + args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        let s = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }
}
