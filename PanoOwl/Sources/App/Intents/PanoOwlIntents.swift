import AppIntents
import Foundation
import UniformTypeIdentifiers
import PanoCore

// MARK: - Enums (mirroring PanoKit's real API)

/// Shortcuts-facing projection choice — exactly `PanoProjection`, no invented cases.
enum ProjectionOption: String, AppEnum {
    case spherical, cylindrical, planar

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Projection")
    static let caseDisplayRepresentations: [ProjectionOption: DisplayRepresentation] = [
        .spherical: DisplayRepresentation(title: "Spherical (360)",
                                          subtitle: "Equirectangular — full or partial 360"),
        .cylindrical: DisplayRepresentation(title: "Cylindrical",
                                            subtitle: "Wide sweep, straight verticals"),
        .planar: DisplayRepresentation(title: "Planar (flat)",
                                       subtitle: "Flat mosaic — walls, documents, artwork"),
    ]

    var projection: PanoProjection {
        switch self {
        case .spherical: return .spherical
        case .cylindrical: return .cylindrical
        case .planar: return .planar
        }
    }
}

extension ExportPresetOption: AppEnum {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Export Preset")
    static let caseDisplayRepresentations: [ExportPresetOption: DisplayRepresentation] = [
        .standard: DisplayRepresentation(title: "Standard",
                                         subtitle: "8-bit HEIC — smallest files"),
        .tenBit: DisplayRepresentation(title: "10-bit",
                                       subtitle: "10-bit HEIF — wide-gamut middle ground"),
        .maximum: DisplayRepresentation(title: "Maximum",
                                        subtitle: "16-bit PNG — preserves RAW/HDR depth"),
    ]
}

// MARK: - Stitch Panorama

/// Stitch overlapping photos into a panorama, straight from Shortcuts — the same
/// PanoKit engine the Stitch tab uses.
///
/// Design history (2026-06-12, builds 129→132):
///   - build 130: FOREGROUND hop — iOS kills GPU work in the
///     background-launched app process a Shortcuts run uses, so the intent
///     hopped forward via `continueInForeground` before any engine work.
///   - build 131: CONTINUED-PROCESSING handoff — Shortcuts won't wait out a
///     multi-minute `perform()`, so big jobs submitted an iOS 26
///     `BGContinuedProcessingTask` after the hop.
///   - build 132/133: TRUE BACKGROUND attempt — read the SDK header note
///     ("on behalf of the currently foregrounded app") as permission for the
///     background-launched intent process to submit directly. Device QA
///     falsified it: the scheduler daemon checks that the SUBMITTING app is
///     foregrounded and rejects otherwise ("Foregrounded apps (…) don't
///     include expected identifier"), sometimes silently — submit() returns,
///     the launch handler never fires (Apple forums 807370/801126).
///   - build 134: HOP-FIRST — background invocations hop forward via
///     `continueInForeground`, THEN follow the foreground split: small
///     inline (file returned to Shortcuts), big → submit the continued task
///     from the now-foregrounded app (system pill, prompt return, panorama
///     to Photos + Files + notification). The GPU resource is requested
///     whenever `BGTaskScheduler.supportedResources` allows; a watchdog in
///     the runner converts silent daemon rejections into the bounded inline
///     fallback.
///   - build 135 (current): CPU COMPUTE BACKEND — the engine's composite
///     pipeline runs on CPU when the task got no GPU grant (every iPhone),
///     so the continued stitch survives the user leaving the app. And small
///     BACKGROUND invocations now stitch inline on CPU right in the
///     background-launched process — no hop, no app opening (build 129 only
///     ruled out *Metal* there); only big jobs still hop (a background
///     intent's runtime budget can't fit them). `ContinuedStitchPolicy`
///     (PanoCore) owns the routing/recovery decisions; `ContinuedStitchRunner`
///     is the glue.
struct StitchPanoramaIntent: AppIntent, ProgressReportingIntent {
    static let title: LocalizedStringResource = "Stitch Panorama"
    static let description = IntentDescription(
        "Stitches two or more overlapping photos into a panorama — entirely in the background, with a system progress indicator. The finished panorama lands in your Photos library and Files; run it from inside Pano Owl with a small set to get the file returned directly.",
        categoryName: "Stitching",
        resultValueName: "Panorama")

    #if os(iOS)
    /// `.background` lets the intent start without the app; `.foreground(
    /// .dynamic)` enables the hop every background run needs (the scheduler
    /// daemon only accepts continued-processing submissions from the
    /// foregrounded app, and Metal only runs foregrounded).
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
    #endif

