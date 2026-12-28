import Foundation
import CoreGraphics
import simd

/// Output surface geometry for a stitch.
public enum PanoProjection: String, Codable, Sendable, CaseIterable {
    case planar
    case cylindrical
    case spherical // equirectangular — the 360/HDRI/web/AVP-friendly target

    public var displayName: String {
        switch self {
        case .planar: return "Planar"
        case .cylindrical: return "Cylindrical"
        case .spherical: return "Spherical"   // full OR partial 360 — whatever arc you capture
        }
    }
}

/// How the frames were captured — drives the bundle-adjustment camera model.
public enum CaptureGeometry: String, Codable, Sendable, CaseIterable {
    case rotational // camera pivots about the nodal point (tripod / handheld pan)
    case planar     // camera translates across a flat subject (scanner / wall)

    public var displayName: String { self == .rotational ? "Rotational (pivot)" : "Planar (scan)" }
}

/// Working / output bit depth. The pipeline is 16-bit float internally regardless;
/// this governs the *exported* container so RAW sources can keep their depth.
public enum BitDepth: String, Codable, Sendable, CaseIterable {
    case eight      // 8-bit (JPEG/HEIF) — smallest
    case ten        // 10-bit HEIF
    case sixteen    // 16-bit TIFF/PNG — preserves RAW depth

    public var bytesPerComponent: Int { self == .eight ? 1 : 2 }
}

/// A source frame fed to the engine — referenced by file URL to keep memory low
/// (gigapixel sets never all reside in RAM). EXIF/GPS read lazily at ingest.
public struct PanoSourceImage: Identifiable, Sendable, Hashable {
    public let id: UUID
    public let url: URL
    /// Optional exposure time (seconds) for HDR bracketing / merge.
    public var exposureTime: Double?
    public init(id: UUID = UUID(), url: URL, exposureTime: Double? = nil) {
        self.id = id; self.url = url; self.exposureTime = exposureTime
    }
}

/// Where the per-pixel composite work (warp/blend) runs. Registration, seams,
/// exposure gains, and warp-map GEOMETRY are OpenCV (CPU) on both backends.
///   - `.metal`: the GPU pipeline — fastest, but iOS reclaims GPU work the
///     moment the process leaves the foreground (unless the continued-
///     processing task was granted the background-GPU resource, iPad M3+).
///   - `.cpu`: the same compositor math on CPU buffers — slower, but legal in
///     a CPU-only `BGContinuedProcessingTask`, so a background stitch runs to
///     completion after the user leaves the app.
public enum ComputeBackend: String, Sendable, Codable, Equatable {
    case metal, cpu
}

/// Everything that tunes a stitch job.
public struct StitchOptions: Sendable, Codable, Equatable {
    public var projection: PanoProjection
    public var geometry: CaptureGeometry
    public var bitDepth: BitDepth
    public var hdrMerge: Bool       // fuse multi-exposure brackets
    public var deghost: Bool        // remove moving-object ghosts at seams
    public var exposureCompensation: Bool
    public var autoCrop: Bool       // auto inset-crop to valid pixels
    public var matchConfidence: Float // pairwise match threshold (0.3–1.0)
    /// Split a mixed image set into multiple panoramas (connected components of
    /// the match graph). Costs an extra match pass, so it's opt-in.
    public var detectMultiplePanoramas: Bool
    /// Runtime compute choice — NOT persisted (omitted from CodingKeys): a
    /// stored preset must never pin a stitch to a backend; the caller decides
    /// per run (e.g. the continued-processing runner picks `.cpu` when the
    /// task was granted no GPU).
    public var compute: ComputeBackend = .metal

    /// Whether `geometry` is a starting guess the engine may revise.
    ///
    /// Which registration model fits a set is a fact about how it was shot —
    /// the camera pivoted, or it slid across a flat thing — and the frames are
    /// better evidence of that than a menu most people have no way to answer.
    /// With this on, a weak solve under the assumed model is re-registered
    /// under the other one and the better of the two is kept (see `Stitcher`).
    ///
    /// Not persisted, for the same reason `compute` isn't: what a saved project
    /// records in `geometry` is the model that actually worked, so reopening it
    /// starts from a decided answer instead of re-deciding. Turned off by the
    /// guided capture flow, which was told the geometry by the capture mode,
    /// and by anyone who picks a model by hand and means it.
    public var autoGeometry: Bool = true

