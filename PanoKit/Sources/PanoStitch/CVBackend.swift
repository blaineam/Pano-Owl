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

    /// Estimated camera for one image (kept so we can build projection maps in a
    /// second call without re-running registration).
    struct CVCamera {
        var focal: Double
        var aspect: Double
        var ppx: Double
        var ppy: Double
        var R: [Double]     // 9, row-major (absolute, wave-corrected)
        var valid: Bool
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
        var warpedImageScale: Double        // median focal → pano scale
        var panoCount: Int
        /// Inlier feature correspondences (for local mesh warping); may be empty.
        var matches: [MatchPoint] = []
        /// True when camera estimation produced usable focal/rotation for warping.
        var hasCameraGeometry: Bool { warpedImageScale > 0 && cameras.contains { $0.valid && $0.focal > 0 } }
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

    static func register(cgImages: [CGImage],
                         model: pano_camera_model_t,
                         matchConf: Float,
                         directions: [SIMD3<Float>]? = nil,
                         focalPriorPx: Double = 0) throws -> Registration {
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
        var result = pano_registration_t()
        func callRegister(_ maskPtr: UnsafePointer<UInt8>?) -> pano_status_t {
            if let dirFloats {
                return dirFloats.withUnsafeBufferPointer {
                    pano_cv_register(&cImages, Int32(n), model, matchConf, maskPtr, focalPriorPx, $0.baseAddress, &result)
                }
            }
            return pano_cv_register(&cImages, Int32(n), model, matchConf, maskPtr, focalPriorPx, nil, &result)
        }
        let status: pano_status_t = mask.map { mk in
            mk.withUnsafeBufferPointer { callRegister($0.baseAddress) }
        } ?? callRegister(nil)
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
                                    R: rowMajorArray(cam.R), valid: cam.valid == 1))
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
                            warpedImageScale: result.warped_image_scale, panoCount: Int(result.pano_count),
                            matches: matches)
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
        }
        let ws = sizes.map { Int32($0.w) }, hs = sizes.map { Int32($0.h) }
        var ox = [Int32](repeating: 0, count: n), oy = [Int32](repeating: 0, count: n)
        var ow = [Int32](repeating: 0, count: n), oh = [Int32](repeating: 0, count: n)
        var ov = [UInt8](repeating: 0, count: n)
        let status = pano_cv_warp_roi(&cCams, ws, hs, Int32(n), projection, scale, &ox, &oy, &ow, &oh, &ov)
        guard status == PANO_OK else { return Array(repeating: (0, 0, 0, 0, false), count: n) }
        return (0..<n).map { (Int(ox[$0]), Int(oy[$0]), Int(ow[$0]), Int(oh[$0]), ov[$0] == 1) }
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

    /// Per-image per-channel exposure/white-balance gains that match the frames in
    /// their overlaps (OpenCV ChannelsCompensator) — multiply each source's RGB by its
    /// gain to remove auto-WB seam lines. Returns (1,1,1) per image on any failure.
    static func exposureGains(cgImages: [CGImage], cameras: [CVCamera],
                              projection: pano_projection_t, scale: Double) -> [SIMD3<Float>] {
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
        var cCams = [pano_camera_t](repeating: pano_camera_t(), count: n)
        for i in 0..<n {
            cCams[i].focal = cameras[i].focal; cCams[i].aspect = cameras[i].aspect
            cCams[i].ppx = cameras[i].ppx; cCams[i].ppy = cameras[i].ppy
            cCams[i].valid = cameras[i].valid ? 1 : 0
            setRowMajor(&cCams[i].R, cameras[i].R)
        }
        var gains = [pano_gain_t](repeating: pano_gain_t(r: 1, g: 1, b: 1, valid: 0), count: n)
        guard pano_cv_exposure_gains(&cImages, Int32(n), &cCams, projection, scale, &gains) == PANO_OK else { return result }
        for i in 0..<n where gains[i].valid != 0 { result[i] = SIMD3(gains[i].r, gains[i].g, gains[i].b) }
        return result
    }

    /// A small `grid`×`grid` RGB gain map per image (OpenCV BlocksChannelsCompensator),
    /// in source space — matches local tone/vignette so a single-source blend leaves no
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

    /// Content-aware seams via the bridge (DpSeamFinder). `scale` is the SEAM-canvas
    /// warper scale — coordinates relate to any other canvas of the same cameras by
    /// a pure scale ratio. Returns nil per frame when no mask was produced.
    static func findSeams(cgImages: [CGImage], cameras: [CVCamera],
                          projection: pano_projection_t, scale: Double) -> [SeamMask?] {
        let n = cgImages.count
        var result = [SeamMask?](repeating: nil, count: n)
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
        var cCams = [pano_camera_t](repeating: pano_camera_t(), count: n)
        for i in 0..<n {
            cCams[i].focal = cameras[i].focal; cCams[i].aspect = cameras[i].aspect
            cCams[i].ppx = cameras[i].ppx; cCams[i].ppy = cameras[i].ppy
            cCams[i].valid = cameras[i].valid ? 1 : 0
            setRowMajor(&cCams[i].R, cameras[i].R)
        }
        var masks = [pano_seam_mask_t](repeating: pano_seam_mask_t(), count: n)
        guard pano_cv_find_seams(&cImages, Int32(n), &cCams, projection, scale, &masks) == PANO_OK else { return result }
        defer { pano_cv_free_seam_masks(&masks, Int32(n)) }
        for i in 0..<n {
            guard let p = masks[i].mask, masks[i].width > 0, masks[i].height > 0 else { continue }
            let count = Int(masks[i].width) * Int(masks[i].height)
            result[i] = SeamMask(bytes: [UInt8](UnsafeBufferPointer(start: p, count: count)),
                                 width: Int(masks[i].width), height: Int(masks[i].height),
                                 x: Int(masks[i].x), y: Int(masks[i].y))
        }
        return result
    }

    /// Seam estimation over caller-provided canvas→source maps (mesh-baked): the only
    /// content disagreement the finder sees is what the maps could NOT align — i.e.
    /// true parallax — so seams route around close objects. Maps and images must be
    /// index-aligned; frames with invalid maps are skipped.
    static func findSeamsRemap(cgImages: [CGImage], maps: [WarpMap]) -> [SeamMask?] {
        let n = cgImages.count
        var result = [SeamMask?](repeating: nil, count: n)
        guard n == maps.count, n > 1 else { return result }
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
        guard pano_cv_find_seams_remap(&cImages, Int32(n), &cMaps, &cMasks) == PANO_OK else { return result }
        defer { pano_cv_free_seam_masks(&cMasks, Int32(n)) }
        for i in 0..<n {
            guard let p = cMasks[i].mask, cMasks[i].width > 0, cMasks[i].height > 0 else { continue }
            let count = Int(cMasks[i].width) * Int(cMasks[i].height)
            result[i] = SeamMask(bytes: [UInt8](UnsafeBufferPointer(start: p, count: count)),
                                 width: Int(cMasks[i].width), height: Int(cMasks[i].height),
                                 x: Int(cMasks[i].x), y: Int(cMasks[i].y))
        }
        return result
    }

    /// seam. Returns one flat `[Float]` per image (grid*grid*3, RGB row-major), all-1 on
    /// failure. Apply by sampling the map (bilinear) over the source before warping.
    static func exposureGainMaps(cgImages: [CGImage], cameras: [CVCamera],
                                 projection: pano_projection_t, scale: Double,
                                 grid: Int) -> [[Float]] {
        let n = cgImages.count
        let ident = [Float](repeating: 1, count: grid * grid * 3)
        var result = [[Float]](repeating: ident, count: n)
        guard n == cameras.count, n > 1, scale > 0, grid >= 2 else { return result }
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
        var cCams = [pano_camera_t](repeating: pano_camera_t(), count: n)
        for i in 0..<n {
            cCams[i].focal = cameras[i].focal; cCams[i].aspect = cameras[i].aspect
            cCams[i].ppx = cameras[i].ppx; cCams[i].ppy = cameras[i].ppy
            cCams[i].valid = cameras[i].valid ? 1 : 0
            setRowMajor(&cCams[i].R, cameras[i].R)
        }
        var flat = [Float](repeating: 1, count: n * grid * grid * 3)
        guard pano_cv_exposure_gain_maps(&cImages, Int32(n), &cCams, projection, scale,
                                         Int32(grid), Int32(grid), &flat) == PANO_OK else { return result }
        let per = grid * grid * 3
        for i in 0..<n { result[i] = Array(flat[i * per ..< (i + 1) * per]) }
        if ProcessInfo.processInfo.environment["POPPY_DEBUG"] == "1" {
            let lo = flat.min() ?? 1, hi = flat.max() ?? 1
            let nontrivial = result.filter { $0.contains { abs($0 - 1) > 1e-4 } }.count
            print("DEBUG gainMaps: \(nontrivial)/\(n) non-trivial, range [\(String(format: "%.3f", lo)), \(String(format: "%.3f", hi))]")
        }
        return result
    }

    // MARK: - Marshalling helpers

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
