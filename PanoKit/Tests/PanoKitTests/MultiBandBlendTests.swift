import Testing
import Foundation
import simd
@preconcurrency import Metal
@testable import PanoStitch
import PanoMetal
import PanoTypes

/// Pins the Laplacian-pyramid multi-band blend and the linear-light pipeline.
///
/// These drive `OutOfCoreCompositor.compositeStreaming` DIRECTLY rather than
/// going through `Stitcher`: no OpenCV registration, exact control of tile size,
/// frame placement and content, and the composed canvas is read back from the
/// raw16 intermediate (16-bit, un-encoded) instead of a lossy HEIC. That is the
/// only way to assert pixel-level properties — tile-boundary continuity, seam
/// smoothness, detail retention — with any confidence.
struct MultiBandBlendTests {

    // MARK: - Fixtures

    /// A synthetic source frame: RGBA8, premultiplied-last, top-left origin —
    /// exactly what `ImageIngest` hands both backends.
    struct Frame {
        var pixels: [UInt8]
        let w: Int, h: Int

        init(w: Int, h: Int, _ body: (Int, Int) -> SIMD3<Float>) {
            self.w = w; self.h = h
            pixels = [UInt8](repeating: 255, count: w * h * 4)
            for y in 0..<h {
                for x in 0..<w {
                    let c = body(x, y)
                    let i = (y * w + x) * 4
                    pixels[i] = UInt8(min(max(c.x, 0), 1) * 255 + 0.5)
                    pixels[i + 1] = UInt8(min(max(c.y, 0), 1) * 255 + 0.5)
                    pixels[i + 2] = UInt8(min(max(c.z, 0), 1) * 255 + 0.5)
                    pixels[i + 3] = 255
                }
            }
        }
    }

    /// A composed canvas: sRGB-encoded RGBA in 0…1, top-left origin (the raw16
    /// file is written bottom-up, so reading un-flips it).
    struct Canvas {
        let w: Int, h: Int
        let px: [Float]
        func rgb(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let i = (y * w + x) * 4
            return SIMD3(px[i], px[i + 1], px[i + 2])
        }
        func alpha(_ x: Int, _ y: Int) -> Float { px[(y * w + x) * 4 + 3] }
        func luma(_ x: Int, _ y: Int) -> Float {
            let c = rgb(x, y)
            return 0.299 * c.x + 0.587 * c.y + 0.114 * c.z
        }
    }

    /// Inverse homography for a frame whose top-left sits at canvas (ox, oy):
    /// canvas coord → source coord is a pure translation.
    static func placement(_ ox: Int, _ oy: Int) -> simd_float3x3 {
        simd_float3x3(columns: (SIMD3<Float>(1, 0, 0),
                                SIMD3<Float>(0, 1, 0),
                                SIMD3<Float>(-Float(ox), -Float(oy), 1)))
    }

