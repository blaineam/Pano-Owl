import Foundation
import simd
import Accelerate
import ImageIO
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

    /// Stage logger — visible in Console / idevicesyslog (subsystem com.blainemiller.OwlPano,
    /// category "stitch") so a device OOM can be pinned to a stage + the on-device sizes.
    static let log = Logger(subsystem: "com.blainemiller.OwlPano", category: "stitch")
    /// Test hook: when set, ALL memory-budget math behaves as if the app had this many MB
    /// of headroom — so the iOS Simulator (which has the Mac's full RAM) reproduces real
    /// on-device budgets, and an automated test can measure peak footprint against a cap.
    nonisolated(unsafe) static var availMemoryOverrideMB: Int?
    /// App-available memory (bytes) before jetsam on iOS; physical RAM elsewhere. Honours
    /// the test override so all budgets route through one place.
    static func availBytes() -> Int {
        if let o = availMemoryOverrideMB { return o * 1_048_576 }
        // Env override (PANO_AVAIL_MB) lets the automated memory test force a device-like
        // budget in the Simulator (which otherwise sees the Mac's full RAM). Use getenv (live)
        // not ProcessInfo.environment (snapshotted at launch — ignores per-test setenv).
        if let c = getenv("PANO_AVAIL_MB"), let mb = Int(String(cString: c)), mb > 0 {
            return mb * 1_048_576
        }
        #if os(iOS)
        return Int(os_proc_available_memory())
        #else
        return Int(ProcessInfo.processInfo.physicalMemory)
        #endif
    }
    static func availMB() -> Int { availBytes() / 1_048_576 }
    /// Current resident memory footprint (bytes) — the same `phys_footprint` metric iOS
    /// jetsam watches. Used by the automated memory test to track peak usage.
    static func footprintBytes() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    /// Crash-surviving stage trace: appended to Documents/stitch-diag.log so the last line
    /// reveals the stage reached before an OOM kill (pulled off-device after the fact — the
    /// live syslog drops too often to rely on). Also mirrored to os_log.
    static var diagURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("stitch-diag.log")
    }
    static func diag(_ msg: String, reset: Bool = false) {
        log.notice("\(msg, privacy: .public)")
        guard let url = diagURL else { return }
        let line = "\(msg)\n"
        if reset { try? line.data(using: .utf8)?.write(to: url) }
        else if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8) ?? Data()); try? h.close()
        } else { try? line.data(using: .utf8)?.write(to: url) }
    }

    /// Seam-canvas long side (px). Seams are found at a reduced scale for speed, but
    /// the finder can only avoid what it can SEE: at 1024 px a bar-stool leg on a
    /// 20k-px canvas is ~3 px wide and its parallax disagreement vanishes into the
    /// cost blur, so seams cut straight through close thin objects. 1600 px keeps
    /// DpSeamFinder fast (~seconds) while giving legs/chair edges enough pixels to
    /// route around.
    static let seamCanvasLongSide = 1600

    /// Registration resolution cap (longest side, px). Small + bounded — only
    /// used for feature matching, never for the output pixels. Kept modest because
    /// registration holds every frame at once (peak ∝ frames × this²).
    public var registrationMaxLongSide: Int = 1200
    /// Per-frame full-res cap (Metal 2D texture limit is 16384). High so telephoto
    /// detail survives; the panorama itself is unbounded via tiling.
    public var fullFrameCap: Int = 12000
    /// Absolute safety cap on the output canvas's longest side (px). Set very high so
    /// real multi-hundred-megapixel / gigapixel panoramas are allowed; it only trips
    /// on pathological geometry. The planar path additionally guards the canvas against
    /// the total source area (see `planarComposeScale`) to catch degenerate
    /// homographies without limiting legitimate large stitches.
    /// ~2 gigapixels at 2:1. The out-of-core compositor streams tiles to disk, so the
    /// canvas isn't memory-bound; this only stops pathological (degenerate-geometry)
    /// explosions. (Very large outputs are disk- and encode-bound on a phone.)
    public var maxCanvasLongSide: Int = 65536
    /// Effective canvas long-side cap, bounded by LIVE available memory on iOS so neither a
    /// legitimately huge pano nor a DIVERGED registration can allocate a canvas/warp the app
    /// can't afford (the out-of-core compositor still streams, but the warp working set and a
    /// possible in-memory canvas scale with this). Desktop keeps the full cap.
    /// Output canvas long-side ceiling. Now that the compositor streams tiles to disk AND the
    /// encoder streams a BigTIFF strip-by-strip (StreamingTIFF), the canvas size no longer
    /// bounds RAM — so we allow the full gigapixel range on iOS too. A diverged registration
    /// can't run away here: the per-projection backstops (projection: canvas ≤ 8× the input
    /// pixels; planar: `planarComposeScale`'s stretch/scatter fails + 4× detail rescale)
    /// fail those cleanly before compositing. Per-frame warp maps stay modest for real
    /// many-frame captures (each frame covers a fraction of the canvas).
    var effectiveCanvasLongSide: Int { maxCanvasLongSide }
    /// Composite entirely in RAM (no scratch temp files, encode straight from memory)
    /// when (footprints + canvas) bytes fit this budget — so a large stitch writes
    /// only the final image and never trips the iOS disk-writes jetsam. Above it, the
    /// disk-streaming out-of-core path handles arbitrarily large (gigapixel) canvases.
    /// Sized to the device: ~⅓ of physical RAM (e.g. ~2.7 GB on an 8 GB iPhone), which
    /// comfortably covers a 100+ MP panorama in memory.
    public var inMemoryBudgetBytes: Int = {
        let base = max(800_000_000, Int(ProcessInfo.processInfo.physicalMemory / 3))
        #if os(iOS)
        // The in-memory path holds the WHOLE canvas (canvas·8B) + every warped footprint in
        // RAM at once — measured at ~0.5–0.6 GB just for the canvas on a 70–85 MP pano, which
        // stacked with the compose working set is what OOM-killed the device. Cap low so any
        // pano past ~30 MP streams through the disk-backed out-of-core path (peak ≈ one tile).
        // Small panos still composite in RAM (fast, no disk-writes jetsam).
        return min(base, 280_000_000)
        #else
        return base
        #endif
    }()
    /// Out-of-core compositor tile size + warp chunk size (peak RAM ∝ these²,
    /// independent of panorama resolution). Bigger tiles → far fewer per-tile
    /// allocate/dispatch/readback round-trips, which dominated compose time.
    public var compositorTileSize: Int = 2048
    public var warpChunkSize: Int = 2048
    /// Two-band blending: low frequencies (exposure/colour) cross-fade smoothly while
    /// high-frequency detail is blended near-winner-take-all — crisp seams without the
    /// ghosting/softness of a single wide feather.
    public var multiBand: Bool = true
    /// Spatial (per-block) exposure compensation — flatten local tone/vignette so the
    /// single-source blend leaves no seam.
    static let spatialGainEnabled = true

    public init() {}

    public static var backendDescription: String {
        CVBackend.isOnline ? "\(CVBackend.description) + Metal/CPU (out-of-core)" : "Metal/CPU (registration offline)"
    }
    /// Registration (OpenCV) is the only hard requirement — the composite runs
    /// on Metal when a device exists and on the CPU backend otherwise.
    public static var isOnline: Bool { CVBackend.isOnline }

    public func run(_ request: StitchRequest,
                    progress: (@Sendable (StitchProgress) -> Void)?) async throws -> [PanoResult] {
        func report(_ stage: StitchProgress.Stage, _ f: Double, _ d: String? = nil) {
            progress?(StitchProgress(stage: stage, fraction: f, detail: d))
        }
        try validate(request)
        // Compute backend: honour the explicit option; fall back to CPU when no
        // Metal device is creatable (e.g. some background-launched contexts).
        let compute: OutOfCoreCompositor.Compute
        if request.options.compute == .cpu {
            compute = .cpu
        } else if let ctx = try? MetalContext() {
            compute = .metal(ctx)
        } else {
            compute = .cpu
        }
        let isCPU: Bool = { if case .cpu = compute { return true }; return false }()
        Self.diag("STAGE run-start: frames=\(request.images.count) proj=\(request.options.geometry) dirs=\(request.sourceDirections != nil) compute=\(isCPU ? "cpu" : "metal") avail=\(Self.availMB())MB", reset: true)
        let ingest = ImageIngest(device: { if case .metal(let c) = compute { return c.device }; return nil }())
        let urls = request.images.map(\.url)

        // 1) Registration images (small, bounded).
        report(.ingest, 0.05, "Reading \(urls.count) frames")
        let regCGs = try urls.map { try ingest.loadWorkingCGImage(url: $0, maxLongSide: registrationMaxLongSide) }
        Self.diag("STAGE ingest-done: fp=\(Self.footprintBytes() / 1_048_576)MB")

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
            var reg = try CVBackend.register(cgImages: regCGs,
                                             model: CVBackend.cameraModel(for: request.options.geometry),
                                             matchConf: request.options.matchConfidence,
                                             directions: request.sourceDirections,
                                             focalPriorPx: Self.exifFocalPriorPx(urls: urls, regCGs: regCGs))
            // Capture directions are corroboration only (see pano_cv_register): they
            // reinforce sparse feature edges during rescue but NEVER place a frame on
            // their own — a frame with no usable feature support stays out rather
            // than risk an AR-drift misplacement smearing good content.
            homographies = reg.homographies; validMask = reg.valid; registration = reg
        }
        let usedIdx = (0..<regCGs.count).filter { validMask[$0] }
        guard !usedIdx.isEmpty else { throw PanoError.needMoreImages }
        Self.diag("STAGE register-done: used=\(usedIdx.count)/\(regCGs.count) hasCamGeo=\(registration?.hasCameraGeometry ?? false) dirs=\(request.sourceDirections != nil) fp=\(Self.footprintBytes() / 1_048_576)MB")
        try Task.checkCancellation()   // abort cleanly between registration and warp
        if ProcessInfo.processInfo.environment["POPPY_DEBUG"] == "1", let reg = registration {
            let ang = Self.maxViewAngle(usedIdx.map { reg.cameras[$0] }) * 180 / .pi
            print("DEBUG: proj=\(request.options.projection) geom=\(request.options.geometry) used=\(usedIdx.count)/\(regCGs.count) hasCamGeo=\(reg.hasCameraGeometry) maxViewAngle=\(String(format: "%.1f", ang))°")
        }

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

        let projT: pano_projection_t = {
            switch request.options.projection {
            case .cylindrical: return PANO_PROJECTION_CYLINDRICAL
            case .planar:      return PANO_PROJECTION_PLANAR
            default:           return PANO_PROJECTION_SPHERICAL
            }
        }()
        // Bound the canvas SCALE up front so a diverged registration (a few bad matches on
        // repetitive texture with no capture directions blow the focal up) can't make the
        // exposure-gain warp, the bounds pass, OR the compositor allocate a gigapixel canvas
        // and OOM-kill the app. Measure the real extent cheaply (roi only — no map alloc) and
        // scale the focal down to what the device can hold. Valid panos are unaffected.
        if let reg = registration, reg.hasCameraGeometry, let fScale0 = fScales.first {
            let regSizes = usedIdx.map { (w: regCGs[$0].width, h: regCGs[$0].height) }
            let rois = CVBackend.warpRois(cameras: usedIdx.map { reg.cameras[$0] },
                                          sizes: regSizes, projection: projT, scale: reg.warpedImageScale)
                .filter { $0.valid }
            if !rois.isEmpty {
                let longReg = max(rois.map { $0.x + $0.w }.max()! - rois.map { $0.x }.min()!,
                                  rois.map { $0.y + $0.h }.max()! - rois.map { $0.y }.min()!)
                let fullLong = Double(longReg) * fScale0
                let cap = effectiveCanvasLongSide
                if fullLong > Double(cap), fullLong > 0 {
                    registration?.warpedImageScale = reg.warpedImageScale * Double(cap) / fullLong
                    if ProcessInfo.processInfo.environment["POPPY_DEBUG"] == "1" {
                        print("DEBUG: implied canvas \(Int(fullLong)) > cap \(cap) → focal ×\(String(format: "%.3f", Double(cap) / fullLong)) (diverged?)")
                    }
                }
            }
        }

        let workDir = request.outputDirectory.appendingPathComponent(".work-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }
        var compositor = OutOfCoreCompositor(compute: compute)
        compositor.tileSize = compositorTileSize
        compositor.chunkSize = warpChunkSize
        #if os(iOS)
        // Each tile allocates working textures + per-overlapping-source warp-map arrays/
        // textures that the tile's command buffer retains all at once. A big tile on a wide
        // pano (many overlapping frames) stacks those into gigabytes → jetsam. A smaller tile
        // overlaps fewer sources and uses a far smaller working set, at the cost of more tiles.
        compositor.tileSize = min(compositor.tileSize, 1024)
        compositor.chunkSize = min(compositor.chunkSize, 1024)
        #endif

        let wantsProjection = request.options.projection == .spherical
                           || request.options.projection == .cylindrical

        // Planar mosaic: the chained pairwise homographies (cam.H) accumulate drift and
        // ghost. When we have bundle-adjusted camera geometry, rebuild each frame's
        // homography to a CENTRAL reference frame straight from the (drift-free, wave-
        // corrected) rotations — a flat rectilinear pano that aligns as well as the
        // spherical path, just projected onto a plane instead of a sphere. Falls back to
        // the chained homographies for affine/scanner captures with no camera geometry.
        var planarHomographies = homographies
        if let reg = registration, reg.hasCameraGeometry {
            planarHomographies = Self.absoluteHomographies(cameras: reg.cameras, valid: validMask)
        }
        let outURL = request.outputDirectory.appendingPathComponent(
            "Panorama-\(Int(Date().timeIntervalSince1970)).\(request.options.bitDepth == .sixteen ? "png" : "heic")")

        var sphere: PanoExporter.SphereInfo?
        var canvasW = 0, canvasH = 0
        var budget = cacheBudget()
        // A CPU run usually means a backgrounded continued-processing task,
        // where the jetsam ceiling is far lower than the foreground number
        // os_proc_available_memory reported at start (device QA: ~500 MB of
        // caches pushed the footprint past 1.2 GB). Smaller caches only cost
        // reload time; getting killed costs the whole panorama.
        if isCPU { budget = min(budget, 150_000_000) }
        _ = workDir   // no per-source scratch files anymore — streaming writes only the output

        // Per-channel exposure/white-balance gains to match frames in their overlaps
        // (removes auto-WB seam lines). Computed at registration resolution; (1,1,1) when
        // unavailable, so it's a no-op for sets that don't need it.
        let gainGrid = 16
        var gains = [SIMD3<Float>](repeating: SIMD3(1, 1, 1), count: usedIdx.count)
        var gainMaps = [[Float]](repeating: [Float](repeating: 1, count: gainGrid * gainGrid * 3),
                                 count: usedIdx.count)
        if let reg = registration, reg.hasCameraGeometry {
            // Spatial (per-block) gain map per source — flattens local tone/vignette so the
            // single-source blend leaves no seam. The map already subsumes the global
            // per-frame gain, so when it's on we DON'T also run the scalar ChannelsCompensator
            // (that was a redundant second warp-all-frames pass — extra memory + time on
            // device). Scalar gains stay (1,1,1) → applyExposure uses the map, or no-ops where
            // a source's map couldn't be estimated.
            //
            // CAP THE SCALE: exposure matching is low-frequency, so we warp the frames into a
            // tiny equirect (≤ ~2π·320 ≈ 2000px) instead of the full registration scale. The
            // compensator solves a per-32px-block linear system, so its memory grows with the
            // warped AREA — at full scale that's a multi-GB solve on a wide pano (the device
            // OOM). The capped warp keeps it to a few MB; gains/maps are unaffected.
            let expScale = min(reg.warpedImageScale, 320.0)
            Self.diag("STAGE exposure-start: spatial=\(Self.spatialGainEnabled) warpScale=\(Int(reg.warpedImageScale)) expScale=\(Int(expScale)) frames=\(usedIdx.count) avail=\(Self.availMB())MB")
            if Self.spatialGainEnabled {
                gainMaps = CVBackend.exposureGainMaps(cgImages: usedIdx.map { regCGs[$0] },
                                                      cameras: usedIdx.map { reg.cameras[$0] },
                                                      projection: projT, scale: expScale,
                                                      grid: gainGrid)
            } else {
                gains = CVBackend.exposureGains(cgImages: usedIdx.map { regCGs[$0] },
                                                cameras: usedIdx.map { reg.cameras[$0] },
                                                projection: projT, scale: expScale)
            }
            Self.diag("STAGE exposure-done: fp=\(Self.footprintBytes() / 1_048_576)MB")
        }
        try Task.checkCancellation()   // abort cleanly before the long warp/compose/encode

        // Attempt the projection compose; on a *non-cancellation* failure fall back to the
        // planar mosaic. A user abort (CancellationError) must propagate — NOT silently
        // re-run the whole compose as planar (which is why the abort button "did nothing").
        // HDR: raw bracket layers, filtered to the registered frames (parallel to images).
        let usedLayers: [[URL]]? = request.exposureLayers.flatMap { layers in
            let ok = layers.allSatisfy { $0.count == request.images.count }
            return ok && layers.count >= 2 ? layers.map { layer in usedIdx.map { layer[$0] } } : nil
        }
        var projResult: (w: Int, h: Int, sphere: PanoExporter.SphereInfo?)?
        if wantsProjection, let reg = registration, reg.hasCameraGeometry {
            do {
                projResult = try composeProjection(ingest: ingest, compositor: &compositor,
                                                   urls: usedIdx.map { urls[$0] },
                                                   exposureLayers: usedLayers,
                                                   heading: request.geoTag.headingDegrees,
                                                   cameras: usedIdx.map { reg.cameras[$0] },
                                                   regCGs: usedIdx.map { regCGs[$0] },
                                                   matches: {
                                                       var pos = [Int: Int]()
                                                       for (n, i) in usedIdx.enumerated() { pos[i] = n }
                                                       return reg.matches.compactMap { m in
                                                           guard let a = pos[m.i], let b = pos[m.j] else { return nil }
                                                           return (i: a, j: b, si: m.si, sj: m.sj)
                                                       }
                                                   }(),
                                                   fullSizes: fullSizes, fScale: fScales.first ?? 1,
                                                   projection: request.options.projection,
                                                   rawScale: reg.warpedImageScale, deghost: request.options.deghost,
                                                   gains: gains, gainMaps: gainMaps, gainGrid: gainGrid,
                                                   bitDepth: request.options.bitDepth, texBudget: budget,
                                                   mapBudget: min(budget, 200_000_000),   // warp maps are footprint-sized (big) — cache few
                                                   outURL: outURL, report: report)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                projResult = nil   // projection failed for another reason → planar fallback below
            }
        }
        var actualProjection: PanoProjection = request.options.projection
        if let r = projResult {
            canvasW = r.w; canvasH = r.h; sphere = r.sphere
        } else {
            // The planar fallback (no camera geometry, or the projection compose
            // failed) produces a flat mosaic — report it as such so consumers (the
            // 360° viewer, GPano expectations, tests) see the geometry that actually
            // ran, not the one that was requested.
            actualProjection = .planar
            let r = try composePlanar(ingest: ingest, compositor: &compositor,
                                      urls: usedIdx.map { urls[$0] },
                                      homographies: usedIdx.map { planarHomographies[$0] },
                                      fullSizes: fullSizes, fScales: fScales,
                                      deghost: request.options.deghost, gains: gains, gainMaps: gainMaps, gainGrid: gainGrid,
                                      bitDepth: request.options.bitDepth, texBudget: budget, outURL: outURL, report: report)
            canvasW = r.w; canvasH = r.h
        }

        guard canvasW > 0, canvasH > 0 else { throw PanoError.needMoreImages }
        // The compositor emits a streaming BigTIFF (.tiff sibling) when the canvas is too big
        // to encode in RAM; otherwise it wrote PNG/HEIC to outURL. Use whichever exists.
        let tiffURL = outURL.deletingPathExtension().appendingPathExtension("tiff")
        let finalURL = FileManager.default.fileExists(atPath: tiffURL.path) ? tiffURL : outURL
        // Metadata injection rewrites via CGImageSource/Destination, which would re-realize the
        // whole image — skip it for the gigapixel TIFF path (it would defeat the streaming).
        if finalURL == outURL {
            // Both passes are now lossless metadata-only rewrites (CopyImageSource),
            // and each seeds from the file's existing tags, so either order round-trips
            // — the original reason for this ordering (GPS re-encoded and stripped the
            // just-written GPano packet, losing the 360 tag on every geotagged export)
            // no longer applies to the normal path. Keep GPS first anyway: injectGPS
            // still falls back to that re-encode if a container ever refuses the
            // metadata write, and the fallback would strip GPano just like before.
            if !request.geoTag.isEmpty { PanoExporter.injectGPS(request.geoTag, into: outURL) }
            if let sphere {
                try? PanoExporter.injectEquirectGPano(into: outURL, width: canvasW, height: canvasH,
                                                      sphere: sphere, heading: request.geoTag.headingDegrees)
            }
        }

        report(.export, 1.0, "Done")
        return [PanoResult(outputURL: finalURL, pixelWidth: canvasW, pixelHeight: canvasH,
                           bitDepth: request.options.bitDepth, projection: actualProjection,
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

    /// Per-cache RAM budget for the streaming compositor — bounded by live available
    /// memory on device so the texture/map caches can't push the app into a jetsam.
    private func cacheBudget() -> Int {
        // Source-texture + warp-map LRU budget. Decoupled from inMemoryBudgetBytes (which is
        // intentionally tiny so big panos stream out-of-core) — undersizing the cache only
        // costs reload speed, not correctness, but starving it would thrash. Bounded by live
        // headroom so the two caches together can't push the app toward a jetsam.
        var b = 350_000_000
        #if os(iOS)
        let constrained = true
        #else
        let constrained = Self.availMemoryOverrideMB != nil
        #endif
        if constrained {
            let avail = Self.availBytes()
            if avail > 0 { b = min(b, Int(Double(avail) * 0.12)) }
        }
        return max(150_000_000, b)
    }

    // MARK: - Planar compose (full-res homography, streamed)

    private func composePlanar(ingest: ImageIngest, compositor: inout OutOfCoreCompositor,
                               urls: [URL], homographies: [simd_float3x3], fullSizes: [(w: Int, h: Int)],
                               fScales: [Double], deghost: Bool, gains: [SIMD3<Float>],
                               gainMaps: [[Float]], gainGrid: Int, bitDepth: BitDepth, texBudget: Int, outURL: URL,
                               report: (StitchProgress.Stage, Double, String?) -> Void) throws -> (w: Int, h: Int) {
        let exponent: Float = deghost ? 6 : 1
        let feather = Float(max(64, Double(fullSizes.map { max($0.w, $0.h) }.max() ?? 2000) * 0.05))
        let fRef = fScales.first ?? 1
        var fullH: [simd_float3x3] = (0..<urls.count).map { i in
            scaleMat(Float(fRef)) * homographies[i] * scaleMat(Float(1 / fScales[i]))
        }
        func bbox() -> (rects: [(x: Int, y: Int, w: Int, h: Int)], minX: Int, minY: Int, w: Int, h: Int) {
            let rects = (0..<urls.count).map { cornerBBox(fullH[$0], fullSizes[$0].w, fullSizes[$0].h) }
            let minX = rects.map(\.x).min()!, minY = rects.map(\.y).min()!
            let maxX = rects.map { $0.x + $0.w }.max()!, maxY = rects.map { $0.y + $0.h }.max()!
            return (rects, minX, minY, maxX - minX, maxY - minY)
        }
        var b = bbox()
        let canvasCap = effectiveCanvasLongSide
        let s = try Self.planarComposeScale(canvasW: b.w, canvasH: b.h,
                                            footprints: b.rects.map { (w: $0.w, h: $0.h) },
                                            srcSizes: fullSizes, longSideCap: canvasCap)
        if s < 1.0 { fullH = fullH.map { scaleMat(Float(s)) * $0 }; b = bbox() }
        let minX = b.minX, minY = b.minY, canvasW = b.w, canvasH = b.h
        let rects = b.rects.map { (x: $0.x - minX, y: $0.y - minY, w: $0.w, h: $0.h) }
        compositor.inMemory = fitsInMemory(footprints: rects, canvasW: canvasW, canvasH: canvasH)
        let biggestFp = rects.map { $0.w * $0.h }.max() ?? 0
        let inMem = compositor.inMemory
        Self.diag("STAGE compose-planar: canvas=\(canvasW)x\(canvasH) cap=\(canvasCap) biggestFootprintMP=\(biggestFp / 1_000_000) inMemory=\(inMem) avail=\(Self.availMB())MB")

        let jobs = (0..<urls.count).map { i in
            OutOfCoreCompositor.WarpJob(footprint: rects[i], index: i, srcW: fullSizes[i].w, srcH: fullSizes[i].h,
                                        feather: feather, weightExponent: exponent, hInv: fullH[i].inverse,
                                        canvasRefOrigin: SIMD2(Int32(minX), Int32(minY)))
        }
        let loadSource = makeSourceLoader(compute: compositor.compute, ingest: ingest, urls: urls,
                                          gains: gains, gainMaps: gainMaps, gainGrid: gainGrid)
        report(.compose, 0.8, "Composing \(canvasW)×\(canvasH) (\(String(format: "%.0f", Double(canvasW) * Double(canvasH) / 1_000_000)) MP)")
        _ = try compositor.compositeStreaming(jobs: jobs, canvasW: canvasW, canvasH: canvasH, bitDepth: bitDepth,
                                              textureBudget: texBudget, mapBudget: 0, multiBand: multiBand, deghost: deghost, loadSource: loadSource,
                                              loadMap: nil, report: { f in report(.compose, 0.8 + 0.2 * f, "Blending \(Int(f * 100))%") },
                                              to: outURL)
        return (canvasW, canvasH)
    }

    /// Canvas guards for the planar compose, as one testable decision. Planar is the
    /// fallback when rotational registration fails, so the homographies here can be
    /// degenerate. Two divergence signatures hard-fail with `needMoreImages` rather
    /// than compose garbage: a single frame warped far beyond its own pixel count
    /// (pure stretch), or a bounding box far beyond the total input pixels (frames
    /// scattered apart). A 14-frame ~160 MP capture once slipped past the old 24×
    /// soft cap as a 30645×49658 canvas with an 847 MP single footprint and was
    /// killed mid-compose. Below those, a canvas beyond a few × the input pixels
    /// still holds no extra detail — same reasoning as the projection path's 1.25×
    /// detail cap; the extra slack here covers the empty bounding-box corners of a
    /// diagonal capture, which planar composes at full size — so it downscales.
    static func planarComposeScale(canvasW: Int, canvasH: Int,
                                   footprints: [(w: Int, h: Int)],
                                   srcSizes: [(w: Int, h: Int)], longSideCap: Int) throws -> Double {
        let canvasArea = Double(canvasW) * Double(canvasH)
        let totalSrcArea = Double(srcSizes.reduce(0) { $0 + $1.w * $1.h })
        let maxStretch = zip(footprints, srcSizes).map {
            Double($0.w) * Double($0.h) / (Double($1.w) * Double($1.h))
        }.max() ?? 1
        let inputMP = String(format: "%.1f", totalSrcArea / 1_000_000)
        if maxStretch > 16 || canvasArea > 24 * totalSrcArea {
            Self.diag("STAGE compose-planar: diverged (canvas \(canvasW)x\(canvasH) vs input \(inputMP)MP, max footprint stretch ×\(Int(maxStretch))) → needMoreImages")
            throw PanoError.needMoreImages
        }
        var s = 1.0
        if max(canvasW, canvasH) > longSideCap { s = Double(longSideCap) / Double(max(canvasW, canvasH)) }
        if canvasArea > 4 * totalSrcArea {
            Self.diag("STAGE compose-planar: canvas \(canvasW)x\(canvasH) > input \(inputMP)MP ×4 → rescale")
            s = min(s, (4 * totalSrcArea / canvasArea).squareRoot())
        }
        return s
    }

    /// Per-backend source loader for the streaming compositor: decode the frame
    /// (same RGBA8 pixels either way), apply exposure compensation, and wrap it
    /// in the backend's representation.
    private func makeSourceLoader(compute: OutOfCoreCompositor.Compute, ingest: ImageIngest, urls: [URL],
                                  gains: [SIMD3<Float>], gainMaps: [[Float]], gainGrid: Int)
        -> (Int) -> (source: OutOfCoreCompositor.Source, width: Int, height: Int)? {
        let cap = fullFrameCap
        switch compute {
        case .metal(let ctx):
            return { idx in
                guard let f = try? ingest.loadFullTexture(url: urls[idx], cap: cap) else { return nil }
                self.applyExposure(f.texture, idx: idx, gains: gains, gainMaps: gainMaps, gainGrid: gainGrid, ctx: ctx)
                return (.metal(f.texture), f.width, f.height)
            }
        case .cpu:
            return { idx in
                guard var img = try? ingest.loadFullCPU(url: urls[idx], cap: cap) else { return nil }
                self.applyExposureCPU(&img, idx: idx, gains: gains, gainMaps: gainMaps, gainGrid: gainGrid)
                return (.cpu(img), img.width, img.height)
            }
        }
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
        let constrained = true
        #else
        let constrained = Self.availMemoryOverrideMB != nil
        #endif
        if constrained {
            let avail = Self.availBytes()   // remaining before jetsam (or test override)
            if avail > 0 { budget = min(budget, Int(Double(avail) * 0.5)) }   // headroom for GPU + the rest
        }
        return (fpBytes + canvasBytes) <= budget
    }

    // MARK: - Projection compose (equirectangular / cylindrical, streamed)

    private func composeProjection(ingest: ImageIngest, compositor: inout OutOfCoreCompositor,
                                   urls: [URL], exposureLayers: [[URL]]? = nil, heading: Double? = nil,
                                   cameras: [CVBackend.CVCamera], regCGs: [CGImage] = [],
                                   matches: [(i: Int, j: Int, si: SIMD2<Float>, sj: SIMD2<Float>)] = [],
                                   fullSizes: [(w: Int, h: Int)],
                                   fScale: Double, projection: PanoProjection, rawScale: Double, deghost: Bool,
                                   gains: [SIMD3<Float>], gainMaps: [[Float]], gainGrid: Int,
                                   bitDepth: BitDepth, texBudget: Int, mapBudget: Int, outURL: URL,
                                   report: (StitchProgress.Stage, Double, String?) -> Void)
        throws -> (w: Int, h: Int, sphere: PanoExporter.SphereInfo?)? {
        let exponent: Float = deghost ? 6 : 1
        let feather = Float(max(64, Double(fullSizes.map { max($0.w, $0.h) }.max() ?? 2000) * 0.05))
        let fullCameras = cameras.map { c in
            CVBackend.CVCamera(focal: c.focal * fScale, aspect: c.aspect,
                               ppx: c.ppx * fScale, ppy: c.ppy * fScale, R: c.R, valid: c.valid)
        }
        let proj: pano_projection_t
        switch projection {
        case .spherical:   proj = PANO_PROJECTION_SPHERICAL
        case .cylindrical: proj = PANO_PROJECTION_CYLINDRICAL
        default:           proj = PANO_PROJECTION_PLANAR   // bundle-adjusted PlaneWarper
        }
        var scale = rawScale * fScale

        // Per-source bounding boxes via the CHEAP roi-only path (no map allocation), so a
        // diverged registration's runaway focal can't OOM here — it just yields huge boxes
        // that the cap below scales back down.
        func boundsPass(_ s: Double) -> (valid: [Int], corners: [(x: Int, y: Int, w: Int, h: Int)])? {
            let rois = CVBackend.warpRois(cameras: fullCameras, sizes: fullSizes, projection: proj, scale: s)
            var valid: [Int] = [], corners: [(x: Int, y: Int, w: Int, h: Int)] = []
            for i in 0..<urls.count where i < rois.count && rois[i].valid {
                valid.append(i); corners.append((rois[i].x, rois[i].y, rois[i].w, rois[i].h))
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
        let canvasCap = effectiveCanvasLongSide
        if max(cv.w, cv.h) > canvasCap {
            scale *= Double(canvasCap) / Double(max(cv.w, cv.h))
            guard let b2 = boundsPass(scale) else { return nil }
            b = b2; cv = canvas(b.corners)
        }
        // Detail cap: a panorama can't hold more real detail than its inputs supplied, so a
        // canvas larger than ~the total input pixels is just upsampling (and, when the bundle
        // adjuster's focal drifted high within its clamp, it inflates a 19×48 MP capture to a
        // multi-gigapixel canvas of soft pixels). Scale it back to ≈ input size — the 1.25
        // slack covers the bounding box of a wavy / non-rectangular capture. A genuine
        // gigapixel pano (enough frames × resolution to earn it) is unaffected.
        let inputPixels = fullSizes.reduce(0) { $0 + $1.w * $1.h }
        let areaCap = Double(inputPixels) * 1.25
        if Double(cv.w) * Double(cv.h) > areaCap {
            scale *= (areaCap / (Double(cv.w) * Double(cv.h))).squareRoot()
            Self.diag("STAGE compose-projection: canvas \(cv.w)x\(cv.h) > input \(inputPixels / 1_000_000)MP ×1.25 → focal rescale")
            guard let b3 = boundsPass(scale) else { return nil }
            b = b3; cv = canvas(b.corners)
        }
        let minX = cv.minX, minY = cv.minY, canvasW = cv.w, canvasH = cv.h
        // Backstop (kept for safety): far larger than the inputs even after the rescale means
        // registration truly diverged — fail cleanly rather than composing a bogus canvas.
        if Double(canvasW) * Double(canvasH) > Double(inputPixels) * 8 { throw PanoError.needMoreImages }
        let rects = b.corners.map { (x: $0.x - minX, y: $0.y - minY, w: $0.w, h: $0.h) }
        compositor.inMemory = fitsInMemory(footprints: rects, canvasW: canvasW, canvasH: canvasH)
        let biggestFpP = rects.map { $0.w * $0.h }.max() ?? 0
        let inMemP = compositor.inMemory
        Self.diag("STAGE compose-projection: canvas=\(canvasW)x\(canvasH) biggestFootprintMP=\(biggestFpP / 1_000_000) inMemory=\(inMemP) avail=\(Self.availMB())MB")

        // Content-aware seams (deghost only): computed at a small canvas scale with the
        // REG-scale images + cameras — warper canvas coordinates depend only on the
        // warper scale, so seam coords map onto the full canvas by a pure ratio. The
        // seam finder routes boundaries around content disagreement, so parallax-
        // misaligned close objects come from ONE frame instead of double-exposing.
        var seams = [OutOfCoreCompositor.SeamInfo?](repeating: nil, count: urls.count)
        var seamMatches: [(i: Int, j: Int, si: SIMD2<Float>, sj: SIMD2<Float>)] = []
        if deghost, b.valid.count > 1, regCGs.count == urls.count {
            let seamS = scale * Double(Self.seamCanvasLongSide) / Double(max(canvasW, canvasH))
            let ratio = Float(seamS / scale)
            let masks = CVBackend.findSeams(cgImages: regCGs, cameras: cameras,
                                            projection: proj, scale: seamS)
            var found = 0
            for i in 0..<urls.count {
                guard let m = masks[i] else { continue }
                seams[i] = OutOfCoreCompositor.SeamInfo(
                    bytes: m.bytes, width: m.width, height: m.height,
                    base: SIMD2(Float(minX), Float(minY)) * ratio - SIMD2(Float(m.x), Float(m.y)),
                    ratio: ratio)
                found += 1
            }
            Self.diag("STAGE seams: \(found)/\(urls.count) masks at scale \(String(format: "%.1f", seamS)) (ratio \(String(format: "%.4f", ratio)))")
            // Seam-line alignment constraints: registration inliers land wherever ORB
            // found texture, which is rarely where the seam RUNS — so the mesh used to
            // undershoot exactly where misalignment is visible (sheared cabinet edges /
            // shutter louvers at seam crossings). Sample the ownership-transition band
            // of every frame pair, NCC-refine each sample between the two REG-scale
            // frames, and hand the survivors to the mesh as additional correspondences.
            seamMatches = Self.refineSeamMatches(masks: masks, regCGs: regCGs,
                                                 cameras: cameras, proj: proj, seamS: seamS)
            if !seamMatches.isEmpty {
                Self.diag("STAGE seam-refine: \(seamMatches.count) NCC constraints along seam lines")
            }
        }

        let finalScale = scale
        let loadSource = makeSourceLoader(compute: compositor.compute, ingest: ingest, urls: urls,
                                          gains: gains, gainMaps: gainMaps, gainGrid: gainGrid)
        // CPU runs build SUBSAMPLED warp maps: at scale/step, grid point
        // (i, j) is the pano direction of full-scale pixel ((corner+i)·step,
        // (corner+j)·step) EXACTLY (same angle), and the stored values are
        // source coordinates (scale-independent) — so an 8×-subsampled grid
        // is the full map minus smooth in-between values the compositor
        // recovers bilinearly. A full 32 MP footprint map is ~256 MB (it
        // thrashed the cache on EVERY tile and its rebuild churn is what a
        // backgrounded task gets jetsam-killed for); the grid is ~4 MB, so
        // every source's map stays resident and is built exactly once.
        // Local mesh warping: measure residual misalignment at the exported inlier
        // correspondences (projected through the FINAL cameras with the exact map
        // convention), split each residual symmetrically between its two frames,
        // and diffuse into per-frame displacement meshes. Baked into the warp maps
        // below, so the compose paths (and CPU/GPU parity) are untouched.
        var meshes: [Int: MeshWarp.FrameMesh] = [:]
        let meshMatches = matches + seamMatches
        if !meshMatches.isEmpty {
            let fdStep: Float = 4
            let fs = Float(fScale)
            var reqs: [(frame: Int, p: SIMD2<Float>)] = []
            reqs.reserveCapacity(meshMatches.count * 4)
            for m in meshMatches {
                let si = m.si * fs, sj = m.sj * fs
                reqs.append((m.i, si)); reqs.append((m.i, si + SIMD2(fdStep, 0)))
                reqs.append((m.i, si + SIMD2(0, fdStep))); reqs.append((m.j, sj))
            }
            if let projPts = CVBackend.warpPoints(cameras: fullCameras, projection: proj,
                                                  scale: finalScale, points: reqs) {
                meshes = MeshWarp.buildMeshes(frameCount: urls.count, sizes: fullSizes,
                                              matches: meshMatches, fScale: fs,
                                              projected: projPts, fdStep: fdStep)
                Self.diag("STAGE mesh: \(meshes.count)/\(urls.count) frames locally refined from \(matches.count) matches + \(seamMatches.count) seam constraints")
                // Alignment quality telemetry: canvas-px residual at every inlier match,
                // before the mesh and as the mesh predicts after correction. p50/p90/max
                // is the number to watch — visible seam shear starts around ~8 px.
                var pre: [Float] = [], post: [Float] = []
                pre.reserveCapacity(meshMatches.count); post.reserveCapacity(meshMatches.count)
                for (k, m) in meshMatches.enumerated() {
                    let ci = projPts[k * 4], cj = projPts[k * 4 + 3]
                    let r = cj - ci
                    guard r.x.isFinite, r.y.isFinite else { continue }
                    pre.append(simd_length(r))
                    let Jx = (projPts[k * 4 + 1] - ci) / fdStep
                    let Jy = (projPts[k * 4 + 2] - ci) / fdStep
                    let di = meshes[m.i]?.sample(m.si.x * fs, m.si.y * fs) ?? .zero
                    let dj = meshes[m.j]?.sample(m.sj.x * fs, m.sj.y * fs) ?? .zero
                    let dd = dj - di
                    let corrected = r + SIMD2(Jx.x * dd.x + Jy.x * dd.y, Jx.y * dd.x + Jy.y * dd.y)
                    post.append(simd_length(corrected))
                }
                func stats(_ v: [Float]) -> String {
                    guard !v.isEmpty else { return "none" }
                    let s = v.sorted()
                    return "p50=\(Int(s[s.count / 2])) p90=\(Int(s[s.count * 9 / 10])) max=\(Int(s.last!))"
                }
                let seamPost = post.count > matches.count ? Array(post[matches.count...]) : []
                Self.diag("STAGE mesh-residuals: pre[\(stats(pre))] post[\(stats(post))] seam-post[\(stats(seamPost))] px")
            }
        }

        // Seam pass 2 — recut on MESH-CORRECTED geometry. Pass 1's seams saw raw
        // camera warps, where a 40 px alignment error on a wall looks exactly like
        // 40 px of parallax on a chair (~2 px each at seam scale), so seams happily
        // cut through close objects. With the mesh baked into the seam-scale maps,
        // everything alignable IS aligned — the residual disagreement is pure
        // parallax, and the recut routes around it (whole chair from one frame).
        if deghost, !meshes.isEmpty, regCGs.count == urls.count {
            let seamS = scale * Double(Self.seamCanvasLongSide) / Double(max(canvasW, canvasH))
            let ratio = Float(seamS / scale)
            let regSizes = regCGs.map { (w: $0.width, h: $0.height) }
            if var sMaps = try? CVBackend.buildWarpMaps(cameras: cameras, sizes: regSizes,
                                                        projection: proj, scale: seamS) {
                let fs = Float(fScale)
                for i in 0..<sMaps.count where sMaps[i].valid {
                    guard let mesh = meshes[i] else { continue }
                    for k in 0..<sMaps[i].xmap.count {
                        let sx = sMaps[i].xmap[k], sy = sMaps[i].ymap[k]
                        if sx < 0 || sy < 0 { continue }
                        // Mesh displacements are full-res source px; these maps are reg-scale.
                        let d = mesh.sample(sx * fs, sy * fs)
                        sMaps[i].xmap[k] = sx + d.x / fs
                        sMaps[i].ymap[k] = sy + d.y / fs
                    }
                }
                let masks2 = CVBackend.findSeamsRemap(cgImages: regCGs, maps: sMaps)
                var found2 = 0
                for i in 0..<urls.count {
                    guard let m = masks2[i] else { continue }
                    seams[i] = OutOfCoreCompositor.SeamInfo(
                        bytes: m.bytes, width: m.width, height: m.height,
                        base: SIMD2(Float(minX), Float(minY)) * ratio - SIMD2(Float(m.x), Float(m.y)),
                        ratio: ratio)
                    found2 += 1
                }
                if found2 > 0 { Self.diag("STAGE seams-2: \(found2)/\(urls.count) masks recut on mesh-corrected geometry") }
            }
        }

        // Each source warps directly into the output tiles it overlaps (no scratch).
        let jobs = b.valid.enumerated().map { (n, i) in
            OutOfCoreCompositor.WarpJob(footprint: rects[n], index: i, srcW: fullSizes[i].w, srcH: fullSizes[i].h,
                                        feather: feather, weightExponent: exponent, hInv: nil, canvasRefOrigin: SIMD2(0, 0),
                                        seam: seams[i])
        }

        // BOTH backends build SUBSAMPLED grids (step 8). Full-res maps scale with the
        // footprint (~800 MB at a 100 MP footprint) — far past the map cache budget, so
        // every tile column rebuilt every overlapping source's map, and the rebuild churn
        // (plus OpenCV's transient copy) OOM-killed a foreground 281 MP device stitch
        // (fp 3.3 GB with 55 MB left, mapCache pinned at one 616 MB entry). The compose
        // paths upsample grids at slice time (sampleMap, ≤ 0.04 px) for CPU AND Metal —
        // the Metal-only step-1 exception predated the shared slicer and had no accuracy
        // benefit, only the memory bill.
        let mapStep = 8
        let loadMap: (Int) -> OutOfCoreCompositor.WarpMap? = { idx in
            guard var m = try? CVBackend.buildWarpMaps(cameras: [fullCameras[idx]], sizes: [fullSizes[idx]],
                                                       projection: proj, scale: finalScale / Double(mapStep)).first,
                  m.valid else { return nil }
            // Bake the frame's local alignment mesh into its map: the map yields a
            // source coordinate per canvas pixel; the mesh nudges it (src + D(src)).
            if let mesh = meshes[idx] { mesh.apply(xmap: &m.xmap, ymap: &m.ymap) }
            return (m.xmap, m.ymap, m.mapW, m.mapH,
                    m.cornerX * mapStep - minX, m.cornerY * mapStep - minY, mapStep)
        }
        report(.compose, 0.8, "Composing \(canvasW)×\(canvasH) (\(String(format: "%.0f", Double(canvasW) * Double(canvasH) / 1_000_000)) MP)")
        // The streaming BigTIFF can't be metadata-rewritten afterwards (that would realize
        // the whole canvas), so the GPano XMP rides along as a TIFF tag at write time.
        let tiffXMP: Data? = projection == .spherical
            ? PanoExporter.equirectGPanoMeta(width: canvasW, height: canvasH,
                                             sphere: .init(scale: scale, originX: minX, originY: minY),
                                             heading: heading).xmpPacket().data(using: .utf8)
            : nil
        if let layers = exposureLayers, layers.count >= 2 {
            // HDR: stitch every RAW exposure layer with the SAME geometry (same jobs/maps),
            // then exposure-fuse the layer canvases strip-by-strip into the final output —
            // full bit depth preserved, no per-frame pre-fusing.
            Self.diag("STAGE compose-hdr: \(layers.count) exposure layers, canvas=\(canvasW)x\(canvasH)")
            compositor.inMemory = false   // the fuse needs each layer's raw file
            var layerRaws: [URL] = []
            for (li, layerURLs) in layers.enumerated() {
                let layerOut = outURL.deletingPathExtension().appendingPathExtension("layer\(li).heic")
                let loadLayerSource = makeSourceLoader(compute: compositor.compute, ingest: ingest, urls: layerURLs,
                                                       gains: gains, gainMaps: gainMaps, gainGrid: gainGrid)
                _ = try compositor.compositeStreaming(jobs: jobs, canvasW: canvasW, canvasH: canvasH, bitDepth: bitDepth,
                                                      textureBudget: texBudget, mapBudget: mapBudget, multiBand: multiBand, deghost: deghost,
                                                      encodeOutput: false, loadSource: loadLayerSource, loadMap: loadMap,
                                                      report: { f in
                                                          let g = (Double(li) + f) / Double(layers.count)
                                                          report(.compose, 0.8 + 0.15 * g, "Exposure \(li + 1)/\(layers.count) — \(Int(f * 100))%")
                                                      },
                                                      to: layerOut)
                layerRaws.append(layerOut.deletingPathExtension().appendingPathExtension("raw16"))
                try Task.checkCancellation()
            }
            let fusedRaw = outURL.deletingPathExtension().appendingPathExtension("fused.raw16")
            try StreamingFuse.fuseRaw16(layerURLs: layerRaws, width: canvasW, height: canvasH, to: fusedRaw) { f in
                report(.compose, 0.95 + 0.04 * f, "Fusing HDR \(Int(f * 100))%")
            }
            layerRaws.forEach { try? FileManager.default.removeItem(at: $0) }
            try compositor.encodeRaw(rawURL: fusedRaw, width: canvasW, height: canvasH, to: outURL,
                                     bitDepth: bitDepth, xmpPacket: tiffXMP)
            try? FileManager.default.removeItem(at: fusedRaw)
        } else {
            _ = try compositor.compositeStreaming(jobs: jobs, canvasW: canvasW, canvasH: canvasH, bitDepth: bitDepth,
                                                  textureBudget: texBudget, mapBudget: mapBudget, multiBand: multiBand, deghost: deghost,
                                                  xmpPacket: tiffXMP, loadSource: loadSource,
                                                  loadMap: loadMap, report: { f in report(.compose, 0.8 + 0.2 * f, "Blending \(Int(f * 100))%") },
                                                  to: outURL)
        }
        let sphere = projection == .spherical
            ? PanoExporter.SphereInfo(scale: scale, originX: minX, originY: minY) : nil
        return (canvasW, canvasH, sphere)
    }

    /// Dense alignment constraints ALONG the seam lines. For every frame pair, walk the
    /// seam-scale canvas where both ownership masks are mid-valued (the blurred
    /// transition band = where the seam actually runs), look up each frame's REG-scale
    /// source coordinate through cheap seam-scale warp maps, and NCC-refine the pair's
    /// local offset between the two registration images. Survivors are ordinary
    /// (i, j, si, sj) correspondences at registration scale — the mesh machinery
    /// projects, splits, and diffuses them exactly like feature inliers, but they sit
    /// precisely where misalignment is visible in the output.
    private static func refineSeamMatches(
        masks: [CVBackend.SeamMask?], regCGs: [CGImage],
        cameras: [CVBackend.CVCamera], proj: pano_projection_t, seamS: Double
    ) -> [(i: Int, j: Int, si: SIMD2<Float>, sj: SIMD2<Float>)] {
        let regSizes = regCGs.map { (w: $0.width, h: $0.height) }
        guard let maps = try? CVBackend.buildWarpMaps(cameras: cameras, sizes: regSizes,
                                                      projection: proj, scale: seamS) else { return [] }
        func src(_ f: Int, _ cx: Int, _ cy: Int) -> SIMD2<Float>? {
            let m = maps[f]
            guard m.valid else { return nil }
            let ix = cx - m.cornerX, iy = cy - m.cornerY
            guard ix >= 0, iy >= 0, ix < m.mapW, iy < m.mapH else { return nil }
            let v = SIMD2(m.xmap[iy * m.mapW + ix], m.ymap[iy * m.mapW + ix])
            guard v.x >= 0, v.y >= 0 else { return nil }
            return v
        }
        var out: [(i: Int, j: Int, si: SIMD2<Float>, sj: SIMD2<Float>)] = []
        let idxs = (0..<masks.count).filter { masks[$0] != nil && maps.indices.contains($0) && maps[$0].valid }
        for a in 0..<idxs.count {
            for bIdx in (a + 1)..<idxs.count {
                let i = idxs[a], j = idxs[bIdx]
                guard let mi = masks[i], let mj = masks[j] else { continue }
                let x0 = max(mi.x, mj.x), y0 = max(mi.y, mj.y)
                let x1 = min(mi.x + mi.width, mj.x + mj.width)
                let y1 = min(mi.y + mi.height, mj.y + mj.height)
                guard x1 - x0 > 4, y1 - y0 > 4 else { continue }
                var aPts: [SIMD2<Float>] = [], bPts: [SIMD2<Float>] = []
                for cy in stride(from: y0, to: y1, by: 5) {
                    for cx in stride(from: x0, to: x1, by: 5) {
                        let vi = Int(mi.bytes[(cy - mi.y) * mi.width + (cx - mi.x)])
                        let vj = Int(mj.bytes[(cy - mj.y) * mj.width + (cx - mj.x)])
                        // Blurred ownership: both frames hold meaningful weight only in
                        // the transition band around the seam line itself.
                        guard vi >= 64, vj >= 64, vi + vj >= 160,
                              let si = src(i, cx, cy), let sj = src(j, cx, cy) else { continue }
                        aPts.append(si); bPts.append(sj)
                    }
                }
                guard aPts.count >= 4 else { continue }
                // Cap per pair, spread evenly along the line (samples arrive in scan order).
                let cap = 80
                if aPts.count > cap {
                    let step = Double(aPts.count) / Double(cap)
                    let sel = (0..<cap).map { Int(Double($0) * step) }
                    aPts = sel.map { aPts[$0] }; bPts = sel.map { bPts[$0] }
                }
                let refined = CVBackend.refinePoints(cgA: regCGs[i], cgB: regCGs[j],
                                                     aPts: aPts, bGuess: bPts)
                // Robust per-pair filter: a frame pair's misalignment field is smooth,
                // so an NCC displacement far from the pair's median is a mismatch
                // (periodic texture, moving content) — feeding it to the mesh bends
                // geometry instead of fixing it.
                var cands: [(k: Int, p: SIMD2<Float>, d: SIMD2<Float>)] = []
                for (k, r) in refined.enumerated() where r.score >= 0.6 {
                    cands.append((k, r.p, r.p - bPts[k]))
                }
                guard cands.count >= 4 else { continue }
                func median(_ v: [Float]) -> Float { let s = v.sorted(); return s[s.count / 2] }
                let mx = median(cands.map { $0.d.x }), my = median(cands.map { $0.d.y })
                let madX = median(cands.map { abs($0.d.x - mx) }), madY = median(cands.map { abs($0.d.y - my) })
                let tolX = max(4 * madX, 4), tolY = max(4 * madY, 4)
                for c in cands where abs(c.d.x - mx) <= tolX && abs(c.d.y - my) <= tolY {
                    out.append((i: i, j: j, si: aPts[c.k], sj: c.p))
                }
            }
        }
        return out
    }

    // MARK: - Helpers

    private func scaleMat(_ s: Float) -> simd_float3x3 {
        simd_float3x3(SIMD3(s, 0, 0), SIMD3(0, s, 0), SIMD3(0, 0, 1))
    }

    /// Multiply a source texture's RGB in place by its exposure/WB gain (no-op at 1,1,1).
    private func applyGain(_ tex: MTLTexture, gain: SIMD3<Float>, ctx: MetalContext) {
        guard gain != SIMD3<Float>(1, 1, 1),
              let pipe = try? ctx.pipeline("scale_rgb"),
              let cmd = ctx.commandQueue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else { return }
        var g = gain
        enc.setTexture(tex, index: 0)
        enc.setBytes(&g, length: MemoryLayout<SIMD3<Float>>.stride, index: 0)
        ctx.dispatch2D(enc, pipeline: pipe, width: tex.width, height: tex.height)
        enc.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
    }

    /// Apply exposure compensation to a source texture before warping: a spatial gain MAP
    /// where one was estimated (flattens local tone/vignette so single-source seams vanish),
    /// else the scalar per-frame gain as a fallback.
    private func applyExposure(_ tex: MTLTexture, idx: Int, gains: [SIMD3<Float>],
                               gainMaps: [[Float]], gainGrid: Int, ctx: MetalContext) {
        if idx < gainMaps.count, gainMaps[idx].contains(where: { abs($0 - 1) > 1e-4 }) {
            applyGainMap(tex, map: gainMaps[idx], grid: gainGrid, ctx: ctx)
        } else if idx < gains.count {
            applyGain(tex, gain: gains[idx], ctx: ctx)
        }
    }

    /// CPU-backend twin of `applyExposure` — identical map-else-scalar routing,
    /// CPUCompute mirrors of the same kernels.
    private func applyExposureCPU(_ img: inout CPUCompute.Image, idx: Int, gains: [SIMD3<Float>],
                                  gainMaps: [[Float]], gainGrid: Int) {
        if idx < gainMaps.count, gainMaps[idx].contains(where: { abs($0 - 1) > 1e-4 }) {
            CPUCompute.applyGainMap(&img, map: gainMaps[idx], grid: gainGrid)
        } else if idx < gains.count {
            CPUCompute.applyGain(&img, gain: gains[idx])
        }
    }

    /// Multiply a source texture by a small `grid`×`grid` RGB gain map (bilinear), in place.
    private func applyGainMap(_ tex: MTLTexture, map: [Float], grid: Int, ctx: MetalContext) {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float,
                                                            width: grid, height: grid, mipmapped: false)
        desc.usage = .shaderRead
        guard map.count >= grid * grid * 3,
              let gainTex = ctx.device.makeTexture(descriptor: desc),
              let pipe = try? ctx.pipeline("scale_rgb_map"),
              let cmd = ctx.commandQueue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else { return }
        // Pack RGB map → RGBA32F (alpha unused) and upload.
        var rgba = [Float](repeating: 1, count: grid * grid * 4)
        for c in 0..<(grid * grid) {
            rgba[c * 4 + 0] = map[c * 3 + 0]
            rgba[c * 4 + 1] = map[c * 3 + 1]
            rgba[c * 4 + 2] = map[c * 3 + 2]
        }
        rgba.withUnsafeBytes { buf in
            gainTex.replace(region: MTLRegionMake2D(0, 0, grid, grid), mipmapLevel: 0,
                            withBytes: buf.baseAddress!, bytesPerRow: grid * 4 * MemoryLayout<Float>.size)
        }
        enc.setTexture(tex, index: 0)
        enc.setTexture(gainTex, index: 1)
        ctx.dispatch2D(enc, pipeline: pipe, width: tex.width, height: tex.height)
        enc.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
    }

    /// Drift-free image→reference homographies for a flat (planar) mosaic, built from
    /// the bundle-adjusted cameras: `H_i = K_ref · R_ref · R_iᵀ · K_i⁻¹`. The reference
    /// is the most CENTRAL view (minimizes edge stretch). Invalid frames get identity.
    /// Coordinates are in registration-image pixels, matching the chained homographies.
    static func absoluteHomographies(cameras: [CVBackend.CVCamera], valid: [Bool]) -> [simd_float3x3] {
        func K(_ c: CVBackend.CVCamera) -> simd_float3x3 {
            let fy = Float(c.focal * (c.aspect > 0 ? c.aspect : 1))
            return simd_float3x3(rows: [SIMD3(Float(c.focal), 0, Float(c.ppx)),
                                        SIMD3(0, fy, Float(c.ppy)),
                                        SIMD3(0, 0, 1)])
        }
        func Rm(_ c: CVBackend.CVCamera) -> simd_float3x3 {
            let r = c.R
            return simd_float3x3(rows: [SIMD3(Float(r[0]), Float(r[1]), Float(r[2])),
                                        SIMD3(Float(r[3]), Float(r[4]), Float(r[5])),
                                        SIMD3(Float(r[6]), Float(r[7]), Float(r[8]))])
        }
        let usable = cameras.indices.filter { valid[$0] && cameras[$0].valid && cameras[$0].focal > 0 && cameras[$0].R.count == 9 }
        guard !usable.isEmpty else { return cameras.map { _ in matrix_identity_float3x3 } }
        // Central reference = the view whose optical axis is closest to all the others.
        let axes: [Int: SIMD3<Double>] = Dictionary(uniqueKeysWithValues: usable.map { i in
            let v = SIMD3(cameras[i].R[2], cameras[i].R[5], cameras[i].R[8])
            let n = simd_length(v); return (i, n > 0 ? v / n : SIMD3(0, 0, 1))
        })
        let refI = usable.min { a, b in
            func worst(_ i: Int) -> Double { usable.map { acos(max(-1, min(1, simd_dot(axes[i]!, axes[$0]!)))) }.max() ?? 0 }
            return worst(a) < worst(b)
        }!
        let Kref = K(cameras[refI]), RrefT = Rm(cameras[refI]).transpose
        // OpenCV's projector maps a source pixel to a 3D ray as ray = R·K⁻¹·x, so the
        // image-i → reference-image homography is  K_ref · R_refᵀ · R_i · K_i⁻¹.
        return cameras.indices.map { i in
            guard usable.contains(i) else { return matrix_identity_float3x3 }
            return Kref * RrefT * Rm(cameras[i]) * K(cameras[i]).inverse
        }
    }

    /// Largest angle (radians) between any two cameras' optical axes — how wide the
    /// pan spreads.
    /// Median camera focal length (in registration-image pixels) derived from each frame's
    /// EXIF `FocalLengthIn35mmFilm`, used to seed the bundle adjuster so a few bad matches
    /// can't blow the focal estimate up. 0 when no frame carries the tag.
    static func exifFocalPriorPx(urls: [URL], regCGs: [CGImage]) -> Double {
        var focals: [Double] = []
        for (i, url) in urls.enumerated() where i < regCGs.count {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                  let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
                  let f35 = (exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber)?.doubleValue,
                  f35 > 0 else { continue }
            // 35mm-equiv focal references the 36mm long side of a full frame; map it to the
            // registration image's long side in pixels. (Seed only — the solve refines it.)
            let regLong = Double(max(regCGs[i].width, regCGs[i].height))
            focals.append(f35 * regLong / 36.0)
        }
        guard !focals.isEmpty else { return 0 }
        focals.sort()
        return focals[focals.count / 2]
    }

    static func maxViewAngle(_ cameras: [CVBackend.CVCamera]) -> Double {
        let axes: [SIMD3<Double>] = cameras.filter { $0.valid && $0.R.count == 9 }.map { c in
            // Optical axis = R · (0,0,1) → third column of the row-major R.
            let v = SIMD3(c.R[2], c.R[5], c.R[8])
            let n = simd_length(v)
            return n > 0 ? v / n : SIMD3(0, 0, 1)
        }
        guard axes.count > 1 else { return 0 }
        var maxAngle = 0.0
        for i in 0..<axes.count {
            for j in (i + 1)..<axes.count {
                maxAngle = max(maxAngle, acos(max(-1, min(1, simd_dot(axes[i], axes[j])))))
            }
        }
        return maxAngle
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
