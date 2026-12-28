import SwiftUI
import PhotosUI
import ImageIO
import PanoCore
import PanoCapture

/// Drives the Stitch screen: collect picked photos → run the engine → show the
/// panorama → save to Photos. `@MainActor` so all UI state stays on the main actor.
@MainActor
@Observable
final class StitchModel {

    enum Phase: Equatable {
        case idle
        case preparing
        case stitching(stage: String, fraction: Double)
        case done
        case failed(String)
        case cancelled
        /// Free tier: this month's panorama was already kept and these are different photos.
        /// Reached before the engine runs; `sourceURLs` holds the frames so a plan can pick up here.
        case locked
    }

    /// The running stitch, so the user can abort it. Cancelling restores the prior state
    /// and keeps the source frames so the stitch can be retried later.
    var stitchTask: Task<Void, Never>?
    func cancelStitch() { stitchTask?.cancel() }
    func retry(using engine: PanoEngine) {
        guard sourceURLs.count >= 2 else { phase = .idle; return }
        stitchTask = Task { await runStitch(urls: sourceURLs, using: engine, fallback: true) }
    }

    var phase: Phase = .idle

    // MARK: - Free tier (see PanoPlan)

    private let gate: PanoGate
    init(gate: PanoGate = .shared) { self.gate = gate }

    /// Which photos or video this work comes from. Set when a set comes in and kept through every
    /// re-render, so changing the projection or dropping a bad frame isn't a new panorama.
    private(set) var setID: String?
    /// False for an HDR exposure fuse, which is one photo and not limited.
    private var isPanorama = true
    /// Size the current panorama would have without the free tier's limit; nil if it has it already.
    private(set) var fullResultSize: CGSize?
    /// The result on screen is a panorama that would use up the free one. Save and Share wait for
    /// "Keep This Panorama".
    var needsKeep: Bool { isPanorama && gate.keepingUsesFree(setID) }
    /// Rendered under the free limit, and the limit has since gone.
    var canRenderFullSize: Bool { fullResultSize != nil && gate.isPro && canReproject }

    /// Use the free panorama on this one. False if it went to another set in the meantime.
    @discardableResult
    func keep() -> Bool {
        guard !needsQualityGate else { showQualityReport = true; return false }
        return gate.keep(setID)
    }

    /// Identify a fresh set and check it may be stitched, before any heavy work.
    private func admit(_ urls: [URL], identifiedBy files: [URL]? = nil) async -> Bool {
        let files = files ?? urls
        // A set that can't be read back still counts once; it just isn't recognised next time.
        setID = await Task.detached(priority: .userInitiated) { PanoSetID.make(for: files) }.value
            ?? "unreadable-\(UUID().uuidString)"
        isPanorama = true
        await PanoSuite.shared.settled()
        guard gate.canStitch(setID) else {
            sourceURLs = urls
            phase = .locked
            return false
        }
        return true
    }

    /// From the locked screen, once a plan is active.
    func stitchLocked(using engine: PanoEngine) {
        guard phase == .locked, sourceURLs.count >= 2, gate.canStitch(setID) else { return }
        phase = .preparing
        retry(using: engine)
    }

    /// Render the same frames again without the free limit.
    func renderFullSize(using engine: PanoEngine) async {
        guard canRenderFullSize else { return }
        preReprojectResult = resultURL.map { (url: $0, size: resultSize, projection: options.projection) }
        projectionCache.removeAll()
        phase = .preparing; didSave = false; resultImage = nil
        await runStitch(urls: sourceURLs, using: engine)
    }

    /// Seeded from the curated stitch defaults (Settings / Shortcuts
    /// Get-Setting/Set-Setting) — unchanged users get the long-standing
    /// spherical/rotational/16-bit/auto-crop defaults.
    var options = StitchDefaults.initialOptions()
    var pickerItems: [PhotosPickerItem] = []

