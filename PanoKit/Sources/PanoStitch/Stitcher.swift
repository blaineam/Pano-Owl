import Foundation
import simd
import Accelerate
import ImageIO
@preconcurrency import Metal
import PanoTypes
import PanoMetal
import PanoQuality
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

    /// Crash-surviving stage trace: appended to stitch-diag.log (see `diagURL`) so the last line
    /// reveals the stage reached before an OOM kill (pulled off-device after the fact — the
    /// live syslog drops too often to rely on). Also mirrored to os_log.
    /// On iOS the app's own Documents (pulled off the device); on the Mac (and so for unit tests and `swift test`, which run
    /// unsandboxed) the temporary directory, because there `.documentDirectory` is the person's real ~/Documents.
    static var diagURL: URL? {
        #if os(iOS)
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("stitch-diag.log")
        #else
        return FileManager.default.temporaryDirectory.appendingPathComponent("stitch-diag.log")
        #endif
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

    /// Canvas long side (px) at which reference-free quality is measured.
    /// Deliberately IDENTICAL to `seamCanvasLongSide` so scoring can consume the
    /// seam pass's mesh-baked warp maps and ownership masks verbatim — no second
    /// warp, no full-resolution pass, and `maskToMapScale` is exactly 1.
    static var qualityCanvasLongSide: Int { seamCanvasLongSide }

    /// Fraction of mesh correspondences withheld from the mesh fit, whose residual
    /// is the honest (unbiased) alignment number reported to the user. The mesh is
    /// FITTED to the other correspondences, so a residual measured at fitted points
    /// is optimistic by construction. Lowered automatically (never silently — see
    /// `heldOutPartition`) when a sparse set cannot spare the points.
    public var heldOutFraction: Double = 0.2

    /// Search registration for a single shared radial k1 when no frame supplies a
    /// measured lens profile. Safe to leave on only because `composeProjection`'s
    /// full-resolution camera rescale now carries k1/k2 through verbatim; dropping
    /// them would reintroduce the distortion at full res.
    public var estimateDistortion: Bool = true

    /// What the reference-free scoring pass cost in memory, recorded by whichever
    /// compose path ran. Instrumentation, not policy: `PanoOwlTests/MemoryBudgetTests`
    /// measures the whole-pipeline peak but lives in the app target, so this is how a
    /// package test can see the scoring pass's own contribution to it (and prove the
    /// buffers are released before the compose starts, which is what keeps the two
    /// peaks from stacking).
    struct QualityCost: Sendable {
        /// Peak footprint above the pre-scoring baseline, in bytes.
        var transientBytes = 0
        /// Footprint still above the baseline once scoring has released everything.
        var retainedBytes = 0
        /// Frames scored, and the luma bytes ONE frame occupies — the term that used
        /// to be multiplied by the frame count and held for the whole pass.
        var frameCount = 0
        var bytesPerFrameLuma = 0
    }
    /// Last stitch's scoring cost. Written once per compose; read by the package
    /// memory test. Not thread-safe by design — one stitch at a time.
    nonisolated(unsafe) static var lastQualityCost = QualityCost()

    /// Measured (ungraded) quality signals produced by a compose path. `run`
    /// completes these with the frame counts / projections and calls
    /// `PanoQuality.grade`.
    struct QualityPartial {
        var residual = PanoQuality.ResidualReport()
        var overlap = PanoQuality.OverlapReport()
        var seam = PanoQuality.SeamReport()
        var coverage: Double = 1
        /// Wall-clock spent measuring, in milliseconds (diagnostics only).
        var elapsedMs: Double = 0
    }

    /// Registration resolution cap (longest side, px). Small + bounded — only
    /// used for feature matching, never for the output pixels. Kept modest because
    /// registration holds every frame at once (peak ∝ frames × this²).
    public var registrationMaxLongSide: Int = 1200
    /// Per-frame full-res cap (Metal 2D texture limit is 16384). High so telephoto
    /// detail survives; the panorama itself is unbounded via tiling.
    public var fullFrameCap: Int = 12000
    /// Smallest longest-side `StitchOptions.maxOutputPixels` may decode source frames down to.
    /// A variable so tests can exercise the reduced decode with small images.
    var limitedSourceFloor: Int = 1200
    /// Absolute safety cap on the output canvas's longest side (px). Set very high so
    /// real multi-hundred-megapixel / gigapixel panoramas are allowed; it only trips
    /// on pathological geometry. The planar path additionally guards the canvas against
    /// the total source area (see `planarComposeScale`) to catch degenerate
    /// homographies without limiting legitimate large stitches.
    /// ~2 gigapixels at 2:1. The out-of-core compositor streams tiles to disk, so the
    /// canvas isn't memory-bound; this only stops pathological (degenerate-geometry)
    /// explosions. (Very large outputs are disk- and encode-bound on a phone.)
    public var maxCanvasLongSide: Int = 65536
    /// Output canvas long-side ceiling — deliberately still the full `maxCanvasLongSide`,
    /// i.e. NOT scaled by available memory.
    ///
    /// The original justification ("the canvas size no longer bounds RAM" because compose
    /// and encode both stream) was half right and half wrong, and the wrong half caused a
    /// jetsam. Right: nothing holds the canvas, so canvas AREA genuinely costs no RAM —
    /// tiles stream to the raw16 file and `StreamingTIFF` encodes strip-by-strip. Wrong:
    /// per-TILE cost was never bounded either, because a tile's command buffer pinned one
    /// full-resolution texture per overlapping frame. That term grows with capture
    /// DENSITY, not with canvas size, so shrinking the canvas would not have fixed it —
    /// and capping the canvas to make the symptom go away would have traded a crash for a
    /// permanent, silent resolution loss on exactly the careful high-overlap captures that
    /// deserve the most pixels.
    ///
    /// So the thing that scales with live available memory is `sourceResidencyBudget()`
    /// (per-tile residency) and `cacheBudget()` (the LRUs) — the terms that actually
    /// consume RAM. The canvas stays uncapped. A diverged registration still can't run
    /// away: the per-projection backstops (projection: canvas ≤ 8× the input pixels;
    /// planar: `planarComposeScale`'s stretch/scatter fails + 4× detail rescale) reject
    /// those before compositing.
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
    /// Stamped onto every `OutOfCoreCompositor.TileStat` this stitch emits.
    ///
    /// Test hook, never set in production. `tileStatsSink` is process-wide and Swift
    /// Testing runs suites concurrently, so a test that reads per-tile telemetry from a
    /// full `run(_:progress:)` has no way to tell its own tiles from a neighbouring
    /// suite's without one — which is exactly the false regression the `TileStat.tag`
    /// doc describes. The compositor already had the field; nothing plumbed it through
    /// the Stitcher, so every full-pipeline compose reported tag 0.
    var compositorStatsTag: Int = 0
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
            let focalPrior = Self.exifFocalPriorPx(urls: urls, regCGs: regCGs)
            func solve(_ geometry: CaptureGeometry) throws -> CVBackend.Registration {
                try CVBackend.register(cgImages: regCGs,
                                       model: CVBackend.cameraModel(for: geometry),
                                       matchConf: request.options.matchConfidence,
                                       directions: request.sourceDirections,
                                       focalPriorPx: focalPrior,
                                       // Capture-time camera state (rotations, focal, lens profile,
                                       // gravity). Pixel-valued fields are expressed in the frame's
                                       // `referenceSize` and rescaled to the registration image inside
                                       // `register`; k1/k2 are normalised and deliberately are not.
                                       sourceCameras: request.sourceCameras,
                                       // Detector/wave strategy stay on `.auto` — the two-stage
                                       // detector and the plausibility-based leveller pick better
                                       // than a fixed choice here could.
                                       estimateDistortion: estimateDistortion)
            }
            var reg = try solve(request.options.geometry)

            // The assumed model may simply be wrong about how the set was shot,
            // and that failure does not arrive as an error. RANSAC keeps whatever
            // correspondences fit the model it was handed and discards the rest,
            // so a flat subject the camera slid across — sheet music on a stand,
            // a wall, a page — registered as a pivot still *solves*: it comes out
            // thin, or doubled, or missing a frame, and every stage downstream
            // reads it as a panorama that simply looked like that. This is the
            // last point where both answers can still be had, so it is where the
            // question gets asked.
            //
            // Sets that are fine pay nothing: a solve that placed every frame at
            // a sane residual is taken at its word and the other model is never
            // tried. Only a solve already in trouble costs a second pass over the
            // (small, bounded) registration images.
            if request.options.autoGeometry, !Self.isDecisive(reg, frames: regCGs.count) {
                let other: CaptureGeometry =
                    request.options.geometry == .rotational ? .planar : .rotational
                Self.diag("STAGE geometry-retry: \(request.options.geometry) placed=\(reg.valid.filter { $0 }.count)/\(regCGs.count) residualPx=\(String(format: "%.2f", reg.residualPx)) → re-registering as \(other)")
                if let alternative = try? solve(other), Self.isBetter(alternative, than: reg) {
                    Self.diag("STAGE geometry-adopted: \(other) placed=\(alternative.valid.filter { $0 }.count)/\(regCGs.count) residualPx=\(String(format: "%.2f", alternative.residualPx))")
                    reg = alternative
                }
            }
            // Capture directions are corroboration only (see pano_cv_register): they
            // reinforce sparse feature edges during rescue but NEVER place a frame on
            // their own — a frame with no usable feature support stays out rather
            // than risk an AR-drift misplacement smearing good content.
            homographies = reg.homographies; validMask = reg.valid; registration = reg
        }
        let usedIdx = (0..<regCGs.count).filter { validMask[$0] }
        guard !usedIdx.isEmpty else { throw PanoError.needMoreImages }
        // A stitch that placed exactly ONE of several supplied frames is not a
        // panorama — it is a single-frame passthrough handed over with a Save
        // button, which is precisely the "ship something broken rather than
        // refuse" behaviour driving refunds. Refuse instead.
        //
        // The two legitimate one-frame paths are untouched: `regCGs.count == 1`
        // is the deliberate single-image passthrough (registration is skipped
        // entirely above), and multi-panorama grouping never routes a lone frame
        // here at all (`guard idxs.count >= 2` skips it before recursing).
        guard regCGs.count == 1 || usedIdx.count >= 2 else {
            Self.diag("STAGE register-done: placed \(usedIdx.count)/\(regCGs.count) frames → needMoreImages (a single placed frame is not a panorama)")
            throw PanoError.needMoreImages
        }
        Self.diag("STAGE register-done: used=\(usedIdx.count)/\(regCGs.count) hasCamGeo=\(registration?.hasCameraGeometry ?? false) dirs=\(request.sourceDirections != nil) fp=\(Self.footprintBytes() / 1_048_576)MB")
        if let reg = registration {
            Self.diag("STAGE register-detail: detector=\(reg.detectorUsed) wave=\(reg.waveModeUsed) k1=\(String(format: "%.5f", reg.estimatedK1)) residualPx=\(String(format: "%.2f", reg.residualPx)) pinholeResidualPx=\(String(format: "%.2f", reg.residualPxPinhole))")
        }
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
        // Decode each source ONCE into the work directory and map it back per tile,
        // instead of re-decoding it for every tile that overlaps it (98% of decodes on
        // the capture that overheated a phone). Gated on free disk; nil ⇒ the compose
        // paths keep decoding per visit. The work directory is removed above either way.
        let sourceScratch = Self.openSourceScratch(in: workDir, fullSizes: fullSizes)
        var compositor = OutOfCoreCompositor(compute: compute)
        compositor.statsTag = compositorStatsTag
        compositor.tileSize = compositorTileSize
        compositor.chunkSize = warpChunkSize
        compositor.sourceResidencyBytes = Self.sourceResidencyBudget()
        #if os(iOS)
        let constrainedTiles = true
        #else
        // Honour the memory override on desktop too, so replaying a device capture with
        // `PANO_AVAIL_MB` reproduces the device's TILE GEOMETRY as well as its budgets —
        // otherwise the replay composes 2048 tiles against a 1024-tile trace and the
        // per-tile numbers aren't comparable. Same "constrained" convention `cacheBudget`
        // and `fitsInMemory` already use.
        let constrainedTiles = Self.availMemoryOverrideMB != nil || getenv("PANO_AVAIL_MB") != nil
        #endif
        if constrainedTiles {
            // Tile size trades throughput for memory LINEARLY and does not change how the
            // per-tile working set scales with the number of overlapping frames — that is
            // `sourceResidencyBytes`' job (batched command buffers). This cap stays only
            // because the pyramid working textures themselves are ∝ tile², and 1024 is a
            // sane per-tile granularity on a phone.
            compositor.tileSize = min(compositor.tileSize, 1024)
            compositor.chunkSize = min(compositor.chunkSize, 1024)
        }

        let wantsProjection = request.options.projection == .spherical
                           || request.options.projection == .cylindrical

        // Planar mosaic: the chained pairwise homographies (cam.H) accumulate drift and
        // ghost. When the solve produced absolute per-frame transforms, rebuild each
        // frame's homography straight from those (drift-free, wave-corrected) — a flat
        // rectilinear pano that aligns as well as the spherical path, just projected
        // onto a plane instead of a sphere. Falls back to the chained homographies when
        // the solve produced nothing usable.
        //
        // `affine:` is not optional: the affine estimator's transforms run
        // reference→image and are not orthonormal, so the rotational formula reads
        // them backwards (see absoluteHomographies).
        var planarHomographies = homographies
        if let reg = registration, reg.hasAbsoluteTransforms {
            planarHomographies = Self.absoluteHomographies(cameras: reg.cameras, valid: validMask,
                                                           affine: reg.isAffine)
        }
        let outURL = Self.uniqueOutputURL(in: request.outputDirectory,
                                          ext: request.options.bitDepth == .sixteen ? "png" : "heic")

        var sphere: PanoExporter.SphereInfo?
        var canvasW = 0, canvasH = 0
        /// Size before `maxOutputPixels` reduced it; nil when nothing was reduced.
        var fullSize: (w: Int, h: Int)?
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
        var projResult: (w: Int, h: Int, sphere: PanoExporter.SphereInfo?, quality: QualityPartial,
                         fullSize: (w: Int, h: Int)?)?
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
                                                   autoCrop: request.options.autoCrop,
                                                   maxOutputPixels: request.options.maxOutputPixels,
                                                   gains: gains, gainMaps: gainMaps, gainGrid: gainGrid,
                                                   bitDepth: request.options.bitDepth, texBudget: budget,
                                                   mapBudget: min(budget, 200_000_000),   // warp maps are footprint-sized (big) — cache few
                                                   outURL: outURL, scratch: sourceScratch, report: report)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                projResult = nil   // projection failed for another reason → planar fallback below
            }
        }
        var actualProjection: PanoProjection = request.options.projection
        var qp = QualityPartial()
        if let r = projResult {
            canvasW = r.w; canvasH = r.h; sphere = r.sphere; qp = r.quality; fullSize = r.fullSize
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
                                      deghost: request.options.deghost, autoCrop: request.options.autoCrop,
                                      maxOutputPixels: request.options.maxOutputPixels,
                                      gains: gains, gainMaps: gainMaps, gainGrid: gainGrid,
                                      bitDepth: request.options.bitDepth, texBudget: budget, outURL: outURL,
                                      scratch: sourceScratch, report: report,
                                      regCGs: usedIdx.map { regCGs[$0] })
            canvasW = r.w; canvasH = r.h; qp = r.quality; fullSize = r.fullSize
        }

        guard canvasW > 0, canvasH > 0 else { throw PanoError.needMoreImages }
        // The compositor emits a streaming BigTIFF (.tiff sibling) when the canvas is too big
        // to encode in RAM; otherwise it wrote PNG/HEIC to outURL. Use whichever exists.
        let tiffURL = outURL.deletingPathExtension().appendingPathExtension("tiff")
        let finalURL = FileManager.default.fileExists(atPath: tiffURL.path) ? tiffURL : outURL
        // Skip metadata injection for the gigapixel TIFF path: even a metadata-only
        // rewrite goes through CGImageSource/Destination, which would re-realize the
        // whole image and defeat the streaming encoder. That path carries its GPano
        // XMP as a TIFF tag written inline instead.
        if finalURL == outURL {
            // GPS first, then GPano. Both are lossless metadata-only rewrites now, so
            // neither strips the other and the tests pin BOTH orders — but GPS stays
            // first because that is the order that was debugged. It did not used to be
            // lossless: injectGPS re-encoded through ImageIO, which cost a second lossy
            // HEIC generation on every geotagged panorama (measured 46.4 dB PSNR against
            // the pre-injection pixels) plus a canvas-proportional memory peak.
            if !request.geoTag.isEmpty { PanoExporter.injectGPS(request.geoTag, into: outURL) }
            if let sphere {
                try? PanoExporter.injectEquirectGPano(into: outURL, width: canvasW, height: canvasH,
                                                      sphere: sphere, heading: request.geoTag.headingDegrees)
            }
        }

        // Verdict. Every measured field comes from intermediates the pipeline already
        // built (seam-scale warp maps, ownership masks, registration-scale frames,
        // footprints) — `grade` turns them into the user-facing grade + warnings.
        // `nil` is reserved for the single-image passthrough, where there is no
        // alignment to measure and "unknown" is the honest answer.
        let quality: StitchQuality? = regCGs.count == 1 ? nil : PanoQuality.grade(
            StitchQuality(residualP50: qp.residual.p50,
                          residualP90: qp.residual.p90,
                          residualMax: qp.residual.max,
                          residualSampleCount: qp.residual.count,
                          overlapAgreementP10: qp.overlap.agreementP10,
                          overlapAgreementMedian: qp.overlap.agreementMedian,
                          ghostEnergy: qp.overlap.ghostEnergy,
                          seamStepP95: qp.seam.stepP95,
                          framesUsed: usedIdx.count, framesSupplied: regCGs.count,
                          coverage: qp.coverage,
                          projectionRequested: request.options.projection,
                          projectionActual: actualProjection))
        if let q = quality {
            Self.diag("STAGE quality: grade=\(q.grade.rawValue) heldOutResidual[p50=\(String(format: "%.1f", q.residualP50)) p90=\(String(format: "%.1f", q.residualP90)) max=\(String(format: "%.1f", q.residualMax)) n=\(q.residualSampleCount)] agreement[p10=\(String(format: "%.3f", q.overlapAgreementP10)) med=\(String(format: "%.3f", q.overlapAgreementMedian)) pairs=\(qp.overlap.pairCount)] ghost=\(String(format: "%.3f", q.ghostEnergy)) seamStepP95=\(String(format: "%.2f", q.seamStepP95)) coverage=\(String(format: "%.3f", q.coverage)) frames=\(q.framesUsed)/\(q.framesSupplied) proj=\(q.projectionRequested)→\(q.projectionActual) warnings=\(q.warnings.count) scoringMs=\(String(format: "%.1f", qp.elapsedMs))")
        }

        report(.export, 1.0, "Done")
        return [PanoResult(outputURL: finalURL, pixelWidth: canvasW, pixelHeight: canvasH,
                           bitDepth: request.options.bitDepth, projection: actualProjection,
                           sourceImageIndices: usedIdx, quality: quality, fullSize: fullSize)]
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

    /// Test hook: pin the source/map LRU budget.
    ///
    /// The floor in `cacheBudget()` is 150 MB, which comfortably holds every frame of
    /// any *synthetic* fixture — so a test built from small images gets a 100% cache
    /// hit rate and cannot observe the decode storm at all. Forcing the budget down to
    /// roughly one frame reproduces the DEVICE's regime (a 350 MB cache against 195 MB
    /// frames) at a size a test can afford. Same shape as `sourceResidencyOverrideBytes`.
    nonisolated(unsafe) static var cacheBudgetOverrideBytes: Int?

    /// Per-cache RAM budget for the streaming compositor — bounded by live available
    /// memory on device so the texture/map caches can't push the app into a jetsam.
    private func cacheBudget() -> Int {
        if let o = Self.cacheBudgetOverrideBytes { return o }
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

    /// Ceiling on the source/warp-map textures ONE output tile may hold live at once
    /// (`OutOfCoreCompositor.sourceResidencyBytes`).
    ///
    /// This is the term that used to be unbounded. A command buffer retains everything
    /// its encoders bind until it completes, so a tile that encoded all N overlapping
    /// frames in one buffer pinned N full-resolution source textures at the same
    /// instant — 2.1 GB at N = 11 on the 48.8 MP capture that jetsam-killed a 232 MP
    /// stitch. Batching the tile's source loop against this budget makes the per-tile
    /// peak O(budget) instead of O(overlap), so *capture density no longer feeds
    /// memory*.
    ///
    /// Scaled off LIVE available memory rather than a constant, because the thing it
    /// has to fit inside shrinks under memory pressure. 15% of headroom sits below the
    /// LRU cache's 12% + one source, and the floor guarantees at least one full-frame
    /// texture so a batch always makes progress (`SourceBatch.admit` admits one source
    /// unconditionally in any case). This bounds RESIDENCY only — it never caps the
    /// canvas, the tile size, or the output resolution.
    ///
    /// `sourceResidencyOverrideBytes` exists so a test can replay a real capture with
    /// the budget removed and measure what the pre-fix shape actually cost, instead of
    /// asserting against a number nobody has ever observed.
    nonisolated(unsafe) static var sourceResidencyOverrideBytes: Int?

    // MARK: - Decode-once source scratch

    /// How the decode-once scratch (`SourceScratch`) is chosen.
    ///  * `.auto` — enable when the free-space gate passes (production).
    ///  * `.disabled` — never; every source is decoded on every tile visit, the
    ///    behaviour before this existed and the fallback the gate selects.
    ///  * `.forced` — enable without consulting free space, so a test can compare the
    ///    two paths on a machine whose disk state it does not control.
    enum ScratchMode: Sendable { case auto, disabled, forced }

    /// Test hook only; production always runs `.auto`.
    nonisolated(unsafe) static var scratchMode: ScratchMode = .auto

    /// What one compose cost in source I/O.
    struct SourceStats: Sendable {
        /// Full-resolution decodes performed by this RUN (see `ImageIngest.fullDecodes`).
        var decodes: Int
        /// Frames written to the decode-once scratch; 0 when it was never enabled.
        var scratchFrames: Int
        /// Loads served by mapping the scratch instead of decoding.
        var scratchReuses: Int
        var scratchBytes: Int
        var scratchEnabled: Bool
    }

    /// Test hook: receives one `SourceStats` when a compose finishes. An INSTANCE
    /// property, not a static, so a test that measures decode counts is immune to the
    /// stitches other suites are running concurrently in the same process.
    var sourceStatsSink: (@Sendable (SourceStats) -> Void)?

    /// Process-wide twin of `sourceStatsSink`, for tests that stitch through
    /// `PanoEngine` and so never see the `Stitcher` instance. Carries the concurrency
    /// hazard the instance hook avoids — only safe for tests that run alone.
    nonisolated(unsafe) static var lastSourceStats: SourceStats?

    /// Emit the compose's source-I/O telemetry to the diag log and both hooks.
    private func reportSourceStats(ingest: ImageIngest, scratch: SourceScratch?) {
        let s = SourceStats(decodes: ingest.fullDecodes.count,
                            scratchFrames: scratch?.writes ?? 0,
                            scratchReuses: scratch?.reuses ?? 0,
                            scratchBytes: scratch?.bytesWritten ?? 0,
                            scratchEnabled: scratch != nil)
        Self.diag("STAGE source-scratch: decodes=\(s.decodes) "
                  + (scratch.map { "enabled \($0.summary)" } ?? "disabled (decode per tile visit)"))
        Self.lastSourceStats = s
        sourceStatsSink?(s)
    }

    /// Open the decode-once scratch for a run, honouring `scratchMode` and the
    /// free-space gate. Returns nil (→ decode per visit) when there isn't room.
    ///
    /// The gate matters: the scratch is ~3.1 GB for a 16-frame 48.8 MP capture, on top
    /// of the ~1.85 GB raw canvas the out-of-core path already streams, and running a
    /// device out of disk mid-stitch would lose the panorama outright — whereas
    /// falling back only costs the decode time this optimisation was saving.
    static func openSourceScratch(in dir: URL, fullSizes: [(w: Int, h: Int)]) -> SourceScratch? {
        guard scratchMode != .disabled else { return nil }
        let need = fullSizes.reduce(0) { $0 + $1.w * $1.h * 4 }
        let free = SourceScratch.availableDiskBytes(at: dir)
        let s = scratchMode == .forced
            ? SourceScratch.openUnchecked(in: dir)
            : SourceScratch.open(in: dir, expectedBytes: need)
        diag("STAGE source-scratch-gate: needMB=\(need / 1_048_576) "
             + "freeMB=\(free.map { String($0 / 1_048_576) } ?? "?") "
             + "reserveMB=\(SourceScratch.reserveBytes(forScratch: need) / 1_048_576) "
             + "enabled=\(s != nil)\(scratchMode == .forced ? " (forced)" : "")")
        return s
    }

    /// A scratch is pointless — and against the design — for an IN-MEMORY compose:
    /// that path exists precisely so a small pano writes nothing but its final image
    /// (see `inMemoryBudgetBytes` and the iOS disk-writes jetsam it dodges), and it is
    /// only chosen for canvases small enough that re-decoding costs little anyway.
    static func enabledScratch(_ s: SourceScratch?, inMemory: Bool) -> SourceScratch? {
        inMemory ? nil : s
    }

    static func sourceResidencyBudget() -> Int {
        if let o = sourceResidencyOverrideBytes { return o }
        var b = 512_000_000
        #if os(iOS)
        let constrained = true
        #else
        let constrained = availMemoryOverrideMB != nil
        #endif
        if constrained {
            let avail = availBytes()
            if avail > 0 { b = min(b, Int(Double(avail) * 0.15)) }
        }
        return max(200_000_000, b)
    }

    // MARK: - Planar compose (full-res homography, streamed)

    private func composePlanar(ingest: ImageIngest, compositor: inout OutOfCoreCompositor,
                               urls: [URL], homographies: [simd_float3x3],
                               fullSizes sourceSizes: [(w: Int, h: Int)],
                               fScales sourceFScales: [Double], deghost: Bool, autoCrop: Bool,
                               maxOutputPixels: Int? = nil, gains: [SIMD3<Float>],
                               gainMaps: [[Float]], gainGrid: Int, bitDepth: BitDepth, texBudget: Int, outURL: URL,
                               scratch: SourceScratch? = nil,
                               report: (StitchProgress.Stage, Double, String?) -> Void,
                               regCGs: [CGImage] = [])
        throws -> (w: Int, h: Int, quality: QualityPartial, fullSize: (w: Int, h: Int)?) {
        let exponent: Float = deghost ? 6 : 1
        // Decode sizes. Only an output limit changes them (see "OUTPUT LIMIT" below).
        var fullSizes = sourceSizes, fScales = sourceFScales, sourceCap = fullFrameCap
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
        var hInvs = fullH.map { $0.inverse }

        // AUTO-CROP — see the long note in `composeProjection`. Same treatment, and for
        // the same reason: `b.rects` are the BOUNDING BOXES of homography-warped quads,
        // so a rect-union mask over-reports coverage wherever a frame is rotated or
        // keystoned. The mask below inverse-maps each grid cell through `hInv` — exactly
        // the test `warp_accumulate_homography` applies per pixel — so it is the region
        // the compositor will really paint.
        func keptRect() -> (x: Int, y: Int, w: Int, h: Int) {
            guard autoCrop else { return (0, 0, b.w, b.h) }
            var crop = (x: 0, y: 0, w: b.w, h: b.h)
            let mask = AutoCrop.planarMask(hInv: hInvs, sizes: fullSizes,
                                           minX: b.minX, minY: b.minY, canvasW: b.w, canvasH: b.h)
            if let r = AutoCrop.rect(from: mask, canvasW: b.w, canvasH: b.h) { crop = r }
            Self.diag("STAGE auto-crop: \(b.w)x\(b.h) → \(crop.w)x\(crop.h) at (\(crop.x),\(crop.y)) maskCoverage \(String(format: "%.4f", mask.coverage()))→\(String(format: "%.4f", mask.coverage(in: crop)))")
            return crop
        }
        var crop = keptRect()
        // OUTPUT LIMIT — same as in `composeProjection`: the kept rect, not the bounding box, is
        // what the limit is about, so scale the whole canvas and crop again.
        var fullSize: (w: Int, h: Int)?
        if let limit = maxOutputPixels, limit > 0, crop.w * crop.h > limit {
            fullSize = (crop.w, crop.h)
            func rescale(_ f: Double) {
                fullH = fullH.map { scaleMat(Float(f)) * $0 }
                b = bbox(); hInvs = fullH.map { $0.inverse }; crop = keptRect()
            }
            var total = 1.0
            for _ in 0..<4 where crop.w * crop.h > limit {
                let f = OutputLimit.factor(width: crop.w, height: crop.h, limit: limit)
                total *= f
                rescale(f)
            }
            let long = fullSizes.map { max($0.w, $0.h) }.max() ?? 0
            if let cap = OutputLimit.sourceLongSide(current: long, scale: total, minimum: limitedSourceFloor) {
                let smaller = urls.compactMap { ingest.fullWorkingSize(url: $0, cap: cap) }
                if smaller.count == urls.count {
                    for i in fullH.indices {
                        // source px (new) → source px (old) → canvas
                        let ratio = Double(max(smaller[i].w, smaller[i].h)) / Double(max(fullSizes[i].w, fullSizes[i].h))
                        fullH[i] = fullH[i] * scaleMat(Float(1 / ratio))
                        fScales[i] *= ratio
                    }
                    fullSizes = smaller; sourceCap = cap
                    rescale(1)
                }
            }
            crop = OutputLimit.trim(crop, limit: limit)
            Self.diag("STAGE output-limit: \(fullSize!.w)x\(fullSize!.h) → \(crop.w)x\(crop.h) (limit \(limit / 1_000_000)MP, sources ≤\(sourceCap)px)")
        }
        let feather = Float(max(64, Double(fullSizes.map { max($0.w, $0.h) }.max() ?? 2000) * 0.05))
        let minX = b.minX + crop.x, minY = b.minY + crop.y
        let canvasW = crop.w, canvasH = crop.h
        // Clipped to the kept rect (tile selection only — see `composeProjection`).
        let rects = b.rects.map { c -> (x: Int, y: Int, w: Int, h: Int) in
            let x0 = Swift.max(0, c.x - minX), y0 = Swift.max(0, c.y - minY)
            let x1 = Swift.min(canvasW, c.x + c.w - minX), y1 = Swift.min(canvasH, c.y + c.h - minY)
            return (x0, y0, Swift.max(0, x1 - x0), Swift.max(0, y1 - y0))
        }
        compositor.inMemory = fitsInMemory(footprints: b.rects.map { (x: 0, y: 0, w: $0.w, h: $0.h) },
                                           canvasW: canvasW, canvasH: canvasH)
        let biggestFp = b.rects.map { $0.w * $0.h }.max() ?? 0
        let inMem = compositor.inMemory
        Self.diag("STAGE compose-planar: canvas=\(canvasW)x\(canvasH) cap=\(canvasCap) biggestFootprintMP=\(biggestFp / 1_000_000) inMemory=\(inMem) avail=\(Self.availMB())MB")

        let jobs = (0..<urls.count).map { i in
            OutOfCoreCompositor.WarpJob(footprint: rects[i], index: i, srcW: fullSizes[i].w, srcH: fullSizes[i].h,
                                        feather: feather, weightExponent: exponent, hInv: hInvs[i],
                                        canvasRefOrigin: SIMD2(Int32(minX), Int32(minY)))
        }
        // Quality: measured BEFORE the (long) compose so a cancellation mid-compose
        // costs nothing extra, and from the same geometry the compose is about to use.
        // The planar path has no cameras and no seam masks, so the metrics available
        // here are the dense photometric ones (which are exactly the unbiased ones)
        // plus coverage. Deliberately NO residual: the only correspondences are the
        // ones the homographies were fitted to, and there is no way to refit them
        // without those points — reporting a subset of a fitted residual would be
        // precisely the optimistic number this work exists to remove, so the field
        // stays at count 0 ("no honest residual available") and `grade` ignores it.
        var quality = QualityPartial()
        let qT0 = Date()
        let qFP0 = Self.footprintBytes()
        var qFPPeak = qFP0
        var qBytesPerFrame = 0
        quality.coverage = PanoQuality.coverage(footprints: rects, canvasW: canvasW, canvasH: canvasH)
        if regCGs.count == urls.count {
            // Measured on the UNCROPPED canvas, for the same reason the projection path
            // sizes its seam scale from it: auto-crop is a framing choice and must not
            // move an alignment number. These maps' resolution and extent both derive
            // from the canvas, so scoring the kept rect would report the crop.
            let fullRects = b.rects.map { (x: $0.x - b.minX, y: $0.y - b.minY, w: $0.w, h: $0.h) }
            let maps = Self.planarQualityMaps(fullH: fullH, rects: fullRects, regCGs: regCGs,
                                              fScales: fScales, minX: b.minX, minY: b.minY,
                                              canvasW: b.w, canvasH: b.h,
                                              longSide: Self.qualityCanvasLongSide)
            // Exposure-compensated and (past `qualityLumaBudgetBytes`) rebuilt per pair
            // rather than held — same contract as the projection path above.
            let luma = Self.qualityLumaProvider(regCGs: regCGs, gains: gains,
                                                gainMaps: gainMaps, gainGrid: gainGrid)
            qBytesPerFrame = luma.bytesPerFrame
            quality.overlap = PanoQuality.overlapAgreement(maps: maps, imageCount: regCGs.count,
                                                           image: luma.provider)
            qFPPeak = Swift.max(qFPPeak, Self.footprintBytes())
        }
        quality.elapsedMs = Date().timeIntervalSince(qT0) * 1000
        Self.lastQualityCost = QualityCost(transientBytes: Swift.max(0, qFPPeak - qFP0),
                                           retainedBytes: Swift.max(0, Self.footprintBytes() - qFP0),
                                           frameCount: regCGs.count,
                                           bytesPerFrameLuma: qBytesPerFrame)
        Self.diag("STAGE quality-planar: agreementP10=\(String(format: "%.3f", quality.overlap.agreementP10)) ghost=\(String(format: "%.3f", quality.overlap.ghostEnergy)) pairs=\(quality.overlap.pairCount) coverage=\(String(format: "%.3f", quality.coverage)) in \(String(format: "%.1f", quality.elapsedMs))ms")

        let scratch = Self.enabledScratch(scratch, inMemory: compositor.inMemory)
        let reloaded = compositor.reloadedSources(jobs: jobs, canvasW: canvasW, canvasH: canvasH,
                                                  bitDepth: bitDepth, encodeOutput: true,
                                                  textureBudget: texBudget, multiBand: multiBand)
        let loadSource = makeSourceLoader(compute: compositor.compute, ingest: ingest, urls: urls,
                                          gains: gains, gainMaps: gainMaps, gainGrid: gainGrid,
                                          scratch: scratch, reloaded: reloaded, sourceCap: sourceCap)
        defer { reportSourceStats(ingest: ingest, scratch: scratch) }
        report(.compose, 0.8, "Composing \(canvasW)×\(canvasH) (\(String(format: "%.0f", Double(canvasW) * Double(canvasH) / 1_000_000)) MP)")
        _ = try compositor.compositeStreaming(jobs: jobs, canvasW: canvasW, canvasH: canvasH, bitDepth: bitDepth,
                                              textureBudget: texBudget, mapBudget: 0, multiBand: multiBand, deghost: deghost, loadSource: loadSource,
                                              loadMap: nil, report: { f in report(.compose, 0.8 + 0.2 * f, "Blending \(Int(f * 100))%") },
                                              to: outURL)
        return (canvasW, canvasH, quality, fullSize)
    }

    // MARK: - Quality measurement helpers

    /// Registration-scale luminance (0…255) of a frame, in the same top-left-origin
    /// buffer convention the warp maps' source coordinates address.
    ///
    /// ROW ORDER IS LOAD-BEARING. `CVBackend.topLeftRGBA` — the buffer registration
    /// measures its correspondences in, and therefore the buffer the warp maps' source
    /// coordinates address — and `ImageIngest.decodeRGBA8` (the compositor's documented
    /// single source of truth for source pixels) both flip the CGContext before
    /// drawing. A plain `ctx.draw` produces the vertical MIRROR of that, so every
    /// quality sample reads the wrong row. It fails in a way that looks
    /// content-dependent rather than broken: a vertical flip commutes with an
    /// x-translation, so horizontally-panned pairs still scored ~0.88 while any pair
    /// separated vertically went negative. Measured against registration's own inlier
    /// correspondences (ground truth independent of the warp maps), the same 14 real
    /// frames correlate 0.4822 as drawn without the flip and 0.9539 with it; whole-
    /// panorama `agreementP10` moves −0.338 → +0.767.
    ///
    /// EXPOSURE. The compose multiplies every source by the per-block gain map (or the
    /// scalar per-frame gain) the pipeline solved before it writes a pixel, so scoring
    /// raw luma measures banding the user never sees — on the real Kitchen set the raw
    /// per-frame mean luma spans 117.3…164.9, a 48-luma auto-exposure swing that
    /// compensation removes. Pass the same `gains`/`gainMaps`/`gainGrid` the source
    /// loader gets and the returned luma is the luma the panorama will actually carry.
    /// Compensation is applied exactly as `applyGainMap`/`applyGain` apply it — in
    /// LINEAR light, re-encoded and rounded to the 8-bit store — because that round
    /// trip is not a no-op at the magnitudes involved.
    ///
    /// - Parameters:
    ///   - gain: scalar per-channel radiance gain, or `nil` for none.
    ///   - gainMap: `grid`×`grid`×3 spatial gain map (takes precedence over `gain`,
    ///     mirroring `applyExposure`'s map-else-scalar routing), or `nil` for none.
    ///   - gainGrid: side of `gainMap`'s square grid.
    static func lumaImage(_ cg: CGImage,
                          gain: SIMD3<Float>? = nil,
                          gainMap: [Float]? = nil,
                          gainGrid: Int = 0) -> PanoQuality.FrameImage {
        let w = cg.width, h = cg.height
        guard w > 1, h > 1 else { return PanoQuality.FrameImage(luma: [], width: 0, height: 0) }
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        rgba.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let n = w * h
        var luma = [Float](repeating: 0, count: n)
        // Which compensation applies — map first, then scalar, then none. Same routing
        // (and same all-ones short-circuit) as `applyExposure`, so a frame whose map
        // could not be estimated is scored raw here exactly as it is composed raw.
        var map: [Float]?
        if let m = gainMap, gainGrid > 0, m.count >= gainGrid * gainGrid * 3,
           m.prefix(gainGrid * gainGrid * 3).contains(where: { abs($0 - 1) > 1e-4 }) {
            map = m
        }
        var scalar: SIMD3<Float>?
        if map == nil, let g = gain, g != SIMD3<Float>(1, 1, 1) { scalar = g }

        rgba.withUnsafeBufferPointer { rp in
            guard let src = rp.baseAddress else { return }
            luma.withUnsafeMutableBufferPointer { lp in
                guard let dst = lp.baseAddress else { return }
                if map == nil && scalar == nil {
                    Self.lumaPlain(src, dst, n)
                } else {
                    Self.lumaCompensated(src, dst, w: w, h: h, map: map, scalar: scalar, grid: gainGrid)
                }
            }
        }
        return PanoQuality.FrameImage(luma: luma, width: w, height: h)
    }

    /// Pixels per pass of the two luma kernels below. The staging buffers are the
    /// scoring pass's largest transient, and the previous whole-image staging array
    /// was `4 × width × height` FLOATS — four times the size of the result it
    /// produced, and live simultaneously with every already-computed frame's luma.
    /// A fixed window gives vDSP identical (elementwise, therefore bit-identical)
    /// work for ~1 MB regardless of frame size.
    private static let lumaChunkPixels = 65_536

    /// Rec.601 luma, no compensation. vDSP rather than a scalar loop: the scalar
    /// version measured ~140 ms per 1.5 MP frame in a debug build — enough to
    /// dominate the whole scoring pass.
    private static func lumaPlain(_ src: UnsafePointer<UInt8>, _ dst: UnsafeMutablePointer<Float>, _ n: Int) {
        var f = [Float](repeating: 0, count: lumaChunkPixels * 4)
        var start = 0
        while start < n {
            let count = Swift.min(lumaChunkPixels, n - start)
            f.withUnsafeMutableBufferPointer { fp in
                let fb = fp.baseAddress!
                vDSP_vfltu8(src + start * 4, 1, fb, 1, vDSP_Length(count * 4))
                let out = dst + start
                var c: Float = 0.299
                vDSP_vsmul(fb, 4, &c, out, 1, vDSP_Length(count))
                c = 0.587
                vDSP_vsma(fb + 1, 4, &c, out, 1, out, 1, vDSP_Length(count))
                c = 0.114
                vDSP_vsma(fb + 2, 4, &c, out, 1, out, 1, vDSP_Length(count))
            }
            start += count
        }
    }

    /// sRGB → linear for all 256 byte values. The forward transfer only ever sees a
    /// byte, so it is a table rather than a `powf`; only the inverse needs real work.
    private static let srgbToLinear256: [Float] = (0..<256).map { CPUCompute.srgbToLinear(Float($0) / 255) }

    /// Rec.601 luma of the EXPOSURE-COMPENSATED frame: linearize, apply the gain,
    /// re-encode to sRGB and round to the 8-bit store — the sequence
    /// `CPUCompute.applyGainMap` / `applyGain` perform on the pixels the compositor
    /// warps — then combine into luma.
    ///
    /// Done as three `powf`s per pixel this costs ~475 ms per 0.8 MP frame in a debug
    /// build, which is more than every metric in the pass put together. Instead the
    /// whole chain (linearize → gain → re-encode → quantize → luma weight) is
    /// precomputed as a byte-indexed table, because a channel only ever has 256
    /// possible input values:
    ///
    ///  * SCALAR gain: three 256-entry tables, and the result is EXACT — `luma =
    ///    Tr[r] + Tg[g] + Tb[b]`, two adds per pixel.
    ///  * GAIN MAP: one such table triple per grid CELL, bilinearly blended per pixel
    ///    using the same normalized/clamped weights `applyGainMap` uses. Blending the
    ///    table outputs rather than the gains is not algebraically identical to
    ///    blending the gains first, but the transfer is smooth and neighbouring cells
    ///    differ by well under a percent, so the discrepancy is ~1e-5 luma — orders of
    ///    magnitude below the quantization already in the 8-bit source.
    ///
    /// The tables are built with one batched vForce call rather than 200k scalar
    /// `powf`s, so building them is cheaper than a single row of the naive loop.
    private static func lumaCompensated(_ src: UnsafePointer<UInt8>, _ dst: UnsafeMutablePointer<Float>,
                                        w: Int, h: Int, map: [Float]?, scalar: SIMD3<Float>?, grid: Int) {
        let n = w * h
        let cells = map == nil ? 1 : grid * grid
        // table[(cell * 3 + channel) * 256 + byte] = that channel's WEIGHTED
        // contribution to the compensated luma.
        var table = [Float](repeating: 0, count: cells * 3 * 256)
        let lumaWeight: [Float] = [0.299, 0.587, 0.114]
        srgbToLinear256.withUnsafeBufferPointer { lp in
            let lut = lp.baseAddress!
            table.withUnsafeMutableBufferPointer { tp in
                let t = tp.baseAddress!
                // Stage 1: linear radiance × gain, straight into the table's slots.
                if let m = map {
                    m.withUnsafeBufferPointer { gp in
                        guard let g = gp.baseAddress else { return }
                        for c in 0..<cells {
                            for ch in 0..<3 {
                                let gain = g[c * 3 + ch]
                                let base = (c * 3 + ch) * 256
                                for v in 0..<256 { t[base + v] = lut[v] * gain }
                            }
                        }
                    }
                } else {
                    let g = scalar ?? SIMD3<Float>(1, 1, 1)
                    for ch in 0..<3 {
                        let gain = g[ch], base = ch * 256
                        for v in 0..<256 { t[base + v] = lut[v] * gain }
                    }
                }
                // Stage 2: the inverse transfer, batched.
                var enc = [Float](repeating: 0, count: cells * 3 * 256)
                var exponent: Float = 1 / 2.4
                var count = Int32(cells * 3 * 256)
                enc.withUnsafeMutableBufferPointer { ep in
                    let e = ep.baseAddress!
                    vvpowsf(e, &exponent, t, &count)
                    for ch in 0..<3 {
                        let wgt = lumaWeight[ch]
                        for c in 0..<cells {
                            let base = (c * 3 + ch) * 256
                            for v in 0..<256 {
                                let x = t[base + v]
                                let s = x <= 0.0031308 ? x * 12.92 : 1.055 * e[base + v] - 0.055
                                t[base + v] = wgt * (Swift.min(Swift.max(s, 0), 1) * 255).rounded()
                            }
                        }
                    }
                }
            }
        }

        table.withUnsafeBufferPointer { tp in
            let t = tp.baseAddress!
            guard map != nil else {
                for k in 0..<n {
                    let p = k * 4
                    dst[k] = t[Int(src[p])] + t[256 + Int(src[p + 1])] + t[512 + Int(src[p + 2])]
                }
                return
            }
            // Per-column cell indices and weights: they depend only on x, so they are
            // computed once for the frame rather than once per pixel.
            var cx0 = [Int](repeating: 0, count: w), cx1 = [Int](repeating: 0, count: w)
            var wx = [Float](repeating: 0, count: w)
            for x in 0..<w {
                let fx = (Float(x) + 0.5) / Float(w) * Float(grid) - 0.5
                let f0 = fx.rounded(.down)
                let i0 = Swift.min(Swift.max(Int(f0), 0), grid - 1)
                cx0[x] = i0; cx1[x] = Swift.min(i0 + 1, grid - 1)
                wx[x] = Swift.min(Swift.max(fx - f0, 0), 1)
            }
            cx0.withUnsafeBufferPointer { x0p in
            cx1.withUnsafeBufferPointer { x1p in
            wx.withUnsafeBufferPointer { wxp in
                let x0 = x0p.baseAddress!, x1 = x1p.baseAddress!, tx = wxp.baseAddress!
                for y in 0..<h {
                    let fy = (Float(y) + 0.5) / Float(h) * Float(grid) - 0.5
                    let g0 = fy.rounded(.down)
                    let j0 = Swift.min(Swift.max(Int(g0), 0), grid - 1)
                    let j1 = Swift.min(j0 + 1, grid - 1)
                    let ty = Swift.min(Swift.max(fy - g0, 0), 1)
                    let rowTop = j0 * grid, rowBot = j1 * grid
                    let row = y * w
                    for x in 0..<w {
                        let p = (row + x) * 4
                        let r = Int(src[p]), gg = Int(src[p + 1]), bb = Int(src[p + 2])
                        let fx = tx[x]
                        let a = x0[x], b = x1[x]
                        let c00 = (rowTop + a) * 768, c10 = (rowTop + b) * 768
                        let c01 = (rowBot + a) * 768, c11 = (rowBot + b) * 768
                        let v00 = t[c00 + r] + t[c00 + 256 + gg] + t[c00 + 512 + bb]
                        let v10 = t[c10 + r] + t[c10 + 256 + gg] + t[c10 + 512 + bb]
                        let v01 = t[c01 + r] + t[c01 + 256 + gg] + t[c01 + 512 + bb]
                        let v11 = t[c11 + r] + t[c11 + 256 + gg] + t[c11 + 512 + bb]
                        let top = v00 + (v10 - v00) * fx
                        let bot = v01 + (v11 - v01) * fx
                        dst[row + x] = top + (bot - top) * ty
                    }
                }
            }}}
        }
    }

    /// Every frame's scoring luma, exposure-compensated exactly as the compose will
    /// compensate the pixels it writes — the same map-else-scalar routing
    /// `makeSourceLoader` applies, so the metrics measure the panorama the user gets
    /// rather than the frames as they came off the sensor.
    ///
    /// The compose paths do NOT call this: they go through `qualityLumaProvider`,
    /// which builds the same buffers but does not necessarily hold them all at once.
    /// This is the whole-set form, for callers (the calibration suite) that want the
    /// frames as an array.
    static func qualityLuma(regCGs: [CGImage], gains: [SIMD3<Float>],
                            gainMaps: [[Float]], gainGrid: Int) -> [PanoQuality.FrameImage] {
        (0..<regCGs.count).map { i in
            lumaImage(regCGs[i],
                      gain: i < gains.count ? gains[i] : nil,
                      gainMap: i < gainMaps.count ? gainMaps[i] : nil,
                      gainGrid: gainGrid)
        }
    }

    /// How much registration-scale luma the scoring pass may hold at once.
    ///
    /// Below this the frames are materialised up front (one decode each) and the
    /// scoring is a plain array walk. Above it the supplier keeps a bounded
    /// least-recently-used set of the same size and rebuilds the rest on demand, so
    /// the resident term never exceeds this number however many frames there are.
    ///
    /// The number is deliberately absolute rather than a fraction of available
    /// memory: the term it bounds is `frames × 4 × regW × regH`, which is the same
    /// on every device.
    ///
    /// WHY 48 AND NOT 16 MB. An LRU cannot rescue this access pattern below full
    /// residency. The pair walk scans `j = i+1…n−1` on every row, so a cache smaller
    /// than the scan misses on every entry it holds — the textbook sequential-scan
    /// pathology — and the miss count falls only when the cache can hold the whole
    /// scan. Measured on the real 14-frame capture (macOS, release, both geometry
    /// gates in place): 46 ms fully resident against 190 ms at a 16 MB budget, i.e.
    /// ~14 frame rebuilds against ~53. On device a rebuild costs far more than the
    /// 3.7 ms it costs here — the whole pass measured 8995 ms — so the same ratio is
    /// the difference between a shippable pass and an unshippable one.
    ///
    /// The cost is ~42 MB resident for a 14-frame 1200 px capture, transient and
    /// released before the compose (which is where the pipeline's peak actually is).
    /// The 16 MB figure this replaces dates from when `lumaImage` ALSO held a
    /// whole-image `4 × w × h` FLOAT staging array per frame; that is now a fixed
    /// ~1 MB chunk, so the term this bounds is a quarter of what it was when it
    /// pushed `PanoOwlTests/MemoryBudgetTests` over its cap. That test is worth
    /// re-checking on a large device stitch after this change.
    static let qualityLumaBudgetBytes = 48 * 1_048_576

    /// The scoring pass's frame supplier: N materialised buffers when they fit
    /// `qualityLumaBudgetBytes`, otherwise an LRU of as many as do fit.
    ///
    /// WHY AN LRU AND NOT A SINGLE SLOT. The pair walk holds the row frame and asks
    /// for each column frame in turn, so a one-entry memo serves the row frame and
    /// misses on every column — one rebuild per PAIR. On a real 13-frame device
    /// capture that is 78 rebuilds, and a rebuild is a full `CGImage` draw (the
    /// frames are image-source-backed, so the draw re-decodes): the whole scoring
    /// pass measured **8995 ms** on device. Two changes fix it together — this
    /// cache, and `PanoQuality`'s geometry gate, which now rejects the ~75% of pairs
    /// that share nothing but a bounding-box corner before asking for pixels at all.
    ///
    /// LRU rather than FIFO because it suits the walk exactly: consecutive rows ask
    /// for overlapping suffixes of the frame list, so the tail of one row is
    /// available to the next.
    ///
    /// Deterministic by construction — a cache changes only whether a frame is
    /// rebuilt, never what `lumaImage` produces from it — and
    /// `scoringDoesNotHoldEveryFramesLuma` asserts the two modes score identically.
    static func qualityLumaProvider(regCGs: [CGImage], gains: [SIMD3<Float>],
                                    gainMaps: [[Float]], gainGrid: Int,
                                    budgetBytes: Int = qualityLumaBudgetBytes)
        -> (provider: PanoQuality.FrameImageProvider, streamed: Bool, bytesPerFrame: Int) {
        let n = regCGs.count
        let perFrame = regCGs.map { $0.width * $0.height * MemoryLayout<Float>.size }.max() ?? 0
        func build(_ i: Int) -> PanoQuality.FrameImage {
            lumaImage(regCGs[i],
                      gain: i < gains.count ? gains[i] : nil,
                      gainMap: i < gainMaps.count ? gainMaps[i] : nil,
                      gainGrid: gainGrid)
        }
        if n * perFrame <= budgetBytes {
            let all = (0..<n).map(build)
            return ({ i in i >= 0 && i < all.count ? all[i] : nil }, false, perFrame)
        }
        // At least two: the pair walk needs the row frame and one column frame
        // resident at the same time, so a smaller cache would thrash on every access.
        let capacity = Swift.max(2, perFrame > 0 ? budgetBytes / perFrame : 2)
        final class LRU {
            let capacity: Int
            var order: [Int] = []                       // least-recently-used first
            var entries: [Int: PanoQuality.FrameImage] = [:]
            init(capacity: Int) { self.capacity = capacity }
            func value(_ i: Int, _ make: (Int) -> PanoQuality.FrameImage) -> PanoQuality.FrameImage {
                if let hit = entries[i] {
                    if let at = order.firstIndex(of: i) { order.remove(at: at); order.append(i) }
                    return hit
                }
                let img = make(i)
                entries[i] = img
                order.append(i)
                while order.count > capacity {
                    let evict = order.removeFirst()
                    entries[evict] = nil
                }
                return img
            }
        }
        let cache = LRU(capacity: capacity)
        return ({ i in
            guard i >= 0, i < n else { return nil }
            return cache.value(i, build)
        }, true, perFrame)
    }

    /// Ownership mask reconstructed from a frame's blend weight, for stitches that
    /// ran without the content-aware seam finder (deghost off — the default).
    ///
    /// Mirrors `warp_color_maps`' centrality ramp exactly: weight rises linearly from
    /// 0 at the source image border to 1 at half the short side in. The ratio is
    /// scale-invariant, so measuring it on registration-scale source coordinates gives
    /// the same field the full-resolution compose uses, and the frame whose weight is
    /// higher is the frame the high band visibly single-sources.
    static func centralityMask(map: PanoQuality.FrameMap, srcW: Int, srcH: Int) -> PanoQuality.OwnershipMask? {
        guard map.mapW > 0, map.mapH > 0, srcW > 1, srcH > 1 else { return nil }
        let denom = Float(max(1, min(srcW, srcH))) * 0.5
        let ex = Float(srcW - 1), ey = Float(srcH - 1)
        var bytes = [UInt8](repeating: 0, count: map.mapW * map.mapH)
        for k in 0..<(map.mapW * map.mapH) {
            let sx = map.xmap[k], sy = map.ymap[k]
            guard sx >= 0, sy >= 0, sx <= ex, sy <= ey else { continue }
            let dEdge = min(min(sx, ex - sx), min(sy, ey - sy))
            let w = min(max(dEdge / denom, 0), 1)
            // 1…255: 0 is reserved for "not covered", which `seamStep` needs in order
            // to tell the outside of the panorama from a zero-weight edge pixel.
            bytes[k] = UInt8(1 + Int((w * 254).rounded()))
        }
        return PanoQuality.OwnershipMask(bytes: bytes, width: map.mapW, height: map.mapH,
                                         x: map.cornerX, y: map.cornerY)
    }

    /// Per-frame warp maps for the PLANAR path, at a bounded quality canvas scale.
    ///
    /// The projection path gets these from the seam pass for free; planar has no
    /// cameras, so the map is rebuilt straight from the same inverse homography the
    /// compositor is about to use — evaluated on a ≤ `longSide` grid (a few hundred
    /// KB per frame), and emitting REGISTRATION-scale source coordinates so the
    /// registration-scale luma images can be sampled through it.
    static func planarQualityMaps(fullH: [simd_float3x3],
                                  rects: [(x: Int, y: Int, w: Int, h: Int)],
                                  regCGs: [CGImage], fScales: [Double],
                                  minX: Int, minY: Int, canvasW: Int, canvasH: Int,
                                  longSide: Int) -> [PanoQuality.FrameMap?] {
        let n = min(min(fullH.count, rects.count), regCGs.count)
        guard n > 0, canvasW > 0, canvasH > 0 else { return [] }
        let q = min(1.0, Double(longSide) / Double(max(canvasW, canvasH)))
        var out = [PanoQuality.FrameMap?](repeating: nil, count: n)
        for i in 0..<n {
            let r = rects[i]
            let cx0 = Int((Double(r.x) * q).rounded(.down))
            let cy0 = Int((Double(r.y) * q).rounded(.down))
            let mapW = max(1, Int((Double(r.x + r.w) * q).rounded(.up)) - cx0)
            let mapH = max(1, Int((Double(r.y + r.h) * q).rounded(.up)) - cy0)
            guard mapW * mapH <= 16_000_000 else { continue }
            let hInv = fullH[i].inverse
            let fs = Float(fScales.indices.contains(i) ? max(fScales[i], 1e-6) : 1)
            let rw = Float(regCGs[i].width - 1), rh = Float(regCGs[i].height - 1)
            var xmap = [Float](repeating: -1, count: mapW * mapH)
            var ymap = [Float](repeating: -1, count: mapW * mapH)
            for j in 0..<mapH {
                // Quality-canvas cell → full canvas px → the compositor's REF frame.
                let refY = Float(Double(cy0 + j) / q) + Float(minY)
                for k in 0..<mapW {
                    let refX = Float(Double(cx0 + k) / q) + Float(minX)
                    let v = hInv * SIMD3<Float>(refX, refY, 1)
                    guard v.z != 0 else { continue }
                    // Full-res source px → registration-scale source px.
                    let sx = v.x / v.z / fs, sy = v.y / v.z / fs
                    guard sx.isFinite, sy.isFinite, sx >= 0, sy >= 0, sx <= rw, sy <= rh else { continue }
                    xmap[j * mapW + k] = sx; ymap[j * mapW + k] = sy
                }
            }
            out[i] = PanoQuality.FrameMap(xmap: xmap, ymap: ymap, mapW: mapW, mapH: mapH,
                                          cornerX: cx0, cornerY: cy0)
        }
        return out
    }

    /// Which correspondences to withhold from the mesh fit.
    ///
    /// `PanoQuality.heldOutMask` gives a deterministic, spatially-spread partition,
    /// but the mesh solver only builds a frame's mesh once it has ≥ 8 constraints —
    /// so on a sparse set a naive 20% hold-out can push a frame below that and
    /// DELETE its mesh, degrading the very output it is supposed to be measuring.
    /// The fraction is therefore halved until no frame that would have got a mesh
    /// loses one; if even the smallest fraction cannot be afforded the hold-out is
    /// abandoned (residualSampleCount 0, i.e. "unknown" — never a fitted residual
    /// dressed up as an honest one). The caller logs whichever fraction was used.
    static func heldOutPartition(matches: [(i: Int, j: Int, si: SIMD2<Float>, sj: SIMD2<Float>)],
                                 frameCount: Int,
                                 fraction: Double) -> (mask: [Bool], fraction: Double) {
        let n = matches.count
        guard n > 0, fraction > 0, frameCount > 0 else {
            return ([Bool](repeating: false, count: n), 0)
        }
        var full = [Int](repeating: 0, count: frameCount)
        for m in matches {
            if m.i >= 0 && m.i < frameCount { full[m.i] += 1 }
            if m.j >= 0 && m.j < frameCount { full[m.j] += 1 }
        }
        // MeshWarp.buildMeshes: `for f in 0..<frameCount where constraints[f].count >= 8`.
        let meshMinimum = 8
        func costsAMesh(_ mask: [Bool]) -> Bool {
            var kept = [Int](repeating: 0, count: frameCount)
            for (k, m) in matches.enumerated() where !mask[k] {
                if m.i >= 0 && m.i < frameCount { kept[m.i] += 1 }
                if m.j >= 0 && m.j < frameCount { kept[m.j] += 1 }
            }
            for f in 0..<frameCount where full[f] >= meshMinimum && kept[f] < meshMinimum { return true }
            return false
        }
        var f = fraction
        while f >= 0.025 {
            let mask = PanoQuality.heldOutMask(count: n, fraction: f)
            if mask.contains(true) && !costsAMesh(mask) { return (mask, f) }
            f /= 2
        }
        return ([Bool](repeating: false, count: n), 0)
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
    ///
    /// With a `scratch`, the decode + gain pass happens **once per frame** instead of
    /// once per tile visit: the corrected pixels are copied out to a file and every
    /// later visit maps that file straight into the texture. See `SourceScratch` for
    /// why that is bit-identical, why it also lowers peak memory, and why it is
    /// optional. `scratch == nil` is exactly the original decode-per-visit path, and
    /// every failure inside the scratch falls back to it rather than failing a frame.
    private func makeSourceLoader(compute: OutOfCoreCompositor.Compute, ingest: ImageIngest, urls: [URL],
                                  gains: [SIMD3<Float>], gainMaps: [[Float]], gainGrid: Int,
                                  scratch: SourceScratch?, reloaded: Set<Int>, sourceCap cap: Int)
        -> (Int) -> (source: OutOfCoreCompositor.Source, width: Int, height: Int)? {
        // A scratch copy costs a whole frame of disk writes, so only frames that will be
        // read back get one. `reloaded` is the plan; a frame asked for twice despite it
        // is stored then, so a wrong plan costs one extra decode, not one per tile.
        var requested: Set<Int> = []
        func keep(_ idx: Int) -> SourceScratch? {
            let again = !requested.insert(idx).inserted
            return again || reloaded.contains(idx) ? scratch : nil
        }
        switch compute {
        case .metal(let ctx):
            return { idx in
                let url = urls[idx]
                if let scratch, let e = scratch.entry(for: url) {
                    if let tex = try? ingest.loadScratchTexture(url: e.url, width: e.width, height: e.height) {
                        scratch.noteReuse()
                        return (.metal(tex), e.width, e.height)
                    }
                    scratch.invalidate(source: url)   // truncated/vanished → decode it again
                }
                guard let f = try? ingest.loadFullTexture(url: url, cap: cap) else { return nil }
                self.applyExposure(f.texture, idx: idx, gains: gains, gainMaps: gainMaps, gainGrid: gainGrid, ctx: ctx)
                // Store AFTER the gain pass, so the scratch holds precisely the texture
                // the kernels are about to read — the gains are solved before the first
                // tile and nothing mutates a source between loads.
                keep(idx)?.store(source: url, width: f.width, height: f.height) { dest in
                    try ImageIngest.writeScratch(texture: f.texture, to: dest)
                }
                return (.metal(f.texture), f.width, f.height)
            }
        case .cpu:
            return { idx in
                let url = urls[idx]
                if let scratch, let e = scratch.entry(for: url) {
                    if let img = try? ingest.loadScratchCPU(url: e.url, width: e.width, height: e.height) {
                        scratch.noteReuse()
                        return (.cpu(img), img.width, img.height)
                    }
                    scratch.invalidate(source: url)
                }
                guard var img = try? ingest.loadFullCPU(url: url, cap: cap) else { return nil }
                self.applyExposureCPU(&img, idx: idx, gains: gains, gainMaps: gainMaps, gainGrid: gainGrid)
                keep(idx)?.store(source: url, width: img.width, height: img.height) { dest in
                    try ImageIngest.writeScratch(image: img, to: dest)
                }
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
                                   fullSizes sourceSizes: [(w: Int, h: Int)],
                                   fScale sourceFScale: Double, projection: PanoProjection, rawScale: Double,
                                   deghost: Bool, autoCrop: Bool, maxOutputPixels: Int? = nil,
                                   gains: [SIMD3<Float>], gainMaps: [[Float]], gainGrid: Int,
                                   bitDepth: BitDepth, texBudget: Int, mapBudget: Int, outURL: URL,
                                   scratch: SourceScratch? = nil,
                                   report: (StitchProgress.Stage, Double, String?) -> Void)
        throws -> (w: Int, h: Int, sphere: PanoExporter.SphereInfo?, quality: QualityPartial,
                   fullSize: (w: Int, h: Int)?)? {
        let exponent: Float = deghost ? 6 : 1
        // Decode sizes. Only an output limit changes them (see "OUTPUT LIMIT" below).
        var fullSizes = sourceSizes, fScale = sourceFScale, sourceCap = fullFrameCap
        // Rescaling a camera to full resolution scales the PIXEL-valued fields
        // (focal, principal point) and COPIES k1/k2 verbatim — they are Brown–Conrady
        // coefficients in NORMALISED coordinates, so multiplying them by fScale would
        // be a units error, and dropping them (as this did) silently reintroduces the
        // full barrel distortion at full resolution while registration believed it had
        // been removed.
        func camerasAtSourceScale() -> [CVBackend.CVCamera] {
            cameras.map { c in
                CVBackend.CVCamera(focal: c.focal * fScale, aspect: c.aspect,
                                   ppx: c.ppx * fScale, ppy: c.ppy * fScale, R: c.R, valid: c.valid,
                                   k1: c.k1, k2: c.k2)
            }
        }
        var fullCameras = camerasAtSourceScale()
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
            // Spelled out rather than a ternary: inferring an optional LABELLED tuple
            // through `?:` crashes the Swift 6.2 type checker (Xcode 27 beta).
            if valid.isEmpty { return nil }
            return (valid: valid, corners: corners)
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
        var fullMinX = cv.minX, fullMinY = cv.minY, fullCanvasW = cv.w, fullCanvasH = cv.h
        // Backstop (kept for safety): far larger than the inputs even after the rescale means
        // registration truly diverged — fail cleanly rather than composing a bogus canvas.
        if Double(fullCanvasW) * Double(fullCanvasH) > Double(inputPixels) * 8 { throw PanoError.needMoreImages }

        // AUTO-CROP. `StitchOptions.autoCrop` is applied HERE — as a restriction on the
        // canvas the tiles are cut from — and not by cropping the exported image, which
        // would mean realising a 100–360 MP canvas the whole compositor exists to avoid.
        // Folding it into the origin/extent before anything downstream reads them means
        // the seam bases, the warp-map corners, the GPano `SphereInfo` and the streaming
        // TIFF's XMP all describe the cropped image automatically, with no second
        // bookkeeping path to keep in sync.
        //
        // The mask is real warp validity at a ~512-cell grid (see `AutoCrop`), never the
        // footprint bounding boxes `PanoQuality.coverage` uses: on a curved projection a
        // frame's bbox covers the very corners its warp leaves blank, so a rect-union
        // mask says "already full" exactly where the empty wedges are.
        func keptRect() -> (x: Int, y: Int, w: Int, h: Int) {
            var crop = (x: 0, y: 0, w: fullCanvasW, h: fullCanvasH)
            guard autoCrop else { return crop }
            // A canvas spanning (nearly) the whole circumference closed the loop, so
            // narrowing it would break the horizontal wrap — `AutoCrop.rect` prefers a
            // full-width band in that case, falling back to a free rectangle only when
            // no completely-covered row exists (i.e. the "360" has a hole in it and is
            // not a closed sphere at all). Either way the GPano CroppedArea fields stay
            // truthful, because the crop moves `minX`/`minY` and `SphereInfo` reads them.
            //
            // Both warpers put u = scale·atan2(x, z), so a full turn is 2π·scale wide in
            // either projection and a cylindrical 360 wraps for the same reason.
            let sphereCircumference = 2 * Double.pi * scale
            let lockWidth = (projection == .spherical || projection == .cylindrical)
                && Double(fullCanvasW) >= 0.98 * sphereCircumference
            let mask = AutoCrop.projectionMask(cameras: b.valid.map { fullCameras[$0] },
                                               sizes: b.valid.map { fullSizes[$0] },
                                               projection: proj, composeScale: scale,
                                               minX: fullMinX, minY: fullMinY,
                                               canvasW: fullCanvasW, canvasH: fullCanvasH)
            if let mask, let r = AutoCrop.rect(from: mask, canvasW: fullCanvasW,
                                               canvasH: fullCanvasH, lockWidth: lockWidth) {
                crop = r
            }
            let before = mask?.coverage() ?? -1
            let after = mask?.coverage(in: crop) ?? -1
            Self.diag("STAGE auto-crop: \(fullCanvasW)x\(fullCanvasH) → \(crop.w)x\(crop.h) at (\(crop.x),\(crop.y)) lockWidth=\(lockWidth) (canvas spans \(String(format: "%.3f", Double(fullCanvasW) / sphereCircumference)) of a \(Int(sphereCircumference))px sphere) mask=\(mask == nil ? "none" : "ok") maskCoverage \(String(format: "%.4f", before))→\(String(format: "%.4f", after)) kept=\(String(format: "%.3f", Double(crop.w) * Double(crop.h) / (Double(fullCanvasW) * Double(fullCanvasH))))")
            return crop
        }
        var crop = keptRect()
        // OUTPUT LIMIT. Applied to what is KEPT, after auto-crop, by scaling the whole canvas and
        // cropping again: the bounding box can be twice the kept area, so limiting that instead
        // would hand back far fewer pixels than the limit promises. Everything downstream reads
        // `scale` and the crop, so the seams, the warp maps and the GPano fields follow by
        // themselves. Tried a few times because the crop is found again on a coarse grid at each
        // scale; `trim` then settles any last rows.
        var fullSize: (w: Int, h: Int)?
        if let limit = maxOutputPixels, limit > 0, crop.w * crop.h > limit {
            fullSize = (crop.w, crop.h)
            let before = scale
            func remeasure() -> Bool {
                guard let nb = boundsPass(scale) else { return false }
                b = nb; cv = canvas(nb.corners)
                fullMinX = cv.minX; fullMinY = cv.minY; fullCanvasW = cv.w; fullCanvasH = cv.h
                crop = keptRect()
                return true
            }
            for _ in 0..<4 where crop.w * crop.h > limit {
                scale *= OutputLimit.factor(width: crop.w, height: crop.h, limit: limit)
                guard remeasure() else { return nil }
            }
            // One `fScale` serves every camera, so only a set of same-sized frames can be decoded
            // smaller. A mixed set keeps its full-size decode.
            let longs = Set(fullSizes.map { max($0.w, $0.h) })
            if longs.count == 1, let long = longs.first,
               let cap = OutputLimit.sourceLongSide(current: long, scale: scale / before,
                                                    minimum: limitedSourceFloor) {
                let smaller = urls.compactMap { ingest.fullWorkingSize(url: $0, cap: cap) }
                if smaller.count == urls.count {
                    fullSizes = smaller; sourceCap = cap
                    fScale *= Double(cap) / Double(long)
                    fullCameras = camerasAtSourceScale()
                    guard remeasure() else { return nil }
                }
            }
            crop = OutputLimit.trim(crop, limit: limit)
            Self.diag("STAGE output-limit: \(fullSize!.w)x\(fullSize!.h) → \(crop.w)x\(crop.h) (limit \(limit / 1_000_000)MP, sources ≤\(sourceCap)px)")
        }
        let feather = Float(max(64, Double(fullSizes.map { max($0.w, $0.h) }.max() ?? 2000) * 0.05))
        let minX = fullMinX + crop.x, minY = fullMinY + crop.y
        let canvasW = crop.w, canvasH = crop.h
        // Footprints in CROPPED canvas coords, clipped to it. The compositor uses these
        // only to decide which sources a tile must load, so clipping is exact — a source
        // whose warp lands entirely outside the kept rect is simply never decoded.
        let rects = b.corners.map { c -> (x: Int, y: Int, w: Int, h: Int) in
            let x0 = Swift.max(0, c.x - minX), y0 = Swift.max(0, c.y - minY)
            let x1 = Swift.min(canvasW, c.x + c.w - minX), y1 = Swift.min(canvasH, c.y + c.h - minY)
            return (x0, y0, Swift.max(0, x1 - x0), Swift.max(0, y1 - y0))
        }
        // Residency is decided on the UNCLIPPED footprint sizes: a warped source costs
        // what it costs whether or not part of it falls outside the kept rect, so
        // clipping here would under-commit the budget.
        compositor.inMemory = fitsInMemory(footprints: b.corners.map { (x: 0, y: 0, w: $0.w, h: $0.h) },
                                           canvasW: canvasW, canvasH: canvasH)
        let biggestFpP = b.corners.map { $0.w * $0.h }.max() ?? 0
        let inMemP = compositor.inMemory
        Self.diag("STAGE compose-projection: canvas=\(canvasW)x\(canvasH) biggestFootprintMP=\(biggestFpP / 1_000_000) inMemory=\(inMemP) avail=\(Self.availMB())MB")

        // Content-aware seams (deghost only): computed at a small canvas scale with the
        // REG-scale images + cameras — warper canvas coordinates depend only on the
        // warper scale, so seam coords map onto the full canvas by a pure ratio. The
        // seam finder routes boundaries around content disagreement, so parallax-
        // misaligned close objects come from ONE frame instead of double-exposing.
        var seams = [OutOfCoreCompositor.SeamInfo?](repeating: nil, count: urls.count)
        var seamMatches: [(i: Int, j: Int, si: SIMD2<Float>, sj: SIMD2<Float>)] = []
        // The ownership masks, kept for quality scoring (`seamStep` needs them). They
        // live at the seam canvas scale, which is deliberately the same as the quality
        // scale — so no rescaling is needed between mask and map.
        var qualityMasks = [CVBackend.SeamMask?](repeating: nil, count: urls.count)
        /// Canvas-at-`scale` → seam-mask pixel ratio, hoisted so the residual telemetry
        /// below can ask WHERE a correspondence lands relative to the seam.
        var qualityMaskRatio: Float = 1
        if deghost, b.valid.count > 1, regCGs.count == urls.count {
            // Sized from the UNCROPPED canvas on purpose. Auto-crop is a framing choice; it
            // must not move a single blended pixel, and this scale feeds both the deghost
            // seam masks (which are part of the compose) and the quality scoring. Deriving
            // it from the kept rect made both follow the crop: on the public corpus that
            // alone moved `seamStepP95` +0.40 on `opencv-b` and `overlapAgreementP10` -0.02
            // on `budapest` with identical geometry and identical pixels — a gate failure
            // reporting nothing but the resampling of its own measurement.
            let seamS = scale * Double(Self.seamCanvasLongSide) / Double(max(fullCanvasW, fullCanvasH))
            let ratio = Float(seamS / scale)
            let masks = CVBackend.findSeams(cgImages: regCGs, cameras: cameras,
                                            projection: proj, scale: seamS)
            qualityMasks = masks
            qualityMaskRatio = ratio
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
        // HDR composes every exposure layer through the out-of-core path (it needs each
        // layer's raw file), so the scratch stays on for those even though `inMemory`
        // is still whatever the single-layer decision said.
        let scratch = Self.enabledScratch(scratch, inMemory: compositor.inMemory && exposureLayers == nil)
        defer { reportSourceStats(ingest: ingest, scratch: scratch) }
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
        var quality = QualityPartial()
        var qualityMs: Double = 0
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
                // HOLD-OUT. The mesh is fitted by least squares to whatever
                // correspondences it is given, so its residual AT those points is
                // optimistic by construction — a mesh dense enough to interpolate the
                // data can drive it arbitrarily low while the pixels either side of the
                // seam still shear. The held-out correspondences are removed from the
                // fit entirely (they are not in `fitMatches`, so they contribute no
                // constraint to any frame's grid) and are the only points the reported
                // residual is measured over.
                let heldT0 = Date()
                let (held, heldFraction) = Self.heldOutPartition(matches: meshMatches,
                                                                 frameCount: urls.count,
                                                                 fraction: heldOutFraction)
                var fitMatches = meshMatches
                var fitProjected = projPts
                if held.contains(true) {
                    fitMatches.removeAll(keepingCapacity: true)
                    fitProjected.removeAll(keepingCapacity: true)
                    for (k, m) in meshMatches.enumerated() where !held[k] {
                        fitMatches.append(m)
                        fitProjected.append(contentsOf: projPts[(k * 4)..<(k * 4 + 4)])
                    }
                }
                meshes = MeshWarp.buildMeshes(frameCount: urls.count, sizes: fullSizes,
                                              matches: fitMatches, fScale: fs,
                                              projected: fitProjected, fdStep: fdStep)
                // ── Dense residual alignment (opt-in) ───────────────────────────
                // Replaces the sparse control grid with a per-pixel field measured by
                // optical flow. The sparse grid cannot represent a displacement
                // discontinuity, and parallax puts one at every depth silhouette; a
                // field at `divisor` source px resolves the silhouette instead of
                // averaging across it. Behind an env flag so it can be A/B'd against
                // the shipping path on the same frames — four earlier attempts at this
                // problem looked like wins until measured against a fair baseline.
                if getenv("PANO_DENSE") != nil, regCGs.count == urls.count {
                    let div = getenv("PANO_DENSE_DIV").flatMap { Int(String(cString: $0)) } ?? 16
                    let hybrid = (getenv("PANO_DENSE").map { String(cString: $0) } ?? "") == "2"
                    let alpha = Float(getenv("PANO_DENSE_ALPHA").flatMap { Double(String(cString: $0)) } ?? 1.0)
                    let sparseMeshes = meshes   // keep the sparse solve for the hybrid blend
                    let t0 = Date()
                    // Same canvas scale the seam pass uses (declared below): flow is
                    // O(pixels) and the correction is smooth relative to the canvas, so
                    // measuring at full resolution would cost minutes for no accuracy.
                    // Measured at a MULTIPLE of the seam canvas: flow resolution is the
                    // accuracy limit here. At the seam scale (~1024 px long side) the
                    // 161 px of parallax this is meant to remove is only ~8 px, and the
                    // field is then upscaled ~19x — so every flow error is amplified by
                    // the same factor. Cost is O(pixels), hence tunable.
                    let dMul = getenv("PANO_DENSE_SCALE").flatMap { Double(String(cString: $0)) } ?? 1.0
                    let denseS = scale * Double(Self.seamCanvasLongSide) * max(0.25, dMul)
                               / Double(max(fullCanvasW, fullCanvasH))
                    let ff = CVBackend.denseAlign(cgImages: regCGs, cameras: cameras,
                                                  projection: proj, scale: denseS,
                                                  divisor: max(2, div))
                    var adopted = 0
                    for i in 0..<min(ff.count, urls.count) where ff[i].valid {
                        // The field was measured at REGISTRATION scale; the meshes that
                        // get baked are in FULL-res source px. Scale both the cell size
                        // and the displacements by 1/fScale — the same algebraic rescale
                        // buildMeshBakedRegMaps does in the other direction.
                        let f = ff[i]
                        // reg -> FULL res. buildMeshBakedRegMaps goes the other way by
                        // DIVIDING by fScale, so this must multiply. Getting the
                        // direction wrong is silent: the field still bakes, still
                        // improves dense agreement slightly, and simply under-corrects
                        // by fScale^2 — measured p50 0.52 px where the parallax it is
                        // meant to remove is 32-161 px.
                        let up = Float(fScale)
                        guard let m = MeshWarp.fromFlowField(fieldW: f.fieldW, fieldH: f.fieldH,
                                                             divisor: f.divisor,
                                                             dx: f.dx, dy: f.dy,
                                                             weight: f.weight) else { continue }
                        // Clamp AFTER the rescale. fromFlowField clamps in the units it
                        // was handed (reg px), so clamping there let maxDisplacement=96
                        // become 96*fScale once upscaled — measured max 645 src px, i.e.
                        // no effective bound at all on exactly the wild vectors the
                        // bound exists to stop.
                        var ux = m.dx.map { $0 * up }, uy = m.dy.map { $0 * up }
                        for k in 0..<ux.count {
                            let l = (ux[k] * ux[k] + uy[k] * uy[k]).squareRoot()
                            if l > MeshWarp.maxDisplacement {
                                let sc = MeshWarp.maxDisplacement / l
                                ux[k] *= sc; uy[k] *= sc
                            }
                        }
                        var fx = ux, fy = uy
                        // HYBRID (PANO_DENSE=2). The two estimators fail in opposite
                        // directions: the sparse mesh is RANSAC-verified and precise but
                        // cannot represent a discontinuity; dense flow represents the
                        // discontinuity but is noisy, and measured alone it lost on every
                        // metric (P90 19.3 -> 23.0). So keep the sparse field's LOW
                        // frequencies — the part it is demonstrably good at — and take
                        // from flow only the HIGH-frequency detail, which is precisely
                        // the depth-edge structure the coarse grid has no way to encode.
                        if hybrid, let sparse = sparseMeshes[i] {
                            let bw = max(1, Int((192.0 / Double(f.divisor)).rounded()))  // sparse cell in dense cells
                            var lowX = [Float](repeating: 0, count: ux.count)
                            var lowY = lowX
                            let W = m.gw, H = m.gh
                            for yi in 0..<H {
                                for xi in 0..<W {
                                    var ax: Float = 0, ay: Float = 0, c: Float = 0
                                    var dy2 = -bw
                                    while dy2 <= bw {
                                        var dx2 = -bw
                                        while dx2 <= bw {
                                            let nx = xi + dx2, ny = yi + dy2
                                            if nx >= 0, nx < W, ny >= 0, ny < H {
                                                ax += ux[ny * W + nx]; ay += uy[ny * W + nx]; c += 1
                                            }
                                            dx2 += 1
                                        }
                                        dy2 += 1
                                    }
                                    if c > 0 { lowX[yi * W + xi] = ax / c; lowY[yi * W + xi] = ay / c }
                                }
                            }
                            for yi in 0..<H {
                                for xi in 0..<W {
                                    let k = yi * W + xi
                                    let sx = (Float(xi) + 0.5) * m.cellW * up
                                    let sy = (Float(yi) + 0.5) * m.cellH * up
                                    let base = sparse.sample(sx, sy)
                                    // alpha scales how much flow detail is trusted.
                                    // 0 = pure sparse mesh, 1 = all of the measured
                                    // high-frequency term. At 1 the geometry improves
                                    // (held-out p90 19->18) while dense pixel agreement
                                    // gets WORSE (ghost 0.738->0.754), which is the
                                    // signature of injecting more detail than the flow
                                    // can actually support.
                                    fx[k] = base.x + alpha * (ux[k] - lowX[k])
                                    fy[k] = base.y + alpha * (uy[k] - lowY[k])
                                }
                            }
                        }
                        meshes[i] = MeshWarp.FrameMesh(gw: m.gw, gh: m.gh,
                                                       cellW: m.cellW * up, cellH: m.cellH * up,
                                                       dx: fx, dy: fy)
                        adopted += 1
                    }
                    // Report the magnitude actually baked, in FULL-RES source px. A
                    // field that measured correctly but got rescaled wrong is
                    // indistinguishable from "no parallax" in every downstream number,
                    // so state it rather than infer it.
                    var mags: [Float] = []
                    for i in 0..<urls.count {
                        guard let m = meshes[i] else { continue }
                        for k in 0..<m.dx.count {
                            mags.append((m.dx[k] * m.dx[k] + m.dy[k] * m.dy[k]).squareRoot())
                        }
                    }
                    mags.sort()
                    let q = { (f: Double) -> Float in mags.isEmpty ? 0 : mags[min(mags.count - 1, Int(Double(mags.count) * f))] }
                    Self.diag("STAGE dense: \(adopted)/\(urls.count) frames from flow "
                              + "(divisor \(div), \(String(format: "%.1f", -t0.timeIntervalSinceNow))s) "
                              + "baked |d| p50=\(String(format: "%.2f", q(0.5))) p90=\(String(format: "%.2f", q(0.9))) max=\(String(format: "%.2f", q(0.999))) src-px")
                }
                Self.diag("STAGE mesh: \(meshes.count)/\(urls.count) frames locally refined from \(matches.count) matches + \(seamMatches.count) seam constraints (fit on \(fitMatches.count)/\(meshMatches.count); \(held.filter { $0 }.count) held out at fraction \(String(format: "%.3f", heldFraction)))")
                // Alignment quality telemetry: canvas-px residual at every inlier match,
                // before the mesh and as the mesh predicts after correction. p50/p90/max
                // is the number to watch — visible seam shear starts around ~8 px.
                // `post` is the FITTED (biased) number, kept because it is the diagnostic
                // that tuned the solver; `held-out` is the honest one that reaches the user.
                var pre: [Float] = [], post: [Float] = [], heldOut: [Float] = []
                var inadmissible = 0
                /// Held-out residuals with WHERE they landed, so the band-restricted
                /// reading below can be measured against the same correspondences.
                var heldOutSites: [(r: Float, c: SIMD2<Float>, i: Int, j: Int)] = []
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
                    guard k < held.count, held[k] else { continue }
                    // Report over the correspondences the MESH was allowed to act on —
                    // the same admissibility test the fit used. A spurious "inlier"
                    // between two frames that barely overlap projects hundreds of canvas
                    // px apart; the mesh already refuses to bend geometry for it and the
                    // seam finder single-sources that content, so counting it as seam
                    // shear reports a defect nobody can see.
                    //
                    // This filter used to be justified by "real gross misalignment still
                    // lands, undimmed, in overlapAgreement / ghostEnergy, which are dense
                    // and cannot be filtered". That backstop NO LONGER REACHES THE USER:
                    // both metrics were demoted to informational because their clean and
                    // defective distributions overlap on real captures. Held-out residual
                    // is now the only geometric signal that grades, so anything filtered
                    // out here is invisible to the gate. Revisit if a misalignment class
                    // turns out to hide behind the admissibility test — the count is
                    // logged (`inadmissible`) precisely so that can be spotted.
                    if MeshWarp.halfDisplacement(residual: r, Jx: Jx, Jy: Jy) != nil {
                        heldOut.append(simd_length(corrected))
                        heldOutSites.append((r: simd_length(corrected), c: ci, i: m.i, j: m.j))
                    } else {
                        inadmissible += 1
                    }
                }
                func stats(_ v: [Float]) -> String {
                    guard !v.isEmpty else { return "none" }
                    let s = v.sorted()
                    return "p50=\(Int(s[s.count / 2])) p90=\(Int(s[s.count * 9 / 10])) max=\(Int(s.last!))"
                }
                // WHERE the misalignment lands decides whether anyone can see it.
                //
                // Held-out residual is sampled at feature correspondences spread across
                // the WHOLE overlap, but the output only ever shows one frame's pixels
                // except inside the blurred transition band around the seam. Outside
                // that band the compositor single-sources the content, so a 40 px
                // disagreement there is not a 40 px artifact — it is not visible at all.
                // The seam finder actively exploits this: it routes boundaries around
                // content that disagrees, which is why blend-band agreement measures
                // 0.81 against 0.71 across the whole overlap on the same captures.
                //
                // This is the same argument the admissibility filter above already
                // makes for un-alignable correspondences ("the seam finder single-
                // sources that content, so counting it as seam shear reports a defect
                // nobody can see") — it simply was never applied to the ADMISSIBLE
                // ones. Parallax the compositor successfully hid still grades as if it
                // were on screen, which is how a clean-looking panorama gets called a
                // failure.
                //
                // Band test mirrors `refineSeamMatches`: both frames must hold real
                // weight in the blurred ownership masks. MEASURED ONLY for now — the
                // gate still votes on the all-overlap number until the corpus says what
                // the band-restricted distribution actually looks like.
                var heldOutBand: [Float] = []
                if qualityMasks.contains(where: { $0 != nil }) {
                    for s in heldOutSites {
                        guard s.i < qualityMasks.count, s.j < qualityMasks.count,
                              let mi = qualityMasks[s.i], let mj = qualityMasks[s.j] else { continue }
                        let cx = Int((s.c.x * qualityMaskRatio).rounded())
                        let cy = Int((s.c.y * qualityMaskRatio).rounded())
                        let ix = cx - mi.x, iy = cy - mi.y
                        let jx = cx - mj.x, jy = cy - mj.y
                        guard ix >= 0, iy >= 0, ix < mi.width, iy < mi.height,
                              jx >= 0, jy >= 0, jx < mj.width, jy < mj.height else { continue }
                        let vi = Int(mi.bytes[iy * mi.width + ix])
                        let vj = Int(mj.bytes[jy * mj.width + jx])
                        guard vi >= 64, vj >= 64, vi + vj >= 160 else { continue }
                        heldOutBand.append(s.r)
                    }
                }
                let seamPost = post.count > matches.count ? Array(post[matches.count...]) : []
                let bandPct = heldOut.isEmpty ? 0 : heldOutBand.count * 100 / heldOut.count
                Self.diag("STAGE mesh-residuals: pre[\(stats(pre))] post[\(stats(post))] seam-post[\(stats(seamPost))] held-out[\(stats(heldOut))] px (\(inadmissible) held-out correspondences un-alignable, excluded); in-seam-band held-out[\(stats(heldOutBand))] n=\(heldOutBand.count)/\(heldOut.count) (\(bandPct)%)")

                quality.residual = PanoQuality.residualStats(heldOut)
                qualityMs += Date().timeIntervalSince(heldT0) * 1000
            }
        }

        // Seam pass 2 — recut on MESH-CORRECTED geometry. Pass 1's seams saw raw
        // camera warps, where a 40 px alignment error on a wall looks exactly like
        // 40 px of parallax on a chair (~2 px each at seam scale), so seams happily
        // cut through close objects. With the mesh baked into the seam-scale maps,
        // everything alignable IS aligned — the residual disagreement is pure
        // parallax, and the recut routes around it (whole chair from one frame).
        // Sized from the UNCROPPED canvas on purpose. Auto-crop is a framing choice; it
        // must not move a single blended pixel, and this scale feeds both the deghost
        // seam masks (which are part of the compose) and the quality scoring. Deriving
        // it from the kept rect made both follow the crop: on the public corpus that
        // alone moved `seamStepP95` +0.40 on `opencv-b` and `overlapAgreementP10` -0.02
        // on `budapest` with identical geometry and identical pixels — a gate failure
        // reporting nothing but the resampling of its own measurement.
        let seamS = scale * Double(Self.seamCanvasLongSide) / Double(max(fullCanvasW, fullCanvasH))
        /// Registration-scale warp maps at the seam/quality canvas scale, with each
        /// frame's alignment mesh baked in — i.e. the geometry the compose is about to
        /// produce, at 1/N of the resolution. Built at most once per stitch and shared
        /// by the seam recut and the quality scoring.
        var meshBakedRegMaps: [CVBackend.WarpMap]?
        func buildMeshBakedRegMaps() -> [CVBackend.WarpMap]? {
            if let m = meshBakedRegMaps { return m }
            guard regCGs.count == urls.count else { return nil }
            let regSizes = regCGs.map { (w: $0.width, h: $0.height) }
            guard var sMaps = try? CVBackend.buildWarpMaps(cameras: cameras, sizes: regSizes,
                                                           projection: proj, scale: seamS) else { return nil }
            let fs = Float(fScale)
            for i in 0..<sMaps.count where sMaps[i].valid {
                guard let mesh = meshes[i], fs > 0 else { continue }
                // Mesh displacements are full-res source px; these maps are reg-scale.
                // Rather than rescale per cell, rescale the MESH once (cells shrink by
                // fs, displacements shrink by fs — algebraically identical) and reuse
                // `FrameMesh.apply`, the hot-path baker with unsafe buffers.
                let regMesh = MeshWarp.FrameMesh(gw: mesh.gw, gh: mesh.gh,
                                                 cellW: mesh.cellW / fs, cellH: mesh.cellH / fs,
                                                 dx: mesh.dx.map { $0 / fs }, dy: mesh.dy.map { $0 / fs })
                var xm = sMaps[i].xmap, ym = sMaps[i].ymap
                sMaps[i].xmap = []; sMaps[i].ymap = []   // drop the second reference (COW)
                regMesh.apply(xmap: &xm, ymap: &ym)
                sMaps[i].xmap = xm; sMaps[i].ymap = ym
            }
            meshBakedRegMaps = sMaps
            return sMaps
        }
        if deghost, !meshes.isEmpty, regCGs.count == urls.count {
            let ratio = Float(seamS / scale)
            if let sMaps = buildMeshBakedRegMaps() {
                let masks2 = CVBackend.findSeamsRemap(cgImages: regCGs, maps: sMaps)
                var found2 = 0
                for i in 0..<urls.count {
                    guard let m = masks2[i] else { continue }
                    qualityMasks[i] = m
                    seams[i] = OutOfCoreCompositor.SeamInfo(
                        bytes: m.bytes, width: m.width, height: m.height,
                        base: SIMD2(Float(minX), Float(minY)) * ratio - SIMD2(Float(m.x), Float(m.y)),
                        ratio: ratio)
                    found2 += 1
                }
                if found2 > 0 { Self.diag("STAGE seams-2: \(found2)/\(urls.count) masks recut on mesh-corrected geometry") }
            }
        }

        // Reference-free quality on the FINAL geometry. Everything here rides on the
        // seam-scale mesh-baked maps + the registration-scale frames + the ownership
        // masks the pipeline already produced — no full-resolution pass. When deghost
        // built them, the maps are literally reused; otherwise this is the only place
        // that pays for them (one bounded ~1600 px warp).
        let qT0 = Date()
        let qFP0 = Self.footprintBytes()
        var qFPPeak = qFP0
        var qStreamed = false
        var qBytesPerFrame = 0
        quality.coverage = PanoQuality.coverage(footprints: rects, canvasW: canvasW, canvasH: canvasH)
        if regCGs.count == urls.count, let qMaps = buildMeshBakedRegMaps() {
            // Exposure-compensated, and fetched on demand when the whole set would not
            // fit `qualityLumaBudgetBytes` — see `qualityLumaProvider`.
            let luma = Self.qualityLumaProvider(regCGs: regCGs, gains: gains,
                                                gainMaps: gainMaps, gainGrid: gainGrid)
            qStreamed = luma.streamed; qBytesPerFrame = luma.bytesPerFrame
            let maps: [PanoQuality.FrameMap?] = qMaps.map { m in
                m.valid ? PanoQuality.FrameMap(xmap: m.xmap, ymap: m.ymap, mapW: m.mapW, mapH: m.mapH,
                                               cornerX: m.cornerX, cornerY: m.cornerY) : nil
            }
            // Masks and maps share the seam canvas scale by construction, so the
            // mask→map factor is exactly 1. With deghost off there is no seam finder
            // and hence no ownership mask — but the blend still HAS a seam: the high
            // band is near-winner-take-all on the centrality weight, so the visible
            // boundary is where two frames' weights cross. That weight is a pure
            // function of the map (`warp_color_maps`), so it is reconstructed rather
            // than leaving exposure banding unmeasured on the default path.
            let regSizes = regCGs.map { (w: $0.width, h: $0.height) }
            let oMasks: [PanoQuality.OwnershipMask?] = (0..<maps.count).map { i in
                if let m = qualityMasks[i] {
                    return PanoQuality.OwnershipMask(bytes: m.bytes, width: m.width, height: m.height,
                                                     x: m.x, y: m.y)
                }
                guard let map = maps[i], i < regSizes.count else { return nil }
                return Self.centralityMask(map: map, srcW: regSizes[i].w, srcH: regSizes[i].h)
            }
            // ONE pair walk for both dense metrics: two passes would double the frame
            // rebuilds on the streamed path for no change in the answer.
            //
            // PANO_QBLENDBAND=1 restricts the dense metrics to the compositor's blend
            // region instead of every cell the two maps share (see
            // `PanoQuality.overlapAgreement`). NOT the default: measured end to end on
            // the real 14-frame capture it leaves the default path unchanged
            // (agreementP10 0.686 → 0.693, ghost 0.862 → 0.851) but takes the DEGHOST
            // path's clean reading from 0.686 to 0.552, because `findSeamsRemap` routes
            // the cut around each disagreeing object — which puts the transition band
            // ON the object's edge, the locus of maximum residual disagreement rather
            // than the minimum. The switch stays so the measurement is reproducible on
            // a real stitch; `RealPanoramaCalibrationTests` holds the numbers.
            let blendBand = ProcessInfo.processInfo.environment["PANO_QBLENDBAND"] == "1"
            let scored = PanoQuality.score(maps: maps, masks: oMasks,
                                           imageCount: regCGs.count, image: luma.provider,
                                           maskToMapScale: 1, blendWeighted: blendBand)
            quality.overlap = scored.overlap
            quality.seam = scored.seam
            qFPPeak = Swift.max(qFPPeak, Self.footprintBytes())
            // PANO_QDEBUG=1 breaks the aggregate down per frame pair. The aggregate is a
            // p10/p90 over pairs, so "ghost = 0.20" can mean one ruined pair or a uniform
            // content-dependent floor — and telling those apart is the difference between
            // a real defect and a mis-set threshold.
            //
            // BOTH gates have to come off: `minSamples: 1` alone leaves
            // `minMutualCoverage` at its 0.20 default, which drops the very sliver pairs
            // this listing exists to show (and, on a set where nothing clears it, prints
            // nothing at all).
            if ProcessInfo.processInfo.environment["PANO_QDEBUG"] == "1" {
                for a in 0..<maps.count {
                    for bb in (a + 1)..<maps.count {
                        var sub = [PanoQuality.FrameMap?](repeating: nil, count: maps.count)
                        sub[a] = maps[a]; sub[bb] = maps[bb]
                        let r = PanoQuality.overlapAgreement(maps: sub, imageCount: regCGs.count,
                                                             image: luma.provider,
                                                             minSamples: 1, minMutualCoverage: 0)
                        print("QDEBUG pair \(a)-\(bb): pairs=\(r.pairCount) ncc=\(String(format: "%.4f", r.agreementMedian)) ghost=\(String(format: "%.4f", r.ghostEnergy))")
                    }
                }
            }
        }
        qualityMs += Date().timeIntervalSince(qT0) * 1000
        quality.elapsedMs = qualityMs
        meshBakedRegMaps = nil   // several MB per frame — do not carry into the compose
        Self.lastQualityCost = QualityCost(transientBytes: Swift.max(0, qFPPeak - qFP0),
                                           retainedBytes: Swift.max(0, Self.footprintBytes() - qFP0),
                                           frameCount: regCGs.count,
                                           bytesPerFrameLuma: qBytesPerFrame)
        Self.diag("STAGE quality-cost: +\((qFPPeak - qFP0) / 1_048_576)MB transient (luma \(regCGs.count)×\(qBytesPerFrame / 1_048_576)MB reg-scale, streamed=\(qStreamed) + seam-scale maps), released before compose")
        Self.diag("STAGE quality-projection: agreementP10=\(String(format: "%.3f", quality.overlap.agreementP10)) ghost=\(String(format: "%.3f", quality.overlap.ghostEnergy)) pairs=\(quality.overlap.pairCount) seamStepP95=\(String(format: "%.2f", quality.seam.stepP95)) n=\(quality.seam.sampleCount) coverage=\(String(format: "%.3f", quality.coverage)) heldOutN=\(quality.residual.count) in \(String(format: "%.1f", qualityMs))ms")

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
        // HDR layers compose out of core (the fuse needs each layer's raw file). Settle
        // that before the reload plan, whose tile walk depends on it.
        if (exposureLayers?.count ?? 0) >= 2 { compositor.inMemory = false }
        let reloaded = compositor.reloadedSources(jobs: jobs, canvasW: canvasW, canvasH: canvasH,
                                                  bitDepth: bitDepth, encodeOutput: (exposureLayers?.count ?? 0) < 2,
                                                  textureBudget: texBudget, multiBand: multiBand)
        let loadSource = makeSourceLoader(compute: compositor.compute, ingest: ingest, urls: urls,
                                          gains: gains, gainMaps: gainMaps, gainGrid: gainGrid,
                                          scratch: scratch, reloaded: reloaded, sourceCap: sourceCap)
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
            var layerRaws: [URL] = []
            for (li, layerURLs) in layers.enumerated() {
                let layerOut = outURL.deletingPathExtension().appendingPathExtension("layer\(li).heic")
                // Each layer is a different set of source files; keep only the current
                // layer's decoded frames on disk (see `SourceScratch.reset`).
                scratch?.reset()
                let loadLayerSource = makeSourceLoader(compute: compositor.compute, ingest: ingest, urls: layerURLs,
                                                       gains: gains, gainMaps: gainMaps, gainGrid: gainGrid,
                                                       scratch: scratch, reloaded: reloaded, sourceCap: sourceCap)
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
            try compositor.fuseAndEncode(layerURLs: layerRaws, width: canvasW, height: canvasH,
                                         layerRowBytes: OutOfCoreCompositor.scratchRowBytes(width: canvasW),
                                         to: outURL, bitDepth: bitDepth, xmpPacket: tiffXMP) { f in
                report(.compose, 0.95 + 0.04 * f, "Fusing HDR \(Int(f * 100))%")
            }
        } else {
            _ = try compositor.compositeStreaming(jobs: jobs, canvasW: canvasW, canvasH: canvasH, bitDepth: bitDepth,
                                                  textureBudget: texBudget, mapBudget: mapBudget, multiBand: multiBand, deghost: deghost,
                                                  xmpPacket: tiffXMP, loadSource: loadSource,
                                                  loadMap: loadMap, report: { f in report(.compose, 0.8 + 0.2 * f, "Blending \(Int(f * 100))%") },
                                                  to: outURL)
        }
        let sphere = projection == .spherical
            ? PanoExporter.SphereInfo(scale: scale, originX: minX, originY: minY) : nil
        return (canvasW, canvasH, sphere, quality, fullSize)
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

    /// Drift-free image→reference transforms for a flat (planar) mosaic, built from
    /// the bundle-adjusted cameras. Invalid frames get identity. Coordinates are in
    /// registration-image pixels, matching the chained homographies.
    ///
    /// TWO MODELS, TWO CONVENTIONS — see `CVBackend.Registration.isAffine`:
    ///
    /// * Rotational (`affine == false`): `R_i` is an orthonormal camera→world
    ///   rotation and `K_i` a real pinhole intrinsic, so
    ///   `H_i = K_ref · R_refᵀ · R_i · K_i⁻¹`. The reference is the most CENTRAL
    ///   view (minimises edge stretch), found from the optical axes.
    ///
    /// * Affine (`affine == true`): `R_i` is OpenCV's `AffineBasedEstimator` output —
    ///   a 2-D affine `reference→image_i` with K already the identity. The
    ///   image→reference transform is therefore its INVERSE, `H_i = A_i⁻¹`.
    ///   Not its transpose: an affine's translation column transposes into the
    ///   bottom row, which turns the map projective and sends the frame to a
    ///   completely unrelated place (this was the "planar composes uncorrelated
    ///   garbage at the right canvas size" bug). No re-referencing pass either:
    ///   the estimator already roots its spanning tree at the graph centre (that
    ///   frame's `A` is the identity), and an affine mosaic has no perspective
    ///   stretch for a different reference to minimise — changing it would only
    ///   apply a global similarity to the whole canvas.
    static func absoluteHomographies(cameras: [CVBackend.CVCamera], valid: [Bool],
                                     affine: Bool = false) -> [simd_float3x3] {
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
        if affine {
            return cameras.indices.map { i in
                guard usable.contains(i) else { return matrix_identity_float3x3 }
                let A = Rm(cameras[i])
                // A singular affine (a diverged solve) has no inverse; identity keeps
                // that frame stacked at the origin rather than emitting NaNs that
                // would poison the canvas bounding box for the whole set.
                let d = A.determinant
                guard d.isFinite, abs(d) > 1e-12 else { return matrix_identity_float3x3 }
                let inv = A.inverse
                guard inv[2][2] != 0, inv[2][2].isFinite else { return matrix_identity_float3x3 }
                let H = inv * (1 / inv[2][2])   // normalise so H[2][2] == 1
                let finite = (0..<3).allSatisfy { c in (0..<3).allSatisfy { r in H[c][r].isFinite } }
                return finite ? H : matrix_identity_float3x3
            }
        }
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

    /// A residual (mean symmetric reprojection error over the surviving
    /// correspondences, in registration pixels) past which a solve is not taken
    /// at its word, and the other camera model is tried for comparison.
    ///
    /// Deliberately loose, and honestly so: it is calibrated against sets that
    /// register *cleanly* — a three-frame flat scan measures 0.24 px under the
    /// rotational model and 0.26 px under the planar one, i.e. a set that agrees
    /// with itself lands an order of magnitude below this — and not against a
    /// known-bad set, which is the sample we do not have. Erring loose costs a
    /// second pass over small images on a set that did not need it. Erring tight
    /// would go on shipping the ghosted stitch this exists to catch.
    static let decisiveResidualPx = 3.0

    /// Whether a registration answers the question well enough to stop asking.
    ///
    /// Two ways to fall short, and they are different failures. Leaving frames
    /// out is the loud one — those frames are simply missing from the panorama.
    /// The quiet one is a solve that placed everything but had to stretch to do
    /// it, which is what a wrong model looks like from the inside.
    static func isDecisive(_ reg: CVBackend.Registration, frames: Int) -> Bool {
        guard reg.valid.filter({ $0 }).count == frames, reg.hasAbsoluteTransforms else {
            return false
        }
        // A residual of 0 means "not measured", not "perfect", and must not
        // condemn a solve that placed every frame.
        return reg.residualPx <= 0 || reg.residualPx <= decisiveResidualPx
    }

    /// Whether `candidate` is a better answer than `incumbent`.
    ///
    /// Placement first: a model that got every frame in beats one that got most
    /// of them in at a prettier error, because the frames it dropped are gone
    /// from the result. Only between solves that placed the same number does
    /// residual decide, and then only by a margin — registration is not bit-wise
    /// repeatable (the feature matcher carries per-thread RNG state), so
    /// swapping models on a hair's difference would make one set stitch two
    /// different ways on two consecutive runs.
    static func isBetter(_ candidate: CVBackend.Registration,
                         than incumbent: CVBackend.Registration) -> Bool {
        let placed = candidate.valid.filter { $0 }.count
        let wasPlaced = incumbent.valid.filter { $0 }.count
        if placed != wasPlaced { return placed > wasPlaced }
        guard candidate.hasAbsoluteTransforms else { return false }
        guard incumbent.hasAbsoluteTransforms else { return true }
        guard candidate.residualPx > 0, incumbent.residualPx > 0 else { return false }
        return candidate.residualPx < incumbent.residualPx * 0.8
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
                  f35 > 0, f35 <= 5_000 else { continue }   // EXIF is untrusted: NaN/inf/absurd values are not a prior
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

    /// A `Panorama-<epoch>` output path that is not already taken.
    ///
    /// The name used to be the raw second-resolution timestamp, which COLLIDES
    /// whenever two panoramas finish in the same second — and the multi-panorama
    /// split does that by construction: it runs each group back to back into the
    /// same `outputDirectory`, so the second panorama overwrote the first on disk
    /// and both `PanoResult`s pointed at one file (found by the multi-pano content
    /// assertion in `MultiPanoTests` — the dimension-only assertion it replaced
    /// could not see it, because each result still reported its OWN canvas size).
    /// A stitch queue running two jobs back to back hit the same collision.
    ///
    /// The `.tiff` sibling is checked too: the streaming compositor writes that
    /// instead of `outURL` when the canvas is too big to encode in RAM, so a name
    /// whose PNG/HEIC slot is free may still be taken.
    static func uniqueOutputURL(in dir: URL, ext: String) -> URL {
        let stamp = Int(Date().timeIntervalSince1970)
        let fm = FileManager.default
        for n in 0..<10_000 {
            let base = n == 0 ? "Panorama-\(stamp)" : "Panorama-\(stamp)-\(n)"
            let url = dir.appendingPathComponent("\(base).\(ext)")
            let tiff = dir.appendingPathComponent("\(base).tiff")
            if !fm.fileExists(atPath: url.path) && !fm.fileExists(atPath: tiff.path) { return url }
        }
        return dir.appendingPathComponent("Panorama-\(stamp)-\(UUID().uuidString).\(ext)")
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
