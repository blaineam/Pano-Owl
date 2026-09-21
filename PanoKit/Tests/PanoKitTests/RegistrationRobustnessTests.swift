import Testing
import Foundation
import CoreGraphics
import simd
@testable import PanoStitch
import PanoTypes

/// Registration robustness: the two-stage detector, lens-distortion handling,
/// horizon levelling, capture-time camera priors, and determinism.
///
/// FIXTURE RULE — this repo has been bitten repeatedly, see `AdjusterRetryTests`:
/// synthetic textures must not be built from regular grids. Identical descriptors
/// at grid crossings alias-match NON-overlapping frames, and because the matching
/// RNGs are seeded an unlucky draw then fails every single run. The default
/// texture here is a smooth gradient plus dense, individually-unique blobs. The
/// one deliberately grid-bearing texture (`Fixture.Texture.repetitive`) exists
/// precisely to prove the strong detector survives that trap, and its assertions
/// are about the geometry surviving, not about the grid.
struct RegistrationRobustnessTests {

    // MARK: - Determinism

    /// OpenCV's FLANN-LSH tables come from the process-global `rand()` and RANSAC
    /// from the per-thread `cv::theRNG()`, so the SECOND stitch in a process used
    /// to see different matches than a fresh launch — a real shipped bug (identical
    /// frames registered rotational camera geometry on the first run, then fell back
    /// to a degenerate gigapixel planar composite on the next). Every matching entry
    /// point re-seeds; this pins that down for the two-stage detector, which adds
    /// two more of them.
    @Test("Registering the same set twice in one process yields identical geometry")
    func determinismWithinProcess() throws {
        guard CVBackend.isOnline else { return }
        let set = Fixture.pan(yaws: [-40, -20, 0, 20, 40])

        let a = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                       matchConf: 0.5)
        let b = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                       matchConf: 0.5)

        #expect(a.valid == b.valid)
        #expect(a.warpedImageScale == b.warpedImageScale)
        #expect(a.detectorUsed == b.detectorUsed)
        #expect(a.waveModeUsed == b.waveModeUsed)
        #expect(a.matches.count == b.matches.count)
        for i in 0..<a.cameras.count {
            #expect(a.cameras[i].focal == b.cameras[i].focal, "focal drifted on frame \(i)")
            #expect(a.cameras[i].valid == b.cameras[i].valid)
            #expect(a.cameras[i].R == b.cameras[i].R, "rotation drifted on frame \(i)")
            #expect(a.homographies[i] == b.homographies[i], "homography drifted on frame \(i)")
        }
        // Bit-identical, not merely close: "pure function of its inputs" is the claim.
        for k in 0..<min(a.matches.count, b.matches.count) {
            #expect(a.matches[k].si == b.matches[k].si)
            #expect(a.matches[k].sj == b.matches[k].sj)
        }
    }

    /// Determinism has to survive the distortion search and the prior seeding too —
    /// both introduce fresh matching / fitting work between the two runs.
    @Test("Determinism holds with distortion estimation and camera priors enabled")
    func determinismWithAllPathsOn() throws {
        guard CVBackend.isOnline else { return }
        let set = Fixture.pan(yaws: [-30, -15, 0, 15, 30], k1: -0.2)
        func run() throws -> CVBackend.Registration {
            try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                   matchConf: 0.5, focalPriorPx: set.focal,
                                   sourceCameras: set.sourceCameras, estimateDistortion: true)
        }
        let a = try run(), b = try run()
        #expect(a.estimatedK1 == b.estimatedK1)
        #expect(a.residualPx == b.residualPx)
        for i in 0..<a.cameras.count {
            #expect(a.cameras[i].focal == b.cameras[i].focal)
            #expect(a.cameras[i].R == b.cameras[i].R)
            #expect(a.cameras[i].k1 == b.cameras[i].k1)
        }
    }

    // MARK: - Lens distortion

    /// A pure-rotation pinhole bundle adjuster cannot absorb barrel distortion: it
    /// shows up as residual growing toward the frame edges, which is exactly the
    /// "works on some cameras, not others" complaint. Render a set through a KNOWN
    /// barrel distortion and check the 1-D shared-k1 search finds it and that the
    /// residual actually drops.
    @Test("A known barrel distortion is recovered by the shared-k1 search")
    func recoversKnownBarrelDistortion() throws {
        guard CVBackend.isOnline else { return }
        let trueK1 = -0.25
        let set = Fixture.pan(yaws: [-30, -15, 0, 15, 30], k1: trueK1)

        let reg = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                         matchConf: 0.5, focalPriorPx: set.focal,
                                         estimateDistortion: true)

        #expect(reg.estimatedK1 < 0, "barrel is k1 < 0; got \(reg.estimatedK1)")
        #expect(abs(reg.estimatedK1 - trueK1) < 0.09,
                "k1 \(reg.estimatedK1) not close to the rendered \(trueK1)")
        // The whole justification for modelling the lens: less residual.
        #expect(reg.residualPx < reg.residualPxPinhole * 0.75,
                "residual \(reg.residualPx)px vs pinhole \(reg.residualPxPinhole)px — no material gain")
        // The coefficient has to ride out on the cameras or the warper silently
        // reintroduces the distortion at full resolution.
        for (i, c) in reg.cameras.enumerated() where c.valid {
            #expect(c.k1 != 0, "camera \(i) registered but carries no distortion coefficient")
        }
    }

    /// The estimator must not invent a lens that isn't there. An undistorted set
    /// stays pinhole — adopting a spurious k1 would bend straight content.
    @Test("An undistorted set stays pinhole (no spurious k1 adopted)")
    func undistortedSetStaysPinhole() throws {
        guard CVBackend.isOnline else { return }
        let set = Fixture.pan(yaws: [-30, -15, 0, 15, 30])
        let reg = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                         matchConf: 0.5, focalPriorPx: set.focal,
                                         estimateDistortion: true)
        #expect(abs(reg.estimatedK1) < 0.05, "invented k1 = \(reg.estimatedK1) on a pinhole set")
        for c in reg.cameras where c.valid { #expect(abs(c.k1) < 0.05) }
    }

    /// A MEASURED lens profile is undistorted before feature detection, so the
    /// geometry is clean without any search at all — and the coefficient still has
    /// to reach the cameras for the warp maps to fold it back in.
    @Test("A measured lens profile is consumed without needing the search")
    func measuredDistortionIsConsumed() throws {
        guard CVBackend.isOnline else { return }
        let trueK1 = -0.22
        let set = Fixture.pan(yaws: [-30, -15, 0, 15, 30], k1: trueK1)
        let reg = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                         matchConf: 0.5, focalPriorPx: set.focal,
                                         sourceCameras: set.sourceCameras(withDistortion: true),
                                         estimateDistortion: false)
        #expect(reg.valid.allSatisfy { $0 }, "measured-lens set lost frames")
        for (i, c) in reg.cameras.enumerated() where c.valid {
            #expect(c.k1 < 0, "camera \(i) k1 = \(c.k1); measured barrel should have travelled through")
        }
        // Distortion removed up front → the residual reported IS the corrected one.
        #expect(reg.residualPx < 3.0, "residual \(reg.residualPx)px after measured undistortion")
    }

    // MARK: - Wave correction / horizon levelling

    /// `waveCorrect(HORIZ)` works out the vertical from the SPREAD of the cameras'
    /// image-right vectors. On a vertical column every right vector is the same, the
    /// moment matrix is rank-1, and the axis it picks is arbitrary — a visibly
    /// rolled horizon. Correction must be skipped instead.
    @Test("A vertical column capture is not rolled by wave correction")
    func verticalColumnIsNotRolled() throws {
        guard CVBackend.isOnline else { return }
        let set = Fixture.column(pitches: [-30, -15, 0, 15, 30])
        let reg = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                         matchConf: 0.5, focalPriorPx: set.focal)
        #expect(reg.waveModeUsed == .none,
                "wave correction should be skipped on a degenerate column, got \(reg.waveModeUsed)")
        let roll = try #require(Fixture.panoRollDegrees(reg: reg, truth: set.rotations))
        #expect(abs(roll) < 6, "vertical column rolled by \(roll)°")
    }

    /// A measurement beats a heuristic over rotation matrices. With gravity supplied
    /// the column is not merely un-rolled, it is genuinely levelled: the pano's +Y
    /// axis becomes the measured "down".
    @Test("Measured gravity levels a column that waveCorrect cannot")
    func gravityLevelsTheColumn() throws {
        guard CVBackend.isOnline else { return }
        let set = Fixture.column(pitches: [-30, -15, 0, 15, 30])
        let reg = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                         matchConf: 0.5, focalPriorPx: set.focal,
                                         sourceCameras: set.sourceCameras(withGravity: true))
        #expect(reg.waveModeUsed == .gravity,
                "expected gravity levelling, got \(reg.waveModeUsed)")
        let down = try #require(Fixture.panoDown(reg: reg, truth: set.rotations))
        // The whole point: world down lands on the pano's +Y, so the equirect
        // horizon sits on the equator instead of wherever frame 0 happened to aim.
        #expect(down.y > 0.97, "levelled pano down = \(down); +Y should be true down")
        #expect(abs(down.x) < 0.12, "residual roll in a gravity-levelled pano: \(down)")
    }

    /// The flip side: a genuinely rolled horizontal pan is NOT degenerate, and the
    /// horizontal axis is the right pick — auto selection must still choose it, and
    /// it must measurably reduce the roll.
    ///
    /// It barely eliminates any of it, and that is a property of `waveCorrect`
    /// rather than a defect here: it infers the vertical from the moment of the
    /// cameras' image-right vectors, and a uniformly rolled pan sweeps those vectors
    /// around a CONE instead of within a plane. Over a limited arc the cone's
    /// least-represented direction is itself tilted, so most of the roll survives.
    /// Measured over this fixture at three roll angles: 7.8°→6.6°, 14.7°→12.7°,
    /// 21.7°→19.3°. Only a measurement closes that gap — see the companion test.
    @Test("A rolled horizontal pan picks the horizontal axis and reduces the roll")
    func rolledHorizontalPanPicksHorizontalAxis() throws {
        guard CVBackend.isOnline else { return }
        let set = Fixture.pan(yaws: [-40, -20, 0, 20, 40], roll: 18)
        let corrected = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                               matchConf: 0.5, focalPriorPx: set.focal)
        let uncorrected = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                                 matchConf: 0.5, focalPriorPx: set.focal,
                                                 waveMode: .none)
        #expect(corrected.waveModeUsed == .horizontal,
                "expected horizontal wave correction, got \(corrected.waveModeUsed)")
        let after = abs(try #require(Fixture.panoRollDegrees(reg: corrected, truth: set.rotations)))
        let before = abs(try #require(Fixture.panoRollDegrees(reg: uncorrected, truth: set.rotations)))
        #expect(after < before - 0.5, "roll \(before)° → \(after)°: correction achieved nothing")
    }

    /// The claim that justifies preferring a measurement over the heuristic: on the
    /// very set `waveCorrect` can only partly fix, gravity fixes completely.
    @Test("Measured gravity beats waveCorrect on a rolled pan")
    func gravityBeatsWaveCorrectOnRolledPan() throws {
        guard CVBackend.isOnline else { return }
        let set = Fixture.pan(yaws: [-40, -20, 0, 20, 40], roll: 18)
        let heuristic = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                               matchConf: 0.5, focalPriorPx: set.focal)
        let measured = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                              matchConf: 0.5, focalPriorPx: set.focal,
                                              sourceCameras: set.sourceCameras(withGravity: true))
        #expect(measured.waveModeUsed == .gravity)
        let withGravity = abs(try #require(Fixture.panoRollDegrees(reg: measured, truth: set.rotations)))
        let withHeuristic = abs(try #require(Fixture.panoRollDegrees(reg: heuristic, truth: set.rotations)))
        #expect(withGravity < 2, "gravity-levelled pano still rolled \(withGravity)°")
        #expect(withGravity < withHeuristic,
                "gravity (\(withGravity)°) should beat waveCorrect (\(withHeuristic)°)")
    }

    // MARK: - Capture-time camera priors

    /// Priors initialise; features place.
    ///
    /// This set — low contrast, 25° steps, only partial overlap — leaves the
    /// pairwise homographies too weak to chain: the un-seeded solve reports camera
    /// geometry but the rotations are nonsense (measured: 120° mean relative-angle
    /// error, i.e. frames scattered around the sphere, which is exactly the failure
    /// mode that smears a canvas). Starting the bundle adjustment from the measured
    /// rotations instead lands it within a degree of truth.
    ///
    /// The load-bearing assertion is the LAST one: the two runs place exactly the
    /// same frames. Priors changed the geometry, not the membership.
    @Test("Measured rotations rescue a solve the chained homographies get wrong")
    func rotationPriorsRescueABrokenSolve() throws {
        guard CVBackend.isOnline else { return }
        let set = Fixture.pan(yaws: [-50, -25, 0, 25, 50], texture: .lowContrast, contrast: 0.35)

        let plain = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                           matchConf: 0.5)
        let seeded = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                            matchConf: 0.5, sourceCameras: set.sourceCameras)

        let plainErr = try #require(Fixture.relativeAngleErrorDegrees(reg: plain, truth: set.rotations))
        let seededErr = try #require(Fixture.relativeAngleErrorDegrees(reg: seeded, truth: set.rotations))

        #expect(seeded.hasCameraGeometry, "seeded solve produced no camera geometry")
        #expect(seededErr < 3.0, "seeded solve is \(seededErr)° off the measured rotations")
        #expect(seededErr < plainErr / 4,
                "seeding barely helped: \(plainErr)° → \(seededErr)°")
        #expect(seeded.valid == plain.valid,
                """
                priors changed which frames were placed (\(plain.valid) → \(seeded.valid)). \
                Capture data must corroborate and initialise, never position: features are \
                the only positional evidence.
                """)
    }

    /// `focalPriorPx` is a single set-wide EXIF median, and the bridge used to
    /// overwrite EVERY camera's focal with it (and force aspect = 1). For a pan where
    /// the user switched lenses mid-sweep that hands the ultra-wide frames the tele's
    /// focal. Per-frame priors must win, and the two lenses must stay distinguishable
    /// in the result rather than collapsing onto the median.
    @Test("A mixed-lens set keeps per-frame focals instead of collapsing to the median")
    func mixedLensSetKeepsPerFrameFocals() throws {
        guard CVBackend.isOnline else { return }
        let set = Fixture.mixedLensPan(yaws: [-40, -20, 0, 20, 45, 70],
                                       fovs: [55, 55, 55, 90, 90, 90])
        let reg = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                         matchConf: 0.5, focalPriorPx: set.focal,
                                         sourceCameras: set.sourceCameras)
        #expect(reg.hasCameraGeometry)
        let placed = (0..<reg.cameras.count).filter { reg.cameras[$0].valid }
        #expect(placed.count >= 5, "mixed-lens set lost frames: \(reg.valid)")
        for i in placed {
            let rel = abs(reg.cameras[i].focal - set.focals[i]) / set.focals[i]
            #expect(rel < 0.15,
                    "frame \(i): focal \(reg.cameras[i].focal) vs true \(set.focals[i]) — collapsed to the median?")
        }
        // The load-bearing property: the two lenses stay apart.
        let tele = placed.filter { set.focals[$0] > set.focal * 0.9 }.map { reg.cameras[$0].focal }
        let wide = placed.filter { set.focals[$0] < set.focal * 0.9 }.map { reg.cameras[$0].focal }
        if let t = tele.min(), let w = wide.max() {
            #expect(t > w * 1.5, "tele \(t) and wide \(w) focals collapsed together")
        }
    }

    /// The design principle the file documents and that must survive every change:
    /// capture data corroborates, it never positions. A frame with NO feature
    /// support stays out even when its measured rotation is perfect — an AR-drift
    /// misplacement smears good content across the canvas, which is worse than a gap.
    @Test("A frame with perfect priors but no feature support is still left out")
    func priorsDoNotPlaceAnUnsupportedFrame() throws {
        guard CVBackend.isOnline else { return }
        // Four overlapping frames plus one aimed 150° away at unrelated content: it
        // cannot match anything, but it carries a correct rotation and focal.
        var set = Fixture.pan(yaws: [-30, -15, 0, 15, 30])
        let orphan = Fixture.flatFrame(width: set.width, height: set.height)
        set.images.append(orphan.image)
        set.rotations.append(Fixture.rotation(yawDeg: 150, pitchDeg: 0, rollDeg: 0))

        let reg = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                         matchConf: 0.5, focalPriorPx: set.focal,
                                         sourceCameras: set.sourceCameras)
        #expect(reg.valid[5] == false,
                "a featureless frame was placed from its prior alone — AR must never position")
        #expect(reg.valid[0...4].filter { $0 }.count >= 4, "the real frames should still register")
    }

    // MARK: - Detector quality on the content ORB is worst at

    /// Repetitive texture aliases binary descriptors into confident matches between
    /// NON-overlapping frames. There is no direct view of the edge list from Swift,
    /// so sanity is asserted where a bad edge would actually show: a spurious
    /// constraint between frames 80° apart cannot be satisfied by any rotation, so
    /// it distorts the focal and the recovered inter-frame angles.
    @Test("Repetitive texture: the strong detector's geometry stays sane")
    func repetitiveTextureGeometryIsSane() throws {
        guard CVBackend.isOnline else { return }
        let set = Fixture.pan(yaws: [-40, -20, 0, 20, 40], texture: .repetitive)
        let reg = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                         matchConf: 0.5)

        #expect(reg.valid.allSatisfy { $0 }, "frames dropped: \(reg.valid)")
        #expect(reg.hasCameraGeometry, "no camera geometry — fell back to planar")
        let focals = reg.cameras.filter { $0.valid }.map(\.focal)
        for f in focals {
            #expect(abs(f - set.focal) / set.focal < 0.10,
                    "focal \(f) vs true \(set.focal) — aliased edges bend the calibration")
        }
        let err = try #require(Fixture.relativeAngleErrorDegrees(reg: reg, truth: set.rotations))
        #expect(err < 3.0, "inter-frame angles off by \(err)° on repetitive texture")
    }

    /// The measured payoff, stated as a comparison rather than an absolute: on the
    /// content the strong detector exists for, its correspondences must explain the
    /// geometry better than ORB's.
    @Test("The strong detector lowers residual against ORB on repetitive texture")
    func strongDetectorBeatsOrbOnRepetitiveTexture() throws {
        guard CVBackend.isOnline else { return }
        let set = Fixture.pan(yaws: [-40, -20, 0, 20, 40], texture: .repetitive)
        let strong = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                            matchConf: 0.5)
        let orbOnly = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                             matchConf: 0.5, detector: .orb)
        #expect(orbOnly.detectorUsed == .orb, "the legacy single-stage path must stay selectable")
        #expect(strong.detectorUsed != .orb,
                "stage two fell back to ORB — the strong detector never linked or was rejected")
        #expect(strong.residualPx < orbOnly.residualPx,
                "strong \(strong.residualPx)px vs ORB \(orbOnly.residualPx)px — no measured gain")
    }

    /// Low texture (smooth walls, sky, evenly-lit interiors) is the other half of
    /// the same complaint. The interesting property here is not that the strong
    /// detector wins — on this particular synthetic texture (soft blobs on a smooth
    /// gradient, resampled through the equirect projection) SIFT's scale-space
    /// actually finds LESS than ORB's corner detector, and the adoption gate
    /// correctly refuses it and falls back. That is the safety net working, and it
    /// is worth a test: the two-stage scheme must never make a set worse than
    /// single-stage ORB would have.
    @Test("Low-texture set registers with sane geometry whichever detector wins")
    func lowTextureGeometryIsSane() throws {
        guard CVBackend.isOnline else { return }
        let set = Fixture.pan(yaws: [-30, -15, 0, 15, 30], texture: .lowContrast, contrast: 0.45)
        let reg = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                         matchConf: 0.5)
        let orbOnly = try CVBackend.register(cgImages: set.images, model: CVBackend.cameraModel(for: .rotational),
                                             matchConf: 0.5, detector: .orb)
        #expect(reg.valid.allSatisfy { $0 }, "frames dropped on low texture: \(reg.valid)")
        #expect(reg.hasCameraGeometry, "low-texture set fell back to planar")
        let err = try #require(Fixture.relativeAngleErrorDegrees(reg: reg, truth: set.rotations))
        #expect(err < 3.0, "inter-frame angles off by \(err)° on low texture")
        #expect(reg.valid.filter { $0 }.count >= orbOnly.valid.filter { $0 }.count,
                "two-stage placed fewer frames than plain ORB — the adoption gate let a bad set through")
        #expect(reg.residualPx <= orbOnly.residualPx + 1e-9,
                "two-stage residual \(reg.residualPx)px is worse than plain ORB's \(orbOnly.residualPx)px")
    }
}