    /// How the Stitch tab was told these frames were shot.
    ///
    /// Held apart from `options` deliberately. `options` is replaced wholesale by
    /// a guided capture — which knows its own geometry and says so — and an answer
    /// given on this screen must neither be carried off by that nor quietly
    /// inherited from it. It is folded into the options at the start of each run
    /// instead (`applyGeometryChoice`).
    var geometryChoice: GeometryChoice = .automatic

    /// Automatic, or the user overruling it.
    enum GeometryChoice: String, CaseIterable, Identifiable {
        case automatic, rotational, planar
        var id: String { rawValue }
        var label: String {
            switch self {
            case .automatic:  return String(localized: "Automatic")
            case .rotational: return String(localized: "Pivot")
            case .planar:     return String(localized: "Flat scan")
            }
        }
    }

    var resultURL: URL?
    var resultImage: PlatformImage?
    var resultSize: CGSize = .zero
    var extraResultURLs: [URL] = []   // additional detected panoramas
    var didSave = false
    /// The un-edited stitch, kept so edits can be reverted (even after applying) and
    /// projection changes can restore instantly.
    private(set) var originalResultURL: URL?
    /// Pixel size of `originalResultURL` — an edit (a quarter turn, a crop) changes the
    /// on-screen size, and Revert must put the original's back with its pixels.
    private var originalResultSize: CGSize = .zero
    var canRevert: Bool { originalResultURL != nil && originalResultURL != resultURL }
    /// Cache of each projection's rendered result (kept in tmp this session) so
    /// switching projection and back is instant instead of re-stitching. The measured
    /// quality rides along: a cached render must not be re-presented with another
    /// projection's verdict (or, worse, with none at all).
    private var projectionCache: [PanoProjection: CachedRender] = [:]
    private struct CachedRender {
        var url: URL
        var size: CGSize
        var fullSize: CGSize?
        var quality: StitchQuality?
        var placedIndices: [Int]
    }
    /// What was on screen before a reproject started, so aborting a projection change
    /// returns to that result instead of the "cancelled" screen (a fresh stitch has none).
    private var preReprojectResult: (url: URL, size: CGSize, projection: PanoProjection)? {
        didSet { if preReprojectResult != nil { preReprojectFullSize = fullResultSize } }
    }
    private var preReprojectFullSize: CGSize?
    /// Source frames of the last stitch, kept so the projection can be changed and
    /// re-rendered without re-importing the media.
    private(set) var sourceURLs: [URL] = []
    /// Per-frame capture directions (guided-capture grid), parallel to sourceURLs — lets
    /// registration match only nearby frames. nil for photo/video/Files imports.
    private var sourceDirections: [SIMD3<Float>]?
    /// Per-frame MEASURED camera state (rotation, intrinsics, gravity), parallel to
    /// sourceURLs. Strictly richer than `sourceDirections` — when present it is passed
    /// instead, and `StitchRequest.init` derives the directions from it.
    private var sourceCameras: [SourceCamera?]?
    /// HDR raw exposure layers (each parallel to sourceURLs) from a bracketed capture —
    /// stitched per layer and fused. nil for non-HDR sources.
    private var sourceLayers: [[URL]]?
    var canReproject: Bool { sourceURLs.count >= 2 && !isBusy }

    // MARK: - Measured quality (the save gate)

    /// Quality of the panorama currently on screen. `nil` = UNKNOWN (never "good").
    private(set) var quality: StitchQuality?
    /// Indices (into `sourceURLs`) the engine actually placed in this panorama.
    private(set) var placedFrameIndices: [Int] = []
    /// Set once the user has seen the quality report and chosen to keep the result.
    var qualityAcknowledged = false
    /// Drives the quality sheet. Auto-raised on a fair/poor result, and re-raised if the
    /// user tries to save or share without having acknowledged it.
    var showQualityReport = false

    var qualityVerdict: StitchQualityGate.Verdict { StitchQualityGate.verdict(for: quality) }
    /// True while a warned-about panorama has not yet been explicitly kept — Save and
    /// Share surface the report instead of writing the file.
    var needsQualityGate: Bool { qualityVerdict == .warn && !qualityAcknowledged }
    /// Some frames were dropped AND enough placed ones remain to re-stitch from.
    var canRestitchWithoutDroppedFrames: Bool {
        guard let quality, StitchQualityCopy.droppedFrameCount(in: quality.warnings) != nil else { return false }
        return placedFrameIndices.count >= 2 && placedFrameIndices.count < sourceURLs.count && !isBusy
    }

