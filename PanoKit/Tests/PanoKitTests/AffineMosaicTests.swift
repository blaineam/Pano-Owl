import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import simd
@testable import PanoCore
@testable import PanoStitch

/// Content-level validation of the PLANAR (affine / "Planar (scan)") capture path.
///
/// WHY THIS FILE EXISTS. `geometry: .planar` composed uncorrelated garbage at
/// exactly the right canvas size for as long as the planar path has had camera
/// geometry, and the whole suite stayed green through it, because every planar
/// test asserted only the output DIMENSIONS. A mosaic that places the second
/// frame 680 px on the WRONG SIDE of the first produces the same canvas width as
/// one that places it correctly. Dimensions cannot tell those apart; pixels can.
///
/// So every stitch assertion here is a self-reconstruction: each fixture is one
/// source image cut into overlapping views, so a correct stitch must reproduce
/// that source. Measured as peak NCC over a translation search, because the
/// mosaic's canvas origin is arbitrary and the blend shifts absolute levels —
/// structure is the thing that has to line up.
///
/// FIXTURE RULE (this repo has been bitten repeatedly — see `AdjusterRetryTests`):
/// no regular grids. Identical descriptors at grid crossings alias-match
/// NON-overlapping frames, and with the RNGs seeded an unlucky outcome then fails
/// every run deterministically. Gradients plus dense unique blobs only.
struct AffineMosaicTests {

    /// Anything at or above this reconstructs recognisably; the broken affine path
    /// scored 0.08 and the working paths score ~0.97, so the bar sits far from both.
    static let nccFloor = 0.90

    // MARK: - 1. The bug: a planar capture must reconstruct its input

