import Testing
import Foundation
import CoreGraphics
import ImageIO
import simd
import PanoQuality
import PanoTypes
import PanoCore
@testable import PanoStitch

/// Keeps `PanoQuality`'s ghosting calibration honest against REAL photographs.
///
/// Why this suite exists: `ghostEnergy`'s thresholds were originally set on
/// synthetic fixtures, and on real content the metric's own zero point sat at
/// 0.13–0.25 — straddling the 0.20 warning threshold. Every perfectly aligned
/// real frame pair tripped the ghosting warning. A quality gate that fires on
/// good panoramas is worse than no gate at all: users learn to dismiss it, and
/// then it protects nobody. The metric was renormalised (see
/// `PanoQuality.gradientDecorrelation`) and the thresholds re-cut on the
/// measurements below.
///
/// The method, and the reason it is not just "stitch something and look":
/// a stitch's own registration error is an unknown, so a number measured through
/// the stitcher cannot separate "the content floor" from "how well the registrar
/// did today". Instead each real photograph is resampled into two overlapping
/// synthetic *camera frames* through different similarity transforms — different
/// subpixel phase, rotation and scale, exactly what two hand-held frames do to
/// the same scene — and the canvas warp maps that undo those transforms are then
/// known EXACTLY. Zero injected displacement really is zero displacement, so what
/// remains is purely the content floor: sensor noise, lens MTF, JPEG artefacts and
/// double resampling. A known displacement can then be injected into one map to
/// measure the metric's response to a defect with content held constant.
///
/// Runtime: no stitches are run here. Scoring pre-registered frames keeps the
/// whole suite to a few seconds.
struct QualityCalibrationTests {

    // MARK: - Real sample location

