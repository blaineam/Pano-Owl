import Testing
import simd
@testable import PanoStitch
@testable import PanoTypes

/// The rule that decides whether a registration is believed, and which of two
/// is believed more.
///
/// This is the half of the wrong-model fix that can be pinned down. Whether a
/// given photo set registers better as a pivot or as a flat scan is a question
/// only real frames can answer; whether the engine then *keeps the better one*
/// is arithmetic, and arithmetic is testable. Everything here is a constructed
/// `Registration` — no images, no OpenCV, no RNG.
struct GeometryModelChoiceTests {

    /// A camera the `hasCameraGeometry` gate will accept (rotational model).
    private static func camera(valid: Bool = true) -> CVBackend.CVCamera {
        CVBackend.CVCamera(focal: 900, aspect: 1, ppx: 0, ppy: 0,
                           R: [1, 0, 0, 0, 1, 0, 0, 0, 1], valid: valid)
    }

    private static func registration(placed: Int, of frames: Int,
                                     residualPx: Double,
                                     affine: Bool = false) -> CVBackend.Registration {
        var reg = CVBackend.Registration(
            homographies: Array(repeating: matrix_identity_float3x3, count: frames),
            valid: (0..<frames).map { $0 < placed },
            cameras: (0..<frames).map { camera(valid: $0 < placed) },
            warpedImageScale: affine ? 0 : 900,
            panoCount: 1)
        reg.isAffine = affine
        reg.residualPx = residualPx
        return reg
    }

    @Test("A solve that placed every frame at a sane residual is taken at its word")
    func cleanSolveIsDecisive() {
        // The measured figure from a real three-frame flat scan: 0.24 px under
        // the rotational model. Nothing about that set should cost a second pass.
        let reg = Self.registration(placed: 3, of: 3, residualPx: 0.24)
        #expect(Stitcher.isDecisive(reg, frames: 3))
    }

    @Test("A residual of zero means unmeasured, not perfect, and does not condemn a solve")
    func unmeasuredResidualIsNotAVerdict() {
        let reg = Self.registration(placed: 4, of: 4, residualPx: 0)
        #expect(Stitcher.isDecisive(reg, frames: 4))
    }

    @Test("Leaving a frame out is never decisive, however pretty the error")
    func droppedFrameIsNotDecisive() {
        let reg = Self.registration(placed: 2, of: 3, residualPx: 0.1)
        #expect(!Stitcher.isDecisive(reg, frames: 3))
    }

    @Test("Placing every frame but having to stretch to do it is not decisive either")
    func stretchedSolveIsNotDecisive() {
        let reg = Self.registration(placed: 3, of: 3,
                                    residualPx: Stitcher.decisiveResidualPx + 1)
        #expect(!Stitcher.isDecisive(reg, frames: 3))
    }

    @Test("More frames placed wins, even at a worse residual")
    func placementBeatsResidual() {
        let fewer = Self.registration(placed: 2, of: 4, residualPx: 0.1)
        let more = Self.registration(placed: 4, of: 4, residualPx: 2.0)
        #expect(Stitcher.isBetter(more, than: fewer))
        #expect(!Stitcher.isBetter(fewer, than: more))
    }

    @Test("Between equal placements, only a clear residual win swaps the model")
    func residualNeedsAMargin() {
        let incumbent = Self.registration(placed: 3, of: 3, residualPx: 1.00)
        // Registration is not bit-wise repeatable; a hair's difference is noise.
        let hair = Self.registration(placed: 3, of: 3, residualPx: 0.95)
        let clear = Self.registration(placed: 3, of: 3, residualPx: 0.50)
        #expect(!Stitcher.isBetter(hair, than: incumbent))
        #expect(Stitcher.isBetter(clear, than: incumbent))
    }

    @Test("A solve with no usable transforms never displaces one that has them")
    func unusableNeverWins() {
        let usable = Self.registration(placed: 3, of: 3, residualPx: 2.0)
        var useless = Self.registration(placed: 3, of: 3, residualPx: 0.01, affine: true)
        useless.cameras = useless.cameras.map {
            var c = $0; c.R = []; return c          // neither camera nor absolute transforms
        }
        #expect(!Stitcher.isBetter(useless, than: usable))
        #expect(!Stitcher.isDecisive(useless, frames: 3))
    }

    @Test("An affine solve with absolute transforms is a legitimate answer")
    func affineWithTransformsCounts() {
        // The planar mosaic's own model: focal is a placeholder, but the R slot
        // carries a real reference→image affine, and that is what makes the
        // flat-scan path work at all.
        let affine = Self.registration(placed: 3, of: 3, residualPx: 0.26, affine: true)
        #expect(affine.hasAbsoluteTransforms)
        #expect(Stitcher.isDecisive(affine, frames: 3))
    }

    @Test("A stated geometry is not a parameter the fallback chain may sweep")
    func explicitGeometrySurvivesTheOptions() {
        var options = StitchOptions(projection: .planar, geometry: .planar)
        options.autoGeometry = false
        #expect(options.geometry == .planar)
        #expect(!options.autoGeometry)
    }
}
