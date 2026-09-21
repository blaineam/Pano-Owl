import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import simd
@testable import PanoCore
@testable import PanoStitch
import PanoQuality
import PanoTypes

/// The gate that stops a broken stitch shipping silently.
///
/// `PanoResult.quality` is what the app reads before offering a Save button, so
/// these tests assert three separable things:
///   1. a clean stitch scores well and carries no severe warning;
///   2. a stitch that dropped a frame / fell back says so, and grades down;
///   3. the alignment residual reaching the user is measured at correspondences
///      the mesh warp never saw — an honest number, not the one the mesh was
///      optimised against.
///
/// FIXTURE RULE (this repo has been bitten repeatedly): synthetic texture must
/// contain NO regular grid. Every crossing of a grid yields an identical ORB
/// descriptor, those alias-match NON-overlapping frames, and with the CVBridge
/// RNGs seeded an unlucky outcome fails deterministically on every run instead of
/// flaking once. Gradients plus dense, uniquely-coloured blobs only.
struct StitchQualityTests {

    // MARK: - 1. A clean stitch scores well

    @Test("A clean spherical stitch grades well and warns about nothing severe")
    func cleanStitchScoresWell() async throws {
        guard Stitcher.isOnline else { return }
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let urls = try Self.yawViews(into: dir, yaws: [-40, -20, 0, 20, 40], tag: "clean")

        let r = try await Self.stitch(urls, dir: dir, label: "out",
                                      options: StitchOptions(projection: .spherical, geometry: .rotational,
                                                             bitDepth: .eight))
        let q = try #require(r.quality, "a multi-frame stitch must be scored")

        #expect(q.framesUsed == 5 && q.framesSupplied == 5, "frames \(q.framesUsed)/\(q.framesSupplied)")
        #expect(q.projectionRequested == .spherical && q.projectionActual == .spherical)
        #expect(q.grade == .excellent || q.grade == .good,
                "clean synthetic stitch graded \(q.grade) — warnings: \(q.warnings)")
        #expect(!q.warnings.contains { $0.severity >= 2 },
                "clean stitch raised a severe warning: \(q.warnings)")
        // These views are rendered from one source with the exact pinhole model the
        // engine solves for, so agreement should be near-perfect and coverage full.
        #expect(q.overlapAgreementP10 > 0.85, "p10 NCC \(q.overlapAgreementP10)")
        #expect(q.overlapAgreementMedian > 0.9, "median NCC \(q.overlapAgreementMedian)")
        #expect(q.coverage > 0.9, "coverage \(q.coverage)")
        #expect(q.residualSampleCount > 0, "no held-out residual was measured")
    }

    // MARK: - 2. A broken stitch says so

    @Test("A frame that cannot be placed produces a framesDropped warning and grades down")
    func droppedFrameIsWarnedAbout() async throws {
        guard Stitcher.isOnline else { return }
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        var urls = try Self.yawViews(into: dir, yaws: [-40, -20, 0, 20, 40], tag: "good")
        // A sixth frame from an entirely different scene: it overlaps nothing, so
        // registration must leave it out — and the result must admit that.
        let stranger = dir.appendingPathComponent("stranger.png")
        try Self.writePNG(Self.blobField(480, 360, seed: 0x5150_C0FF_EE00_1234), to: stranger)
        urls.append(stranger)

        let r = try await Self.stitch(urls, dir: dir, label: "out",
                                      options: StitchOptions(projection: .spherical, geometry: .rotational,
                                                             bitDepth: .eight))
        let q = try #require(r.quality)
        #expect(q.framesSupplied == 6)
        #expect(q.framesUsed < 6, "the unrelated frame was somehow placed (used \(q.framesUsed))")
        #expect(q.warnings.contains { if case .framesDropped = $0 { return true }; return false },
                "no framesDropped warning: \(q.warnings)")
        #expect(q.grade == .fair || q.grade == .poor, "graded \(q.grade) despite dropping a frame")
        #expect(q.grade.warrantsWarning)
    }

    // MARK: - Both compose paths are scored

    /// The flat-mosaic compose has no cameras and no seam masks, so it is scored
    /// from warp maps rebuilt from its own inverse homographies. It must still come
    /// back with real numbers — a nil or default-1.0 score here would be the "no
    /// news is good news" hole this work exists to close.
    @Test("The planar compose path is scored from its own geometry")
    func planarComposePathIsScored() async throws {
        guard Stitcher.isOnline else { return }
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let full = Self.blobField(900, 400, seed: 0x0BAD_1DEA_0BAD_1DEA)
        let l = Self.crop(full, CGRect(x: 0, y: 0, width: 560, height: 400))
        let rr = Self.crop(full, CGRect(x: 340, y: 0, width: 560, height: 400))
        let lURL = dir.appendingPathComponent("l.png"), rURL = dir.appendingPathComponent("r.png")
        try Self.writePNG(l, to: lURL); try Self.writePNG(rr, to: rURL)

        let res = try await Self.stitch([lURL, rURL], dir: dir, label: "out",
                                        options: StitchOptions(projection: .planar, geometry: .rotational,
                                                               bitDepth: .eight))
        let q = try #require(res.quality, "the planar compose returned an unscored result")
        #expect(res.projection == .planar && q.projectionActual == .planar)
        #expect(q.framesUsed == 2 && q.framesSupplied == 2)
        #expect(q.overlapAgreementP10 > 0.85,
                "planar overlap agreement \(q.overlapAgreementP10) — are the rebuilt maps right?")
        #expect(q.coverage > 0.9, "coverage \(q.coverage)")
        #expect(q.grade == .excellent || q.grade == .good, "graded \(q.grade): \(q.warnings)")
        // Documented limitation, asserted so it cannot drift into a fitted residual
        // being passed off as an honest one: the planar path's only correspondences
        // are the ones its homographies were fitted to and cannot be refitted without,
        // so it reports no residual at all rather than a flattering one.
        #expect(q.residualSampleCount == 0,
                "the planar path reported a residual it has no unbiased way to measure")
    }

    // MARK: - 3. One placed frame is not a panorama

    @Test("Two unrelated frames throw needMoreImages instead of returning a one-frame success")
    func twoUnrelatedFramesRefuse() async throws {
        guard Stitcher.isOnline else { return }
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.png"), b = dir.appendingPathComponent("b.png")
        try Self.writePNG(Self.blobField(640, 480, seed: 0x1111_2222_3333_4444), to: a)
        try Self.writePNG(Self.blobField(640, 480, seed: 0xAAAA_BBBB_CCCC_DDDD), to: b)

        var caught: PanoError?
        do {
            _ = try await Self.stitch([a, b], dir: dir, label: "out",
                                      options: StitchOptions(projection: .spherical, geometry: .rotational,
                                                             bitDepth: .eight,
                                                             detectMultiplePanoramas: false))
        } catch let e as PanoError {
            caught = e
        }
        let err = try #require(caught, "two unrelated frames returned a result instead of throwing")
        if case .needMoreImages = err {} else { Issue.record("expected needMoreImages, got \(err)") }
    }

    @Test("A single supplied image is still a legitimate pass-through")
    func singleImagePassThroughSurvives() async throws {
        guard Stitcher.isOnline else { return }
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let only = dir.appendingPathComponent("only.png")
        try Self.writePNG(Self.blobField(640, 480, seed: 0x7777_8888_9999_AAAA), to: only)

        let r = try await Self.stitch([only], dir: dir, label: "out",
                                      options: StitchOptions(projection: .planar, geometry: .planar,
                                                             bitDepth: .eight))
        #expect(FileManager.default.fileExists(atPath: r.outputURL.path))
        // No alignment exists to measure — "unknown" is the honest score, and the
        // doc contract says callers must treat nil as unknown rather than good.
        #expect(r.quality == nil, "a single-frame pass-through must not claim a quality score")
    }

    // MARK: - 4. The hold-out is genuinely held out

    /// The load-bearing property: correspondences marked held-out contribute NO
    /// constraint to the mesh fit. Proven by construction — one frame is given a
    /// region whose ONLY evidence is held-out points. If the hold-out leaked into
    /// the fit, the mesh would move there; it must stay put.
    @Test("Held-out correspondences contribute nothing to the mesh fit")
    func heldOutPointsAreExcludedFromTheFit() {
        let fd: Float = 4
        // 24 constraints in the left half (kept) and 16 in an isolated right-hand
        // region that we will hold out wholesale.
        var matches: [(i: Int, j: Int, si: SIMD2<Float>, sj: SIMD2<Float>)] = []
        var projected: [SIMD2<Float>] = []
        func add(_ p: SIMD2<Float>, residualX: Float) {
            matches.append((i: 0, j: 1, si: p, sj: p))
            projected.append(p)
            projected.append(p + SIMD2(fd, 0))
            projected.append(p + SIMD2(0, fd))
            projected.append(p + SIMD2(residualX, 0))
        }
        for k in 0..<24 { add(SIMD2(120, Float(60 + k * 35)), residualX: 8) }
        let isolatedStart = matches.count
        for k in 0..<16 { add(SIMD2(1800, Float(60 + k * 50)), residualX: 40) }

        // Hold out exactly the isolated cluster.
        var held = [Bool](repeating: false, count: matches.count)
        for k in isolatedStart..<matches.count { held[k] = true }
        var fitMatches = matches, fitProjected = projected
        fitMatches.removeAll(); fitProjected.removeAll()
        for (k, m) in matches.enumerated() where !held[k] {
            fitMatches.append(m); fitProjected.append(contentsOf: projected[(k * 4)..<(k * 4 + 4)])
        }

        let sizes = [(w: 2000, h: 1000), (w: 2000, h: 1000)]
        let withAll = MeshWarp.buildMeshes(frameCount: 2, sizes: sizes, matches: matches,
                                           fScale: 1, projected: projected, fdStep: fd)
        let withHeldOut = MeshWarp.buildMeshes(frameCount: 2, sizes: sizes, matches: fitMatches,
                                               fScale: 1, projected: fitProjected, fdStep: fd)
        // A missing mesh is a failure, not a skip — the same outcome `try? #require`
        // gave (it records the issue, then the guard returned), minus the warning.
        guard let all = withAll[0], let fit = withHeldOut[0] else {
            Issue.record("buildMeshes produced no mesh for frame 0")
            return
        }

        // At the isolated cluster the all-points fit absorbs ~half of the 40 px
        // residual; the held-out fit has no evidence there and must stay near rigid.
        let dAll = all.sample(1800, 400), dFit = fit.sample(1800, 400)
        #expect(dAll.x > 12, "sanity: the full fit should absorb the isolated residual, got \(dAll.x)")
        #expect(abs(dFit.x) < 0.35 * dAll.x,
                "held-out points still moved the mesh (\(dFit.x) vs \(dAll.x)) — they leaked into the fit")
        // …while the region that KEPT its evidence is fitted identically either way,
        // i.e. holding out did not degrade the parts of the mesh it left alone.
        let kAll = all.sample(120, 400), kFit = fit.sample(120, 400)
        #expect(abs(kAll.x - kFit.x) < 0.5, "kept region changed: \(kAll.x) vs \(kFit.x)")
    }

    /// With real, noisy misalignment the mesh partially fits the noise at the points
    /// it saw. So the held-out residual must be NO BETTER than the fitted one — if it
    /// came out systematically lower, the "held-out" points were not held out.
    @Test("Held-out residual is not better than the fitted residual on a noisy set")
    func heldOutResidualIsNotFlattered() {
        let fd: Float = 4
        var matches: [(i: Int, j: Int, si: SIMD2<Float>, sj: SIMD2<Float>)] = []
        var projected: [SIMD2<Float>] = []
        var rng = LCG(state: 0xC0FF_EE12_3456_789A)
        // A smooth misalignment field (what a mesh legitimately corrects) plus
        // per-point noise (what it must NOT be credited for correcting).
        for k in 0..<200 {
            let x = Float(60 + (k % 20) * 95), y = Float(60 + (k / 20) * 90)
            let p = SIMD2<Float>(x, y)
            let smooth = 6 * sin(Double(x) / 600) + 4 * cos(Double(y) / 400)
            let noise = (rng.next() - 0.5) * 9
            matches.append((i: 0, j: 1, si: p, sj: p))
            projected.append(p)
            projected.append(p + SIMD2(fd, 0))
            projected.append(p + SIMD2(0, fd))
            projected.append(p + SIMD2(Float(smooth + noise), 0))
        }
        let (held, fraction) = Stitcher.heldOutPartition(matches: matches, frameCount: 2, fraction: 0.2)
        #expect(fraction == 0.2, "a 200-point set can afford a 20% hold-out, got \(fraction)")
        #expect(held.filter { $0 }.count == 40, "held \(held.filter { $0 }.count)/200")

        var fitMatches: [(i: Int, j: Int, si: SIMD2<Float>, sj: SIMD2<Float>)] = []
        var fitProjected: [SIMD2<Float>] = []
        for (k, m) in matches.enumerated() where !held[k] {
            fitMatches.append(m); fitProjected.append(contentsOf: projected[(k * 4)..<(k * 4 + 4)])
        }
        let meshes = MeshWarp.buildMeshes(frameCount: 2, sizes: [(w: 2000, h: 1000), (w: 2000, h: 1000)],
                                          matches: fitMatches, fScale: 1,
                                          projected: fitProjected, fdStep: fd)
        var fitted: [Float] = [], out: [Float] = []
        for (k, m) in matches.enumerated() {
            let ci = projected[k * 4], cj = projected[k * 4 + 3]
            let r = cj - ci
            let di = meshes[m.i]?.sample(m.si.x, m.si.y) ?? .zero
            let dj = meshes[m.j]?.sample(m.sj.x, m.sj.y) ?? .zero
            let dd = dj - di                       // Jacobian is the identity here
            let corrected = simd_length(r + dd)
            if held[k] { out.append(corrected) } else { fitted.append(corrected) }
        }
        let fittedP50 = PanoQuality.residualStats(fitted).p50
        let heldP50 = PanoQuality.residualStats(out).p50
        #expect(!out.isEmpty && !fitted.isEmpty)
        #expect(heldP50 >= fittedP50 * 0.97,
                "held-out p50 \(heldP50) came out BELOW the fitted p50 \(fittedP50) — the hold-out is not holding anything out")
    }

    /// Holding points out must not cost the mesh: with 20% withheld from a well-
    /// populated set, the fit over the points it DID see is materially unchanged.
    @Test("A 20% hold-out does not materially degrade the fitted mesh")
    func heldOutDoesNotDegradeTheMesh() {
        let fd: Float = 4
        var matches: [(i: Int, j: Int, si: SIMD2<Float>, sj: SIMD2<Float>)] = []
        var projected: [SIMD2<Float>] = []
        for k in 0..<200 {
            let x = Float(60 + (k % 20) * 95), y = Float(60 + (k / 20) * 90)
            let p = SIMD2<Float>(x, y)
            let smooth = Float(7 * sin(Double(x) / 500) + 5 * cos(Double(y) / 350))
            matches.append((i: 0, j: 1, si: p, sj: p))
            projected.append(p); projected.append(p + SIMD2(fd, 0))
            projected.append(p + SIMD2(0, fd)); projected.append(p + SIMD2(smooth, 0))
        }
        let (held, _) = Stitcher.heldOutPartition(matches: matches, frameCount: 2, fraction: 0.2)
        var fitMatches: [(i: Int, j: Int, si: SIMD2<Float>, sj: SIMD2<Float>)] = []
        var fitProjected: [SIMD2<Float>] = []
        for (k, m) in matches.enumerated() where !held[k] {
            fitMatches.append(m); fitProjected.append(contentsOf: projected[(k * 4)..<(k * 4 + 4)])
        }
        let sizes = [(w: 2000, h: 1000), (w: 2000, h: 1000)]
        let full = MeshWarp.buildMeshes(frameCount: 2, sizes: sizes, matches: matches,
                                        fScale: 1, projected: projected, fdStep: fd)
        let partial = MeshWarp.buildMeshes(frameCount: 2, sizes: sizes, matches: fitMatches,
                                           fScale: 1, projected: fitProjected, fdStep: fd)
        #expect(partial.count == full.count, "holding out lost a frame's mesh entirely")

        func residualP90(_ meshes: [Int: MeshWarp.FrameMesh], over idx: [Int]) -> Double {
            var v: [Float] = []
            for k in idx {
                let m = matches[k]
                let r = projected[k * 4 + 3] - projected[k * 4]
                let di = meshes[m.i]?.sample(m.si.x, m.si.y) ?? .zero
                let dj = meshes[m.j]?.sample(m.sj.x, m.sj.y) ?? .zero
                v.append(simd_length(r + (dj - di)))
            }
            return PanoQuality.residualStats(v).p90
        }
        let keptIdx = (0..<matches.count).filter { !held[$0] }
        let a = residualP90(full, over: keptIdx)      // fitted on everything
        let b = residualP90(partial, over: keptIdx)   // fitted on 80%
        #expect(b <= max(a * 1.25, a + 0.5),
                "20% hold-out degraded the fitted mesh: p90 \(a) → \(b)")
    }

    /// A sparse set cannot spare 20% — the partition must notice and back off
    /// rather than silently deleting a frame's mesh (which would degrade the very
    /// output it is measuring).
    @Test("The hold-out fraction backs off on a set too sparse to spare points")
    func heldOutBacksOffWhenSparse() {
        func make(_ n: Int) -> [(i: Int, j: Int, si: SIMD2<Float>, sj: SIMD2<Float>)] {
            var out: [(i: Int, j: Int, si: SIMD2<Float>, sj: SIMD2<Float>)] = []
            for k in 0..<n {
                let p = SIMD2<Float>(100, Float(50 + k * 30))
                out.append((i: 0, j: 1, si: p, sj: p))
            }
            return out
        }
        // 8 constraints per frame is exactly the solver's minimum: withholding even one
        // point deletes both frames' meshes, so the hold-out must be abandoned entirely.
        let (sparseMask, sparseFraction) = Stitcher.heldOutPartition(matches: make(8), frameCount: 2, fraction: 0.2)
        #expect(sparseFraction == 0 && !sparseMask.contains(true),
                "an 8-point set kept a hold-out (fraction \(sparseFraction)) and would lose its mesh")
        // 9 points CAN spare one — the fraction backs off from 0.2 to 0.1 rather than
        // giving up, which is the behaviour that keeps thin sets measurable.
        let (nineMask, nineFraction) = Stitcher.heldOutPartition(matches: make(9), frameCount: 2, fraction: 0.2)
        #expect(nineFraction == 0.1 && nineMask.filter { $0 }.count == 1,
                "9-point set: fraction \(nineFraction), held \(nineMask.filter { $0 }.count)")
        // 40 points can spare 20% comfortably.
        let (fatMask, fatFraction) = Stitcher.heldOutPartition(matches: make(40), frameCount: 2, fraction: 0.2)
        #expect(fatFraction == 0.2 && fatMask.filter { $0 }.count == 8)
        // 12 points: 20% (2 points) would leave 10 ≥ 8, so it is affordable.
        let (midMask, midFraction) = Stitcher.heldOutPartition(matches: make(12), frameCount: 2, fraction: 0.2)
        #expect(midFraction == 0.2 && midMask.filter { $0 }.count == 2)
    }

    // MARK: - 5. Quality is populated everywhere a result is

    @Test("Every result of a multi-panorama split carries its own score")
    func multiPanoramaResultsAreEachScored() async throws {
        guard Stitcher.isOnline else { return }
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        // Two unrelated rotational captures, interleaved so grouping (not order) is
        // what separates them.
        let a = try Self.yawViews(into: dir, yaws: [-20, 0, 20], tag: "A", seed: 0x1111_2222_3333_4444)
        let b = try Self.yawViews(into: dir, yaws: [-20, 0, 20], tag: "B", seed: 0xAAAA_BBBB_CCCC_DDDD)
        let mixed = [a[0], b[0], a[1], b[1], a[2], b[2]]
        let req = StitchRequest(images: mixed.map { PanoSourceImage(url: $0) },
                                options: StitchOptions(projection: .spherical, geometry: .rotational, bitDepth: .eight,
                                                       detectMultiplePanoramas: true),
                                outputDirectory: dir.appendingPathComponent("multi"))
        let results = try await PanoEngine().stitch(req)
        #expect(results.count == 2, "expected 2 panoramas, got \(results.count)")
        for (n, r) in results.enumerated() {
            let q = try #require(r.quality, "panorama \(n) of a split came back unscored")
            #expect(q.framesSupplied == 3 && q.framesUsed == 3,
                    "pano \(n) frames \(q.framesUsed)/\(q.framesSupplied)")
            #expect(q.overlapAgreementP10 > 0.5, "pano \(n) p10 NCC \(q.overlapAgreementP10)")
        }
        // Distinct scenes must not produce one shared score object.
        if results.count == 2 {
            #expect(results[0].quality != results[1].quality || results[0].quality?.warnings.isEmpty == true,
                    "both panoramas returned byte-identical quality — is one score being shared?")
        }
    }

    // MARK: - 6. Determinism

    @Test("The same input scored twice produces an identical StitchQuality")
    func scoringIsDeterministic() async throws {
        guard Stitcher.isOnline else { return }
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let urls = try Self.yawViews(into: dir, yaws: [-30, 0, 30], tag: "det")
        let opts = StitchOptions(projection: .spherical, geometry: .rotational, bitDepth: .eight)
        let a = try await Self.stitch(urls, dir: dir, label: "runA", options: opts)
        let b = try await Self.stitch(urls, dir: dir, label: "runB", options: opts)
        let qa = try #require(a.quality), qb = try #require(b.quality)
        #expect(qa == qb, "quality differed between identical runs:\n\(qa)\n\(qb)")
    }

    // MARK: - 7. The quality luma buffer

    /// The scoring buffer must be byte-for-byte the buffer the rest of the engine
    /// works in.
    ///
    /// `Stitcher.lumaImage` used to draw with a plain `ctx.draw`, while
    /// `CVBackend.topLeftRGBA` (the buffer registration measures its correspondences
    /// in, and therefore the buffer the warp maps' source coordinates address) and
    /// `ImageIngest.loadFullCPU` → `decodeRGBA8` (the compositor's documented single
    /// source of truth for source pixels) both flip the context first. Every quality
    /// sample therefore read the vertically mirrored row.
    ///
    /// This asserts AGREEMENT WITH THE OTHER TWO DECODERS rather than a hardcoded
    /// score, so it keeps holding if the fixture, the luma weights or the decode path
    /// change — and it re-runs the comparison against the mirrored buffer so it cannot
    /// pass by having gone blind to row order. The fixture is deliberately
    /// asymmetric top-to-bottom (a diagonal gradient plus scattered unique blobs, no
    /// regular grid) so a flip is unmistakable.
    @Test("lumaImage agrees with the decoders the maps and the compositor use")
    func lumaImageMatchesTheEnginesDecoders() throws {
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("luma-orientation.png")
        try Self.writePNG(Self.blobField(320, 240, seed: 0x9E37_79B9_7F4A_7C15), to: url)
        let src = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let cg = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))

        /// Rec.601 luma of an interleaved RGBA8 buffer — the same combination
        /// `lumaImage` applies, so any difference is a difference in the PIXELS.
        func luma(_ rgba: UnsafePointer<UInt8>, _ n: Int) -> [Float] {
            (0..<n).map { k in
                0.299 * Float(rgba[k * 4]) + 0.587 * Float(rgba[k * 4 + 1]) + 0.114 * Float(rgba[k * 4 + 2])
            }
        }
        func maxDelta(_ a: [Float], _ b: [Float]) -> Float {
            guard a.count == b.count, !a.isEmpty else { return .infinity }
            return (0..<a.count).reduce(Float(0)) { Swift.max($0, abs(a[$1] - b[$1])) }
        }

        let mine = Stitcher.lumaImage(cg)
        #expect(mine.width == cg.width && mine.height == cg.height)

        // 1. Registration's buffer.
        let reg = try CVBackend.topLeftRGBA(from: cg)
        defer { free(reg.ptr) }
        let regLuma = luma(reg.ptr.assumingMemoryBound(to: UInt8.self), reg.w * reg.h)

        // 2. The compositor's buffer, through the loader the compose actually calls.
        let cpu = try ImageIngest(device: nil).loadFullCPU(url: url)
        let ingestLuma = cpu.pixels.withUnsafeBufferPointer { luma($0.baseAddress!, cpu.width * cpu.height) }

        // Rows reversed — what the defect produced, and the control that proves this
        // comparison can still tell the two orders apart.
        var mirrored = [Float](repeating: 0, count: mine.width * mine.height)
        for y in 0..<mine.height {
            let s = (mine.height - 1 - y) * mine.width, d = y * mine.width
            for x in 0..<mine.width { mirrored[d + x] = mine.luma[s + x] }
        }

        print(String(format: "LUMA ORIENTATION: vs topLeftRGBA=%.4f vs loadFullCPU=%.4f mirrored=%.1f",
                     maxDelta(mine.luma, regLuma), maxDelta(mine.luma, ingestLuma),
                     maxDelta(mirrored, regLuma)))

        #expect(maxDelta(mine.luma, regLuma) < 0.01,
                "lumaImage disagrees with CVBackend.topLeftRGBA — the quality buffer no longer matches the buffer the warp maps address")
        #expect(maxDelta(mine.luma, ingestLuma) < 0.01,
                "lumaImage disagrees with ImageIngest.loadFullCPU — the quality buffer no longer matches the pixels the compositor samples")
        #expect(maxDelta(mirrored, regLuma) > 10,
                "the fixture is vertically symmetric, so this guard cannot see a flip")
    }

    /// The exposure-compensated buffer is what the compose writes, so it is what the
    /// metrics have to read. Asserted structurally: a gain map that brightens one
    /// frame and darkens another must move their luma in opposite directions, and an
    /// all-ones map must be a no-op.
    @Test("lumaImage applies the pipeline's exposure gains the way the compose does")
    func lumaImageAppliesExposureCompensation() throws {
        let cg = Self.blobField(200, 160, seed: 0xC0FF_EE01_2345_6789)
        let grid = 16
        let ones = [Float](repeating: 1, count: grid * grid * 3)
        let raw = Stitcher.lumaImage(cg)
        func mean(_ f: PanoQuality.FrameImage) -> Double {
            f.luma.reduce(0.0) { $0 + Double($1) } / Double(f.luma.count)
        }

        // An identity map must not perturb anything — the routing has to fall back to
        // the raw buffer rather than round-tripping the transfer function for nothing.
        let identity = Stitcher.lumaImage(cg, gainMap: ones, gainGrid: grid)
        #expect(zip(raw.luma, identity.luma).allSatisfy { abs($0 - $1) < 1e-4 },
                "an all-ones gain map changed the luma")

        let up = Stitcher.lumaImage(cg, gainMap: ones.map { $0 * 1.35 }, gainGrid: grid)
        let down = Stitcher.lumaImage(cg, gainMap: ones.map { $0 * 0.7 }, gainGrid: grid)
        #expect(mean(up) > mean(raw) + 5, "a 1.35× gain map did not brighten the buffer: \(mean(up)) vs \(mean(raw))")
        #expect(mean(down) < mean(raw) - 5, "a 0.7× gain map did not darken the buffer: \(mean(down)) vs \(mean(raw))")

        // The scalar gain is the fallback when no map was estimated; it must move the
        // buffer the same way.
        let scalarUp = Stitcher.lumaImage(cg, gain: SIMD3<Float>(1.35, 1.35, 1.35))
        #expect(abs(mean(scalarUp) - mean(up)) < 1.0,
                "the scalar-gain path disagrees with the equivalent flat gain map: \(mean(scalarUp)) vs \(mean(up))")

        // A SPATIALLY varying map has to vary spatially: brighten the left half only.
        var half = ones
        for c in 0..<(grid * grid) where c % grid < grid / 2 {
            half[c * 3] *= 1.6; half[c * 3 + 1] *= 1.6; half[c * 3 + 2] *= 1.6
        }
        let split = Stitcher.lumaImage(cg, gainMap: half, gainGrid: grid)
        // Sampled at the far edges, clear of the bilinear blend across the grid's
        // midline — the compose interpolates the map too, so a soft transition in the
        // middle is correct, not leakage.
        func edgeMean(_ f: PanoQuality.FrameImage, left: Bool) -> Double {
            var sum = 0.0, n = 0
            for y in 0..<f.height {
                for x in 0..<f.width where (x < f.width / 8) == left && (left || x > f.width * 7 / 8) {
                    sum += Double(f.luma[y * f.width + x]); n += 1
                }
            }
            return n > 0 ? sum / Double(n) : 0
        }
        #expect(edgeMean(split, left: true) - edgeMean(raw, left: true) > 5,
                "the left-half gain map did not brighten the left edge")
        #expect(abs(edgeMean(split, left: false) - edgeMean(raw, left: false)) < 2,
                "a left-half gain map reached the far right edge")
    }

    // MARK: - 8. Measurement harness (opt-in)

    /// Not a gate — a reproducible bench for the numbers quoted in the engine
    /// notes: scoring overhead, and registration resolution vs. residual/time.
    /// Runs only under `PANO_QUALITY_BENCH=1` because it stitches the same set
    /// many times over.
    @Test("Bench: scoring overhead and registration resolution (PANO_QUALITY_BENCH=1)")
    func bench() async throws {
        guard ProcessInfo.processInfo.environment["PANO_QUALITY_BENCH"] == "1", Stitcher.isOnline else { return }
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let frames = ProcessInfo.processInfo.environment["PANO_BENCH_FRAMES"].flatMap { Int($0) } ?? 7
        let step = 120.0 / Double(max(1, frames - 1))
        let yaws = (0..<frames).map { -60 + Double($0) * step }
        let urls = try Self.yawViews(into: dir, yaws: yaws,
                                     tag: "bench", viewW: 1400, viewH: 1050, eqW: 9000, eqH: 4500)
        let opts = StitchOptions(projection: .spherical, geometry: .rotational, bitDepth: .eight)

        let sweep = ProcessInfo.processInfo.environment["PANO_BENCH_REG"]
            .flatMap { $0.split(separator: ",").compactMap { Int($0) } } ?? [400, 600, 800, 1000, 1200, 1400]
        for regLong in sweep {
            var s = Stitcher()
            s.registrationMaxLongSide = regLong
            let before = Stitcher.footprintBytes()
            let peakBox = PeakBox(value: before)
            let watch = Task.detached {
                while !Task.isCancelled {
                    peakBox.observe(Stitcher.footprintBytes())
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
            }
            let t0 = Date()
            let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) }, options: opts,
                                    outputDirectory: dir.appendingPathComponent("reg\(regLong)"))
            let r = try await s.run(req, progress: nil).first
            let dt = Date().timeIntervalSince(t0)
            watch.cancel()
            let q: StitchQuality = r?.quality ?? StitchQuality()
            let head: String = "BENCH reg=\(regLong) time=\(String(format: "%.2f", dt))s"
            let mem: String = " peakDeltaMB=\((peakBox.peak - before) / 1_048_576)"
            let canvas: String = " canvas=\(r?.pixelWidth ?? 0)x\(r?.pixelHeight ?? 0)"
            let res: String = " heldOut[p50=\(String(format: "%.2f", q.residualP50))"
                + " p90=\(String(format: "%.2f", q.residualP90)) n=\(q.residualSampleCount)]"
            let photo: String = " p10NCC=\(String(format: "%.4f", q.overlapAgreementP10))"
                + " ghost=\(String(format: "%.4f", q.ghostEnergy))"
                + " seamP95=\(String(format: "%.3f", q.seamStepP95)) grade=\(q.grade.rawValue)"
            print(head + mem + canvas + res + photo)
        }
    }

    /// The whole-pipeline memory bar, run against the REAL kitchen frames — the same
    /// input `PanoOwlTests/MemoryBudgetTests` uses, but reachable from the package.
    ///
    /// Opt-in (`PANO_MEMTEST=1`) because it is a full 14-frame stitch, twice. The
    /// number to watch is `MEMTEST-QUALITY transient`: the footprint the reference-free
    /// scoring pass adds on top of the pipeline's own working set, from `Stitcher`'s
    /// own instrumentation rather than inferred.
    ///
    /// Both registration paths are run because they place the set differently and the
    /// grade follows: "withdirs" mirrors the AR capture (and
    /// `PanoOwlTests/MemoryBudgetTests`), "nodirs" mirrors a Photos-library import.
    @Test("Bench: real kitchen stitch peak footprint (PANO_MEMTEST=1)")
    func kitchenMemory() async throws {
        guard ProcessInfo.processInfo.environment["PANO_MEMTEST"] == "1", Stitcher.isOnline else { return }
        guard let urls = QualityCalibrationTests.requireRealFrames("MEMTEST") else { return }
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let cols = 5
        let dirs: [SIMD3<Float>] = (0..<urls.count).map { i in
            let r = i / cols, c = i % cols
            let yaw = Double(c) * 30 * .pi / 180, pitch = Double(1 - r) * 35 * .pi / 180
            return SIMD3(Float(cos(pitch) * cos(yaw)), Float(sin(pitch)), Float(cos(pitch) * sin(yaw)))
        }
        var opts = StitchOptions(projection: .spherical, geometry: .rotational, bitDepth: .eight)
        opts.deghost = true
        setenv("PANO_AVAIL_MB", "2500", 1)
        defer { unsetenv("PANO_AVAIL_MB") }

        for (tag, useDirs) in [("withdirs", true), ("nodirs", false)] {
            let before = Stitcher.footprintBytes()
            let peakBox = PeakBox(value: before)
            let watch = Task.detached {
                while !Task.isCancelled {
                    peakBox.observe(Stitcher.footprintBytes())
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
            }
            let t0 = Date()
            let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) }, options: opts,
                                    outputDirectory: dir.appendingPathComponent(tag),
                                    sourceDirections: useDirs ? dirs : nil)
            let r = try await PanoEngine().stitch(req).first
            watch.cancel()
            let secs = Date().timeIntervalSince(t0)
            let q = r?.quality ?? StitchQuality()
            let cost = Stitcher.lastQualityCost
            print("""
            MEMTEST-QUALITY[\(tag)]: frames=\(cost.frameCount) \
            lumaPerFrame=\(cost.bytesPerFrameLuma / 1_048_576)MB \
            materialisedWouldBe=\(cost.frameCount * cost.bytesPerFrameLuma / 1_048_576)MB \
            transient=+\(cost.transientBytes / 1_048_576)MB \
            retainedAfter=+\(cost.retainedBytes / 1_048_576)MB
            """)
            // The scoring pass must not cost the whole luma set, and must not leave it
            // behind for the compose to stack on top of.
            #expect(cost.transientBytes < cost.frameCount * cost.bytesPerFrameLuma / 2,
                    "quality scoring still holds most of the luma set: +\(cost.transientBytes / 1_048_576)MB")
            print("""
            MEMTEST-KITCHEN[\(tag)]: \(r?.pixelWidth ?? 0)x\(r?.pixelHeight ?? 0) in \
            \(String(format: "%.1f", secs))s peakDeltaMB=\((peakBox.peak - before) / 1_048_576) \
            baseMB=\(before / 1_048_576) \
            grade=\(q.grade.rawValue) aggP10=\(String(format: "%.4f", q.overlapAgreementP10)) \
            aggMed=\(String(format: "%.4f", q.overlapAgreementMedian)) \
            ghost=\(String(format: "%.4f", q.ghostEnergy)) \
            seamP95=\(String(format: "%.3f", q.seamStepP95)) \
            resP50=\(String(format: "%.2f", q.residualP50)) resP90=\(String(format: "%.2f", q.residualP90)) \
            resMax=\(String(format: "%.2f", q.residualMax)) n=\(q.residualSampleCount) \
            coverage=\(String(format: "%.4f", q.coverage)) frames=\(q.framesUsed)/\(q.framesSupplied) \
            proj=\(q.projectionRequested)->\(q.projectionActual) warnings=\(q.warnings)
            """)
            #expect(r != nil)
        }
    }

    // MARK: - Helpers

    /// Peak-footprint sampler for `bench` (a detached poller needs a Sendable sink).
    final class PeakBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int
        init(value: Int) { self.value = value }
        func observe(_ v: Int) { lock.lock(); value = max(value, v); lock.unlock() }
        var peak: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    struct LCG {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
    }

    static func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("panoq-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func stitch(_ urls: [URL], dir: URL, label: String,
                       options: StitchOptions) async throws -> PanoResult {
        let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) }, options: options,
                                outputDirectory: dir.appendingPathComponent(label))
        let results = try await PanoEngine().stitch(req)
        return try #require(results.first)
    }

    /// Perspective views of one synthetic equirectangular scene, rotated about the
    /// nodal point — a geometrically perfect rotational capture.
    static func yawViews(into dir: URL, yaws: [Double], tag: String,
                         viewW: Int = 480, viewH: Int = 360,
                         eqW: Int = 4000, eqH: Int = 2000,
                         seed: UInt64 = 0xD1B5_4A32_D192_ED03) throws -> [URL] {
        let src = Self.equirectSource(eqW, eqH, seed: seed)
        let focal = Double(viewW) / (2 * tan(30.0 * .pi / 180))
        var urls: [URL] = []
        for (i, yaw) in yaws.enumerated() {
            let v = Self.renderView(src: src, eqW: eqW, eqH: eqH, yawDeg: yaw,
                                    viewW: viewW, viewH: viewH, focal: focal)
            let u = dir.appendingPathComponent("\(tag)-\(i).png")
            try Self.writePNG(v, to: u)
            urls.append(u)
        }
        return urls
    }

    /// Gradient + dense unique blobs. Deliberately NO regular grid — see the
    /// fixture rule at the top of this file.
    static func equirectSource(_ w: Int, _ h: Int, seed: UInt64 = 0xD1B5_4A32_D192_ED03) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: w * h * 4)
        var rng = LCG(state: seed)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                px[i] = UInt8(min(255, 30 + x * 200 / w))
                px[i + 1] = UInt8(min(255, 30 + y * 200 / h))
                px[i + 2] = 80
                px[i + 3] = 255
            }
        }
        // SOFT-edged blobs. A hard disc is a step edge, and a step edge resampled twice
        // through two different warps disagrees in the gradient domain by ~20% purely
        // from interpolation — which reads as ghosting even when the alignment is
        // sub-pixel. Real photographic content is band-limited by the lens and sensor;
        // a smooth falloff models that, and keeps the fixture measuring alignment
        // rather than resampling.
        let blobs = max(900, w * h / 1400)
        for _ in 0..<blobs {
            let cx = Int(rng.next() * Double(w)), cy = Int(rng.next() * Double(h))
            let rad = 6 + Int(rng.next() * 14)
            let rr = rng.next() * 255, gg = rng.next() * 255, bb = rng.next() * 255
            let inv = 1.0 / Double(rad * rad)
            for dy in -rad...rad {
                for dx in -rad...rad where dx * dx + dy * dy <= rad * rad {
                    let xx = cx + dx, yy = cy + dy
                    guard xx >= 0, xx < w, yy >= 0, yy < h else { continue }
                    let t = 1 - Double(dx * dx + dy * dy) * inv
                    let a = t * t                       // smooth 0 at the rim → 1 at the centre
                    let i = (yy * w + xx) * 4
                    px[i] = UInt8(min(255, max(0, Double(px[i]) * (1 - a) + rr * a)))
                    px[i + 1] = UInt8(min(255, max(0, Double(px[i + 1]) * (1 - a) + gg * a)))
                    px[i + 2] = UInt8(min(255, max(0, Double(px[i + 2]) * (1 - a) + bb * a)))
                }
            }
        }
        return px
    }

    static func renderView(src: [UInt8], eqW: Int, eqH: Int, yawDeg: Double,
                           viewW: Int, viewH: Int, focal: Double) -> CGImage {
        let cx = Double(viewW) / 2, cy = Double(viewH) / 2
        let t = yawDeg * .pi / 180, cosT = cos(t), sinT = sin(t)
        var out = [UInt8](repeating: 0, count: viewW * viewH * 4)
        for y in 0..<viewH {
            for x in 0..<viewW {
                var rx = (Double(x) - cx) / focal, ry = (Double(y) - cy) / focal, rz = 1.0
                let n = (rx * rx + ry * ry + rz * rz).squareRoot(); rx /= n; ry /= n; rz /= n
                let wx = cosT * rx + sinT * rz, wy = ry, wz = -sinT * rx + cosT * rz
                let lon = atan2(wx, wz), lat = asin(max(-1, min(1, wy)))
                var su = Int((lon + .pi) / (2 * .pi) * Double(eqW)); su = ((su % eqW) + eqW) % eqW
                let sv = max(0, min(eqH - 1, Int((.pi / 2 - lat) / .pi * Double(eqH))))
                let si = (sv * eqW + su) * 4, oi = (y * viewW + x) * 4
                out[oi] = src[si]; out[oi + 1] = src[si + 1]; out[oi + 2] = src[si + 2]; out[oi + 3] = 255
            }
        }
        let ctx = CGContext(data: &out, width: viewW, height: viewH, bitsPerComponent: 8,
                            bytesPerRow: viewW * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    /// A flat scene of densely scattered unique blobs over a gradient — feature-rich
    /// with no repeating structure.
    static func blobField(_ w: Int, _ h: Int, seed: UInt64) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [CGColor(red: 0.10, green: 0.16, blue: 0.28, alpha: 1),
                                       CGColor(red: 0.42, green: 0.31, blue: 0.18, alpha: 1)] as CFArray,
                              locations: [0, 1])!
        ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: w, y: h), options: [])
        var rng = LCG(state: seed)
        for _ in 0..<(max(300, w * h / 900)) {
            ctx.setFillColor(CGColor(red: rng.next(), green: rng.next(), blue: rng.next(), alpha: 1))
            let x = rng.next() * Double(w), y = rng.next() * Double(h), s = 8 + rng.next() * 26
            if rng.next() > 0.5 { ctx.fillEllipse(in: CGRect(x: x, y: y, width: s, height: s)) }
            else { ctx.fill(CGRect(x: x, y: y, width: s, height: s * 0.7)) }
        }
        return ctx.makeImage()!
    }

    static func crop(_ image: CGImage, _ rect: CGRect) -> CGImage { image.cropping(to: rect)! }

    static func writePNG(_ image: CGImage, to url: URL) throws {
        let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, image, nil)
        guard CGImageDestinationFinalize(dst) else { throw NSError(domain: "StitchQualityTests", code: 1) }
    }
}