    /// Most pixels a finished panorama may hold; a larger one is rendered smaller, with its
    /// framing unchanged. `nil` (the default) renders everything the frames can support.
    ///
    /// **A runtime setting, not a user choice**, so like `autoGeometry` it is not persisted: a job
    /// saved to resume later must not carry yesterday's limit, nor lift today's. Whoever starts
    /// the stitch sets it.
    public var maxOutputPixels: Int?

    private enum CodingKeys: String, CodingKey {
        case projection, geometry, bitDepth, hdrMerge, deghost,
             exposureCompensation, autoCrop, matchConfidence, detectMultiplePanoramas
    }

    public init(projection: PanoProjection = .spherical,
                geometry: CaptureGeometry = .rotational,
                bitDepth: BitDepth = .sixteen,
                hdrMerge: Bool = false,
                deghost: Bool = false,   // off by default: its winner-take-all seam
                                         // weighting hardens overlaps. Enable only
                                         // when moving objects ghost.
                exposureCompensation: Bool = true,
                autoCrop: Bool = true,
                matchConfidence: Float = 0.5,   // permissive enough for handheld
                                                // video/photo overlaps to register

                detectMultiplePanoramas: Bool = false) {
        self.projection = projection
        self.geometry = geometry
        self.bitDepth = bitDepth
        self.hdrMerge = hdrMerge
        self.deghost = deghost
        self.exposureCompensation = exposureCompensation
        self.autoCrop = autoCrop
        self.matchConfidence = matchConfidence
        self.detectMultiplePanoramas = detectMultiplePanoramas
    }
}

/// Optional capture location/orientation written into the panorama (GPS EXIF +
/// GPano pose) so web/Photos/AVP viewers orient it correctly.
public struct PanoGeoTag: Sendable, Equatable {
    public var latitude: Double?
    public var longitude: Double?
    public var altitude: Double?
    public var headingDegrees: Double?
    public init(latitude: Double? = nil, longitude: Double? = nil,
                altitude: Double? = nil, headingDegrees: Double? = nil) {
        self.latitude = latitude; self.longitude = longitude
        self.altitude = altitude; self.headingDegrees = headingDegrees
    }
    public var isEmpty: Bool { latitude == nil && longitude == nil && altitude == nil && headingDegrees == nil }
}

/// Capture-time camera state for one source frame, as measured by the device
/// rather than inferred from pixels.
///
/// The guided capture path already has all of this from ARKit/AVFoundation
/// (`ARFrame.camera.transform`, `.intrinsics`, `AVCameraCalibrationData`), but the
/// engine used to receive only a unit look-direction — discarding roll, focal,
/// principal point and the lens distortion profile, then re-deriving worse
/// estimates from ORB matches. Registration consumes this as an *initialisation
/// and undistortion* input: features remain the only thing that PLACES a frame
/// (see `pano_cv_register`), but starting the solve from measured geometry keeps
/// the bundle adjustment well-conditioned and lets the warper remove real barrel
/// distortion that no rotation model can absorb.
///
/// All pixel-valued fields are expressed in `referenceSize` pixels; the engine
/// rescales them to whatever working resolution it uses.
public struct SourceCamera: Sendable, Equatable {
    /// Camera→world rotation, OpenCV convention (+X right, +Y down, +Z forward
    /// along the optical axis). ARKit's camera basis is +Y up / −Z forward, so
    /// callers must convert before constructing this:
    ///
    ///     R_opencv = R_arkit * simd_float3x3(diagonal: SIMD3(1, -1, -1))
    ///
    /// That is a right-multiply, which changes the **camera** basis and therefore
    /// negates *columns* 1 and 2. Left-multiplying (negating rows) changes the
    /// WORLD basis instead — a different transform that mirrors yaw and inverts
    /// the sign of roll. The two agree for pure pitch, because `diag(1,−1,−1)`
    /// commutes with rotations about X, so a pitch-only test cannot tell them
    /// apart; see `CaptureCameraGeometryTests.rowFlipIsDetectablyWrong`.
    public var rotation: simd_float3x3
    /// Focal length in pixels of `referenceSize` (fx; fy = fx · aspect).
    public var focalPx: Float
    /// Pixel aspect (fy / fx). 1 for square pixels.
    public var aspect: Float
    /// Principal point in `referenceSize` pixels.
    public var principalPoint: SIMD2<Float>
    /// Pixel dimensions the intrinsics above refer to.
    public var referenceSize: SIMD2<Float>
    /// Brown–Conrady radial distortion coefficients (k1, k2) for `referenceSize`
    /// normalised coordinates, when the device reports or the solve estimates
    /// them. `nil` = unknown (treated as zero, i.e. pinhole).
    public var radialDistortion: SIMD2<Float>?
    /// Unit gravity direction ("down") expressed in the same world frame as
    /// `rotation`. Lets the engine level the horizon from measurement instead of
    /// `waveCorrect`'s heuristic. `nil` when unavailable.
    public var gravity: SIMD3<Float>?

