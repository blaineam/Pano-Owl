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
///   - build 132 (current): TRUE BACKGROUND — `BGContinuedProcessingTaskRequest`
///     is created "on behalf of the currently foregrounded app" (the invoking
///     context, e.g. Shortcuts), NOT the submitting process, so a
///     background-launched intent may submit it directly. Background runs now
///     submit the task (GPU resource +
///     `com.apple.developer.background-tasks.continued-processing.gpu`
///     entitlement) WITHOUT opening Pano Owl: system progress pill, real
///     stitch progress, panorama delivered to Photos + Files + notification.
///     Foreground runs keep the build-131 split (small inline → file returned
///     to Shortcuts; big → continued task). The foreground hop
///     (`IntentForegroundGate`) survives ONLY as the fallback when the
///     scheduler refuses every submission shape.
///     `ContinuedStitchPolicy` (PanoCore) owns the routing/recovery
///     decisions; `ContinuedStitchRunner` is the glue.
struct StitchPanoramaIntent: AppIntent, ProgressReportingIntent {
    static let title: LocalizedStringResource = "Stitch Panorama"
    static let description = IntentDescription(
        "Stitches two or more overlapping photos into a panorama — entirely in the background, with a system progress indicator. The finished panorama lands in your Photos library and Files; run it from inside Pano Owl with a small set to get the file returned directly.",
        categoryName: "Stitching",
        resultValueName: "Panorama")

    #if os(iOS)
    /// Background is the PRIMARY mode (the continued-processing task is
    /// submitted without ever opening the app); `.foreground(.dynamic)` is
    /// kept so the fallback hop is still possible when the scheduler refuses
    /// every submission shape.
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
    /// TRUE background path (build 132): the continued-processing request is
    /// created on behalf of the *invoking* foreground context (Shortcuts), so
    /// the background-launched intent process submits it directly — no
    /// foreground hop, no app opening, system progress pill. The hop survives
    /// only as the fallback when the scheduler refuses every submission shape.
    private func runOnIOS() async throws -> (IntentFile?, IntentDialog) {
        let isForeground = systemContext.currentMode == .foreground

        switch ContinuedStitchPolicy.entryRoute(isForeground: isForeground,
                                                imageCount: images.count,
                                                supportsContinuedProcessing: true,
                                                gpuAvailable: ContinuedStitchRunner.gpuResourceAvailable) {
        case .continued:
            if handOffToContinuedProcessing(isForeground: isForeground) {
                return (nil, handoffDialog)
            }
            // Scheduler refused every submission shape — fall back.
            switch ContinuedStitchPolicy.fallbackAfterExhaustedSubmission(isForeground: isForeground) {
            case .inline, .continued:
                return (try await stitchInline(), "Panorama stitched.")
            case .foregroundHop:
                return try await hopForegroundAndStitchInline()
            }
        case .inline:
            return (try await stitchInline(), "Panorama stitched.")
        case .foregroundHop:
            return try await hopForegroundAndStitchInline()
        }
    }

    private var handoffDialog: IntentDialog {
        "Stitching \(images.count) photos in the background — watch the progress in the Dynamic Island / status bar. The finished panorama lands in your Photos library (Pano Owl's Library tab) and you'll get a notification."
    }

    /// Materialize the job and submit the `BGContinuedProcessingTask` (GPU
    /// resource, recovery ladder inside the runner). Returns `false` when the
    /// scheduler refused every submission shape — the caller falls back.
    private func handOffToContinuedProcessing(isForeground: Bool) -> Bool {
        do {
            let job = try materializeJob()
            do {
                try ContinuedStitchRunner.submit(job, isForeground: isForeground)
            } catch {
                try? FileManager.default.removeItem(at: job.directory)
                throw error
            }
            progress.totalUnitCount = 100
            progress.completedUnitCount = 100
            return true
        } catch {
            return false
        }
    }

    /// Last-resort path (build 130 behavior): bring the app forward via
    /// `continueInForeground`, then stitch inline (bounded).
    /// `IntentForegroundGate` (PanoCore) is the tested policy behind it.
    private func hopForegroundAndStitchInline() async throws -> (IntentFile?, IntentDialog) {
        let mode = systemContext.currentMode
        let file = try await IntentForegroundGate.run(
            isForeground: mode == .foreground,
            canContinueInForeground: mode.canContinueInForeground,
            requestForeground: {
                try await continueInForeground(
                    "Pano Owl needs to open to stitch — the background stitcher is unavailable right now and the engine runs on the GPU, which iOS reserves for the foreground app.",
                    alwaysConfirm: false)
            },
            refusalError: {
                needsToContinueInForegroundError(
                    "Open Pano Owl to stitch — the background stitcher is unavailable right now and the engine runs on the GPU, which iOS reserves for the foreground app.")
            },
            work: { try await stitchInline() })
        return (file, "Panorama stitched.")
    }

    /// Copy the incoming files into a durable job directory and build the
    /// engine options — the continued task outlives `perform()`, so the
    /// inputs must survive temporary-file cleanup.
    private func materializeJob() throws -> ContinuedStitchRunner.Job {
        let id = UUID().uuidString
        let dir = try ContinuedStitchRunner.makeJobDirectory(id: id)
        var urls: [URL] = []
        for (i, file) in images.enumerated() {
            let url = dir.appendingPathComponent("frame-\(i).img")
            try file.data.write(to: url)
            urls.append(url)
        }
        return ContinuedStitchRunner.Job(id: id, imageURLs: urls,
                                         options: stitchOptions, directory: dir)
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

    /// The heavy inline path — only ever entered through `IntentForegroundGate`
    /// on iOS (Metal needs the foreground), and only for jobs small enough to
    /// finish within Shortcuts' patience (or as the bounded last-resort
    /// fallback when the continued-processing submission is rejected).
    private func stitchInline() async throws -> IntentFile {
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

        progress.totalUnitCount = 100
        let progressRef = progress
        let request = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                    options: stitchOptions,
                                    outputDirectory: work.appendingPathComponent("out", isDirectory: true))
        let results: [PanoResult]
        do {
            results = try await PanoEngine().stitch(request) { p in
                progressRef.completedUnitCount = Int64((p.fraction * 100).rounded())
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
        let type = UTType(filenameExtension: ext) ?? .image
        return IntentFile(fileURL: result, filename: name, type: type)
    }
}

enum PanoIntentError: Error, CustomLocalizedStringResourceConvertible {
    case needMoreImages
    case engine(String)
    case unknownValue(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .needMoreImages:
            return "Pick at least two overlapping photos to stitch."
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
