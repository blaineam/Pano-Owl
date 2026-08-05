import Foundation
import CoreGraphics
import simd
import CVBridge
import PanoTypes
import PanoMetal

/// Thin, safe Swift veneer over the C bridge. Translates status codes to
/// `PanoError`, marshals pixel buffers, and keeps all the `unsafe` pointer
/// handling in one place.
enum CVBackend {

    static var description: String { String(cString: pano_cv_backend()) }
    static var isOnline: Bool { !description.hasPrefix("stub") }

    static func panoError(for status: pano_status_t) -> PanoError {
        switch status {
        case PANO_ERR_NEED_MORE_IMAGES:   return .needMoreImages
        case PANO_ERR_HOMOGRAPHY_FAIL:    return .homographyFailed
        case PANO_ERR_CAMERA_PARAMS_FAIL: return .cameraParamsFailed
        case PANO_ERR_NOT_IMPLEMENTED:    return .engineOffline
        case PANO_ERR_OUT_OF_MEMORY:      return .io("Out of memory during registration.")
        default:                          return .invalidInput("Registration failed (code \(status.rawValue)).")
        }
    }

    static func cameraModel(for geometry: CaptureGeometry) -> pano_camera_model_t {
        geometry == .rotational ? PANO_CAMERA_HOMOGRAPHY : PANO_CAMERA_AFFINE
    }

    /// Re-exported projection constants. The C enum's values live in `CVBridge`,
    /// which only `PanoStitch` links — callers (and tests) that hold a
    /// `pano_projection_t` from this API need a way to name one without importing it.
    static let planarProjection      = PANO_PROJECTION_PLANAR
    static let cylindricalProjection = PANO_PROJECTION_CYLINDRICAL
    static let sphericalProjection   = PANO_PROJECTION_SPHERICAL

    /// Estimated camera for one image (kept so we can build projection maps in a
    /// second call without re-running registration).
    ///
    /// `focal`/`ppx`/`ppy`/`R` describe an IDEAL PINHOLE camera — the solve runs on
    /// undistorted geometry because `BundleAdjusterRay` is a pure-rotation pinhole
    /// model that cannot absorb real barrel distortion. `k1`/`k2` carry the lens
    /// that was removed, and the bridge folds it back into every warp map and
    /// warped point, so all source coordinates stay in the ORIGINAL frame.
    ///
    /// RESCALING: when rescaling a camera to full resolution, multiply
    /// focal/ppx/ppy by the scale and COPY k1/k2 unchanged — they are in
    /// normalised coordinates and are resolution-independent. Dropping them
    /// silently reintroduces the distortion at full res.
    struct CVCamera {
        var focal: Double
        var aspect: Double
        var ppx: Double
        var ppy: Double
        var R: [Double]     // 9, row-major (absolute, wave-corrected)
        var valid: Bool
        /// Brown–Conrady radial distortion (normalised coords). 0 = pinhole.
        var k1: Double = 0
        var k2: Double = 0
    }

    /// Feature detector for registration's second (geometry) stage. The O(n²)
    /// topology pass always stays on cheap ORB; this selects what re-detects and
    /// re-matches the pairs that survived it.
    enum Detector: Int32 {
        case auto = 0, orb = 1, sift = 2, akaze = 3
    }

    /// Horizon-levelling strategy. `.auto` uses a measured gravity vector when one
    /// is supplied, otherwise picks none/horizontal/vertical by canvas plausibility
    /// and skips correction entirely on a degenerate (single vertical column) capture.
    enum WaveMode: Int32 {
        case auto = 0, none = 1, horizontal = 2, vertical = 3, gravity = 4
    }

    /// One inlier correspondence between two frames (registration-scale source px).
    struct MatchPoint {
        let i: Int, j: Int
        let si: SIMD2<Float>, sj: SIMD2<Float>
    }

    struct Registration {
        var homographies: [simd_float3x3]   // image → reference (planar path)
        var valid: [Bool]
        var cameras: [CVCamera]             // for the projection (spherical) path
        /// Which camera model produced `cameras`. LOAD-BEARING: under
        /// `PANO_CAMERA_AFFINE` (the `.planar` / "Planar (scan)" capture mode)
        /// OpenCV's `AffineBasedEstimator` does NOT fill `CameraParams` with a
        /// pinhole rotation. It leaves focal = 1, aspect = 1, ppx = ppy = 0 (so
        /// K is the identity) and stows a 2-D affine matrix in the `R` slot —
        /// and that matrix runs the OPPOSITE way from the rotational one: it is
        /// REFERENCE→IMAGE, the inverse of the image→reference transform.
        ///
        /// Everything that treats `R` as an orthonormal rotation is therefore
        /// wrong under this model: transpose is not inverse (an affine's
        /// translation column lands in the bottom row and turns the map
        /// projective), the third column is not an optical axis, `focal` is not
        /// a focal length and the median of them is not a canvas scale. Callers
        /// must branch on this flag rather than sniffing the numbers.
        var isAffine: Bool = false
        var warpedImageScale: Double        // median focal → pano scale
        var panoCount: Int
        /// Inlier feature correspondences (for local mesh warping); may be empty.
        /// Coordinates are ORIGINAL (still-distorted) registration-image pixels.
        var matches: [MatchPoint] = []
        /// Which detector actually drove the geometry solve.
        var detectorUsed: Detector = .orb
        /// Which levelling strategy was applied.
        var waveModeUsed: WaveMode = .none
        /// Shared radial k1 adopted for the set (0 = stayed pinhole).
        var estimatedK1: Double = 0
        /// Mean pairwise symmetric reprojection error (registration px) under the
        /// final lens model, and the same measured at k1 = 0. The pair of numbers is
        /// the A/B that justified (or rejected) the distortion model.
        var residualPx: Double = 0
        var residualPxPinhole: Double = 0
        /// True when camera estimation produced usable focal/rotation for warping.
        ///
        /// An AFFINE registration never qualifies, however well it solved: its
        /// `focal = 1` is a placeholder, not a measurement, so the spherical /
        /// cylindrical warper, the focal-derived canvas scale and the exposure
        /// compensator (which warps through that same projection) would all be
        /// operating on a fiction. Use `hasAbsoluteTransforms` for the planar
        /// mosaic, which is the one consumer the affine solve genuinely serves.
        var hasCameraGeometry: Bool {
            !isAffine && warpedImageScale > 0 && cameras.contains { $0.valid && $0.focal > 0 }
        }
        /// True when the solve produced usable ABSOLUTE (drift-free) image→reference
        /// transforms, under either camera model — the input `absoluteHomographies`
        /// needs to replace the chained pairwise homographies for the planar mosaic.
        var hasAbsoluteTransforms: Bool {
            hasCameraGeometry || (isAffine && cameras.contains { $0.valid && $0.R.count == 9 })
        }
    }