    @Test("Planar (affine) two-view stitch reconstructs the source image")
    func planarSelfReconstruction() async throws {
        guard Stitcher.isOnline else { return }
        let f = try Fixtures.splitHalves()
        defer { f.cleanup() }
        let r = try await Fixtures.stitch(f.urls, dir: f.dir, label: "planar", geometry: .planar)
        let m = try Self.reconstructionNCC(r, source: f.source)
        #expect(m.ncc >= Self.nccFloor,
                "planar mosaic NCC \(m.ncc) at offset (\(m.dx),\(m.dy)) — the frames are not where they belong")
    }

    @Test("Rotational two-view stitch reconstructs the source image (unregressed)")
    func rotationalSelfReconstruction() async throws {
        guard Stitcher.isOnline else { return }
        let f = try Fixtures.splitHalves()
        defer { f.cleanup() }
        let r = try await Fixtures.stitch(f.urls, dir: f.dir, label: "rot", geometry: .rotational)
        let m = try Self.reconstructionNCC(r, source: f.source)
        #expect(m.ncc >= Self.nccFloor,
                "rotational mosaic NCC \(m.ncc) at offset (\(m.dx),\(m.dy))")
    }

    /// The actual product use case for `.planar`: the camera SLIDES across a flat
    /// subject (a wall, a whiteboard, a document) instead of rotating. Five frames,
    /// each translated, with the small vertical drift a handheld pass has.
    @Test("A translating scan across a flat subject reconstructs the subject")
    func translatingScanReconstructs() async throws {
        guard Stitcher.isOnline else { return }
        let f = try Fixtures.translatingScan()
        defer { f.cleanup() }
        let r = try await Fixtures.stitch(f.urls, dir: f.dir, label: "scan", geometry: .planar)
        // Every frame has to be placed, or "reconstructed" would only mean "the
        // frames that happened to land are in the right place".
        #expect(r.sourceImageIndices.count == f.urls.count,
                "placed \(r.sourceImageIndices.count)/\(f.urls.count) frames")
        let m = try Self.reconstructionNCC(r, source: f.source)
        #expect(m.ncc >= Self.nccFloor,
                "scan mosaic NCC \(m.ncc) at offset (\(m.dx),\(m.dy))")
    }

    // MARK: - 2. The mechanism, pinned at the unit level

    /// The root cause, isolated. OpenCV's `AffineBasedEstimator` puts a 2-D affine
    /// `reference→image` transform in `CameraParams.R` with K = I. The rotational
    /// formula reads that slot as an orthonormal camera→world rotation and uses
    /// TRANSPOSE for inverse — which, for a matrix carrying a translation column,
    /// is not the inverse and is not even affine (the translation lands in the
    /// bottom row and the map turns projective).
    @Test("Affine absolute transforms invert the estimator's matrix, never transpose it")
    func affineTransformsAreInverted() {
        // ref→image_1 is "shift left by 340" — i.e. image_1 sits 340 px to the RIGHT
        // of the reference, so image_1→ref must be "+340".
        let A1: [Double] = [1, 0, -340,
                            0, 1, 0,
                            0, 0, 1]
        let cams = [CVBackend.CVCamera(focal: 1, aspect: 1, ppx: 0, ppy: 0,
                                       R: [1, 0, 0, 0, 1, 0, 0, 0, 1], valid: true),
                    CVBackend.CVCamera(focal: 1, aspect: 1, ppx: 0, ppy: 0, R: A1, valid: true)]
        let H = Stitcher.absoluteHomographies(cameras: cams, valid: [true, true], affine: true)
        #expect(H.count == 2)
        // Frame 0 is the reference: identity.
        #expect(abs(H[0][2][0] - 0) < 1e-3 && abs(H[0][0][0] - 1) < 1e-3)
        // Frame 1 maps its own origin to +340 in the reference — the INVERSE, with
        // the sign the mosaic needs. The transpose would have left it at −340 (and
        // put 340 in the perspective row), which is the 680 px misplacement.
        let p = H[1] * SIMD3<Float>(0, 0, 1)
        #expect(abs(p.x / p.z - 340) < 0.5, "image_1 origin landed at \(p.x / p.z), expected +340")
        #expect(abs(p.y / p.z - 0) < 0.5)
        #expect(abs(H[1][0][2] - 0) < 1e-4 && abs(H[1][1][2] - 0) < 1e-4,
                "perspective row is non-zero — the affine was transposed, not inverted")
    }

    /// A singular affine (a diverged solve) must degrade to identity, not emit NaNs
    /// that would poison the canvas bounding box for the whole set.
    @Test("A singular affine transform degrades to identity")
    func singularAffineIsIdentity() {
        let singular: [Double] = [0, 0, 10,
                                  0, 0, 20,
                                  0, 0, 1]
        let cams = [CVBackend.CVCamera(focal: 1, aspect: 1, ppx: 0, ppy: 0,
                                       R: [1, 0, 0, 0, 1, 0, 0, 0, 1], valid: true),
                    CVBackend.CVCamera(focal: 1, aspect: 1, ppx: 0, ppy: 0, R: singular, valid: true)]
        let H = Stitcher.absoluteHomographies(cameras: cams, valid: [true, true], affine: true)
        #expect(H[1] == matrix_identity_float3x3)
    }

    /// The affine solve must not masquerade as pinhole camera geometry. Its
    /// `focal = 1` is a placeholder, so the spherical warper, the focal-derived
    /// canvas scale and the exposure compensator (which warps through that same
    /// projection) must all decline it — while the planar mosaic still gets the
    /// drift-free absolute transforms it legitimately provides.
    @Test("An affine registration reports no camera geometry but does provide absolute transforms")
    func affineIsNotCameraGeometry() throws {
        guard CVBackend.isOnline else { return }
        let f = try Fixtures.splitHalves()
        defer { f.cleanup() }
        let affine = try CVBackend.register(cgImages: f.images,
                                            model: CVBackend.cameraModel(for: .planar), matchConf: 0.5)
        #expect(affine.isAffine)
        #expect(!affine.hasCameraGeometry, "affine focal=1 must not be treated as a measured focal")
        #expect(affine.hasAbsoluteTransforms, "the affine solve did produce usable transforms")

        let rot = try CVBackend.register(cgImages: f.images,
                                         model: CVBackend.cameraModel(for: .rotational), matchConf: 0.5)
        #expect(!rot.isAffine)
        #expect(rot.hasCameraGeometry)
        #expect(rot.hasAbsoluteTransforms)
    }

    /// The affine absolute transforms must AGREE with the pairwise chain they
    /// replace. They are derived independently (bundle-adjusted global solve vs.
    /// BFS-chained pairwise homographies), so agreement on a two-frame set — where
    /// the chain has no drift to accumulate and is therefore trustworthy — is an
    /// independent check that the conversion out of OpenCV's convention is right.
    @Test("Affine absolute transforms agree with the pairwise chain on a drift-free set")
    func affineAbsoluteMatchesChain() throws {
        guard CVBackend.isOnline else { return }
        let f = try Fixtures.splitHalves()
        defer { f.cleanup() }
        let reg = try CVBackend.register(cgImages: f.images,
                                         model: CVBackend.cameraModel(for: .planar), matchConf: 0.5)
        try #require(reg.valid.allSatisfy { $0 })
        let absH = Stitcher.absoluteHomographies(cameras: reg.cameras, valid: reg.valid,
                                                 affine: reg.isAffine)
        // Compare where each frame's four corners land, in pixels — the quantity the
        // compose actually consumes, and immune to the matrices' scale gauge.
        for i in 0..<f.images.count {
            let w = Float(f.images[i].width), h = Float(f.images[i].height)
            for p in [SIMD3<Float>(0, 0, 1), SIMD3(w, 0, 1), SIMD3(w, h, 1), SIMD3(0, h, 1)] {
                let a = absH[i] * p, b = reg.homographies[i] * p
                let pa = SIMD2(a.x / a.z, a.y / a.z), pb = SIMD2(b.x / b.z, b.y / b.z)
                #expect(simd_distance(pa, pb) < 3,
                        "frame \(i) corner \(p): absolute \(pa) vs chained \(pb)")
            }
        }
    }

    // MARK: - 3. Exposure must not disturb the geometric solve

    /// Regression for the LAPACK-noise investigation. `BundleAdjusterRay` is
    /// structurally blind to photometry — it is handed keypoint COORDINATES and
    /// inlier masks, never pixels — so a set that differs only in per-frame
    /// exposure must recover the same geometry it was built with.
    ///
    /// Measured, on this fixture: uniform exposure recovers 159.2° of a 160° pan,
    /// a 2.7-stop exposure ramp recovers 149.5°, and the ramp's mean reprojection
    /// residual is LOWER (0.34 px vs 0.68 px) — a modest focal/gauge difference
    /// from a different-but-equally-valid inlier set, not a disturbed solve. The
    /// bounds below sit just outside that, so a change that lets photometry
    /// genuinely into the geometry trips them.
    @Test("Per-frame exposure variation does not disturb the recovered geometry")
    func exposureDoesNotDisturbTheSolve() throws {
        guard CVBackend.isOnline else { return }
        let n = 9
        let yaws = (0..<n).map { Double($0 - n / 2) * 20.0 }
        let truth = yaws.last! - yaws.first!            // 160°
        let set = Fixture.pan(yaws: yaws, fovDegrees: 60)

        func angle(_ exposures: [Double]) throws -> (deg: Double, residual: Double) {
            let imgs = set.images.enumerated().map { (i, cg) in
                ExposureSeamTests.applyLinearField(cg) { _, _ in exposures[i] }
            }
            let reg = try CVBackend.register(cgImages: imgs,
                                             model: CVBackend.cameraModel(for: .rotational),
                                             matchConf: 0.5)
            #expect(reg.hasCameraGeometry, "no camera geometry recovered")
            return (Stitcher.maxViewAngle(reg.cameras) * 180 / .pi, reg.residualPx)
        }

        let uniform = try angle([Double](repeating: 0.5, count: n))
        // A 2.7-stop ramp across the pan — a handheld outdoor auto-exposure sweep.
        let varied = try angle((0..<n).map { 0.20 + 0.14 * Double($0) })

        #expect(abs(uniform.deg - truth) < 0.15 * truth,
                "uniform-exposure solve recovered \(uniform.deg)° of a \(truth)° pan")
        #expect(abs(varied.deg - truth) < 0.15 * truth,
                "varied-exposure solve recovered \(varied.deg)° of a \(truth)° pan")
        // The real assertion: exposure must not be able to move the geometry much.
        let moved = abs(varied.deg - uniform.deg)
        #expect(moved < 0.10 * truth,
                "exposure moved the recovered pan by \(moved)° (uniform \(uniform.deg)°, varied \(varied.deg)°) — photometry is reaching the solve")
        // …and must not degrade how well the solve explains its own correspondences.
        #expect(varied.residual < max(1.5, uniform.residual * 2.5),
                "varied residual \(varied.residual)px vs uniform \(uniform.residual)px")
    }

    // MARK: - Reconstruction measurement

    /// Peak NCC between a rendered panorama and the source image its frames were
    /// cut from, over a ±`search` px translation search (the mosaic's canvas origin
    /// is arbitrary). Fails outright if the compose downscaled, since a scale
    /// change would make a translation-only search meaningless.
    static func reconstructionNCC(_ r: PanoResult, source: CGImage,
                                  search: Int = 80) throws -> (ncc: Double, dx: Int, dy: Int) {
        let pano = try #require(Self.gray(r.outputURL), "could not read \(r.outputURL.lastPathComponent)")
        let bigEnough = pano.w >= source.width - 2 * search && pano.h >= source.height - 2 * search
        try #require(bigEnough,
                 "canvas \(pano.w)x\(pano.h) is far smaller than the \(source.width)x\(source.height) source — the compose rescaled, so a translation search cannot align them")
        return bestNCC(pano: pano, source: gray(source), search: search)
    }

    /// Grayscale [0,1] samples of an image file at its native size.
    static func gray(_ url: URL) -> (px: [Float], w: Int, h: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return gray(cg)
    }

    static func gray(_ cg: CGImage) -> (px: [Float], w: Int, h: Int) {
        let w = cg.width, h = cg.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        rgba.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        var out = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            out[i] = (0.299 * Float(rgba[i * 4]) + 0.587 * Float(rgba[i * 4 + 1])
                      + 0.114 * Float(rgba[i * 4 + 2])) / 255
        }
        return (out, w, h)
    }

    /// Best normalised cross-correlation over integer translations.
    ///
    /// CORRELATION, not a difference metric: feathered blending and exposure gains
    /// legitimately shift absolute levels, while the structure must still align.
    /// Coarse-to-fine (8 → 2 → 1 px) so a ±80 px search stays cheap in a debug build.
    static func bestNCC(pano: (px: [Float], w: Int, h: Int),
                        source: (px: [Float], w: Int, h: Int),
                        search: Int = 80) -> (ncc: Double, dx: Int, dy: Int) {
        // Sample stride sized so every candidate offset costs a bounded number of
        // points regardless of fixture size.
        let target = 20_000
        let stride = max(1, Int((Double(source.w * source.h) / Double(target)).squareRoot().rounded()))

        func score(_ dx: Int, _ dy: Int) -> Double {
            var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0, n = 0.0
            var y = 0
            while y < source.h {
                let py = y + dy
                if py >= 0 && py < pano.h {
                    let srow = y * source.w, prow = py * pano.w
                    var x = 0
                    while x < source.w {
                        let px = x + dx
                        if px >= 0 && px < pano.w {
                            let a = Double(source.px[srow + x]), b = Double(pano.px[prow + px])
                            sa += a; sb += b; saa += a * a; sbb += b * b; sab += a * b; n += 1
                        }
                        x += stride
                    }
                }
                y += stride
            }
            guard n > 500 else { return -2 }
            let ca = saa - sa * sa / n, cb = sbb - sb * sb / n, cab = sab - sa * sb / n
            guard ca > 1e-9, cb > 1e-9 else { return -2 }
            return cab / (ca * cb).squareRoot()
        }

        var best = -2.0, bdx = 0, bdy = 0
        func sweep(_ cx: Int, _ cy: Int, _ radius: Int, _ step: Int) {
            var dx = cx - radius
            while dx <= cx + radius {
                var dy = cy - radius
                while dy <= cy + radius {
                    let s = score(dx, dy)
                    if s > best { best = s; bdx = dx; bdy = dy }
                    dy += step
                }
                dx += step
            }
        }
        sweep(0, 0, search, 8)
        sweep(bdx, bdy, 8, 2)
        sweep(bdx, bdy, 2, 1)
        return (best, bdx, bdy)
    }

    // MARK: - Fixtures

    enum Fixtures {

        struct Bundle {
            let dir: URL
            let urls: [URL]
            let images: [CGImage]
            let source: CGImage
            func cleanup() { try? FileManager.default.removeItem(at: dir) }
        }

        static func tempDir() throws -> URL {
            let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            return d
        }

        /// The repo's existing two-overlapping-halves fixture, as a bundle that also
        /// hands back the ORIGINAL — which is what the reconstruction is scored against.
        static func splitHalves() throws -> Bundle {
            let fullW = 900, fullH = 400, overlap = 220
            let original = SyntheticStitchTests.makeTexturedImage(width: fullW, height: fullH)
            let halfW = (fullW + overlap) / 2
            let left = SyntheticStitchTests.crop(original, CGRect(x: 0, y: 0, width: halfW, height: fullH))
            let right = SyntheticStitchTests.crop(original, CGRect(x: fullW - halfW, y: 0,
                                                                  width: halfW, height: fullH))
            let dir = try tempDir()
            let l = dir.appendingPathComponent("l.png"), r = dir.appendingPathComponent("r.png")
            try SyntheticStitchTests.writePNG(left, to: l)
            try SyntheticStitchTests.writePNG(right, to: r)
            return Bundle(dir: dir, urls: [l, r], images: [left, right], source: original)
        }

        /// Five frames sliding left-to-right across a flat subject, with the small
        /// vertical drift a handheld pass has. Pure translation is what the affine
        /// model is FOR, and it is the capture the "Planar (scan)" mode advertises.
        static func translatingScan(frames: Int = 5) throws -> Bundle {
            let subjectW = 1600, subjectH = 460
            let subject = scanSubject(width: subjectW, height: subjectH)
            let frameW = 520, frameH = 400
            let dy = [0, 12, -8, 16, -4]                     // handheld vertical drift
            let step = (subjectW - frameW) / (frames - 1)    // ~52% overlap
            let dir = try tempDir()
            var urls: [URL] = [], images: [CGImage] = []
            for i in 0..<frames {
                let x = i * step
                let y = 30 + (i < dy.count ? dy[i] : 0)
                let cg = subject.cropping(to: CGRect(x: x, y: y, width: frameW, height: frameH))!
                let u = dir.appendingPathComponent("scan\(i).png")
                try SyntheticStitchTests.writePNG(cg, to: u)
                urls.append(u); images.append(cg)
            }
            // Score against the band EVERY frame covers (the intersection, not the
            // union), so the NCC measures reconstruction and not coverage: the handheld
            // vertical drift leaves the top and bottom of the union covered by only
            // some frames, and scoring uncovered canvas against the subject would
            // penalise a perfectly-aligned mosaic.
            let lo = dy.prefix(frames).min() ?? 0, hi = dy.prefix(frames).max() ?? 0
            let y0 = 30 + hi, y1 = 30 + lo + frameH
            let covered = subject.cropping(to: CGRect(x: 0, y: y0, width: subjectW, height: y1 - y0))!
            return Bundle(dir: dir, urls: urls, images: images, source: covered)
        }

        /// A flat subject to scan: smooth gradient + ~1400 individually coloured,
        /// non-repeating blobs. NO regular structure of any kind.
        static func scanSubject(width: Int, height: Int,
                                seedValue: UInt64 = 0xA24BAED4963EE407) -> CGImage {
            let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            var seed = seedValue
            func rnd() -> Double {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                return Double(seed >> 11) / Double(UInt64(1) << 53)
            }
            // Gradient wash (large-scale structure without any periodicity).
            for band in 0..<64 {
                let t = Double(band) / 63
                ctx.setFillColor(CGColor(red: 0.10 + 0.25 * t, green: 0.14 + 0.18 * (1 - t),
                                         blue: 0.22 + 0.10 * t, alpha: 1))
                ctx.fill(CGRect(x: Double(band) * Double(width) / 64, y: 0,
                                width: Double(width) / 64 + 1, height: Double(height)))
            }
            for _ in 0..<1400 {
                let x = rnd() * Double(width), y = rnd() * Double(height)
                let s = 4 + rnd() * 22
                ctx.setFillColor(CGColor(red: rnd(), green: rnd(), blue: rnd(), alpha: 1))
                let roll = rnd()
                if roll > 0.66 {
                    ctx.fillEllipse(in: CGRect(x: x, y: y, width: s, height: s * (0.5 + rnd())))
                } else if roll > 0.33 {
                    ctx.fill(CGRect(x: x, y: y, width: s * (0.4 + rnd()), height: s))
                } else {
                    ctx.saveGState()
                    ctx.translateBy(x: x, y: y)
                    ctx.rotate(by: rnd() * .pi)      // arbitrary angles, no shared orientation
                    ctx.fill(CGRect(x: 0, y: 0, width: s * 1.6, height: s * 0.35))
                    ctx.restoreGState()
                }
            }
            return ctx.makeImage()!
        }

        static func stitch(_ urls: [URL], dir: URL, label: String,
                           geometry: CaptureGeometry) async throws -> PanoResult {
            let s = Stitcher()
            let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                    options: StitchOptions(projection: .planar, geometry: geometry,
                                                           bitDepth: .eight),
                                    outputDirectory: dir.appendingPathComponent(label))
            return try #require(try await s.run(req, progress: nil).first)
        }
    }
}
