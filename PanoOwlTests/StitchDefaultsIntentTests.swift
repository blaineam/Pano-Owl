import Testing
import Foundation
import AppIntents
import PanoCore
@testable import Pano_Owl

/// The Shortcuts surface: the curated stitch defaults and the App Intents that read and
/// write them. Each test runs against its own UserDefaults suite (via
/// `StitchDefaults.store`) so nothing leaks into the app's real preferences.
/// Serialized: the store is process-global.
@Suite("Stitch defaults + App Intents", .serialized)
@MainActor
struct StitchDefaultsIntentTests {

    private func withDefaults(_ body: () async throws -> Void) async rethrows {
        let name = "PanoOwlTests.StitchDefaults.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        StitchDefaults.store = suite
        defer {
            StitchDefaults.store = .standard
            suite.removePersistentDomain(forName: name)
        }
        try await body()
    }

    private func set(_ setting: SettingOption, _ value: String) async throws -> String? {
        let intent = SetSettingIntent()
        intent.setting = setting
        intent.value = value
        return try await intent.perform().value
    }

    private func get(_ setting: SettingOption) async throws -> String? {
        let intent = GetSettingIntent()
        intent.setting = setting
        return try await intent.perform().value
    }

    private func isUnknownValue(_ error: any Error) -> Bool {
        if case PanoIntentError.unknownValue = error { return true }
        return false
    }

    // MARK: - StitchDefaults

    @Test("Unset defaults are the long-standing app defaults")
    func unsetDefaults() async {
        await withDefaults {
            #expect(StitchDefaults.projection == .spherical)
            #expect(StitchDefaults.deghost == false)
            #expect(StitchDefaults.autoCrop == true, "auto-crop defaults ON, matching StitchOptions")
            #expect(StitchDefaults.exportPreset == .maximum)
            let o = StitchDefaults.initialOptions()
            #expect(o.projection == .spherical)
            #expect(o.geometry == .rotational)
            #expect(o.bitDepth == .sixteen)
            #expect(o.deghost == false && o.autoCrop == true)
        }
    }

    @Test("initialOptions reflects every stored value; bit depth follows the preset")
    func initialOptionsReflectsStore() async {
        await withDefaults {
            StitchDefaults.projection = .cylindrical
            StitchDefaults.deghost = true
            StitchDefaults.autoCrop = false
            StitchDefaults.exportPreset = .tenBit
            let o = StitchDefaults.initialOptions()
            #expect(o.projection == .cylindrical)
            #expect(o.deghost == true)
            #expect(o.autoCrop == false)
            #expect(o.bitDepth == .ten)
            #expect(o.geometry == .rotational, "geometry is never a stored default")
        }
    }

    @Test("A garbage stored value falls back to the default instead of crashing")
    func garbageStoredValue() async {
        await withDefaults {
            StitchDefaults.store.set("fisheye", forKey: StitchDefaults.Key.defaultProjection.rawValue)
            StitchDefaults.store.set("ultra", forKey: StitchDefaults.Key.exportPreset.rawValue)
            #expect(StitchDefaults.projection == .spherical)
            #expect(StitchDefaults.exportPreset == .maximum)
        }
    }

    @Test("Export presets map onto the engine's bit depths")
    func presetBitDepths() {
        #expect(ExportPresetOption.standard.bitDepth == .eight)
        #expect(ExportPresetOption.tenBit.bitDepth == .ten)
        #expect(ExportPresetOption.maximum.bitDepth == .sixteen)
        #expect(ExportPresetOption.allCases == [.standard, .tenBit, .maximum])
    }

    @Test("Shortcuts projections are exactly the engine's projections")
    func projectionOptions() {
        #expect(ProjectionOption.spherical.projection == .spherical)
        #expect(ProjectionOption.cylindrical.projection == .cylindrical)
        #expect(ProjectionOption.planar.projection == .planar)
        // rawValues double as the Set Setting vocabulary — they must agree with PanoProjection.
        for p in [ProjectionOption.spherical, .cylindrical, .planar] {
            #expect(PanoProjection(rawValue: p.rawValue) == p.projection)
        }
    }

    // MARK: - Set Setting

    @Test("Set Setting trims whitespace and lowercases projections and booleans")
    func setNormalises() async throws {
        try await withDefaults {
            #expect(try await set(.defaultProjection, "  Planar\n") == "Planar")
            #expect(StitchDefaults.projection == .planar)
            _ = try await set(.deghostByDefault, " TRUE ")
            #expect(StitchDefaults.deghost == true)
            _ = try await set(.autoCropByDefault, "False")
            #expect(StitchDefaults.autoCrop == false)
            _ = try await set(.exportPreset, " standard ")
            #expect(StitchDefaults.exportPreset == .standard)
        }
    }

