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
/// Two-stage design (2026-06-12, builds 129→131):
///   1. FOREGROUND hop (build 130): stitching runs Metal, and iOS kills GPU
///      work in the background-launched app process a Shortcuts run uses.
///      Declared `.foreground(.dynamic)`; before ANY engine work the intent
///      hops forward via `continueInForeground`. `IntentForegroundGate`
///      (PanoCore) is the host-testable policy behind it.
///   2. CONTINUED-PROCESSING handoff (build 131): the hop alone wasn't enough —
///      an 18 × 12 MP stitch outlives what Shortcuts will wait for, so the run
///      still died with "an unknown error". Now small jobs (≤
///      `ContinuedStitchPolicy.inlineImageThreshold` frames) stitch inline and
///      return the file exactly as before, while big jobs submit an iOS 26
///      `BGContinuedProcessingTask` (system progress pill, background-GPU
///      entitlement) and return IMMEDIATELY with a dialog; the finished
///      panorama lands in the Photos library (Library tab) + Files, announced
///      by a local notification. `ContinuedStitchPolicy` (PanoCore) owns the
///      routing/recovery decisions; `ContinuedStitchRunner` is the glue.
struct StitchPanoramaIntent: AppIntent, ProgressReportingIntent {
    static let title: LocalizedStringResource = "Stitch Panorama"
    static let description = IntentDescription(
        "Stitches two or more overlapping photos into a panorama. Small sets return the finished file directly; big sets keep stitching in the background with a progress indicator and land in your Photos library when done. Opens Pano Owl briefly — the engine needs the GPU.",
        categoryName: "Stitching",
        resultValueName: "Panorama")

    #if os(iOS)
    /// Background start is allowed only for validation; the Metal stitch
    /// dynamically continues in the foreground (gate below, before heavy work).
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
        // Foreground gate — BEFORE any file materialization or engine (Metal)
        // work. `continueInForeground` suspends until the app is actually
        // forward; perform() resumes right here afterwards. The hop is also
        // the ticket for the continued-processing handoff: those tasks may
        // only be submitted on behalf of the FOREGROUNDED app.
        let mode = systemContext.currentMode
        return try await IntentForegroundGate.run(
            isForeground: mode == .foreground,
            canContinueInForeground: mode.canContinueInForeground,
            requestForeground: {
                try await continueInForeground(
                    "Pano Owl needs to open to stitch — the engine runs on the GPU, which iOS reserves for the foreground app.",
                    alwaysConfirm: false)
            },
            refusalError: {
                needsToContinueInForegroundError(
                    "Open Pano Owl to stitch — the engine runs on the GPU, which iOS reserves for the foreground app.")
            },
            work: { try await stitchOrHandOff() })
        #else
        // Native macOS: background GPU work isn't reclaimed the way iOS does,
        // so the stitch may run inline without foregrounding the app.
        let file = try await stitchInline()
        return .result(value: file, dialog: "Panorama stitched.")
        #endif
    }

    #if os(iOS)
    /// Foreground-only (post-gate). Small jobs stitch inline and return the
    /// file; big jobs hand off to a `BGContinuedProcessingTask` and return
    /// immediately — Shortcuts never waits past its limit again (the build
    /// 129/130 "unknown error"). If the scheduler rejects every submission
    /// shape, the stitch falls back to inline (bounded) — build 130 behavior.
    private func stitchOrHandOff() async throws -> some IntentResult & ReturnsValue<IntentFile?> & ProvidesDialog {
        let route = ContinuedStitchPolicy.route(imageCount: images.count,
                                                supportsContinuedProcessing: true)
        if route == .continued {
            do {
                let job = try materializeJob()
                do {
                    try ContinuedStitchRunner.submit(job)
                } catch {
                    try? FileManager.default.removeItem(at: job.directory)
                    throw error
                }
                progress.totalUnitCount = 100
                progress.completedUnitCount = 100
                return .result(
                    value: nil as IntentFile?,
                    dialog: "Stitching \(images.count) photos continues in the background — watch the progress in the Dynamic Island / status bar. The finished panorama lands in your Photos library (Pano Owl's Library tab) and you'll get a notification.")
            } catch {
                // Scheduler said no — run inline, bounded, like build 130.
            }
        }
        let file = try await stitchInline()
        return .result(value: file, dialog: "Panorama stitched.")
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