    public init(rotation: simd_float3x3,
                focalPx: Float,
                aspect: Float = 1,
                principalPoint: SIMD2<Float>,
                referenceSize: SIMD2<Float>,
                radialDistortion: SIMD2<Float>? = nil,
                gravity: SIMD3<Float>? = nil) {
        self.rotation = rotation
        self.focalPx = focalPx
        self.aspect = aspect
        self.principalPoint = principalPoint
        self.referenceSize = referenceSize
        self.radialDistortion = radialDistortion
        self.gravity = gravity
    }

    /// Optical axis in world space — the third column of `rotation`. This is the
    /// value the legacy `sourceDirections` array carried, so a set of
    /// `SourceCamera`s subsumes it for the angular match mask.
    ///
    /// `rotation` is camera→world, so its *columns* are the camera axes expressed
    /// in world coordinates and column 2 is the +Z optical axis. `simd_float3x3`
    /// subscripts as `m[column][row]`, so `rotation[0][2], rotation[1][2],
    /// rotation[2][2]` would be the third *row* — world +Z in camera coordinates,
    /// a different vector whose pairwise angles are not the inter-camera angles
    /// the match mask needs.
    public var lookDirection: SIMD3<Float> {
        let v = rotation.columns.2
        let n = simd_length(v)
        return n > 0 ? v / n : SIMD3(0, 0, 1)
    }
}

/// Objective quality of a finished panorama, measured from the stitch itself (no
/// reference image required).
///
/// This exists because a bad stitch used to ship silently: `PanoResult` reported
/// only its dimensions, so a panorama that dropped a third of its frames, fell
/// back to a planar mosaic and sheared 30 px at every seam was handed to the user
/// as a finished product. The UI gates on `grade` / `warnings`; the regression
/// corpus (`Tools/panocheck`) gates on the raw numbers.
///
/// Conventions: residuals and steps are "lower is better", agreement is "higher
/// is better", and every field is finite (metrics that could not be computed fall
/// back to a neutral value rather than NaN).
public struct StitchQuality: Sendable, Codable, Equatable {

    /// Overall verdict, derived from the numbers by `PanoQuality.grade(_:)`.
    public enum Grade: String, Sendable, Codable, Equatable, CaseIterable {
        /// Indistinguishable from a perfect stitch at 100% zoom.
        case excellent
        /// Sound; artefacts only findable by pixel-peeping a seam.
        case good
        /// Visible artefacts a careful viewer would notice. Worth warning about.
        case fair
        /// Obviously broken — misaligned, torn, or missing large content.
        case poor

        /// Grades at or below `.fair` should prompt the user before saving.
        public var warrantsWarning: Bool { self == .fair || self == .poor }
    }