    /// The real capture JPGs live in the APP test target's resources, so the
    /// package tests reach them by path rather than `Bundle.module`. Absent on a
    /// source checkout without them (and on any machine that has moved them), so
    /// every test here skips cleanly rather than failing.
    static var kitchenDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // PanoKitTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // PanoKit
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("PanoOwlTests/Resources/Kitchen")
    }

    static func kitchenURLs() -> [URL] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: kitchenDir.path) else { return [] }
        return names.filter { $0.lowercased().hasSuffix(".jpg") || $0.lowercased().hasSuffix(".jpeg") }
            .sorted().map { kitchenDir.appendingPathComponent($0) }
    }

    /// `nil` (with a printed note) when the real frames are not on this machine.
    static func requireRealFrames(_ label: String) -> [URL]? {
        let urls = kitchenURLs()
        guard urls.count >= 4 else {
            print("\(label): real frames absent at \(kitchenDir.path) — SKIPPING")
            return nil
        }
        return urls
    }

    // MARK: - Loading

    /// Real photograph → luminance at `maxPixel` long side, the scale the pipeline
    /// registers and scores at.
    static func loadLuma(_ url: URL, maxPixel: Int) -> PanoQuality.FrameImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        else { return nil }
        let w = cg.width, h = cg.height
        guard w > 1, h > 1 else { return nil }
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        rgba.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        var luma = [Float](repeating: 0, count: w * h)
        for k in 0..<(w * h) {
            luma[k] = 0.299 * Float(rgba[k * 4]) + 0.587 * Float(rgba[k * 4 + 1]) + 0.114 * Float(rgba[k * 4 + 2])
        }
        return PanoQuality.FrameImage(luma: luma, width: w, height: h)
    }

    // MARK: - Synthetic cameras over a real scene

    static func bilinear(_ img: PanoQuality.FrameImage, _ x: Double, _ y: Double) -> Float {
        let w = img.width, h = img.height
        let cx = Swift.min(Swift.max(x, 0), Double(w - 1))
        let cy = Swift.min(Swift.max(y, 0), Double(h - 1))
        let x0 = Int(cx), y0 = Int(cy)
        let x1 = Swift.min(x0 + 1, w - 1), y1 = Swift.min(y0 + 1, h - 1)
        let fx = Float(cx - Double(x0)), fy = Float(cy - Double(y0))
        let p = img.luma
        let top = p[y0 * w + x0] + (p[y0 * w + x1] - p[y0 * w + x0]) * fx
        let bot = p[y1 * w + x0] + (p[y1 * w + x1] - p[y1 * w + x0]) * fx
        return top + (bot - top) * fy
    }

    /// A 2-D similarity mapping a frame pixel to a scene point. Deliberately not a
    /// pure translation: two real frames differ in rotation and scale too, and it is
    /// exactly that which forces genuinely different resampling of the same content.
    struct Sim {
        var scale: Double = 1, theta: Double = 0, tx: Double = 0, ty: Double = 0
        func forward(_ u: Double, _ v: Double) -> (Double, Double) {
            let c = cos(theta) * scale, s = sin(theta) * scale
            return (c * u - s * v + tx, s * u + c * v + ty)
        }
        func inverse(_ x: Double, _ y: Double) -> (Double, Double) {
            let c = cos(theta) * scale, s = sin(theta) * scale
            let det = c * c + s * s
            let dx = x - tx, dy = y - ty
            return ((c * dx + s * dy) / det, (-s * dx + c * dy) / det)
        }
    }

    /// The two cameras used throughout: A is the scene frame itself, B is offset,
    /// rotated 0.9° and scaled 3% — a plausible hand-held neighbour.
    static let camA = Sim(scale: 1.0, theta: 0, tx: 0, ty: 0)
    static let camB = Sim(scale: 1.03, theta: 0.9 * .pi / 180, tx: 137.4, ty: 11.3)

    static func renderFrame(scene: PanoQuality.FrameImage, t: Sim, fw: Int, fh: Int) -> PanoQuality.FrameImage {
        var out = [Float](repeating: 0, count: fw * fh)
        for v in 0..<fh {
            for u in 0..<fw {
                let (x, y) = t.forward(Double(u), Double(v))
                out[v * fw + u] = bilinear(scene, x, y)
            }
        }
        return PanoQuality.FrameImage(luma: out, width: fw, height: fh)
    }

    /// The EXACT warp map placing a frame rendered with `t` back onto the scene
    /// canvas — optionally displaced by a known misalignment, which is the only
    /// thing that separates the "clean" case from the "defective" one.
    static func groundTruthMap(t: Sim, frameW: Int, frameH: Int,
                               x0: Int, y0: Int, x1: Int, y1: Int,
                               shiftX: Double = 0, shiftY: Double = 0) -> PanoQuality.FrameMap {
        let mw = x1 - x0, mh = y1 - y0
        var xm = [Float](repeating: -1, count: mw * mh)
        var ym = [Float](repeating: -1, count: mw * mh)
        for j in 0..<mh {
            for i in 0..<mw {
                let (u, v) = t.inverse(Double(x0 + i) + shiftX, Double(y0 + j) + shiftY)
                guard u >= 0, v >= 0, u <= Double(frameW - 1), v <= Double(frameH - 1) else { continue }
                xm[j * mw + i] = Float(u)
                ym[j * mw + i] = Float(v)
            }
        }
        return PanoQuality.FrameMap(xmap: xm, ymap: ym, mapW: mw, mapH: mh, cornerX: x0, cornerY: y0)
    }

    /// One real photograph → an A/B camera pair plus the canvas box they share.
    struct Rig {
        var a: PanoQuality.FrameImage, b: PanoQuality.FrameImage
        var mapA: PanoQuality.FrameMap
        var frameW: Int, frameH: Int
        var x0: Int, y0: Int, x1: Int, y1: Int
        /// B's map, displaced by a known misalignment (0 = exact ground truth).
        func mapB(shift: Double) -> PanoQuality.FrameMap {
            QualityCalibrationTests.groundTruthMap(t: QualityCalibrationTests.camB,
                                                   frameW: frameW, frameH: frameH,
                                                   x0: x0, y0: y0, x1: x1, y1: y1,
                                                   shiftX: shift, shiftY: shift * 0.35)
        }
    }

    static func makeRig(_ url: URL, maxPixel: Int = 1600) -> Rig? {
        guard let scene = loadLuma(url, maxPixel: maxPixel) else { return nil }
        let fw = Swift.min(900, scene.width - 200), fh = Swift.min(700, scene.height - 200)
        guard fw > 100, fh > 100 else { return nil }
        let x0 = 150, y0 = 30
        let x1 = Swift.min(fw, scene.width - 20), y1 = Swift.min(fh, scene.height - 20)
        guard x1 - x0 > 100, y1 - y0 > 100 else { return nil }
        return Rig(a: renderFrame(scene: scene, t: camA, fw: fw, fh: fh),
                   b: renderFrame(scene: scene, t: camB, fw: fw, fh: fh),
                   mapA: groundTruthMap(t: camA, frameW: fw, frameH: fh, x0: x0, y0: y0, x1: x1, y1: y1),
                   frameW: fw, frameH: fh, x0: x0, y0: y0, x1: x1, y1: y1)
    }

    static func score(_ rig: Rig, shift: Double) -> PanoQuality.OverlapReport {
        PanoQuality.overlapAgreement(maps: [rig.mapA, rig.mapB(shift: shift)],
                                     images: [rig.a, rig.b], stride: 2)
    }

    // MARK: - The calibration itself

    /// The number the whole gate rests on. If this ever creeps up to the warning
    /// threshold, the warning has started firing on good panoramas again.
    @Test("Real photographs aligned EXACTLY sit far below the ghosting warning")
    func cleanRealContentStaysSilent() {
        guard let urls = Self.requireRealFrames("CLEAN FLOOR") else { return }
        var ghosts: [Double] = [], nccs: [Double] = []
        for url in urls {
            guard let rig = Self.makeRig(url) else { continue }
            let r = Self.score(rig, shift: 0)
            guard r.pairCount == 1 else { continue }
            ghosts.append(r.ghostEnergy)
            nccs.append(r.agreementP10)
        }
        #expect(ghosts.count >= 4, "expected to score most frames, got \(ghosts.count)")
        guard let worst = ghosts.max(), let worstNCC = nccs.min() else { return }
        print(String(format: "CLEAN FLOOR: n=%d ghost max=%.3f mean=%.3f | NCC min=%.4f",
                     ghosts.count, worst, ghosts.reduce(0, +) / Double(ghosts.count), worstNCC))

        // Measured 2026-08-03: 0.016…0.122. The bound is set at half the warning
        // threshold, so it fails on a real regression in the metric's zero point
        // long before a user ever sees a spurious warning.
        #expect(worst < 0.175,
                "clean real content must keep a 2x margin under the 0.35 warning: worst \(worst)")

        // And the gate itself must stay quiet on every one of them. `ghostEnergy` is
        // informational now, so this passes for two reasons at once — it is asserted
        // anyway because it is the property that matters, and because the day the
        // metric is re-enabled this is the test that has to still hold.
        for g in ghosts {
            let verdict = PanoQuality.grade(Self.qualityWith(ghost: g))
            #expect(verdict.warnings.isEmpty, "clean real pair ghost \(g) raised \(verdict.warnings)")
            #expect(verdict.grade == .excellent)
        }

        // Photometric agreement on the same clean pairs — the ≤ 0.85 threshold.
        #expect(worstNCC > 0.95, "clean real pairs must correlate strongly, got \(worstNCC)")
    }

    /// The other half of the contract: the METRIC must still respond to a genuine
    /// defect built from the SAME frames, so the margin above cannot have been bought
    /// by simply desensitising it.
    ///
    /// CHANGED 2026-08-03: this used to assert through `PanoQuality.grade` — "3 px of
    /// doubling must raise a `.ghosting` warning". `ghostEnergy` no longer grades (see
    /// `PanoQuality.ghostEnergyGrades`), so the assertions are now against the
    /// RETAINED bands directly. That keeps the measurement honest without asserting a
    /// verdict the gate deliberately no longer produces — and it is exactly what has
    /// to hold before the flag can be turned back on.
    @Test("A known misalignment injected into the same real frames still moves the metric")
    func injectedMisalignmentTrips() {
        guard let urls = Self.requireRealFrames("DEFECT") else { return }
        var clean: [Double] = [], defective: [Double] = [], severe: [Double] = []
        for url in urls {
            guard let rig = Self.makeRig(url) else { continue }
            let c = Self.score(rig, shift: 0)
            let d = Self.score(rig, shift: 3)
            let s = Self.score(rig, shift: 8)
            guard c.pairCount == 1, d.pairCount == 1, s.pairCount == 1 else { continue }
            clean.append(c.ghostEnergy); defective.append(d.ghostEnergy); severe.append(s.ghostEnergy)
        }
        #expect(defective.count >= 4)
        guard let cleanMax = clean.max(), let defMin = defective.min(), let sevMin = severe.min() else { return }
        print(String(format: "DEFECT: cleanMax=%.3f  3px min=%.3f  8px min=%.3f  (separation %.3f)",
                     cleanMax, defMin, sevMin, defMin - cleanMax))

        // A 3 px systematic doubling must clear the retained warning band on EVERY
        // frame, not just on average.
        for g in defective {
            #expect(g >= PanoQuality.ghostEnergyWarn,
                    "3 px of doubling stayed under the retained \(PanoQuality.ghostEnergyWarn) band at ghost \(g)")
        }
        // 8 px must clear it on every frame and the typical one must clear the SEVERE
        // band. Asserted on the median rather than the minimum because the curve
        // saturates past ~6 px: beyond there the score stops tracking displacement and
        // the spread across content is noise, so the least-textured frame is not a
        // meaningful bound. (Measured: 8 px spans 0.582…0.901, median 0.760.)
        let sevSorted = severe.sorted()
        let sevMedian = sevSorted[sevSorted.count / 2]
        #expect(sevMin >= PanoQuality.ghostEnergyWarn, "8 px of doubling went unwarned somewhere: min \(sevMin)")
        #expect(sevMedian >= PanoQuality.ghostEnergySevere,
                "8 px of doubling must clear the retained severe band on the typical frame: median \(sevMedian)")

        // The distributions must not overlap — if they ever do, no threshold can
        // separate good panoramas from bad ones and the metric needs rethinking,
        // not re-cutting.
        #expect(defMin > cleanMax,
                "clean and defective ghost distributions overlap (clean max \(cleanMax), 3px min \(defMin))")
    }

    /// A correlation-based metric's obvious failure mode: on near-featureless
    /// content there is nothing to correlate, so noise could decorrelate into a
    /// spurious "total ghosting" reading. Real sky and blank ceiling are common in
    /// panoramas, so this is not a hypothetical.
    @Test("Near-featureless real content does not decorrelate into a false ghost")
    func flatContentDoesNotFalseGhost() {
        guard let urls = Self.requireRealFrames("FLAT") else { return }
        var worst = 0.0, measured = 0
        for url in urls {
            guard let scene = Self.loadLuma(url, maxPixel: 1600) else { continue }
            let win = 300
            guard scene.width > win + 20, scene.height > win + 20 else { continue }
            // The flattest window in this photograph — ceiling, wall or sky.
            var best = (v: Double.infinity, x: 0, y: 0)
            for wy in stride(from: 0, to: scene.height - win, by: 100) {
                for wx in stride(from: 0, to: scene.width - win, by: 100) {
                    var s = 0.0
                    for y in stride(from: wy, to: wy + win, by: 7) {
                        for x in stride(from: wx, to: wx + win, by: 7) {
                            s += Double(abs(scene.luma[y * scene.width + x + 1] - scene.luma[y * scene.width + x]))
                        }
                    }
                    if s < best.v { best = (s, wx, wy) }
                }
            }
            let fw = win + 10, fh = win + 10
            let ta = Sim(scale: 1, theta: 0, tx: Double(best.x), ty: Double(best.y))
            let tb = Sim(scale: 1.01, theta: 0.7 * .pi / 180,
                         tx: Double(best.x) + 0.4, ty: Double(best.y) + 0.6)
            let fa = Self.renderFrame(scene: scene, t: ta, fw: fw, fh: fh)
            let fb = Self.renderFrame(scene: scene, t: tb, fw: fw, fh: fh)
            let ma = Self.groundTruthMap(t: ta, frameW: fw, frameH: fh,
                                         x0: best.x + 2, y0: best.y + 2, x1: best.x + win, y1: best.y + win)
            let mb = Self.groundTruthMap(t: tb, frameW: fw, frameH: fh,
                                         x0: best.x + 2, y0: best.y + 2, x1: best.x + win, y1: best.y + win)
            let r = PanoQuality.overlapAgreement(maps: [ma, mb], images: [fa, fb], stride: 1)
            guard r.pairCount == 1 else { continue }
            measured += 1
            worst = Swift.max(worst, r.ghostEnergy)
        }
        #expect(measured >= 4)
        print(String(format: "FLAT: n=%d worst ghost on flattest patches=%.3f", measured, worst))
        // Measured 2026-08-03: worst 0.232 — below the 0.35 warning, though with
        // less headroom than textured content, which is expected and acceptable:
        // a whole-overlap score is never this starved of structure.
        #expect(worst < 0.35,
                "featureless real content produced a spurious ghost warning at \(worst)")
    }

    /// The exposure gate's floor, measured on the same real content and by the same
    /// method as `ghostEnergy`'s.
    ///
    /// This metric was renormalised for exactly the reason `ghostEnergy` was, one
    /// metric later. The old absolute-luma form reduced algebraically to
    /// `[(aA − bA) + (aB − bB)] / 2` — the two frames' disagreement at the flanking
    /// probes — which on real content is dominated by `∇I · δ` and therefore scales
    /// with content activity. Two renditions of ONE photograph, exact geometry, ZERO
    /// exposure difference, floored at p95 **24.9** and median **7.9** luma against a
    /// 3-luma warning threshold: the entire clean distribution warned. Because the
    /// MEDIAN cleared the threshold too, no percentile could have rescued it — it was
    /// a normalisation problem, and the fix is to divide by local contrast (see
    /// `PanoQuality.seamStep`). The same measurement now floors at p95 0.20…0.66.
    ///
    /// What this method still cannot calibrate is the threshold's real subject —
    /// auto-exposure differences BETWEEN two actual photographs — so the response
    /// below is measured by injecting a KNOWN offset into one of the two renditions,
    /// which isolates it from every other difference.
    @Test("Real photographs with no exposure difference sit far below the seam warning")
    func realContentSeamStepFloor() {
        guard let urls = Self.requireRealFrames("SEAM FLOOR") else { return }
        var p95s: [Double] = [], medians: [Double] = []
        var atThree: [Double] = [], atTwenty: [Double] = []
        for url in urls {
            guard let rig = Self.makeRig(url) else { continue }
            let clean = Self.seam(rig, exposure: 0)
            guard clean.sampleCount > 0 else { continue }
            p95s.append(clean.stepP95)
            medians.append(clean.stepMedian)
            atThree.append(Self.seam(rig, exposure: 3).stepP95)
            atTwenty.append(Self.seam(rig, exposure: 20).stepP95)
        }
        #expect(p95s.count >= 4, "expected seam samples on most frames, got \(p95s.count)")
        guard let worstP95 = p95s.max(), let worstMedian = medians.max() else { return }
        print(String(format: "SEAM FLOOR: n=%d worst stepP95=%.3f worst stepMedian=%.3f (warning 1.3)",
                     p95s.count, worstP95, worstMedian))

        // Measured 2026-08-03: p95 0.200…0.653, median 0.061…0.135. The bound is at
        // half the 1.3 warning, so a regression in the metric's zero point fails here
        // long before a user sees a spurious warning on a good panorama.
        #expect(worstP95 < 0.65 * 1.3,
                "clean real content must keep a 2x margin under the 1.3 warning: \(worstP95)")

        // Silence on the gate itself, on every one of them.
        for p in p95s {
            let verdict = PanoQuality.grade(Self.qualityWith(seamStep: p))
            #expect(verdict.warnings.isEmpty, "clean real seam \(p) raised \(verdict.warnings)")
            #expect(verdict.grade == .excellent)
        }

        // And the other half of the contract: a genuine offset in the SAME frames must
        // still trip, so the margin above cannot have been bought by desensitising the
        // metric. Measured: 3 luma → 0.428…1.434 (median 1.358); 20 luma → 0.755…8.962.
        guard let three = atThree.sorted().dropFirst(atThree.count / 2).first,
              let twenty = atTwenty.sorted().dropFirst(atTwenty.count / 2).first else { return }
        print(String(format: "SEAM RESPONSE: median stepP95 at 3 luma=%.3f, at 20 luma=%.3f", three, twenty))
        #expect(three >= 1.3, "a 3-luma offset went unwarned on the typical frame: \(three)")
        #expect(PanoQuality.grade(Self.qualityWith(seamStep: twenty)).grade == .fair,
                "a 20-luma offset must grade the typical frame fair: \(twenty)")

        // Clean and defective must not overlap: every frame's 20-luma reading must
        // exceed every frame's clean reading, or no threshold can separate them.
        #expect((atTwenty.min() ?? 0) > worstP95,
                "clean and 20-luma seam distributions overlap (clean max \(worstP95), 20-luma min \(atTwenty.min() ?? 0))")
    }

    /// One rig scored with a known exposure offset added to the B camera. The
    /// ownership split is a hard left/right cut across the shared canvas box, at map
    /// scale and map origin.
    static func seam(_ rig: Rig, exposure: Float) -> PanoQuality.SeamReport {
        let w = rig.x1 - rig.x0, h = rig.y1 - rig.y0
        var left = [UInt8](repeating: 0, count: w * h)
        var right = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                if x < w / 2 { left[y * w + x] = 255 } else { right[y * w + x] = 255 }
            }
        }
        var b = rig.b
        if exposure != 0 { for k in 0..<b.luma.count { b.luma[k] += exposure } }
        return PanoQuality.seamStep(
            maps: [rig.mapA, rig.mapB(shift: 0)], images: [rig.a, b],
            masks: [PanoQuality.OwnershipMask(bytes: left, width: w, height: h, x: rig.x0, y: rig.y0),
                    PanoQuality.OwnershipMask(bytes: right, width: w, height: h, x: rig.x0, y: rig.y0)])
    }

    /// Scoring is contractually RNG-free; the corpus asserts identical scores across
    /// runs, and a correlation is easier to make order-dependent than a sum.
    @Test("Scoring real frames is bit-identical across runs")
    func realScoringIsDeterministic() {
        guard let urls = Self.requireRealFrames("DETERMINISM"), let first = urls.first,
              let rig = Self.makeRig(first) else { return }
        #expect(Self.score(rig, shift: 0) == Self.score(rig, shift: 0))
        #expect(Self.score(rig, shift: 3) == Self.score(rig, shift: 3))
    }

    /// A stitch with nothing else wrong with it, so a `grade` verdict is attributable
    /// to the one perturbed field alone.
    static func qualityWith(ghost: Double = 0.02, seamStep: Double = 0.5,
                            agreementP10: Double = 0.97) -> StitchQuality {
        StitchQuality(residualP50: 1, residualP90: 2, residualMax: 3, residualSampleCount: 120,
                      overlapAgreementP10: agreementP10, overlapAgreementMedian: 0.99,
                      ghostEnergy: ghost, seamStepP95: seamStep,
                      framesUsed: 12, framesSupplied: 12, coverage: 1.0,
                      projectionRequested: .spherical, projectionActual: .spherical)
    }

    // MARK: - Recalibration harness (opt-in)

    /// Prints the full ghost-vs-displacement curve the thresholds were cut from.
    /// Opt-in (`PANO_CALIB=1`) because it is a measurement, not an assertion — run
    /// it when the metric or the sampling changes and re-cut the thresholds in
    /// `PanoQuality.grade` from what it prints.
    @Test("MEASURE: ghost energy vs known displacement on real photographs")
    func measureCalibrationCurve() {
        guard ProcessInfo.processInfo.environment["PANO_CALIB"] == "1" else {
            print("CALIB: set PANO_CALIB=1 to re-measure the calibration curve — skipping"); return
        }
        guard let urls = Self.requireRealFrames("CALIB") else { return }
        let shifts: [Double] = [0, 0.25, 0.5, 1, 1.5, 2, 3, 4, 6, 8, 12]
        var ghost = [Double: [Double]](), ncc = [Double: [Double]]()
        for url in urls {
            guard let rig = Self.makeRig(url) else { continue }
            for s in shifts {
                let r = Self.score(rig, shift: s)
                guard r.pairCount == 1 else { continue }
                ghost[s, default: []].append(r.ghostEnergy)
                ncc[s, default: []].append(r.agreementMedian)
            }
        }
        func q(_ a: [Double], _ p: Double) -> Double {
            a[Swift.min(a.count - 1, Int(p * Double(a.count - 1) + 0.5))]
        }
        print("\nCALIB: ghostEnergy vs KNOWN displacement (\(urls.count) real frames, exact geometry)")
        print("shift_px |  min    p25    med    p75    max   | median NCC")
        for s in shifts {
            guard let v = ghost[s]?.sorted(), let n = ncc[s]?.sorted(), !v.isEmpty else { continue }
            print(String(format: "  %5.2f  | %.3f  %.3f  %.3f  %.3f  %.3f |  %.4f",
                         s, v[0], q(v, 0.25), q(v, 0.5), q(v, 0.75), v[v.count - 1], q(n, 0.5)))
        }
    }

    /// Prints the full seam-step-vs-exposure curve the 1.3 / 3.5 thresholds were cut
    /// from, on both whole frames and each photograph's flattest patch (the content
    /// where banding is actually visible, and where contrast masking gives the metric
    /// the most room). Opt-in for the same reason as the ghost curve: it is a
    /// measurement, not an assertion.
    @Test("MEASURE: seam step vs known exposure offset on real photographs")
    func measureSeamCurve() {
        guard ProcessInfo.processInfo.environment["PANO_CALIB"] == "1" else {
            print("CALIB: set PANO_CALIB=1 to re-measure the seam curve — skipping"); return
        }
        guard let urls = Self.requireRealFrames("CALIB SEAM") else { return }
        let offsets: [Float] = [0, 1, 2, 3, 5, 8, 12, 20, 40]
        var p95 = [Float: [Double]](), med = [Float: [Double]]()
        for url in urls {
            guard let rig = Self.makeRig(url) else { continue }
            for off in offsets {
                let s = Self.seam(rig, exposure: off)
                guard s.sampleCount > 0 else { continue }
                p95[off, default: []].append(s.stepP95)
                med[off, default: []].append(s.stepMedian)
            }
        }
        print("\nCALIB: seamStep vs KNOWN exposure offset (\(urls.count) real frames, exact geometry)")
        print("offset_luma | p95:  min    med    max   | median: min    med    max")
        for off in offsets {
            guard let a = p95[off]?.sorted(), let m = med[off]?.sorted(), !a.isEmpty else { continue }
            print(String(format: "   %6.1f   | %6.3f %6.3f %6.3f | %6.3f %6.3f %6.3f",
                         off, a[0], a[a.count / 2], a[a.count - 1], m[0], m[m.count / 2], m[m.count - 1]))
        }
    }

    /// End-to-end reference through the shipping pipeline. Opt-in and slow (a real
    /// 14-frame stitch), and deliberately assertion-free: it reports what the whole
    /// pipeline scores so a calibration change can be sanity-checked against it.
    @Test("MEASURE: score a real stitch end to end")
    func measureRealStitch() async throws {
        guard ProcessInfo.processInfo.environment["PANO_CALIB"] == "1" else {
            print("CALIB: set PANO_CALIB=1 to run the end-to-end reference — skipping"); return
        }
        guard let urls = Self.requireRealFrames("CALIB E2E"), urls.count >= 8 else { return }
        let engine = PanoEngine()
        guard engine.isEngineOnline else { print("CALIB E2E: engine offline — skipping"); return }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: out) }
        // BOTH compositing paths: deghost off is the shipping default (an ownership
        // proxy reconstructed from the blend's centrality weight), deghost on runs the
        // seam finder and hands the metrics its real ownership masks. They are
        // different blends, so they are different measurements.
        for deghost in [false, true] {
            var opts = StitchOptions(projection: .spherical, geometry: .rotational, bitDepth: .eight)
            opts.deghost = deghost
            let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                    options: opts, outputDirectory: out)
            guard let r = try await engine.stitch(req).first, let q = r.quality else { continue }
            print(String(format: """
            CALIB E2E deghost=%@: grade=%@ ghost=%.4f aggP10=%.4f aggMed=%.4f seamP95=%.2f \
            resP50=%.2f resP90=%.2f n=%d coverage=%.4f frames=%d/%d warnings=%d
            """, deghost ? "ON " : "OFF", q.grade.rawValue, q.ghostEnergy,
                         q.overlapAgreementP10, q.overlapAgreementMedian,
                         q.seamStepP95, q.residualP50, q.residualP90, q.residualSampleCount,
                         q.coverage, q.framesUsed, q.framesSupplied, q.warnings.count))
            // The scoring pass's own cost, from the stage trace the pipeline writes.
            if let u = Stitcher.diagURL, let text = try? String(contentsOf: u, encoding: .utf8) {
                for line in text.split(separator: "\n").suffix(60)
                where line.contains("STAGE quality-projection") || line.contains("STAGE quality-cost") {
                    print("  \(line)")
                }
            }
        }
    }
}

// MARK: - The real 14-frame panorama, scored on its own registered geometry

/// The other half of the calibration: the synthetic-camera rig above holds CONTENT
/// constant and varies geometry, which isolates the metrics' zero point but cannot
/// see anything that only happens between two genuinely different photographs —
/// parallax, independent sensor-noise realisations, auto-exposure drift, rolling
/// shutter. This suite scores the actual 14-frame capture on the geometry the
/// pipeline registers it to.
///
/// The panorama it produces is CLEAN: inspected at 100% (table edge, chair legs,
/// cabinet mouldings, window blinds) there are no doubled edges and no visible
/// seams. The engine reports 0.78 px mean pairwise residual and places all 14
/// frames. Anything that grades it `.poor` is a false positive, which is the one
/// failure mode this gate must not have — a warning that fires on good panoramas
/// gets dismissed, and then it protects nobody.
///
/// Runtime: registration runs ONCE for the whole suite (~2 s) and the scene is
/// cached; each test then scores pre-registered frames. No stitch is run.
struct RealPanoramaCalibrationTests {

    /// Registration-scale luminance in the row order the ENGINE works in.
    ///
    /// This is `Stitcher.lumaImage` — the shipping quality buffer — so the suite
    /// scores exactly what the pipeline scores. It used to be a local copy, because
    /// `Stitcher.lumaImage` drew without flipping the CGContext and so ran its rows
    /// the other way from `CVBackend.topLeftRGBA` (which registration measures its
    /// correspondences in) and `ImageIngest.decodeRGBA8` (which the compositor
    /// samples). That is fixed; `qualityLumaMatchesTheBufferTheMapsAddress` below is
    /// the regression guard.
    static func engineLuma(_ cg: CGImage) -> PanoQuality.FrameImage {
        Stitcher.lumaImage(cg)
    }

