#if os(iOS)
import Foundation

// MARK: - Photo resolution

/// A selectable still-capture resolution, derived from the device's supported photo
/// dimensions (e.g. 12 / 24 / 48 MP on a Pro sensor). Lets the operator trade detail for
/// file size / speed, and future-proofs for whatever max Apple ships next.
struct PhotoResolutionOption: Identifiable, Hashable {
    let width: Int
    let height: Int
    var id: Int { width * height }
    var megapixels: Double { Double(width * height) / 1_000_000 }
    /// "48 MP" — floored to match the marketed sensor figure (8064×6048 = 48.77 MP, which Apple
    /// calls 48, not 49; 4032×3024 = 12.19 → 12, etc.).
    var label: String { "\(Int(megapixels)) MP" }
}

// MARK: - HDR bracket (pivot / planar capture)

/// Per-cell HDR bracketing: each capture takes a 3-shot exposure bracket and fuses it into
/// one well-exposed frame before stitching. Named for the total dynamic-range span.
enum HDRBracket: String, CaseIterable, Identifiable {
    case off    = "Off"
    case stops3 = "3-stop"
    case stops5 = "5-stop"
    var id: String { rawValue }
    /// Exposure biases (EV) of the bracket.
    var biases: [Float] {
        switch self {
        case .off:    return []
        case .stops3: return [-1.5, 0, 1.5]
        case .stops5: return [-2.5, 0, 2.5]
        }
    }
}

// MARK: - Sensor format + field of view (pro Rig Guide mode)

/// Physical sensor format for the pro "Rig Guide" mode. Focal length alone can't define a
/// field of view — you also need the sensor's physical size (or crop factor). These presets
/// cover the common formats; `.custom` lets the operator enter exact millimetres.
enum SensorFormat: String, CaseIterable, Identifiable {
    case fullFrame    = "Full Frame"
    case apscCanon    = "APS-C Canon"
    case apsc         = "APS-C"
    case mft          = "Micro 4/3"
    case mediumFormat = "Medium Format"
    case oneInch      = "1-inch"
    case custom       = "Custom"
    var id: String { rawValue }

    /// Landscape sensor dimensions in millimetres (long side = width).
    var dimensionsMM: (w: Double, h: Double) {
        switch self {
        case .fullFrame:    return (36.0, 24.0)
        case .apscCanon:    return (22.3, 14.9)
        case .apsc:         return (23.5, 15.6)   // Sony / Nikon / Fuji APS-C
        case .mft:          return (17.3, 13.0)
        case .mediumFormat: return (43.8, 32.9)   // typical 44×33 digital MF
        case .oneInch:      return (13.2, 8.8)
        case .custom:       return (36.0, 24.0)   // placeholder — UI supplies real values
        }
    }
    /// 35mm-equivalent crop factor (diagonal of full frame ÷ this sensor's diagonal).
    var cropFactor: Double {
        let (w, h) = dimensionsMM
        let diag = (w * w + h * h).squareRoot()
        return (36.0 * 36.0 + 24.0 * 24.0).squareRoot() / max(diag, 0.001)
    }
}

/// Horizontal & vertical field of view (degrees) for a rectilinear lens of `focalMM` on a
/// sensor `wMM × hMM`.  hFOV = 2·atan(w / 2f).
func fieldOfView(focalMM: Double, sensorWMM: Double, sensorHMM: Double) -> (h: Double, v: Double) {
    func fov(_ d: Double) -> Double { 2 * atan(d / (2 * max(focalMM, 0.1))) * 180 / .pi }
    return (fov(sensorWMM), fov(sensorHMM))
}
#endif