    @Test("Bad values are rejected with unknownValue and leave the stored value alone",
          arguments: [(SettingOption.defaultProjection, "fisheye"),
                      (.deghostByDefault, "yes"),
                      (.autoCropByDefault, "1"),
                      (.exportPreset, "ultra")])
    func setRejects(setting: SettingOption, bad: String) async throws {
        try await withDefaults {
            StitchDefaults.projection = .cylindrical
            StitchDefaults.deghost = true
            StitchDefaults.autoCrop = false
            StitchDefaults.exportPreset = .tenBit
            let before = try await get(setting)
            do {
                _ = try await set(setting, bad)
                Issue.record("\(setting) accepted \"\(bad)\"")
            } catch {
                #expect(isUnknownValue(error), "wrong error \(error)")
            }
            #expect(try await get(setting) == before, "a rejected Set changed \(setting)")
        }
    }

    /// Current behaviour, documented rather than asserted as a bug: projections and
    /// booleans are lowercased before parsing, but the preset must match its rawValue
    /// exactly — "tenBit" works, "tenbit"/"TENBIT" do not. The intent's own help text
    /// spells it "tenBit", so this is a sharp edge, not a broken promise.
    @Test("exportPreset accepts \"tenBit\" exactly (case-sensitive)")
    func tenBitCaseSensitive() async throws {
        try await withDefaults {
            _ = try await set(.exportPreset, "tenBit")
            #expect(StitchDefaults.exportPreset == .tenBit)
            StitchDefaults.exportPreset = .maximum
            await #expect(throws: PanoIntentError.self) { _ = try await set(.exportPreset, "tenbit") }
            #expect(StitchDefaults.exportPreset == .maximum)
        }
    }

    // MARK: - Get Setting

    @Test("Get Setting returns what Set Setting wrote, for every setting")
    func getAfterSet() async throws {
        try await withDefaults {
            let writes: [(SettingOption, String, String)] = [
                (.defaultProjection, "cylindrical", "cylindrical"),
                (.deghostByDefault, "true", "true"),
                (.autoCropByDefault, "false", "false"),
                (.exportPreset, "tenBit", "tenBit"),
            ]
            for (setting, value, expected) in writes {
                _ = try await set(setting, value)
                #expect(try await get(setting) == expected, "\(setting)")
            }
            // And the stitch a Shortcut (or the Stitch tab) starts from now reflects them.
            let o = StitchDefaults.initialOptions()
            #expect(o.projection == .cylindrical && o.deghost && !o.autoCrop && o.bitDepth == .ten)
        }
    }

    @Test("Get Setting on an untouched store reports the defaults")
    func getDefaults() async throws {
        try await withDefaults {
            let projection = try await get(.defaultProjection)
            let deghost = try await get(.deghostByDefault)
            let autoCrop = try await get(.autoCropByDefault)
            let preset = try await get(.exportPreset)
            #expect(projection == "spherical")
            #expect(deghost == "false")
            #expect(autoCrop == "true")
            #expect(preset == "maximum")
        }
    }

    // MARK: - Other intents

    @Test("Get Export Presets lists standard, 10-bit, maximum — in that order")
    func exportPresetSummaries() async throws {
        let value = try #require(try await GetExportPresetsIntent().perform().value)
        #expect(value.count == 3)
        #expect(value == ExportPresetOption.allCases.map(\.summary))
        #expect(value[0].contains("8-bit HEIC"))
        #expect(value[1].contains("10-bit"))
        #expect(value[2].contains("16-bit PNG"))
    }

    @Test("Stitch Panorama refuses fewer than two photos before touching the engine",
          arguments: [0, 1])
    func stitchNeedsTwoImages(count: Int) async throws {
        let intent = StitchPanoramaIntent()
        intent.images = (0..<count).map { IntentFile(data: Data([0xFF, 0xD8]), filename: "p\($0).jpg") }
        do {
            _ = try await intent.perform()
            Issue.record("stitched \(count) image(s)")
        } catch {
            guard case PanoIntentError.needMoreImages = error else {
                Issue.record("wrong error: \(error)"); return
            }
        }
        await MainActor.run {
            #expect(IntentStitchActivity.shared.phase == .idle, "a refused stitch must not show progress")
        }
    }

    @Test("Every intent error carries user-facing text")
    func errorText() {
        let errors: [PanoIntentError] = [.needMoreImages, .engine("Engine said no."), .unknownValue("Use true or false.")]
        for e in errors {
            #expect(!String(localized: e.localizedStringResource).isEmpty)
        }
        #expect(String(localized: PanoIntentError.engine("Engine said no.").localizedStringResource) == "Engine said no.")
    }

    @Test("App Shortcuts expose Stitch Panorama")
    func appShortcuts() {
        #expect(PanoOwlShortcuts.appShortcuts.count == 1)
    }
}
