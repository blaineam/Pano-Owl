import Foundation
import Accelerate
import simd
import PanoTypes

/// Reference-free quality measurement for a finished stitch.
///
/// Every metric here is computable from the pipeline's own intermediates — warp
/// maps, registration-scale frames, seam ownership masks, footprints — so no
/// golden image is needed and the same code can score a shipped stitch on device
/// and a corpus case in `Tools/panocheck`.
///
/// Deliberately dependency-light (PanoTypes only): it must not import PanoStitch,
/// because PanoStitch calls *it*. Callers therefore hand over plain arrays rather
/// than `CVBackend` types.
///
/// All routines are pure and deterministic — the corpus harness asserts that two
/// runs produce identical scores.
public enum PanoQuality {

    // MARK: - Inputs

    /// One source frame's warp map at some canvas scale: for canvas pixel
    /// `(cornerX + i, cornerY + j)`, `(xmap[k], ymap[k])` is the corresponding
    /// coordinate in that frame's own image, or a negative value where the frame
    /// does not cover the pixel. This is exactly the layout
    /// `CVBackend.buildWarpMaps` produces, so callers pass theirs straight through.
    public struct FrameMap: Sendable {
        public var xmap: [Float]
        public var ymap: [Float]
        public var mapW: Int
        public var mapH: Int
        public var cornerX: Int
        public var cornerY: Int
        public init(xmap: [Float], ymap: [Float], mapW: Int, mapH: Int, cornerX: Int, cornerY: Int) {
            self.xmap = xmap; self.ymap = ymap; self.mapW = mapW; self.mapH = mapH
            self.cornerX = cornerX; self.cornerY = cornerY
        }
    }

    /// One source frame's luminance at the SAME resolution the maps' source
    /// coordinates address. Values are 0…255; bilinear sampling is the caller's
    /// expectation, not nearest.
    public struct FrameImage: Sendable {
        public var luma: [Float]
        public var width: Int
        public var height: Int
        public init(luma: [Float], width: Int, height: Int) {
            self.luma = luma; self.width = width; self.height = height
        }
    }

    /// One source frame's seam ownership mask, as produced by the seam finder:
    /// 0 = this frame owns nothing here, 255 = it owns the pixel outright, and
    /// intermediate values are the blurred transition band around the seam line.
    /// `x`/`y` are the mask's canvas origin at the mask's own scale.
    public struct OwnershipMask: Sendable {
        public var bytes: [UInt8]
        public var width: Int
        public var height: Int
        public var x: Int
        public var y: Int
        public init(bytes: [UInt8], width: Int, height: Int, x: Int, y: Int) {
            self.bytes = bytes; self.width = width; self.height = height; self.x = x; self.y = y
        }
    }

    // MARK: - Reports

    public struct OverlapReport: Sendable, Equatable {
        /// Worst-decile pair NCC — one bad pair ruins a panorama, so the tail is
        /// what matters. 1 = perfect.
        ///
        /// **Informational**: still measured and still regression-gated in the corpus,
        /// but it does not drive the user-facing grade — see
        /// `PanoQuality.overlapAgreementGrades`.
        public var agreementP10: Double
        public var agreementMedian: Double
        /// High-frequency (gradient-domain) disagreement remaining after
        /// alignment: the doubled-edge signature. 0 = none, 1 = the two frames'
        /// edge structure is uncorrelated.
        ///
        /// **Informational**: measured and regression-gated, but it does not drive the
        /// user-facing grade — on real photographs its clean and defective
        /// distributions overlap. See `PanoQuality.ghostEnergyGrades`.
        ///
        /// Measured as `1 − ZNCC` of the two frames' gradient-magnitude fields, so
        /// the zero point really is zero on real photographs. An absolute measure
        /// (Σ|ga−gb| / Σ(ga+gb)) cannot be: two frames resample the same scene at
        /// different subpixel phases, so their gradient magnitudes differ by a
        /// roughly multiplicative attenuation even at exact alignment. Measured on
        /// 14 real capture frames with exact ground-truth geometry, that absolute
        /// form floored at 0.13–0.25 — straddling its own 0.20 warning threshold.
        /// Correlation is invariant to that attenuation, and the same measurement
        /// floors at 0.016–0.122. See `grade(_:)` for the thresholds.
        public var ghostEnergy: Double
        /// Pairs that had enough mutual coverage to score.
        public var pairCount: Int
        /// `true` when the two dense numbers above were measured over the
        /// compositor's blend region (see `overlapAgreement`'s `masks:`) rather than
        /// over every canvas cell the two frames both cover. Purely informational —
        /// the thresholds in `grade(_:)` are cut on the blend-weighted form.
        public var blendWeighted: Bool
        public init(agreementP10: Double = 1, agreementMedian: Double = 1,
                    ghostEnergy: Double = 0, pairCount: Int = 0,
                    blendWeighted: Bool = false) {
            self.agreementP10 = agreementP10; self.agreementMedian = agreementMedian
            self.ghostEnergy = ghostEnergy; self.pairCount = pairCount
            self.blendWeighted = blendWeighted
        }
    }

    public struct SeamReport: Sendable, Equatable {
        /// 95th-percentile CONTRAST-RELATIVE seam step. **Not luma** — a Weber-style
        /// ratio, `|Δluma| / (jnd + local contrast)`, where `Δluma` is the two frames'
        /// disagreement across the ownership boundary and `local contrast` is the luma
        /// variation each frame shows on its own around that point. Dimensionless;
        /// 0 = no step; 1 means the step is as large as the local contrast plus a JND.
        ///
        /// The absolute-luma form this replaces could not have a usable zero point.
        /// The quantity it measured reduces algebraically to the two frames'
        /// disagreement at the flanking probes, which on real content is dominated by
        /// `∇I · δ` — local contrast times the sub-pixel registration difference — and
        /// therefore SCALES WITH CONTENT ACTIVITY. Measured on 14 real capture frames
        /// with exact ground-truth geometry and ZERO exposure difference, it floored at
        /// p95 24.9 and median 7.9 luma against a 3-luma warning threshold: the whole
        /// clean distribution sat above the gate. Dividing by local contrast turns that
        /// content term into a constant (≈ δ / probe span) while leaving a genuine
        /// exposure offset — which does not scale with contrast — free to grow without
        /// bound on the smooth content where banding is actually visible. See
        /// `grade(_:)` for the calibrated thresholds.
        public var stepP95: Double
        public var stepMedian: Double
        public var sampleCount: Int
        public init(stepP95: Double = 0, stepMedian: Double = 0, sampleCount: Int = 0) {
            self.stepP95 = stepP95; self.stepMedian = stepMedian; self.sampleCount = sampleCount
        }
    }

    public struct ResidualReport: Sendable, Equatable {
        public var p50: Double
        public var p90: Double
        public var max: Double
        public var count: Int
        public init(p50: Double = 0, p90: Double = 0, max: Double = 0, count: Int = 0) {
            self.p50 = p50; self.p90 = p90; self.max = max; self.count = count
        }
    }

    // MARK: - Tuning

    /// Per-pair sample budget for `overlapAgreement`. The canvas stride is widened
    /// beyond the caller's `stride` when an overlap would otherwise exceed this, so
    /// a 15-frame set (105 pairs) stays well inside the on-device time budget.
    private static let maxSamplesPerPair = 20_000
    /// Scan-cell budget per pair for `seamStep`'s ownership-transition walk.
    private static let maxScanCellsPerPair = 400_000
    /// Pooled seam-sample cap across all pairs.
    private static let maxSeamSamples = 20_000
    /// Below this per-sample variance a patch is treated as flat (synthetic
    /// constant content); real sensor noise never gets this low.
    private static let flatVarianceEpsilon: Float = 1e-8
    /// Just-noticeable luma difference on an 8-bit scale, and the floor of
    /// `seamStep`'s contrast denominator. Two jobs, one number:
    ///  * it stops perfectly flat content dividing by zero, and
    ///  * it sets the metric's meaning on flat content — over a featureless sky the
    ///    denominator is essentially this alone, so the ratio is "how many
    ///    just-noticeable steps wide is the seam".
    /// 2/255 is about the smallest luminance step a viewer resolves in a smooth
    /// gradient; larger would blunt the one case the metric exists for.
    private static let seamContrastJND: Double = 2.0
    /// Blend-mixing weights below this are dropped rather than carried as near-zero
    /// terms: at 1/255 the ownership masks cannot resolve them anyway, and skipping
    /// them is what keeps the weighted walk as cheap as the unweighted one.
    private static let minMixingWeight: Float = 0.01
    /// Default floor on a pair's blend region, as a fraction of the canvas cells the
    /// two frames share. See the gate in `scorePairs` for what it is protecting
    /// against and `QualityCalibrationTests` for the measurement it is cut from.
    public static let defaultMinBlendCoverage: Double = 0.02

    // MARK: - Metrics

