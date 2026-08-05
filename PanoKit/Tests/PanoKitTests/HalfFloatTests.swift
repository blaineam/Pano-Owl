import Testing
import Foundation
@testable import PanoStitch

/// The x86_64 half-float fallback, checked against the hardware it replaces.
///
/// `Half` exists because `Float16` does not compile on x86_64 and five call sites in
/// the tile paths were enough to fail the whole package there. The awkward part is
/// that the fallback NEVER RUNS on the machine developing it or on the machine
/// shipping it — arm64 takes the hardware path — so it would otherwise be code that
/// is only ever exercised by the CI it was written to unbreak.
///
/// These tests remove that blind spot by re-implementing the fallback here,
/// unconditionally, and comparing it against `Float16` over the ENTIRE 16-bit input
/// domain. All 65 536 half values, not a sample: the interesting cases are exactly
/// the rare ones (subnormals, the overflow boundary, ties-to-even) and a sample is
/// how you miss them.
@Suite struct HalfFloatTests {

    /// Bit-for-bit copy of `Half.toFloat`'s non-arm64 branch.
    private static func fallbackToFloat(_ bits: UInt16) -> Float {
        let sign = UInt32(bits & 0x8000) << 16
        let exp  = UInt32((bits >> 10) & 0x1F)
        var mant = UInt32(bits & 0x03FF)
        if exp == 0 {
            if mant == 0 { return Float(bitPattern: sign) }
            // e counts the shifts needed to bring the implicit bit into place.
            // Starting at -1 (decrementing before the first test) makes it one too
            // small and halves every subnormal — caught by the exhaustive test.
            var e: Int32 = 0
            repeat { mant <<= 1; e -= 1 } while (mant & 0x0400) == 0
            mant &= 0x03FF
            let fe = UInt32(Int32(127 - 15 + 1) + e)
            return Float(bitPattern: sign | (fe << 23) | (mant << 13))
        }
        if exp == 0x1F { return Float(bitPattern: sign | 0x7F80_0000 | (mant << 13)) }
        return Float(bitPattern: sign | ((exp + 112) << 23) | (mant << 13))
    }

    /// Bit-for-bit copy of `Half.bits`'s non-arm64 branch.
    private static func fallbackBits(_ value: Float) -> UInt16 {
        let x = value.bitPattern
        let sign = UInt16((x >> 16) & 0x8000)
        let fexp = Int((x >> 23) & 0xFF)
        let fmant = x & 0x007F_FFFF
        if fexp == 0xFF { return sign | 0x7C00 | (fmant != 0 ? 0x0200 : 0) }
        let e = fexp - 127 + 15
        if e >= 0x1F { return sign | 0x7C00 }
        if e <= 0 {
            if e < -10 { return sign }
            let m = fmant | 0x0080_0000
            let shift = UInt32(14 - e)
            let low = m & ((1 << shift) - 1)
            let half = UInt32(1) << (shift - 1)
            var h = UInt16(truncatingIfNeeded: m >> shift)
            if low > half || (low == half && (h & 1) == 1) { h &+= 1 }
            return sign | h
        }
        var h = UInt16(truncatingIfNeeded: (UInt32(e) << 10) | (fmant >> 13))
        let low = fmant & 0x1FFF
        if low > 0x1000 || (low == 0x1000 && (h & 1) == 1) { h &+= 1 }
        return sign | h
    }

    @Test("half -> float matches Float16 for all 65 536 patterns")
    func toFloatExhaustive() {
        var mismatches: [(UInt16, Float, Float)] = []
        for raw in UInt16.min...UInt16.max {
            let expected = Float(Float16(bitPattern: raw))
            let got = Self.fallbackToFloat(raw)
            // NaN payloads are not required to match; being NaN is.
            if expected.isNaN { if !got.isNaN { mismatches.append((raw, expected, got)) }; continue }
            if got.bitPattern != expected.bitPattern { mismatches.append((raw, expected, got)) }
            if raw == UInt16.max { break }
        }
        let detail = "the x86_64 half->float fallback disagrees with Float16 on "
            + "\(mismatches.count) of 65536 patterns, e.g. "
            + mismatches.prefix(3).map { "0x\(String($0.0, radix: 16)): \($0.2) != \($0.1)" }.joined(separator: ", ")
        #expect(mismatches.isEmpty, "\(detail)")
    }

    @Test("float -> half matches Float16, including ties and subnormals")
    func bitsExhaustive() {
        // Every half value round-tripped through Float is exactly representable, so
        // this covers the whole output domain including subnormals and both zeros.
        var mismatches: [(Float, UInt16, UInt16)] = []
        for raw in UInt16.min...UInt16.max {
            let f = Float(Float16(bitPattern: raw))
            if f.isNaN { if raw == UInt16.max { break }; continue }
            let expected = Float16(f).bitPattern
            let got = Self.fallbackBits(f)
            if got != expected { mismatches.append((f, expected, got)) }
            if raw == UInt16.max { break }
        }
        #expect(mismatches.isEmpty, "\(mismatches.count) exact-value mismatches, e.g. \(mismatches.prefix(3))")
    }

    @Test("float -> half rounds the hard cases the way the hardware does")
    func bitsRounding() {
        // Values that are NOT exactly representable: midpoints between neighbouring
        // halves (ties-to-even), the overflow edge, and the subnormal boundary —
        // where a naive truncating implementation silently differs.
        var probes: [Float] = [0, -0, 1e-8, -1e-8, 5.96e-8, 6.1e-5, 65504, 65520, 65536,
                               -65504, -65536, .infinity, -.infinity, 0.1, -0.1, 1.0 / 3.0]
        for raw in stride(from: UInt16(0), through: UInt16(0x7BFF), by: 97) {
            let a = Float(Float16(bitPattern: raw))
            let b = Float(Float16(bitPattern: raw &+ 1))
            probes.append((a + b) / 2)          // exact midpoint → tie
            probes.append(a + (b - a) * 0.4)
            probes.append(a + (b - a) * 0.6)
        }
        var mismatches: [(Float, UInt16, UInt16)] = []
        for f in probes where !f.isNaN {
            let expected = Float16(f).bitPattern
            let got = Self.fallbackBits(f)
            if got != expected { mismatches.append((f, expected, got)) }
        }
        let detail = "\(mismatches.count) of \(probes.count) rounding probes differ from the "
            + "hardware, e.g. \(mismatches.prefix(3).map { "\($0.0): got 0x\(String($0.2, radix: 16)) want 0x\(String($0.1, radix: 16))" })"
        #expect(mismatches.isEmpty, "\(detail)")
    }

    @Test("Half routes to the same answer as Float16 on this machine")
    func liveAgreement() {
        for raw in stride(from: UInt16(0), through: UInt16(0xFBFF), by: 13) {
            let expected = Float(Float16(bitPattern: raw))
            if expected.isNaN { continue }
            #expect(Half.toFloat(raw).bitPattern == expected.bitPattern)
            #expect(Half.bits(expected) == Float16(expected).bitPattern)
        }
    }
}
