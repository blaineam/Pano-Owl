import Foundation
import PanoCore

/// Curated, user-visible stitch defaults — the ONLY settings the App Intents
/// layer (GetSetting/SetSetting) can read or write. Backed by UserDefaults;
/// deliberately contains nothing sensitive (no tokens, no paths, no PII).
/// `StitchModel` seeds its options from here so a Shortcuts change is real.
enum StitchDefaults {

    enum Key: String, CaseIterable {
        case defaultProjection = "stitch.defaultProjection" // spherical|cylindrical|planar
        case deghostByDefault = "stitch.deghostByDefault"   // Bool
        case autoCropByDefault = "stitch.autoCropByDefault" // Bool
        case exportPreset = "stitch.exportPreset"           // ExportPresetOption rawValue
    }

    /// Backing store. Test seam only — the app always uses `.standard`.
    nonisolated(unsafe) static var store: UserDefaults = .standard

    static var projection: PanoProjection {
        get {
            store.string(forKey: Key.defaultProjection.rawValue)
                .flatMap(PanoProjection.init(rawValue:)) ?? .spherical
        }
        set { store.set(newValue.rawValue, forKey: Key.defaultProjection.rawValue) }
    }

    static var deghost: Bool {
        get { store.bool(forKey: Key.deghostByDefault.rawValue) }   // default false
        set { store.set(newValue, forKey: Key.deghostByDefault.rawValue) }
    }

    static var autoCrop: Bool {
        get {
            // Default true — matches StitchOptions' own default.
            store.object(forKey: Key.autoCropByDefault.rawValue) as? Bool ?? true
        }
        set { store.set(newValue, forKey: Key.autoCropByDefault.rawValue) }
    }

    static var exportPreset: ExportPresetOption {
        get {
            store.string(forKey: Key.exportPreset.rawValue)
                .flatMap(ExportPresetOption.init(rawValue:)) ?? .maximum
        }
        set { store.set(newValue.rawValue, forKey: Key.exportPreset.rawValue) }
    }

    /// The options a fresh stitch starts from (Stitch tab and the intent alike).
    /// Mirrors the long-standing in-app defaults when nothing has been changed:
    /// spherical / rotational / 16-bit / auto-crop on / deghost off.
    static func initialOptions() -> StitchOptions {
        var options = StitchOptions(projection: projection, geometry: .rotational,
                                    bitDepth: exportPreset.bitDepth)
        options.deghost = deghost
        options.autoCrop = autoCrop
        return options
    }
}

/// Export container/bit-depth presets surfaced to Shortcuts. Each maps onto
/// PanoKit's real `BitDepth` (which drives the encoder: HEIF for 8/10-bit,
/// 16-bit PNG for full depth).
enum ExportPresetOption: String, CaseIterable, Sendable {
    case standard   // 8-bit HEIC — smallest files, ideal for sharing
    case tenBit     // 10-bit HEIF — wide-gamut friendly middle ground
    case maximum    // 16-bit PNG — preserves RAW/HDR depth (app default)

    var bitDepth: BitDepth {
        switch self {
        case .standard: return .eight
        case .tenBit: return .ten
        case .maximum: return .sixteen
        }
    }

    var summary: String {
        switch self {
        case .standard: return "Standard — 8-bit HEIC, smallest files"
        case .tenBit: return "10-bit — HEIF, wide-gamut middle ground"
        case .maximum: return "Maximum — 16-bit PNG, preserves RAW/HDR depth"
        }
    }
}