    static func texture(_ f: Frame, _ device: MTLDevice) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                         width: f.w, height: f.h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]; d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        f.pixels.withUnsafeBytes {
            t.replace(region: MTLRegionMake2D(0, 0, f.w, f.h), mipmapLevel: 0,
                      withBytes: $0.baseAddress!, bytesPerRow: f.w * 4)
        }
        return t
    }

    /// Compose `frames` at `at` into a canvas and return the raw16 result.
    /// `metal == true` returns nil when no GPU/shader library is available, so
    /// the caller can skip rather than silently assert on a CPU run.
    static func compose(_ frames: [Frame], at: [(x: Int, y: Int)],
                        canvasW: Int, canvasH: Int,
                        metal: Bool,
                        multiBand: Bool = true, deghost: Bool = false,
                        legacyTwoBand: Bool = false,
                        tileSize: Int = 4096,
                        feather: Float = 32) throws -> Canvas? {
        var ctx: MetalContext?
        if metal {
            guard let c = try? MetalContext() else { return nil }
            ctx = c
        }
        var comp = OutOfCoreCompositor(compute: ctx.map { .metal($0) } ?? .cpu)
        comp.tileSize = tileSize
        comp.chunkSize = tileSize
        comp.inMemory = false                 // raw16 intermediate is what we read
        comp.legacyTwoBand = legacyTwoBand

        var textures: [MTLTexture] = []
        if let ctx {
            textures = try frames.map { try #require(texture($0, ctx.device)) }
        }
        let jobs = frames.indices.map { i in
            OutOfCoreCompositor.WarpJob(
                footprint: (x: at[i].x, y: at[i].y, w: frames[i].w, h: frames[i].h),
                index: i, srcW: frames[i].w, srcH: frames[i].h,
                feather: feather, weightExponent: 1,
                hInv: placement(at[i].x, at[i].y),
                canvasRefOrigin: SIMD2(0, 0))
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("out.png")

        _ = try comp.compositeStreaming(
            jobs: jobs, canvasW: canvasW, canvasH: canvasH, bitDepth: .sixteen,
            textureBudget: 1 << 30, mapBudget: 0, multiBand: multiBand, deghost: deghost,
            encodeOutput: false,
            loadSource: { i in
                if !textures.isEmpty { return (.metal(textures[i]), frames[i].w, frames[i].h) }
                return (.cpu(CPUCompute.Image(pixels: frames[i].pixels,
                                              width: frames[i].w, height: frames[i].h)),
                        frames[i].w, frames[i].h)
            },
            loadMap: nil, report: { _ in }, to: out)

        let raw = out.deletingPathExtension().appendingPathExtension("raw16")
        let data = try Data(contentsOf: raw)
        let rowBytes = OutOfCoreCompositor.scratchRowBytes(width: canvasW)
        #expect(data.count == rowBytes * canvasH)
        var px = [Float](repeating: 0, count: canvasW * canvasH * 4)
        data.withUnsafeBytes { rawBuf in
            let u = rawBuf.bindMemory(to: UInt16.self)
            for y in 0..<canvasH {
                let src = (canvasH - 1 - y) * rowBytes / 2    // written bottom-up
                let dst = y * canvasW * 4
                for i in 0..<(canvasW * 4) { px[dst + i] = Float(u[src + i]) / 65535 }
            }
        }
        return Canvas(w: canvasW, h: canvasH, px: px)
    }

    // MARK: - Metrics

    /// Mean and max |Δ| over RGB between two same-sized canvases, in 0–255 units.
    static func diff(_ a: Canvas, _ b: Canvas) -> (mean: Float, max: Float) {
        var sum: Float = 0, worst: Float = 0, n = 0
        for i in stride(from: 0, to: a.px.count, by: 4) {
            for c in 0..<3 {
                let d = abs(a.px[i + c] - b.px[i + c]) * 255
                sum += d; worst = max(worst, d); n += 1
            }
        }
        return (n > 0 ? sum / Float(n) : 0, worst)
    }

    /// Largest |second difference| of luma along row `y` over x ∈ `range` — zero
    /// for any linear ramp, so it isolates a step/kink from the underlying
    /// gradient. Units are 0–1 luma per pixel².
    static func maxCurvature(_ c: Canvas, y: Int, _ range: Range<Int>) -> Float {
        var worst: Float = 0
        for x in range where x > 0 && x < c.w - 1 {
            worst = max(worst, abs(c.luma(x + 1, y) - 2 * c.luma(x, y) + c.luma(x - 1, y)))
        }
        return worst
    }

    /// RMS horizontal first difference of luma over a region — a scale-free
    /// measure of how much fine detail survived.
    static func detailRMS(_ c: Canvas, xs: Range<Int>, ys: Range<Int>) -> Float {
        var sum: Float = 0; var n = 0
        for y in ys {
            for x in xs where x + 1 < c.w {
                let d = c.luma(x + 1, y) - c.luma(x, y)
                sum += d * d; n += 1
            }
        }
        return n > 0 ? (sum / Float(n)).squareRoot() : 0
    }

    // MARK: - Tile-boundary continuity

    /// THE regression that would be least visible in a small test and most
    /// damaging in a real panorama: the pyramid is not shift-invariant, so if
    /// each tile decomposed the canvas on its own grid — or the halo were too
    /// thin for the deeper pyramid — every tile edge would print a seam.
    ///
    /// Composing the same job at a tile size that spans the whole canvas and at
    /// a deliberately awkward tile size (100 — NOT a multiple of the pyramid's
    /// 16-px alignment, so the origin flooring is exercised) must produce the
    /// same pixels.
    @Test("Tiled compose is identical to a single-tile compose")
    func tileBoundaryIdentity() throws {
        let (frames, at, w, h) = Self.gradientPair(canvasW: 512, canvasH: 256, offset: 0.10)
        let big = try #require(try Self.compose(frames, at: at, canvasW: w, canvasH: h,
                                                metal: false, tileSize: 4096))
        let small = try #require(try Self.compose(frames, at: at, canvasW: w, canvasH: h,
                                                  metal: false, tileSize: 100))
        let d = Self.diff(big, small)
        // The halo is derived from the pyramid's reach, so this is not a
        // "close enough" tolerance — the tiles genuinely compute the same
        // numbers. The slack is for float re-association only.
        #expect(d.max < 0.5, "tiled vs single-tile max |Δ| \(d.max)/255 (mean \(d.mean))")
    }

    /// Same property stated the way it shows up visually: no gradient spike at a
    /// tile edge. Compares the horizontal step across the tile-boundary columns
    /// against the step everywhere else in the same rows.
    @Test("No gradient discontinuity at tile boundaries")
    func tileBoundaryGradient() throws {
        let tile = 100
        let (frames, at, w, h) = Self.gradientPair(canvasW: 512, canvasH: 256, offset: 0.10)
        let c = try #require(try Self.compose(frames, at: at, canvasW: w, canvasH: h,
                                              metal: false, tileSize: tile))
        var boundary: Float = 0, interior: Float = 0
        var nb = 0, ni = 0
        for y in 40..<(h - 40) {
            for x in 2..<(w - 2) {
                let d = abs(c.luma(x, y) - c.luma(x - 1, y))
                if x % tile == 0 { boundary = max(boundary, d); nb += 1 }
                else { interior += d; ni += 1 }
            }
        }
        let meanInterior = interior / Float(max(ni, 1))
        #expect(nb > 0, "test must actually straddle tile boundaries")
        // A tile seam shows up as a step far above the local gradient. Allow a
        // generous multiple of the mean interior step plus a 16-bit-noise floor.
        #expect(boundary < meanInterior * 4 + 1.0 / 255,
                "max step at a tile boundary \(boundary * 255)/255 vs mean interior \(meanInterior * 255)/255")
    }

    // MARK: - Smooth-gradient seam

    /// Two frames of a smooth gradient that disagree by a constant brightness
    /// offset — the sky case. The blend must dissolve the offset into the
    /// gradient with no step, and must do so at least as smoothly as the
    /// two-band split it replaced.
    @Test("A brightness offset across a smooth gradient blends without a step")
    func smoothGradientSeam() throws {
        let (frames, at, w, h) = Self.gradientPair(canvasW: 400, canvasH: 160, offset: 0.12)
        let pyr = try #require(try Self.compose(frames, at: at, canvasW: w, canvasH: h, metal: false))
        let two = try #require(try Self.compose(frames, at: at, canvasW: w, canvasH: h,
                                                metal: false, legacyTwoBand: true))
        let row = h / 2
        let overlap = 150..<250
        let cPyr = Self.maxCurvature(pyr, y: row, overlap)
        let cTwo = Self.maxCurvature(two, y: row, overlap)
        // Absolute bound: over the seam the surface must stay within a hair of
        // linear. 1/255 of curvature is already below what an eye can see as a
        // band on a gradient.
        #expect(cPyr < 1.0 / 255, "pyramid seam curvature \(cPyr * 255)/255 per px²")
        #expect(cPyr <= cTwo + 1e-4,
                "pyramid seam curvature \(cPyr * 255) should not exceed two-band \(cTwo * 255) (per 255, per px²)")
        // And the blend must actually be a blend: both frames' levels present.
        #expect(pyr.luma(160, row) < pyr.luma(239, row), "overlap should rise toward the brighter frame")
    }

    // MARK: - Detail preservation

    /// Multi-band exists so the overlap keeps its detail. Stripes that are half
    /// a period out of phase between the two frames are the worst case: any
    /// blend that averages them returns flat grey.
    ///
    /// This also pins the defect that motivated the rewrite. The retired
    /// two-band split threw its high band away wherever Σw⁸ ≤ 0.01 — i.e. below
    /// a centrality weight of ~0.56, which is most of every frame — leaving the
    /// 1/8-scale box-filtered low band as the output. That shows up here as the
    /// two-band path losing a quarter of the detail in a SINGLE-SOURCE region,
    /// where there is no blending going on at all.
    @Test("High-frequency detail in the overlap survives the blend")
    func detailPreservation() throws {
        let canvasW = 400, canvasH = 160, fw = 240
        // 6-px-period stripes keyed to CANVAS x; the right frame's copy is shifted
        // by half a period, so wherever the two are averaged they cancel.
        func stripes(originX: Int, shift: Int) -> Frame {
            Frame(w: fw, h: canvasH) { x, _ in
                let g = (((originX + x + shift) % 6) + 6) % 6
                return SIMD3(repeating: g < 3 ? 0.30 : 0.70)
            }
        }
        let frames = [stripes(originX: 0, shift: 0),
                      stripes(originX: canvasW - fw, shift: 3)]
        let at = [(x: 0, y: 0), (x: canvasW - fw, y: 0)]
        let overlapX = (canvasW - fw)..<fw
        let soloX = 10..<100                       // covered by the left frame only
        let rows = 40..<(canvasH - 40)

        let pyr = try #require(try Self.compose(frames, at: at, canvasW: canvasW, canvasH: canvasH, metal: false))
        // A realistic feather margin (5% of the frame) saturates to 1.0 well
        // inside the overlap, so the two frames are averaged 50/50 there — the
        // "wide feather" this blend replaces.
        let feather = try #require(try Self.compose(frames, at: at, canvasW: canvasW, canvasH: canvasH,
                                                    metal: false, multiBand: false, feather: 12))
        let two = try #require(try Self.compose(frames, at: at, canvasW: canvasW, canvasH: canvasH,
                                                metal: false, legacyTwoBand: true))

        let soloPyr = Self.detailRMS(pyr, xs: soloX, ys: rows)
        let soloTwo = Self.detailRMS(two, xs: soloX, ys: rows)
        let dPyr = Self.detailRMS(pyr, xs: overlapX, ys: rows)
        let dFeather = Self.detailRMS(feather, xs: overlapX, ys: rows)
        #expect(soloPyr > 0.10, "fixture must actually carry detail (solo RMS \(soloPyr))")
        #expect(dPyr > 0.75 * soloPyr,
                "pyramid overlap detail \(dPyr) vs its own solo \(soloPyr) — the blend must not soften")
        #expect(dPyr > 2 * dFeather,
                "pyramid \(dPyr) must clearly beat a wide feather \(dFeather)")
        #expect(soloPyr > 1.2 * soloTwo,
                "single-source detail: pyramid \(soloPyr) vs two-band \(soloTwo) — the two-band path drops its high band below w≈0.56")
    }

    // MARK: - Backend parity

    @Test("CPU and Metal pyramid blends agree pixel for pixel")
    func backendParity() throws {
        let (frames, at, w, h) = Self.gradientPair(canvasW: 384, canvasH: 192, offset: 0.10,
                                                   textured: true)
        guard let gpu = try Self.compose(frames, at: at, canvasW: w, canvasH: h,
                                         metal: true, tileSize: 128) else { return }  // no GPU here
        let cpu = try #require(try Self.compose(frames, at: at, canvasW: w, canvasH: h,
                                                metal: false, tileSize: 128))
        let d = Self.diff(gpu, cpu)
        // Identical algorithm, identical constants; the only divergence is
        // rgba16Float accumulators on the GPU vs float32 on the CPU (both write
        // the output through the same sRGB table).
        #expect(d.mean < 0.35, "backend mean |Δ| \(d.mean)/255")
        #expect(d.max < 3.0, "backend max |Δ| \(d.max)/255")
    }

    @Test("CPU and Metal deghost pyramid blends agree pixel for pixel")
    func backendParityDeghost() throws {
        let (frames, at, w, h) = Self.gradientPair(canvasW: 384, canvasH: 192, offset: 0.10,
                                                   textured: true)
        guard let gpu = try Self.compose(frames, at: at, canvasW: w, canvasH: h,
                                         metal: true, deghost: true, tileSize: 128) else { return }
        let cpu = try #require(try Self.compose(frames, at: at, canvasW: w, canvasH: h,
                                                metal: false, deghost: true, tileSize: 128))
        let d = Self.diff(gpu, cpu)
        var flips = 0
        for i in stride(from: 0, to: gpu.px.count, by: 4)
        where (0..<3).contains(where: { abs(gpu.px[i + $0] - cpu.px[i + $0]) * 255 > 3 }) { flips += 1 }
        let flipRate = Double(flips) / Double(gpu.w * gpu.h)
        // Winner-take-all is a discontinuous decision: where two frames' selection
        // weights TIE, half-float rounding on the GPU can pick the other frame,
        // and the two frames' texture differs — so a handful of pixels along the
        // tie line legitimately diverge by a lot. The mean and the flip RATE are
        // what pin the algorithm; a per-pixel max would only pin the tie-break.
        #expect(d.mean < 0.6, "deghost backend mean |Δ| \(d.mean)/255")
        #expect(flipRate < 0.01, "\(flipRate * 100)% of pixels picked a different winner")
    }

    // MARK: - Linear light

    /// load → blend (single source, so every pyramid level normalizes to that
    /// one frame and the collapse is a perfect reconstruction) → encode must
    /// return the sRGB value that went in. This is what catches a missing (or
    /// doubled) transfer function anywhere in the chain.
    @Test("A known sRGB value survives the linear-light round trip")
    func linearRoundTrip() throws {
        let patches: [Float] = [0.04, 0.10, 0.25, 0.50, 0.75, 0.95]
        let bandH = 40
        let f = Frame(w: 320, h: bandH * patches.count) { _, y in
            SIMD3(repeating: patches[min(y / bandH, patches.count - 1)])
        }
        for useMetal in [false, true] {
            guard let c = try Self.compose([f], at: [(x: 0, y: 0)],
                                           canvasW: f.w, canvasH: f.h, metal: useMetal) else { continue }
            for (i, want) in patches.enumerated() {
                let got = c.rgb(f.w / 2, i * bandH + bandH / 2).x
                #expect(abs(got - want) < 2.0 / 255,
                        "\(useMetal ? "metal" : "cpu") patch \(want) round-tripped to \(got)")
            }
        }
    }

    /// The multiplicative exposure gain must act on RADIANCE. In gamma space a
    /// 2× gain lifts a dark patch by far too little relative to a bright one;
    /// in linear light the RATIO of the two linearized results is exactly 1.
    @Test("Exposure gain is a linear-light multiply")
    func gainIsLinear() {
        // Deliberately below clipping: a 1.4× gain on sRGB 150 is still inside
        // the 8-bit range, so any deviation from the ratio is the transfer
        // function, not a clamp.
        let inputs: [UInt8] = [40, 90, 150]
        var img = CPUCompute.Image(pixels: inputs.flatMap { [$0, $0, $0, 255] },
                                   width: inputs.count, height: 1)
        CPUCompute.applyGain(&img, gain: SIMD3(repeating: 1.4))
        for (i, v) in inputs.enumerated() {
            let before = CPUCompute.srgbToLinear(Float(v) / 255)
            let after = CPUCompute.srgbToLinear(Float(img.pixels[i * 4]) / 255)
            #expect(abs(after / before - 1.4) < 0.03,
                    "sRGB \(v) ×1.4 produced a linear ratio of \(after / before)")
        }
        // The same gain in GAMMA space would give a ratio far from 1.4 in the
        // shadows — pin that this is not what happens.
        let gammaWould = CPUCompute.srgbToLinear(min(Float(inputs[0]) / 255 * 1.4, 1))
                       / CPUCompute.srgbToLinear(Float(inputs[0]) / 255)
        #expect(abs(gammaWould - 1.4) > 0.3,
                "a gamma-space multiply would land at \(gammaWould), not 1.4 — fixture must distinguish them")
    }

    @Test("sRGB transfer round-trips and matches the standard anchors")
    func transferFunction() {
        #expect(abs(CPUCompute.srgbToLinear(0) - 0) < 1e-6)
        #expect(abs(CPUCompute.srgbToLinear(1) - 1) < 1e-6)
        #expect(abs(CPUCompute.srgbToLinear(0.5) - 0.2140) < 1e-3)
        for v in stride(from: Float(0), through: 1, by: 0.02) {
            #expect(abs(CPUCompute.linearToSrgb(CPUCompute.srgbToLinear(v)) - v) < 1e-5)
        }
    }

    // MARK: - Pyramid geometry

    /// The halo is derived, not guessed: an output pixel reaches
    /// ρ = 2^L − 2 px building the pyramid and another τ = 2^L − 2 collapsing it.
    @Test("Halo covers the pyramid's reach and preserves grid alignment")
    func haloDerivation() {
        let l = OutOfCoreCompositor.pyramidLevels
        let reach = 2 * ((1 << l) - 2)
        #expect(OutOfCoreCompositor.pyramidHalo >= reach,
                "halo \(OutOfCoreCompositor.pyramidHalo) < required \(reach) for \(l) levels")
        #expect(OutOfCoreCompositor.pyramidHalo % OutOfCoreCompositor.pyramidAlign == 0,
                "halo must keep the padded origin on the pyramid's shared grid")
        #expect(OutOfCoreCompositor.pyramidAlign == 1 << (l - 1))
        // Successive ceil-halving must equal a single ceil-divide, which is what
        // makes level k cover absolute columns [origin + 2^k·i, …) regardless of
        // the tile's width.
        for w in [1, 7, 100, 513, 2176] {
            let sizes = OutOfCoreCompositor.levelSizes(w, w)
            for k in 0..<l {
                #expect(sizes[k].w == max(1, (w + (1 << k) - 1) / (1 << k)),
                        "level \(k) of \(w) is \(sizes[k].w)")
            }
        }
    }

    // MARK: - Fixture helpers

    /// Two horizontally-overlapping frames over a smooth left-to-right gradient,
    /// the right one offset in brightness (an exposure mismatch). `textured`
    /// adds a deterministic fine pattern so parity tests see real detail.
    static func gradientPair(canvasW: Int, canvasH: Int, offset: Float,
                             textured: Bool = false) -> ([Frame], [(x: Int, y: Int)], Int, Int) {
        let fw = canvasW * 3 / 5
        func detail(_ gx: Int, _ gy: Int) -> Float {
            guard textured else { return 0 }
            let n = (gx &* 73856093) ^ (gy &* 19349663)
            return Float((n >> 3) & 0x3F) / 63 * 0.18 - 0.09
        }
        func ramp(_ gx: Int) -> Float { 0.30 + 0.45 * Float(gx) / Float(canvasW - 1) }
        let left = Frame(w: fw, h: canvasH) { x, y in
            SIMD3(repeating: ramp(x) + detail(x, y))
        }
        let rx = canvasW - fw
        let right = Frame(w: fw, h: canvasH) { x, y in
            SIMD3(repeating: ramp(rx + x) + offset + detail(rx + x, y))
        }
        return ([left, right], [(x: 0, y: 0), (x: rx, y: 0)], canvasW, canvasH)
    }
}