// MARK: - Fixtures

/// Synthetic capture rig. Renders perspective views out of an equirectangular
/// texture through an explicit, documented camera convention so ground-truth
/// rotations, focal and gravity are all exactly known.
///
/// Convention (matching `SourceCamera` / OpenCV): camera basis is +X right,
/// +Y DOWN, +Z along the optical axis; world basis is +X east, +Y down, +Z north,
/// so world gravity is (0, 1, 0). `rotation` is camera→world.
enum Fixture {

    enum Texture { case unique, repetitive, lowContrast }

    struct Set {
        var images: [CGImage]
        var rotations: [simd_float3x3]      // ground-truth camera→world
        var focal: Double                   // ground-truth focal in view pixels (median)
        var focals: [Double] = []           // ground-truth focal PER FRAME (mixed-lens sets)
        var width: Int
        var height: Int
        var k1: Double                      // barrel distortion the views were rendered through

        /// Priors as the guided capture path would supply them.
        var sourceCameras: [SourceCamera?] { sourceCameras(withDistortion: false, withGravity: false) }

        func sourceCameras(withDistortion: Bool = false, withGravity: Bool = false) -> [SourceCamera?] {
            rotations.enumerated().map { (i, R) in
                SourceCamera(rotation: R,
                             focalPx: Float(i < focals.count ? focals[i] : focal),
                             aspect: 1,
                             principalPoint: SIMD2(Float(width) / 2, Float(height) / 2),
                             referenceSize: SIMD2(Float(width), Float(height)),
                             radialDistortion: withDistortion && k1 != 0
                                 ? SIMD2(Float(k1), 0) : nil,
                             gravity: withGravity ? SIMD3(0, 1, 0) : nil)
            }
        }
    }