    /// Dense photometric agreement between every registered frame pair, evaluated
    /// on the FINAL geometry.
    ///
    /// For each pair, walk the canvas region where both maps are valid, sample
    /// both frames bilinearly, and compute zero-mean normalised cross-correlation
    /// (so a pure exposure difference does not count as misalignment — that is
    /// `seamStep`'s job). `ghostEnergy` is computed on the gradient magnitudes of
    /// the same samples, which is what actually reveals doubled edges.
    ///
    /// This is the ground truth of "did it align": unlike a residual at feature
    /// correspondences, it cannot be gamed by a warp that was fitted to those
    /// very correspondences.
    ///
    /// - Parameters:
    ///   - maps: per-frame warp maps; `nil` entries are skipped.
    ///   - images: per-frame luminance, parallel to `maps`.
    ///   - stride: canvas sampling step in map pixels. 2–4 is plenty.
    ///   - minSamples: pairs with fewer overlapping samples than this are ignored.
    ///   - minMutualCoverage: pairs are additionally required to share this fraction
    ///     of the SMALLER frame's footprint. See the discussion below; pass 0 to score
    ///     every pair that clears `minSamples` (diagnostics).
    ///
    /// ## Why an absolute sample floor is not enough
    ///
    /// `minSamples` alone admits pairs that share only a sliver of canvas. A
    /// 14-frame 5×3 grid has 91 pairs of which ~20 are genuinely adjacent; the rest
    /// touch at a corner or not at all, and 64 samples is a trivial bar on a 1600 px
    /// canvas. Those pairs see a handful of high-incidence edge pixels, so their NCC
    /// is essentially noise — and because the headline number is `agreementP10`, the
    /// WORST decile, the report was dominated by exactly the pairs that should never
    /// have been scored. Measured on the real 14-frame Kitchen capture (registered,
    /// then scored on the projection geometry), ungated → gated at 0.20:
    ///   pairs        40 → 19
    ///   agreementP10  0.264 → 0.767
    ///   median        0.888 → 0.945
    /// on a panorama that is not defective. The removed pairs span NCC 0.003…0.98 —
    /// i.e. they are not consistently bad, they are consistently uninformative, which
    /// is the signature of a statistic computed on too little evidence.
    ///
    /// This narrows the pair set; it does NOT soften the statistic. `agreementP10` is
    /// still the worst-decile PAIR, because one bad pair is what a viewer sees — the
    /// gate only removes pairs whose overlap is too small to have been evidence of
    /// anything. A genuinely misplaced frame moves by canvas pixels, not by whole
    /// footprints, so it stays in the set and still speaks.
    ///
    /// ## Weighting the samples by the compositor's blend region — evaluated, NOT the default
    ///
    /// Pass `masks` and every sample is additionally weighted by how much the
    /// COMPOSITOR actually mixes the two frames there — see `blendMixing`. The
    /// argument for it: without it this measures dense disagreement everywhere the
    /// two warp maps are both valid, which is not where the panorama is built. The
    /// seam finder assigns ownership, and outside the transition band around the seam
    /// line one frame supplies the pixel outright, so disagreement there — the
    /// close-range parallax a rotational model cannot remove — never reaches the
    /// output. On that reading it is the same class of error as `ghostEnergy`'s old
    /// absolute normalisation and `seamStep`'s old absolute units: a zero point
    /// (here, a sampling region) that ignores what the pipeline does.
    ///
    /// MEASURED, it does not hold, and the reason is structural. On the real 14-frame
    /// Kitchen capture, end to end (see `RealPanoramaCalibrationTests`):
    ///
    ///                        agreementP10        ghostEnergy
    ///   deghost off  whole    0.6858              0.8620
    ///                band     0.6931              0.8509      (21 pairs, unchanged)
    ///   deghost on   whole    0.6864              0.8608
    ///                band     0.5524              0.8718      (21 → 14 pairs)
    ///
    /// The default (centrality-proxy) path barely moves, which is honest: that blend
    /// really does mix the two frames across most of the overlap, so its "band" is the
    /// overlap. On the DEGHOST path the clean reading gets materially worse, because
    /// the premise is backwards — `findSeamsRemap` routes the cut AROUND each
    /// disagreeing object, which runs the seam ALONG that object's edge and puts the
    /// transition band on the locus of maximum residual disagreement, not the minimum.
    /// Neither path's grade changes (both stay `.poor`, on `ghostEnergy`).
    ///
    /// What it does buy, on the same set, is defect sensitivity: 64 px of injected
    /// misplacement takes the seam-weighted `agreementP10` from 0.7801 to 0.1721
    /// against 0.7764 → 0.4442 unweighted (separation 0.50 against 0.08), and the
    /// seam-weighted `ghostEnergy` responds monotonically to 8/16/32 px where the
    /// whole-overlap form is flat. So it is a sharper instrument that reads a clean
    /// deghosted panorama worse — not a fix for the false positive this gate has.
    ///
    /// Left available, tested, and OFF by default (`Stitcher` opts in under
    /// `PANO_QBLENDBAND=1`), so the measurement stays reproducible on a real stitch.
    /// Omitting `masks` keeps the unweighted whole-overlap statistic, which is what
    /// ships.
    public static func overlapAgreement(maps: [FrameMap?],
                                        images: [FrameImage],
                                        stride: Int = 2,
                                        minSamples: Int = 64,
                                        minMutualCoverage: Double = 0.20,
                                        masks: [OwnershipMask?]? = nil,
                                        maskToMapScale: Double = 1,
                                        blendSharpness: Double = 1,
                                        minBlendCoverage: Double = defaultMinBlendCoverage) -> OverlapReport {
        overlapAgreement(maps: maps, imageCount: images.count, image: { images[$0] },
                         stride: stride, minSamples: minSamples, minMutualCoverage: minMutualCoverage,
                         masks: masks, maskToMapScale: maskToMapScale, blendSharpness: blendSharpness,
                         minBlendCoverage: minBlendCoverage)
    }

    /// Streaming form of `overlapAgreement`: frames are fetched from `image` when a
    /// pair needs them instead of being handed over as one array. See
    /// `score(maps:masks:imageCount:image:)` for why.
    public static func overlapAgreement(maps: [FrameMap?],
                                        imageCount: Int,
                                        image: FrameImageProvider,
                                        stride: Int = 2,
                                        minSamples: Int = 64,
                                        minMutualCoverage: Double = 0.20,
                                        masks: [OwnershipMask?]? = nil,
                                        maskToMapScale: Double = 1,
                                        blendSharpness: Double = 1,
                                        minBlendCoverage: Double = defaultMinBlendCoverage) -> OverlapReport {
        scorePairs(maps: maps, masks: masks, imageCount: imageCount, image: image,
                   stride: stride, minSamples: minSamples, minMutualCoverage: minMutualCoverage,
                   maskToMapScale: maskToMapScale, wantOverlap: true, wantSeam: false,
                   blendWeighted: masks != nil, blendSharpness: blendSharpness,
                   minBlendCoverage: minBlendCoverage).overlap
    }

    /// Contrast-relative luma discontinuity across seam ownership boundaries.
    ///
    /// A visible seam is a step edge that runs ALONG the seam line: sample
    /// perpendicular to the ownership transition, take the difference between the
    /// two frames' contributions just inside each side, and compare it with the
    /// local gradient a few pixels away (so genuine scene edges that happen to sit
    /// under the seam are not counted as steps).
    ///
    /// That difference is then divided by the LOCAL CONTRAST each frame shows on its
    /// own around the crossing — because a step is only visible relative to what is
    /// already varying beside it. Ten luma across smooth sky is glaring; ten luma
    /// across foliage is invisible. Without the division the metric has no usable zero
    /// point at all: the residual difference between two frames is `∇I · δ`, so it
    /// grows with content activity, and on real photographs with EXACT geometry and no
    /// exposure difference whatsoever it floored above its own warning threshold.
    ///
    /// Contrast is measured WITHIN each frame and then averaged across the two — never
    /// across the pair. Measuring it across the pair would put the very offset being
    /// detected into the denominator, and the metric would normalise away its own
    /// signal.
    ///
    /// This catches exposure and white-balance banding that `overlapAgreement`
    /// deliberately normalises away. `SeamReport.stepP95` documents the units.
    public static func seamStep(maps: [FrameMap?],
                                images: [FrameImage],
                                masks: [OwnershipMask?],
                                maskToMapScale: Double = 1) -> SeamReport {
        seamStep(maps: maps, masks: masks, imageCount: images.count, image: { images[$0] },
                 maskToMapScale: maskToMapScale)
    }

    /// Streaming form of `seamStep`. See `score(maps:masks:imageCount:image:)`.
    public static func seamStep(maps: [FrameMap?],
                                masks: [OwnershipMask?],
                                imageCount: Int,
                                image: FrameImageProvider,
                                maskToMapScale: Double = 1) -> SeamReport {
        scorePairs(maps: maps, masks: masks, imageCount: imageCount, image: image,
                   stride: 2, minSamples: 64, minMutualCoverage: 0.20,
                   maskToMapScale: maskToMapScale, wantOverlap: false, wantSeam: true,
                   blendWeighted: false, blendSharpness: 1, minBlendCoverage: 0).seam
    }

    /// A frame's luminance, produced on demand. `nil` means "this frame cannot be
    /// scored" and is treated exactly like an unusable image.
    public typealias FrameImageProvider = (Int) -> FrameImage?

    /// Both dense metrics from ONE walk over the frame pairs, with the frames fetched
    /// on demand rather than held.
    ///
    /// Why this exists: the array forms need every frame's luma resident at once —
    /// `4 × width × height` bytes per frame — for the whole scoring pass. On a
    /// 14-frame capture at registration scale that is tens of megabytes standing on
    /// top of a pipeline that is already near its device ceiling, and it grows
    /// linearly with frame count exactly when the rest of the pipeline is worst off.
    /// The pair walk only ever needs TWO frames, so a caller that can rebuild a
    /// frame's luma cheaply can hand over a provider and hold two instead of N.
    ///
    /// Scoring both metrics together (rather than calling the two streaming entry
    /// points in turn) halves the provider traffic, which is the whole cost of the
    /// trade. Results are identical to the array forms: the same pairs in the same
    /// order, and `seamStep`'s pooled sample cap fills in the same sequence.
    ///
    /// - Parameters:
    ///   - masks: seam ownership masks, parallel to `maps`. `nil` (or a short array)
    ///     simply means fewer pairs contribute a seam reading. They ALSO weight the
    ///     dense pair statistics onto the compositor's blend region — see
    ///     `overlapAgreement` — unless `blendWeighted` is turned off.
    ///   - imageCount: how many frames `image` can supply.
    ///   - image: the provider. Called at most once per frame per pair-row.
    ///   - blendWeighted: restrict the dense metrics to the compositor's blend region
    ///     (see `overlapAgreement`). **Defaults to `false`** — measured on the real
    ///     capture it makes the deghost path's clean reading WORSE, for a structural
    ///     reason recorded in `overlapAgreement`. Opt in deliberately.
    ///   - blendSharpness: how tightly the weight follows the ownership crossing.
    ///     See `blendMixing`.
    public static func score(maps: [FrameMap?],
                             masks: [OwnershipMask?],
                             imageCount: Int,
                             image: FrameImageProvider,
                             stride: Int = 2,
                             minSamples: Int = 64,
                             minMutualCoverage: Double = 0.20,
                             maskToMapScale: Double = 1,
                             blendWeighted: Bool = false,
                             blendSharpness: Double = 1,
                             minBlendCoverage: Double = defaultMinBlendCoverage) -> (overlap: OverlapReport, seam: SeamReport) {
        scorePairs(maps: maps, masks: masks, imageCount: imageCount, image: image,
                   stride: stride, minSamples: minSamples, minMutualCoverage: minMutualCoverage,
                   maskToMapScale: maskToMapScale, wantOverlap: true, wantSeam: true,
                   blendWeighted: blendWeighted, blendSharpness: blendSharpness,
                   minBlendCoverage: minBlendCoverage)
    }

