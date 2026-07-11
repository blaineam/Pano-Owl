import simd

/// Dead-reckons hand translation from user-acceleration samples during the
/// hold-still capture window (ARKit is paused for the still, so its pose is
/// unavailable — the IMU is all we have).
///
/// Consumer accelerometers carry a few milli-g of bias even after the startup
/// calibration, and double-integrating a constant bias grows quadratically.
/// Over the seconds a 48 MP / ProRAW / HDR-bracket capture holds (longest on
/// the very first still, which also waits for lens configure + AF/AE), that
/// fabricates centimeters of phantom translation and cancels frames the user
/// held perfectly steady. The fix is a zero-velocity update (ZUPT): while the
/// acceleration envelope says the phone is effectively motionless, velocity is
/// clamped, position frozen, and the bias estimate keeps converging — only
/// genuine motion integrates.
struct DriftIntegrator {
    /// Net translation (metres) accumulated since the window opened.
    private(set) var position = SIMD3<Double>.zero
    private var velocity = SIMD3<Double>.zero
    private var bias = SIMD3<Double>.zero
    private var biasSamples = 0
    private var envelope = 0.0

    /// Samples averaged for the initial standing-bias estimate (~0.13 s at
    /// 60 Hz, inside the AF/AE settle delay). Integration starts after.
    static let biasCalibrationSamples = 8
    /// Envelope (m/s²) below which the device counts as motionless. Handheld
    /// tremor is mean-zero and its envelope settles well under this; deliberate
    /// translation — even a slow sway — spikes past it within a few samples.
    static let stillThreshold = 0.25

    /// Feed one motion sample: bias-uncorrected user acceleration in m/s².
    mutating func ingest(acceleration raw: SIMD3<Double>, dt: Double) {
        if biasSamples < Self.biasCalibrationSamples {
            bias += raw
            biasSamples += 1
            if biasSamples == Self.biasCalibrationSamples { bias /= Double(Self.biasCalibrationSamples) }
            return
        }
        let a = raw - bias
        envelope = envelope * 0.75 + simd_length(a) * 0.25
        if envelope < Self.stillThreshold {
            // ZUPT: motionless — bleed phantom velocity, refine the bias
            // (tremor is mean-zero, so the EMA converges on the true bias),
            // and hold position so stillness can never accumulate drift.
            velocity = .zero
            bias += (raw - bias) * 0.05
        } else {
            velocity = (velocity + a * dt) * 0.95
            position += velocity * dt
        }
    }
}
