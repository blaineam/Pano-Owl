import Foundation
import simd
@preconcurrency import Metal
import PanoTypes
import PanoMetal
import CVBridge
#if canImport(os)
import os
#endif

/// Orchestrates the hybrid pipeline for one job:
///   register (reduced res) → warp at FULL res to per-source footprints →
///   composite tile-by-tile → stream-encode.
///
/// Registration is the OpenCV detail pipeline (robust to ~30% overlap). All
/// pixels are warped/blended in Metal at full source resolution; the
/// `OutOfCoreCompositor` keeps RAM bounded by tile size so panoramas can exceed
/// device memory (the old app downscaled to fit — this does not).
public struct Stitcher: Sendable {

    /// Registration resolution cap (longest side, px). Small + bounded — only
    /// used for feature matching, never for the output pixels. Kept modest because
    /// registration holds every frame at once (peak ∝ frames × this²).
    public var registrationMaxLongSide: Int = 1200
    /// Per-frame full-res cap (Metal 2D texture limit is 16384). High so telephoto
    /// detail survives; the panorama itself is unbounded via tiling.
    public var fullFrameCap: Int = 12000
    /// Absolute safety cap on the output canvas's longest side (px). Set very high so
    /// real multi-hundred-megapixel / gigapixel panoramas are allowed; it only trips
    /// on pathological geometry. The planar path additionally caps the canvas to a
    /// multiple of the total source area (see `planarFootprints`) to catch degenerate
    /// homographies without limiting legitimate large stitches.
    public var maxCanvasLongSide: Int = 32000
    /// Composite entirely in RAM (no scratch temp files, encode straight from memory)
    /// when (footprints + canvas) bytes fit this budget — so a large stitch writes
    /// only the final image and never trips the iOS disk-writes jetsam. Above it, the
    /// disk-streaming out-of-core path handles arbitrarily large (gigapixel) canvases.
    /// Sized to the device: ~⅓ of physical RAM (e.g. ~2.7 GB on an 8 GB iPhone), which
    /// comfortably covers a 100+ MP panorama in memory.
    public var inMemoryBudgetBytes: Int =
        max(800_000_000, Int(ProcessInfo.processInfo.physicalMemory / 3))
    /// Out-of-core compositor tile size + warp chunk size (peak RAM ∝ these²,
    /// independent of panorama resolution). Bigger tiles → far fewer per-tile
    /// allocate/dispatch/readback round-trips, which dominated compose time.
    public var compositorTileSize: Int = 2048
    public var warpChunkSize: Int = 2048

    public init() {}

    public static var backendDescription: String {
        CVBackend.isOnline ? "\(CVBackend.description) + Metal (out-of-core)" : "Metal (registration offline)"
    }
    public static var isOnline: Bool { MTLCreateSystemDefaultDevice() != nil && CVBackend.isOnline }