    /// The one pair walk every dense metric goes through.
    ///
    /// Frame `i` is fetched once per pair-ROW and held for that row's inner loop, so
    /// the resident set is two frames regardless of how many there are.
    private static func scorePairs(maps: [FrameMap?],
                                   masks: [OwnershipMask?]?,
                                   imageCount: Int,
                                   image: FrameImageProvider,
                                   stride: Int,
                                   minSamples: Int,
                                   minMutualCoverage: Double,
                                   maskToMapScale: Double,
                                   wantOverlap: Bool,
                                   wantSeam: Bool,
                                   blendWeighted: Bool,
                                   blendSharpness: Double,
                                   minBlendCoverage: Double) -> (overlap: OverlapReport, seam: SeamReport) {
        let n = Swift.min(maps.count, imageCount)
        guard n >= 2 else { return (OverlapReport(), SeamReport()) }
        // The seam metric additionally needs a mask per frame; a short (or absent)
        // mask array narrows only that half.
        let seamMasks = masks ?? []
        let nSeam = wantSeam ? Swift.min(n, seamMasks.count) : 0
        // The dense metrics consult the SAME masks to restrict themselves to the
        // compositor's blend region. A short array narrows only the pairs it reaches.
        let nBlend = (wantOverlap && blendWeighted) ? Swift.min(n, seamMasks.count) : 0
        let sharp = blendSharpness.isFinite && blendSharpness > 0 ? blendSharpness : 1
        let blendFrac = minBlendCoverage.isFinite ? Swift.min(Swift.max(minBlendCoverage, 0), 1) : 0
        let baseStride = Swift.max(1, stride)
        let floor = Swift.max(1, minSamples)
        let coverFrac = minMutualCoverage.isFinite ? Swift.min(Swift.max(minMutualCoverage, 0), 1) : 0
        let mScale = maskToMapScale.isFinite && maskToMapScale > 0 ? maskToMapScale : 1

        // Each frame's own valid footprint, in map cells — the denominator of
        // "mutual coverage". Counted once per frame, not once per pair.
        var footprint = [Int](repeating: 0, count: n)
        if wantOverlap && coverFrac > 0 {
            for i in 0..<n {
                guard let m = maps[i], isUsable(m) else { continue }
                var c = 0
                m.xmap.withUnsafeBufferPointer { xp in
                m.ymap.withUnsafeBufferPointer { yp in
                    guard let x = xp.baseAddress, let y = yp.baseAddress else { return }
                    for k in 0..<(m.mapW * m.mapH) where x[k] >= 0 && y[k] >= 0 { c += 1 }
                }}
                footprint[i] = c
            }
        }

        var agreements: [Double] = []
        var ghosts: [Double] = []
        agreements.reserveCapacity(n * (n - 1) / 2)
        ghosts.reserveCapacity(n * (n - 1) / 2)
        var steps: [Double] = []
        steps.reserveCapacity(wantSeam ? maxSeamSamples : 0)

        // Reused across pairs so the sampling loop allocates nothing per sample.
        var a: [Float] = [], b: [Float] = [], ga: [Float] = [], gb: [Float] = []
        var mix: [Float] = []
        a.reserveCapacity(maxSamplesPerPair); b.reserveCapacity(maxSamplesPerPair)
        ga.reserveCapacity(maxSamplesPerPair); gb.reserveCapacity(maxSamplesPerPair)
        mix.reserveCapacity(nBlend > 0 ? maxSamplesPerPair : 0)
        var weightedPairs = 0

        for i in 0..<n {
            guard let mi = maps[i], isUsable(mi) else { continue }
            // Cheap rejections BEFORE the provider is asked for pixels: a row with no
            // partner left to pair with must not pay for a decode.
            let ki: OwnershipMask? = i < nSeam ? seamMasks[i] : nil
            let seamRowOpen = ki.map(isUsable) == true && steps.count < maxSeamSamples
            guard wantOverlap || seamRowOpen else { continue }
            let bi: OwnershipMask? = i < nBlend ? seamMasks[i] : nil

            // The row frame, fetched at most once and only if some pair in the row
            // survives the geometry gate. See `surveyPair` for why that matters.
            var rowImage: FrameImage?
            var rowAsked = false
            func frameI() -> FrameImage? {
                if !rowAsked {
                    rowAsked = true
                    if let img = image(i), isUsable(img) { rowImage = img }
                }
                return rowImage
            }

            for j in (i + 1)..<n {
                guard let mj = maps[j], isUsable(mj) else { continue }
                let kj: OwnershipMask? = j < nSeam ? seamMasks[j] : nil
                var wantSeamPair = seamRowOpen && kj.map(isUsable) == true
                    && steps.count < maxSeamSamples
                // Mask-only: a pair whose ownership never changes hands has no seam to
                // measure, and must not pay two frame rebuilds to find that out.
                if wantSeamPair, let ka = ki, let kb = kj {
                    wantSeamPair = ownershipChangesHands(ka, kb)
                }
                let box = canvasOverlap(mi, mj)
                guard wantSeamPair || (wantOverlap && box != nil) else { continue }
                let bj: OwnershipMask? = j < nBlend ? seamMasks[j] : nil

                // GEOMETRY PRE-GATE, before a single pixel is asked for.
                //
                // Mutual coverage is a property of the maps alone, so the pair that
                // shares nothing but a bounding-box corner — three quarters of them on
                // a real grid capture — can be rejected without materialising a frame.
                // That is not a micro-optimisation: on a streamed provider each
                // rejected pair costs a full `CGImage` draw, and a 14-frame capture has
                // 91 pairs of which ~20 are evidence. Measured on device, the scoring
                // pass was 8995 ms.
                //
                // The survey counts a cell as shared when both maps carry a
                // NON-NEGATIVE source coordinate, which is a strict superset of the
                // sampler's test (that also requires the coordinate to be inside the
                // source image — on a rotational warp ~25% of the sign-valid cells of
                // a rectangular map bounding box are not). So this can only admit pairs
                // the exact test would; the exact test is applied below, on the counts
                // the sampler itself returns, and it is what decides the pair. Gating on
                // the survey alone would quietly loosen `minMutualCoverage`, because
                // the denominator — the per-frame footprint — is counted the loose way.
                var plan: (box: CanvasBox, stride: Int, band: MixingBand?)? = nil
                if wantOverlap, let box {
                    // Only weight when BOTH frames brought an ownership field. A pair
                    // that mixes a weighted and an unweighted reading into the same
                    // percentile would be comparing two different statistics.
                    var band: MixingBand? = nil
                    if let ba = bi, let bb = bj, isUsable(ba), isUsable(bb) {
                        band = MixingBand(a: ba, b: bb, invScale: 1 / mScale, sharpness: sharp)
                    }
                    var possible = true
                    var bandCells = 0
                    if coverFrac > 0 || band != nil {
                        let survey = surveyPair(mi, mj, box: box, stride: baseStride, band: band)
                        bandCells = survey.band
                        if coverFrac > 0 {
                            let smaller = Swift.min(footprint[i], footprint[j])
                            let shared = Double(survey.overlap) * Double(baseStride) * Double(baseStride)
                            possible = smaller > 0 && shared >= coverFrac * Double(smaller)
                        }
                        if possible && band != nil { possible = bandCells >= floor }
                    }
                    if possible {
                        // Widen the stride when there is more to sample than the
                        // estimator can use: past ~20k samples more buys nothing but
                        // time. Unweighted, the box area bounds that; weighted, only
                        // the band cells are collected, so those are the budget.
                        var s = baseStride
                        if let _ = band {
                            if bandCells > maxSamplesPerPair {
                                let need = (Double(bandCells) / Double(maxSamplesPerPair)).squareRoot()
                                s = Swift.max(s, Int((Double(baseStride) * need).rounded(.up)))
                            }
                        } else {
                            let area = (box.x1 - box.x0) * (box.y1 - box.y0)
                            if area / (s * s) > maxSamplesPerPair {
                                let need = (Double(area) / Double(maxSamplesPerPair)).squareRoot()
                                s = Swift.max(s, Int(need.rounded(.up)))
                            }
                        }
                        plan = (box, s, band)
                    }
                }
                guard wantSeamPair || plan != nil else { continue }
                guard let ii = frameI() else { break }
                guard let ij = image(j), isUsable(ij) else { continue }

                if let plan {
                    let overlapCells = collectPairSamples(mi, ii, mj, ij, box: plan.box,
                                                          stride: plan.stride, band: plan.band,
                                                          a: &a, b: &b, ga: &ga, gb: &gb, w: &mix)
                    // Mutual coverage is a property of the GEOMETRY, so it counts the
                    // cells the two footprints share — not the ones that survived the
                    // blend weighting, which are a band inside them. Both counts are at
                    // stride `s`, so scale back to whole cells before comparing with the
                    // (stride-1) footprints.
                    var admissible = a.count >= floor
                    if admissible && coverFrac > 0 {
                        let smaller = Swift.min(footprint[i], footprint[j])
                        let shared = Double(overlapCells) * Double(plan.stride) * Double(plan.stride)
                        admissible = smaller > 0 && shared >= coverFrac * Double(smaller)
                    }
                    // A blend region too small to be evidence ABOUT THE BLEND. Mutual
                    // coverage cannot stand in for it: two frames can share a large
                    // footprint and still meet along a seam only a few dozen pixels
                    // long, and a correlation over that is noise — which, since the
                    // headline is a tail statistic, is exactly the number the user would
                    // see. Expressed as a fraction of the shared cells, so it does not
                    // depend on the canvas scale or the stride.
                    if admissible, plan.band != nil, blendFrac > 0 {
                        admissible = overlapCells > 0
                            && Double(a.count) >= blendFrac * Double(overlapCells)
                    }
                    if admissible {
                        agreements.append(zncc(a, b, weights: mix))
                        ghosts.append(gradientDecorrelation(ga, gb, weights: mix))
                        if plan.band != nil { weightedPairs += 1 }
                    }
                }

                if wantSeamPair, let ka = ki, let kb = kj {
                    collectSeamSteps(maskA: ka, mapA: mi, imageA: ii,
                                     maskB: kb, mapB: mj, imageB: ij,
                                     maskToMapScale: mScale, into: &steps)
                }
            }
        }

        var overlap = OverlapReport()
        if !agreements.isEmpty {
            let sortedA = agreements.sorted()
            let sortedG = ghosts.sorted()
            overlap = OverlapReport(agreementP10: percentile(sortedA, 0.10),
                                    agreementMedian: percentile(sortedA, 0.50),
                                    // Tail, mirroring agreement's p10: a single ghosted
                                    // pair is what a viewer sees, but one outlier out of
                                    // a hundred pairs should not read as total failure.
                                    ghostEnergy: percentile(sortedG, 0.90),
                                    pairCount: agreements.count,
                                    blendWeighted: weightedPairs == agreements.count)
        }
        var seam = SeamReport()
        if !steps.isEmpty {
            let sorted = steps.sorted()
            seam = SeamReport(stepP95: percentile(sorted, 0.95),
                              stepMedian: percentile(sorted, 0.50),
                              sampleCount: sorted.count)
        }
        return (overlap, seam)
    }

