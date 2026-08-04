import Testing
import Foundation
import PanoQuality
import PanoTypes

/// Locks in `PanoQuality`'s reference-free metrics and the grading thresholds the
/// corpus baselines depend on.
///
/// The pivotal pair of assertions lives in `exposureOffsetIsAgreementNeutralButASeamStep`:
/// `overlapAgreement` (ZNCC) must ignore a pure brightness difference while
/// `seamStep` must report it at full magnitude. If those two ever move together
/// the two metrics have collapsed into one and the pipeline can no longer tell
/// "misregistered" from "unbalanced exposure".
///
/// Fixture note: synthetic content here is a gentle ramp plus densely scattered
/// Gaussian blobs at pseudo-random positions/sigmas — never a regular grid or a
/// repeating pattern, which alias into identical descriptors and have produced
/// spurious matches in this repo before.
struct QualityMetricsTests {

    // MARK: - Fixtures

    /// Deterministic LCG — tests must be reproducible, and `PanoQuality` itself is
    /// contractually RNG-free.
    private struct LCG {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        mutating func inRange(_ lo: Double, _ hi: Double) -> Double { lo + next() * (hi - lo) }
    }

    /// Ramp + dense unique blobs. No grid, no repeat.
    private func syntheticLuma(width: Int, height: Int,
                               seed: UInt64 = 0x5EED_1234,
                               blobs: Int = 70,
                               offset: Float = 0) -> PanoQuality.FrameImage {
        var luma = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                luma[y * width + x] = 90 + 0.02 * Float(x) + 0.015 * Float(y) + offset
            }
        }
        var rng = LCG(state: seed)
        for _ in 0..<blobs {
            let cx = rng.inRange(2, Double(width) - 3)
            let cy = rng.inRange(2, Double(height) - 3)
            let sigma = rng.inRange(1.6, 4.5)
            let amp = rng.inRange(-70, 70)
            let r = Int((sigma * 3).rounded(.up))
            let x0 = max(0, Int(cx) - r), x1 = min(width - 1, Int(cx) + r)
            let y0 = max(0, Int(cy) - r), y1 = min(height - 1, Int(cy) + r)
            guard x1 >= x0, y1 >= y0 else { continue }
            let inv = 1.0 / (2 * sigma * sigma)
            for y in y0...y1 {
                for x in x0...x1 {
                    let dx = Double(x) - cx, dy = Double(y) - cy
                    luma[y * width + x] += Float(amp * exp(-(dx * dx + dy * dy) * inv))
                }
            }
        }
        return PanoQuality.FrameImage(luma: luma, width: width, height: height)
    }

    /// A warp map over the whole canvas that samples its frame at
    /// `(canvasX + shiftX, canvasY + shiftY)`; cells falling outside the source are
    /// marked invalid, exactly as `buildWarpMaps` does.
    private func shiftedIdentityMap(canvasW: Int, canvasH: Int,
                                    srcW: Int, srcH: Int,
                                    shiftX: Float = 0, shiftY: Float = 0,
                                    cornerX: Int = 0, cornerY: Int = 0) -> PanoQuality.FrameMap {
        var xm = [Float](repeating: -1, count: canvasW * canvasH)
        var ym = [Float](repeating: -1, count: canvasW * canvasH)
        for j in 0..<canvasH {
            for i in 0..<canvasW {
                let sx = Float(cornerX + i) + shiftX
                let sy = Float(cornerY + j) + shiftY
                guard sx >= 0, sy >= 0, sx <= Float(srcW - 1), sy <= Float(srcH - 1) else { continue }
                xm[j * canvasW + i] = sx
                ym[j * canvasW + i] = sy
            }
        }
        return PanoQuality.FrameMap(xmap: xm, ymap: ym, mapW: canvasW, mapH: canvasH,
                                    cornerX: cornerX, cornerY: cornerY)
    }

    /// A box blur across the ownership mask, mirroring the compositor's own pre-blur
    /// (`finishSeams` runs `cv::blur` with a kernel of `max(5, max(w,h)/64)`).
    ///
    /// Load-bearing for anything that exercises the blend-region weighting: the
    /// transition band IS the blur. A hard 0/255 mask describes a compositor that
    /// mixes the two frames nowhere, and the dense metrics correctly abstain on it —
    /// which is the right answer for that mask and a useless fixture.
    private func blurredMask(_ m: PanoQuality.OwnershipMask, kernel: Int) -> PanoQuality.OwnershipMask {
        let k = Swift.max(1, kernel | 1), r = k / 2
        var out = [UInt8](repeating: 0, count: m.width * m.height)
        for y in 0..<m.height {
            for x in 0..<m.width {
                var sum = 0, n = 0
                for dy in -r...r {
                    let yy = y + dy
                    guard yy >= 0, yy < m.height else { continue }
                    for dx in -r...r {
                        let xx = x + dx
                        guard xx >= 0, xx < m.width else { continue }
                        sum += Int(m.bytes[yy * m.width + xx]); n += 1
                    }
                }
                out[y * m.width + x] = UInt8(n > 0 ? sum / n : 0)
            }
        }
        return PanoQuality.OwnershipMask(bytes: out, width: m.width, height: m.height, x: m.x, y: m.y)
    }

    /// Hard left/right ownership split at `boundary` (no blur band).
    private func splitMasks(width: Int, height: Int, boundary: Int)
    -> (left: PanoQuality.OwnershipMask, right: PanoQuality.OwnershipMask) {
        var a = [UInt8](repeating: 0, count: width * height)
        var b = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                if x < boundary { a[y * width + x] = 255 } else { b[y * width + x] = 255 }
            }
        }
        return (PanoQuality.OwnershipMask(bytes: a, width: width, height: height, x: 0, y: 0),
                PanoQuality.OwnershipMask(bytes: b, width: width, height: height, x: 0, y: 0))
    }

    // MARK: - overlapAgreement

    @Test("Identical content through identity maps agrees perfectly and ghosts not at all")
    func perfectAlignmentScoresOne() {
        let img = syntheticLuma(width: 200, height: 160)
        let map = shiftedIdentityMap(canvasW: 200, canvasH: 160, srcW: 200, srcH: 160)
        let r = PanoQuality.overlapAgreement(maps: [map, map], images: [img, img])

        #expect(r.pairCount == 1)
        #expect(r.agreementP10 > 0.999)
        #expect(r.agreementMedian > 0.999)
        #expect(r.ghostEnergy < 1e-6)
    }

    @Test("Agreement falls monotonically as one frame's map is shifted off alignment")
    func agreementFallsWithShift() {
        let img = syntheticLuma(width: 220, height: 180)
        let base = shiftedIdentityMap(canvasW: 220, canvasH: 180, srcW: 220, srcH: 180)
        let shifts: [Float] = [0, 1, 2, 4, 8]

        var scores: [Double] = []
        var ghosts: [Double] = []
        for s in shifts {
            let moved = shiftedIdentityMap(canvasW: 220, canvasH: 180, srcW: 220, srcH: 180, shiftX: s)
            let r = PanoQuality.overlapAgreement(maps: [base, moved], images: [img, img], stride: 1)
            #expect(r.pairCount == 1)
            scores.append(r.agreementMedian)
            ghosts.append(r.ghostEnergy)
        }

        for k in 1..<scores.count {
            #expect(scores[k] < scores[k - 1],
                    "agreement must drop from shift \(shifts[k - 1]) to \(shifts[k]): \(scores)")
        }
        #expect(scores[0] > 0.999)
        #expect(scores[scores.count - 1] < 0.6, "an 8 px shift must read as badly misaligned: \(scores)")

        // Ghost energy is the doubled-edge signature: zero when aligned, real once shifted.
        #expect(ghosts[0] < 1e-6)
        #expect(ghosts[ghosts.count - 1] > 0.05)
        for g in ghosts { #expect(g >= 0 && g <= 1) }
    }

    /// The pivotal test. `overlapAgreement` must stay blind to exposure while
    /// `seamStep` sees it at full magnitude — if those two ever move together the two
    /// metrics have collapsed into one.
    ///
    /// UNITS CHANGED 2026-08-03: `seamStep` is now `|Δluma| / (JND + local contrast)`,
    /// a dimensionless ratio, because the absolute-luma form had no usable zero point
    /// on real content (see `SeamReport.stepP95`). "Full magnitude" is therefore
    /// asserted as STRICT PROPORTIONALITY to the injected offset rather than as a
    /// literal luma count: the offset enters the numerator alone, so doubling it must
    /// double the reading. That is the same claim the old `== 20` assertion made, in
    /// the units the metric now reports.
    @Test("A pure brightness offset is invisible to ZNCC agreement but is a full seam step")
    func exposureOffsetIsAgreementNeutralButASeamStep() {
        let w = 200, h = 160
        let dark = syntheticLuma(width: w, height: h)
        let bright = syntheticLuma(width: w, height: h, offset: 20)   // same scene, +20 luma
        let map = shiftedIdentityMap(canvasW: w, canvasH: h, srcW: w, srcH: h)
        let masks = splitMasks(width: w, height: h, boundary: w / 2)

        // ZNCC is exposure-invariant by construction.
        let overlap = PanoQuality.overlapAgreement(maps: [map, map], images: [dark, bright])
        #expect(overlap.agreementP10 > 0.999, "ZNCC must ignore exposure: \(overlap.agreementP10)")
        #expect(overlap.ghostEnergy < 1e-6, "a constant offset has no gradient, so no ghost")

        // The seam metric is the one that must see it — and it must GRADE it.
        let seam = PanoQuality.seamStep(maps: [map, map], images: [dark, bright],
                                        masks: [masks.left, masks.right])
        #expect(seam.sampleCount > 0)
        #expect(seam.stepP95 >= 3.5,
                "a 20-luma step on near-smooth content must read as severe, got \(seam.stepP95)")
        var q = cleanQuality()
        q.seamStepP95 = seam.stepP95
        #expect(PanoQuality.grade(q).warnings == [.exposureStep(ratio: seam.stepP95)])

        // Proportional in the offset: the exposure difference is the whole numerator.
        func step(_ offset: Float) -> Double {
            PanoQuality.seamStep(maps: [map, map],
                                 images: [dark, syntheticLuma(width: w, height: h, offset: offset)],
                                 masks: [masks.left, masks.right]).stepMedian
        }
        let s10 = step(10), s20 = step(20), s40 = step(40)
        #expect(s10 > 0)
        #expect(abs(s20 / s10 - 2) < 0.02, "not proportional: \(s10) → \(s20)")
        #expect(abs(s40 / s10 - 4) < 0.02, "not proportional: \(s10) → \(s40)")
        // Zero offset is a true zero, so the two metrics cannot have swapped roles.
        #expect(step(0) < 1e-6)
    }

    @Test("Pairs with too little mutual coverage are skipped")
    func thinOverlapsAreSkipped() {
        let img = syntheticLuma(width: 120, height: 100)
        // Two canvases that share a 4 px wide column — far fewer than minSamples.
        let a = shiftedIdentityMap(canvasW: 60, canvasH: 100, srcW: 120, srcH: 100, cornerX: 0)
        let b = shiftedIdentityMap(canvasW: 60, canvasH: 100, srcW: 120, srcH: 100, cornerX: 56)
        let r = PanoQuality.overlapAgreement(maps: [a, b], images: [img, img],
                                             stride: 8, minSamples: 4096)
        #expect(r.pairCount == 0)
        #expect(r.agreementP10 == 1)   // neutral fallback, never NaN
        #expect(r.ghostEnergy == 0)
    }

    @Test("No usable maps yields the neutral report rather than NaN")
    func emptyInputIsNeutral() {
        let r = PanoQuality.overlapAgreement(maps: [nil, nil], images: [])
        #expect(r == PanoQuality.OverlapReport())
        let s = PanoQuality.seamStep(maps: [nil], images: [], masks: [nil])
        #expect(s == PanoQuality.SeamReport())
    }

    // MARK: - Streaming entry points

    /// The streaming forms exist so a caller does not have to hold every frame's luma
    /// at once (`4 × w × h` bytes each, linear in frame count, on top of a pipeline
    /// that is already near its device memory ceiling). They are only useful if they
    /// are a drop-in: the same pairs, the same gating, the same numbers.
    ///
    /// A five-frame chain is used rather than a pair so the walk actually has rows and
    /// columns — a two-frame case would pass with any provider that returns anything.
    @Test("Streaming and array scoring produce identical reports")
    func streamingMatchesTheArrayForms() {
        let w = 180, h = 140
        let images = (0..<5).map { syntheticLuma(width: w, height: h, seed: 0x51EA_0000 &+ UInt64($0)) }
        // Overlapping canvases in a chain: neighbours share most of their footprint,
        // distant frames share none — the mix the gating logic exists for.
        let maps: [PanoQuality.FrameMap?] = (0..<5).map {
            shiftedIdentityMap(canvasW: w, canvasH: h, srcW: w, srcH: h, cornerX: $0 * 40)
        }
        // Nearest-centre ownership, which is what a real seam finder converges to on a
        // uniform chain: contiguous bands with a genuine 255→0 transition between every
        // pair of neighbours, so `seamStep` has crossings to walk.
        let centres = (0..<5).map { Double($0 * 40 + w / 2) }
        let masks: [PanoQuality.OwnershipMask?] = (0..<5).map { i in
            var bytes = [UInt8](repeating: 0, count: w * h)
            for x in 0..<w {
                let canvasX = Double(i * 40 + x)
                var best = 0, bestD = Double.infinity
                for (k, c) in centres.enumerated() where abs(canvasX - c) < bestD {
                    bestD = abs(canvasX - c); best = k
                }
                guard best == i else { continue }
                for y in 0..<h { bytes[y * w + x] = 255 }
            }
            // Pre-blurred, exactly as the seam finder hands them over: the transition
            // band is what the dense metrics weight by, and a hard cut has none.
            return blurredMask(PanoQuality.OwnershipMask(bytes: bytes, width: w, height: h,
                                                         x: i * 40, y: 0), kernel: 11)
        }

        let arrayOverlap = PanoQuality.overlapAgreement(maps: maps, images: images,
                                                        masks: masks, maskToMapScale: 1)
        let arraySeam = PanoQuality.seamStep(maps: maps, images: images, masks: masks)

        var calls = 0
        // `score` takes the masks for `seamStep` regardless, so the dense half needs an
        // explicit opt-in to read them too — see `PanoQuality.score(blendWeighted:)`.
        let streamed = PanoQuality.score(maps: maps, masks: masks, imageCount: images.count,
                                         image: { i in calls += 1; return images[i] },
                                         blendWeighted: true)
        #expect(streamed.overlap == arrayOverlap)
        #expect(streamed.seam == arraySeam)
        #expect(arrayOverlap.pairCount > 0 && arraySeam.sampleCount > 0,
                "the fixture stopped exercising both metrics — the comparison is vacuous")

        // The point of the design: the provider is asked for a frame once per pair
        // ROW, never once per pair, so the rebuild cost is bounded at n + n(n−1)/2 and
        // the resident set is the two frames the current pair needs.
        #expect(calls <= images.count + images.count * (images.count - 1) / 2,
                "the pair walk is re-fetching frames it should be holding: \(calls) calls")
        #expect(calls > images.count, "nothing was streamed — the fixture is not exercising the path")

        // The single-metric streaming entry points agree too.
        #expect(PanoQuality.overlapAgreement(maps: maps, imageCount: images.count,
                                             image: { images[$0] },
                                             masks: masks, maskToMapScale: 1) == arrayOverlap)
        #expect(PanoQuality.seamStep(maps: maps, masks: masks, imageCount: images.count,
                                     image: { images[$0] }) == arraySeam)
    }

    // MARK: - Blend-region weighting

    /// Two frames covering one canvas, a seam down the middle, and a defect that sits
    /// ENTIRELY on one side of it. `defectOnOwnedSide` decides which side.
    ///
    /// The point the weighting rests on: where one frame owns the pixel outright the
    /// compositor never shows the other one, so a disagreement there cannot reach the
    /// output — and where the two meet, it can. The unweighted metric cannot tell the
    /// two cases apart; the weighted one must.
    private func seamSidedFixture(defectOnOwnedSide: Bool)
    -> (maps: [PanoQuality.FrameMap?], images: [PanoQuality.FrameImage],
        masks: [PanoQuality.OwnershipMask?]) {
        let w = 240, h = 160, boundary = 120
        let base = syntheticLuma(width: w, height: h, seed: 0xB1E4_D001)
        var spoiled = base
        // Corrupt one quarter of the canvas by resampling it from elsewhere in the
        // same frame — a local content disagreement of exactly the kind parallax
        // produces, with no regular structure to alias into spurious matches.
        // Owned: entirely inside frame 0's territory, far from the boundary.
        // At-seam: straddling the boundary, i.e. inside the blurred transition band.
        let x0 = defectOnOwnedSide ? 10 : 108, x1 = defectOnOwnedSide ? 100 : 134
        for y in 8..<(h - 8) {
            for x in x0..<x1 {
                spoiled.luma[y * w + x] = base.luma[(y + 5) * w + Swift.min(w - 1, x + 7)]
            }
        }
        let map = shiftedIdentityMap(canvasW: w, canvasH: h, srcW: w, srcH: h)
        let hard = splitMasks(width: w, height: h, boundary: boundary)
        // Frame 0 owns the left, frame 1 the right; the defect at x<120 is inside
        // frame 0's outright territory, the one at x>150 inside frame 1's.
        return ([map, map], [base, spoiled],
                [blurredMask(hard.left, kernel: 15), blurredMask(hard.right, kernel: 15)])
    }

    @Test("Disagreement one frame owns outright does not reach the blend-weighted metrics")
    func ownedDisagreementIsNotCounted() {
        let owned = seamSidedFixture(defectOnOwnedSide: true)
        let plain = PanoQuality.overlapAgreement(maps: owned.maps, images: owned.images)
        let weighted = PanoQuality.overlapAgreement(maps: owned.maps, images: owned.images,
                                                    masks: owned.masks, maskToMapScale: 1)
        #expect(plain.pairCount == 1 && weighted.pairCount == 1)
        #expect(weighted.blendWeighted && !plain.blendWeighted)
        print(String(format: "OWNED DEFECT: unweighted ncc=%.4f ghost=%.4f | blend-weighted ncc=%.4f ghost=%.4f",
                     plain.agreementMedian, plain.ghostEnergy,
                     weighted.agreementMedian, weighted.ghostEnergy))
        // The whole-overlap statistic counts a defect the compositor never shows.
        #expect(plain.ghostEnergy > 0.25, "the fixture's defect is too weak to prove anything")
        #expect(weighted.ghostEnergy < 0.05,
                "blend weighting did not discount a defect on the owned side of the seam")
        #expect(weighted.agreementMedian > plain.agreementMedian)
    }

    @Test("Disagreement inside the blend band is still counted at full strength")
    func bandDisagreementStillCounts() {
        let owned = seamSidedFixture(defectOnOwnedSide: true)
        let atSeam = seamSidedFixture(defectOnOwnedSide: false)
        let quiet = PanoQuality.overlapAgreement(maps: owned.maps, images: owned.images,
                                                 masks: owned.masks, maskToMapScale: 1)
        let loud = PanoQuality.overlapAgreement(maps: atSeam.maps, images: atSeam.images,
                                                masks: atSeam.masks, maskToMapScale: 1)
        print(String(format: "BAND DEFECT: owned-side ghost=%.4f ncc=%.4f | seam-side ghost=%.4f ncc=%.4f",
                     quiet.ghostEnergy, quiet.agreementMedian, loud.ghostEnergy, loud.agreementMedian))
        // This is the guard against the whole change going blind: the SAME defect,
        // moved onto the region where the compositor mixes the two frames, must read
        // far worse. If this ever fails, the weighting has stopped seeing real
        // misalignment and is only removing evidence.
        #expect(loud.ghostEnergy > quiet.ghostEnergy + 0.25,
                "a defect inside the blend band did not outweigh one on the owned side: \(loud.ghostEnergy) vs \(quiet.ghostEnergy)")
        #expect(loud.agreementMedian < quiet.agreementMedian)
    }

    /// The masks decide where, not how much: a pair with no transition band at all
    /// has nothing for the compositor to mix, and abstaining is the honest answer.
    /// It must abstain by dropping the PAIR, not by reporting a spurious score.
    @Test("An ownership mask with no transition band drops the pair rather than scoring it")
    func hardOwnershipMaskAbstains() {
        let w = 200, h = 150
        let img = syntheticLuma(width: w, height: h, seed: 0x9AC1_0007)
        let map = shiftedIdentityMap(canvasW: w, canvasH: h, srcW: w, srcH: h)
        let hard = splitMasks(width: w, height: h, boundary: 100)
        let r = PanoQuality.overlapAgreement(maps: [map, map], images: [img, img],
                                             masks: [hard.left, hard.right], maskToMapScale: 1)
        #expect(r.pairCount == 0, "a hard cut has no blend region, so there is nothing to score")
        // And the same masks blurred — the shape the compositor actually uses — do score.
        let soft = PanoQuality.overlapAgreement(
            maps: [map, map], images: [img, img],
            masks: [blurredMask(hard.left, kernel: 15), blurredMask(hard.right, kernel: 15)],
            maskToMapScale: 1)
        #expect(soft.pairCount == 1 && soft.agreementMedian > 0.99 && soft.ghostEnergy < 0.05,
                "identical content through a blurred seam must still score perfectly")
    }

    /// The band floor exists because a correlation over a few dozen samples is noise,
    /// and the headline is a tail statistic — so noise becomes the number the user
    /// sees. Measured on the real capture: dropping it took `ghostEnergy` from 0.820
    /// to 0.998 and `agreementP10` from 0.780 to 0.443 on a clean panorama.
    @Test("A pair whose frames barely meet along a seam is not evidence")
    func sliverBlendRegionIsGated() {
        let w = 200, h = 600
        let img = syntheticLuma(width: w, height: h, seed: 0x5117_0001)
        let map = shiftedIdentityMap(canvasW: w, canvasH: h, srcW: w, srcH: h)
        // Frame 0 owns everything except a 3-px-tall strip at the bottom; the band
        // between them is a sliver of the shared footprint.
        var a = [UInt8](repeating: 255, count: w * h)
        var b = [UInt8](repeating: 0, count: w * h)
        for y in (h - 3)..<h {
            for x in 0..<w { a[y * w + x] = 0; b[y * w + x] = 255 }
        }
        let masks = [blurredMask(PanoQuality.OwnershipMask(bytes: a, width: w, height: h, x: 0, y: 0), kernel: 5),
                     blurredMask(PanoQuality.OwnershipMask(bytes: b, width: w, height: h, x: 0, y: 0), kernel: 5)]
        let gated = PanoQuality.overlapAgreement(maps: [map, map], images: [img, img],
                                                 masks: masks, maskToMapScale: 1)
        let ungated = PanoQuality.overlapAgreement(maps: [map, map], images: [img, img],
                                                   masks: masks, maskToMapScale: 1,
                                                   minBlendCoverage: 0)
        #expect(gated.pairCount == 0, "a sliver band should not be scored")
        #expect(ungated.pairCount == 1, "the floor is what dropped it — the fixture is wrong otherwise")
    }

    /// A provider that cannot supply a frame must behave exactly like an unusable
    /// image rather than crashing or silently scoring a partial pair.
    @Test("A provider that returns nil drops that frame from both metrics")
    func nilProviderFrameIsSkipped() {
        let w = 160, h = 120
        let images = (0..<3).map { syntheticLuma(width: w, height: h, seed: 0x00FA_1100 &+ UInt64($0)) }
        let maps: [PanoQuality.FrameMap?] = (0..<3).map {
            shiftedIdentityMap(canvasW: w, canvasH: h, srcW: w, srcH: h, cornerX: $0 * 30)
        }
        let full = PanoQuality.overlapAgreement(maps: maps, images: images)
        let missing = PanoQuality.overlapAgreement(maps: maps, imageCount: 3,
                                                   image: { $0 == 1 ? nil : images[$0] })
        #expect(full.pairCount == 3)
        #expect(missing.pairCount == 1, "frame 1 should have taken both of its pairs with it")
    }

    @Test("Scoring is deterministic across runs")
    func scoringIsDeterministic() {
        let img = syntheticLuma(width: 180, height: 140)
        let a = shiftedIdentityMap(canvasW: 180, canvasH: 140, srcW: 180, srcH: 140)
        let b = shiftedIdentityMap(canvasW: 180, canvasH: 140, srcW: 180, srcH: 140, shiftX: 3, shiftY: 2)
        let r1 = PanoQuality.overlapAgreement(maps: [a, b], images: [img, img])
        let r2 = PanoQuality.overlapAgreement(maps: [a, b], images: [img, img])
        #expect(r1 == r2)
    }

    // MARK: - seamStep

    @Test("A seam between identically exposed frames reports no step")
    func matchedExposureHasNoSeam() {
        let w = 200, h = 160
        let img = syntheticLuma(width: w, height: h)
        let map = shiftedIdentityMap(canvasW: w, canvasH: h, srcW: w, srcH: h)
        let masks = splitMasks(width: w, height: h, boundary: w / 2)
        let seam = PanoQuality.seamStep(maps: [map, map], images: [img, img],
                                        masks: [masks.left, masks.right])
        #expect(seam.sampleCount > 0)
        #expect(seam.stepP95 < 0.01)
    }

    /// The 80-luma scene edge now has two jobs: it must contribute NOTHING to the
    /// numerator (it is scene structure, not a seam), and it SHOULD raise the contrast
    /// denominator (a step hiding under a hard edge is genuinely harder to see). Both
    /// are asserted, which is strictly more than the old `== 20` could say.
    @Test("A scene edge lying under the seam is not mistaken for a step")
    func sceneEdgeUnderSeamIsDiscounted() {
        let w = 200, h = 160
        let boundary = w / 2

        // Same scene in both frames, with a hard 80-luma vertical edge exactly on
        // the seam line.
        var base = syntheticLuma(width: w, height: h)
        for y in 0..<h {
            for x in boundary..<w { base.luma[y * w + x] += 80 }
        }
        let map = shiftedIdentityMap(canvasW: w, canvasH: h, srcW: w, srcH: h)
        let masks = splitMasks(width: w, height: h, boundary: boundary)

        func step(exposure: Float) -> PanoQuality.SeamReport {
            var brighter = base
            for k in 0..<brighter.luma.count { brighter.luma[k] += exposure }
            return PanoQuality.seamStep(maps: [map, map], images: [base, brighter],
                                        masks: [masks.left, masks.right])
        }

        // With no exposure difference the 80-luma edge must cancel COMPLETELY: a
        // scene edge under the seam is not a seam. This is the sharpest form of the
        // claim, and it is unit-independent.
        let none = step(exposure: 0)
        #expect(none.sampleCount > 0)
        #expect(none.stepP95 < 1e-6, "scene edge leaked into the step: \(none.stepP95)")

        // Add a genuine exposure difference and the reading is exactly proportional
        // to it — the edge is in the denominator only.
        let twenty = step(exposure: 20), forty = step(exposure: 40)
        #expect(twenty.stepMedian > 0)
        #expect(abs(forty.stepMedian / twenty.stepMedian - 2) < 0.02)

        // And the edge masks: the same 20-luma offset reads far lower here than it
        // does over the smooth version of the same scene.
        var smoothBright = syntheticLuma(width: w, height: h, offset: 20)
        let smooth = PanoQuality.seamStep(maps: [map, map],
                                          images: [syntheticLuma(width: w, height: h), smoothBright],
                                          masks: [masks.left, masks.right])
        smoothBright.luma.removeAll()
        #expect(twenty.stepMedian < smooth.stepMedian * 0.25,
                "an 80-luma edge should mask a 20-luma step: \(twenty.stepMedian) vs \(smooth.stepMedian)")
    }

    @Test("Masks at a coarser scale than the maps are scaled through correctly")
    func maskToMapScaleIsHonoured() {
        let w = 200, h = 160
        let dark = syntheticLuma(width: w, height: h)
        let bright = syntheticLuma(width: w, height: h, offset: 12)
        let map = shiftedIdentityMap(canvasW: w, canvasH: h, srcW: w, srcH: h)
        // Half-scale seam masks: 100×80 covering the same 200×160 canvas.
        let half = splitMasks(width: w / 2, height: h / 2, boundary: w / 4)
        let seam = PanoQuality.seamStep(maps: [map, map], images: [dark, bright],
                                        masks: [half.left, half.right], maskToMapScale: 2)
        #expect(seam.sampleCount > 0)
        // Asserted against the SAME seam measured with full-scale masks rather than a
        // literal number: what `maskToMapScale` promises is that the mask's resolution
        // does not change the answer, and that survives the change of units.
        let full = splitMasks(width: w, height: h, boundary: w / 2)
        let ref = PanoQuality.seamStep(maps: [map, map], images: [dark, bright],
                                       masks: [full.left, full.right])
        #expect(abs(seam.stepP95 - ref.stepP95) < 0.05 * ref.stepP95,
                "half-scale masks disagreed: \(seam.stepP95) vs \(ref.stepP95)")
        // The probe span is in MASK px, so a coarse mask reaches further into the
        // scene; the reading must still be a real, graded step.
        #expect(seam.stepP95 >= 3.5)
    }

    // MARK: - heldOutMask

    @Test("heldOutMask is deterministic, evenly spread, and hits the requested fraction")
    func heldOutMaskShape() {
        for count in [0, 1, 2, 3, 5, 10, 17, 25, 100, 999] {
            for fraction in [0.1, 0.2, 0.25, 1.0 / 3.0, 0.5] {
                let m = PanoQuality.heldOutMask(count: count, fraction: fraction)
                #expect(m.count == count)
                #expect(m == PanoQuality.heldOutMask(count: count, fraction: fraction),
                        "not deterministic at count \(count), fraction \(fraction)")

                let held = m.filter { $0 }.count
                let want = Double(count) * fraction
                #expect(abs(Double(held) - want) <= 1,
                        "count \(count) fraction \(fraction): held \(held), wanted ~\(want)")

                // Never a contiguous block: with fraction ≤ 0.5 no two neighbours
                // may both be held out (that would be a run, not a spread).
                if fraction <= 0.5, held > 1 {
                    let idx = m.indices.filter { m[$0] }
                    let gaps = zip(idx.dropFirst(), idx).map { $0 - $1 }
                    #expect(gaps.allSatisfy { $0 >= 2 },
                            "hold-out clumped at count \(count) fraction \(fraction): \(idx)")
                    // Evenly spread → every gap within 1 of every other.
                    #expect((gaps.max() ?? 0) - (gaps.min() ?? 0) <= 1,
                            "uneven spread at count \(count) fraction \(fraction): \(gaps)")
                }
            }
        }
    }

    @Test("heldOutMask degrades sanely at tiny counts and extreme fractions")
    func heldOutMaskEdges() {
        #expect(PanoQuality.heldOutMask(count: 0).isEmpty)
        #expect(PanoQuality.heldOutMask(count: -5).isEmpty)

        // One correspondence at 20% must not hold out the only point we could fit to.
        #expect(PanoQuality.heldOutMask(count: 1, fraction: 0.2) == [false])
        // Three at 20% → 0.6 points; rounds to one, taken from the middle rather
        // than the head so the fit keeps both ends.
        let three = PanoQuality.heldOutMask(count: 3, fraction: 0.2)
        #expect(three.filter { $0 }.count == 1)
        #expect(three[1])

        #expect(PanoQuality.heldOutMask(count: 4, fraction: 0) == [false, false, false, false])
        #expect(PanoQuality.heldOutMask(count: 4, fraction: -1) == [false, false, false, false])
        #expect(PanoQuality.heldOutMask(count: 4, fraction: 1) == [true, true, true, true])
        #expect(PanoQuality.heldOutMask(count: 4, fraction: 2) == [true, true, true, true])
        #expect(PanoQuality.heldOutMask(count: 4, fraction: .nan) == [false, false, false, false])

        // At 50% the split is exact and alternating.
        #expect(PanoQuality.heldOutMask(count: 6, fraction: 0.5).filter { $0 }.count == 3)
    }

    // MARK: - residualStats

    @Test("residualStats reports interpolated percentiles over a known vector")
    func residualPercentiles() {
        let v: [Float] = [10, 1, 4, 7, 2, 9, 3, 6, 5, 8]   // 1…10, shuffled
        let r = PanoQuality.residualStats(v)
        #expect(r.count == 10)
        #expect(abs(r.p50 - 5.5) < 1e-9)
        #expect(abs(r.p90 - 9.1) < 1e-9)
        #expect(abs(r.max - 10) < 1e-9)
    }

    @Test("residualStats drops NaN and infinities without disturbing the percentiles")
    func residualFiltersNonFinite() {
        let clean: [Float] = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]
        let dirty: [Float] = [1, .nan, 2, 3, .infinity, 4, 5, -.infinity, 6, 7, 8, .nan, 9, 10]
        #expect(PanoQuality.residualStats(dirty) == PanoQuality.residualStats(clean))

        #expect(PanoQuality.residualStats([]) == PanoQuality.ResidualReport())
        #expect(PanoQuality.residualStats([.nan, .infinity]) == PanoQuality.ResidualReport())

        let single = PanoQuality.residualStats([42])
        #expect(single.p50 == 42 && single.p90 == 42 && single.max == 42 && single.count == 1)
    }

    // MARK: - coverage

    @Test("coverage rasterises full, half, and gapped canvases")
    func coverageFractions() {
        let full = PanoQuality.coverage(footprints: [(x: 0, y: 0, w: 1000, h: 500)],
                                        canvasW: 1000, canvasH: 500)
        #expect(abs(full - 1.0) < 1e-9)

        let half = PanoQuality.coverage(footprints: [(x: 0, y: 0, w: 500, h: 500)],
                                        canvasW: 1000, canvasH: 500)
        #expect(abs(half - 0.5) < 0.02, "expected ~0.5, got \(half)")

        // Two frames with a 200 px hole between them → 80% covered.
        let gapped = PanoQuality.coverage(footprints: [(x: 0, y: 0, w: 400, h: 500),
                                                       (x: 600, y: 0, w: 400, h: 500)],
                                          canvasW: 1000, canvasH: 500)
        #expect(abs(gapped - 0.8) < 0.02, "expected ~0.8, got \(gapped)")

        // Overlapping footprints are not double counted.
        let overlapping = PanoQuality.coverage(footprints: [(x: 0, y: 0, w: 600, h: 500),
                                                            (x: 400, y: 0, w: 600, h: 500)],
                                               canvasW: 1000, canvasH: 500)
        #expect(abs(overlapping - 1.0) < 1e-9)
    }

    @Test("coverage clamps out-of-canvas footprints and handles degenerate inputs")
    func coverageEdges() {
        #expect(PanoQuality.coverage(footprints: [], canvasW: 100, canvasH: 100) == 0)
        #expect(PanoQuality.coverage(footprints: [(x: 0, y: 0, w: 10, h: 10)],
                                     canvasW: 0, canvasH: 100) == 0)
        #expect(PanoQuality.coverage(footprints: [(x: -500, y: -500, w: 2000, h: 2000)],
                                     canvasW: 1000, canvasH: 500) == 1)
        #expect(PanoQuality.coverage(footprints: [(x: 2000, y: 0, w: 100, h: 100)],
                                     canvasW: 1000, canvasH: 500) == 0)
        // A portrait canvas maps the grid onto its long side too.
        let tall = PanoQuality.coverage(footprints: [(x: 0, y: 0, w: 500, h: 500)],
                                        canvasW: 500, canvasH: 1000)
        #expect(abs(tall - 0.5) < 0.02)
    }

    // MARK: - grade

    /// A stitch with nothing wrong with it; each threshold test perturbs one field.
    private func cleanQuality() -> StitchQuality {
        StitchQuality(residualP50: 1, residualP90: 2, residualMax: 3, residualSampleCount: 120,
                      overlapAgreementP10: 0.97, overlapAgreementMedian: 0.99,
                      ghostEnergy: 0.02, seamStepP95: 0.5,
                      framesUsed: 12, framesSupplied: 12, coverage: 1.0,
                      projectionRequested: .spherical, projectionActual: .spherical)
    }

    private func graded(_ mutate: (inout StitchQuality) -> Void) -> StitchQuality {
        var q = cleanQuality()
        mutate(&q)
        return PanoQuality.grade(q)
    }

    @Test("A clean stitch grades excellent with no warnings")
    func cleanGradesExcellent() {
        let g = PanoQuality.grade(cleanQuality())
        #expect(g.grade == .excellent)
        #expect(g.warnings.isEmpty)
        // Measured fields pass through untouched.
        #expect(g.residualP90 == 2 && g.coverage == 1.0 && g.framesUsed == 12)
    }

    @Test("Misalignment thresholds: 8 px is fair, 16 px is poor, below 8 is silent")
    func misalignmentThresholds() {
        #expect(graded { $0.residualP90 = 7.99 }.grade == .excellent)
        #expect(graded { $0.residualP90 = 7.99 }.warnings.isEmpty)

        let atEight = graded { $0.residualP90 = 8.0 }
        #expect(atEight.grade == .fair)
        #expect(atEight.warnings == [.misalignment(pixels: 8.0)])

        let severe = graded { $0.residualP90 = 16.0 }
        #expect(severe.grade == .poor)
        #expect(severe.warnings == [.misalignment(pixels: 16.0)])

        #expect(graded { $0.residualP90 = 15.99 }.grade == .fair)
    }

    @Test("A thin held-out set de-weights the misalignment verdict by one step")
    func misalignmentDeWeightedWhenSamplesAreThin() {
        let thin = graded { $0.residualP90 = 20; $0.residualSampleCount = 12 }
        #expect(thin.grade == .fair, "severe residual on 12 samples must not read as poor")
        #expect(thin.warnings == [.misalignment(pixels: 20)])

        #expect(graded { $0.residualP90 = 10; $0.residualSampleCount = 12 }.grade == .good)
        #expect(graded { $0.residualP90 = 20; $0.residualSampleCount = 30 }.grade == .poor)

        // No held-out set at all → no vote, no warning.
        let none = graded { $0.residualP90 = 40; $0.residualSampleCount = 0 }
        #expect(none.grade == .excellent)
        #expect(none.warnings.isEmpty)
    }

    /// CHANGED 2026-08-03: this used to assert `0.35 → .fair` and `0.60 → .poor`.
    /// `ghostEnergy` is now informational — measured, reported and regression-gated,
    /// but it does not grade and emits no warning — so the assertion that means
    /// something is the opposite one: NO value of it may move the verdict.
    ///
    /// The thresholds themselves are retained (`PanoQuality.ghostEnergyWarn` /
    /// `ghostEnergySevere`) and asserted here, because re-enabling must be one flag
    /// rather than a re-derivation. See `PanoQuality.ghostEnergyGrades` for the
    /// measurements: on real photographs the clean and defective distributions
    /// overlap (clean 0.16…0.86 against 8 px-injected 0.58…0.90), so no threshold
    /// separates them.
    @Test("Ghosting is informational: no value of ghostEnergy changes the verdict")
    func ghostingIsInformational() {
        #expect(PanoQuality.ghostEnergyGrades == false,
                "ghostEnergy is grading again — re-cut its bands on the new spread first")
        for e in [0.0, 0.236, 0.349, 0.35, 0.599, 0.60, 0.83, 1.0] {
            let g = graded { $0.ghostEnergy = e }
            #expect(g.grade == .excellent, "ghostEnergy \(e) moved the grade to \(g.grade)")
            #expect(g.warnings.isEmpty, "ghostEnergy \(e) raised \(g.warnings)")
        }
        // The bands are retained, and still agree with the warning's own severity
        // split, so turning the flag back on needs no other edit.
        #expect(PanoQuality.ghostEnergyWarn == 0.35 && PanoQuality.ghostEnergySevere == 0.60)
        #expect(StitchQuality.Warning.ghosting(energy: PanoQuality.ghostEnergySevere).severity == 2)
        #expect(StitchQuality.Warning.ghosting(energy: PanoQuality.ghostEnergyWarn).severity == 1)
    }

    /// CHANGED 2026-08-03 for the same reason, one metric over: `overlapAgreementP10`
    /// used to grade `.fair` at 0.85 and `.poor` at 0.70, and the clean real Kitchen
    /// capture measures **0.686** end to end — inside its own severe band. It is now
    /// informational. See `PanoQuality.overlapAgreementGrades`.
    @Test("Agreement is informational: no value of overlapAgreementP10 changes the verdict")
    func agreementIsInformational() {
        #expect(PanoQuality.overlapAgreementGrades == false,
                "overlapAgreementP10 is grading again — re-cut its bands on real captures first")
        for p in [1.0, 0.851, 0.85, 0.701, 0.70, 0.686, 0.42, 0.0, -1.0] {
            let g = graded { $0.overlapAgreementP10 = p }
            #expect(g.grade == .excellent, "overlapAgreementP10 \(p) moved the grade to \(g.grade)")
            #expect(g.warnings.isEmpty, "overlapAgreementP10 \(p) raised \(g.warnings)")
        }
        #expect(PanoQuality.agreementWarn == 0.85 && PanoQuality.agreementSevere == 0.70)
        #expect(StitchQuality.Warning.lowAgreement(ncc: PanoQuality.agreementSevere).severity == 2)
    }

    /// Recalibrated 2026-08-03 from 3/8 absolute luma to 1.3/3.5 contrast-relative —
    /// see `QualityCalibrationTests.realContentSeamStepFloor`. The old thresholds were
    /// unreachable in the good direction: with ZERO exposure difference, real content
    /// floored at p95 24.9 and MEDIAN 7.9 luma, so every real panorama tripped the
    /// 3-luma warning and most tripped the 8-luma one. 1.3 is twice the new metric's
    /// measured clean ceiling (0.656) and corresponds to ~3 luma on typical content;
    /// 3.5 corresponds to ~8 luma, the same defect the old second band aimed at.
    @Test("Exposure thresholds: 1.3 is an advisory, 3.5 is fair")
    func exposureThresholds() {
        #expect(graded { $0.seamStepP95 = 1.29 }.grade == .excellent)
        #expect(graded { $0.seamStepP95 = 1.29 }.warnings.isEmpty)
        // The measured clean-real-content ceiling must stay silent.
        #expect(graded { $0.seamStepP95 = 0.656 }.warnings.isEmpty)

        let advisory = graded { $0.seamStepP95 = 1.3 }
        #expect(advisory.grade == .good)
        #expect(advisory.warnings == [.exposureStep(ratio: 1.3)])

        let notable = graded { $0.seamStepP95 = 3.5 }
        #expect(notable.grade == .fair)
        #expect(notable.warnings == [.exposureStep(ratio: 3.5)])

        #expect(graded { $0.seamStepP95 = 3.49 }.grade == .good)
    }

    @Test("Completeness: any dropped frame warns, a quarter dropped is poor")
    func droppedFrameThresholds() {
        let one = graded { $0.framesUsed = 11; $0.framesSupplied = 12 }
        #expect(one.grade == .fair)
        #expect(one.warnings == [.framesDropped(dropped: 1, supplied: 12)])

        let quarter = graded { $0.framesUsed = 9; $0.framesSupplied = 12 }
        #expect(quarter.grade == .poor)
        #expect(quarter.warnings == [.framesDropped(dropped: 3, supplied: 12)])

        #expect(graded { $0.framesUsed = 12; $0.framesSupplied = 12 }.warnings.isEmpty)
    }

    /// CHANGED 2026-08-03: `coverage < 0.9` used to warn and a 0.15 gap used to be
    /// severe. It is now informational, because it does not measure gaps in the
    /// capture — it is a fraction of a bounding box covered by a union of bounding
    /// boxes. On the clean 14-frame Kitchen capture it reads 0.894 (Photos import)
    /// and 0.753 (AR capture) with nothing missing, and removing any single frame
    /// moves it by −0.055…+0.032. See `PanoQuality.coverageGrades` and
    /// `RealPanoramaCalibrationTests.coverageMeasuresCanvasGeometry`.
    @Test("Coverage is informational: no value of coverage changes the verdict")
    func coverageIsInformational() {
        #expect(PanoQuality.coverageGrades == false,
                "coverage is grading again — fix what it measures before trusting it")
        for c in [1.0, 0.95, 0.9, 0.894, 0.85, 0.7527, 0.5, 0.0] {
            let g = graded { $0.coverage = c }
            #expect(g.grade == .excellent, "coverage \(c) moved the grade to \(g.grade)")
            #expect(g.warnings.isEmpty, "coverage \(c) raised \(g.warnings)")
        }
        #expect(PanoQuality.coverageWarn == 0.90)
        #expect(StitchQuality.Warning.coverageGap(fraction: 0.15).severity == 2)
        // The signal a missing shot actually travels on is still live.
        let dropped = graded { $0.framesUsed = 13; $0.framesSupplied = 14; $0.coverage = 0.7527 }
        #expect(dropped.warnings == [.framesDropped(dropped: 1, supplied: 14)])
        #expect(dropped.grade == .fair)
    }

    /// The property, asserted directly and across the whole input range rather than
    /// case by case: the three demoted metrics can never reach the user, at any value,
    /// in any combination. A warning on a clean panorama is the failure mode this gate
    /// must not have, and these three are the ones measured to produce it.
    @Test("grade emits no ghosting, lowAgreement or coverageGap at any input")
    func demotedSignalsAreUnreachable() {
        let ghosts = [0.0, 0.35, 0.6, 0.86, 1.0]
        let agreements = [1.0, 0.85, 0.7, 0.16, -1.0]
        let coverages = [1.0, 0.9, 0.75, 0.3]
        for e in ghosts {
            for p in agreements {
                for c in coverages {
                    let g = graded { $0.ghostEnergy = e; $0.overlapAgreementP10 = p; $0.coverage = c }
                    #expect(!g.warnings.contains { w in
                        switch w {
                        case .ghosting, .lowAgreement, .coverageGap: return true
                        default: return false
                        }
                    }, "a demoted metric reached the user at ghost \(e) / p10 \(p) / coverage \(c): \(g.warnings)")
                    #expect(g.grade == .excellent,
                            "the demoted metrics graded \(g.grade) at ghost \(e) / p10 \(p) / coverage \(c)")
                }
            }
        }
    }

    /// Removing three signals must not have removed the gate. These are the defects
    /// that still travel, each on the channel that demonstrably discriminates.
    @Test("The remaining signals still condemn genuinely broken stitches")
    func remainingSignalsStillCatchDefects() {
        // Geometry: a sheared stitch, measured at correspondences the mesh never saw.
        let sheared = graded { $0.residualP90 = 18; $0.residualSampleCount = 200 }
        #expect(sheared.grade == .poor)
        #expect(sheared.warnings == [.misalignment(pixels: 18)])

        // Completeness: a third of the shots left out.
        let gutted = graded { $0.framesUsed = 8; $0.framesSupplied = 12 }
        #expect(gutted.grade == .poor)

        // The classic bad ship: a 360 requested, a flat mosaic delivered.
        let fellBack = graded { $0.projectionActual = .planar }
        #expect(fellBack.grade == .fair)
        #expect(fellBack.warnings.first?.severity == 2)

        // Photometric: banding across a join, on the contrast-relative scale.
        let banded = graded { $0.seamStepP95 = 9 }
        #expect(banded.grade == .fair)
        #expect(banded.warnings == [.exposureStep(ratio: 9)])

        // And every one of them still interrupts the user before saving.
        for g in [sheared, gutted, fellBack, banded] {
            #expect(g.grade.warrantsWarning, "\(g.grade) would have shipped silently")
        }
    }

    @Test("A projection fallback floors the grade at fair, never worse on its own")
    func projectionFallbackFloorsAtFair() {
        let g = graded { $0.projectionActual = .planar }   // requested .spherical
        #expect(g.grade == .fair)
        #expect(g.warnings == [.projectionFellBack(requested: .spherical, actual: .planar)])
    }

    @Test("Grade is the worst signal, not an average")
    func gradeTakesTheWorstSignal() {
        // One severe defect amid otherwise pristine numbers. (This used to be
        // `ghostEnergy = 0.7`; that metric no longer votes, so the severe signal here
        // is a held-out residual instead — the assertion is about how signals combine,
        // not about which metric raised one.)
        let sheared = graded { $0.residualP90 = 18 }
        #expect(sheared.grade == .poor)

        // Several mild defects never compound past their own worst. (seamStepP95 is
        // now a contrast-relative ratio: 2.0 sits in the 1.3…3.5 advisory band, where
        // the old absolute 4 luma used to.)
        let mild = graded { $0.seamStepP95 = 2.0; $0.framesUsed = 11 }
        #expect(mild.grade == .fair)   // one dropped frame (fair) beats an exposure advisory (good)

        // Two advisories stay an advisory — no additive penalty. (`coverage = 0.95`
        // was never a warning; it is here to show that a demoted metric adds nothing.)
        let advisories = graded { $0.seamStepP95 = 2.0; $0.coverage = 0.95 }
        #expect(advisories.grade == .good)

        // A severe signal wins over any number of milder ones.
        let mixed = graded {
            $0.seamStepP95 = 2.0
            $0.residualP90 = 18
            $0.framesUsed = 11
        }
        #expect(mixed.grade == .poor)
    }

    @Test("Warnings come back sorted most-severe-first and deterministically")
    func warningsAreSortedBySeverity() {
        let g = graded {
            $0.projectionActual = .planar        // severity 2
            $0.framesUsed = 11                    // severity 1 (1 of 12)
            $0.seamStepP95 = 2.0                  // severity 0
        }
        #expect(g.warnings == [.projectionFellBack(requested: .spherical, actual: .planar),
                               .framesDropped(dropped: 1, supplied: 12),
                               .exposureStep(ratio: 2.0)])

        // Every adjacent pair is non-increasing in severity, for a fuller set.
        // `ghostEnergy` and `coverage` are set too and contribute nothing — they are
        // informational now, so the list is four warnings, not six.
        let all = graded {
            $0.projectionActual = .cylindrical
            $0.framesUsed = 6
            $0.residualP90 = 20
            $0.ghostEnergy = 0.5
            $0.seamStepP95 = 6.0
            $0.coverage = 0.5
        }
        #expect(all.grade == .poor)
        #expect(all.warnings.count == 4, "expected the four grading signals only, got \(all.warnings)")
        for k in 1..<all.warnings.count {
            #expect(all.warnings[k - 1].severity >= all.warnings[k].severity,
                    "warnings out of severity order: \(all.warnings)")
        }
        #expect(PanoQuality.grade(cleanQuality()).warnings == PanoQuality.grade(cleanQuality()).warnings)
    }

    @Test("grade tolerates non-finite measurements instead of propagating them")
    func gradeSurvivesNonFiniteFields() {
        let g = graded {
            $0.residualP90 = .nan
            $0.ghostEnergy = .nan
            $0.overlapAgreementP10 = .nan
            $0.seamStepP95 = .nan
            $0.coverage = .nan
        }
        #expect(g.grade == .excellent)
        #expect(g.warnings.isEmpty)
    }
}