    /// Group images into separate panoramas (component label per image).
    static func group(cgImages: [CGImage], model: pano_camera_model_t, matchConf: Float) throws -> (labels: [Int], count: Int) {
        precondition(!cgImages.isEmpty)
        var buffers: [(ptr: UnsafeMutableRawPointer, stride: Int, w: Int, h: Int)] = []
        defer { buffers.forEach { free($0.ptr) } }
        for cg in cgImages { buffers.append(try Self.topLeftRGBA(from: cg)) }
        var cImages = buffers.map { b in
            pano_image_t(data: b.ptr.assumingMemoryBound(to: UInt8.self),
                         width: Int32(b.w), height: Int32(b.h),
                         components: 4, bytes_per_component: 1, row_stride: b.stride)
        }
        var labels = [Int32](repeating: 0, count: cgImages.count)
        var count: Int32 = 0
        let status = pano_cv_group(&cImages, Int32(cImages.count), model, matchConf, &labels, &count)
        guard status == PANO_OK else { throw panoError(for: status) }
        return (labels.map(Int.init), Int(count))
    }

    /// Register a set of frames.
    ///
    /// - Parameters:
    ///   - directions: legacy per-frame look direction. Subsumed by `sourceCameras`
    ///     (they only drive the angular match mask + rescue corroboration).
    ///   - focalPriorPx: a single set-wide EXIF-derived focal. Applied only to
    ///     frames that have no measured focal of their own — a set where the user
    ///     switched lenses mid-pan must not be flattened onto one median.
    ///   - sourceCameras: capture-time camera state per frame (ARKit/AVFoundation).
    ///     Measured rotations SEED the estimator/bundle adjuster, a measured focal
    ///     beats `focalPriorPx`, a measured lens profile undistorts the frame before
    ///     detection, and measured gravity levels the horizon. None of it ever
    ///     PLACES a frame — features remain the only positional evidence.
    ///   - estimateDistortion: when no frame supplies a measured lens, search for a
    ///     single shared k1 for the set and adopt it only if it measurably reduces
    ///     pairwise residual. Off by default: the resulting k1 has to be carried
    ///     through every camera rescale downstream to be correct (see `CVCamera`).
    static func register(cgImages: [CGImage],
                         model: pano_camera_model_t,
                         matchConf: Float,
                         directions: [SIMD3<Float>]? = nil,
                         focalPriorPx: Double = 0,
                         sourceCameras: [SourceCamera?]? = nil,
                         detector: Detector = .auto,
                         waveMode: WaveMode = .auto,
                         estimateDistortion: Bool = false) throws -> Registration {
        precondition(!cgImages.isEmpty)
        var buffers: [(ptr: UnsafeMutableRawPointer, stride: Int, w: Int, h: Int)] = []
        defer { buffers.forEach { free($0.ptr) } }
        for cg in cgImages { buffers.append(try Self.topLeftRGBA(from: cg)) }

        var cImages = buffers.map { b in
            pano_image_t(data: b.ptr.assumingMemoryBound(to: UInt8.self),
                         width: Int32(b.w), height: Int32(b.h),
                         components: 4, bytes_per_component: 1, row_stride: b.stride)
        }

        // Sparse match mask from capture directions: only match pairs within ~70° (all
        // overlapping frames + margin). Skipped (all-pairs) when no directions or few frames.
        let n = cgImages.count
        var mask: [UInt8]?
        if let dirs = directions, dirs.count == n, n >= 8 {
            let cosThresh = Float(cos(70 * Double.pi / 180))
            var m = [UInt8](repeating: 0, count: n * n)
            for i in 0..<n {
                let di = simd_normalize(dirs[i])
                for j in 0..<n {
                    m[i * n + j] = (i == j || simd_dot(di, simd_normalize(dirs[j])) >= cosThresh) ? 1 : 0
                }
            }
            mask = m
        }

        // Raw directions go to the bridge as CORROBORATION only: they reinforce or
        // veto sparse feature edges during rescue, never place a frame alone.
        var dirFloats: [Float]?
        if let dirs = directions, dirs.count == n {
            var f = [Float](repeating: 0, count: n * 3)
            for i in 0..<n { f[i * 3] = dirs[i].x; f[i * 3 + 1] = dirs[i].y; f[i * 3 + 2] = dirs[i].z }
            dirFloats = f
        }
        // Capture-time priors. `SourceCamera` expresses its pixel-valued fields in
        // `referenceSize` px, but registration runs on a downscaled working image —
        // so focal and principal point are rescaled here. k1/k2 are in normalised
        // coordinates and are deliberately NOT rescaled.
        var cPriors: [pano_camera_prior_t]?
        if let srcCams = sourceCameras, srcCams.count == n, srcCams.contains(where: { $0 != nil }) {
            var ps = [pano_camera_prior_t](repeating: pano_camera_prior_t(), count: n)
            for i in 0..<n {
                ps[i].focal = 0; ps[i].aspect = 0; ps[i].ppx = -1; ps[i].ppy = -1
                guard let sc = srcCams[i] else { continue }
                let refW = Double(sc.referenceSize.x)
                let s = refW > 0 ? Double(cgImages[i].width) / refW : 1
                ps[i].has_rotation = 1
                // simd_float3x3 is COLUMN-major: rotation[c][r]. The C struct is row-major.
                var rm = [Double](repeating: 0, count: 9)
                for r in 0..<3 { for c in 0..<3 { rm[r * 3 + c] = Double(sc.rotation[c][r]) } }
                setRowMajor(&ps[i].R, rm)
                if sc.focalPx > 0 { ps[i].focal = Double(sc.focalPx) * s }
                ps[i].aspect = sc.aspect > 0 ? Double(sc.aspect) : 1
                ps[i].ppx = Double(sc.principalPoint.x) * s
                ps[i].ppy = Double(sc.principalPoint.y) * s
                if let d = sc.radialDistortion, d.x != 0 || d.y != 0 {
                    ps[i].has_distortion = 1; ps[i].k1 = Double(d.x); ps[i].k2 = Double(d.y)
                }
                if let g = sc.gravity, simd_length(g) > 0 {
                    let gn = simd_normalize(g)
                    ps[i].has_gravity = 1
                    ps[i].gravity = (Double(gn.x), Double(gn.y), Double(gn.z))
                }
            }
            cPriors = ps
        }

        var cOpts = pano_register_opts_t()
        cOpts.detector = detector.rawValue
        cOpts.wave_mode = waveMode.rawValue
        cOpts.estimate_distortion = estimateDistortion ? 1 : 0

        var result = pano_registration_t()
        func callRegister(_ maskPtr: UnsafePointer<UInt8>?,
                          _ dirPtr: UnsafePointer<Float>?,
                          _ priorPtr: UnsafePointer<pano_camera_prior_t>?) -> pano_status_t {
            pano_cv_register_ex(&cImages, Int32(n), model, matchConf, maskPtr, focalPriorPx,
                                dirPtr, priorPtr, &cOpts, &result)
        }
        func withPriors(_ maskPtr: UnsafePointer<UInt8>?, _ dirPtr: UnsafePointer<Float>?) -> pano_status_t {
            guard let cPriors else { return callRegister(maskPtr, dirPtr, nil) }
            return cPriors.withUnsafeBufferPointer { callRegister(maskPtr, dirPtr, $0.baseAddress) }
        }
        func withDirs(_ maskPtr: UnsafePointer<UInt8>?) -> pano_status_t {
            guard let dirFloats else { return withPriors(maskPtr, nil) }
            return dirFloats.withUnsafeBufferPointer { withPriors(maskPtr, $0.baseAddress) }
        }
        let status: pano_status_t = mask.map { mk in
            mk.withUnsafeBufferPointer { withDirs($0.baseAddress) }
        } ?? withDirs(nil)
        guard status == PANO_OK, let camPtr = result.cameras else { throw panoError(for: status) }
        defer { pano_cv_free(camPtr) }

        let count = Int(result.image_count)
        var homographies: [simd_float3x3] = []
        var valid: [Bool] = []
        var cameras: [CVCamera] = []
        for i in 0..<count {
            let cam = camPtr[i]
            homographies.append(matrix(fromRowMajor: cam.H))
            valid.append(cam.valid == 1)
            cameras.append(CVCamera(focal: cam.focal, aspect: cam.aspect, ppx: cam.ppx, ppy: cam.ppy,
                                    R: rowMajorArray(cam.R), valid: cam.valid == 1,
                                    k1: cam.k1, k2: cam.k2))
        }
        var matches: [MatchPoint] = []
        if let mp = result.matches, result.match_count > 0 {
            defer { pano_cv_free(mp) }
            matches.reserveCapacity(Int(result.match_count))
            for k in 0..<Int(result.match_count) {
                let m = mp[k]
                matches.append(MatchPoint(i: Int(m.i), j: Int(m.j),
                                          si: SIMD2(m.xi, m.yi), sj: SIMD2(m.xj, m.yj)))
            }
        }
        return Registration(homographies: homographies, valid: valid, cameras: cameras,
                            isAffine: model == PANO_CAMERA_AFFINE,
                            warpedImageScale: result.warped_image_scale, panoCount: Int(result.pano_count),
                            matches: matches,
                            detectorUsed: Detector(rawValue: result.detector_used) ?? .orb,
                            waveModeUsed: WaveMode(rawValue: result.wave_mode_used) ?? .none,
                            estimatedK1: result.estimated_k1,
                            residualPx: result.residual_px,
                            residualPxPinhole: result.residual_px_pinhole)
    }