    private func adoptQuality(_ q: StitchQuality?, placed: [Int]) {
        quality = q
        placedFrameIndices = placed
        qualityAcknowledged = false
        showQualityReport = StitchQualityGate.verdict(for: q) == .warn
    }

    /// Re-stitch using only the frames the engine managed to place, dropping the ones it
    /// couldn't. `PanoResult.sourceImageIndices` is what makes this possible.
    func restitchWithPlacedFramesOnly(using engine: PanoEngine) async {
        let keep = placedFrameIndices.filter { $0 >= 0 && $0 < sourceURLs.count }
        guard keep.count >= 2, keep.count < sourceURLs.count else { return }
        sourceCameras = sourceCameras.map { cams in keep.map { cams.indices.contains($0) ? cams[$0] : nil } }
        sourceDirections = sourceDirections.map { dirs in keep.compactMap { dirs.indices.contains($0) ? dirs[$0] : nil } }
        sourceLayers = sourceLayers.map { layers in
            layers.map { layer in keep.compactMap { layer.indices.contains($0) ? layer[$0] : nil } }
        }
        let urls = keep.map { sourceURLs[$0] }
        projectionCache.removeAll()
        preReprojectResult = nil
        phase = .preparing; didSave = false; resultImage = nil
        await runStitch(urls: urls, using: engine)
    }