/// Scoring runs on device at the end of every stitch, so it has a wall-clock
/// budget. Measured ~13 ms for this 15-frame strip on an M-series Mac; the bound
/// is deliberately loose so it fails on an algorithmic regression (an unbounded
/// sample count, a per-sample allocation) rather than on machine noise.
extension QualityMetricsTests {

    @Test("A 15-frame set scores well inside its on-device time budget")
    func fifteenFrameSetScoresQuickly() {
        let n = 15, sw = 600, sh = 400, step = 450
        var maps: [PanoQuality.FrameMap?] = []
        var images: [PanoQuality.FrameImage] = []
        var masks: [PanoQuality.OwnershipMask?] = []

        for k in 0..<n {
            images.append(syntheticLuma(width: sw, height: sh, seed: UInt64(k &+ 7) &* 99_991))
            // Identity warp, frame k pinned at canvas x = k·step (25% overlap strip).
            var xm = [Float](repeating: -1, count: sw * sh)
            var ym = [Float](repeating: -1, count: sw * sh)
            for j in 0..<sh {
                for i in 0..<sw { xm[j * sw + i] = Float(i); ym[j * sw + i] = Float(j) }
            }
            maps.append(PanoQuality.FrameMap(xmap: xm, ymap: ym, mapW: sw, mapH: sh,
                                             cornerX: k * step, cornerY: 0))
            // Ownership meets its neighbours at the midline of each overlap band.
            var mb = [UInt8](repeating: 0, count: sw * sh)
            let lo = (k == 0) ? 0 : 75, hi = (k == n - 1) ? sw : 525
            for j in 0..<sh {
                for i in 0..<sw { mb[j * sw + i] = (i >= lo && i < hi) ? 255 : 0 }
            }
            masks.append(PanoQuality.OwnershipMask(bytes: mb, width: sw, height: sh,
                                                   x: k * step, y: 0))
        }

        let start = Date()
        let overlap = PanoQuality.overlapAgreement(maps: maps, images: images)
        let seam = PanoQuality.seamStep(maps: maps, images: images, masks: masks)
        let elapsed = Date().timeIntervalSince(start)

        // The strip only overlaps between neighbours, so 14 scorable pairs.
        #expect(overlap.pairCount == 14)
        #expect(seam.sampleCount > 0)
        // 30s, not 3s. This is a WALL-CLOCK assertion inside a suite that Swift
        // Testing runs concurrently with ~40 others, several of which compose
        // multi-megapixel canvases — so the number it measures is dominated by
        // whatever else the machine is doing, not by this code. At 3.0 it failed
        // by 18 MILLISECONDS (3.0185s) on a loaded run while the actual measured
        // cost of this work is ~13 ms.
        //
        // The bound is kept only to catch an ORDER-OF-MAGNITUDE algorithmic
        // regression — an accidental O(n²) over pairs, or per-sample allocation.
        // Anything tighter measures the CI machine, and a test that fails on load
        // teaches people to re-run rather than to read it. Real timing numbers
        // come from the opt-in PANO_CALIB=1 harnesses, which run alone.
        #expect(elapsed < 30.0, "15-frame scoring took \(elapsed)s — expected ~0.02s; this bound only trips on an algorithmic regression")
    }
}