    /// Build per-image projection warp maps for the spherical/cylindrical path.
    /// Returns `ProjectionBlender.Placement`-ready data plus each tile's pano
    /// corner so the canvas bounding box can be computed.
    struct WarpMap {
        var cornerX: Int, cornerY: Int, mapW: Int, mapH: Int
        var xmap: [Float], ymap: [Float], valid: Bool
    }

    /// Cheap per-source warped bounding boxes (corner + size), no map allocation — used to
    /// size the canvas without risking a gigapixel allocation from a diverged camera.
    static func warpRois(cameras: [CVCamera], sizes: [(w: Int, h: Int)],
                         projection: pano_projection_t, scale: Double)
        -> [(x: Int, y: Int, w: Int, h: Int, valid: Bool)] {
        precondition(cameras.count == sizes.count)
        let n = cameras.count
        var cCams = [pano_camera_t](repeating: pano_camera_t(), count: n)
        for i in 0..<n {
            cCams[i].focal = cameras[i].focal; cCams[i].aspect = cameras[i].aspect
            cCams[i].ppx = cameras[i].ppx; cCams[i].ppy = cameras[i].ppy
            cCams[i].valid = cameras[i].valid ? 1 : 0
            setRowMajor(&cCams[i].R, cameras[i].R)
            cCams[i].k1 = cameras[i].k1; cCams[i].k2 = cameras[i].k2
        }
        let ws = sizes.map { Int32($0.w) }, hs = sizes.map { Int32($0.h) }
        var ox = [Int32](repeating: 0, count: n), oy = [Int32](repeating: 0, count: n)
        var ow = [Int32](repeating: 0, count: n), oh = [Int32](repeating: 0, count: n)
        var ov = [UInt8](repeating: 0, count: n)
        let status = pano_cv_warp_roi(&cCams, ws, hs, Int32(n), projection, scale, &ox, &oy, &ow, &oh, &ov)
        guard status == PANO_OK else { return Array(repeating: (0, 0, 0, 0, false), count: n) }
        return (0..<n).map { (Int(ox[$0]), Int(oy[$0]), Int(ow[$0]), Int(oh[$0]), ov[$0] == 1) }
    }