    private let workDir: URL = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PanoOwlWork", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    var isBusy: Bool {
        switch phase { case .preparing, .stitching: return true; default: return false }
    }

    var canStitch: Bool { pickerItems.count >= 2 && !isBusy }

    func reset() {
        stitchTask?.cancel()
        phase = .idle
        pickerItems = []
        resultURL = nil
        resultImage = nil
        didSave = false
        setID = nil; isPanorama = true; fullResultSize = nil
        adoptQuality(nil, placed: [])
    }

    /// Materialize the picked photos to disk and run the stitch.
    func stitch(using engine: PanoEngine) async {
        guard pickerItems.count >= 2 else { return }
        sourceDirections = nil; sourceCameras = nil; sourceLayers = nil
        applyGeometryChoice(assuming: .rotational)
        phase = .preparing; didSave = false; resultImage = nil
        do {
            let urls = try await loadFrames()
            guard await admit(urls) else { return }
            await runStitch(urls: urls, using: engine, fallback: true)
        } catch is CancellationError { phase = .cancelled }
        catch let error as PanoError { phase = .failed(error.description) }
        catch { phase = .failed(error.localizedDescription) }
    }

    /// Merge the selected photos as exposure brackets of one scene (HDR fusion).
    func fuseExposures(using engine: PanoEngine) async {
        guard pickerItems.count >= 2 else { return }
        phase = .preparing; didSave = false; resultImage = nil
        do {
            let urls = try await loadFrames()
            let outDir = workDir.appendingPathComponent("hdr-\(UUID().uuidString)", isDirectory: true)
            let result = try await engine.fuseExposures(urls.map { PanoSourceImage(url: $0) },
                                                        outputDirectory: outDir,
                                                        bitDepth: options.bitDepth)
            isPanorama = false; setID = nil; fullResultSize = nil
            sourceURLs = []   // or the result would offer to re-project an earlier panorama's frames
            _ = presentResult(url: result.outputURL,
                              size: CGSize(width: result.pixelWidth, height: result.pixelHeight),
                              markOriginal: true)
            adoptQuality(nil, placed: [])   // an exposure fuse isn't scored — unknown, not good
            phase = .done
        } catch is CancellationError { phase = .cancelled }
        catch let error as PanoError { phase = .failed(error.description) }
        catch { phase = .failed(error.localizedDescription) }
    }

    /// Show the loading state immediately when a video is picked (the system copies
    /// the file before we even get a URL, which can take a few seconds).
    func beginVideoImport() { phase = .preparing; didSave = false; resultImage = nil }
    func fail(_ message: String) { phase = .failed(message) }

    /// Extract clean keyframes from a video, then stitch them.
    func stitchFromVideo(_ url: URL, using engine: PanoEngine) async {
        sourceDirections = nil; sourceCameras = nil; sourceLayers = nil
        phase = .preparing; didSave = false; resultImage = nil
        // A handheld video is almost always a rotational pan — register with the
        // homography camera model so any projection (incl. planar) uses the
        // drift-free, bundle-adjusted geometry instead of an affine chain that
        // spreads the frames apart. "Almost always" is why it goes in as the
        // assumption rather than the answer.
        applyGeometryChoice(assuming: .rotational)
        do {
            let frameDir = workDir.appendingPathComponent("vframes-\(UUID().uuidString)", isDirectory: true)
            let urls = try await VideoFrameExtractor().extractFrames(from: url, into: frameDir)
            guard urls.count >= 2 else { phase = .failed("Couldn't find enough clean frames in that video."); return }
            // The video itself identifies the set: extracted frames aren't byte-for-byte repeatable.
            guard await admit(urls, identifiedBy: [url]) else { return }
            await runStitch(urls: urls, using: engine, fallback: true)
        } catch is CancellationError { phase = .cancelled }
        catch { phase = .failed("Video import failed: \(error.localizedDescription)") }
    }

    /// Stitch frames handed over from the ARKit capture flow — a pivot (rotational →
    /// spherical) pano. Runs immediately so the Stitch tab shows progress on arrival.
    /// `exposureLayers`: HDR raw bracket layers (each parallel to urls) — every layer is
    /// stitched with the same geometry and the canvases fused into a 16-bit output.
    func stitchFromCaptured(_ urls: [URL], directions: [SIMD3<Float>]? = nil,
                            cameras: [SourceCamera?]? = nil,
                            planar: Bool = false, exposureLayers: [[URL]]? = nil,
                            using engine: PanoEngine) async {
        guard urls.count >= 2 else { phase = .failed("Capture at least two frames."); return }
        // Measured cameras subsume the look-directions; keep the directions only as the
        // fallback for captures that predate them (or where ARKit gave us nothing).
        sourceCameras = (cameras?.count == urls.count) ? cameras : nil
        sourceDirections = (directions?.count == urls.count) ? directions : nil
        sourceLayers = (exposureLayers?.allSatisfy { $0.count == urls.count } == true) ? exposureLayers : nil
        // Capture sets tend to have moving subjects (people/pets) — deghost by default;
        // the result screen lets the user turn it back off. Planar capture → flat mosaic.
        options = planar ? StitchOptions(projection: .planar, geometry: .planar)
                         : StitchOptions(projection: .spherical, geometry: .rotational)
        // The capture mode was chosen before a single frame was taken and the guide
        // enforced it throughout, so this geometry is reported, not inferred. Nothing
        // the registration turns up should talk the engine out of it.
        options.autoGeometry = false
        options.deghost = true
        if sourceLayers != nil { options.bitDepth = .sixteen }   // HDR → preserve bit depth
        phase = .preparing; didSave = false; resultImage = nil
        // Let the just-paused AR capture session release its (large) camera buffers
        // before the stitch starts allocating, so the two don't peak together.
        try? await Task.sleep(nanoseconds: 700_000_000)
        guard await admit(urls) else { return }
        await runStitch(urls: urls, using: engine, fallback: true)
    }

    /// Stitch source media chosen from the **Files** app (not Photos). Accepts a set
    /// of images, or a single video. URLs are security-scoped, so we copy each into
    /// our work directory before the engine reads them.
    func stitchFromFiles(_ urls: [URL], using engine: PanoEngine) async {
        sourceDirections = nil; sourceCameras = nil; sourceLayers = nil
        let movieExts: Set<String> = ["mov", "mp4", "m4v", "avi", "qt"]
        let movies = urls.filter { movieExts.contains($0.pathExtension.lowercased()) }
        let images = urls.filter { !movieExts.contains($0.pathExtension.lowercased()) }

        // A single video → keyframe extraction path.
        if let movie = movies.first {
            phase = .preparing; didSave = false; resultImage = nil
            guard let copy = copyIntoWork(movie, ext: movie.pathExtension.isEmpty ? "mov" : movie.pathExtension) else {
                phase = .failed("Couldn't read that video file."); return
            }
            await stitchFromVideo(copy, using: engine)
            return
        }

        guard images.count >= 2 else {
            phase = .failed("Select at least two overlapping images (or one video)."); return
        }
        applyGeometryChoice(assuming: .rotational)
        phase = .preparing; didSave = false; resultImage = nil
        var copies: [URL] = []
        for url in images {
            guard let copy = copyIntoWork(url, ext: "img") else {
                phase = .failed("Couldn't read \(url.lastPathComponent)."); return
            }
            copies.append(copy)
        }
        guard await admit(copies) else { return }
        await runStitch(urls: copies, using: engine, fallback: true)
    }

    /// Fold the screen's answer into the options a run is about to use.
    ///
    /// `assumed` is where "automatic" starts from — a hint from the medium (a
    /// handheld video is a pan) that the engine is free to overturn once it has
    /// seen how the frames actually register. An explicit answer is not a hint,
    /// and the engine is told to leave it alone.
    private func applyGeometryChoice(assuming assumed: CaptureGeometry) {
        switch geometryChoice {
        case .automatic:
            options.geometry = assumed
            options.autoGeometry = true
        case .rotational:
            options.geometry = .rotational
            options.autoGeometry = false
        case .planar:
            options.geometry = .planar
            options.autoGeometry = false
        }
    }

    /// Copy a (possibly security-scoped) file into the work directory.
    private func copyIntoWork(_ url: URL, ext: String) -> URL? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dest = workDir.appendingPathComponent("src-\(UUID().uuidString).\(ext)")
        guard (try? data.write(to: dest)) != nil else { return nil }
        return dest
    }

    /// Re-render the *same* source frames with a different projection (the user
    /// picked the wrong one, or wants to compare planar vs. spherical) — no need to
    /// re-import the photos or video.
    func reproject(to projection: PanoProjection, using engine: PanoEngine) async {
        guard sourceURLs.count >= 2 else { return }
        // Remember the on-screen result so an abort can return to it.
        let restore = resultURL.map { (url: $0, size: resultSize, projection: options.projection) }
        // Instant if we already rendered this projection this session.
        if let cached = projectionCache[projection] {
            options.projection = projection
            if presentResult(url: cached.url, size: cached.size, markOriginal: true) {
                adoptQuality(cached.quality, placed: cached.placedIndices)
                fullResultSize = cached.fullSize
                phase = .done
            }
            return
        }
        preReprojectResult = restore
        options.projection = projection
        // Geometry is NOT reset here. It used to be forced back to `.rotational` on
        // the reasoning that the source was a pan — true of most sources, and false
        // of exactly the ones this mattered to: a flat scan that only registered at
        // all because the planar model was reached for lost it again the moment the
        // user tapped a projection chip, and got the doubled render back. What
        // `options.geometry` holds by now is the model that actually placed these
        // frames; changing which surface they are painted onto is no evidence about
        // how the camera moved. The engine still revises it if the solve comes out
        // weak (see `StitchOptions.autoGeometry`).
        phase = .preparing; didSave = false; resultImage = nil
        await runStitch(urls: sourceURLs, using: engine)
    }

    /// Re-stitch the same frames with deghosting toggled (from the result screen).
    func setDeghost(_ on: Bool, using engine: PanoEngine) async {
        guard sourceURLs.count >= 2, options.deghost != on else { return }
        options.deghost = on
        preReprojectResult = resultURL.map { (url: $0, size: resultSize, projection: options.projection) }
        projectionCache.removeAll()   // deghost changes the render → stale cache
        phase = .preparing; didSave = false; resultImage = nil
        await runStitch(urls: sourceURLs, using: engine)
    }

    private func runStitch(urls: [URL], using engine: PanoEngine, fallback: Bool = false) async {
        sourceURLs = urls
        if fallback { projectionCache.removeAll(); originalResultURL = nil; preReprojectResult = nil }   // fresh import
        // Try the chosen projection first; if `fallback` (initial photo/video import)
        // and it can't register or comes out empty, try the other projections before
        // giving up — a planar pan fails as spherical and vice-versa, so this stops
        // the spurious "couldn't stitch" on footage that just needed a different mode.
        var candidates = [options]
        if fallback {
            for opt in fallbackOptions()
            where !candidates.contains(where: { $0.projection == opt.projection && $0.geometry == opt.geometry }) {
                candidates.append(opt)
            }
        }

        var lastError: String?
        for opt in candidates {
            let outDir = workDir.appendingPathComponent("out-\(UUID().uuidString)", isDirectory: true)
            // Never both: `StitchRequest.init` derives the look-direction array from the
            // cameras when they're supplied, and the cameras additionally seed bundle
            // adjustment, undistort, and level the horizon from measured gravity.
            // The limit goes on the request only: `options` stays what the user chose.
            var requested = opt
            requested.maxOutputPixels = gate.maxOutputPixels
            let request = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                        options: requested, outputDirectory: outDir,
                                        sourceDirections: sourceCameras == nil ? sourceDirections : nil,
                                        sourceCameras: sourceCameras,
                                        exposureLayers: sourceLayers)
            do {
                #if DEBUG
                // UI tests: hold at the first stage until aborted, so Abort is deterministic.
                if UITestMode.has(.slowStitch) {
                    phase = .stitching(stage: "UI test hold", fraction: 0.25)
                    try await Task.sleep(for: .seconds(600))
                }
                #endif
                let results = try await engine.stitch(request) { [weak self] progress in
                    Task { @MainActor in
                        self?.phase = .stitching(stage: progress.detail ?? progress.stage.rawValue,
                                                 fraction: progress.fraction)
                    }
                }
                if let first = results.first,
                   presentResult(url: first.outputURL,
                                 size: CGSize(width: first.pixelWidth, height: first.pixelHeight),
                                 markOriginal: true) {
                    options = opt   // reflect the projection that actually worked
                    // Measured quality gates the save/share UI. `nil` here means the
                    // engine skipped scoring (single-frame pass-through) — UNKNOWN, and
                    // deliberately not laundered into "good" anywhere downstream.
                    adoptQuality(first.quality, placed: first.sourceImageIndices)
                    fullResultSize = first.isReduced
                        ? CGSize(width: first.fullPixelWidth, height: first.fullPixelHeight) : nil
                    projectionCache[opt.projection] = CachedRender(url: first.outputURL, size: resultSize,
                                                                   fullSize: fullResultSize,
                                                                   quality: first.quality,
                                                                   placedIndices: first.sourceImageIndices)
                    extraResultURLs = results.dropFirst().map(\.outputURL)
                    preReprojectResult = nil
                    phase = .done
                    return
                }
                lastError = "empty"
            } catch is CancellationError {
                // Aborted. If this was a projection change, restore the prior result;
                // otherwise show the Cancelled screen (sourceURLs kept so they can retry).
                if let prev = preReprojectResult {
                    options.projection = prev.projection
                    _ = presentResult(url: prev.url, size: prev.size, markOriginal: true)
                    fullResultSize = preReprojectFullSize
                    phase = .done
                } else {
                    phase = .cancelled
                }
                preReprojectResult = nil
                return
            } catch let error as PanoError { lastError = error.description }
            catch { lastError = error.localizedDescription }
        }

        phase = .failed(candidates.count > 1
            ? "Couldn't stitch this in any projection — the frames likely don't overlap enough. Use ~30% overlap and steadier motion (a slow pan, not a walk)."
            : (lastError ?? "Couldn't stitch."))
    }

    /// Alternative projection/geometry pairs to try when the first attempt fails.
    func fallbackOptions() -> [StitchOptions] {
        func variant(_ p: PanoProjection, _ g: CaptureGeometry) -> StitchOptions {
            var o = options
            o.projection = p
            // An explicit answer about how the set was shot is not a parameter to
            // sweep: only the surface varies, and the engine has already been told
            // not to second-guess the model either.
            o.geometry = options.autoGeometry ? g : options.geometry
            return o
        }
        // A planar (surface) capture must STAY planar — re-rendering a wall as a
        // cylinder is never what was shot. Only the registration model may vary.
        if options.projection == .planar, options.geometry == .planar {
            return [variant(.planar, .rotational)]
        }
        return [variant(.cylindrical, .rotational),
                variant(.planar, .planar),
                variant(.spherical, .rotational)]
    }

    /// Point the UI at a finished panorama file. Loads a **bounded** preview (the
    /// file itself can be gigapixel — never decode it whole for display) and keeps
    /// the full-res URL for export. Returns false if the panorama is empty/blank.
    @discardableResult
    private func presentResult(url: URL, size: CGSize, markOriginal: Bool = false) -> Bool {
        guard let cg = PlatformImage.downsampledCGImage(contentsOf: url, maxPixel: 4096) else {
            resultURL = url; resultSize = size; resultImage = nil
            return false
        }
        guard PlatformImage.opaqueFraction(of: cg) > 0.005 else { return false }
        resultURL = url
        resultSize = size
        didSave = false   // a newly-shown result (stitch/reproject/edit/revert) is unsaved
        if markOriginal {
            originalResultURL = url; originalResultSize = size   // pre-edit stitch, for Revert
            editResolutionNotice = nil   // an unedited render carries no edit's notice
        }
        #if os(iOS)
        resultImage = UIImage(cgImage: cg)
        #else
        resultImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
        return true
    }

    /// Non-nil when the last applied edit could NOT be done at the panorama's full
    /// resolution. The result screen surfaces it — a silent drop from 232 MP to 92 MP
    /// is precisely the loss this pipeline exists to eliminate.
    var editResolutionNotice: String?

    /// Replace the result with a corrected version at FULL resolution.
    ///
    /// `CorrectionRenderer` has already written the file — out of core, at a constant
    /// peak — so there is nothing canvas-sized to encode here. (The old path took a
    /// realised `PlatformImage` and PNG-encoded it on the spot, which is a whole extra
    /// full-canvas allocation on top of the one the render had just paid for.)
    func applyCorrected(_ applied: CorrectionModel.Applied) {
        editResolutionNotice = applied.reducedResolutionNotice
        if let url = applied.url {
            _ = presentResult(url: url, size: applied.size)   // keeps originalResultURL
            didSave = false
            return
        }
        // In-memory result (the reduced-resolution fallback, and the library path).
        guard let data = applied.image.pngRepresentation() else { return }
        let url = workDir.appendingPathComponent("corrected-\(UUID().uuidString).png")
        guard (try? data.write(to: url)) != nil else { phase = .failed("Couldn't save the edit."); return }
        _ = presentResult(url: url, size: applied.image.pixelSize)
        didSave = false
    }

    /// Rotate the finished panorama by 90° steps (top-down captures come out
    /// orientation-ambiguous — gravity is along the lens, so "up" can't be inferred).
    /// Re-renders the FULL-RES result to disk and re-presents it (re-saveable).
    func rotateResult(_ quarters: Int) {
        guard let url = resultURL,
              let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let rotated = Self.rotateCG(cg, quarters: quarters) else { return }
        let dest = workDir.appendingPathComponent("rotated-\(UUID().uuidString).png")
        #if os(iOS)
        guard let data = UIImage(cgImage: rotated).pngData() else { return }
        #else
        let rep = NSBitmapImageRep(cgImage: rotated)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        #endif
        guard (try? data.write(to: dest)) != nil else { return }
        _ = presentResult(url: dest, size: CGSize(width: rotated.width, height: rotated.height))
    }

    /// Rotate a CGImage by `quarters` × 90° clockwise (1 = 90° CW). Buffer is top-down.
    private static func rotateCG(_ cg: CGImage, quarters: Int) -> CGImage? {
        let q = ((quarters % 4) + 4) % 4
        if q == 0 { return cg }
        let w = cg.width, h = cg.height
        let swap = (q == 1 || q == 3)
        let ow = swap ? h : w, oh = swap ? w : h
        let bmp = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(data: nil, width: ow, height: oh, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bmp) else { return nil }
        ctx.interpolationQuality = .high
        ctx.translateBy(x: CGFloat(ow) / 2, y: CGFloat(oh) / 2)
        ctx.rotate(by: -CGFloat(q) * .pi / 2)
        ctx.translateBy(x: -CGFloat(w) / 2, y: -CGFloat(h) / 2)
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// Discard edits and go back to the original stitch — works even after applying.
    func revertToOriginal() {
        guard let url = originalResultURL else { return }
        _ = presentResult(url: url, size: originalResultSize)
        editResolutionNotice = nil   // the original is full resolution
        didSave = false
    }

    /// Write each picked item's data to a temp file the engine can read.
    private func loadFrames() async throws -> [URL] {
        var urls: [URL] = []
        for (i, item) in pickerItems.enumerated() {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                throw PanoError.io("Couldn't load photo \(i + 1).")
            }
            let url = workDir.appendingPathComponent("frame-\(UUID().uuidString).img")
            try data.write(to: url)
            urls.append(url)
        }
        return urls
    }

    /// Save the finished panorama to the user's photo library. Requests add-only
    /// authorization first (calling `performChanges` without it can terminate the
    /// app), and copies as data so Photos doesn't memory-map a gigapixel file.
    func saveToPhotos() async {
        guard let url = resultURL else { return }
        // Backstop for the UI gate: a warned-about panorama is never written to the
        // library until the user has seen why and chosen to keep it.
        guard !needsQualityGate else { showQualityReport = true; return }
        // Same for the free tier: the button isn't offered until the panorama is kept.
        guard !needsKeep else { return }
        #if DEBUG
        // UI tests never touch the real library — the save is recorded, not written.
        if UITestMode.isActive { UITestMode.recordPhotosSave(); didSave = true; return }
        #endif
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            phase = .failed("Photos access was denied. Enable it in Settings, or use “Save to Files” instead.")
            return
        }
        let urls = [url] + extraResultURLs
        do {
            try await addToPhotoLibrary(urls)   // nonisolated — avoids the main-actor trap
            didSave = true
        } catch {
            phase = .failed("Couldn't save to Photos: \(error.localizedDescription)")
        }
    }
}