    // MARK: Capture patterns

    static func pan(yaws: [Double], roll: Double = 0, k1: Double = 0,
                    texture: Texture = .unique, contrast: Double = 1,
                    fovDegrees: Double = 60, size: (w: Int, h: Int) = (480, 400)) -> Set {
        make(poses: yaws.map { (yaw: $0, pitch: 0, roll: roll) },
             k1: k1, texture: texture, contrast: contrast, fovDegrees: fovDegrees, size: size)
    }

    static func column(pitches: [Double], k1: Double = 0, texture: Texture = .unique) -> Set {
        make(poses: pitches.map { (yaw: 0, pitch: $0, roll: 0) }, k1: k1, texture: texture)
    }

    private static func make(poses: [(yaw: Double, pitch: Double, roll: Double)],
                             k1: Double, texture: Texture, contrast: Double = 1,
                             fovDegrees: Double = 60, size: (w: Int, h: Int) = (480, 400),
                             perFrameFov: [Double]? = nil) -> Set {
        let eqW = max(2048, size.w * 5), eqH = max(1024, size.w * 5 / 2)
        let src = equirect(eqW, eqH, texture: texture, contrast: contrast)
        let vW = size.w, vH = size.h
        func f(_ fov: Double) -> Double { Double(vW) / (2 * tan(fov / 2 * .pi / 180)) }
        var images: [CGImage] = []
        var rots: [simd_float3x3] = []
        var focals: [Double] = []
        for (i, p) in poses.enumerated() {
            let R = rotation(yawDeg: p.yaw, pitchDeg: p.pitch, rollDeg: p.roll)
            let fl = f(perFrameFov?[i] ?? fovDegrees)
            images.append(render(src: src, eqW: eqW, eqH: eqH, R: R,
                                 vW: vW, vH: vH, focal: fl, k1: k1))
            rots.append(R)
            focals.append(fl)
        }
        let sorted = focals.sorted()
        let median = sorted.isEmpty ? f(fovDegrees) : sorted[sorted.count / 2]
        return Set(images: images, rotations: rots, focal: median, focals: focals,
                   width: vW, height: vH, k1: k1)
    }