    /// Deterministic hold-out partition for correspondence sets.
    ///
    /// The mesh warp is FITTED to the inlier correspondences, so measuring the
    /// post-mesh residual at those same points is optimistically biased by
    /// construction. Callers exclude the `true` entries from the mesh fit and
    /// report residuals only over them.
    ///
    /// Must be a pure function of `(count, fraction)` — no RNG — so a stitch is
    /// reproducible and the corpus can assert identical scores across runs.
    public static func heldOutMask(count: Int, fraction: Double = 0.2) -> [Bool] {
        guard count > 0 else { return [] }
        guard fraction.isFinite, fraction > 0 else { return [Bool](repeating: false, count: count) }
        if fraction >= 1 { return [Bool](repeating: true, count: count) }

        // Exact target count, then evenly spaced slots — a plain "every k-th"
        // rule cannot hit fractions that are not 1/k, and a contiguous block
        // would hold out one spatial region of the panorama instead of a sample
        // of all of it.
        let target = Swift.min(count, Int((Double(count) * fraction).rounded()))
        guard target > 0 else { return [Bool](repeating: false, count: count) }

        var mask = [Bool](repeating: false, count: count)
        let step = Double(count) / Double(target)
        for t in 0..<target {
            let idx = Swift.min(count - 1, Int(((Double(t) + 0.5) * step).rounded(.down)))
            mask[idx] = true
        }
        return mask
    }

    /// p50 / p90 / max of a residual sample set. Non-finite values are dropped.
    public static func residualStats(_ values: [Float]) -> ResidualReport {
        var finite: [Double] = []
        finite.reserveCapacity(values.count)
        for v in values where v.isFinite { finite.append(Double(v)) }
        guard !finite.isEmpty else { return ResidualReport() }
        finite.sort()
        return ResidualReport(p50: percentile(finite, 0.50),
                              p90: percentile(finite, 0.90),
                              max: finite[finite.count - 1],
                              count: finite.count)
    }

    /// Fraction of the canvas covered by at least one source footprint.
    /// Rasterised on a coarse grid — this is a completeness check, not an
    /// exact area, so a few hundred cells across is ample.
    ///
    /// **Informational**: measured and regression-gated, but it does not drive the
    /// user-facing grade. Read `PanoQuality.coverageGrades` before using this number
    /// as "how much of the panorama is missing" — `footprints` are per-frame BOUNDING
    /// BOXES, and on a curved projection the canvas is itself the bounding box of
    /// curved footprints, so both halves of the fraction are approximations in the
    /// flattering direction. Measured against the maps' real validity on the 14-frame
    /// Kitchen capture: 0.913 here, 0.814 actually painted.
    public static func coverage(footprints: [(x: Int, y: Int, w: Int, h: Int)],
                                canvasW: Int, canvasH: Int,
                                gridLongSide: Int = 256) -> Double {
        guard canvasW > 0, canvasH > 0, !footprints.isEmpty else { return 0 }
        let long = Swift.max(1, Swift.min(gridLongSide, Swift.max(canvasW, canvasH)))
        let cellsX: Int, cellsY: Int
        if canvasW >= canvasH {
            cellsX = long
            cellsY = Swift.max(1, Int((Double(long) * Double(canvasH) / Double(canvasW)).rounded()))
        } else {
            cellsY = long
            cellsX = Swift.max(1, Int((Double(long) * Double(canvasW) / Double(canvasH)).rounded()))
        }

        var grid = [Bool](repeating: false, count: cellsX * cellsY)
        let sx = Double(cellsX) / Double(canvasW)
        let sy = Double(cellsY) / Double(canvasH)
        for f in footprints {
            let x0 = Swift.max(0, f.x), y0 = Swift.max(0, f.y)
            let x1 = Swift.min(canvasW, f.x + Swift.max(0, f.w))
            let y1 = Swift.min(canvasH, f.y + Swift.max(0, f.h))
            guard x1 > x0, y1 > y0 else { continue }
            let cx0 = Swift.max(0, Int((Double(x0) * sx).rounded(.down)))
            let cx1 = Swift.min(cellsX - 1, Int((Double(x1) * sx).rounded(.up)) - 1)
            let cy0 = Swift.max(0, Int((Double(y0) * sy).rounded(.down)))
            let cy1 = Swift.min(cellsY - 1, Int((Double(y1) * sy).rounded(.up)) - 1)
            guard cx1 >= cx0, cy1 >= cy0 else { continue }
            for cy in cy0...cy1 {
                let row = cy * cellsX
                for cx in cx0...cx1 { grid[row + cx] = true }
            }
        }

        var covered = 0
        for c in grid where c { covered += 1 }
        return Double(covered) / Double(cellsX * cellsY)
    }

    // MARK: - Which signals are trusted to grade

    /// Whether `ghostEnergy` may drive the user-facing `grade`. **OFF.**
    ///
    /// Flip to `true` to re-enable — that is the whole change; the thresholds
    /// (`ghostEnergyWarn` / `ghostEnergySevere`), the measurement, the corpus gate
    /// and the `.ghosting` warning copy are all still here and still tested.
    ///
    /// WHY IT IS OFF. The metric cannot discriminate at all on real photographs, and
    /// this is a property of what it measures, not of where the thresholds sit:
    ///
    ///  * It is `1 − ZNCC` of two gradient-MAGNITUDE fields. The correlation length of
    ///    a gradient-magnitude field on fine texture is about one pixel, so it
    ///    decorrelates at sub-pixel residual — which every pair of real photographs of
    ///    a three-dimensional room has (parallax, independent sensor noise, rolling
    ///    shutter, AE/AWB drift).
    ///  * On the clean 14-frame Kitchen capture it tracks TEXTURE, not defects: pairs
    ///    whose overlap has median gradient ≈1 luma/px read 0.18–0.23; pairs at
    ///    ≈5–11 luma/px read 0.75–1.01.
    ///  * Gating to strong edges makes it WORSE (0.42 → 0.63 at a 4-luma gate), which
    ///    rules out "it is noise on flat content".
    ///  * Restricting the samples to the compositor's blend region moves it ~1 %
    ///    (0.829 → 0.823 centrality, 0.820 seam masks), so it is not concentrated
    ///    outside the seam either.
    ///  * DECISIVE: clean-real per-pair spans **0.16…0.86** while the synthetic rig's
    ///    8 px INJECTED doubling spans **0.58…0.90**. The distributions OVERLAP, so no
    ///    threshold separates a clean panorama from a plainly defective one, and
    ///    re-cutting 0.35/0.60 would be arithmetic on a metric that cannot answer the
    ///    question. It needs a contrast- or displacement-relative normalisation (as
    ///    `seamStep` got), not a new number.
    ///
    /// `RealPanoramaCalibrationTests.ghostEnergyStillCondemnsThisCleanPanorama` holds
    /// the measurement and fails loudly the day the two distributions separate.
    public static let ghostEnergyGrades = false

    /// Whether `overlapAgreementP10` may drive the user-facing `grade`. **OFF.**
    /// Flip to `true` to re-enable; everything else is retained.
    ///
    /// WHY IT IS OFF. Separately marginal rather than structurally broken: the clean
    /// Kitchen capture measures 0.686 end to end against a 0.70 SEVERE threshold, so
    /// the shipping value of a visually clean panorama sits on the wrong side of the
    /// band that condemns it outright — and on its AR-capture registration, where only
    /// angular neighbours are matched, the same clean frames read **0.333**. The
    /// margin it does have is thin in the other
    /// direction too — clean 0.775 against a worst injected-64 px reading of 0.694 is
    /// a separation of 0.081, because dense NCC over a whole overlap is dominated by
    /// coarse scene structure (dark cabinets against a bright ceiling stay correlated
    /// under a shift). A tail statistic with 0.08 of headroom is not a gate.
    ///
    /// Re-enabling wants either the seam-weighted sampling (which separates 0.78 →
    /// 0.17 on the same defect — see `overlapAgreement`) made the default and
    /// re-calibrated, or the p10 replaced by a statistic that is not saturated by
    /// coarse structure.
    public static let overlapAgreementGrades = false

