import Testing
import simd
@testable import Pano_Owl

/// Regression tests for the 2.1.1 field report: captures cancelled with
/// "Moved too much" while the phone was held perfectly still. The old
/// integrator double-integrated residual accelerometer bias for the whole
/// hold-still window — the first capture (lens configure + AF/AE settle +
/// 48 MP still, seconds long) reliably fabricated the 3 cm limit.
struct DriftIntegratorTests {
    private let hz = 60.0
    private let limitCM = ARCaptureController.driftLimitCM

    /// A real device held still: constant few-milli-g bias plus mean-zero hand
    /// tremor, sustained for 5 s — longer than the longest first-capture window.
    /// The old integrator accumulated ~4 cm from this input and cancelled.
    @Test("still device never reaches the cancel limit")
    func stillDeviceStaysUnderLimit() {
        var d = DriftIntegrator()
        let bias = SIMD3(0.03, -0.02, 0.015)              // m/s² — survives startup calibration
        var t = 0.0
        for _ in 0..<Int(5 * hz) {
            let tremor = SIMD3(sin(t * 37) * 0.08, sin(t * 29 + 1) * 0.08, sin(t * 23 + 2) * 0.08)
            d.ingest(acceleration: bias + tremor, dt: 1 / hz)
            t += 1 / hz
        }
        #expect(simd_length(d.position) * 100 < limitCM)
    }

    /// Worst-case still device: bias only partially calibrated because the
    /// first samples included a tremor swing. Still must not cancel.
    @Test("still device with poor initial calibration stays under the limit")
    func poorCalibrationStaysUnderLimit() {
        var d = DriftIntegrator()
        var t = 0.0
        for i in 0..<Int(5 * hz) {
            // Tremor burst during the calibration samples skews the bias estimate.
            let amp = i < DriftIntegrator.biasCalibrationSamples ? 0.20 : 0.08
            let tremor = SIMD3(sin(t * 31) * amp, cos(t * 27) * amp, sin(t * 41 + 2) * amp)
            d.ingest(acceleration: SIMD3(0.02, 0.03, -0.01) + tremor, dt: 1 / hz)
            t += 1 / hz
        }
        #expect(simd_length(d.position) * 100 < limitCM)
    }

    /// Genuine movement must still cancel: a deliberate sideways carry
    /// (~1.2 m/s² for half a second ≈ 15 cm) has to blow past the limit.
    @Test("genuine translation still trips the limit")
    func genuineShoveTripsLimit() {
        var d = DriftIntegrator()
        for _ in 0..<30 { d.ingest(acceleration: .zero, dt: 1 / hz) }   // calibrate + settle
        for _ in 0..<30 { d.ingest(acceleration: SIMD3(1.2, 0, 0), dt: 1 / hz) }
        #expect(simd_length(d.position) * 100 > limitCM)
    }

    /// A slow sway — the softest movement that still matters for parallax —
    /// must also integrate once the envelope crosses the still threshold.
    @Test("slow sway integrates rather than being mistaken for stillness")
    func slowSwayIntegrates() {
        var d = DriftIntegrator()
        for _ in 0..<30 { d.ingest(acceleration: .zero, dt: 1 / hz) }
        // 0.5 m/s² sustained for 1 s ≈ 25 cm of real-world travel.
        for _ in 0..<Int(hz) { d.ingest(acceleration: SIMD3(0, 0.5, 0), dt: 1 / hz) }
        #expect(simd_length(d.position) * 100 > limitCM)
    }
}