    @Parameter(title: "Photos",
               description: "Two or more overlapping photos (in any order).",
               supportedContentTypes: [.image])
    var images: [IntentFile]

    @Parameter(title: "Projection", default: .spherical)
    var projection: ProjectionOption

    @Parameter(title: "Export Preset",
               description: "Output container and bit depth.",
               default: .maximum)
    var preset: ExportPresetOption

    @Parameter(title: "Reduce Ghosting",
               description: "Seam-style blending that suppresses moving objects.",
               default: false)
    var deghost: Bool

    @Parameter(title: "Auto-Crop",
               description: "Trim the panorama to fully covered pixels.",
               default: true)
    var autoCrop: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Stitch \(\.$images) into a \(\.$projection) panorama") {
            \.$preset
            \.$deghost
            \.$autoCrop
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile?> & ProvidesDialog {
        guard images.count >= 2 else {
            throw PanoIntentError.needMoreImages
        }

        #if os(iOS)
        let (file, dialog) = try await runOnIOS()
        return .result(value: file, dialog: dialog)
        #else
        // Native macOS: background GPU work isn't reclaimed the way iOS does,
        // so the stitch may run inline without foregrounding the app.
        let file = try await stitchInline()
        return .result(value: file, dialog: "Panorama stitched.")
        #endif
    }

    #if os(iOS)
    /// Hop-first path (build 134): the scheduler daemon only accepts a
    /// continued-processing submission from the FOREGROUNDED app — a
    /// Shortcuts invocation foregrounds Shortcuts, so the background-launched
    /// intent process can never submit directly (the build-132/133 QA
    /// failure: silent rejection, no pill, then the Shortcuts timeout kills
    /// `perform()`). Background invocations therefore hop forward first, then
    /// follow the foreground split: small inline (file back to Shortcuts),
    /// big → submit the continued task (system pill, prompt return).
    private func runOnIOS() async throws -> (IntentFile?, IntentDialog) {
        let isForeground = systemContext.currentMode == .foreground
        ContinuedStitchRunner.log.info("stitch intent: mode=\(isForeground ? "foreground" : "background", privacy: .public) images=\(images.count) supportedResources.gpu=\(ContinuedStitchRunner.gpuResourceAvailable)")

        // Materialize FIRST, in the invoking execution context, for EVERY
        // route: the sandbox grants on the Shortcuts-staged photos
        // (PhotoData/OutgoingTemp) belong to this context, and reading them
        // after the continueInForeground hop fails intermittently with
        // "Could not create sandbox read extension … Operation not
        // permitted" (device QA, build 135). One robust copy now; every
        // path downstream works from our own job directory.
        let job = try materializeJob()
        do {
            _ = try await PanoGate.shared.admitShortcut(job.imageURLs)
            switch ContinuedStitchPolicy.entryRoute(isForeground: isForeground,
                                                    imageCount: images.count,
                                                    supportsContinuedProcessing: true) {
            case .continued:
                if await handOffToContinuedProcessing(job) {
                    return (nil, handoffDialog)
                }
                // Scheduler refused every submission shape — bounded inline run.
                return (try await stitchInline(job: job, compute: .metal), "Panorama stitched.")
            case .inline:
                // Background runs stitch on the CPU backend: Metal dies in a
                // background-launched process (build 129), but CPU work is what
                // iOS permits there — no hop, no app opening, file returned.
                return (try await stitchInline(job: job, compute: isForeground ? .metal : .cpu),
                        "Panorama stitched.")
            case .foregroundHop:
                return try await hopForegroundThenRun(job: job)
            }
        } catch {
            // The job directory is owned by the runner after a successful
            // handoff — every path that gets here still owns it. (stitchInline
            // already removed it; removing twice is harmless.)
            try? FileManager.default.removeItem(at: job.directory)
            throw error
        }
    }

    private var handoffDialog: IntentDialog {
        "Stitching \(images.count) photos — watch the progress in the Dynamic Island / status bar. The finished panorama lands in your Photos library (Pano Owl's Library tab) and you'll get a notification."
    }

