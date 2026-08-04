import Testing
import Foundation
import CoreGraphics
import simd
@testable import PanoStitch
import PanoTypes

/// Exposure compensation and seam ownership.
///
/// FIXTURE RULE — see `AdjusterRetryTests` / `RegistrationRobustnessTests`:
/// synthetic textures must not be built from regular grids. Every set here comes
/// from `Fixture` (`.unique`: a smooth gradient plus ~1400 individually coloured
/// blobs), then has a KNOWN photometric field applied on top in linear light.
///
/// ASSERTION RULE — this repo's other recorded trap: stitch colour correctness
/// cannot be asserted by absolute saturation or absolute level (spatial gains, the
/// feathered blend band and HEIC chroma subsampling all attenuate absolute
/// colour). Every assertion below is STRUCTURAL: a recovered RATIO against the
/// ratio that was rendered, or an amplitude that fell relative to its own before.
struct ExposureSeamTests {

    // MARK: - Photometry helpers
    //
    // These deliberately go through `CPUCompute.srgbToLinear` / `linearToSrgb`, the
    // exact transfer functions the warp kernels and `scale_rgb_map` use, so "the
    // gain was solved in linear light" is measured against the same definition of
    // linear light the compositor blends in.

    static func rgba(_ cg: CGImage) -> (px: [UInt8], w: Int, h: Int) {
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return (px, w, h)
    }