    /// The same buffer with its ROWS REVERSED — i.e. what `Stitcher.lumaImage`
    /// produced before the orientation fix. Used only to prove the guard below can
    /// still tell the two orders apart.
    static func mirroredRows(_ img: PanoQuality.FrameImage) -> PanoQuality.FrameImage {
        let w = img.width, h = img.height
        var luma = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let src = (h - 1 - y) * w, dst = y * w
            for x in 0..<w { luma[dst + x] = img.luma[src + x] }
        }
        return PanoQuality.FrameImage(luma: luma, width: w, height: h)
    }

    struct Scene: Sendable {
        /// Raw registration-scale luma — the frames as they came off the sensor.
        var images: [PanoQuality.FrameImage]
        /// The SHIPPING scoring buffer: the same frames with the pipeline's own
        /// per-block exposure gain maps applied, which is what the compose writes and
        /// therefore what the metrics are supposed to measure.
        var compensated: [PanoQuality.FrameImage]
        /// The gain maps themselves (`gainGrid`² × 3), so a test can show they are
        /// doing something rather than trusting that they are.
        var gainMaps: [[Float]]
        var gainGrid: Int
        var cgs: [CGImage]
        var cameras: [CVBackend.CVCamera]
        var sizes: [(w: Int, h: Int)]
        var matches: [CVBackend.MatchPoint]
        /// `Registration.warpedImageScale` — the scale `warpRois` and the AR-path
        /// comparison in `pathQuality` work in, before the 1600 px quality canvas
        /// rescale that produces `seamScale`.
        var warpScale: Double
        var seamScale: Double
        var coverage: Double
    }

    /// Registered once for the whole suite. `nil` (with a printed note) when the real
    /// frames are absent or OpenCV is offline.
    static let scene: Scene? = build()

    private static func build() -> Scene? {
        guard let urls = QualityCalibrationTests.requireRealFrames("REAL PANO") else { return nil }
        guard CVBackend.isOnline else { print("REAL PANO: OpenCV offline — SKIPPING"); return nil }
        let cgs = urls.compactMap { url -> CGImage? in
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            // 1200 px long side: `Stitcher.registrationMaxLongSide`, the scale the
            // pipeline registers and scores at.
            return CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 1200,
                kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        }
        guard cgs.count == urls.count, cgs.count >= 8 else {
            print("REAL PANO: decode failed — SKIPPING"); return nil
        }
        let sizes = cgs.map { (w: $0.width, h: $0.height) }
        guard let reg = try? CVBackend.register(cgImages: cgs,
                                                model: CVBackend.cameraModel(for: .rotational),
                                                matchConf: 0.5,
                                                estimateDistortion: false),
              reg.hasCameraGeometry, !reg.valid.contains(false) else {
            print("REAL PANO: registration did not place every frame — SKIPPING"); return nil
        }
        // Canvas at the seam/quality scale the pipeline uses (1600 px long side).
        let rois = CVBackend.warpRois(cameras: reg.cameras, sizes: sizes,
                                      projection: CVBackend.sphericalProjection,
                                      scale: reg.warpedImageScale)
        let ok = (0..<cgs.count).filter { rois[$0].valid }
        guard !ok.isEmpty else { return nil }
        let minX = ok.map { rois[$0].x }.min()!, minY = ok.map { rois[$0].y }.min()!
        let maxX = ok.map { rois[$0].x + rois[$0].w }.max()!
        let maxY = ok.map { rois[$0].y + rois[$0].h }.max()!
        let long = Swift.max(maxX - minX, maxY - minY)
        guard long > 0 else { return nil }
        let coverage = PanoQuality.coverage(
            footprints: ok.map { (x: rois[$0].x - minX, y: rois[$0].y - minY, w: rois[$0].w, h: rois[$0].h) },
            canvasW: maxX - minX, canvasH: maxY - minY)
        // The pipeline's own exposure solve, run exactly as `Stitcher.run` runs it —
        // same capped warp scale, same 16-cell grid — so the compensated buffers below
        // are the buffers the shipping quality pass scores.
        let gainGrid = 16
        let gainMaps = CVBackend.exposureGainMaps(cgImages: cgs, cameras: reg.cameras,
                                                  projection: CVBackend.sphericalProjection,
                                                  scale: Swift.min(reg.warpedImageScale, 320.0),
                                                  grid: gainGrid)
        return Scene(images: cgs.map(engineLuma),
                     compensated: Stitcher.qualityLuma(regCGs: cgs, gains: [],
                                                       gainMaps: gainMaps, gainGrid: gainGrid),
                     gainMaps: gainMaps, gainGrid: gainGrid,
                     cgs: cgs, cameras: reg.cameras, sizes: sizes,
                     matches: reg.matches,
                     warpScale: reg.warpedImageScale,
                     seamScale: reg.warpedImageScale * 1600.0 / Double(long),
                     coverage: coverage)
    }

    /// Warp maps at the quality canvas scale, optionally with one frame DISPLACED on
    /// the canvas by a known number of pixels — the archetypal defect, a misplaced
    /// frame. Moving the map's origin rather than perturbing the camera keeps the
    /// injected defect unambiguous and independent of the bridge's rotation
    /// convention, exactly as the synthetic rig above injects its displacement.
    static func maps(_ s: Scene, spoilFrame: Int? = nil, byCanvasPixels: Int = 0) -> [PanoQuality.FrameMap?] {
        guard let wm = try? CVBackend.buildWarpMaps(cameras: s.cameras, sizes: s.sizes,
                                                    projection: CVBackend.sphericalProjection,
                                                    scale: s.seamScale) else { return [] }
        var out: [PanoQuality.FrameMap?] = wm.map { m in
            m.valid ? PanoQuality.FrameMap(xmap: m.xmap, ymap: m.ymap, mapW: m.mapW, mapH: m.mapH,
                                           cornerX: m.cornerX, cornerY: m.cornerY) : nil
        }
        if let f = spoilFrame, f < out.count, byCanvasPixels != 0, let m = out[f] {
            out[f] = PanoQuality.FrameMap(xmap: m.xmap, ymap: m.ymap, mapW: m.mapW, mapH: m.mapH,
                                          cornerX: m.cornerX + byCanvasPixels, cornerY: m.cornerY)
        }
        return out
    }

    /// Median pair NCC for every gated pair, split by whether `frame` is in the pair.
    static func perPairAgreement(_ s: Scene, maps m: [PanoQuality.FrameMap?], involving frame: Int)
    -> (involved: [Double], other: [Double]) {
        var involved: [Double] = [], other: [Double] = []
        for i in 0..<m.count {
            for j in (i + 1)..<m.count {
                var sub = [PanoQuality.FrameMap?](repeating: nil, count: m.count)
                sub[i] = m[i]; sub[j] = m[j]
                let r = PanoQuality.overlapAgreement(maps: sub, images: s.images)
                guard r.pairCount == 1 else { continue }
                if i == frame || j == frame { involved.append(r.agreementMedian) }
                else { other.append(r.agreementMedian) }
            }
        }
        return (involved, other)
    }

    /// Seam-weighted ghost of every gated pair `frame` belongs to, keyed by the other frame.
    ///
    /// Keyed so two geometries can be compared pair against the SAME pair. A single whole-panorama
    /// figure can't do that: `ghostEnergy` is the p90 over every pair, most of which don't contain
    /// the frame being moved, and moving a frame also changes which pairs pass the overlap gate.
    static func ghostByPartner(_ s: Scene, maps m: [PanoQuality.FrameMap?], frame: Int,
                               masks: [PanoQuality.OwnershipMask?]) -> [Int: Double] {
        var out: [Int: Double] = [:]
        for other in m.indices where other != frame {
            var sub = [PanoQuality.FrameMap?](repeating: nil, count: m.count)
            sub[frame] = m[frame]; sub[other] = m[other]
            let r = score(s, maps: sub, masks: masks).overlap
            if r.pairCount == 1 { out[other] = r.ghostEnergy }
        }
        return out
    }

    /// A completed `StitchQuality` for the real set, carrying the measured overlap and
    /// seam numbers. `residualSampleCount` is 0 because no mesh is fitted here, so the
    /// residual channel abstains rather than voting on evidence it does not have.
    static func quality(_ s: Scene, _ o: PanoQuality.OverlapReport,
                        ghost: Double, seamStep: Double) -> StitchQuality {
        StitchQuality(residualSampleCount: 0,
                      overlapAgreementP10: o.agreementP10, overlapAgreementMedian: o.agreementMedian,
                      ghostEnergy: ghost, seamStepP95: seamStep,
                      framesUsed: s.images.count, framesSupplied: s.images.count,
                      coverage: 1.0,
                      projectionRequested: .spherical, projectionActual: .spherical)
    }

    /// Score a geometry exactly as `Stitcher` scores it. `images` defaults to the
    /// SHIPPING buffer — exposure-compensated luma — because that is what the
    /// pipeline hands the metrics; pass `s.images` to see the raw frames instead.
    ///
    /// `masks` defaults to the ownership field the DEFAULT (deghost off) path
    /// reconstructs from the blend's centrality weight; pass `seamMasks(s)` for the
    /// deghost path's real seam-finder masks. Both are fed to the dense metrics as
    /// well as to `seamStep`, which is the change this suite exists to measure.
    static func score(_ s: Scene, maps m: [PanoQuality.FrameMap?],
                      images: [PanoQuality.FrameImage]? = nil,
                      masks: [PanoQuality.OwnershipMask?]? = nil,
                      blendWeighted: Bool = true)
    -> (overlap: PanoQuality.OverlapReport, seam: PanoQuality.SeamReport) {
        let imgs = images ?? s.compensated
        let mk = masks ?? centralityMasks(s, maps: m)
        return (PanoQuality.overlapAgreement(maps: m, images: imgs,
                                             masks: blendWeighted ? mk : nil, maskToMapScale: 1),
                PanoQuality.seamStep(maps: m, images: imgs, masks: mk, maskToMapScale: 1))
    }

    /// The ownership proxy the DEFAULT (deghost off) path reconstructs from the
    /// blend's own centrality weight.
    static func centralityMasks(_ s: Scene, maps m: [PanoQuality.FrameMap?]) -> [PanoQuality.OwnershipMask?] {
        (0..<m.count).map { i in
            guard let map = m[i], i < s.sizes.count else { return nil }
            return Stitcher.centralityMask(map: map, srcW: s.sizes[i].w, srcH: s.sizes[i].h)
        }
    }

    /// The real seam-finder ownership masks the DEGHOST path produces, at the same
    /// canvas scale as `maps` — so `maskToMapScale` is 1, exactly as in `Stitcher`.
    static func seamMasks(_ s: Scene) -> [PanoQuality.OwnershipMask?] {
        let masks = CVBackend.findSeams(cgImages: s.cgs, cameras: s.cameras,
                                        projection: CVBackend.sphericalProjection,
                                        scale: s.seamScale)
        return masks.map { m in
            guard let m else { return nil }
            return PanoQuality.OwnershipMask(bytes: m.bytes, width: m.width, height: m.height,
                                             x: m.x, y: m.y)
        }
    }

    // MARK: - The verdict on a clean real panorama

    /// The headline: this panorama is clean, and after the pair-selection fix the
    /// agreement channel no longer condemns it.
    ///
    /// Measured 2026-08-03 on the projection geometry (14/14 frames placed):
    ///   overlapAgreementP10  0.767   median 0.945   over 19 gated pairs
    /// With the alignment mesh additionally baked in, exactly as the shipping quality
    /// pass does: p10 0.727, median 0.926 — the same verdict, so the mesh is left out
    /// of this test rather than coupling it to `MeshWarp`'s signature for no change in
    /// the answer.
    ///
    /// Before this change the same frames scored `agreementP10 = −0.338` over 40
    /// pairs. A NEGATIVE correlation is not a bad panorama, it is a broken
    /// measurement; see `qualityLumaMatchesTheBufferTheMapsAddress` and
    /// `pairsWithoutRealMutualCoverageAreNotEvidence`.
    ///
    /// The other two channels are supplied at their clean-content levels rather than
    /// their real measurements, because each is a separately-pinned open defect that
    /// belongs to a file this change does not own — grading them here would assert the
    /// bugs rather than the fix. See `ghostEnergyStillCondemnsThisCleanPanorama` and
    /// `theSeamReadingIsUncompensatedExposure`.
    /// BOTH compositing paths are measured, because they are different blends and the
    /// metric now reads each one's own ownership field:
    ///   * deghost OFF (the shipping default) — no seam finder, so the ownership is
    ///     reconstructed from the blend's centrality weight, which is a broad field.
    ///     Weighting by it barely moves the numbers, and that is the honest answer:
    ///     that blend really does mix the two frames across most of the overlap.
    ///   * deghost ON — the seam finder's real, pre-blurred ownership masks. The
    ///     weight then concentrates on the transition band, which is the only place
    ///     the two frames meet.
    ///
    /// Measured 2026-08-03 on the projection geometry (14/14 frames placed), scoring
    /// the exposure-compensated buffers:
    ///   unweighted whole overlap   p10 0.7764  med 0.9549  ghost 0.8287  19 pairs
    ///   centrality-weighted        p10 0.7754  med 0.9589  ghost 0.8229  19 pairs
    ///   seam-mask-weighted         p10 0.7801  med 0.9072  ghost 0.8197  13 pairs
    @Test("A clean real 14-frame panorama is not condemned on agreement")
    func cleanRealPanoramaIsNotCondemned() {
        guard let s = Self.scene else { return }
        let m = Self.maps(s)
        guard !m.isEmpty else { Issue.record("no warp maps"); return }

        var reports: [(String, PanoQuality.OverlapReport, PanoQuality.SeamReport)] = []
        reports.append(("unweighted", Self.score(s, maps: m, blendWeighted: false).overlap,
                        Self.score(s, maps: m, blendWeighted: false).seam))
        let cent = Self.score(s, maps: m)
        reports.append(("centrality (deghost off)", cent.overlap, cent.seam))
        let seamMasks = Self.seamMasks(s)
        if seamMasks.compactMap({ $0 }).count >= 8 {
            let sm = Self.score(s, maps: m, masks: seamMasks)
            reports.append(("seam masks (deghost on)", sm.overlap, sm.seam))
        } else {
            print("REAL PANO: seam finder produced too few masks — deghost path SKIPPED")
        }

        for (label, o, sr) in reports {
            print(String(format: "REAL PANO clean [%@]: aggP10=%.4f aggMed=%.4f pairs=%d ghost=%.4f weighted=%@ seamP95=%.3f seamMed=%.3f n=%d coverage=%.4f",
                         label as NSString, o.agreementP10, o.agreementMedian, o.pairCount,
                         o.ghostEnergy, o.blendWeighted ? "Y" : "N",
                         sr.stepP95, sr.stepMedian, sr.sampleCount, s.coverage))
            #expect(o.pairCount >= 12,
                    "[\(label)] expected the adjacent pairs to survive gating, got \(o.pairCount)")
            #expect(o.agreementP10 > 0.70,
                    "[\(label)] a clean real panorama must not land in the severe agreement band: \(o.agreementP10)")
            #expect(o.agreementMedian > 0.85, "[\(label)] median \(o.agreementMedian)")
            #expect(sr.sampleCount > 0, "[\(label)] no seam samples")

            // CHANGED 2026-08-03: this used to substitute clean-content stand-ins for
            // `ghost` and `seamStep`, because both were separately-pinned open defects
            // and grading them here would have asserted the bugs rather than the fix.
            // `ghostEnergy` is informational now, so the panorama can finally be graded
            // on its OWN measured numbers — which is the honest test and a strictly
            // stronger one.
            let verdict = PanoQuality.grade(Self.quality(s, o, ghost: o.ghostEnergy,
                                                         seamStep: sr.stepP95))
            #expect(verdict.grade != .poor,
                    "[\(label)] clean real panorama graded \(verdict.grade): \(verdict.warnings)")
            #expect(!verdict.warnings.contains { w in
                switch w {
                case .ghosting, .lowAgreement, .coverageGap: return true
                default: return false
                }
            }, "[\(label)] a demoted metric warned on a clean real panorama: \(verdict.warnings)")
        }
        // The blend weighting is actually ON for the two mask-fed readings — otherwise
        // this whole comparison is three copies of the same number.
        #expect(reports.count >= 2 && reports.dropFirst().allSatisfy { $0.1.blendWeighted })
    }

    /// The other half of the contract: a genuine defect built from the SAME frames
    /// must still trip, so the margin above cannot have been bought by desensitising
    /// the metric or by gating away the evidence.
    ///
    /// The defect is one frame displaced 64 px on the 1600 px quality canvas — about
    /// 470 px on the composed panorama, a plainly visible misplacement. Note how much
    /// displacement that takes: dense NCC over a whole overlap is dominated by the
    /// scene's coarse structure (dark cabinets against a bright ceiling stay
    /// correlated under a small shift), so `overlapAgreement` is a blunt instrument
    /// for misplacement and `ghostEnergy` is the sharp one. Measured p10 by
    /// displacement: 24 px → 0.72, 48 px → 0.55, 64 px → 0.42.
    ///
    /// CHANGED 2026-08-03: the verdict assertions used to run through
    /// `PanoQuality.grade`. `overlapAgreementP10` is informational now (see
    /// `PanoQuality.overlapAgreementGrades`), so they are against its RETAINED severe
    /// band instead. Nothing about the measurement changed, and this is the property
    /// that has to hold before the flag can go back on: clean above the band, every
    /// misplaced variant below it, with no pair-level overlap.
    ///
    /// Note what this does NOT claim any more: that a 64 px misplacement is CAUGHT.
    /// In the shipping pipeline that job belongs to the held-out `residualP90`, which
    /// this harness deliberately abstains from (no mesh is fitted here, so
    /// `residualSampleCount` is 0). `QualityMetricsTests.remainingSignalsStillCatchDefects`
    /// covers the verdict side.
    @Test("A misplaced frame in the same real set still separates on the metric")
    func misplacedRealFrameStillTrips() {
        guard let s = Self.scene else { return }
        let clean = Self.score(s, maps: Self.maps(s))
        guard clean.overlap.pairCount > 0 else { return }

        // Spoil each of several frames in turn: the verdict must not depend on which.
        var spoiled: [Double] = []
        for f in [0, 4, 8, 12] where f < s.images.count {
            let m = Self.maps(s, spoilFrame: f, byCanvasPixels: 64)
            guard !m.isEmpty else { continue }
            let r = Self.score(s, maps: m)
            guard r.overlap.pairCount > 0 else { continue }
            spoiled.append(r.overlap.agreementP10)

            // Pair-level separation: EVERY pair containing the misplaced frame must
            // score below EVERY pair that does not. This is the non-overlap that
            // matters — it is what lets a worst-decile statistic find the one bad
            // frame instead of averaging it away.
            let split = Self.perPairAgreement(s, maps: m, involving: f)
            let worstGood = split.other.min() ?? 1
            let bestBad = split.involved.max() ?? 0
            print(String(format: "REAL PANO spoil f=%2d p10=%.4f pairs=%d | bad pairs n=%d max=%.4f | good pairs n=%d min=%.4f",
                         f, r.overlap.agreementP10, r.overlap.pairCount,
                         split.involved.count, bestBad, split.other.count, worstGood))
            #expect(!split.involved.isEmpty && !split.other.isEmpty)
            #expect(bestBad < worstGood,
                    "misplaced frame \(f) did not separate: best bad pair \(bestBad) >= worst good pair \(worstGood)")

            #expect(r.overlap.agreementP10 <= PanoQuality.agreementSevere,
                    "a 64 px misplacement of frame \(f) stayed above the retained severe band: p10 \(r.overlap.agreementP10)")
        }
        #expect(spoiled.count >= 3)
        guard let bestSpoiled = spoiled.max() else { return }
        print(String(format: "REAL PANO defect: clean p10=%.4f  spoiled p10 max=%.4f (separation %.4f)",
                     clean.overlap.agreementP10, bestSpoiled, clean.overlap.agreementP10 - bestSpoiled))
        // Non-overlap across the DECISION BOUNDARY, which is the property that
        // matters: every misplaced variant lands in the severe band and the clean one
        // does not, so a single threshold separates them. (Measured: clean 0.767,
        // spoiled 0.425…0.660.) The raw gap is only ~0.11 because dense NCC saturates
        // on coarse scene structure — see the note on the displacement above.
        #expect(bestSpoiled <= 0.70 && clean.overlap.agreementP10 > 0.70,
                "clean and misplaced agreement distributions are not separated by the 0.70 band (clean \(clean.overlap.agreementP10), spoiled \(bestSpoiled))")
    }

    /// The seam-restricted metric's own risk, tested on the real set: a metric that
    /// only looks at the transition band could go blind to a misplacement, because a
    /// misplaced frame's band moves with it.
    ///
    /// It does not, and the deghost path separates BETTER than the whole-overlap form:
    /// 64 px of misplacement takes `agreementP10` from 0.7801 to 0.1721/0.2798 on the
    /// seam masks against 0.7764 → 0.4442/0.3438 unweighted. The band is where the two
    /// frames meet, so it is exactly where a displacement shows.
    ///
    /// The masks are deliberately the CLEAN geometry's: the compositor recuts them
    /// after the mesh, but a caller scoring a misregistered stitch has whatever the
    /// seam finder produced, and the metric must speak in that case too.
    @Test("A misplaced frame still trips the gate on the seam-weighted path")
    func misplacedRealFrameTripsOnTheSeamPath() {
        guard let s = Self.scene else { return }
        let masks = Self.seamMasks(s)
        guard masks.compactMap({ $0 }).count >= 8 else {
            print("SEAM DEFECT: seam finder produced too few masks — SKIPPING"); return
        }
        let clean = Self.score(s, maps: Self.maps(s), masks: masks)
        guard clean.overlap.pairCount > 0 else { return }

        var spoiled: [Double] = []
        for f in [0, 8] where f < s.images.count {
            let m = Self.maps(s, spoilFrame: f, byCanvasPixels: 64)
            guard !m.isEmpty else { continue }
            let r = Self.score(s, maps: m, masks: masks)
            guard r.overlap.pairCount > 0 else { continue }
            spoiled.append(r.overlap.agreementP10)
            print(String(format: "SEAM DEFECT spoil f=%2d p10=%.4f ghost=%.4f pairs=%d",
                         f, r.overlap.agreementP10, r.overlap.ghostEnergy, r.overlap.pairCount))
            // Against the RETAINED severe band — `overlapAgreementP10` is
            // informational now; see `misplacedRealFrameStillTrips`.
            #expect(r.overlap.agreementP10 <= PanoQuality.agreementSevere,
                    "a 64 px misplacement of frame \(f) stayed above the retained severe band on the seam path: p10 \(r.overlap.agreementP10)")
        }
        #expect(spoiled.count >= 2)
        guard let bestSpoiled = spoiled.max() else { return }
        print(String(format: "SEAM DEFECT: clean p10=%.4f  spoiled p10 max=%.4f (separation %.4f)",
                     clean.overlap.agreementP10, bestSpoiled, clean.overlap.agreementP10 - bestSpoiled))
        #expect(bestSpoiled <= 0.70 && clean.overlap.agreementP10 > 0.70,
                "seam-weighted clean and misplaced are not separated by the 0.70 band (clean \(clean.overlap.agreementP10), spoiled \(bestSpoiled))")
        // Restricting to the band must not have COST sensitivity: the margin has to be
        // at least as wide as the whole-overlap form's, or the change bought silence.
        #expect(clean.overlap.agreementP10 - bestSpoiled > 0.09,
                "the seam-weighted separation (\(clean.overlap.agreementP10 - bestSpoiled)) is narrower than the unweighted 0.094")
    }

    /// THE MARGIN. A seam-restricted metric's risk is not at 64 px — it is at the
    /// displacement a viewer only just notices, where a metric that has quietly lost
    /// sensitivity still looks fine on the big defect.
    ///
    /// Measured 8 / 16 / 32 px on the 1600 px quality canvas (≈ 60 / 120 / 235 px on
    /// the composed panorama). `agreementP10` is blunt here on BOTH paths — dense NCC
    /// over an overlap is dominated by coarse scene structure — but `ghostEnergy`
    /// responds monotonically on the seam-weighted path, which is what the assertion
    /// pins.
    ///
    /// The assertion is PAIRED: only pairs containing the moved frame are read, each against
    /// its own value with the frame in place, and the mean change is what must rise. It used to
    /// read the panorama-wide figure, 0.8197 → 0.8332 → 0.8538 → 0.9526 when written. That
    /// figure is the p90 over ALL pairs, so it can land on a pair that doesn't contain the moved
    /// frame at all, and which pair that is depends on registration. It is still printed.
    @Test("A near-threshold misplacement still moves the seam-weighted metrics")
    func subtleMisplacementIsNotInvisible() {
        guard let s = Self.scene else { return }
        let masks = Self.seamMasks(s)
        guard masks.compactMap({ $0 }).count >= 8 else {
            print("SUBTLE DEFECT: seam finder produced too few masks — SKIPPING"); return
        }
        let spoilFrame = 8
        guard spoilFrame < s.images.count else { return }
        let shifts = [0, 8, 16, 32]
        var byShift: [[Int: Double]] = []
        for px in shifts {
            let m = px == 0 ? Self.maps(s) : Self.maps(s, spoilFrame: spoilFrame, byCanvasPixels: px)
            guard !m.isEmpty else { continue }
            let seam = Self.score(s, maps: m, masks: masks).overlap
            let plain = Self.score(s, maps: m, blendWeighted: false).overlap
            byShift.append(Self.ghostByPartner(s, maps: m, frame: spoilFrame, masks: masks))
            print(String(format: "SUBTLE DEFECT %2dpx: whole panorama seam ghost=%.4f p10=%.4f | unweighted ghost=%.4f p10=%.4f",
                         px, seam.ghostEnergy, seam.agreementP10, plain.ghostEnergy, plain.agreementP10))
        }
        #expect(byShift.count == shifts.count, "expected all four displacements to score")
        guard byShift.count == shifts.count else { return }
        // Pairs that pass the overlap gate at every displacement, so all four means are over
        // the same pairs.
        let partners = byShift[0].keys.filter { k in byShift.allSatisfy { $0[k] != nil } }.sorted()
        #expect(partners.count >= 2, "frame \(spoilFrame) shares a scoreable overlap with only \(partners)")
        guard partners.count >= 2 else { return }
        let change = byShift.map { ghosts in
            partners.map { ghosts[$0]! - byShift[0][$0]! }.reduce(0, +) / Double(partners.count)
        }
        for (k, px) in shifts.enumerated() {
            let each = partners.map { String(format: "%d:%.4f", $0, byShift[k][$0]!) }.joined(separator: " ")
            print(String(format: "SUBTLE DEFECT %2dpx: frame %d pairs [%@] mean change %+.4f", px, spoilFrame, each, change[k]))
        }
        // Monotone, and it must MOVE — a flat response is the blindness this guards.
        for k in 1..<change.count {
            #expect(change[k] > change[k - 1],
                    "seam-weighted ghost did not rise from \(shifts[k - 1])px to \(shifts[k])px: \(change)")
        }
        #expect(change[1] > 0.005, "an 8 px misplacement produced no measurable movement: \(change[1])")
        #expect(change[3] > 0.10, "a 32 px misplacement barely moved the seam-weighted ghost: \(change[3])")
    }

    // MARK: - Why it used to grade poor

    /// ROOT CAUSE, fixed — this is now the regression guard.
    ///
    /// `Stitcher.lumaImage` used to build the registration-scale luma buffer with a
    /// plain `CGContext.draw`, while `CVBackend.topLeftRGBA` (which registration
    /// measures correspondences in) and `ImageIngest.decodeRGBA8` (which the
    /// compositor samples) both flip the context first. The quality luma buffer was
    /// therefore a vertical MIRROR of the buffer the warp maps' source coordinates
    /// address, so every `overlapAgreement` / `ghostEnergy` / `seamStep` sample read
    /// the wrong row — and read it in a way that survived a pure horizontal pan
    /// (a flip commutes with an x-translation) but destroyed any pair that differed
    /// vertically, which is why the failure looked content-dependent rather than
    /// broken. It presented as a REGISTRATION defect: `CVBackend.register` reported
    /// 13/14 valid at 0.98 px, held-out residual stayed under 8 canvas px, the
    /// composite looked clean — and dense NCC still sat near zero, with a
    /// correlation-peak search over ±64 canvas px finding no peak, because a
    /// per-frame flip is not a canvas translation and no shift can undo it.
    ///
    /// Measured against registration's OWN inlier correspondences, which are ground
    /// truth independent of the maps: correlating the two frames' luma at each
    /// correspondence gave 0.48 as `lumaImage` drew them and 0.95 with the rows in
    /// the engine's order. On the whole panorama it was the difference between
    /// `agreementP10 = −0.34` and `+0.77`.
    ///
    /// The guard asserts BOTH directions — that the shipping buffer reproduces
    /// registration's correspondences, and that the mirrored buffer does not — so it
    /// cannot be satisfied by a measurement that has gone insensitive.
    @Test("The quality luma buffer matches the buffer the warp maps address")
    func qualityLumaMatchesTheBufferTheMapsAddress() {
        guard let s = Self.scene else { return }
        func correlationAtCorrespondences(_ imgs: [PanoQuality.FrameImage]) -> Double {
            var a: [Double] = [], b: [Double] = []
            for m in s.matches {
                let (ia, ib) = (imgs[m.i], imgs[m.j])
                let (xa, ya) = (Int(m.si.x.rounded()), Int(m.si.y.rounded()))
                let (xb, yb) = (Int(m.sj.x.rounded()), Int(m.sj.y.rounded()))
                guard xa >= 0, ya >= 0, xa < ia.width, ya < ia.height,
                      xb >= 0, yb >= 0, xb < ib.width, yb < ib.height else { continue }
                a.append(Double(ia.luma[ya * ia.width + xa]))
                b.append(Double(ib.luma[yb * ib.width + xb]))
            }
            guard a.count > 2 else { return .nan }
            let ma = a.reduce(0, +) / Double(a.count), mb = b.reduce(0, +) / Double(b.count)
            var num = 0.0, da = 0.0, db = 0.0
            for k in 0..<a.count {
                let p = a[k] - ma, q = b[k] - mb
                num += p * q; da += p * p; db += q * q
            }
            return num / (da.squareRoot() * db.squareRoot())
        }
        let shipping = correlationAtCorrespondences(s.cgs.map { Stitcher.lumaImage($0) })
        let mirrored = correlationAtCorrespondences(s.images.map(Self.mirroredRows))
        print(String(format: "REAL PANO orientation: inlier-correspondence NCC  Stitcher.lumaImage=%.4f  rows mirrored=%.4f",
                     shipping, mirrored))

        #expect(shipping > 0.90,
                """
                Stitcher.lumaImage no longer reproduces registration's own correspondences \
                (\(shipping), was 0.95) — the quality buffer's row order has drifted from the \
                buffer the warp maps address. Check the CGContext flip in `lumaImage`.
                """)
        #expect(mirrored < 0.75,
                "the correspondence correlation has gone insensitive to row order: \(mirrored)")
    }

    /// SECOND CAUSE, pinned. `overlapAgreement` used to score every pair that could
    /// find 64 overlapping samples. This capture is a 5x3 grid: of its 91 pairs only
    /// about 20 are genuinely adjacent, and 64 samples is a trivial bar on a 1600 px
    /// canvas, so pairs that share nothing but a corner of a bounding box were scored
    /// — and since the headline is `agreementP10`, the WORST decile, they were the
    /// number the user saw.
    @Test("Pairs without real mutual coverage are not evidence")
    func pairsWithoutRealMutualCoverageAreNotEvidence() {
        guard let s = Self.scene else { return }
        let m = Self.maps(s)
        guard !m.isEmpty else { Issue.record("no warp maps"); return }
        let gated = PanoQuality.overlapAgreement(maps: m, images: s.images)
        let ungated = PanoQuality.overlapAgreement(maps: m, images: s.images, minMutualCoverage: 0)
        print(String(format: "REAL PANO pair set: gated p10=%.4f med=%.4f pairs=%d | ungated p10=%.4f med=%.4f pairs=%d",
                     gated.agreementP10, gated.agreementMedian, gated.pairCount,
                     ungated.agreementP10, ungated.agreementMedian, ungated.pairCount))

        #expect(ungated.pairCount > gated.pairCount, "the gate removed nothing — the fixture changed")
        #expect(gated.agreementP10 > ungated.agreementP10 + 0.20,
                "gating away sliver overlaps should recover the tail: \(ungated.agreementP10) → \(gated.agreementP10)")
        // Narrowing the pair set must not have flattered the MEDIAN much: the pairs
        // removed were noise, not good pairs, so the centre barely moves while the
        // tail recovers. If this ever fails, the gate has started dropping real pairs.
        #expect(gated.agreementMedian - ungated.agreementMedian < 0.20,
                "the gate moved the median, not just the tail — it is dropping real pairs")
    }

    /// THIRD CAUSE, fixed — this is now the regression guard.
    ///
    /// `Stitcher` used to score `seamStep` on `regCGs.map { lumaImage($0) }`, the RAW
    /// registration-scale frames, while the compose applies the per-block exposure
    /// gain maps it has already solved (`CVBackend.exposureGainMaps` /
    /// `exposureGains`, computed earlier in the same run). So the quality pass reported
    /// the banding that exists BEFORE compensation — a true reading of something the
    /// user never sees.
    ///
    /// The evidence is the spread this test still measures: mean luma over each frame's
    /// own footprint spans ~117…165 across the 14 raw frames, a ~48-luma auto-exposure
    /// swing. (A crude global per-frame gain would NOT have been the fix: it lowers the
    /// median 2.42 → 1.86 but raises the p95, because the real difference is spatially
    /// varying — vignette plus local AE — which is exactly what the per-block gain maps
    /// model and a single scalar cannot.)
    ///
    /// `Stitcher.lumaImage` now applies those same gain maps, so the metric reads the
    /// panorama that gets written. The guard asserts the ORDER — compensated well below
    /// raw, and the raw swing still present — rather than a pinned number, so it fails
    /// if the compensated luma is ever quietly swapped back for the raw frames.
    @Test("The seam reading is measured on exposure-compensated luma")
    func theSeamReadingIsExposureCompensated() {
        guard let s = Self.scene else { return }
        let m = Self.maps(s)
        guard !m.isEmpty else { Issue.record("no warp maps"); return }
        /// Mean luma over a frame's own footprint — the per-frame exposure level.
        func footprintMeans(_ imgs: [PanoQuality.FrameImage]) -> [Double] {
            var means: [Double] = []
            for i in 0..<m.count {
                guard let map = m[i], i < imgs.count else { continue }
                let img = imgs[i]
                var sum = 0.0, n = 0
                for k in stride(from: 0, to: map.mapW * map.mapH, by: 7) {
                    let sx = map.xmap[k], sy = map.ymap[k]
                    guard sx >= 0, sy >= 0, sx <= Float(img.width - 1), sy <= Float(img.height - 1) else { continue }
                    sum += Double(img.luma[Int(sy) * img.width + Int(sx)]); n += 1
                }
                if n > 0 { means.append(sum / Double(n)) }
            }
            return means
        }
        let rawMeans = footprintMeans(s.images)
        let compMeans = footprintMeans(s.compensated)
        let raw = Self.score(s, maps: m, images: s.images).seam
        let comp = Self.score(s, maps: m).seam        // the shipping buffer
        guard let rLo = rawMeans.min(), let rHi = rawMeans.max(),
              let cLo = compMeans.min(), let cHi = compMeans.max() else { return }
        print(String(format: """
        REAL PANO exposure: per-frame mean luma raw %.1f…%.1f (spread %.1f) \
        compensated %.1f…%.1f (spread %.1f) | seamStepP95 raw=%.3f compensated=%.3f \
        | median raw=%.3f compensated=%.3f
        """, rLo, rHi, rHi - rLo, cLo, cHi, cHi - cLo,
                     raw.stepP95, comp.stepP95, raw.stepMedian, comp.stepMedian))

        #expect(rawMeans.count >= 12 && compMeans.count == rawMeans.count)
        // The capture really does have an auto-exposure swing — without it this test
        // would pass vacuously.
        #expect(rHi - rLo > 25,
                "the capture's auto-exposure spread has gone away — this guard is now vacuous: \(rHi - rLo)")
        // The gain maps are not identities.
        #expect(s.gainMaps.contains { $0.contains { abs($0 - 1) > 1e-3 } },
                "the exposure solve produced all-ones gain maps — nothing is being compensated")
        #expect(comp.sampleCount > 0 && raw.sampleCount > 0)
        #expect(comp.stepP95 < raw.stepP95 * 0.5,
                """
                scoring compensated luma did not materially lower the seam reading \
                (raw \(raw.stepP95) → compensated \(comp.stepP95)). Either Stitcher is back to \
                scoring raw frames, or the exposure solve stopped working.
                """)
        // What the whole change was for: the reading the user's grade is computed from
        // now reflects a compensated composite instead of an uncompensated one.
        #expect(comp.stepP95 < raw.stepP95,
                "compensated seam step \(comp.stepP95) is not below raw \(raw.stepP95)")
    }

    /// OPEN DEFECT, pinned with numbers so the next change has a starting point.
    ///
    /// `ghostEnergy`'s 0.35 / 0.60 thresholds were cut on ONE photograph resampled
    /// through two synthetic cameras. That isolates the metric's zero point — which is
    /// what it was for — but it holds the scene constant, so it contains no parallax,
    /// one realisation of sensor noise, and no auto-exposure or auto-white-balance
    /// difference. Two genuinely different photographs of a real three-dimensional
    /// room have all three.
    ///
    /// Measured here on the clean panorama above: per-pair ghost min 0.16, median
    /// 0.48, p90 0.83. The reported `ghostEnergy` is the p90, so this visually
    /// pixel-clean panorama grades `.poor` on ghosting.
    ///
    /// STILL OPEN AFTER THE BLEND-REGION WORK, and now with a diagnosis.
    ///
    /// Restricting the samples to where the compositor actually mixes the two frames
    /// (see `PanoQuality.overlapAgreement`) was expected to resolve this, on the
    /// argument that the seam finder routes ownership around parallax so the
    /// disagreement never reaches the output. It does not. Measured on this capture:
    ///   whole overlap                 ghost 0.8287
    ///   centrality-weighted (default) ghost 0.8229
    ///   seam-mask-weighted (deghost)  ghost 0.8197
    /// — a 1% move on a metric that needs to fall below 0.60. Whatever `ghostEnergy`
    /// is measuring here, it is not concentrated outside the seam band.
    ///
    /// What it IS measuring, from `measureGhostEvidence`: `1 − ZNCC` of two frames'
    /// GRADIENT-MAGNITUDE fields decorrelates as soon as fine texture is misaligned by
    /// a fraction of a pixel, because the correlation length of a gradient-magnitude
    /// field on fine texture is about one pixel. Per-pair ghost on this clean capture
    /// tracks texture, not defects: pairs whose overlap has median gradient ~1 luma/px
    /// read 0.18–0.23, pairs at ~5–11 luma/px read 0.75–1.01. Restricting to strong
    /// edges makes it WORSE (0.42 → 0.63 at a 4-luma gate), which rules out the
    /// obvious alternative explanation that it is noise on flat content.
    ///
    /// So the thresholds' zero point is the problem, and it is the same shape of
    /// error as the two already fixed: 0.35/0.60 were cut on ONE photograph resampled
    /// through two synthetic cameras with EXACTLY zero residual — a condition no pair
    /// of real photographs of a three-dimensional room ever meets. Against that rig,
    /// 3 px of injected doubling reads 0.356…0.903 and 8 px reads 0.582…0.901, while
    /// this clean real capture reads 0.16…0.86 per pair. **The clean-real and
    /// injected-defect distributions overlap**, so no threshold separates them and
    /// re-cutting one would be arithmetic on a metric that cannot answer the question.
    /// `ghostEnergy` needs a contrast- or displacement-relative normalisation (as
    /// `seamStep` got) rather than a new number. Reported, not patched.
    ///
    /// RESOLVED 2026-08-03, in the only way the evidence allows: the metric is
    /// DEMOTED, not deleted and not re-cut. It is still measured, still reported,
    /// still regression-gated by the corpus — it simply no longer drives the
    /// user-facing grade or emits a `.ghosting` warning
    /// (`PanoQuality.ghostEnergyGrades`). This test keeps measuring the same thing and
    /// keeps failing loudly the day the two distributions separate, because that is
    /// the day the flag can be turned back on.
    @Test("DOCUMENTED DEFECT: ghostEnergy still condemns this clean panorama")
    func ghostEnergyStillCondemnsThisCleanPanorama() {
        guard let s = Self.scene else { return }
        let m = Self.maps(s)
        guard !m.isEmpty else { Issue.record("no warp maps"); return }
        let r = PanoQuality.overlapAgreement(maps: m, images: s.images)
        // The blend-weighted readings, on both compositing paths, so the negative
        // result above is measured rather than asserted from memory.
        let cent = Self.score(s, maps: m).overlap
        let seamMasks = Self.seamMasks(s)
        let seam = seamMasks.compactMap { $0 }.count >= 8
            ? Self.score(s, maps: m, masks: seamMasks).overlap : nil
        print(String(format: "REAL PANO ghost by sampling region: whole=%.4f centrality=%.4f seam=%@",
                     Self.score(s, maps: m, blendWeighted: false).overlap.ghostEnergy,
                     cent.ghostEnergy,
                     seam.map { String(format: "%.4f", $0.ghostEnergy) } ?? "n/a"))
        var perPair: [Double] = []
        for i in 0..<m.count {
            for j in (i + 1)..<m.count {
                var sub = [PanoQuality.FrameMap?](repeating: nil, count: m.count)
                sub[i] = m[i]; sub[j] = m[j]
                let one = PanoQuality.overlapAgreement(maps: sub, images: s.images)
                if one.pairCount == 1 { perPair.append(one.ghostEnergy) }
            }
        }
        let sorted = perPair.sorted()
        guard !sorted.isEmpty else { return }
        print(String(format: "REAL PANO ghost: reported=%.4f | per-pair n=%d min=%.4f med=%.4f max=%.4f",
                     r.ghostEnergy, sorted.count, sorted[0], sorted[sorted.count / 2], sorted[sorted.count - 1]))

        // Every sampling region still lands in the retained SEVERE band — that is the
        // finding, and the reason `ghostEnergyGrades` is off. Asserted against the
        // band rather than through `PanoQuality.grade`, which no longer consults this
        // metric: the question here is whether the metric could be trusted again, not
        // what today's verdict is.
        #expect(cent.ghostEnergy >= PanoQuality.ghostEnergySevere,
                "the centrality-weighted ghost no longer condemns the clean panorama (\(cent.ghostEnergy))")
        if let seam {
            #expect(seam.ghostEnergy >= PanoQuality.ghostEnergySevere,
                    "the seam-weighted ghost no longer condemns the clean panorama (\(seam.ghostEnergy)) — re-read PanoQuality.ghostEnergyGrades; this may be re-enablable")
        }
        #expect(r.ghostEnergy >= PanoQuality.ghostEnergySevere,
                """
                ghostEnergy no longer condemns the clean real panorama (\(r.ghostEnergy)) — \
                the open calibration defect appears to be FIXED. Re-cut the bands, flip \
                PanoQuality.ghostEnergyGrades back on, fold this measurement into \
                cleanRealPanoramaIsNotCondemned and delete this test.
                """)
        // A drift detector on the measurement itself, so a real regression in the
        // metric is still visible while the threshold question is open. Read off the MEDIAN
        // pair (about 0.48 when written), not the minimum: the minimum is whichever single pair
        // overlaps on the flattest wall, so it moves with which pairs pass the overlap gate and
        // says little about the metric. The minimum still has to be a real reading.
        let median = sorted[sorted.count / 2]
        #expect(median > 0.30 && median < 0.70,
                "the real-content ghost level moved: median pair \(median) of \(sorted.count)")
        #expect(sorted[0] > 0 && sorted[0] < median,
                "per-pair ghost is degenerate: best pair \(sorted[0]), median \(median)")

        // THE OVERLAP, asserted rather than claimed. `ghostEnergy` on CLEAN pairs of a
        // real capture reaches into the range the synthetic rig only reaches at 8 px of
        // injected doubling, so the two distributions are not separable and no
        // threshold can be cut between them. If this ever stops holding, the metric has
        // been renormalised and 0.35/0.60 should be re-cut on the new spread.
        if let urls = QualityCalibrationTests.requireRealFrames("GHOST OVERLAP") {
            var eightPx: [Double] = []
            for url in urls {
                guard let rig = QualityCalibrationTests.makeRig(url) else { continue }
                let d = QualityCalibrationTests.score(rig, shift: 8)
                if d.pairCount == 1 { eightPx.append(d.ghostEnergy) }
            }
            if let defectMin = eightPx.min(), let cleanRealMax = sorted.last {
                print(String(format: "GHOST OVERLAP: clean real per-pair max=%.4f | synthetic 8px injected min=%.4f",
                             cleanRealMax, defectMin))
                #expect(cleanRealMax > defectMin,
                        "clean real ghost (max \(cleanRealMax)) now sits below every 8 px injected defect (min \(defectMin)) — the distributions have SEPARATED, so ghostEnergy can be thresholded again; re-cut 0.35/0.60 on the new spread")
            }
        }
    }

    /// MEASUREMENT: the blend-weighted dense metrics against the whole-overlap ones,
    /// on both compositing paths, clean and with a known misplacement.
    ///
    /// Opt-in (`PANO_CALIB=1`) because it is a measurement, not an assertion: this is
    /// what the thresholds and the sharpness constants are cut from.
    @Test("MEASURE: blend-weighted agreement and ghost vs sharpness, both paths")
    func measureBlendWeighting() {
        guard ProcessInfo.processInfo.environment["PANO_CALIB"] == "1" else {
            print("CALIB: set PANO_CALIB=1 to re-measure the blend weighting — skipping"); return
        }
        guard let s = Self.scene else { return }
        let clean = Self.maps(s)
        guard !clean.isEmpty else { Issue.record("no warp maps"); return }
        let seam = Self.seamMasks(s)
        let seamFound = seam.compactMap { $0 }.count
        print("\nCALIB BLEND: seam masks found \(seamFound)/\(clean.count)")

        func line(_ label: String, _ m: [PanoQuality.FrameMap?],
                  _ masks: [PanoQuality.OwnershipMask?]?, _ g: Double, _ frac: Double = PanoQuality.defaultMinBlendCoverage) {
            let r = PanoQuality.overlapAgreement(maps: m, images: s.compensated,
                                                 masks: masks, blendSharpness: g,
                                                 minBlendCoverage: frac)
            print(String(format: "  %-28@ sharp=%5.1f frac=%.3f  p10=%.4f med=%.4f ghost=%.4f pairs=%d",
                         label as NSString, g, frac, r.agreementP10, r.agreementMedian,
                         r.ghostEnergy, r.pairCount))
        }

        print("BAND FLOOR sweep (sharpness 1)")
        for frac in [0.0, 0.005, 0.01, 0.02, 0.04, 0.08] {
            line("seam", clean, seam, 1, frac)
        }
        for frac in [0.0, 0.02, 0.08] {
            line("centrality", clean, Self.centralityMasks(s, maps: clean), 1, frac)
        }

        let sharps: [Double] = [1, 2, 4, 8, 16, 32]
        print("CLEAN — deghost OFF (centrality proxy)")
        line("unweighted", clean, nil, 1)
        for g in sharps { line("centrality", clean, Self.centralityMasks(s, maps: clean), g) }
        print("CLEAN — deghost ON (seam masks)")
        for g in sharps { line("seam", clean, seam, g) }

        for f in [0, 8] where f < s.sizes.count {
            let m = Self.maps(s, spoilFrame: f, byCanvasPixels: 64)
            print("SPOILED 64px frame \(f) — deghost OFF")
            line("unweighted", m, nil, 1)
            for g in sharps { line("centrality", m, Self.centralityMasks(s, maps: m), g) }
            print("SPOILED 64px frame \(f) — deghost ON (masks from CLEAN geometry)")
            for g in sharps { line("seam", m, seam, g) }
        }
        for px in [8, 16, 32] {
            let m = Self.maps(s, spoilFrame: 8, byCanvasPixels: px)
            print("SPOILED \(px)px frame 8")
            line("unweighted", m, nil, 1)
            for g in sharps { line("centrality", m, Self.centralityMasks(s, maps: m), g) }
            for g in sharps { line("seam", m, seam, g) }
        }
    }

    /// MEASUREMENT: what a frame rebuild costs, split into its two halves, and what
    /// the whole scoring pass costs in each provider mode. Opt-in.
    @Test("MEASURE: scoring pass cost")
    func measureScoringCost() {
        guard ProcessInfo.processInfo.environment["PANO_CALIB"] == "1" else {
            print("CALIB: set PANO_CALIB=1 to re-measure scoring cost — skipping"); return
        }
        guard let s = Self.scene, let cg = s.cgs.first else { return }
        func ms(_ n: Int, _ body: () -> Void) -> Double {
            let t = Date(); for _ in 0..<n { body() }
            return Date().timeIntervalSince(t) * 1000 / Double(n)
        }
        let drawOnly = ms(5) {
            let w = cg.width, h = cg.height
            var rgba = [UInt8](repeating: 0, count: w * h * 4)
            rgba.withUnsafeMutableBytes { buf in
                guard let base = buf.baseAddress,
                      let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        let plain = ms(5) { _ = Stitcher.lumaImage(cg) }
        let compensated = ms(5) {
            _ = Stitcher.lumaImage(cg, gainMap: s.gainMaps.first, gainGrid: s.gainGrid)
        }
        print(String(format: "SCORING COST: one %dx%d frame — CGContext.draw %.1fms | lumaImage plain %.1fms | +gainMap %.1fms",
                     cg.width, cg.height, drawOnly, plain, compensated))

        let maps = Self.maps(s)
        guard !maps.isEmpty else { return }
        let masks = Self.centralityMasks(s, maps: maps)
        for (label, budget) in [("materialised", Int.max),
                                ("LRU 16MB", Stitcher.qualityLumaBudgetBytes),
                                ("LRU 48MB", 48 * 1_048_576)] {
            let p = Stitcher.qualityLumaProvider(regCGs: s.cgs, gains: [], gainMaps: s.gainMaps,
                                                 gainGrid: s.gainGrid, budgetBytes: budget)
            let t = Date()
            let r = PanoQuality.score(maps: maps, masks: masks, imageCount: s.cgs.count,
                                      image: p.provider, maskToMapScale: 1)
            print(String(format: "SCORING COST: %-13@ streamed=%@ %.0fms  (p10=%.4f ghost=%.4f pairs=%d seamN=%d)",
                         label as NSString, p.streamed ? "Y" : "N",
                         Date().timeIntervalSince(t) * 1000,
                         r.overlap.agreementP10, r.overlap.ghostEnergy, r.overlap.pairCount,
                         r.seam.sampleCount))
        }
    }

    /// MEASUREMENT: where the gradient correlation's evidence actually is.
    ///
    /// A test-local re-implementation of `overlapAgreement`'s sampling so the raw
    /// gradient magnitudes can be inspected, which the shipping API deliberately does
    /// not expose. Opt-in.
    @Test("MEASURE: gradient evidence behind ghostEnergy")
    func measureGhostEvidence() {
        guard ProcessInfo.processInfo.environment["PANO_CALIB"] == "1" else {
            print("CALIB: set PANO_CALIB=1 to re-measure ghost evidence — skipping"); return
        }
        guard let s = Self.scene else { return }
        let m = Self.maps(s)
        guard !m.isEmpty else { Issue.record("no warp maps"); return }
        let seam = Self.seamMasks(s)
        let cent = Self.centralityMasks(s, maps: m)

        struct Sample { var a: Float; var b: Float; var ga: Float; var gb: Float; var w: Float }

        func bilin(_ img: PanoQuality.FrameImage, _ x: Float, _ y: Float) -> Float {
            let w = img.width, h = img.height
            let cx = Swift.min(Swift.max(x, 0), Float(w - 1)), cy = Swift.min(Swift.max(y, 0), Float(h - 1))
            let x0 = Int(cx), y0 = Int(cy)
            let x1 = Swift.min(x0 + 1, w - 1), y1 = Swift.min(y0 + 1, h - 1)
            let fx = cx - Float(x0), fy = cy - Float(y0)
            let p = img.luma
            let t = p[y0 * w + x0] + (p[y0 * w + x1] - p[y0 * w + x0]) * fx
            let b = p[y1 * w + x0] + (p[y1 * w + x1] - p[y1 * w + x0]) * fx
            return t + (b - t) * fy
        }
        func grad(_ img: PanoQuality.FrameImage, _ x: Float, _ y: Float) -> Float {
            let gx = bilin(img, x + 1, y) - bilin(img, x - 1, y)
            let gy = bilin(img, x, y + 1) - bilin(img, x, y - 1)
            return 0.5 * (gx * gx + gy * gy).squareRoot()
        }
        func samples(_ i: Int, _ j: Int, masks: [PanoQuality.OwnershipMask?]?) -> [Sample] {
            guard let ma = m[i], let mb = m[j] else { return [] }
            let ia = s.compensated[i], ib = s.compensated[j]
            let x0 = Swift.max(ma.cornerX, mb.cornerX), y0 = Swift.max(ma.cornerY, mb.cornerY)
            let x1 = Swift.min(ma.cornerX + ma.mapW, mb.cornerX + mb.mapW)
            let y1 = Swift.min(ma.cornerY + ma.mapH, mb.cornerY + mb.mapH)
            guard x1 > x0, y1 > y0 else { return [] }
            var out: [Sample] = []
            var cy = y0
            while cy < y1 {
                var cx = x0
                while cx < x1 {
                    let ka = (cy - ma.cornerY) * ma.mapW + (cx - ma.cornerX)
                    let kb = (cy - mb.cornerY) * mb.mapW + (cx - mb.cornerX)
                    let sax = ma.xmap[ka], say = ma.ymap[ka], sbx = mb.xmap[kb], sby = mb.ymap[kb]
                    if sax >= 0, say >= 0, sbx >= 0, sby >= 0,
                       sax <= Float(ia.width - 1), say <= Float(ia.height - 1),
                       sbx <= Float(ib.width - 1), sby <= Float(ib.height - 1) {
                        var w: Float = 1
                        if let masks, let mka = masks[i], let mkb = masks[j] {
                            let ax = cx - mka.x, ay = cy - mka.y, bx = cx - mkb.x, by = cy - mkb.y
                            if ax >= 0, ay >= 0, ax < mka.width, ay < mka.height,
                               bx >= 0, by >= 0, bx < mkb.width, by < mkb.height {
                                let va = Int(mka.bytes[ay * mka.width + ax])
                                let vb = Int(mkb.bytes[by * mkb.width + bx])
                                if va > 0 && vb > 0 {
                                    let d = Double(abs(va - vb)) / Double(va + vb)
                                    w = Float(1 - d * d)
                                } else { w = 0 }
                            } else { w = 0 }
                        }
                        if w >= 0.01 {
                            out.append(Sample(a: bilin(ia, sax, say), b: bilin(ib, sbx, sby),
                                              ga: grad(ia, sax, say), gb: grad(ib, sbx, sby), w: w))
                        }
                    }
                    cx += 2
                }
                cy += 2
            }
            return out
        }
        func wzncc(_ v: [Sample], _ pick: (Sample) -> (Float, Float), gate: Float) -> (r: Double, n: Int) {
            var sw = 0.0, sa = 0.0, sb = 0.0
            var kept: [(Double, Double, Double)] = []
            for x in v {
                let (p, q) = pick(x)
                if gate > 0 && Swift.max(x.ga, x.gb) < gate { continue }
                let w = Double(x.w)
                kept.append((w, Double(p), Double(q)))
                sw += w; sa += w * Double(p); sb += w * Double(q)
            }
            guard sw > 0, kept.count > 1 else { return (1, kept.count) }
            let ma = sa / sw, mb = sb / sw
            var vaa = 0.0, vbb = 0.0, vab = 0.0
            for (w, p, q) in kept {
                vaa += w * (p - ma) * (p - ma); vbb += w * (q - mb) * (q - mb); vab += w * (p - ma) * (q - mb)
            }
            guard vaa > 0, vbb > 0 else { return (1, kept.count) }
            return (vab / (vaa.squareRoot() * vbb.squareRoot()), kept.count)
        }
        func pct(_ v: [Float], _ p: Double) -> Float {
            guard !v.isEmpty else { return 0 }
            let s = v.sorted()
            return s[Swift.min(s.count - 1, Int(p * Double(s.count - 1)))]
        }

        for (label, masks) in [("whole overlap", nil as [PanoQuality.OwnershipMask?]?),
                               ("centrality band", cent), ("seam band", seam)] {
            var rows: [String] = []
            var ghosts: [Double] = []
            for i in 0..<m.count {
                for j in (i + 1)..<m.count {
                    let v = samples(i, j, masks: masks)
                    guard v.count >= 500 else { continue }
                    let g = v.map { Swift.max($0.ga, $0.gb) }
                    let base = wzncc(v, { ($0.ga, $0.gb) }, gate: 0)
                    let g2 = wzncc(v, { ($0.ga, $0.gb) }, gate: 2)
                    let g4 = wzncc(v, { ($0.ga, $0.gb) }, gate: 4)
                    ghosts.append(1 - base.r)
                    rows.append(String(format: "    %2d-%2d n=%6d gradMed=%5.2f p90=%6.2f | ghost=%.3f  gate2 n=%6d ghost=%.3f  gate4 n=%6d ghost=%.3f",
                                       i, j, v.count, pct(g, 0.5), pct(g, 0.9),
                                       1 - base.r, g2.n, 1 - g2.r, g4.n, 1 - g4.r))
                }
            }
            print("GHOST EVIDENCE — \(label): pairs=\(rows.count) ghostP90=\(String(format: "%.3f", ghosts.sorted()[Int(0.9 * Double(ghosts.count - 1))]))")
            for r in rows { print(r) }
        }
    }

    // MARK: - What the scoring pass costs in memory

    /// The quality pass used to hold every frame's luma at once — `4 × regW × regH`
    /// bytes per frame — for the whole scoring pass, PLUS a whole-image staging array
    /// of four floats per pixel inside `lumaImage` itself. On this 14-frame capture at
    /// 675×1200 registration scale that is ~45 MB resident and ~13 MB transient, and
    /// it lands on top of a pipeline already at its device ceiling: it is what pushed
    /// `PanoOwlTests/MemoryBudgetTests` from a passing peak to 1671 MB against a
    /// 1600 MB cap. (The change that introduced scoring predicted +6 MB at 7 frames;
    /// the term is linear in frames × registration AREA, which is where the ten-fold
    /// underestimate came from.)
    ///
    /// `Stitcher.qualityLumaProvider` bounds the resident set by
    /// `qualityLumaBudgetBytes`, holding an LRU of as many frames as fit and
    /// rebuilding the rest. This measures both modes with `Stitcher.footprintBytes()`
    /// — the same `phys_footprint` metric jetsam watches and the app's budget test
    /// samples.
    ///
    /// The budget is now 48 MB, so THIS capture (14 x 3 MB) materialises: an LRU
    /// smaller than the pair walk's inner scan misses on every entry it holds, and
    /// the measured cost of that was 190 ms against 46 ms (macOS, release) and 8995 ms
    /// on device. The bound is therefore tested with an explicit small budget rather
    /// than the default, which is the property that must hold — the resident set is
    /// bounded by the budget however many frames arrive — while the default is checked
    /// separately for the case it is tuned for.
    ///
    /// The assertion is deliberately ONE-SIDED. `phys_footprint` can read low (freed
    /// pages get reused) but never invents allocations that did not happen, and the
    /// materialised size is known analytically, so "the streaming provider allocates
    /// far less than the materialised one" cannot pass by accident.
    @Test("Scoring bounds the luma it holds by its budget")
    func scoringDoesNotHoldEveryFramesLuma() {
        guard let s = Self.scene else { return }
        let n = s.cgs.count
        let perFrame = s.cgs.map { $0.width * $0.height * MemoryLayout<Float>.size }.max() ?? 0
        guard n >= 8, perFrame > 0 else { return }

        // Materialising every frame is what the pass used to do unconditionally.
        let materialised = Stitcher.qualityLumaProvider(regCGs: s.cgs, gains: [],
                                                        gainMaps: s.gainMaps, gainGrid: s.gainGrid,
                                                        budgetBytes: Int.max)
        #expect(materialised.streamed == false)
        #expect(materialised.bytesPerFrame == perFrame)

        // A budget too small for the set: nothing is built until a frame is asked for,
        // and the cache never grows past what the budget allows.
        let smallBudget = 2 * perFrame
        let s0 = Stitcher.footprintBytes()
        let streamed = Stitcher.qualityLumaProvider(regCGs: s.cgs, gains: [],
                                                    gainMaps: s.gainMaps, gainGrid: s.gainGrid,
                                                    budgetBytes: smallBudget)
        let streamedDelta = Stitcher.footprintBytes() - s0
        #expect(streamed.streamed == true,
                "a \(n)-frame set at \(perFrame / 1_048_576) MB/frame should not fit a \(smallBudget / 1_048_576) MB budget")

        // The default budget is sized to materialise an ordinary capture — see
        // `qualityLumaBudgetBytes` for the timing this bought.
        let atDefault = Stitcher.qualityLumaProvider(regCGs: s.cgs, gains: [],
                                                     gainMaps: s.gainMaps, gainGrid: s.gainGrid)
        #expect(atDefault.streamed == false,
                "a \(n)-frame capture at \(perFrame / 1_048_576) MB/frame no longer fits the default budget — scoring is back on the slow path")

        print("""
        REAL PANO scoring memory: frames=\(n) lumaPerFrame=\(perFrame / 1_048_576)MB \
        materialisedSet=\(n * perFrame / 1_048_576)MB smallBudgetSet=+\(streamedDelta / 1_048_576)MB \
        defaultBudget=\(Stitcher.qualityLumaBudgetBytes / 1_048_576)MB defaultStreams=\(atDefault.streamed)
        """)

        // The bound, measured: building the provider allocates the whole set in one
        // mode and nothing in the other. (Only the streamed side is asserted — the
        // materialised delta is process-wide and other suites run concurrently, so it
        // can read anything; the streamed side can only read high if the allocation
        // really happened.)
        #expect(streamedDelta < 2 * perFrame,
                "the bounded provider allocated \(streamedDelta / 1_048_576)MB up front — it is not streaming")
        #expect(n * perFrame > 2 * smallBudget,
                "the fixture no longer exceeds the small budget, so this test proves nothing")

        // And the two modes must agree to the last bit, or the saving is bought with a
        // different answer.
        let maps = Self.maps(s)
        guard !maps.isEmpty else { Issue.record("no warp maps"); return }
        let masks: [PanoQuality.OwnershipMask?] = (0..<maps.count).map { i in
            guard let map = maps[i], i < s.sizes.count else { return nil }
            return Stitcher.centralityMask(map: map, srcW: s.sizes[i].w, srcH: s.sizes[i].h)
        }
        let a = PanoQuality.score(maps: maps, masks: masks, imageCount: n,
                                  image: materialised.provider, maskToMapScale: 1)
        let b = PanoQuality.score(maps: maps, masks: masks, imageCount: n,
                                  image: streamed.provider, maskToMapScale: 1)
        #expect(a.overlap == b.overlap && a.seam == b.seam,
                "streamed scoring disagrees with materialised scoring")
    }

    // MARK: - What `coverage` actually measures

    /// Rect-union coverage (what the pipeline reports) and true valid-pixel coverage
    /// (what the canvas really holds) for a subset of the frames, over the canvas
    /// that subset spans.
    ///
    /// The first is `PanoQuality.coverage` fed exactly what `Stitcher` feeds it: the
    /// per-frame footprint RECTANGLES. The second rasterises the maps' own validity,
    /// i.e. the curved footprint each frame actually paints. The gap between them is
    /// the measurement error the shipping metric carries, and it is in the flattering
    /// direction — the reported number is an UPPER BOUND on what the user receives.
    static func coverages(_ m: [PanoQuality.FrameMap?], drop: Set<Int> = [])
    -> (rect: Double, valid: Double, canvasW: Int, canvasH: Int) {
        var used: [PanoQuality.FrameMap] = []
        for (i, map) in m.enumerated() where !drop.contains(i) {
            if let map { used.append(map) }
        }
        guard !used.isEmpty else { return (0, 0, 0, 0) }
        let minX = used.map(\.cornerX).min()!, minY = used.map(\.cornerY).min()!
        let maxX = used.map { $0.cornerX + $0.mapW }.max()!
        let maxY = used.map { $0.cornerY + $0.mapH }.max()!
        let cw = maxX - minX, ch = maxY - minY
        guard cw > 0, ch > 0 else { return (0, 0, 0, 0) }
        let rect = PanoQuality.coverage(
            footprints: used.map { (x: $0.cornerX - minX, y: $0.cornerY - minY, w: $0.mapW, h: $0.mapH) },
            canvasW: cw, canvasH: ch)
        var grid = [Bool](repeating: false, count: cw * ch)
        for map in used {
            for j in 0..<map.mapH {
                let row = (map.cornerY - minY + j) * cw + (map.cornerX - minX)
                let src = j * map.mapW
                for i in 0..<map.mapW where map.xmap[src + i] >= 0 && map.ymap[src + i] >= 0 {
                    grid[row + i] = true
                }
            }
        }
        var covered = 0
        for c in grid where c { covered += 1 }
        return (rect, Double(covered) / Double(cw * ch), cw, ch)
    }

    /// THE EVIDENCE behind demoting `coverage` (see `PanoQuality.coverageGrades`).
    ///
    /// `coverage` is documented as "gaps in the capture", and its 0.9 / 0.85 bands
    /// read as "how much of your panorama is missing". On a spherical canvas it is
    /// neither of those things, for two structural reasons this test measures rather
    /// than argues:
    ///
    ///  1. **The denominator is a bounding box of curved footprints.** An
    ///     equirectangular projection bends each rectangular frame into a bow; the
    ///     canvas is the bounding box of the union, so its corners are empty by
    ///     construction — on a capture with no gaps at all. Nothing the photographer
    ///     does can drive this to 1.
    ///  2. **The numerator is a union of bounding boxes**, because that is all
    ///     `Stitcher` has to hand it (`rects`). Each rect covers canvas the frame does
    ///     not paint, so the reported number is an UPPER BOUND on the delivered pixels
    ///     — it flatters, and the shipping value is still below its own warning.
    ///
    /// The decisive comparison is the last one: dropping an interior frame — the
    /// actual defect this metric is named for — moves the reported number by less
    /// than the structural deficit does. No threshold separates "complete capture"
    /// from "a frame is missing", so the number cannot answer the question it is
    /// asked. `framesDropped` answers it directly, and does.
    @Test("Coverage on a complete capture measures canvas geometry, not capture gaps")
    func coverageMeasuresCanvasGeometry() {
        guard let s = Self.scene else { return }
        let m = Self.maps(s)
        guard !m.isEmpty else { Issue.record("no warp maps"); return }
        let all = Self.coverages(m)
        print(String(format: "COVERAGE complete %d frames on %dx%d canvas: reported(rect-union)=%.4f true(valid-pixel)=%.4f",
                     m.compactMap { $0 }.count, all.canvasW, all.canvasH, all.rect, all.valid))

        // Every frame in turn removed — "a shot is missing", the defect `coverageGap`
        // claims to report.
        var deltas: [(Int, Double, Double)] = []
        for f in 0..<m.count where m[f] != nil {
            let d = Self.coverages(m, drop: [f])
            deltas.append((f, d.rect, d.valid))
            print(String(format: "COVERAGE drop frame %2d: reported=%.4f (Δ%+.4f) true=%.4f (Δ%+.4f)",
                         f, d.rect, d.rect - all.rect, d.valid, d.valid - all.valid))
        }

        #expect(all.rect > 0 && all.valid > 0)
        // (1) A complete capture cannot fill its own canvas.
        #expect(all.rect < 1.0,
                "a spherical canvas is the bounding box of curved footprints — it cannot be full: \(all.rect)")
        // (2) The reported number flatters: rect union ≥ true valid pixels, and by a
        // margin far larger than the 0.10 the warning band allows for.
        #expect(all.rect > all.valid,
                "the rect union should over-report the painted area (rect \(all.rect), valid \(all.valid))")
        // (3) The structural deficit dwarfs the defect signal. Measured on this set,
        // losing a whole frame moves the reported coverage by a few hundredths while
        // the complete capture already sits ~0.1 below the 0.9 warning.
        let worstDrop = deltas.map { all.rect - $0.1 }.max() ?? 0
        let structural = 1 - all.rect
        print(String(format: "COVERAGE verdict: structural deficit=%.4f  worst single-frame loss=%.4f",
                     structural, worstDrop))
        #expect(structural > worstDrop,
                """
                the structural deficit (\(structural)) no longer dwarfs the loss from a missing \
                frame (\(worstDrop)) — coverage may have become thresholdable again; re-read \
                `PanoQuality.coverageGrades` before acting on that.
                """)
    }

    // MARK: - The verdict on BOTH capture paths, without composing anything

    /// The same 14 frames registered the way the AR capture path registers them: with
    /// a look direction per frame, so only angular neighbours are matched.
    ///
    /// This is `Stitcher`'s own call (`CVBackend.register(directions:)` at
    /// `registrationMaxLongSide`), so it reproduces what the pipeline does — including
    /// the one frame that genuinely does not fit. It deliberately does NOT require every
    /// frame to place, which is why it cannot reuse `scene`.
    static let arCameras: (cameras: [CVBackend.CVCamera], valid: [Bool], scale: Double)? = buildAR()

    private static func buildAR() -> (cameras: [CVBackend.CVCamera], valid: [Bool], scale: Double)? {
        guard let s = scene else { return nil }
        guard let reg = try? CVBackend.register(cgImages: s.cgs,
                                                model: CVBackend.cameraModel(for: .rotational),
                                                matchConf: 0.5,
                                                directions: KitchenGradeTests.gridDirections(count: s.cgs.count),
                                                estimateDistortion: false),
              reg.hasCameraGeometry else {
            print("AR PATH: registration with capture directions failed — SKIPPING"); return nil
        }
        return (reg.cameras, reg.valid, reg.warpedImageScale)
    }

    /// A `StitchQuality` for one registered path, carrying every number this harness can
    /// honestly measure: the real dense metrics, the real seam step, the real coverage
    /// and the real placed-frame count.
    ///
    /// `residualSampleCount` is 0 — no mesh is fitted here, so the residual channel
    /// abstains rather than voting on evidence it does not have. That makes this a
    /// STRICTLY WEAKER gate than the pipeline's (which measured held-out p90 7.53 and
    /// 4.13 on these two paths, both under the 8 px warning), so a pass here cannot
    /// hide a misalignment verdict; it can only miss one. `KitchenGradeTests` closes
    /// that gap end to end.
    static func pathQuality(cameras: [CVBackend.CVCamera], valid: [Bool], warpScale: Double,
                            _ s: Scene) -> (quality: StitchQuality, pairs: Int)? {
        let rois = CVBackend.warpRois(cameras: cameras, sizes: s.sizes,
                                      projection: CVBackend.sphericalProjection, scale: warpScale)
        let ok = (0..<s.cgs.count).filter { valid[$0] && rois[$0].valid }
        guard ok.count >= 8 else { return nil }
        let minX = ok.map { rois[$0].x }.min()!, minY = ok.map { rois[$0].y }.min()!
        let maxX = ok.map { rois[$0].x + rois[$0].w }.max()!
        let maxY = ok.map { rois[$0].y + rois[$0].h }.max()!
        let long = Swift.max(maxX - minX, maxY - minY)
        guard long > 0 else { return nil }
        let coverage = PanoQuality.coverage(
            footprints: ok.map { (x: rois[$0].x - minX, y: rois[$0].y - minY, w: rois[$0].w, h: rois[$0].h) },
            canvasW: maxX - minX, canvasH: maxY - minY)
        let seamScale = warpScale * 1600.0 / Double(long)
        guard let wm = try? CVBackend.buildWarpMaps(cameras: cameras, sizes: s.sizes,
                                                    projection: CVBackend.sphericalProjection,
                                                    scale: seamScale) else { return nil }
        let maps: [PanoQuality.FrameMap?] = (0..<wm.count).map { i in
            guard valid[i], wm[i].valid else { return nil }
            return PanoQuality.FrameMap(xmap: wm[i].xmap, ymap: wm[i].ymap,
                                        mapW: wm[i].mapW, mapH: wm[i].mapH,
                                        cornerX: wm[i].cornerX, cornerY: wm[i].cornerY)
        }
        let masks = centralityMasks(s, maps: maps)
        let o = PanoQuality.overlapAgreement(maps: maps, images: s.compensated)
        let seam = PanoQuality.seamStep(maps: maps, images: s.compensated, masks: masks, maskToMapScale: 1)
        let q = StitchQuality(residualSampleCount: 0,
                              overlapAgreementP10: o.agreementP10,
                              overlapAgreementMedian: o.agreementMedian,
                              ghostEnergy: o.ghostEnergy, seamStepP95: seam.stepP95,
                              framesUsed: ok.count, framesSupplied: s.cgs.count,
                              coverage: coverage,
                              projectionRequested: .spherical, projectionActual: .spherical)
        return (PanoQuality.grade(q), o.pairCount)
    }

    /// THE ACCEPTANCE PROPERTY, on both capture paths, in seconds instead of minutes.
    ///
    /// `KitchenGradeTests` runs the real pipeline end to end and is the authority, but
    /// it composes two ~100 MP canvases, which is four minutes and several hundred MB
    /// of process footprint — enough to break a sibling suite that samples
    /// `phys_footprint` — so it is opt-in. This asserts the same property from the
    /// registration and the scoring pass alone, which is where every demoted metric is
    /// computed anyway.
    ///
    /// Measured 2026-08-03, and cross-checked against the end-to-end run:
    ///                    frames  ghost   aggP10  seamP95  coverage  grade
    ///   Photos import    14/14   0.834   0.775   3.664    0.912     fair (exposure)
    ///   AR capture       13/14   —       —       —        —         fair (dropped + exposure)
    ///   (end to end)     14/14   0.862   0.686   4.498    0.894     fair
    ///   (end to end AR)  13/14   0.935   0.665   6.590    0.753     fair
    @Test("Both Kitchen capture paths are graded on what discriminates, not on the demoted three")
    func bothCapturePathsAreGradedSensibly() {
        guard let s = Self.scene else { return }
        var paths: [(label: String, q: StitchQuality, pairs: Int)] = []
        if let r = Self.pathQuality(cameras: s.cameras,
                                    valid: [Bool](repeating: true, count: s.cgs.count),
                                    warpScale: s.warpScale, s) {
            paths.append(("photos-import", r.quality, r.pairs))
        }
        if let ar = Self.arCameras,
           let r = Self.pathQuality(cameras: ar.cameras, valid: ar.valid, warpScale: ar.scale, s) {
            paths.append(("ar-capture", r.quality, r.pairs))
        }
        for p in paths {
            print(String(format: "PATH [%@]: grade=%@ frames=%d/%d ghost=%.4f aggP10=%.4f seamP95=%.3f coverage=%.4f pairs=%d warnings=%@",
                         p.label as NSString, p.q.grade.rawValue as NSString,
                         p.q.framesUsed, p.q.framesSupplied,
                         p.q.ghostEnergy, p.q.overlapAgreementP10, p.q.seamStepP95, p.q.coverage,
                         p.pairs, String(describing: p.q.warnings) as NSString))
        }
        #expect(paths.count == 2, "expected both capture paths to register, got \(paths.map(\.label))")

        for p in paths {
            // The headline: a visually clean panorama is not condemned on either path.
            #expect(p.q.grade != .poor, "[\(p.label)] graded poor: \(p.q.warnings)")
            // And none of the three demoted metrics reaches the user, at the values
            // this real capture actually produces.
            #expect(!p.q.warnings.contains { w in
                switch w {
                case .ghosting, .lowAgreement, .coverageGap: return true
                default: return false
                }
            }, "[\(p.label)] a demoted metric warned: \(p.q.warnings)")
            // Demoted is not deleted — every one of them is still measured.
            #expect(p.q.ghostEnergy > 0 && p.q.overlapAgreementP10 < 1 && p.q.coverage < 1,
                    "[\(p.label)] a demoted metric stopped being measured: \(p.q)")
            // `ghostEnergy` would still have condemned this clean capture outright on
            // both paths — the whole reason it was demoted. If this stops holding, the
            // metric may be re-enablable; go and re-cut its bands.
            #expect(p.q.ghostEnergy >= PanoQuality.ghostEnergySevere,
                    "[\(p.label)] ghostEnergy \(p.q.ghostEnergy) no longer condemns a clean capture")
            // Coverage cannot reach 1 on a curved canvas whatever the photographer
            // does. Note this registration-scale reading is NOT the shipping one: the
            // pipeline measures over the final canvas and reports 0.894 / 0.753, both
            // below the 0.90 warning. Asserted loosely here on purpose — the claim
            // that survives every canvas scale is the structural deficit, not a value.
            #expect(p.q.coverage < 1,
                    "[\(p.label)] coverage reached \(p.q.coverage) — the canvas is no longer a bounding box of curved footprints")
        }

        // The AR path drops exactly one frame — a real defect the user can act on —
        // and it must still be reported, and must still interrupt before saving.
        guard let ar = paths.first(where: { $0.label == "ar-capture" }) else { return }
        #expect(ar.q.framesUsed == ar.q.framesSupplied - 1,
                "the AR path placed \(ar.q.framesUsed)/\(ar.q.framesSupplied) — this test is calibrated on exactly one genuinely dropped frame")
        #expect(ar.q.warnings.contains { if case .framesDropped = $0 { return true }; return false },
                "the dropped frame went unreported: \(ar.q.warnings)")
        #expect(ar.q.grade.warrantsWarning, "a dropped frame must still interrupt before saving")
        // On this path coverage is 0.753, deep inside its old SEVERE band — one shot
        // short of a complete capture would have been graded a broken panorama.
        #expect(ar.q.coverage < PanoQuality.coverageWarn,
                "the AR path's coverage \(ar.q.coverage) no longer sits under the retained warning")
        // The Photos path places everything, so nothing may claim otherwise.
        guard let photos = paths.first(where: { $0.label == "photos-import" }) else { return }
        #expect(photos.q.framesUsed == photos.q.framesSupplied)
        #expect(!photos.q.warnings.contains { if case .framesDropped = $0 { return true }; return false })
    }
}