    /// A pan shot with the lens changed part-way through — the case a single
    /// EXIF-median focal cannot describe.
    static func mixedLensPan(yaws: [Double], fovs: [Double]) -> Set {
        make(poses: yaws.map { (yaw: $0, pitch: 0, roll: 0) }, k1: 0, texture: .unique,
             perFrameFov: fovs)
    }

    /// A frame with essentially no matchable structure — a soft vignette only.
    /// Used to prove an unsupported frame is left out no matter how good its prior.
    static func flatFrame(width: Int, height: Int) -> (image: CGImage, _ignored: Int) {
        var px = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let dx = Double(x) / Double(width) - 0.5, dy = Double(y) / Double(height) - 0.5
                let v = UInt8(max(0, min(255, 150 - 90 * (dx * dx + dy * dy) * 4)))
                px[i] = v; px[i + 1] = v; px[i + 2] = v; px[i + 3] = 255
            }
        }
        return (cgImage(px, width, height), 0)
    }

    // MARK: Geometry

    /// camera→world for yaw about world +Y (down), pitch about world +X (right),
    /// roll about the camera's +Z (optical axis). R = Ry·Rx·Rz.
    static func rotation(yawDeg: Double, pitchDeg: Double, rollDeg: Double) -> simd_float3x3 {
        func mul(_ a: [Double], _ b: [Double]) -> [Double] {   // row-major 3x3
            var o = [Double](repeating: 0, count: 9)
            for r in 0..<3 { for c in 0..<3 {
                o[r * 3 + c] = a[r * 3] * b[c] + a[r * 3 + 1] * b[3 + c] + a[r * 3 + 2] * b[6 + c]
            } }
            return o
        }
        let y = yawDeg * .pi / 180, p = pitchDeg * .pi / 180, r = rollDeg * .pi / 180
        let Ry = [cos(y), 0, sin(y), 0, 1, 0, -sin(y), 0, cos(y)]
        let Rx = [1, 0, 0, 0, cos(p), -sin(p), 0, sin(p), cos(p)]
        let Rz = [cos(r), -sin(r), 0, sin(r), cos(r), 0, 0, 0, 1]
        let m = mul(mul(Ry, Rx), Rz)
        // simd_float3x3 is column-major: columns[c][r] = m[r*3 + c].
        return simd_float3x3(SIMD3(Float(m[0]), Float(m[3]), Float(m[6])),
                             SIMD3(Float(m[1]), Float(m[4]), Float(m[7])),
                             SIMD3(Float(m[2]), Float(m[5]), Float(m[8])))
    }

    private static func mat(_ rowMajor: [Double]) -> simd_double3x3 {
        simd_double3x3(SIMD3(rowMajor[0], rowMajor[3], rowMajor[6]),
                       SIMD3(rowMajor[1], rowMajor[4], rowMajor[7]),
                       SIMD3(rowMajor[2], rowMajor[5], rowMajor[8]))
    }

    private static func toDouble(_ m: simd_float3x3) -> simd_double3x3 {
        simd_double3x3(SIMD3(Double(m[0][0]), Double(m[0][1]), Double(m[0][2])),
                       SIMD3(Double(m[1][0]), Double(m[1][1]), Double(m[1][2])),
                       SIMD3(Double(m[2][0]), Double(m[2][1]), Double(m[2][2])))
    }

    // MARK: Ground-truth comparisons

    /// Mean absolute error, in degrees, between the recovered and true RELATIVE
    /// rotations of every registered pair. Relative angles are gauge-invariant, so
    /// this measures the solve without caring which global frame it landed in.
    static func relativeAngleErrorDegrees(reg: CVBackend.Registration,
                                          truth: [simd_float3x3]) -> Double? {
        let idx = (0..<min(reg.cameras.count, truth.count)).filter { reg.cameras[$0].valid }
        guard idx.count >= 2 else { return nil }
        var total = 0.0, count = 0.0
        for a in 0..<idx.count {
            for b in (a + 1)..<idx.count {
                let i = idx[a], j = idx[b]
                let Re = mat(reg.cameras[i].R).transpose * mat(reg.cameras[j].R)
                let Rt = toDouble(truth[i]).transpose * toDouble(truth[j])
                let d = Re.transpose * Rt
                let tr = min(3.0, max(-1.0, d[0][0] + d[1][1] + d[2][2]))
                let ang = acos(min(1, max(-1, (tr - 1) / 2))) * 180 / .pi
                guard ang.isFinite else { continue }
                total += ang; count += 1
            }
        }
        return count > 0 ? total / count : nil
    }

    /// World "down" expressed in the panorama's own frame. Computed the same way the
    /// bridge levels from gravity: R_solved(i)·R_true(i)ᵀ·down is the gauge rotation
    /// applied to the true vertical, and it is identical for every frame up to solve
    /// error, so averaging is safe.
    static func panoDown(reg: CVBackend.Registration, truth: [simd_float3x3]) -> SIMD3<Double>? {
        let idx = (0..<min(reg.cameras.count, truth.count)).filter { reg.cameras[$0].valid }
        guard !idx.isEmpty else { return nil }
        var acc = SIMD3<Double>(0, 0, 0)
        for i in idx {
            let v = mat(reg.cameras[i].R) * (toDouble(truth[i]).transpose * SIMD3<Double>(0, 1, 0))
            guard v.x.isFinite, v.y.isFinite, v.z.isFinite else { continue }
            acc += v
        }
        let n = simd_length(acc)
        return n > 1e-9 ? acc / n : nil
    }

    /// Roll of the panorama, in degrees: the sideways lean of world "down" in the
    /// pano frame. Pitch is deliberately NOT penalised — a pan shot looking 30° down
    /// legitimately produces a pitched panorama; only ROLL tilts the horizon.
    static func panoRollDegrees(reg: CVBackend.Registration, truth: [simd_float3x3]) -> Double? {
        guard let d = panoDown(reg: reg, truth: truth) else { return nil }
        return atan2(d.x, d.y) * 180 / .pi
    }

    // MARK: Rendering

    /// Perspective view through an optional barrel lens.
    ///
    /// The rendered image is the OBSERVED (distorted) one, so each output pixel is
    /// undistorted to its ideal position first and the camera ray is formed there —
    /// exactly inverting what the bridge does when it removes the lens.
    private static func render(src: [UInt8], eqW: Int, eqH: Int, R: simd_float3x3,
                               vW: Int, vH: Int, focal: Double, k1: Double) -> CGImage {
        let cx = Double(vW) / 2, cy = Double(vH) / 2
        var out = [UInt8](repeating: 0, count: vW * vH * 4)
        let Rd = toDouble(R)
        for y in 0..<vH {
            for x in 0..<vW {
                var nx = (Double(x) - cx) / focal
                var ny = (Double(y) - cy) / focal
                if k1 != 0 {
                    // Fixed-point inversion of x' = x(1 + k1·r²).
                    let x0 = nx, y0 = ny
                    for _ in 0..<8 {
                        let r2 = nx * nx + ny * ny
                        let s = 1 + k1 * r2
                        guard abs(s) > 1e-9 else { break }
                        nx = x0 / s; ny = y0 / s
                    }
                }
                let d = simd_normalize(SIMD3<Double>(nx, ny, 1))
                let w = Rd * d
                let lon = atan2(w.x, w.z)
                let lat = asin(max(-1, min(1, -w.y)))
                var su = Int((lon + .pi) / (2 * .pi) * Double(eqW))
                su = ((su % eqW) + eqW) % eqW
                let sv = max(0, min(eqH - 1, Int((.pi / 2 - lat) / .pi * Double(eqH))))
                let si = (sv * eqW + su) * 4, oi = (y * vW + x) * 4
                out[oi] = src[si]; out[oi + 1] = src[si + 1]; out[oi + 2] = src[si + 2]
                out[oi + 3] = 255
            }
        }
        return cgImage(out, vW, vH)
    }

    /// Equirectangular source texture.
    ///
    /// `.unique` — a smooth two-axis gradient plus ~1400 individually coloured blobs
    /// of varying radius. No repeated motif anywhere, so a descriptor match is
    /// either correct or noise; this is the texture every geometry assertion relies
    /// on. `.repetitive` deliberately adds the 48 px grid that aliases binary
    /// descriptors (the trap `AdjusterRetryTests` documents). `.lowContrast` keeps
    /// the blobs but compresses their amplitude toward the background, which is what
    /// an evenly-lit interior wall looks like to a detector.
    private static func equirect(_ w: Int, _ h: Int, texture: Texture, contrast: Double) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: w * h * 4)
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func rnd() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / Double(UInt64(1) << 53)
        }
        let amp = contrast
        let blobs = texture == .lowContrast ? 380 : 1400
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let grid = (texture == .repetitive && (x % 48 < 3 || y % 48 < 3)) ? 60 : 0
                px[i]     = UInt8(min(255, 40 + x * 170 / w + grid))
                px[i + 1] = UInt8(min(255, 40 + y * 170 / h + grid))
                px[i + 2] = UInt8(min(255, 90 + grid))
                px[i + 3] = 255
            }
        }
        for _ in 0..<blobs {
            let cx = Int(rnd() * Double(w)), cy = Int(rnd() * Double(h))
            let rad = 3 + Int(rnd() * 11)
            let base = [rnd(), rnd(), rnd()]
            for dy in -rad...rad {
                for dx in -rad...rad where dx * dx + dy * dy <= rad * rad {
                    let xx = cx + dx, yy = cy + dy
                    guard xx >= 0, xx < w, yy >= 0, yy < h else { continue }
                    let i = (yy * w + xx) * 4
                    for c in 0..<3 {
                        let bg = Double(px[i + c])
                        let fg = base[c] * 255
                        px[i + c] = UInt8(max(0, min(255, bg + (fg - bg) * amp)))
                    }
                }
            }
        }
        return px
    }

    private static func cgImage(_ px: [UInt8], _ w: Int, _ h: Int) -> CGImage {
        var buf = px
        let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8,
                            bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }
}