    /// A per-frame dense displacement field over that frame's SOURCE pixels, stored
    /// at `divisor` source px per cell. `weight == 0` means "no overlap ever measured
    /// this cell" — distinct from "measured and found to need no correction", which
    /// matters because the two call for opposite behaviour (stay rigid vs trust it).
    struct FlowField {
        var fieldW: Int, fieldH: Int, divisor: Int
        var dx: [Float], dy: [Float], weight: [Float]
        var valid: Bool
    }

    /// Measure residual misalignment densely, by optical flow between overlapping
    /// frames warped through the current cameras. See `pano_cv_dense_align`.
    static func denseAlign(cgImages: [CGImage], cameras: [CVCamera],
                           projection: pano_projection_t, scale: Double,
                           divisor: Int = 16) -> [FlowField] {
        let n = cgImages.count
        var result = [FlowField](repeating: FlowField(fieldW: 0, fieldH: 0, divisor: divisor,
                                                      dx: [], dy: [], weight: [], valid: false),
                                 count: n)
        guard n == cameras.count, n > 1, scale > 0 else { return result }
        var buffers: [(ptr: UnsafeMutableRawPointer, stride: Int, w: Int, h: Int)] = []
        defer { buffers.forEach { free($0.ptr) } }
        for cg in cgImages {
            guard let b = try? Self.topLeftRGBA(from: cg) else { return result }
            buffers.append(b)
        }
        var cImages = buffers.map { b in
            pano_image_t(data: b.ptr.assumingMemoryBound(to: UInt8.self),
                         width: Int32(b.w), height: Int32(b.h),
                         components: 4, bytes_per_component: 1, row_stride: b.stride)
        }
        var cCams = cCameras(cameras)
        var fieldsPtr: UnsafeMutablePointer<pano_flow_field_t>? = nil
        guard pano_cv_dense_align(&cImages, Int32(n), &cCams, projection, scale,
                                  Int32(divisor), &fieldsPtr) == PANO_OK,
              let f = fieldsPtr else { return result }
        defer { pano_cv_free_flow_fields(f, Int32(n)) }
        for i in 0..<n {
            let e = f[i]
            guard e.valid == 1, e.field_w > 0, e.field_h > 0,
                  let dx = e.dx, let dy = e.dy, let w = e.weight else { continue }
            let c = Int(e.field_w) * Int(e.field_h)
            result[i] = FlowField(fieldW: Int(e.field_w), fieldH: Int(e.field_h),
                                  divisor: Int(e.divisor),
                                  dx: Array(UnsafeBufferPointer(start: dx, count: c)),
                                  dy: Array(UnsafeBufferPointer(start: dy, count: c)),
                                  weight: Array(UnsafeBufferPointer(start: w, count: c)),
                                  valid: true)
        }
        return result
    }

    static func buildWarpMaps(cameras: [CVCamera], sizes: [(w: Int, h: Int)],
                              projection: pano_projection_t, scale: Double) throws -> [WarpMap] {
        precondition(cameras.count == sizes.count)
        let n = cameras.count

        var cCams = [pano_camera_t](repeating: pano_camera_t(), count: n)
        for i in 0..<n {
            cCams[i].focal = cameras[i].focal
            cCams[i].aspect = cameras[i].aspect
            cCams[i].ppx = cameras[i].ppx
            cCams[i].ppy = cameras[i].ppy
            cCams[i].valid = cameras[i].valid ? 1 : 0
            setRowMajor(&cCams[i].R, cameras[i].R)
            cCams[i].k1 = cameras[i].k1; cCams[i].k2 = cameras[i].k2
        }
        let ws = sizes.map { Int32($0.w) }
        let hs = sizes.map { Int32($0.h) }

        var mapsPtr: UnsafeMutablePointer<pano_warp_map_t>? = nil
        let status = pano_cv_build_warp_maps(&cCams, ws, hs, Int32(n), projection, scale, &mapsPtr)
        guard status == PANO_OK, let maps = mapsPtr else { throw panoError(for: status) }
        defer { pano_cv_free_warp_maps(maps, Int32(n)) }

        return (0..<n).map { i -> WarpMap in
            let m = maps[i]
            guard m.valid == 1, let xp = m.xmap, let yp = m.ymap, m.map_w > 0, m.map_h > 0 else {
                return WarpMap(cornerX: 0, cornerY: 0, mapW: 0, mapH: 0, xmap: [], ymap: [], valid: false)
            }
            let count = Int(m.map_w) * Int(m.map_h)
            return WarpMap(cornerX: Int(m.corner_x), cornerY: Int(m.corner_y),
                           mapW: Int(m.map_w), mapH: Int(m.map_h),
                           xmap: Array(UnsafeBufferPointer(start: xp, count: count)),
                           ymap: Array(UnsafeBufferPointer(start: yp, count: count)),
                           valid: true)
        }
    }