    /// Whether `coverage` may drive the user-facing `grade`. **OFF.**
    /// Flip to `true` to re-enable; the threshold and the `.coverageGap` warning are
    /// retained.
    ///
    /// WHY IT IS OFF. It does not measure "gaps in the capture". It measures the
    /// fraction of a BOUNDING BOX covered by a union of other BOUNDING BOXES, and both
    /// halves of that are wrong for the question:
    ///
    ///  * DENOMINATOR — an equirectangular canvas is the bounding box of curved
    ///    footprints. A projection bows each rectangular frame, so the canvas corners
    ///    are empty by construction on a capture with no gaps whatever. Measured on
    ///    the complete 14-frame Kitchen set: 0.913 reported on the quality canvas,
    ///    0.894 end to end, 0.753 on the AR-capture path — all below the 0.90 warning,
    ///    and 0.753 is inside the SEVERE band, on a capture missing nothing but one
    ///    frame the registrar could not place (which `framesDropped` already reports).
    ///  * NUMERATOR — `Stitcher` can only hand over per-frame footprint RECTANGLES, so
    ///    the union over-counts canvas no frame actually paints. Rasterising the maps'
    ///    own validity on the same set gives 0.814 against the 0.913 reported: the
    ///    error is ~0.10, wider than the entire 0.90…1.0 warning band, and it flatters.
    ///  * DECISIVE — it does not respond to the defect it names. Removing each of the
    ///    14 frames in turn moves the reported number by −0.055…**+0.032** (it goes UP
    ///    for one frame, because the canvas shrinks with it), against a structural
    ///    deficit of 0.087. Ten of the fourteen move it by less than 0.008. No
    ///    threshold separates "complete capture" from "a shot is missing".
    ///
    /// Re-enabling needs the MEASUREMENT fixed first, and that is not a change in this
    /// file: `Stitcher` must hand over the maps' real validity instead of footprint
    /// rects, and the fraction must be taken over the DELIVERED image. Then re-cut the
    /// threshold on the resulting distribution, per projection.
    /// `RealPanoramaCalibrationTests.coverageMeasuresCanvasGeometry` holds the numbers.
    public static let coverageGrades = false

    /// `ghostEnergy`'s retained bands — see `ghostEnergyGrades` for why they are not
    /// currently applied. Kept public so re-enabling is one flag rather than a
    /// re-derivation, and so the calibration suite can assert what a defect WOULD have
    /// scored against.
    public static let ghostEnergyWarn = 0.35
    public static let ghostEnergySevere = 0.60
    /// `overlapAgreementP10`'s retained bands (lower is worse). See
    /// `overlapAgreementGrades`.
    public static let agreementWarn = 0.85
    public static let agreementSevere = 0.70
    /// `coverage`'s retained band (lower is worse); the severe split is on the GAP,
    /// in `StitchQuality.Warning.coverageGap.severity`. See `coverageGrades`.
    public static let coverageWarn = 0.90

    // MARK: - Verdict

    /// Derive `grade` and `warnings` from the measured fields of `q`, returning a
    /// completed value. Pure, so the thresholds are unit-testable in isolation.
    ///
    /// Grade is driven by the signals that demonstrably discriminate on real
    /// captures: `framesDropped`, `projectionFellBack`, the held-out `residualP90`,
    /// and the renormalised `seamStepP95`. `ghostEnergy`, `overlapAgreementP10` and
    /// `coverage` are measured, reported and regression-gated in the corpus, but are
    /// NOT trusted to grade — see `ghostEnergyGrades`, `overlapAgreementGrades` and
    /// `coverageGrades` for the measurements behind each, and note that while a
    /// signal is off it also emits no warning: a grade with nothing to show for it,
    /// or a warning on a clean panorama, are the two failures this gate must not have.
    ///
    /// Thresholds (documented here because the corpus baselines depend on them):
    ///   - misalignment: held-out residual p90 ≥ 8 canvas px is visible shear;
    ///     ≥ 16 px is severe. De-weighted when `residualSampleCount` < 30.
    ///   - ghosting (RETAINED, NOT APPLIED): `ghostEnergy` ≥ 0.35 notable, ≥ 0.60
    ///     severe. Calibrated on 14 real capture frames (`QualityCalibrationTests`)
    ///     resampled through exact ground-truth geometry, so "aligned" means aligned
    ///     rather than "aligned as well as the registrar managed" (min…max over the
    ///     frames):
    ///       0 px displacement  → 0.016…0.122 (0.232 on a hand-picked flattest patch)
    ///       1 px               → 0.161…0.378 (median 0.272)
    ///       3 px               → 0.356…0.903 (median 0.552)
    ///       6 px               → 0.594…0.891 (median 0.712)
    ///     0.35 clears every clean measurement ON THAT RIG with ~3× margin while
    ///     firing by 3 px of systematic doubling; 0.60 is where the median lands at
    ///     ~4 px. What the rig cannot see is that two genuinely different photographs
    ///     of a real room read 0.16…0.86 while aligned exactly, which is why the band
    ///     is retained but no longer applied.
    ///   - agreement (RETAINED, NOT APPLIED): `overlapAgreementP10` ≤ 0.85 notable,
    ///     ≤ 0.70 severe. Clean synthetic pairs measure 0.998; the clean REAL capture
    ///     measures 0.686 end to end, which is why this no longer votes. NOTE the p10
    ///     is taken over pairs with real mutual coverage (see `overlapAgreement`);
    ///     before that gate the tail was dominated by pairs that merely shared a
    ///     canvas bounding box.
    ///   - exposure: `seamStepP95` ≥ 1.3 notable, ≥ 3.5 severe — a CONTRAST-RELATIVE
    ///     ratio, not luma (see `SeamReport.stepP95`). Calibrated on the same 14 real
    ///     capture frames as `ghostEnergy`, with exact ground-truth geometry and a
    ///     known exposure offset injected into one frame (min…max over the frames):
    ///       0 luma → 0.200…0.653   (flattest-patch rig: 0.176…0.656)
    ///       1 luma → 0.402…0.734
    ///       2 luma → 0.415…1.033
    ///       3 luma → 0.428…1.434  (median 1.358)
    ///       5 luma → 0.454…2.288  (median 2.153)
    ///       8 luma → 0.501…3.617  (median 3.365)
    ///      20 luma → 0.755…8.962  (median 8.358)
    ///     1.3 is twice the measured clean ceiling and lands at ~3 luma on typical
    ///     content — the same defect the old absolute threshold aimed at, but now with
    ///     a zero point that is actually zero. 3.5 lands at ~8–9 luma, where the old
    ///     metric drew its own second band. The spread at each offset is the contrast
    ///     masking working as designed: on the busiest frame in the set even 20 luma
    ///     stays under the warning, because there a 20-luma step genuinely cannot be
    ///     seen. The old absolute form could not be thresholded at all — with zero
    ///     exposure difference it floored at p95 24.9 / median 7.9 luma against a
    ///     3-luma threshold, so the entire clean distribution warned.
    ///   - completeness: any dropped frame warns; ≥ 25% dropped is severe.
    ///     `coverage` < 0.9 (RETAINED, NOT APPLIED — see `coverageGrades`).
    ///   - projection fallback is always at least `.fair`.
    ///
    /// Grade is the worst signal, not an average: one severe defect makes the
    /// panorama unusable regardless of how good the rest is.
    public static func grade(_ q: StitchQuality) -> StitchQuality {
        var out = q
        var warnings: [StitchQuality.Warning] = []
        var grade = StitchQuality.Grade.excellent

        // Geometry. Only a real held-out set gets a vote; a thin one is de-weighted
        // by one grade step rather than ignored, because a 12-point p90 of 20 px is
        // still evidence, just noisy evidence.
        let p90 = q.residualP90.isFinite ? q.residualP90 : 0
        if q.residualSampleCount > 0 && p90 >= 8 {
            warnings.append(.misalignment(pixels: p90))
            let full: StitchQuality.Grade = p90 >= 16 ? .poor : .fair
            grade = worse(grade, q.residualSampleCount >= 30 ? full : softened(full))
        }

        // Ghosting — INFORMATIONAL. Measured, reported, and regression-gated in the
        // corpus; it does not vote here and emits no `.ghosting` warning, because on
        // real photographs its clean and defective distributions overlap. The bands
        // below (and `StitchQuality.Warning.ghosting.severity`, which splits at the
        // same 0.60) are retained for the day it is renormalised — keep them in step.
        // See `ghostEnergyGrades` for the measurements.
        let ghost = q.ghostEnergy.isFinite ? q.ghostEnergy : 0
        if ghostEnergyGrades, ghost >= ghostEnergyWarn {
            warnings.append(.ghosting(energy: ghost))
            grade = worse(grade, ghost >= ghostEnergySevere ? .poor : .fair)
        }

        // Photometric agreement — INFORMATIONAL, for now. This is the metric a fitted
        // mesh cannot flatter, so when it does vote it must be able to speak for
        // itself: grading `.poor` on agreement while emitting no warning would leave
        // the UI with a verdict and nothing to show for it. It is off because the
        // clean real capture reads 0.686 against its own 0.70 severe band — see
        // `overlapAgreementGrades`.
        let p10 = q.overlapAgreementP10.isFinite ? q.overlapAgreementP10 : 1
        if overlapAgreementGrades, p10 <= agreementWarn {
            warnings.append(.lowAgreement(ncc: p10))
            grade = worse(grade, p10 <= agreementSevere ? .poor : .fair)
        }

        // Exposure / white-balance banding. The 3.5 split below and
        // `StitchQuality.Warning.exposureStep.severity` are the same number on the
        // same contrast-relative scale — keep them in step, or a stitch reports a
        // severity its grade does not justify.
        let step = q.seamStepP95.isFinite ? q.seamStepP95 : 0
        if step >= 1.3 {
            warnings.append(.exposureStep(ratio: step))
            // Below 3.5 this is advisory: a step you can find if you look for it,
            // not one that ruins the panorama.
            grade = worse(grade, step >= 3.5 ? .fair : .good)
        }

        // Completeness.
        let dropped = Swift.max(0, q.framesSupplied - q.framesUsed)
        if dropped > 0 && q.framesSupplied > 0 {
            let w = StitchQuality.Warning.framesDropped(dropped: dropped, supplied: q.framesSupplied)
            warnings.append(w)
            grade = worse(grade, w.severity >= 2 ? .poor : .fair)
        }

        // Coverage — INFORMATIONAL. Same treatment and the same reason: it is measured,
        // reported and regression-gated, but it is a fraction of one bounding box
        // covered by a union of others, so on a curved canvas it reads below its own
        // warning on captures with no gaps and does not move for the defect it names.
        // See `coverageGrades`.
        let cov = q.coverage.isFinite ? q.coverage : 1
        if coverageGrades, cov < coverageWarn {
            let gap = Swift.max(0, 1 - cov)
            let w = StitchQuality.Warning.coverageGap(fraction: gap)
            warnings.append(w)
            grade = worse(grade, w.severity >= 2 ? .poor : .fair)
        }

        // Projection fallback: documented as "always at least .fair", so it floors
        // the grade rather than following its severity-2 ranking to .poor.
        if q.projectionActual != q.projectionRequested {
            warnings.append(.projectionFellBack(requested: q.projectionRequested,
                                                actual: q.projectionActual))
            grade = worse(grade, .fair)
        }

        // Most severe first; ties broken by declaration order so the list is
        // deterministic (Swift's sort is not stable).
        warnings.sort { l, r in
            if l.severity != r.severity { return l.severity > r.severity }
            return ordinal(l) < ordinal(r)
        }

        out.grade = grade
        out.warnings = warnings
        return out
    }