    static func cgImage(_ px: [UInt8], _ w: Int, _ h: Int) -> CGImage {
        var buf = px
        let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8,
                            bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    /// Multiply a frame by an arbitrary per-pixel RADIANCE field — the physical
    /// model of a lens vignette plus an exposure change, applied where it actually
    /// happens (linear light) and re-encoded to sRGB the way a camera would.
    static func applyLinearField(_ cg: CGImage, _ field: (Int, Int) -> Double) -> CGImage {
        var (px, w, h) = rgba(cg)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let g = Float(field(x, y))
                for c in 0..<3 {
                    let lin = CPUCompute.srgbToLinear(Float(px[i + c]) / 255) * g
                    px[i + c] = UInt8((min(max(CPUCompute.linearToSrgb(lin), 0), 1) * 255).rounded())
                }
            }
        }
        return cgImage(px, w, h)
    }

    /// The lens falloff the fixtures are rendered through: `V(r) = exp(a1·r² + a2·r⁴)`,
    /// r = 0 at the frame centre and 1 at the corner — the same parameterisation the
    /// bridge fits, so "the radial term recovers what was rendered" is a like-for-like
    /// comparison rather than a curve fit to a different family.
    static func vignette(w: Int, h: Int, a1: Double, a2: Double) -> (Int, Int) -> Double {
        let cx = Double(w) / 2, cy = Double(h) / 2
        let rn = (cx * cx + cy * cy).squareRoot()
        return { x, y in
            let dx = Double(x) - cx, dy = Double(y) - cy
            let r = (dx * dx + dy * dy).squareRoot() / rn
            return exp(a1 * r * r + a2 * r * r * r * r)
        }
    }

    /// Mean LINEAR luminance of every image column. The scallop is a per-frame
    /// edge-vs-centre modulation, so a column profile is exactly the axis it lives on.
    static func columnProfile(_ cg: CGImage) -> [Double] {
        let (px, w, h) = rgba(cg)
        var prof = [Double](repeating: 0, count: w)
        for x in 0..<w {
            var s = 0.0
            for y in 0..<h {
                let i = (y * w + x) * 4
                s += Double(0.2126 * CPUCompute.srgbToLinear(Float(px[i]) / 255)
                          + 0.7152 * CPUCompute.srgbToLinear(Float(px[i + 1]) / 255)
                          + 0.0722 * CPUCompute.srgbToLinear(Float(px[i + 2]) / 255))
            }
            prof[x] = s / Double(h)
        }
        return prof
    }

    /// Peak-to-peak of the EVEN (left–right symmetric) part of `measured / reference`,
    /// normalised by its own mean, over the central 90% of columns.
    ///
    /// Dividing by the clean render removes the scene; normalising by the mean removes
    /// the frame's overall exposure. Taking only the even part is what makes this a
    /// SCALLOP measurement rather than a general "how wrong is this frame": a lens
    /// vignette is symmetric about the principal point, whereas the smooth left-to-right
    /// ramp a block compensator legitimately lays down to carry an exposure step across a
    /// frame is antisymmetric. Penalising that ramp would be asserting against correct
    /// behaviour. Structural by construction — no absolute level appears anywhere.
    static func scallopAmplitude(measured: CGImage, reference: CGImage) -> Double {
        let a = columnProfile(measured), b = columnProfile(reference)
        let n = a.count
        let lo = n / 20, hi = n - n / 20
        var ratios: [Double] = []
        for x in lo..<hi {
            let m = n - 1 - x
            guard b[x] > 1e-6, b[m] > 1e-6 else { continue }
            ratios.append(0.5 * (a[x] / b[x] + a[m] / b[m]))
        }
        guard ratios.count > 4 else { return 0 }
        let mean = ratios.reduce(0, +) / Double(ratios.count)
        guard mean > 1e-9 else { return 0 }
        return (ratios.max()! - ratios.min()!) / mean
    }

    /// Run a gain map through the REAL apply path (`CPUCompute.applyGainMap`, the CPU
    /// mirror of `scale_rgb_map`) so the test measures the round trip the compositor
    /// performs, not a re-implementation of it.
    static func applyGainMap(_ cg: CGImage, map: [Float], grid: Int) -> CGImage {
        let (px, w, h) = rgba(cg)
        var img = CPUCompute.Image(pixels: px, width: w, height: h)
        CPUCompute.applyGainMap(&img, map: map, grid: grid)
        return cgImage(img.pixels, w, h)
    }

    static func cameras(_ reg: CVBackend.Registration) -> [CVBackend.CVCamera] { reg.cameras }

    // MARK: - 1. Gains are radiance ratios, not gamma-space ratios

    /// THE BUG THIS FILE EXISTS FOR. The compositor applies a gain as a linear-light
    /// multiply, so the gain has to be SOLVED in linear light. Two frames of the same
    /// scene at a known linear-light exposure ratio must produce that ratio back.
    ///
    /// The A/B is the proof: the same solve run on gamma-encoded values recovers
    /// ~ratio^(1/2.2), a completely different number, which is what used to be handed
    /// to a radiance multiply.
    @Test("A known linear-light exposure ratio is recovered in linear light, not gamma")
    func linearLightGainRoundTrip() throws {
        guard CVBackend.isOnline else { return }
        let set = Fixture.pan(yaws: [-10, 10], fovDegrees: 60)
        // Both frames darkened so the brighter one cannot clip — a clipped highlight is
        // not a gain the model can (or should) explain.
        let ea = 0.40, eb = 0.60           // ground-truth RADIANCE ratio = 1.5
        let a = Self.applyLinearField(set.images[0]) { _, _ in ea }
        let b = Self.applyLinearField(set.images[1]) { _, _ in eb }

        let reg = try CVBackend.register(cgImages: [a, b],
                                         model: CVBackend.cameraModel(for: .rotational),
                                         matchConf: 0.5)
        try #require(reg.hasCameraGeometry)
        let scale = min(reg.warpedImageScale, 320)

        func ratio(_ opts: CVBackend.ExposureOptions) -> Double {
            let g = CVBackend.exposureGains(cgImages: [a, b], cameras: Self.cameras(reg),
                                            projection: CVBackend.sphericalProjection,
                                            scale: scale, options: opts)
            return Double(g[0].y / g[1].y)      // green: g_a·E_a = g_b·E_b ⟹ g_a/g_b = E_b/E_a
        }

        let linearRatio = ratio(CVBackend.ExposureOptions())
        let gammaRatio  = ratio(CVBackend.ExposureOptions(gammaSpace: true))
        let truth = eb / ea                                   // 1.5
        let gammaTruth = pow(truth, 1.0 / 2.2)                // ~1.204 — what the bug produced

        print("EXPOSURE linear ratio \(linearRatio) gamma ratio \(gammaRatio) truth \(truth)")
        #expect(abs(linearRatio - truth) < 0.10 * truth,
                "linear-light gain ratio \(linearRatio) should recover the rendered \(truth)")
        #expect(abs(gammaRatio - gammaTruth) < abs(gammaRatio - truth),
                "the gamma-space solve should land near \(gammaTruth), not \(truth) — otherwise the A/B proves nothing")
    }

    // MARK: - 2. The radial (vignette) term

    @Test("A rendered per-frame vignette is recovered and its scallop collapses")
    func vignetteRecoveryAndScallop() throws {
        guard CVBackend.isOnline else { return }
        let yaws = stride(from: -60.0, through: 60.0, by: 15.0).map { $0 }
        let set = Fixture.pan(yaws: yaws, fovDegrees: 60)
        let a1 = -0.45, a2 = -0.15                    // V(1) = exp(-0.60) = 0.549
        let truthCorner = exp(a1 + a2)
        let V = Self.vignette(w: set.width, h: set.height, a1: a1, a2: a2)
        // Every frame darkened to 0.55 so no vignetted frame clips, plus a small
        // per-frame exposure wobble so the solve cannot succeed by ignoring exposure.
        let shot = set.images.enumerated().map { (i, cg) in
            Self.applyLinearField(cg) { x, y in 0.55 * V(x, y) * (1 + 0.05 * sin(Double(i))) }
        }

        // Register the CLEAN renders. Geometry and photometry are separate stages —
        // Stitcher hands the exposure pass whatever cameras registration produced — and
        // pinning the geometry keeps these assertions about the gain solve rather than
        // about how a darkened, vignetted frame perturbs a bundle adjustment (which
        // RegistrationRobustnessTests already covers).
        let reg = try CVBackend.register(cgImages: set.images,
                                         model: CVBackend.cameraModel(for: .rotational),
                                         matchConf: 0.5)
        try #require(reg.hasCameraGeometry)
        let grid = 16
        let out = CVBackend.exposureGainMapsDetailed(cgImages: shot, cameras: Self.cameras(reg),
                                                     projection: CVBackend.sphericalProjection,
                                                     scale: min(reg.warpedImageScale, 320),
                                                     grid: grid)
        print("VIGNETTE valid=\(out.vignette.valid) a1=\(out.vignette.a1) a2=\(out.vignette.a2) V(1)=\(out.vignette.cornerFalloff) truth=\(truthCorner)")

        #expect(out.vignette.valid, "the radial term should be adopted on a set rendered through one")
        #expect(abs(out.vignette.cornerFalloff - truthCorner) < 0.15,
                "recovered corner falloff \(out.vignette.cornerFalloff) vs rendered \(truthCorner)")

        // Scallop: the SHAPE of each frame's photometric error, before and after the
        // gain map is applied through the real path.
        var before: [Double] = [], after: [Double] = []
        for i in 0..<shot.count where reg.cameras[i].valid {
            let corrected = Self.applyGainMap(shot[i], map: out.maps[i], grid: grid)
            before.append(Self.scallopAmplitude(measured: shot[i], reference: set.images[i]))
            after.append(Self.scallopAmplitude(measured: corrected, reference: set.images[i]))
        }
        try #require(before.count >= 5)
        let b = before.reduce(0, +) / Double(before.count)
        let a = after.reduce(0, +) / Double(after.count)
        print("SCALLOP before \(b) after \(a) (ratio \(a / b))")
        #expect(a < 0.25 * b, "scallop amplitude \(a) should collapse against \(b)")
    }

    @Test("With the radial term disabled the block field cannot flatten the scallop")
    func vignetteOffLeavesScallop() throws {
        guard CVBackend.isOnline else { return }
        let yaws = stride(from: -60.0, through: 60.0, by: 15.0).map { $0 }
        let set = Fixture.pan(yaws: yaws, fovDegrees: 60)
        let V = Self.vignette(w: set.width, h: set.height, a1: -0.45, a2: -0.15)
        let shot = set.images.map { cg in Self.applyLinearField(cg) { x, y in 0.55 * V(x, y) } }
        // Register the CLEAN renders. Geometry and photometry are separate stages —
        // Stitcher hands the exposure pass whatever cameras registration produced — and
        // pinning the geometry keeps these assertions about the gain solve rather than
        // about how a darkened, vignetted frame perturbs a bundle adjustment (which
        // RegistrationRobustnessTests already covers).
        let reg = try CVBackend.register(cgImages: set.images,
                                         model: CVBackend.cameraModel(for: .rotational),
                                         matchConf: 0.5)
        try #require(reg.hasCameraGeometry)
        let grid = 16, scale = min(reg.warpedImageScale, 320)
        func residual(_ opts: CVBackend.ExposureOptions) -> Double {
            let maps = CVBackend.exposureGainMaps(cgImages: shot, cameras: Self.cameras(reg),
                                                  projection: CVBackend.sphericalProjection,
                                                  scale: scale, grid: grid, options: opts)
            var amps: [Double] = []
            for i in 0..<shot.count where reg.cameras[i].valid {
                amps.append(Self.scallopAmplitude(measured: Self.applyGainMap(shot[i], map: maps[i], grid: grid),
                                                reference: set.images[i]))
            }
            return amps.reduce(0, +) / Double(max(amps.count, 1))
        }
        let withRadial = residual(CVBackend.ExposureOptions())
        let withoutRadial = residual(CVBackend.ExposureOptions(vignette: false))
        print("SCALLOP with-radial \(withRadial) without \(withoutRadial)")
        #expect(withRadial < 0.5 * withoutRadial,
                "modelling the radial term explicitly should beat block gains alone (\(withRadial) vs \(withoutRadial))")
    }

    // MARK: - 3. Iterations

    /// One solve systematically under-corrects: the Brown–Lowe regulariser anchors
    /// every gain to 1, so a long pan whose true gains span a wide range cannot reach
    /// them in a single regularised step. Measured on the recovered gains against the
    /// exposures that were rendered — the product g_i·E_i must be CONSTANT across the
    /// pan (its absolute value is a free gauge, hence the spread, not the level).
    @Test("More iterations measurably beat one on a long pan")
    func iterationConvergence() throws {
        guard CVBackend.isOnline else { return }
        let yaws = stride(from: -75.0, through: 75.0, by: 15.0).map { $0 }
        let set = Fixture.pan(yaws: yaws, fovDegrees: 60)
        // A steady exposure ramp along the pan — the drift a long auto-exposure pan has.
        let exposures = (0..<set.images.count).map { 0.30 * pow(1.06, Double($0)) }
        let shot = set.images.enumerated().map { (i, cg) in
            Self.applyLinearField(cg) { _, _ in exposures[i] }
        }
        // Register the CLEAN renders. Geometry and photometry are separate stages —
        // Stitcher hands the exposure pass whatever cameras registration produced — and
        // pinning the geometry keeps these assertions about the gain solve rather than
        // about how a darkened, vignetted frame perturbs a bundle adjustment (which
        // RegistrationRobustnessTests already covers).
        let reg = try CVBackend.register(cgImages: set.images,
                                         model: CVBackend.cameraModel(for: .rotational),
                                         matchConf: 0.5)
        try #require(reg.hasCameraGeometry)
        let scale = min(reg.warpedImageScale, 320)

        func spread(_ iterations: Int) -> Double {
            let g = CVBackend.exposureGains(cgImages: shot, cameras: Self.cameras(reg),
                                            projection: CVBackend.sphericalProjection, scale: scale,
                                            options: CVBackend.ExposureOptions(iterations: iterations))
            var v: [Double] = []
            for i in 0..<shot.count where reg.cameras[i].valid {
                v.append(Double(g[i].y) * exposures[i])
            }
            guard let lo = v.min(), let hi = v.max(), lo > 0 else { return .infinity }
            return hi / lo                                   // 1.0 = perfectly equalised
        }
        let one = spread(1), three = spread(3), five = spread(5)
        print("ITERATIONS spread 1=\(one) 3=\(three) 5=\(five) (rendered ramp \(exposures.last! / exposures.first!))")
        #expect(three < one, "3 iterations (\(three)) should beat 1 (\(one))")
        #expect(three - 1 < 0.5 * (one - 1),
                "3 iterations should remove most of what 1 leaves (\(three) vs \(one))")
        #expect(five <= three + 1e-3, "convergence should be monotone (5: \(five), 3: \(three))")
    }

    // MARK: - 4. Moving-object region ownership

    /// A seam finder routes a LINE around disagreement; a person needs a REGION.
    /// The object here is rendered into ONE frame only, well inside the overlap, so
    /// either frame could legitimately supply the whole of it — what must never
    /// happen is half from each.
    /// Deterministic ±`amp` code noise — a stand-in for the sensor noise and
    /// sub-pixel resampling error that make a REAL overlap disagree everywhere at a
    /// low level. Without it a synthetic overlap agrees exactly outside the object,
    /// a detour around the object costs the seam finder nothing, and the artefact
    /// this pass exists for cannot be reproduced at all.
    static func noisy(_ cg: CGImage, amp: Int, seed: UInt64) -> CGImage {
        var (px, w, h) = rgba(cg)
        var st = seed
        for i in stride(from: 0, to: px.count, by: 4) {
            for c in 0..<3 {
                st = st &* 6364136223846793005 &+ 1442695040888963407
                px[i + c] = UInt8(max(0, min(255, Int(px[i + c]) + Int(st >> 33) % (2 * amp + 1) - amp)))
            }
        }
        return cgImage(px, w, h)
    }

    /// Brighten an elliptical region by a fixed number of codes. A uniform OFFSET
    /// rather than a flat colour keeps the object's contrast against the textured
    /// background constant, so "was it detected" and "was it cheap to cut" are two
    /// independent knobs instead of one confounded one.
    static func lighten(_ cg: CGImage, cx: Int, cy: Int, rx: Int, ry: Int, by: Int) -> CGImage {
        var (px, w, h) = rgba(cg)
        for y in max(0, cy - ry)...min(h - 1, cy + ry) {
            for x in max(0, cx - rx)...min(w - 1, cx + rx) {
                let nx = Double(x - cx) / Double(rx), ny = Double(y - cy) / Double(ry)
                guard nx * nx + ny * ny <= 1 else { continue }
                let i = (y * w + x) * 4
                for c in 0..<3 { px[i + c] = UInt8(max(0, min(255, Int(px[i + c]) + by))) }
            }
        }
        return cgImage(px, w, h)
    }

    // MARK: - 4. Moving-object region ownership

    /// A seam finder routes a LINE around disagreement; a person needs a REGION.
    ///
    /// The object here is present in ONE frame only and has a LOW-CONTRAST WAIST
    /// joining two strong lobes — the everyday case of someone whose midsection
    /// happens to match what is behind them. The DP cut slips through the waist
    /// (crossing it is far cheaper than detouring around the whole figure through
    /// noisy background), which puts one lobe on each frame: half a person.
    ///
    /// The assertion is the property that matters and nothing else: BOTH lobes must
    /// come from the SAME frame. Which frame is not asserted — showing the person or
    /// showing the background behind them are both coherent answers; showing half of
    /// each is the artefact.
    @Test("A moving object bisected by the seam is put back together from one frame")
    func movingObjectWholeOwnership() throws {
        guard CVBackend.isOnline else { return }
        let set = Fixture.pan(yaws: [-5, 5], fovDegrees: 70, size: (w: 900, h: 400))
        // Register the CLEAN pair: a real capture's registration inliers land on static
        // scene, not on the person, and pinning the geometry keeps this about ownership.
        let reg = try CVBackend.register(cgImages: set.images,
                                         model: CVBackend.cameraModel(for: .rotational),
                                         matchConf: 0.5)
        try #require(reg.hasCameraGeometry)
        let scale = reg.warpedImageScale
        let sizes = [(w: set.width, h: set.height), (w: set.width, h: set.height)]
        let maps = try CVBackend.buildWarpMaps(cameras: reg.cameras, sizes: sizes,
                                               projection: CVBackend.sphericalProjection, scale: scale)
        // Centre the figure on the overlap's midline, where the seam runs.
        let ox = Int(Double(set.width) / 2 + Double(set.focal) * tan(5 * .pi / 180))
        let oy = set.height / 2
        let rx = 90, ry = 60, lobeDx = rx + 20

        var moved = Self.lighten(set.images[0], cx: ox - lobeDx, cy: oy, rx: rx, ry: ry, by: 100)
        moved = Self.lighten(moved, cx: ox + lobeDx, cy: oy, rx: rx, ry: ry, by: 100)
        moved = Self.lighten(moved, cx: ox, cy: oy, rx: rx + 25, ry: 8, by: 55)   // the waist
        let frames = [Self.noisy(moved, amp: 12, seed: 11), Self.noisy(set.images[1], amp: 12, seed: 77)]

        // Lobe footprints on the seam canvas, via the bridge's own warpPoint — the exact
        // convention the maps use.
        let probes: [(frame: Int, p: SIMD2<Float>)] = [
            (0, SIMD2(Float(ox - lobeDx), Float(oy))), (0, SIMD2(Float(ox + lobeDx), Float(oy))),
            (0, SIMD2(Float(ox - lobeDx + rx), Float(oy))), (0, SIMD2(Float(ox - lobeDx), Float(oy + ry))),
        ]
        let proj = try #require(CVBackend.warpPoints(cameras: reg.cameras,
                                                     projection: CVBackend.sphericalProjection,
                                                     scale: scale, points: probes))
        let crx = Double(abs(proj[2].x - proj[0].x)), cry = Double(abs(proj[3].y - proj[0].y))
        try #require(crx > 8)
        try #require(cry > 8)

        /// Fraction of one lobe's canvas core that frame 0 owns.
        func lobeOwnership(_ masks: [CVBackend.SeamMask?], centre: SIMD2<Float>) -> Double? {
            guard let m0 = masks[0] else { return nil }
            var own = 0, total = 0
            for cy in Int(Double(centre.y) - cry)...Int(Double(centre.y) + cry) {
                for cx in Int(Double(centre.x) - crx)...Int(Double(centre.x) + crx) {
                    let nx = (Double(cx) - Double(centre.x)) / crx
                    let ny = (Double(cy) - Double(centre.y)) / cry
                    guard nx * nx + ny * ny <= 0.6 else { continue }   // core, not the feathered rim
                    guard cx >= m0.x, cy >= m0.y, cx < m0.x + m0.width, cy < m0.y + m0.height else { continue }
                    total += 1
                    if m0.bytes[(cy - m0.y) * m0.width + (cx - m0.x)] > 128 { own += 1 }
                }
            }
            return total > 20 ? Double(own) / Double(total) : nil
        }

        let t0 = Date()
        let off = CVBackend.findSeamsRemapDetailed(cgImages: frames, maps: maps, objectOwnership: .off)
        let tOff = Date().timeIntervalSince(t0)
        let t1 = Date()
        let on = CVBackend.findSeamsRemapDetailed(cgImages: frames, maps: maps, objectOwnership: .on)
        let tOn = Date().timeIntervalSince(t1)

        let lOff = try #require(lobeOwnership(off.masks, centre: proj[0]))
        let rOff = try #require(lobeOwnership(off.masks, centre: proj[1]))
        let lOn = try #require(lobeOwnership(on.masks, centre: proj[0]))
        let rOn = try #require(lobeOwnership(on.masks, centre: proj[1]))
        let canvasW = (on.masks[0].map { $0.width } ?? 0) + (on.masks[1].map { $0.width } ?? 0)
        print("MOVING-OBJECT lobes owned by frame 0 — off: L=\(lOff) R=\(rOff) | on: L=\(lOn) R=\(rOn) | stats=\(on.stats)")
        print("MOVING-OBJECT seam cost: off \(Int(tOff * 1000))ms on \(Int(tOn * 1000))ms (tiles ~\(canvasW)px wide total)")

        // The seam finder alone splits the figure — that is the artefact under test.
        #expect(abs(lOff - rOff) > 0.5,
                "fixture check: the DP seam should bisect the figure (L=\(lOff) R=\(rOff))")
        #expect(on.stats.componentsOwned >= 1, "the region pass should have claimed the figure")
        // ...and with the region pass both halves come from the same frame.
        #expect((lOn > 0.9 && rOn > 0.9) || (lOn < 0.1 && rOn < 0.1),
                "both halves of the figure must come from ONE frame (L=\(lOn) R=\(rOn))")

        // Static control: the identical geometry with no object must not be touched.
        let cleanFrames = [Self.noisy(set.images[0], amp: 12, seed: 11),
                           Self.noisy(set.images[1], amp: 12, seed: 77)]
        let clean = CVBackend.findSeamsRemapDetailed(cgImages: cleanFrames, maps: maps, objectOwnership: .on)
        let cleanOff = CVBackend.findSeamsRemapDetailed(cgImages: cleanFrames, maps: maps, objectOwnership: .off)
        print("STATIC CONTROL stats=\(clean.stats)")
        #expect(clean.stats.componentsOwned == 0,
                "a static scene must produce no region reassignment (got \(clean.stats.componentsOwned))")
        for i in 0..<2 {
            #expect(clean.masks[i]?.bytes == cleanOff.masks[i]?.bytes,
                    "the region pass must leave a static scene's masks bit-identical")
        }
    }

    /// The conservatism guard: an object that runs off the edge of one frame's
    /// coverage cannot be supplied whole by it, and an overlap that disagrees
    /// everywhere is misalignment, not motion. Both must decline rather than act.
    @Test("Disagreement spanning the whole overlap is declined, not reassigned")
    func globalDisagreementDeclined() throws {
        guard CVBackend.isOnline else { return }
        let set = Fixture.pan(yaws: [-10, 10], fovDegrees: 60)
        // Frame 0 shifted in tone across its whole area: every overlapping pixel
        // disagrees. That is an exposure/alignment problem, and forcing regions here
        // would hand entire swathes of static scene to one frame.
        let tinted = Self.applyLinearField(set.images[0]) { _, _ in 0.55 }
        let frames = [tinted, set.images[1]]
        let reg = try CVBackend.register(cgImages: set.images,
                                         model: CVBackend.cameraModel(for: .rotational),
                                         matchConf: 0.5)
        try #require(reg.hasCameraGeometry)
        let maps = try CVBackend.buildWarpMaps(cameras: Self.cameras(reg),
                                               sizes: frames.map { (w: $0.width, h: $0.height) },
                                               projection: CVBackend.sphericalProjection,
                                               scale: reg.warpedImageScale)
        let on = CVBackend.findSeamsRemapDetailed(cgImages: frames, maps: maps, objectOwnership: .on)
        print("GLOBAL-DISAGREEMENT stats=\(on.stats)")
        #expect(on.stats.componentsOwned == 0,
                "a wholesale tone shift must not be mistaken for a moving object")
    }

    // MARK: - 5. Determinism

    /// Registration determinism is load-bearing here and was hard-won (seeded RNGs +
    /// a process-wide lock on the matching entry points). Nothing added to the
    /// exposure or seam passes may consume randomness or depend on iteration order —
    /// the block statistics are hashed for speed but emitted in sorted key order for
    /// exactly this reason.
    @Test("Gain maps and seam masks are identical across two runs in one process")
    func determinismWithinProcess() throws {
        guard CVBackend.isOnline else { return }
        let set = Fixture.pan(yaws: [-30, -15, 0, 15, 30], fovDegrees: 60)
        let V = Self.vignette(w: set.width, h: set.height, a1: -0.35, a2: -0.10)
        let shot = set.images.enumerated().map { (i, cg) in
            Self.applyLinearField(cg) { x, y in 0.55 * V(x, y) * (1 + 0.04 * Double(i % 3)) }
        }
        // Register the CLEAN renders. Geometry and photometry are separate stages —
        // Stitcher hands the exposure pass whatever cameras registration produced — and
        // pinning the geometry keeps these assertions about the gain solve rather than
        // about how a darkened, vignetted frame perturbs a bundle adjustment (which
        // RegistrationRobustnessTests already covers).
        let reg = try CVBackend.register(cgImages: set.images,
                                         model: CVBackend.cameraModel(for: .rotational),
                                         matchConf: 0.5)
        try #require(reg.hasCameraGeometry)
        let grid = 16, scale = min(reg.warpedImageScale, 320)

        let g1 = CVBackend.exposureGainMapsDetailed(cgImages: shot, cameras: Self.cameras(reg),
                                                    projection: CVBackend.sphericalProjection,
                                                    scale: scale, grid: grid)
        let g2 = CVBackend.exposureGainMapsDetailed(cgImages: shot, cameras: Self.cameras(reg),
                                                    projection: CVBackend.sphericalProjection,
                                                    scale: scale, grid: grid)
        #expect(g1.maps == g2.maps, "gain maps differed between two runs in one process")
        #expect(g1.vignette.a1 == g2.vignette.a1, "the radial a1 differed between two runs")
        #expect(g1.vignette.a2 == g2.vignette.a2, "the radial a2 differed between two runs")

        let s1 = CVBackend.exposureGains(cgImages: shot, cameras: Self.cameras(reg),
                                         projection: CVBackend.sphericalProjection, scale: scale)
        let s2 = CVBackend.exposureGains(cgImages: shot, cameras: Self.cameras(reg),
                                         projection: CVBackend.sphericalProjection, scale: scale)
        #expect(s1 == s2, "scalar gains differed between two runs in one process")

        let maps = try CVBackend.buildWarpMaps(cameras: Self.cameras(reg),
                                               sizes: shot.map { (w: $0.width, h: $0.height) },
                                               projection: CVBackend.sphericalProjection,
                                               scale: reg.warpedImageScale)
        let m1 = CVBackend.findSeamsRemap(cgImages: shot, maps: maps)
        let m2 = CVBackend.findSeamsRemap(cgImages: shot, maps: maps)
        for i in 0..<shot.count {
            #expect(m1[i]?.bytes == m2[i]?.bytes, "seam mask \(i) differed between two runs")
            #expect(m1[i]?.x == m2[i]?.x && m1[i]?.y == m2[i]?.y, "seam mask \(i) moved between runs")
        }
    }
}