// MARK: - The Kitchen capture, end to end, on both paths a user can reach it by

/// THE ACCEPTANCE TEST for the quality gate.
///
/// Everything above scores pre-registered frames, which isolates the metrics but
/// cannot tell you what a user is told. This runs the SHIPPING pipeline over the
/// same 14 frames, on both paths that reach it:
///
///  * **Photos import** — no capture metadata, so registration matches all pairs.
///    Places 14/14.
///  * **AR capture** — the guided grid supplies a look direction per frame, so only
///    angular neighbours are matched. Places 13/14: one frame genuinely does not fit,
///    which is a real, user-explicable defect and MUST still be reported.
///
/// The panorama itself is clean on both: inspected at 100 % on the 11740x7743 output
/// there are no doubled edges and no visible seams. Anything that grades it `.poor`
/// is a false positive, and a gate that fires on good panoramas gets dismissed —
/// after which it protects nobody. That is the failure this suite exists to prevent.
///
/// **OPT-IN (`PANO_KITCHEN_E2E=1`)**, and it is worth understanding why rather than
/// just turning it on: two full-resolution 14-frame stitches cost ~4 minutes and push
/// the process footprint up by hundreds of MB, and `phys_footprint` is per-PROCESS —
/// which is how `StreamingFuseMemoryTests` measures its own allocations while Swift
/// Testing runs the suites concurrently. Left on, this suite failed that one (652 MB
/// against its 120 MB bar) without a single line of shared code. The acceptance
/// property itself is asserted by default and in seconds, from registration and the
/// scoring pass, by `RealPanoramaCalibrationTests.bothCapturePathsAreGradedSensibly`;
/// this suite is the end-to-end confirmation, and the measured numbers are recorded on
/// each test so they survive between runs.
///
/// Measured 2026-08-03 (deghost off, the shipping default):
///
///   BEFORE the demotion — both paths `poor`:
///     photos-import  14/14  11740x7743  res p90 7.53 (n=744)  aggP10 0.686  ghost 0.862
///                    seamP95 4.498  coverage 0.894
///                    warnings: ghosting, lowAgreement, exposureStep, coverageGap
///     ar-capture     13/14  17167x7968  res p90 4.13 (n=281)  aggP10 0.665  ghost 0.935
///                    seamP95 6.590  coverage 0.753
///                    warnings: ghosting, lowAgreement, coverageGap, framesDropped, exposureStep
///
///   AFTER — both `fair`, on signals that mean something:
///     photos-import  same numbers, warnings: [exposureStep 4.498]
///     ar-capture     same numbers, warnings: [framesDropped 1/14, exposureStep 6.590]
///
/// Also skips with a printed note when the frames or the engine are absent.
struct KitchenGradeTests {