#if DEBUG
extension StitchModel {
    /// UI-test mode: open the Stitch tab on a finished 2:1 spherical panorama
    /// (`-UITestScenario result` / `result-warn`). Seeds the model exactly as a real
    /// stitch would leave it — source frames kept for re-projection, the measured quality
    /// adopted (a fair verdict raises the report, as it does after a real stitch).
    func seedForUITest() {
        let warn = UITestMode.has(.resultWarn)
        guard warn || UITestMode.has(.result), phase == .idle, !UITestMode.resultSeedConsumed,
              let url = UITestMode.resultURL() else { return }
        UITestMode.resultSeedConsumed = true
        var opts = StitchOptions(projection: .spherical, geometry: .rotational, bitDepth: .eight)
        opts.autoCrop = true
        options = opts
        // `result-warn` reports one of three frames as dropped — the third "frame" is the
        // panorama itself, which shares nothing with the two overlapping halves.
        sourceURLs = UITestMode.frameURLs() + (warn ? [url] : [])
        setID = "uitest-result"
        projectionCache.removeAll()
        guard presentResult(url: url, size: CGSize(width: 1024, height: 512), markOriginal: true) else { return }
        adoptQuality(warn ? UITestMode.warnQuality : nil, placed: warn ? [0, 1] : [])
        projectionCache[.spherical] = CachedRender(url: url, size: resultSize, quality: quality,
                                                   placedIndices: placedFrameIndices)
        phase = .done
    }
}
#endif