    // MARK: - Grade helpers

    private static func rank(_ g: StitchQuality.Grade) -> Int {
        switch g {
        case .excellent: return 0
        case .good: return 1
        case .fair: return 2
        case .poor: return 3
        }
    }

    private static func worse(_ a: StitchQuality.Grade, _ b: StitchQuality.Grade) -> StitchQuality.Grade {
        rank(a) >= rank(b) ? a : b
    }

    /// One grade step gentler — used to de-weight a thin held-out residual set.
    private static func softened(_ g: StitchQuality.Grade) -> StitchQuality.Grade {
        switch g {
        case .poor: return .fair
        case .fair: return .good
        case .good, .excellent: return .excellent
        }
    }

    private static func ordinal(_ w: StitchQuality.Warning) -> Int {
        switch w {
        case .framesDropped: return 0
        case .projectionFellBack: return 1
        case .misalignment: return 2
        case .ghosting: return 3
        case .lowAgreement: return 4
        case .exposureStep: return 5
        case .coverageGap: return 6
        }
    }

    // MARK: - Statistics helpers

    /// Linear-interpolated percentile of an already-sorted ascending array.
    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        if sorted.count == 1 { return sorted[0] }
        let pos = Swift.min(Swift.max(p, 0), 1) * Double(sorted.count - 1)
        let lo = Int(pos.rounded(.down))
        let hi = Swift.min(lo + 1, sorted.count - 1)
        let f = pos - Double(lo)
        return sorted[lo] + (sorted[hi] - sorted[lo]) * f
    }

    /// Zero-mean normalised cross-correlation, in −1…1. Two flat patches agree
    /// trivially (1); one flat against one textured is genuine disagreement (0).
    private static func zncc(_ a: [Float], _ b: [Float]) -> Double {
        let n = a.count
        guard n > 1, b.count == n else { return 1 }
        let ca = vDSP.add(-vDSP.mean(a), a)
        let cb = vDSP.add(-vDSP.mean(b), b)
        let sa = vDSP.sumOfSquares(ca)
        let sb = vDSP.sumOfSquares(cb)
        let eps = flatVarianceEpsilon * Float(n)
        if sa <= eps && sb <= eps { return 1 }
        if sa <= eps || sb <= eps { return 0 }
        let r = Double(vDSP.dot(ca, cb)) / (Double(sa).squareRoot() * Double(sb).squareRoot())
        guard r.isFinite else { return 0 }
        return Swift.min(1, Swift.max(-1, r))
    }

    /// `1 − ZNCC(ga, gb)` — 0 when the two frames' edge structure coincides, 1 when
    /// it is uncorrelated. Blind to a constant brightness offset (which has no
    /// gradient), and — the reason it is a correlation rather than a difference —
    /// blind to the overall gradient ATTENUATION that bilinear resampling applies
    /// as a function of subpixel phase.
    ///
    /// That attenuation is what made the previous absolute form
    /// (`Σ|ga−gb| / Σ(ga+gb)`) unusable: it counts a difference the alignment can
    /// do nothing about, so its zero point sat at 0.13–0.25 on real photographs
    /// that were aligned exactly. Correlation divides that factor out, leaving only
    /// the displacement of edges — which is what ghosting actually is.
    ///
    /// Sample-weighted ZNCC. An empty `weights` is the unweighted form above; a
    /// weight of 0 excludes a sample entirely, so this is a superset of "restrict to
    /// a region" with a soft boundary instead of a hard one.
    ///
    /// Accumulated sequentially in `Double` rather than through vDSP because the
    /// corpus asserts bit-identical scores across runs and a weighted reduction has
    /// no vectorised form with a fixed summation order here.
    private static func zncc(_ a: [Float], _ b: [Float], weights: [Float]) -> Double {
        let n = a.count
        guard n > 1, b.count == n else { return 1 }
        if weights.isEmpty { return zncc(a, b) }
        guard weights.count == n else { return 1 }
        var sw = 0.0, sa = 0.0, sb = 0.0
        for k in 0..<n {
            let w = Double(weights[k])
            sw += w; sa += w * Double(a[k]); sb += w * Double(b[k])
        }
        guard sw > 0 else { return 1 }
        let ma = sa / sw, mb = sb / sw
        var vaa = 0.0, vbb = 0.0, vab = 0.0
        for k in 0..<n {
            let w = Double(weights[k])
            let pa = Double(a[k]) - ma, pb = Double(b[k]) - mb
            vaa += w * pa * pa; vbb += w * pb * pb; vab += w * pa * pb
        }
        let eps = Double(flatVarianceEpsilon) * sw
        if vaa <= eps && vbb <= eps { return 1 }
        if vaa <= eps || vbb <= eps { return 0 }
        let r = vab / (vaa.squareRoot() * vbb.squareRoot())
        guard r.isFinite else { return 0 }
        return Swift.min(1, Swift.max(-1, r))
    }

    /// Anti-correlated gradients (`r < 0`) clamp to 1 rather than running to 2:
    /// "worse than uncorrelated" is not a meaningful degree of ghosting, and the
    /// field is documented as 0…1.
    private static func gradientDecorrelation(_ ga: [Float], _ gb: [Float],
                                              weights: [Float] = []) -> Double {
        guard !ga.isEmpty, ga.count == gb.count else { return 0 }
        // `zncc` already returns 1 for two flat fields (no edges anywhere, so no
        // ghosting is possible) and 0 for one flat against one textured (edges in
        // only one frame — total disagreement), which map to 0 and 1 here.
        return Swift.min(1, Swift.max(0, 1 - zncc(ga, gb, weights: weights)))
    }

    // MARK: - Sampling helpers

    private struct CanvasBox { var x0: Int; var y0: Int; var x1: Int; var y1: Int }

    private static func isUsable(_ m: FrameMap) -> Bool {
        m.mapW > 0 && m.mapH > 0 && m.xmap.count >= m.mapW * m.mapH && m.ymap.count >= m.mapW * m.mapH
    }

    private static func isUsable(_ i: FrameImage) -> Bool {
        i.width > 1 && i.height > 1 && i.luma.count >= i.width * i.height
    }

    private static func isUsable(_ k: OwnershipMask) -> Bool {
        k.width > 0 && k.height > 0 && k.bytes.count >= k.width * k.height
    }

    /// Canvas rectangle (half-open) where both maps have cells.
    private static func canvasOverlap(_ a: FrameMap, _ b: FrameMap) -> CanvasBox? {
        let x0 = Swift.max(a.cornerX, b.cornerX)
        let y0 = Swift.max(a.cornerY, b.cornerY)
        let x1 = Swift.min(a.cornerX + a.mapW, b.cornerX + b.mapW)
        let y1 = Swift.min(a.cornerY + a.mapH, b.cornerY + b.mapH)
        guard x1 > x0, y1 > y0 else { return nil }
        return CanvasBox(x0: x0, y0: y0, x1: x1, y1: y1)
    }

    @inline(__always)
    private static func bilinear(_ p: UnsafePointer<Float>, _ w: Int, _ h: Int,
                                 _ x: Float, _ y: Float) -> Float {
        let cx = Swift.min(Swift.max(x, 0), Float(w - 1))
        let cy = Swift.min(Swift.max(y, 0), Float(h - 1))
        let x0 = Int(cx), y0 = Int(cy)
        let x1 = Swift.min(x0 + 1, w - 1), y1 = Swift.min(y0 + 1, h - 1)
        let fx = cx - Float(x0), fy = cy - Float(y0)
        let r0 = y0 * w, r1 = y1 * w
        let top = p[r0 + x0] + (p[r0 + x1] - p[r0 + x0]) * fx
        let bot = p[r1 + x0] + (p[r1 + x1] - p[r1 + x0]) * fx
        return top + (bot - top) * fy
    }

    /// Central-difference gradient magnitude of the source image at a sampled
    /// coordinate. This is what `ghostEnergy` correlates: a doubled edge shows up
    /// as edge energy present in one frame and absent in the other.
    @inline(__always)
    private static func gradientMagnitude(_ p: UnsafePointer<Float>, _ w: Int, _ h: Int,
                                          _ x: Float, _ y: Float) -> Float {
        let gx = bilinear(p, w, h, x + 1, y) - bilinear(p, w, h, x - 1, y)
        let gy = bilinear(p, w, h, x, y + 1) - bilinear(p, w, h, x, y - 1)
        return (0.5 * (gx * gx + gy * gy).squareRoot())
    }

    /// The compositor's blend region for one frame pair, as the two ownership fields
    /// plus how tightly to follow their crossing.
    private struct MixingBand {
        var a: OwnershipMask
        var b: OwnershipMask
        /// map-canvas → mask-canvas (the reciprocal of `maskToMapScale`).
        var invScale: Double
        var sharpness: Double
    }

    /// How much the compositor MIXES the two frames at one canvas point, from their
    /// ownership values `ka`/`kb`.
    ///
    /// ```
    /// d   = |ka − kb| / (ka + kb)        // 0 at the ownership crossing, 1 outright
    /// mix = (1 − d²) ^ sharpness         // = (4·share_a·share_b) ^ sharpness
    /// ```
    ///
    /// `1 − d²` is exactly `4·share_a·share_b`, the standard mixing index of a blend
    /// whose two shares are `ka/(ka+kb)` and `kb/(ka+kb)`: 1 where the two frames
    /// contribute equally, 0 where one supplies the pixel outright, and — the reason
    /// it is a ratio rather than a difference — invariant to the masks' overall
    /// scale, so a pre-blurred 0…255 seam mask and a 1…255 centrality proxy are read
    /// on the same footing.
    ///
    /// Either value at 0 gives 0: for a seam mask that means the frame lost the cut
    /// (or never covered the pixel), and for a reconstructed centrality field it
    /// means the pixel is outside the frame. Both are "this frame contributes
    /// nothing here", which is precisely when the other frame's disagreement with it
    /// cannot reach the output.
    ///
    /// `sharpness` exists because the two blends this pipeline runs concentrate very
    /// differently, and the mask alone cannot say so:
    ///  * With the seam finder (deghost on) the mask IS the compositor's ownership,
    ///    pre-blurred to the width of the transition it actually uses, so the raw
    ///    index is already the right shape — sharpness 1.
    ///  * Without it the mask is reconstructed from the centrality ramp, which is a
    ///    smooth whole-footprint field; the blend then steepens it per detail level
    ///    (`w·exp(−β(1−w))`, β = 8 at the finest level and halving upwards), which the
    ///    ratio above does not see. A sharpness > 1 restores that concentration.
    /// `Stitcher` owns both numbers because it owns the blend.
    @inline(__always)
    private static func blendMixing(_ ka: Int, _ kb: Int, sharpness: Double) -> Float {
        let sum = ka + kb
        guard sum > 0, ka > 0, kb > 0 else { return 0 }
        let d = Double(abs(ka - kb)) / Double(sum)
        let m = 1 - d * d
        guard m > 0 else { return 0 }
        return Float(sharpness == 1 ? m : pow(m, sharpness))
    }

    /// The mixing weight at one map-canvas cell, or 0 outside either mask.
    @inline(__always)
    private static func bandWeight(_ band: MixingBand,
                                   _ am: UnsafePointer<UInt8>, _ bm: UnsafePointer<UInt8>,
                                   canvasX: Int, canvasY: Int) -> Float {
        let mx: Int, my: Int
        if band.invScale == 1 { mx = canvasX; my = canvasY }
        else {
            mx = Int((Double(canvasX) * band.invScale).rounded())
            my = Int((Double(canvasY) * band.invScale).rounded())
        }
        let ax = mx - band.a.x, ay = my - band.a.y
        let bx = mx - band.b.x, by = my - band.b.y
        guard ax >= 0, ay >= 0, ax < band.a.width, ay < band.a.height,
              bx >= 0, by >= 0, bx < band.b.width, by < band.b.height else { return 0 }
        return blendMixing(Int(am[ay * band.a.width + ax]), Int(bm[by * band.b.width + bx]),
                           sharpness: band.sharpness)
    }

    /// How many cells inside `box` the two maps both cover, and how many of those
    /// the compositor mixes. Reads only the maps' validity and the two masks — no
    /// image pixels — which is what lets the pair walk reject a pair before asking
    /// its provider for frames.
    private static func surveyPair(_ ma: FrameMap, _ mb: FrameMap,
                                   box: CanvasBox, stride: Int,
                                   band: MixingBand?) -> (overlap: Int, band: Int) {
        var overlap = 0, inBand = 0
        let maskA = band?.a.bytes ?? []
        let maskB = band?.b.bytes ?? []
        maskA.withUnsafeBufferPointer { ap in
        maskB.withUnsafeBufferPointer { bp in
        ma.xmap.withUnsafeBufferPointer { axp in
        ma.ymap.withUnsafeBufferPointer { ayp in
        mb.xmap.withUnsafeBufferPointer { bxp in
        mb.ymap.withUnsafeBufferPointer { byp in
            guard let ax = axp.baseAddress, let ay = ayp.baseAddress,
                  let bx = bxp.baseAddress, let by = byp.baseAddress else { return }
            let am = ap.baseAddress, bm = bp.baseAddress
            var cy = box.y0
            while cy < box.y1 {
                let rowA = (cy - ma.cornerY) * ma.mapW
                let rowB = (cy - mb.cornerY) * mb.mapW
                var cx = box.x0
                while cx < box.x1 {
                    let ka = rowA + (cx - ma.cornerX)
                    let kb = rowB + (cx - mb.cornerX)
                    if ax[ka] >= 0, ay[ka] >= 0, bx[kb] >= 0, by[kb] >= 0 {
                        overlap += 1
                        if let band, let am, let bm,
                           bandWeight(band, am, bm, canvasX: cx, canvasY: cy) >= minMixingWeight {
                            inBand += 1
                        }
                    }
                    cx += stride
                }
                cy += stride
            }
        }}}}}}
        return (overlap, inBand)
    }

    /// Fills `a`/`b` with the two frames' luma over their shared canvas samples and
    /// `ga`/`gb` with the matching source-gradient magnitudes. With a `band`, only
    /// cells the compositor actually mixes are collected and `w` receives their
    /// mixing weights; without one, `w` is left empty and every shared cell counts.
    ///
    /// Returns the number of cells (at this stride) where both maps are valid — the
    /// geometric overlap, which the mutual-coverage gate needs whether or not the
    /// samples were restricted to a band.
    @discardableResult
    private static func collectPairSamples(_ ma: FrameMap, _ ia: FrameImage,
                                           _ mb: FrameMap, _ ib: FrameImage,
                                           box: CanvasBox, stride: Int,
                                           band: MixingBand? = nil,
                                           a: inout [Float], b: inout [Float],
                                           ga: inout [Float], gb: inout [Float],
                                           w: inout [Float]) -> Int {
        a.removeAll(keepingCapacity: true); b.removeAll(keepingCapacity: true)
        ga.removeAll(keepingCapacity: true); gb.removeAll(keepingCapacity: true)
        w.removeAll(keepingCapacity: true)
        var overlapCells = 0

        // An empty stand-in keeps the pointer nesting identical on both paths.
        let maskA = band?.a.bytes ?? []
        let maskB = band?.b.bytes ?? []

        maskA.withUnsafeBufferPointer { amp in
        maskB.withUnsafeBufferPointer { bmp in
        ma.xmap.withUnsafeBufferPointer { axp in
        ma.ymap.withUnsafeBufferPointer { ayp in
        mb.xmap.withUnsafeBufferPointer { bxp in
        mb.ymap.withUnsafeBufferPointer { byp in
        ia.luma.withUnsafeBufferPointer { alp in
        ib.luma.withUnsafeBufferPointer { blp in
            guard let ax = axp.baseAddress, let ay = ayp.baseAddress,
                  let bx = bxp.baseAddress, let by = byp.baseAddress,
                  let al = alp.baseAddress, let bl = blp.baseAddress else { return }
            let am = amp.baseAddress, bm = bmp.baseAddress
            var cy = box.y0
            while cy < box.y1 {
                let rowA = (cy - ma.cornerY) * ma.mapW
                let rowB = (cy - mb.cornerY) * mb.mapW
                var cx = box.x0
                while cx < box.x1 {
                    let ka = rowA + (cx - ma.cornerX)
                    let kb = rowB + (cx - mb.cornerX)
                    let sax = ax[ka], say = ay[ka]
                    let sbx = bx[kb], sby = by[kb]
                    if sax >= 0, say >= 0, sbx >= 0, sby >= 0,
                       sax <= Float(ia.width - 1), say <= Float(ia.height - 1),
                       sbx <= Float(ib.width - 1), sby <= Float(ib.height - 1) {
                        overlapCells += 1
                        var mixing: Float = 1
                        if let band, let am, let bm {
                            mixing = bandWeight(band, am, bm, canvasX: cx, canvasY: cy)
                        }
                        if mixing >= minMixingWeight {
                            a.append(bilinear(al, ia.width, ia.height, sax, say))
                            b.append(bilinear(bl, ib.width, ib.height, sbx, sby))
                            ga.append(gradientMagnitude(al, ia.width, ia.height, sax, say))
                            gb.append(gradientMagnitude(bl, ib.width, ib.height, sbx, sby))
                            if band != nil { w.append(mixing) }
                        }
                    }
                    cx += stride
                }
                cy += stride
            }
        }}}}}}}}
        return overlapCells
    }

    /// Luma of `frame` at a canvas coordinate (map scale), or nil where the frame
    /// does not cover it.
    @inline(__always)
    private static func sampleThroughMap(_ m: FrameMap, mapX: UnsafePointer<Float>, mapY: UnsafePointer<Float>,
                                         luma: UnsafePointer<Float>, w: Int, h: Int,
                                         canvasX: Double, canvasY: Double) -> Float? {
        let cx = Int(canvasX.rounded()) - m.cornerX
        let cy = Int(canvasY.rounded()) - m.cornerY
        guard cx >= 0, cy >= 0, cx < m.mapW, cy < m.mapH else { return nil }
        let k = cy * m.mapW + cx
        let sx = mapX[k], sy = mapY[k]
        guard sx >= 0, sy >= 0, sx <= Float(w - 1), sy <= Float(h - 1) else { return nil }
        return bilinear(luma, w, h, sx, sy)
    }

    /// The scan geometry `collectSeamSteps` walks: the shared mask rectangle and the
    /// stride that keeps it inside `maxScanCellsPerPair`. `nil` when the two masks do
    /// not share enough canvas to hold a crossing.
    private static func seamScanBox(_ maskA: OwnershipMask, _ maskB: OwnershipMask)
        -> (x0: Int, y0: Int, x1: Int, y1: Int, scan: Int)? {
        let x0 = Swift.max(maskA.x, maskB.x)
        let y0 = Swift.max(maskA.y, maskB.y)
        let x1 = Swift.min(maskA.x + maskA.width, maskB.x + maskB.width)
        let y1 = Swift.min(maskA.y + maskA.height, maskB.y + maskB.height)
        guard x1 - x0 >= 2, y1 - y0 >= 2 else { return nil }
        let area = (x1 - x0) * (y1 - y0)
        var scan = 1
        if area > maxScanCellsPerPair {
            scan = Swift.max(1, Int((Double(area) / Double(maxScanCellsPerPair)).rounded(.up)))
        }
        return (x0, y0, x1, y1, scan)
    }

    /// Does the ownership actually change hands between these two frames?
    ///
    /// Masks only — no image pixels. Most pairs in a grid capture never meet along a
    /// seam even when their mask rectangles overlap, and without this the seam half of
    /// the walk asks its provider for both frames just to discover there is nothing to
    /// measure. On a streamed provider that is a full decode per pair; see
    /// `Stitcher.qualityLumaProvider` for what that cost measured.
    ///
    /// Walks exactly the grid `collectSeamSteps` walks, in the same order, so it can
    /// never veto a crossing the walk would have recorded.
    private static func ownershipChangesHands(_ maskA: OwnershipMask, _ maskB: OwnershipMask) -> Bool {
        guard let g = seamScanBox(maskA, maskB) else { return false }
        var found = false
        maskA.bytes.withUnsafeBufferPointer { ap in
        maskB.bytes.withUnsafeBufferPointer { bp in
            guard let am = ap.baseAddress, let bm = bp.baseAddress else { return }
            func delta(_ mx: Int, _ my: Int) -> Int? {
                let ia = (my - maskA.y) * maskA.width + (mx - maskA.x)
                let ib = (my - maskB.y) * maskB.width + (mx - maskB.x)
                let va = Int(am[ia]), vb = Int(bm[ib])
                guard va + vb > 0 else { return nil }
                return va - vb
            }
            var my = g.y0
            while my < g.y1 && !found {
                var mx = g.x0
                var prev = delta(mx, my)
                mx += g.scan
                while mx < g.x1 {
                    let cur = delta(mx, my)
                    if let p = prev, let c = cur, (p > 0 && c < 0) || (p < 0 && c > 0) { found = true; break }
                    prev = cur
                    mx += g.scan
                }
                my += g.scan
            }
            guard !found else { return }
            var mx2 = g.x0
            while mx2 < g.x1 && !found {
                var my2 = g.y0
                var prev = delta(mx2, my2)
                my2 += g.scan
                while my2 < g.y1 {
                    let cur = delta(mx2, my2)
                    if let p = prev, let c = cur, (p > 0 && c < 0) || (p < 0 && c > 0) { found = true; break }
                    prev = cur
                    my2 += g.scan
                }
                mx2 += g.scan
            }
        }}
        return found
    }

    /// Walks the ownership transition between two frames and appends one
    /// scene-gradient-corrected, contrast-relative step per crossing.
    private static func collectSeamSteps(maskA: OwnershipMask, mapA: FrameMap, imageA: FrameImage,
                                         maskB: OwnershipMask, mapB: FrameMap, imageB: FrameImage,
                                         maskToMapScale: Double, into steps: inout [Double]) {
        // Shared mask-canvas rectangle and scan stride — shared with
        // `ownershipChangesHands`, so the pre-gate walks the same grid as the walk.
        guard let g = seamScanBox(maskA, maskB) else { return }
        let x0 = g.x0, y0 = g.y0, x1 = g.x1, y1 = g.y1, scan = g.scan
        // How far outside the blurred transition band to plant the two flanking
        // probes, in mask pixels.
        let flank = 3

        maskA.bytes.withUnsafeBufferPointer { ap in
        maskB.bytes.withUnsafeBufferPointer { bp in
        mapA.xmap.withUnsafeBufferPointer { axp in
        mapA.ymap.withUnsafeBufferPointer { ayp in
        mapB.xmap.withUnsafeBufferPointer { bxp in
        mapB.ymap.withUnsafeBufferPointer { byp in
        imageA.luma.withUnsafeBufferPointer { alp in
        imageB.luma.withUnsafeBufferPointer { blp in
            guard let am = ap.baseAddress, let bm = bp.baseAddress,
                  let ax = axp.baseAddress, let ay = ayp.baseAddress,
                  let bx = bxp.baseAddress, let by = byp.baseAddress,
                  let al = alp.baseAddress, let bl = blp.baseAddress else { return }

            /// Ownership difference A−B at a mask-canvas point, nil where neither
            /// frame owns anything (outside the composited region).
            func delta(_ mx: Int, _ my: Int) -> Int? {
                let ia = (my - maskA.y) * maskA.width + (mx - maskA.x)
                let ib = (my - maskB.y) * maskB.width + (mx - maskB.x)
                let va = Int(am[ia]), vb = Int(bm[ib])
                guard va + vb > 0 else { return nil }
                return va - vb
            }

            /// The probe pattern around one crossing, in mask px relative to the
            /// centre: the two flanks the step is measured across, their outer
            /// neighbours, and two points ALONG the seam. The last pair is what stops
            /// the contrast estimate collapsing on content that is smooth across the
            /// seam but busy along it — where a plain perpendicular difference reads
            /// "flat" and would divide a real step by almost nothing.
            let probes: [(Double, Double)] = [(-1, 0), (1, 0), (-2, 0), (2, 0), (0, -1), (0, 1)]

            /// Mean absolute deviation of a frame's own luma over the probe ring —
            /// the local contrast that the step has to compete with to be seen.
            @inline(__always)
            func meanAbsDeviation(_ v: [Float]) -> Double {
                guard v.count >= 3 else { return 0 }
                var sum = 0.0
                for s in v { sum += Double(s) }
                let mean = sum / Double(v.count)
                var dev = 0.0
                for s in v { dev += abs(Double(s) - mean) }
                return dev / Double(v.count)
            }

            var ringA: [Float] = [], ringB: [Float] = []
            ringA.reserveCapacity(probes.count); ringB.reserveCapacity(probes.count)

            /// One crossing: probe both frames on both flanks, subtract the scene
            /// gradient measured within each frame across the same span, then divide
            /// by the local contrast each frame shows on its own.
            func record(centreX: Double, centreY: Double, dirX: Double, dirY: Double) {
                // Perpendicular (across the seam) and tangential (along it) unit steps.
                let px = dirX * Double(flank), py = dirY * Double(flank)
                let tx = -dirY * Double(flank), ty = dirX * Double(flank)

                ringA.removeAll(keepingCapacity: true)
                ringB.removeAll(keepingCapacity: true)
                var aOnA: Float = 0, aOnB: Float = 0, bOnA: Float = 0, bOnB: Float = 0
                for (k, p) in probes.enumerated() {
                    let cx = (centreX + px * p.0 + tx * p.1) * maskToMapScale
                    let cy = (centreY + py * p.0 + ty * p.1) * maskToMapScale
                    guard let a = sampleThroughMap(mapA, mapX: ax, mapY: ay, luma: al,
                                                   w: imageA.width, h: imageA.height,
                                                   canvasX: cx, canvasY: cy),
                          let b = sampleThroughMap(mapB, mapX: bx, mapY: by, luma: bl,
                                                   w: imageB.width, h: imageB.height,
                                                   canvasX: cx, canvasY: cy)
                    else {
                        // The two inner flanks are load-bearing — without them there is
                        // no step to measure. The outer ring is best-effort.
                        if k < 2 { return } else { continue }
                    }
                    ringA.append(a); ringB.append(b)
                    if k == 0 { aOnA = a; bOnA = b }
                    if k == 1 { aOnB = a; bOnB = b }
                }

                // What the composite shows across the seam: A's rendition on one
                // side, B's on the other.
                let composite = Double(aOnA) - Double(bOnB)
                // What the scene itself does across the same span, averaged over
                // the two frames — a real edge under the seam lands here, not in
                // the step.
                let scene = (Double(aOnA - aOnB) + Double(bOnA - bOnB)) * 0.5
                let delta = abs(composite - scene)

                // Per-frame, then averaged: contrast measured ACROSS the pair would
                // contain the exposure offset itself and cancel the signal.
                let contrast = 0.5 * (meanAbsDeviation(ringA) + meanAbsDeviation(ringB))
                steps.append(delta / (seamContrastJND + contrast))
            }

            // Horizontal scan → vertical seams.
            var my = y0
            while my < y1 && steps.count < maxSeamSamples {
                var mx = x0
                var prev = delta(mx, my)
                mx += scan
                while mx < x1 && steps.count < maxSeamSamples {
                    let cur = delta(mx, my)
                    if let p = prev, let c = cur, (p > 0 && c < 0) || (p < 0 && c > 0) {
                        record(centreX: Double(mx) - Double(scan) * 0.5, centreY: Double(my),
                               dirX: 1, dirY: 0)
                    }
                    prev = cur
                    mx += scan
                }
                my += scan
            }

            // Vertical scan → horizontal seams.
            var mx2 = x0
            while mx2 < x1 && steps.count < maxSeamSamples {
                var my2 = y0
                var prev = delta(mx2, my2)
                my2 += scan
                while my2 < y1 && steps.count < maxSeamSamples {
                    let cur = delta(mx2, my2)
                    if let p = prev, let c = cur, (p > 0 && c < 0) || (p < 0 && c > 0) {
                        record(centreX: Double(mx2), centreY: Double(my2) - Double(scan) * 0.5,
                               dirX: 0, dirY: 1)
                    }
                    prev = cur
                    my2 += scan
                }
                mx2 += scan
            }
        }}}}}}}}
    }
}