    public func run(_ request: StitchRequest,
                    progress: (@Sendable (StitchProgress) -> Void)?) async throws -> [PanoResult] {
        func report(_ stage: StitchProgress.Stage, _ f: Double, _ d: String? = nil) {
            progress?(StitchProgress(stage: stage, fraction: f, detail: d))
        }
        try validate(request)
        let ctx = try MetalContext()
        let ingest = ImageIngest(device: ctx.device)
        let urls = request.images.map(\.url)

        // 1) Registration images (small, bounded).
        report(.ingest, 0.05, "Reading \(urls.count) frames")
        let regCGs = try urls.map { try ingest.loadWorkingCGImage(url: $0, maxLongSide: registrationMaxLongSide) }

        // 0) Optional: split a mixed set into multiple panoramas, then stitch each.
        if request.options.detectMultiplePanoramas, regCGs.count > 2, CVBackend.isOnline {
            let grouping = try CVBackend.group(cgImages: regCGs,
                                               model: CVBackend.cameraModel(for: request.options.geometry),
                                               matchConf: request.options.matchConfidence)
            if grouping.count > 1 {
                var results: [PanoResult] = []
                for g in 0..<grouping.count {
                    let idxs = (0..<urls.count).filter { grouping.labels[$0] == g }
                    guard idxs.count >= 2 else { continue }   // skip lone frames
                    var sub = request
                    sub.images = idxs.map { request.images[$0] }
                    sub.options.detectMultiplePanoramas = false   // avoid re-grouping
                    results += (try? await run(sub, progress: nil)) ?? []
                }
                if !results.isEmpty { report(.export, 1.0, "Done"); return results }
            }
        }

        // 2) Register.
        report(.register, 0.2, "Aligning frames")
        var homographies: [simd_float3x3]
        var validMask: [Bool]
        var registration: CVBackend.Registration?
        if regCGs.count == 1 {
            homographies = [matrix_identity_float3x3]; validMask = [true]
        } else {
            guard CVBackend.isOnline else { throw PanoError.engineOffline }
            let reg = try CVBackend.register(cgImages: regCGs,
                                             model: CVBackend.cameraModel(for: request.options.geometry),
                                             matchConf: request.options.matchConfidence)
            homographies = reg.homographies; validMask = reg.valid; registration = reg
        }
        let usedIdx = (0..<regCGs.count).filter { validMask[$0] }
        guard !usedIdx.isEmpty else { throw PanoError.needMoreImages }

        // 3) Full-res sizes + per-frame scale factor (full ÷ registration).
        var fullSizes: [(w: Int, h: Int)] = []
        var fScales: [Double] = []
        for i in usedIdx {
            guard let fs = ingest.fullWorkingSize(url: urls[i], cap: fullFrameCap) else {
                throw PanoError.io("Couldn't read \(urls[i].lastPathComponent) size.")
            }
            fullSizes.append(fs)
            let regLong = Double(max(regCGs[i].width, regCGs[i].height))
            fScales.append(Double(max(fs.w, fs.h)) / max(regLong, 1))
        }

        let workDir = request.outputDirectory.appendingPathComponent(".work-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }
        var compositor = OutOfCoreCompositor(ctx: ctx)
        compositor.tileSize = compositorTileSize
        compositor.chunkSize = warpChunkSize

        let wantsProjection = request.options.projection == .spherical
                           || request.options.projection == .cylindrical
        let outURL = request.outputDirectory.appendingPathComponent(
            "Panorama-\(Int(Date().timeIntervalSince1970)).\(request.options.bitDepth == .sixteen ? "png" : "heic")")

        var sphere: PanoExporter.SphereInfo?
        var canvasW = 0, canvasH = 0
        var footprints: [OutOfCoreCompositor.Footprint] = []
        var inMemory = false

        if wantsProjection, let reg = registration, reg.hasCameraGeometry,
           let proj = try? projectionFootprints(ctx: ctx, ingest: ingest, compositor: compositor,
                                                 urls: usedIdx.map { urls[$0] },
                                                 cameras: usedIdx.map { reg.cameras[$0] },
                                                 fullSizes: fullSizes, fScale: fScales.first ?? 1,
                                                 projection: request.options.projection,
                                                 rawScale: reg.warpedImageScale,
                                                 deghost: request.options.deghost,
                                                 workDir: workDir, report: report) {
            footprints = proj.footprints; canvasW = proj.w; canvasH = proj.h
            sphere = proj.sphere; inMemory = proj.inMemory
        } else {
            let plan = try planarFootprints(ingest: ingest, compositor: compositor,
                                            urls: usedIdx.map { urls[$0] },
                                            homographies: usedIdx.map { homographies[$0] },
                                            regSizes: usedIdx.map { (regCGs[$0].width, regCGs[$0].height) },
                                            fullSizes: fullSizes, fScales: fScales,
                                            deghost: request.options.deghost,
                                            workDir: workDir, report: report)
            footprints = plan.footprints; canvasW = plan.w; canvasH = plan.h; inMemory = plan.inMemory
        }

        guard canvasW > 0, canvasH > 0, !footprints.isEmpty else { throw PanoError.needMoreImages }

        // Compose tile-by-tile (RAM-only when it fits the budget; else stream-encode).
        report(.compose, 0.8, "Composing \(canvasW)×\(canvasH)")
        compositor.inMemory = inMemory
        _ = try compositor.composite(footprints: footprints, canvasW: canvasW, canvasH: canvasH,
                                     bitDepth: request.options.bitDepth, to: outURL)
        if let sphere {
            try? PanoExporter.injectEquirectGPano(into: outURL, width: canvasW, height: canvasH,
                                                  sphere: sphere, heading: request.geoTag.headingDegrees)
        }
        if !request.geoTag.isEmpty { PanoExporter.injectGPS(request.geoTag, into: outURL) }

        report(.export, 1.0, "Done")
        return [PanoResult(outputURL: outURL, pixelWidth: canvasW, pixelHeight: canvasH,
                           bitDepth: request.options.bitDepth, projection: request.options.projection,
                           sourceImageIndices: usedIdx)]
    }

    /// Exposure-fuse a set of brackets (same scene) into one well-exposed image.
    public func fuseExposures(urls: [URL], outputDirectory: URL, bitDepth: BitDepth) throws -> PanoResult {
        guard urls.count >= 2 else { throw PanoError.invalidInput("Need at least two exposures.") }
        let ctx = try MetalContext()
        let tex = try HDRMerger(ctx: ctx).fuse(urls: urls)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let url = outputDirectory.appendingPathComponent(
            "HDR-\(Int(Date().timeIntervalSince1970)).\(bitDepth == .sixteen ? "png" : "heic")")
        let out = try PanoExporter(device: ctx.device).export(
            texture: tex, to: url, options: StitchOptions(projection: .planar, bitDepth: bitDepth), autoCrop: false)
        return PanoResult(outputURL: out.url, pixelWidth: out.width, pixelHeight: out.height,
                          bitDepth: bitDepth, projection: .planar, sourceImageIndices: Array(0..<urls.count))
    }

    // MARK: - Planar footprints (full-res homography, out-of-core)

    private func planarFootprints(ingest: ImageIngest, compositor: OutOfCoreCompositor,
                                  urls: [URL], homographies: [simd_float3x3],
                                  regSizes: [(Int, Int)], fullSizes: [(w: Int, h: Int)],
                                  fScales: [Double], deghost: Bool, workDir: URL,
                                  report: (StitchProgress.Stage, Double, String?) -> Void)
        throws -> (footprints: [OutOfCoreCompositor.Footprint], w: Int, h: Int, inMemory: Bool) {
        let exponent: Float = deghost ? 6 : 1
        // Wide feather ramp (∝ frame size) so exposure differences cross-fade over a
        // band instead of leaving a hard seam line.
        let feather = Float(max(64, Double(fullSizes.map { max($0.w, $0.h) }.max() ?? 2000) * 0.05))

        let fRef = fScales.first ?? 1
        // Scale each registration homography into full-res reference coordinates.
        var fullH: [simd_float3x3] = (0..<urls.count).map { i in
            scaleMat(Float(fRef)) * homographies[i] * scaleMat(Float(1 / fScales[i]))
        }
        // Per-source full-res footprint = bbox of warped corners.
        func bbox() -> (rects: [(x: Int, y: Int, w: Int, h: Int)], minX: Int, minY: Int, w: Int, h: Int) {
            let rects = (0..<urls.count).map { cornerBBox(fullH[$0], fullSizes[$0].w, fullSizes[$0].h) }
            let minX = rects.map(\.x).min()!, minY = rects.map(\.y).min()!
            let maxX = rects.map { $0.x + $0.w }.max()!, maxY = rects.map { $0.y + $0.h }.max()!
            return (rects, minX, minY, maxX - minX, maxY - minY)
        }
        var b = bbox()
        // Rotated views warped planarly (the fallback when camera geometry isn't
        // recovered) can blow up to an absurd canvas via near-degenerate homographies.
        // Bound it two ways without limiting legitimate large stitches: an absolute
        // long-side cap, and a cap at a generous multiple of the total source area (a
        // sane planar pano's canvas ≈ the un-overlapped source area, never 100×).
        let totalSrcArea = fullSizes.reduce(0) { $0 + $1.w * $1.h }
        var s = 1.0
        if max(b.w, b.h) > maxCanvasLongSide { s = min(s, Double(maxCanvasLongSide) / Double(max(b.w, b.h))) }
        if b.w * b.h > 24 * totalSrcArea { s = min(s, (Double(24 * totalSrcArea) / Double(b.w * b.h)).squareRoot()) }
        if s < 1.0 {
            fullH = fullH.map { scaleMat(Float(s)) * $0 }
            b = bbox()
        }
        let rects = b.rects, minX = b.minX, minY = b.minY, canvasW = b.w, canvasH = b.h

        var c = compositor
        c.inMemory = fitsInMemory(footprints: rects, canvasW: canvasW, canvasH: canvasH)

        var footprints: [OutOfCoreCompositor.Footprint] = []
        for i in 0..<urls.count {
            report(.warp, 0.4 + 0.35 * Double(i) / Double(urls.count), "Warping frame \(i + 1)/\(urls.count)")
            let full = try ingest.loadFullTexture(url: urls[i], cap: fullFrameCap)
            let fp = (x: rects[i].x - minX, y: rects[i].y - minY, w: rects[i].w, h: rects[i].h)
            let tmp = workDir.appendingPathComponent("fp\(i).raw16")
            footprints.append(try c.warpHomography(
                source: full.texture, hInv: fullH[i].inverse, footprint: fp,
                srcW: full.width, srcH: full.height, feather: feather, weightExponent: exponent, to: tmp))
        }
        return (footprints, canvasW, canvasH, c.inMemory)
    }

    /// True when warped footprints + the output canvas fit the in-memory budget, so
    /// the compositor can keep everything in RAM and write only the final image.
    /// The budget is capped by **actually-available** memory (queried live) so a
    /// many-frame video stitch can't over-commit and get jetsam-killed.
    private func fitsInMemory(footprints: [(x: Int, y: Int, w: Int, h: Int)],
                              canvasW: Int, canvasH: Int) -> Bool {
        let fpBytes = footprints.reduce(0) { $0 + $1.w * $1.h * 8 }
        let canvasBytes = canvasW * canvasH * 8
        var budget = inMemoryBudgetBytes
        #if os(iOS)
        let avail = Int(os_proc_available_memory())   // remaining before jetsam (iOS only)
        if avail > 0 { budget = min(budget, Int(Double(avail) * 0.5)) }   // leave headroom for GPU + the rest
        #endif
        return (fpBytes + canvasBytes) <= budget
    }

    // MARK: - Projection footprints (equirectangular / cylindrical, out-of-core)

    private func projectionFootprints(ctx: MetalContext, ingest: ImageIngest, compositor: OutOfCoreCompositor,
                                      urls: [URL], cameras: [CVBackend.CVCamera],
                                      fullSizes: [(w: Int, h: Int)], fScale: Double,
                                      projection: PanoProjection, rawScale: Double, deghost: Bool, workDir: URL,
                                      report: (StitchProgress.Stage, Double, String?) -> Void)
        throws -> (footprints: [OutOfCoreCompositor.Footprint], w: Int, h: Int,
                   sphere: PanoExporter.SphereInfo?, inMemory: Bool)? {
        let exponent: Float = deghost ? 6 : 1
        let feather = Float(max(64, Double(fullSizes.map { max($0.w, $0.h) }.max() ?? 2000) * 0.05))

        let fullCameras = cameras.map { c in
            CVBackend.CVCamera(focal: c.focal * fScale, aspect: c.aspect,
                               ppx: c.ppx * fScale, ppy: c.ppy * fScale, R: c.R, valid: c.valid)
        }
        let proj: pano_projection_t = projection == .spherical ? PANO_PROJECTION_SPHERICAL
                                                               : PANO_PROJECTION_CYLINDRICAL
        var scale = rawScale * fScale

        // Build warp maps ONE SOURCE AT A TIME — holding all sources' xmap/ymap at
        // once is gigabytes for high-res photos (an instant jetsam on device).
        // Pass 1: per-source bounding boxes only (discard the maps immediately).
        func boundsPass(_ s: Double) -> (valid: [Int], corners: [(x: Int, y: Int, w: Int, h: Int)])? {
            var valid: [Int] = [], corners: [(x: Int, y: Int, w: Int, h: Int)] = []
            for i in 0..<urls.count {
                let bb: (Int, Int, Int, Int)? = {
                    guard let m = try? CVBackend.buildWarpMaps(cameras: [fullCameras[i]], sizes: [fullSizes[i]],
                                                               projection: proj, scale: s).first, m.valid else { return nil }
                    return (m.cornerX, m.cornerY, m.mapW, m.mapH)
                }()
                if let bb { valid.append(i); corners.append((bb.0, bb.1, bb.2, bb.3)) }
            }
            return valid.isEmpty ? nil : (valid, corners)
        }
        func canvas(_ corners: [(x: Int, y: Int, w: Int, h: Int)]) -> (minX: Int, minY: Int, w: Int, h: Int) {
            let minX = corners.map(\.x).min()!, minY = corners.map(\.y).min()!
            let maxX = corners.map { $0.x + $0.w }.max()!, maxY = corners.map { $0.y + $0.h }.max()!
            return (minX, minY, maxX - minX, maxY - minY)
        }

        guard var b = boundsPass(scale) else { return nil }
        var cv = canvas(b.corners)
        if max(cv.w, cv.h) > maxCanvasLongSide {
            scale *= Double(maxCanvasLongSide) / Double(max(cv.w, cv.h))
            guard let b2 = boundsPass(scale) else { return nil }
            b = b2; cv = canvas(b.corners)
        }
        let minX = cv.minX, minY = cv.minY, canvasW = cv.w, canvasH = cv.h

        let rects = b.corners.map { (x: $0.x - minX, y: $0.y - minY, w: $0.w, h: $0.h) }
        var c = compositor
        c.inMemory = fitsInMemory(footprints: rects, canvasW: canvasW, canvasH: canvasH)

        // Pass 2: warp each source (rebuild its map, warp, free) — peak map RAM = 1 source.
        var footprints: [OutOfCoreCompositor.Footprint] = []
        for (n, i) in b.valid.enumerated() {
            report(.warp, 0.4 + 0.35 * Double(n) / Double(b.valid.count), "Warping frame \(n + 1)/\(b.valid.count)")
            try autoreleasepool {
                guard let m = try CVBackend.buildWarpMaps(cameras: [fullCameras[i]], sizes: [fullSizes[i]],
                                                          projection: proj, scale: scale).first, m.valid else { return }
                let full = try ingest.loadFullTexture(url: urls[i], cap: fullFrameCap)
                let fp = (x: m.cornerX - minX, y: m.cornerY - minY, w: m.mapW, h: m.mapH)
                let tmp = workDir.appendingPathComponent("fp\(i).raw16")
                footprints.append(try c.warpMaps(
                    source: full.texture, xmap: m.xmap, ymap: m.ymap, footprint: fp,
                    srcW: full.width, srcH: full.height, feather: feather, weightExponent: exponent, to: tmp))
            }
        }
        let sphere = projection == .spherical
            ? PanoExporter.SphereInfo(scale: scale, originX: minX, originY: minY) : nil
        return (footprints, canvasW, canvasH, sphere, c.inMemory)
    }

    // MARK: - Helpers

    private func scaleMat(_ s: Float) -> simd_float3x3 {
        simd_float3x3(SIMD3(s, 0, 0), SIMD3(0, s, 0), SIMD3(0, 0, 1))
    }

    private func cornerBBox(_ H: simd_float3x3, _ w: Int, _ h: Int) -> (x: Int, y: Int, w: Int, h: Int) {
        let pts: [SIMD3<Float>] = [SIMD3(0, 0, 1), SIMD3(Float(w), 0, 1), SIMD3(Float(w), Float(h), 1), SIMD3(0, Float(h), 1)]
        var minX = Float.greatestFiniteMagnitude, minY = minX
        var maxX = -Float.greatestFiniteMagnitude, maxY = maxX
        for p in pts { let r = H * p; let x = r.x / r.z, y = r.y / r.z
            minX = min(minX, x); minY = min(minY, y); maxX = max(maxX, x); maxY = max(maxY, y) }
        let x0 = Int(minX.rounded(.down)), y0 = Int(minY.rounded(.down))
        return (x0, y0, max(1, Int(maxX.rounded(.up)) - x0), max(1, Int(maxY.rounded(.up)) - y0))
    }

    private func validate(_ request: StitchRequest) throws {
        guard !request.images.isEmpty else { throw PanoError.needMoreImages }
        let fm = FileManager.default
        for img in request.images where !fm.fileExists(atPath: img.url.path) {
            throw PanoError.io("Missing source frame: \(img.url.lastPathComponent)")
        }
        if !fm.fileExists(atPath: request.outputDirectory.path) {
            try fm.createDirectory(at: request.outputDirectory, withIntermediateDirectories: true)
        }
    }
}