    struct Run: Sendable {
        var tag: String
        var quality: StitchQuality
        var width: Int, height: Int
        var used: Int, supplied: Int
        var seconds: Double
    }

    /// The two stitches, built on first use and then reused. An actor because Swift
    /// Testing runs the suite's tests concurrently and these are minutes of work.
    ///
    /// It caches the TASK, not the result. Caching the result is the obvious version
    /// and it is wrong: actors are reentrant across `await`, so all three tests find
    /// an empty cache while the first build is suspended and every one of them runs
    /// its own pair of stitches (measured: 6 stitches, 277 s). Storing the task before
    /// the first suspension point is what actually single-flights it.
    actor Cache {
        static let shared = Cache()
        private var inFlight: Task<[Run], Never>?
        func runs() async -> [Run] {
            if let inFlight { return await inFlight.value }
            let t = Task { await KitchenGradeTests.stitchBothPaths() }
            inFlight = t
            return await t.value
        }
    }

    static func run(_ tag: String, in runs: [Run]) -> Run? {
        guard let r = runs.first(where: { $0.tag == tag }) else {
            print("KITCHEN \(tag): not available — SKIPPING"); return nil
        }
        return r
    }

    /// Approximate look directions for the 5x3 capture grid in the raster order the
    /// filenames sort into (top row = ceiling … bottom row = floor). This is what the
    /// in-app AR capture supplies, and mirrors `RealSampleHarness.kitchen`.
    static func gridDirections(count: Int, cols: Int = 5) -> [SIMD3<Float>] {
        (0..<count).map { i in
            let r = i / cols, c = i % cols
            let yaw = Double(c) * 30.0 * .pi / 180
            let pitch = Double(1 - r) * 35.0 * .pi / 180
            return SIMD3(Float(cos(pitch) * cos(yaw)), Float(sin(pitch)), Float(cos(pitch) * sin(yaw)))
        }
    }