    // MARK: - Exposure compensation

    /// The set's shared radial (vignette) falloff, about each frame's own principal
    /// point: `V(r) = exp(a1·r² + a2·r⁴)`, with r = 0 at the principal point and 1 at
    /// the ideal-pinhole image corner. `V ≤ 1` is the LENS falloff — the gain maps
    /// already carry its inverse, so nothing extra is applied downstream.
    struct Vignette {
        var a1: Double = 0
        var a2: Double = 0
        var valid: Bool = false
        /// Devignetting multiplier at normalised radius `r` (1 when not estimated).
        func gain(at r: Double) -> Double { valid ? exp(-(a1 * r * r + a2 * r * r * r * r)) : 1 }
        /// Falloff at the frame corner — 1 means no vignette, 0.5 is one stop down.
        var cornerFalloff: Double { valid ? exp(a1 + a2) : 1 }
    }

    /// Solver knobs shared by both exposure entry points. The defaults are the
    /// shipping behaviour; the switches exist so tests can A/B them.
    struct ExposureOptions {
        /// Outer gain-solve iterations. One under-corrects a long pan (the Brown–Lowe
        /// regulariser anchors every gain to 1); each further iteration re-solves on
        /// cached block means, so it costs a solve rather than another pixel pass.
        /// `nil` = the bridge default (4).
        var iterations: Int? = nil
        /// Estimate and factor out the shared radial term (spatial path only).
        var vignette: Bool = true
        /// LEGACY: solve on gamma-encoded sRGB values. Wrong for the linear-light
        /// compositor — a gain fitted in gamma space overshoots when applied as a
        /// radiance multiply. Only tests should ever set this.
        var gammaSpace: Bool = false

        var c: pano_exposure_opts_t {
            pano_exposure_opts_t(iterations: Int32(iterations ?? 0),
                                 no_vignette: vignette ? 0 : 1,
                                 gamma_space: gammaSpace ? 1 : 0,
                                 reserved: 0)
        }
    }

    /// Per-image per-channel exposure/white-balance gains that match the frames in
    /// their overlaps — multiply each source's RGB by its gain to remove auto-WB seam
    /// lines. Returns (1,1,1) per image on any failure.
    ///
    /// The gain is a RADIANCE ratio and is solved in LINEAR light, because that is
    /// how `scale_rgb` / `CPUCompute.applyGain` apply it. This is the scalar fallback
    /// used when spatial gains are off; a scalar cannot carry a radial field, so no
    /// vignette term is estimated here.
    static func exposureGains(cgImages: [CGImage], cameras: [CVCamera],
                              projection: pano_projection_t, scale: Double,
                              options: ExposureOptions = ExposureOptions()) -> [SIMD3<Float>] {
        let n = cgImages.count
        var result = [SIMD3<Float>](repeating: SIMD3(1, 1, 1), count: n)
        guard n == cameras.count, n > 1, scale > 0 else { return result }
        var buffers: [(ptr: UnsafeMutableRawPointer, stride: Int, w: Int, h: Int)] = []
        defer { buffers.forEach { free($0.ptr) } }
        for cg in cgImages {
            guard let b = try? Self.topLeftRGBA(from: cg) else { return result }
            buffers.append(b)
        }
        var cImages = buffers.map { b in
            pano_image_t(data: b.ptr.assumingMemoryBound(to: UInt8.self),
                         width: Int32(b.w), height: Int32(b.h),
                         components: 4, bytes_per_component: 1, row_stride: b.stride)
        }
        var cCams = cCameras(cameras)
        var gains = [pano_gain_t](repeating: pano_gain_t(r: 1, g: 1, b: 1, valid: 0), count: n)
        var cOpts = options.c
        guard pano_cv_exposure_gains_ex(&cImages, Int32(n), &cCams, projection, scale,
                                        &cOpts, &gains, nil) == PANO_OK else { return result }
        for i in 0..<n where gains[i].valid != 0 { result[i] = SIMD3(gains[i].r, gains[i].g, gains[i].b) }
        return result
    }

    /// Forward-project source points onto the canvas via the bridge's warpPoint —
    /// the exact convention the warp maps use. `points` pairs a frame index with a
    /// source position; returns canvas positions in the same order (nil on failure).
    static func warpPoints(cameras: [CVCamera], projection: pano_projection_t, scale: Double,
                           points: [(frame: Int, p: SIMD2<Float>)]) -> [SIMD2<Float>]? {
        guard !points.isEmpty, !cameras.isEmpty else { return nil }
        var cCams = [pano_camera_t](repeating: pano_camera_t(), count: cameras.count)
        for i in 0..<cameras.count {
            cCams[i].focal = cameras[i].focal; cCams[i].aspect = cameras[i].aspect
            cCams[i].ppx = cameras[i].ppx; cCams[i].ppy = cameras[i].ppy
            cCams[i].valid = cameras[i].valid ? 1 : 0
            setRowMajor(&cCams[i].R, cameras[i].R)
            cCams[i].k1 = cameras[i].k1; cCams[i].k2 = cameras[i].k2
        }
        var idx = points.map { Int32($0.frame) }
        var pts = [Float](repeating: 0, count: points.count * 2)
        for (k, pt) in points.enumerated() { pts[k * 2] = pt.p.x; pts[k * 2 + 1] = pt.p.y }
        guard pano_cv_warp_points(&cCams, Int32(cameras.count), projection, scale,
                                  &idx, &pts, Int32(points.count)) == PANO_OK else { return nil }
        return (0..<points.count).map { SIMD2(pts[$0 * 2], pts[$0 * 2 + 1]) }
    }

