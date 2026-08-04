import Foundation
import PanoCheckKit
import PanoCore
import PanoTypes

/// Stitches one corpus case and turns the result into a `CaseRecord`.
///
/// Every failure path here produces a record rather than throwing: a corpus run
/// that aborts on the first bad case tells you about one problem per run, which
/// is useless when you are trying to see whether a change made things better or
/// worse overall.
struct CaseRunner: Sendable {

    var workRoot: URL
    var keepOutputs: Bool
    var previewPixels: Int
    var determinismOverride: Bool?
    var wantsPreviews: Bool

    /// Result plus the (large) preview string, kept out of `CaseRecord` so the
    /// scorecard JSON stays diffable and small.
    struct Product: Sendable {
        var record: CaseRecord
        var preview: String?
    }

    func run(_ item: CorpusCase) async -> Product {
        let manifest = item.manifest
        let summary = CaseManifestSummary(manifest)
        let fm = FileManager.default

        let caseWork = workRoot.appendingPathComponent(manifest.id, isDirectory: true)
        try? fm.createDirectory(at: caseWork, withIntermediateDirectories: true)

        let wantsDeterminism = determinismOverride ?? manifest.determinism ?? false

        let started = Date()
        let first = await stitch(item, into: caseWork.appendingPathComponent("run1", isDirectory: true))
        let duration = Date().timeIntervalSince(started)

        var record = CaseRecord(id: manifest.id, status: .passed, manifest: summary,
                                frameCount: item.frames.count, durationSeconds: duration)

        switch first {
        case .failure(let error, let detail):
            record.outcome = "failure"
            record.error = error
            record.errorDetail = detail
            record.metrics = MetricSet.make(quality: nil, outcome: "failure", error: error,
                                            framesSupplied: item.frames.count,
                                            durationSeconds: duration)

        case .success(let results):
            let primary = results.max { lhs, rhs in
                lhs.pixelWidth * lhs.pixelHeight < rhs.pixelWidth * rhs.pixelHeight
            }
            guard let primary else {
                record.outcome = "failure"
                record.error = "invalidInput"
                record.errorDetail = "the engine returned no panoramas without throwing"
                record.metrics = MetricSet.make(quality: nil, outcome: "failure", error: "invalidInput",
                                                framesSupplied: item.frames.count,
                                                durationSeconds: duration)
                break
            }
            record.outcome = "success"
            record.quality = primary.quality
            record.metrics = MetricSet.make(quality: primary.quality,
                                            outcome: "success",
                                            framesSupplied: item.frames.count,
                                            panoramaCount: results.count,
                                            pixelWidth: primary.pixelWidth,
                                            pixelHeight: primary.pixelHeight,
                                            measuredFramesUsed: primary.sourceImageIndices.count,
                                            measuredProjectionActual: primary.projection,
                                            requestedProjection: manifest.projection,
                                            durationSeconds: duration)
            if primary.quality == nil {
                // Loud, because "no score" must never read as "good score".
                record.failures.append(
                    "the engine returned no StitchQuality for this panorama — the scored metrics "
                    + "(residuals, overlap agreement, ghost energy, seam step, coverage, grade) are "
                    + "UNKNOWN, not good, so any expectation naming one fails until "
                    + "PanoResult.quality is populated. framesUsed / projectionActual are still "
                    + "measured, from PanoResult itself.")
            }

            if keepOutputs {
                let dest = workRoot.deletingLastPathComponent()
                    .appendingPathComponent("results", isDirectory: true)
                try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
                let out = dest.appendingPathComponent("\(manifest.id).\(primary.outputURL.pathExtension)")
                try? fm.removeItem(at: out)
                if (try? fm.copyItem(at: primary.outputURL, to: out)) != nil {
                    record.outputPath = out.path
                }
            }
        }

        // Determinism: a second identical run must produce identical scores and
        // identical pixels. The engine seeds its RNGs deliberately; nothing else
        // in the project asserts that it still does.
        if wantsDeterminism, case .success(let resultsA) = first,
           let primaryA = resultsA.max(by: { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight }) {
            let second = await stitch(item, into: caseWork.appendingPathComponent("run2", isDirectory: true))
            if case .success(let resultsB) = second,
               let primaryB = resultsB.max(by: { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight }) {
                let qa = encodeQuality(primaryA.quality)
                let qb = encodeQuality(primaryB.quality)
                let pa = ImageUtil.pixelDigest(primaryA.outputURL)
                let pb = ImageUtil.pixelDigest(primaryB.outputURL)
                let ba = ImageUtil.byteDigest(primaryA.outputURL)
                let bb = ImageUtil.byteDigest(primaryB.outputURL)
                record.determinism = DeterminismReport(
                    runs: 2,
                    qualityIdentical: qa == qb,
                    pixelsIdentical: pa == pb && !pa.hasSuffix("undecodable"),
                    bytesIdentical: ba == bb,
                    pixelDigestA: pa, pixelDigestB: pb,
                    byteDigestA: ba, byteDigestB: bb,
                    detail: primaryA.quality == nil
                        ? "quality was nil on both runs — score identity is vacuous here"
                        : nil)
            } else {
                record.determinism = DeterminismReport(
                    runs: 2, qualityIdentical: false, pixelsIdentical: false, bytesIdentical: false,
                    pixelDigestA: "", pixelDigestB: "", byteDigestA: "", byteDigestB: "",
                    detail: "the second run did not produce a panorama — the engine is not deterministic")
            }
        }

        // Preview from whichever run produced a file.
        var preview: String? = nil
        if wantsPreviews, case .success(let results) = first,
           let primary = results.max(by: { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight }) {
            preview = ImageUtil.previewDataURI(for: primary.outputURL, maxPixel: previewPixels)
        }

        // Expectations last, over the finished metric set.
        record.expectations = manifest.expect.expectations.map { $0.evaluate(record.metrics) }
        for e in record.expectations where !e.passed {
            record.failures.append("expect \(e.rawKey) \(e.expression): \(e.detail ?? "failed")")
        }
        if let det = record.determinism, !det.passed {
            record.failures.append("determinism: \(det.detail ?? "two identical runs disagreed")"
                                   + (det.qualityIdentical ? "" : " (scores differ)")
                                   + (det.pixelsIdentical ? "" : " (pixels differ)"))
        }
        record.status = record.failures.isEmpty ? .passed : .failed

        if !keepOutputs { try? fm.removeItem(at: caseWork) }
        return Product(record: record, preview: preview)
    }