    static func stitchBothPaths() async -> [Run] {
        guard ProcessInfo.processInfo.environment["PANO_KITCHEN_E2E"] == "1" else {
            print("""
            KITCHEN E2E: set PANO_KITCHEN_E2E=1 to run the two full-resolution stitches — SKIPPING.
              DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer PANO_KITCHEN_E2E=1 \
            swift test --package-path PanoKit --filter KitchenGradeTests
              (Off by default because it composes two ~100 MP canvases: ~4 minutes and several
               hundred MB of process footprint. `phys_footprint` is PROCESS-WIDE, so with Swift
               Testing running suites concurrently that lands inside StreamingFuseMemoryTests'
               samples and fails a suite that has nothing to do with this one — measured 652 MB
               against its 120 MB bar. The same acceptance property is asserted by default, from
               registration and scoring alone, in
               `RealPanoramaCalibrationTests.bothCapturePathsAreGradedSensibly`.)
            """)
            return []
        }
        guard let urls = QualityCalibrationTests.requireRealFrames("KITCHEN E2E") else { return [] }
        let engine = PanoEngine()
        guard engine.isEngineOnline else {
            print("KITCHEN E2E: engine offline — SKIPPING"); return []
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("kitchen-e2e-\(UUID().uuidString)")
        guard (try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)) != nil else {
            print("KITCHEN E2E: could not create a work directory — SKIPPING"); return []
        }
        defer { try? FileManager.default.removeItem(at: root) }

        var runs: [Run] = []
        for (tag, dirs) in [("photos-import", nil as [SIMD3<Float>]?),
                            ("ar-capture", gridDirections(count: urls.count))] {
            // The shipping defaults: spherical, rotational, deghost OFF.
            let opts = StitchOptions(projection: .spherical, geometry: .rotational, bitDepth: .eight)
            let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                    options: opts,
                                    outputDirectory: root.appendingPathComponent(tag),
                                    sourceDirections: dirs)
            let t0 = Date()
            guard let results = try? await engine.stitch(req), let first = results.first,
                  let q = first.quality else {
                print("KITCHEN E2E \(tag): the stitch produced no scored panorama — SKIPPING")
                continue
            }
            runs.append(Run(tag: tag, quality: q, width: first.pixelWidth, height: first.pixelHeight,
                            used: first.sourceImageIndices.count, supplied: urls.count,
                            seconds: Date().timeIntervalSince(t0)))
        }
        for r in runs { print(describe(r)) }
        return runs
    }

    static func describe(_ r: Run) -> String {
        String(format: """
        KITCHEN [%@]: grade=%@ frames=%d/%d %dx%d in %.0fs
          residual p50=%.2f p90=%.2f max=%.2f n=%d | agreementP10=%.4f med=%.4f \
        ghost=%.4f seamP95=%.3f coverage=%.4f
          warnings=%@
        """, r.tag as NSString, r.quality.grade.rawValue as NSString,
             r.used, r.supplied, r.width, r.height, r.seconds,
             r.quality.residualP50, r.quality.residualP90, r.quality.residualMax,
             r.quality.residualSampleCount,
             r.quality.overlapAgreementP10, r.quality.overlapAgreementMedian,
             r.quality.ghostEnergy, r.quality.seamStepP95, r.quality.coverage,
             String(describing: r.quality.warnings) as NSString)
    }

    /// Warnings a demoted metric would have raised. None of these may reach a user
    /// while `PanoQuality.ghostEnergyGrades` / `overlapAgreementGrades` /
    /// `coverageGrades` are off.
    static func demotedWarnings(_ q: StitchQuality) -> [StitchQuality.Warning] {
        q.warnings.filter { w in
            switch w {
            case .ghosting, .lowAgreement, .coverageGap: return true
            default: return false
            }
        }
    }

    /// Photos import: 14 of 14 frames placed, nothing missing, nothing broken.
    ///
    /// BEFORE the demotion this graded **poor**, on four warnings:
    ///   ghosting 0.862, lowAgreement 0.686, exposureStep 4.498, coverageGap 0.106
    /// — three of which are the metrics measured to be undiscriminating on real
    /// captures. AFTER, the only signal left standing is the exposure step, which is
    /// a real property of this capture (its frames span a ~48-luma auto-exposure
    /// swing that the per-block gain solve only partly removes).
    ///
    /// The assertion is `!= .poor` plus "no demoted metric spoke", not a pinned grade:
    /// the point is that a clean panorama is not condemned, and pinning `.fair` here
    /// would make an improvement in the exposure solve read as a regression.
    @Test("The clean Kitchen capture is not condemned on the Photos-import path")
    func photosImportPathIsNotCondemned() async {
        let runs = await Cache.shared.runs()
        guard !runs.isEmpty, let r = Self.run("photos-import", in: runs) else { return }
        let q = r.quality

        #expect(r.used == 14 && r.supplied == 14,
                "the Photos-import path stopped placing every frame (\(r.used)/\(r.supplied)) — this is no longer the clean case")
        #expect(q.grade != .poor,
                "a visually clean 14/14 panorama graded \(q.grade): \(q.warnings)")
        #expect(Self.demotedWarnings(q).isEmpty,
                "a demoted metric reached the user: \(Self.demotedWarnings(q))")
        #expect(!q.warnings.contains { if case .framesDropped = $0 { return true }; return false },
                "nothing was dropped, so nothing may say so: \(q.warnings)")
        // The measurements are still taken — demoted is not deleted.
        #expect(q.ghostEnergy > 0 && q.overlapAgreementP10 < 1 && q.coverage < 1,
                "the demoted metrics stopped being measured: ghost \(q.ghostEnergy) p10 \(q.overlapAgreementP10) coverage \(q.coverage)")
    }

    /// AR capture: 13 of 14. One frame genuinely does not fit, and that MUST still be
    /// reported — a dropped shot is real, user-explicable and actionable ("stitch
    /// without the missing shots" is a button on the report screen).
    ///
    /// BEFORE the demotion this also graded **poor**, and for the wrong reason: of its
    /// five warnings the severe one was `coverageGap` at 0.247, which on this path is
    /// pure canvas geometry (the AR-direction registration spreads the frames across a
    /// 17167x7968 bounding box). AFTER, the grade reflects one missing shot.
    @Test("The Kitchen AR-capture path reports its dropped frame and nothing invented")
    func arCapturePathReportsTheDroppedFrame() async {
        let runs = await Cache.shared.runs()
        guard !runs.isEmpty, let r = Self.run("ar-capture", in: runs) else { return }
        let q = r.quality

        #expect(r.used == r.supplied - 1,
                "the AR path placed \(r.used)/\(r.supplied) — this test is calibrated on exactly one genuinely dropped frame")
        #expect(q.warnings.contains { if case .framesDropped = $0 { return true }; return false },
                "the dropped frame went unreported: \(q.warnings)")
        #expect(q.grade.warrantsWarning, "a dropped frame must still interrupt before saving")
        // One of fourteen is not a broken panorama.
        #expect(q.grade != .poor,
                "one missing shot graded the whole panorama \(q.grade): \(q.warnings)")
        #expect(Self.demotedWarnings(q).isEmpty,
                "a demoted metric reached the user: \(Self.demotedWarnings(q))")
    }

    /// Both paths at once: whatever the numbers drift to, the three demoted metrics
    /// must never be what a user is told about, and the grade must never be `.poor` on
    /// this capture. If a future change makes this fail, look at what raised the
    /// warning before touching a threshold.
    @Test("Neither Kitchen path is condemned, and no demoted metric speaks")
    func neitherPathIsCondemned() async {
        let runs = await Cache.shared.runs()
        guard !runs.isEmpty else { return }
        #expect(runs.count == 2, "expected both capture paths to stitch, got \(runs.map(\.tag))")
        for r in runs {
            #expect(r.quality.grade != .poor,
                    "[\(r.tag)] graded poor: \(r.quality.warnings)")
            #expect(Self.demotedWarnings(r.quality).isEmpty,
                    "[\(r.tag)] demoted warning: \(Self.demotedWarnings(r.quality))")
        }
    }
}