    /// NCC-refine correspondences between two frames: patch around `aPts[k]` in `cgA`
    /// searched within ±`search` px of `bGuess[k]` in `cgB`. Returns the refined B
    /// coordinate and NCC score per point (score < 0 = out of bounds / failed).
    static func refinePoints(cgA: CGImage, cgB: CGImage,
                             aPts: [SIMD2<Float>], bGuess: [SIMD2<Float>],
                             half: Int32 = 12, search: Int32 = 24) -> [(p: SIMD2<Float>, score: Float)] {
        let n = aPts.count
        var out: [(p: SIMD2<Float>, score: Float)] = bGuess.map { ($0, Float(-1)) }
        guard n > 0, bGuess.count == n else { return out }
        guard let bufA = try? Self.topLeftRGBA(from: cgA), let bufB = try? Self.topLeftRGBA(from: cgB) else { return out }
        defer { free(bufA.ptr); free(bufB.ptr) }
        var imgA = pano_image_t(data: bufA.ptr.assumingMemoryBound(to: UInt8.self),
                                width: Int32(bufA.w), height: Int32(bufA.h),
                                components: 4, bytes_per_component: 1, row_stride: bufA.stride)
        var imgB = pano_image_t(data: bufB.ptr.assumingMemoryBound(to: UInt8.self),
                                width: Int32(bufB.w), height: Int32(bufB.h),
                                components: 4, bytes_per_component: 1, row_stride: bufB.stride)
        var a = [Float](repeating: 0, count: n * 2), g = [Float](repeating: 0, count: n * 2)
        for k in 0..<n { a[k * 2] = aPts[k].x; a[k * 2 + 1] = aPts[k].y; g[k * 2] = bGuess[k].x; g[k * 2 + 1] = bGuess[k].y }
        var refined = [Float](repeating: 0, count: n * 2), scores = [Float](repeating: -1, count: n)
        guard pano_cv_refine_points(&imgA, &imgB, a, g, Int32(n), half, search, &refined, &scores) == PANO_OK else { return out }
        for k in 0..<n { out[k] = (SIMD2(refined[k * 2], refined[k * 2 + 1]), scores[k]) }
        return out
    }

    /// One frame's seam-ownership mask on the seam-scale canvas (pre-blurred).
    struct SeamMask {
        let bytes: [UInt8]
        let width: Int, height: Int
        let x: Int, y: Int
    }

    /// Whole-region ownership of moving objects, applied after the seam is cut.
    ///
    /// A seam finder routes a LINE around disagreement; a person walking through an
    /// overlap needs a REGION. The bridge finds connected components of inter-frame
    /// disagreement and forces each whole component to one source frame — but only
    /// where the evidence is unambiguous (see `pano_seam_opts_t`), because mangling
    /// static content is far worse than leaving a seam where the DP put it.
    ///
    /// `.default` means OFF for `findSeams` (raw camera warps, where misalignment is
    /// indistinguishable from motion) and ON for `findSeamsRemap` (mesh-corrected
    /// maps, where the residual disagreement IS parallax or motion).
    enum ObjectOwnership: Int32 {
        case `default` = 0, off = 1, on = 2
    }

    /// Diagnostics from the region pass.
    struct SeamStats {
        var componentsConsidered = 0
        var componentsOwned = 0
        var pairsDeclined = 0
    }

    /// Content-aware seams via the bridge (DpSeamFinder). `scale` is the SEAM-canvas
    /// warper scale — coordinates relate to any other canvas of the same cameras by
    /// a pure scale ratio. Returns nil per frame when no mask was produced.
    static func findSeams(cgImages: [CGImage], cameras: [CVCamera],
                          projection: pano_projection_t, scale: Double,
                          objectOwnership: ObjectOwnership = .default) -> [SeamMask?] {
        findSeamsDetailed(cgImages: cgImages, cameras: cameras, projection: projection,
                          scale: scale, objectOwnership: objectOwnership).masks
    }