    // MARK: - Engine

    private enum StitchOutcome: Sendable {
        case success([PanoResult])
        case failure(error: String, detail: String)
    }

    private func stitch(_ item: CorpusCase, into outputDirectory: URL) async -> StitchOutcome {
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let request = StitchRequest(images: item.frames.map { PanoSourceImage(url: $0) },
                                    options: item.manifest.stitchOptions,
                                    outputDirectory: outputDirectory)
        // A fresh engine per case: `PanoEngine` is an actor that serialises jobs,
        // so sharing one would silently defeat --jobs.
        let engine = PanoEngine()

        do {
            if let limit = item.manifest.timeoutSeconds {
                return try await withThrowingTaskGroup(of: [PanoResult].self) { group in
                    group.addTask { try await engine.stitch(request) }
                    group.addTask {
                        try await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                        throw TimeoutError(seconds: limit)
                    }
                    let first = try await group.next()!
                    group.cancelAll()
                    return .success(first)
                }
            }
            return .success(try await engine.stitch(request))
        } catch let e as TimeoutError {
            return .failure(error: "timeout", detail: e.description)
        } catch let e as PanoError {
            return .failure(error: Self.name(of: e), detail: e.description)
        } catch {
            return .failure(error: "unknown", detail: String(describing: error))
        }
    }

    struct TimeoutError: Error, CustomStringConvertible, Sendable {
        var seconds: Double
        var description: String { "exceeded the manifest timeout of \(seconds)s" }
    }

    /// `PanoError` → the case name a manifest can assert on.
    static func name(of error: PanoError) -> String {
        switch error {
        case .engineOffline: return "engineOffline"
        case .needMoreImages: return "needMoreImages"
        case .homographyFailed: return "homographyFailed"
        case .cameraParamsFailed: return "cameraParamsFailed"
        case .invalidInput: return "invalidInput"
        case .metal: return "metal"
        case .io: return "io"
        }
    }

    private func encodeQuality(_ q: StitchQuality?) -> String {
        guard let q else { return "nil" }
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return (try? e.encode(q)).map { String(decoding: $0, as: UTF8.self) } ?? "unencodable"
    }
}