    /// Submit the `BGContinuedProcessingTask` for an already-materialized job
    /// (GPU resource when available, recovery ladder + silent-rejection
    /// watchdog inside the runner). Only called with the app foregrounded.
    /// Returns `false` when the scheduler refused every submission shape —
    /// the caller falls back to the bounded inline run, REUSING the job.
    private func handOffToContinuedProcessing(_ job: ContinuedStitchRunner.Job) async -> Bool {
        do {
            try await ContinuedStitchRunner.submit(job)
            progress.totalUnitCount = 100
            progress.completedUnitCount = 100
            return true
        } catch {
            ContinuedStitchRunner.log.error("continued-processing handoff failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Background invocation with a big job: bring the app forward via
    /// `continueInForeground` (`IntentForegroundGate` is the tested policy
    /// behind it), then re-route exactly like a foreground run — submit the
    /// continued task (system pill), falling back to the bounded inline run.
    /// The job was materialized BEFORE the hop (sandbox grants).
    private func hopForegroundThenRun(job: ContinuedStitchRunner.Job) async throws -> (IntentFile?, IntentDialog) {
        let mode = systemContext.currentMode
        return try await IntentForegroundGate.run(
            isForeground: mode == .foreground,
            canContinueInForeground: mode.canContinueInForeground,
            requestForeground: {
                try await continueInForeground(
                    "Stitching this many photos needs Pano Owl open — iOS only lets the background stitcher start from the open app.",
                    alwaysConfirm: false)
            },
            refusalError: {
                needsToContinueInForegroundError(
                    "This many photos needs Pano Owl open to stitch — allow “Open When Run” for this action, or stitch up to \(ContinuedStitchPolicy.inlineImageThreshold) photos fully in the background.")
            },
            work: {
                if ContinuedStitchPolicy.route(imageCount: images.count,
                                               supportsContinuedProcessing: true) == .continued,
                   await handOffToContinuedProcessing(job) {
                    return (nil, handoffDialog)
                }
                return (try await stitchInline(job: job, compute: .metal), "Panorama stitched.")
            })
    }

    /// Copy the incoming files into a durable job directory and build the
    /// engine options — the continued task outlives `perform()`, so the
    /// inputs must survive temporary-file cleanup. Copies via the backing
    /// `fileURL` when one exists (no Data round-trip through RAM), falling
    /// back to the framework-transferred payload; every frame is validated
    /// non-empty so a silently-denied read can't reach the engine as a
    /// zero-byte file.
    private func materializeJob() throws -> ContinuedStitchRunner.Job {
        let id = UUID().uuidString
        let dir = try ContinuedStitchRunner.makeJobDirectory(id: id)
        let fm = FileManager.default
        var urls: [URL] = []
        for (i, file) in images.enumerated() {
            let url = dir.appendingPathComponent("frame-\(i).img")
            do {
                if let src = file.fileURL {
                    let scoped = src.startAccessingSecurityScopedResource()
                    defer { if scoped { src.stopAccessingSecurityScopedResource() } }
                    try fm.copyItem(at: src, to: url)
                } else {
                    try file.data.write(to: url)
                }
            } catch {
                ContinuedStitchRunner.log.error("frame \(i) fileURL copy failed (\(error.localizedDescription, privacy: .public)) — falling back to data payload")
                try? fm.removeItem(at: url)
                try file.data.write(to: url)
            }
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            guard size > 0 else {
                ContinuedStitchRunner.log.error("frame \(i) materialized EMPTY — sandbox read denied?")
                try? fm.removeItem(at: dir)
                throw PanoIntentError.engine("Couldn't read photo \(i + 1) from Shortcuts — try re-selecting the photos and running again.")
            }
            urls.append(url)
        }
        ContinuedStitchRunner.log.info("materialized \(urls.count) frames into job \(id, privacy: .public)")
        let job = ContinuedStitchRunner.Job(id: id, imageURLs: urls,
                                            options: stitchOptions, directory: dir)
        // Manifest on disk from the first moment: any interruption from here
        // on (lock-expiration, jetsam, app kill) leaves a resumable job.
        ContinuedStitchRunner.persist(job)
        return job
    }

    /// The heavy inline path over an already-materialized job — entered
    /// foregrounded (Metal) or as the small-job background run (CPU). Owns
    /// and removes the job directory.
    private func stitchInline(job: ContinuedStitchRunner.Job, compute: ComputeBackend) async throws -> IntentFile {
        defer { try? FileManager.default.removeItem(at: job.directory) }
        let set = PanoSetID.make(for: job.imageURLs)
        progress.totalUnitCount = 100
        let progressRef = progress
        var options = job.options
        options.compute = compute
        options.maxOutputPixels = await PanoGate.shared.maxOutputPixels
        let request = StitchRequest(images: job.imageURLs.map { PanoSourceImage(url: $0) },
                                    options: options,
                                    outputDirectory: job.directory.appendingPathComponent("out", isDirectory: true))
        // The intent runs in the app process — when it's foregrounded (the
        // hop, or a shortcut run with the app open) the owl progress screen
        // tracks the stitch via the shared activity.
        IntentStitchActivity.beginActivity(photoCount: job.imageURLs.count)
        defer { IntentStitchActivity.endActivity() }
        let results: [PanoResult]
        do {
            results = try await PanoEngine().stitch(request) { p in
                progressRef.completedUnitCount = Int64((p.fraction * 100).rounded())
                IntentStitchActivity.updateActivity(stage: p.detail ?? p.stage.rawValue.capitalized,
                                                    fraction: p.fraction)
            }
        } catch let error as PanoError {
            throw PanoIntentError.engine(error.description)
        }
        guard let pano = results.first else { throw PanoIntentError.needMoreImages }
        progress.completedUnitCount = 100

        // Hand the panorama back OUT of our (about-to-be-deleted) job dir.
        let ext = pano.outputURL.pathExtension.isEmpty ? "img" : pano.outputURL.pathExtension
        let name = "Panorama.\(ext)"
        let result = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-\(name)")
        try FileManager.default.copyItem(at: pano.outputURL, to: result)
        await PanoGate.shared.keep(set)   // handed over, so this is the month's panorama
        let type = UTType(filenameExtension: ext) ?? .image
        return IntentFile(fileURL: result, filename: name, type: type)
    }
    #endif

    private var stitchOptions: StitchOptions {
        var options = StitchOptions(projection: projection.projection,
                                    geometry: projection == .planar ? .planar : .rotational,
                                    bitDepth: preset.bitDepth)
        options.deghost = deghost
        options.autoCrop = autoCrop
        return options
    }

    #if !os(iOS)
    /// Native macOS inline path: background GPU work isn't reclaimed the way
    /// iOS does, so the stitch runs in `perform()` from its own scratch copy.
    private func stitchInline(compute: ComputeBackend = .metal) async throws -> IntentFile {
        // Materialize the incoming files where the engine can read them.
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("PanoOwlIntent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        var urls: [URL] = []
        for (i, file) in images.enumerated() {
            let url = work.appendingPathComponent("frame-\(i).img")
            try file.data.write(to: url)
            urls.append(url)
        }
        let set = try await PanoGate.shared.admitShortcut(urls)

        progress.totalUnitCount = 100
        let progressRef = progress
        var options = stitchOptions
        options.compute = compute
        options.maxOutputPixels = await PanoGate.shared.maxOutputPixels
        let request = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                    options: options,
                                    outputDirectory: work.appendingPathComponent("out", isDirectory: true))
        // The intent runs in the app process — when it's foregrounded (the
        // hop, or a shortcut run with the app open) the owl progress screen
        // tracks the stitch via the shared activity.
        IntentStitchActivity.beginActivity(photoCount: images.count)
        defer { IntentStitchActivity.endActivity() }
        let results: [PanoResult]
        do {
            results = try await PanoEngine().stitch(request) { p in
                progressRef.completedUnitCount = Int64((p.fraction * 100).rounded())
                IntentStitchActivity.updateActivity(stage: p.detail ?? p.stage.rawValue.capitalized,
                                                    fraction: p.fraction)
            }
        } catch let error as PanoError {
            throw PanoIntentError.engine(error.description)
        }
        guard let pano = results.first else { throw PanoIntentError.needMoreImages }
        progress.completedUnitCount = 100

        // Hand the panorama back OUT of our (about-to-be-deleted) work dir.
        let ext = pano.outputURL.pathExtension.isEmpty ? "img" : pano.outputURL.pathExtension
        let name = "Panorama.\(ext)"
        let result = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-\(name)")
        try FileManager.default.copyItem(at: pano.outputURL, to: result)
        await PanoGate.shared.keep(set)   // handed over, so this is the month's panorama
        let type = UTType(filenameExtension: ext) ?? .image
        return IntentFile(fileURL: result, filename: name, type: type)
    }
    #endif
}

enum PanoIntentError: Error, CustomLocalizedStringResourceConvertible {
    case needMoreImages
    /// This month's free panorama was already kept, and these are different photos.
    case freePanoramaUsed
    case engine(String)
    case unknownValue(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .needMoreImages:
            return "Pick at least two overlapping photos to stitch."
        case .freePanoramaUsed:
            return "\(PanoGate.usedText()) Open Pano Owl to see the plans."
        case .engine(let message):
            return "\(message)"
        case .unknownValue(let message):
            return "\(message)"
        }
    }
}

// MARK: - Export presets

/// Lists the export presets and what each one writes — so a shortcut can show
/// a menu, or a user can discover what "Maximum" actually means.
struct GetExportPresetsIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Export Presets"
    static let description = IntentDescription(
        "Returns Pano Owl's export presets and what each one writes.",
        categoryName: "Stitching",
        resultValueName: "Export Presets")

    func perform() async throws -> some IntentResult & ReturnsValue<[String]> {
        .result(value: ExportPresetOption.allCases.map(\.summary))
    }
}

// MARK: - Settings (curated)

/// The ONLY settings Shortcuts can touch — benign stitch defaults, no secrets.
enum SettingOption: String, AppEnum {
    case defaultProjection, deghostByDefault, autoCropByDefault, exportPreset

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Setting")
    static let caseDisplayRepresentations: [SettingOption: DisplayRepresentation] = [
        .defaultProjection: DisplayRepresentation(title: "Default Projection",
                                                  subtitle: "spherical, cylindrical, or planar"),
        .deghostByDefault: DisplayRepresentation(title: "Reduce Ghosting by Default",
                                                 subtitle: "true or false"),
        .autoCropByDefault: DisplayRepresentation(title: "Auto-Crop by Default",
                                                  subtitle: "true or false"),
        .exportPreset: DisplayRepresentation(title: "Export Preset",
                                             subtitle: "standard, tenBit, or maximum"),
    ]
}

struct GetSettingIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Setting"
    static let description = IntentDescription(
        "Reads one of Pano Owl's stitch defaults.",
        categoryName: "Settings",
        resultValueName: "Value")