    /// `findSeams` plus the region pass's diagnostics.
    static func findSeamsDetailed(cgImages: [CGImage], cameras: [CVCamera],
                                  projection: pano_projection_t, scale: Double,
                                  objectOwnership: ObjectOwnership = .default)
        -> (masks: [SeamMask?], stats: SeamStats) {
        let n = cgImages.count
        var result = [SeamMask?](repeating: nil, count: n)
        guard n == cameras.count, n > 1, scale > 0 else { return (result, SeamStats()) }
        var buffers: [(ptr: UnsafeMutableRawPointer, stride: Int, w: Int, h: Int)] = []
        defer { buffers.forEach { free($0.ptr) } }
        for cg in cgImages {
            guard let b = try? Self.topLeftRGBA(from: cg) else { return (result, SeamStats()) }
            buffers.append(b)
        }
        var cImages = buffers.map { b in
            pano_image_t(data: b.ptr.assumingMemoryBound(to: UInt8.self),
                         width: Int32(b.w), height: Int32(b.h),
                         components: 4, bytes_per_component: 1, row_stride: b.stride)
        }
        var cCams = cCameras(cameras)
        var masks = [pano_seam_mask_t](repeating: pano_seam_mask_t(), count: n)
        var cOpts = pano_seam_opts_t(no_object_ownership: objectOwnership.rawValue,
                                     reserved: (0, 0, 0))
        var cStats = pano_seam_stats_t()
        guard pano_cv_find_seams_ex(&cImages, Int32(n), &cCams, projection, scale,
                                    &cOpts, &masks, &cStats) == PANO_OK else { return (result, SeamStats()) }
        defer { pano_cv_free_seam_masks(&masks, Int32(n)) }
        for i in 0..<n {
            guard let p = masks[i].mask, masks[i].width > 0, masks[i].height > 0 else { continue }
            let count = Int(masks[i].width) * Int(masks[i].height)
            result[i] = SeamMask(bytes: [UInt8](UnsafeBufferPointer(start: p, count: count)),
                                 width: Int(masks[i].width), height: Int(masks[i].height),
                                 x: Int(masks[i].x), y: Int(masks[i].y))
        }
        return (result, SeamStats(componentsConsidered: Int(cStats.components_considered),
                                  componentsOwned: Int(cStats.components_owned),
                                  pairsDeclined: Int(cStats.pairs_declined)))
    }

    /// Seam estimation over caller-provided canvas→source maps (mesh-baked): the only
    /// content disagreement the finder sees is what the maps could NOT align — i.e.
    /// true parallax — so seams route around close objects. Maps and images must be
    /// index-aligned; frames with invalid maps are skipped.
    /// The moving-object region pass defaults ON here (see `ObjectOwnership`).
    static func findSeamsRemap(cgImages: [CGImage], maps: [WarpMap],
                               objectOwnership: ObjectOwnership = .default) -> [SeamMask?] {
        findSeamsRemapDetailed(cgImages: cgImages, maps: maps,
                               objectOwnership: objectOwnership).masks
    }

    /// `findSeamsRemap` plus the region pass's diagnostics.
    static func findSeamsRemapDetailed(cgImages: [CGImage], maps: [WarpMap],
                                       objectOwnership: ObjectOwnership = .default)
        -> (masks: [SeamMask?], stats: SeamStats) {
        let n = cgImages.count
        var result = [SeamMask?](repeating: nil, count: n)
        guard n == maps.count, n > 1 else { return (result, SeamStats()) }
        var buffers: [(ptr: UnsafeMutableRawPointer, stride: Int, w: Int, h: Int)] = []
        defer { buffers.forEach { free($0.ptr) } }
        for cg in cgImages {
            guard let b = try? Self.topLeftRGBA(from: cg) else { return (result, SeamStats()) }
            buffers.append(b)
        }
        var cImages = buffers.map { b in
            pano_image_t(data: b.ptr.assumingMemoryBound(to: UInt8.self),
                         width: Int32(b.w), height: Int32(b.h),
                         components: 4, bytes_per_component: 1, row_stride: b.stride)
        }
        // Stable C copies of the map arrays for pano_warp_map_t.
        var mapBufs: [(x: UnsafeMutablePointer<Float>, y: UnsafeMutablePointer<Float>)] = []
        defer { mapBufs.forEach { $0.x.deallocate(); $0.y.deallocate() } }
        var cMaps = [pano_warp_map_t](repeating: pano_warp_map_t(), count: n)
        for i in 0..<n {
            let m = maps[i]
            guard m.valid, m.mapW > 0, m.mapH > 0 else { continue }
            let count = m.mapW * m.mapH
            let xb = UnsafeMutablePointer<Float>.allocate(capacity: count)
            let yb = UnsafeMutablePointer<Float>.allocate(capacity: count)
            m.xmap.withUnsafeBufferPointer { xb.update(from: $0.baseAddress!, count: count) }
            m.ymap.withUnsafeBufferPointer { yb.update(from: $0.baseAddress!, count: count) }
            mapBufs.append((xb, yb))
            cMaps[i] = pano_warp_map_t(corner_x: Int32(m.cornerX), corner_y: Int32(m.cornerY),
                                       map_w: Int32(m.mapW), map_h: Int32(m.mapH),
                                       xmap: xb, ymap: yb, valid: 1)
        }
        var cMasks = [pano_seam_mask_t](repeating: pano_seam_mask_t(), count: n)
        var cOpts = pano_seam_opts_t(no_object_ownership: objectOwnership.rawValue,
                                     reserved: (0, 0, 0))
        var cStats = pano_seam_stats_t()
        guard pano_cv_find_seams_remap_ex(&cImages, Int32(n), &cMaps, &cOpts,
                                          &cMasks, &cStats) == PANO_OK else { return (result, SeamStats()) }
        defer { pano_cv_free_seam_masks(&cMasks, Int32(n)) }
        for i in 0..<n {
            guard let p = cMasks[i].mask, cMasks[i].width > 0, cMasks[i].height > 0 else { continue }
            let count = Int(cMasks[i].width) * Int(cMasks[i].height)
            result[i] = SeamMask(bytes: [UInt8](UnsafeBufferPointer(start: p, count: count)),
                                 width: Int(cMasks[i].width), height: Int(cMasks[i].height),
                                 x: Int(cMasks[i].x), y: Int(cMasks[i].y))
        }
        return (result, SeamStats(componentsConsidered: Int(cStats.components_considered),
                                  componentsOwned: Int(cStats.components_owned),
                                  pairsDeclined: Int(cStats.pairs_declined)))
    }