    /// A specific, user-explicable defect. Ordered most→least severe by `severity`.
    public enum Warning: Sendable, Codable, Equatable, Hashable {
        /// Some supplied frames could not be placed. (`dropped` of `supplied`)
        case framesDropped(dropped: Int, supplied: Int)
        /// The requested projection failed and a flat mosaic was composed instead.
        case projectionFellBack(requested: PanoProjection, actual: PanoProjection)
        /// Seam-line geometry disagrees by `pixels` canvas px (held-out p90).
        case misalignment(pixels: Double)
        /// Overlaps disagree photometrically — doubled edges / ghosting.
        ///
        /// **NOT CURRENTLY EMITTED.** `ghostEnergy` is measured and reported but no
        /// longer grades, because on real photographs its clean and defective
        /// distributions overlap (see `PanoQuality.ghostEnergyGrades`). The case, its
        /// severity split and its user-facing copy are all retained so re-enabling is
        /// one flag; nothing here needs re-deriving.
        case ghosting(energy: Double)
        /// The worst frame pair's overlap correlates poorly (`ncc`, 1 = perfect).
        /// Distinct from `.misalignment`, which is measured at correspondences: a
        /// low NCC on dense overlap samples is the honest signal, since it cannot
        /// be flattered by a mesh that was fitted to those same correspondences.
        /// Without this case a stitch could be graded `.poor` on agreement alone
        /// and present the user an empty warning list.
        ///
        /// **NOT CURRENTLY EMITTED**, for the same reason and on the same terms as
        /// `.ghosting`: the clean Kitchen capture measures 0.686 against this
        /// warning's own 0.70 severe threshold. See
        /// `PanoQuality.overlapAgreementGrades`.
        case lowAgreement(ncc: Double)
        /// Brightness or colour steps across seams.
        /// Brightness or colour steps across seams, as a contrast-relative ratio
        /// (see `StitchQuality.seamStepP95`) — NOT absolute luma. It was absolute
        /// until calibration against real frames showed the clean content floor
        /// (p95 24.9, median 7.9 luma) sat entirely above the 3-luma threshold:
        /// a step is only visible relative to local contrast, so the absolute
        /// form warned on every real photograph.
        case exposureStep(ratio: Double)
        /// The canvas has significant empty area (gaps in the capture).
        ///
        /// **NOT CURRENTLY EMITTED.** `coverage` is a fraction of one bounding box
        /// covered by a union of others, so on a curved canvas it reads below its own
        /// warning on captures with no gaps at all (0.894 / 0.753 on the two Kitchen
        /// paths) and does not respond to the defect it names — removing any single
        /// frame moves it by −0.055…+0.032. Retained on the same terms as `.ghosting`;
        /// see `PanoQuality.coverageGrades`.
        case coverageGap(fraction: Double)

        /// 0 = advisory, 2 = severe. Used to order `warnings`.
        ///
        /// The `.ghosting`, `.lowAgreement` and `.coverageGap` rows are retained and
        /// kept in step with `PanoQuality.grade`'s bands even though `grade` no longer
        /// emits those cases — re-enabling one of them must not also require
        /// rediscovering where its severe band sat.
        public var severity: Int {
            switch self {
            case .projectionFellBack: return 2
            case .misalignment(let px): return px >= 16 ? 2 : 1
            case .framesDropped(let d, let s): return Double(d) / Double(max(s, 1)) >= 0.25 ? 2 : 1
            // Retained, not currently emitted — see the case's own documentation.
            case .coverageGap(let f): return f >= 0.15 ? 2 : 1
            // 0.60, not 0.35: `ghostEnergy` was recalibrated against real capture
            // frames once it became clear the old absolute-gradient-difference
            // formulation put the clean content floor (0.126–0.251 on exactly
            // aligned real photos) *inside* the warning band. It is now
            // 1 − ZNCC of the gradient fields, which is invariant to the
            // subpixel-phase gradient attenuation that bilinear resampling
            // causes and alignment can never fix. Keep this in step with
            // `PanoQuality.grade` — if the two disagree, a stitch reports a
            // severity its grade does not justify.
            // Both retained, neither currently emitted — see the cases' documentation.
            case .ghosting(let e): return e >= 0.60 ? 2 : 1
            case .lowAgreement(let ncc): return ncc <= 0.70 ? 2 : 1
            // 3.5, matching `PanoQuality.grade`'s severe band. While this read
            // `>= 8` it was comparing an absolute-luma threshold against a ratio,
            // so every real banding defect reported as a severity-0 advisory.
            case .exposureStep(let ratio): return ratio >= 3.5 ? 1 : 0
            }
        }
    }

    // MARK: Geometric alignment

    /// Alignment residual in CANVAS pixels at correspondences **held out** of the
    /// mesh-warp fit. Measuring at the points the mesh was fitted to is
    /// optimistically biased by construction, so these are the honest numbers.
    public var residualP50: Double
    public var residualP90: Double
    public var residualMax: Double
    /// How many held-out correspondences the residuals are computed over. Low
    /// counts (< ~30) make the percentiles noisy — `grade` de-weights them.
    public var residualSampleCount: Int

    // MARK: Photometric agreement