    @Parameter(title: "Setting")
    var setting: SettingOption

    static var parameterSummary: some ParameterSummary {
        Summary("Get \(\.$setting)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let value: String
        switch setting {
        case .defaultProjection: value = StitchDefaults.projection.rawValue
        case .deghostByDefault: value = String(StitchDefaults.deghost)
        case .autoCropByDefault: value = String(StitchDefaults.autoCrop)
        case .exportPreset: value = StitchDefaults.exportPreset.rawValue
        }
        return .result(value: value)
    }
}

struct SetSettingIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Setting"
    static let description = IntentDescription(
        "Changes one of Pano Owl's stitch defaults.",
        categoryName: "Settings")

    @Parameter(title: "Setting")
    var setting: SettingOption

    @Parameter(title: "Value",
               description: "defaultProjection: spherical | cylindrical | planar · booleans: true | false · exportPreset: standard | tenBit | maximum")
    var value: String

    static var parameterSummary: some ParameterSummary {
        Summary("Set \(\.$setting) to \(\.$value)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch setting {
        case .defaultProjection:
            guard let p = PanoProjection(rawValue: v.lowercased()) else {
                throw PanoIntentError.unknownValue("Projection must be spherical, cylindrical, or planar.")
            }
            StitchDefaults.projection = p
        case .deghostByDefault:
            guard let b = Bool(v.lowercased()) else {
                throw PanoIntentError.unknownValue("Use true or false.")
            }
            StitchDefaults.deghost = b
        case .autoCropByDefault:
            guard let b = Bool(v.lowercased()) else {
                throw PanoIntentError.unknownValue("Use true or false.")
            }
            StitchDefaults.autoCrop = b
        case .exportPreset:
            guard let p = ExportPresetOption(rawValue: v) else {
                throw PanoIntentError.unknownValue("Preset must be standard, tenBit, or maximum.")
            }
            StitchDefaults.exportPreset = p
        }
        return .result(value: v)
    }
}

// MARK: - App Shortcuts

/// Static shortcuts only — no dynamic parameters, so there is NO
/// `updateAppShortcutParameters()` call at launch (calling it during app start
/// races Spotlight's indexing and the intents vanish from Shortcuts).
struct PanoOwlShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StitchPanoramaIntent(),
            phrases: [
                "Stitch a panorama with \(.applicationName)",
                "Stitch photos in \(.applicationName)",
            ],
            shortTitle: "Stitch Panorama",
            systemImageName: "square.grid.3x3.square")
    }
}
