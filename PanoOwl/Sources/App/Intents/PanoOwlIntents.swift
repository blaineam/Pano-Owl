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
/// PanoKit engine the Stitch tab uses, returned as a file. Long-running: reports
/// real pipeline progress (register → warp → blend → export).
///
/// FOREGROUND intent (design call, 2026-06-12): stitching runs Metal, and iOS
/// kills GPU work in the background-launched app process a Shortcuts run uses —
/// build 129 QA: the shortcut "died after a short while with an unknown error".
/// Declared `.foreground(.dynamic)` (the iOS 26 successor to the now-deprecated
/// `ForegroundContinuableIntent`): parameter validation may run backgrounded,
/// but before ANY engine work the intent hops to the foreground via
/// `continueInForeground` — `perform()` then resumes in the foregrounded app,
/// so progress keeps reporting and the finished file is still returned.
/// `IntentForegroundGate` (PanoCore) is the host-testable policy behind it.
struct StitchPanoramaIntent: AppIntent, ProgressReportingIntent {
    static let title: LocalizedStringResource = "Stitch Panorama"
    static let description = IntentDescription(
        "Stitches two or more overlapping photos into a panorama and returns the finished image file. Opens Pano Owl to stitch — the engine needs the GPU, which iOS reserves for the foreground app.",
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

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        guard images.count >= 2 else {
            throw PanoIntentError.needMoreImages
        }

        #if os(iOS)
        // Foreground gate — BEFORE any file materialization or engine (Metal)
        // work. `continueInForeground` suspends until the app is actually
        // forward; perform() resumes right here afterwards, so pipeline
        // progress keeps reporting and the finished file is still returned.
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
            work: { try await stitch() })
        #else
        // Native macOS: background GPU work isn't reclaimed the way iOS does,
        // so the stitch may run without foregrounding the app.
        return try await stitch()
        #endif
    }

    /// The heavy half of `perform()` — only ever entered through
    /// `IntentForegroundGate` on iOS (Metal needs the foreground).
    private func stitch() async throws -> some IntentResult & ReturnsValue<IntentFile> {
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

        var options = StitchOptions(projection: projection.projection,
                                    geometry: projection == .planar ? .planar : .rotational,
                                    bitDepth: preset.bitDepth)
        options.deghost = deghost
        options.autoCrop = autoCrop

        progress.totalUnitCount = 100
        let progressRef = progress
        let request = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                    options: options,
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
        return .result(value: IntentFile(fileURL: result, filename: name, type: type))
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