    /// Normalised cross-correlation of the two sources in each registered pair's
    /// overlap, evaluated on the FINAL geometry. 1 = perfect agreement.
    /// `p10` is the worst-decile pair — one bad pair ruins a panorama, so the
    /// tail matters more than the average.
    ///
    /// **INFORMATIONAL — does not drive `grade`.** Measured every stitch, reported
    /// here, and still gated for REGRESSIONS by the corpus (a change in it is
    /// meaningful even when the absolute value is not). It does not vote on the
    /// user-facing verdict and emits no `.lowAgreement` warning, because the clean
    /// Kitchen capture measures 0.686 end to end against its own 0.70 severe
    /// threshold, and its separation from a 64 px misplacement is only 0.081 — dense
    /// NCC over a whole overlap saturates on coarse scene structure. See
    /// `PanoQuality.overlapAgreementGrades` for the numbers and for what re-enabling
    /// would take.
    public var overlapAgreementP10: Double
    public var overlapAgreementMedian: Double
    /// High-frequency disagreement remaining in overlaps after alignment — the
    /// signature of doubled edges. 0 = none, 1 = total.
    ///
    /// **INFORMATIONAL — does not drive `grade`.** Measured, reported and
    /// regression-gated, but it emits no `.ghosting` warning and casts no vote: it is
    /// `1 − ZNCC` of two gradient-MAGNITUDE fields, which decorrelate at sub-pixel
    /// residual, so on real photographs it tracks texture rather than defects. Clean
    /// real pairs span 0.16…0.86 while 8 px of injected doubling spans 0.58…0.90 —
    /// the distributions overlap and no threshold separates them. See
    /// `PanoQuality.ghostEnergyGrades`.
    public var ghostEnergy: Double
    /// Luma step across seam-mask boundaries (0…255 scale), 95th percentile.
    /// A seam is visible when the step exceeds the local gradient; ~3 is the
    /// threshold of visibility on smooth content like sky.
    public var seamStepP95: Double

    // MARK: Completeness

    public var framesUsed: Int
    public var framesSupplied: Int
    /// Fraction of the output canvas covered by at least one source frame.
    ///
    /// **INFORMATIONAL — does not drive `grade`.** Measured, reported and
    /// regression-gated, but it emits no `.coverageGap` warning: it is the fraction of
    /// a bounding box covered by a union of bounding boxes, which on a curved
    /// projection reads 0.894 (Photos import) and 0.753 (AR capture) on a capture with
    /// no gaps in it, and moves by −0.055…+0.032 when a whole frame is removed. See
    /// `PanoQuality.coverageGrades`; `framesDropped` is the signal that actually
    /// reports missing shots.
    public var coverage: Double
    public var projectionRequested: PanoProjection
    public var projectionActual: PanoProjection

    // MARK: Verdict

    public var grade: Grade
    /// Sorted most-severe first; empty for a clean stitch.
    public var warnings: [Warning]

    public init(residualP50: Double = 0, residualP90: Double = 0, residualMax: Double = 0,
                residualSampleCount: Int = 0,
                overlapAgreementP10: Double = 1, overlapAgreementMedian: Double = 1,
                ghostEnergy: Double = 0, seamStepP95: Double = 0,
                framesUsed: Int = 0, framesSupplied: Int = 0, coverage: Double = 1,
                projectionRequested: PanoProjection = .spherical,
                projectionActual: PanoProjection = .spherical,
                grade: Grade = .excellent, warnings: [Warning] = []) {
        self.residualP50 = residualP50; self.residualP90 = residualP90
        self.residualMax = residualMax; self.residualSampleCount = residualSampleCount
        self.overlapAgreementP10 = overlapAgreementP10
        self.overlapAgreementMedian = overlapAgreementMedian
        self.ghostEnergy = ghostEnergy; self.seamStepP95 = seamStepP95
        self.framesUsed = framesUsed; self.framesSupplied = framesSupplied
        self.coverage = coverage
        self.projectionRequested = projectionRequested
        self.projectionActual = projectionActual
        self.grade = grade; self.warnings = warnings
    }
}