    /// A small `grid`×`grid` RGB gain map per image, in SOURCE space — matches local
    /// tone so a single-source (winner-take-all) blend leaves no seam. Returns one
    /// flat `[Float]` per image (grid*grid*3, RGB row-major), all-1 on failure. Apply
    /// by sampling the map (bilinear, normalized coords) over the source before warping.
    ///
    /// The map is the product of two linear-light terms: the shared radial
    /// devignetting gain `1/V(r)` and per-block gains solved on the devignetted
    /// overlaps. Factoring the radial term out first is what kills the periodic
    /// brightness scallop across a wide pan — every frame is darker at its own edges,
    /// so the pattern repeats once per frame and a low-order block field can only
    /// smear it.
    static func exposureGainMaps(cgImages: [CGImage], cameras: [CVCamera],
                                 projection: pano_projection_t, scale: Double,
                                 grid: Int,
                                 options: ExposureOptions = ExposureOptions()) -> [[Float]] {
        exposureGainMapsDetailed(cgImages: cgImages, cameras: cameras, projection: projection,
                                 scale: scale, grid: grid, options: options).maps
    }

    /// `exposureGainMaps` plus the radial term that was folded into the maps.
    static func exposureGainMapsDetailed(cgImages: [CGImage], cameras: [CVCamera],
                                         projection: pano_projection_t, scale: Double,
                                         grid: Int,
                                         options: ExposureOptions = ExposureOptions())
        -> (maps: [[Float]], vignette: Vignette) {
        let n = cgImages.count
        let ident = [Float](repeating: 1, count: grid * grid * 3)
        var result = [[Float]](repeating: ident, count: n)
        guard n == cameras.count, n > 1, scale > 0, grid >= 2 else { return (result, Vignette()) }
        var buffers: [(ptr: UnsafeMutableRawPointer, stride: Int, w: Int, h: Int)] = []
        defer { buffers.forEach { free($0.ptr) } }
        for cg in cgImages {
            guard let b = try? Self.topLeftRGBA(from: cg) else { return (result, Vignette()) }
            buffers.append(b)
        }
        var cImages = buffers.map { b in
            pano_image_t(data: b.ptr.assumingMemoryBound(to: UInt8.self),
                         width: Int32(b.w), height: Int32(b.h),
                         components: 4, bytes_per_component: 1, row_stride: b.stride)
        }
        var cCams = cCameras(cameras)
        var flat = [Float](repeating: 1, count: n * grid * grid * 3)
        var cOpts = options.c
        var cVig = pano_vignette_t()
        guard pano_cv_exposure_gain_maps_ex(&cImages, Int32(n), &cCams, projection, scale,
                                            Int32(grid), Int32(grid), &cOpts,
                                            &flat, &cVig) == PANO_OK else { return (result, Vignette()) }
        let per = grid * grid * 3
        for i in 0..<n { result[i] = Array(flat[i * per ..< (i + 1) * per]) }
        let vig = Vignette(a1: cVig.a1, a2: cVig.a2, valid: cVig.valid != 0)
        if ProcessInfo.processInfo.environment["POPPY_DEBUG"] == "1" {
            let lo = flat.min() ?? 1, hi = flat.max() ?? 1
            let nontrivial = result.filter { $0.contains { abs($0 - 1) > 1e-4 } }.count
            print("DEBUG gainMaps: \(nontrivial)/\(n) non-trivial, range [\(String(format: "%.3f", lo)), \(String(format: "%.3f", hi))], vignette valid=\(vig.valid) V(1)=\(String(format: "%.3f", vig.cornerFalloff))")
        }
        return (result, vig)
    }

    // MARK: - Marshalling helpers

    /// Marshal `CVCamera`s into the C struct. k1/k2 travel verbatim — they are in
    /// normalised coordinates and dropping them silently reintroduces the distortion.
    private static func cCameras(_ cameras: [CVCamera]) -> [pano_camera_t] {
        var cCams = [pano_camera_t](repeating: pano_camera_t(), count: cameras.count)
        for i in 0..<cameras.count {
            cCams[i].focal = cameras[i].focal; cCams[i].aspect = cameras[i].aspect
            cCams[i].ppx = cameras[i].ppx; cCams[i].ppy = cameras[i].ppy
            cCams[i].valid = cameras[i].valid ? 1 : 0
            setRowMajor(&cCams[i].R, cameras[i].R)
            cCams[i].k1 = cameras[i].k1; cCams[i].k2 = cameras[i].k2
        }
        return cCams
    }

    private typealias Mat9 = (Double, Double, Double, Double, Double, Double, Double, Double, Double)

    private static func matrix(fromRowMajor m: Mat9) -> simd_float3x3 {
        simd_float3x3(SIMD3(Float(m.0), Float(m.3), Float(m.6)),
                      SIMD3(Float(m.1), Float(m.4), Float(m.7)),
                      SIMD3(Float(m.2), Float(m.5), Float(m.8)))
    }

    private static func rowMajorArray(_ m: Mat9) -> [Double] {
        [m.0, m.1, m.2, m.3, m.4, m.5, m.6, m.7, m.8]
    }

    private static func setRowMajor(_ dst: inout Mat9, _ src: [Double]) {
        withUnsafeMutableBytes(of: &dst) { raw in
            let p = raw.baseAddress!.assumingMemoryBound(to: Double.self)
            for i in 0..<9 { p[i] = src[i] }
        }
    }

    static func topLeftRGBA(from cg: CGImage) throws -> (ptr: UnsafeMutableRawPointer, stride: Int, w: Int, h: Int) {
        let w = cg.width, h = cg.height
        let stride = w * 4
        guard let ptr = malloc(stride * h) else { throw PanoError.io("Out of memory marshalling a frame.") }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: ptr, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: stride, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            free(ptr); throw PanoError.io("Couldn't marshal a frame.")
        }
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (ptr, stride, w, h)
    }
}
