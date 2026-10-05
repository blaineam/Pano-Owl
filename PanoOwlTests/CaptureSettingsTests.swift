#if os(iOS)
import Testing
import Foundation
@testable import Pano_Owl

/// Capture settings math: the Rig Guide's field-of-view sizing, the HDR bracket sets,
/// sensor presets, resolution choices, and the AR controller's angle wrap. All pure —
/// and all things a wrong constant silently ruins (a bad FOV mis-sizes every grid).
@MainActor
struct CaptureSettingsTests {

    @Test("A 24 mm lens on full frame sees ~73.7° × 53.1°")
    func fullFrame24mm() {
        let (h, v) = fieldOfView(focalMM: 24, sensorWMM: 36, sensorHMM: 24)
        #expect(abs(h - 73.74) < 0.05, "hFOV \(h)")
        #expect(abs(v - 53.13) < 0.05, "vFOV \(v)")
    }

    @Test("Longer lenses see less; the formula is 2·atan(d / 2f)")
    func fovMonotonic() {
        var last = 180.0
        for f in [8.0, 14, 24, 35, 50, 85, 200, 600] {
            let h = fieldOfView(focalMM: f, sensorWMM: 36, sensorHMM: 24).h
            #expect(h < last, "\(f) mm")
            #expect(abs(h - 2 * atan(36 / (2 * f)) * 180 / .pi) < 1e-9)
            last = h
        }
        // 50 mm on full frame ≈ 39.6° — the textbook "normal lens" figure.
        #expect(abs(fieldOfView(focalMM: 50, sensorWMM: 36, sensorHMM: 24).h - 39.6) < 0.1)
    }

    @Test("A zero or negative focal length is clamped, never NaN or negative")
    func fovClamped() {
        for f in [0.0, -5] {
            let (h, v) = fieldOfView(focalMM: f, sensorWMM: 36, sensorHMM: 24)
            #expect(h.isFinite && v.isFinite)
            #expect(h > 0 && h < 180 && v > 0 && v < 180)
            #expect(h == fieldOfView(focalMM: 0.1, sensorWMM: 36, sensorHMM: 24).h)
        }
    }

    @Test("HDR brackets are symmetric about 0 EV and ordered dark → bright")
    func hdrBrackets() {
        #expect(HDRBracket.off.biases.isEmpty)
        for b in [HDRBracket.stops3, .stops5] {
            let ev = b.biases
            #expect(ev.count == 3)
            #expect(ev == ev.sorted(), "\(b) not dark→bright")
            #expect(ev[1] == 0, "\(b) middle frame must be 0 EV (it's the registration layer)")
            #expect(ev[0] == -ev[2], "\(b) not symmetric")
        }
        // The name is the total span.
        #expect(HDRBracket.stops3.biases.last! - HDRBracket.stops3.biases.first! == 3)
        #expect(HDRBracket.stops5.biases.last! - HDRBracket.stops5.biases.first! == 5)
        #expect(Set(HDRBracket.allCases.map(\.id)).count == HDRBracket.allCases.count)
    }

    @Test("Sensor presets are landscape and crop factors match the formats")
    func sensorFormats() {
        for s in SensorFormat.allCases {
            let d = s.dimensionsMM
            #expect(d.w >= d.h, "\(s) is not landscape")
        }
        #expect(abs(SensorFormat.fullFrame.cropFactor - 1) < 1e-9)
        #expect(abs(SensorFormat.apsc.cropFactor - 1.53) < 0.02)
        #expect(abs(SensorFormat.apscCanon.cropFactor - 1.61) < 0.02)
        #expect(abs(SensorFormat.mft.cropFactor - 2.0) < 0.02)
        #expect(abs(SensorFormat.oneInch.cropFactor - 2.73) < 0.02)
        #expect(SensorFormat.mediumFormat.cropFactor < 1, "medium format is larger than full frame")
        #expect(Set(SensorFormat.allCases.map(\.id)).count == SensorFormat.allCases.count)
    }

    @Test("Resolution labels use the marketed (floored) megapixels and ids are unique")
    func resolutionOptions() {
        let options = [PhotoResolutionOption(width: 4032, height: 3024),
                       PhotoResolutionOption(width: 5712, height: 4284),
                       PhotoResolutionOption(width: 8064, height: 6048)]
        #expect(options.map(\.label) == ["12 MP", "24 MP", "48 MP"])
        #expect(Set(options.map(\.id)).count == 3)
        #expect(abs(options[2].megapixels - 48.77) < 0.01)
    }

    @Test("wrapDeg folds any practical angle into [-180, 180)")
    func wrapDeg() {
        #expect(ARCaptureController.wrapDeg(0) == 0)
        #expect(ARCaptureController.wrapDeg(190) == -170)
        #expect(ARCaptureController.wrapDeg(-190) == 170)
        #expect(ARCaptureController.wrapDeg(360) == 0)
        #expect(ARCaptureController.wrapDeg(725) == 5)
        #expect(ARCaptureController.wrapDeg(-450) == -90)
        // ±180 both land on −180: one representative for the ambiguous case the
        // anchor realignment deliberately ignores.
        #expect(ARCaptureController.wrapDeg(180) == -180)
        #expect(ARCaptureController.wrapDeg(-180) == -180)
        for d in stride(from: -540.0, through: 900, by: 7.5) {
            let w = ARCaptureController.wrapDeg(d)
            #expect(w >= -180 && w < 180, "\(d) → \(w)")
            let k = (d - w) / 360
            #expect(abs(k - k.rounded()) < 1e-9, "\(d) → \(w) is not the same direction")
        }
    }
}
#endif