/// A request to stitch one set of frames (which may resolve to multiple panoramas).
public struct StitchRequest: Sendable {
    public var images: [PanoSourceImage]
    public var options: StitchOptions
    /// Where to write outputs. One file per detected panorama.
    public var outputDirectory: URL
    /// Optional capture geo/orientation metadata to embed.
    public var geoTag: PanoGeoTag
    /// Optional per-image world look-direction (unit vector), parallel to `images`. When
    /// present (e.g. from the guided capture grid) registration only matches frame pairs
    /// that are angularly close — turning the O(n²) match into O(n·k) for large sets.
    public var sourceDirections: [SIMD3<Float>]?
    /// Optional per-image capture-time camera state (rotation, intrinsics, lens
    /// distortion, gravity), parallel to `images`; individual entries may be nil
    /// when a frame's metadata is unavailable. Strictly richer than
    /// `sourceDirections` — when present the engine derives the angular match
    /// mask from `lookDirection` and additionally uses the measured rotations to
    /// seed bundle adjustment, undistorts with the measured lens profile, and
    /// levels the horizon from `gravity`.
    public var sourceCameras: [SourceCamera?]?
    /// HDR: the RAW exposure-bracket layers, each parallel to `images` (which is the 0 EV
    /// layer used for registration). Every layer is stitched with the SAME geometry, then
    /// the layer canvases are exposure-fused into the final bit-depth-preserving output —
    /// no per-frame pre-fusing (which strips EXIF and breaks the focal prior).
    public var exposureLayers: [[URL]]?
    public init(images: [PanoSourceImage], options: StitchOptions = .init(),
                outputDirectory: URL, geoTag: PanoGeoTag = .init(),
                sourceDirections: [SIMD3<Float>]? = nil,
                sourceCameras: [SourceCamera?]? = nil,
                exposureLayers: [[URL]]? = nil) {
        self.images = images; self.options = options
        self.outputDirectory = outputDirectory; self.geoTag = geoTag
        // A camera array subsumes the direction array — derive the directions so
        // the existing angular-match-mask path works unchanged for either input.
        self.sourceCameras = sourceCameras
        if let sourceDirections {
            self.sourceDirections = sourceDirections
        } else if let sourceCameras, sourceCameras.contains(where: { $0 != nil }) {
            self.sourceDirections = sourceCameras.map { $0?.lookDirection ?? SIMD3<Float>(0, 0, 0) }
        } else {
            self.sourceDirections = nil
        }
        self.exposureLayers = exposureLayers
    }
}

/// One finished panorama.
public struct PanoResult: Sendable {
    public let outputURL: URL
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let bitDepth: BitDepth
    public let projection: PanoProjection
    /// Indices (into the request's images) that contributed to this panorama.
    public let sourceImageIndices: [Int]
    /// Measured quality of this stitch. `nil` only when scoring was skipped
    /// (single-frame pass-through, or an explicit opt-out); callers that gate on
    /// quality should treat `nil` as "unknown", not "good".
    public let quality: StitchQuality?
    /// Size this panorama would have had without `StitchOptions.maxOutputPixels`. The same as
    /// `pixelWidth` × `pixelHeight` when no limit applied.
    public let fullPixelWidth: Int
    public let fullPixelHeight: Int
    /// True when a limit made this smaller than the frames could support.
    public var isReduced: Bool { fullPixelWidth * fullPixelHeight > pixelWidth * pixelHeight }
    public init(outputURL: URL, pixelWidth: Int, pixelHeight: Int,
                bitDepth: BitDepth, projection: PanoProjection, sourceImageIndices: [Int],
                quality: StitchQuality? = nil, fullSize: (w: Int, h: Int)? = nil) {
        self.outputURL = outputURL; self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
        self.bitDepth = bitDepth; self.projection = projection; self.sourceImageIndices = sourceImageIndices
        self.quality = quality
        self.fullPixelWidth = fullSize?.w ?? pixelWidth; self.fullPixelHeight = fullSize?.h ?? pixelHeight
    }
}

/// Progress across the pipeline stages.
public struct StitchProgress: Sendable {
    public enum Stage: String, Sendable {
        case ingest, register, warp, exposure, seam, blend, compose, export
    }
    public var stage: Stage
    public var fraction: Double // 0…1 within the overall job
    public var detail: String?
    public init(stage: Stage, fraction: Double, detail: String? = nil) {
        self.stage = stage; self.fraction = fraction; self.detail = detail
    }
}

/// User-facing engine errors. Messages mirror the legacy app's informative copy.
public enum PanoError: Error, CustomStringConvertible, Sendable {
    case engineOffline          // stub build — OpenCV not linked yet
    case needMoreImages         // insufficient overlap
    case homographyFailed       // subject too close / not pure rotation
    case cameraParamsFailed     // mismatched focal/exposure between shots
    case invalidInput(String)
    case metal(String)
    case io(String)

    public var description: String {
        switch self {
        case .engineOffline:
            return "The stitching engine isn't wired up in this build yet."
        case .needMoreImages:
            return "Not enough overlap between frames. Aim for ~30% overlap between adjacent shots."
        case .homographyFailed:
            return "Couldn't align these frames. Keep the subject far away and rotate about one point."
        case .cameraParamsFailed:
            return "The shots have mismatched focal length or exposure. Lock exposure/focus and retry."
        case .invalidInput(let m): return m
        case .metal(let m): return "GPU error: \(m)"
        case .io(let m): return "File error: \(m)"
        }
    }
}
