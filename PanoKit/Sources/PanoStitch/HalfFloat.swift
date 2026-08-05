import Foundation

/// IEEE-754 binary16 conversion that compiles on every architecture.
///
/// `Float16` is unavailable on x86_64, and the engine's tile paths are built on
/// half-float storage — so five call sites were enough to make the whole package
/// fail to compile for Intel:
///
///     Value of type 'Float16' has no member 'bitPattern'
///     CompileSwift normal x86_64 (in target 'PanoStitch' from project 'PanoKit')
///
/// That is not a hypothetical portability concern, it is what Xcode Cloud hit. It
/// could not be fixed with a build setting either: SwiftPM package targets are
/// built as their own project and do NOT inherit the host project's `ARCHS`, so
/// setting arm64 at both the target and project level left the package still
/// compiling x86_64.
///
/// On arm64 both directions are the hardware `Float16` conversion, so nothing about
/// the shipping build changes — the fallback is dead code there. It exists so the
/// package COMPILES anywhere; whether it can also LINK anywhere is a separate
/// question (the vendored OpenCV has no x86_64 slice).
///
/// The fallback is verified against `Float16` itself over the entire 16-bit domain
/// in `HalfFloatTests`, which is the only honest way to trust a conversion that the
/// machine writing it never executes.
enum Half {

    /// binary16 bit pattern → Float.
    @inline(__always)
    static func toFloat(_ bits: UInt16) -> Float {
        #if arch(arm64)
        return Float(Float16(bitPattern: bits))
        #else
        let sign = UInt32(bits & 0x8000) << 16
        let exp  = UInt32((bits >> 10) & 0x1F)
        var mant = UInt32(bits & 0x03FF)
        if exp == 0 {
            if mant == 0 { return Float(bitPattern: sign) }      // ±0
            // Subnormal: normalise by shifting until the implicit bit appears,
            // decrementing the exponent to match.
            // e counts the shifts needed to bring the implicit bit into place.
            // Starting at -1 (decrementing before the first test) makes it one too
            // small and halves every subnormal — caught by the exhaustive test.
            var e: Int32 = 0
            repeat { mant <<= 1; e -= 1 } while (mant & 0x0400) == 0
            mant &= 0x03FF
            let fe = UInt32(Int32(127 - 15 + 1) + e)
            return Float(bitPattern: sign | (fe << 23) | (mant << 13))
        }
        if exp == 0x1F {                                          // Inf / NaN
            return Float(bitPattern: sign | 0x7F80_0000 | (mant << 13))
        }
        return Float(bitPattern: sign | ((exp + 112) << 23) | (mant << 13))
        #endif
    }

    /// Float → binary16 bit pattern, round-to-nearest-even (what the hardware does).
    @inline(__always)
    static func bits(_ value: Float) -> UInt16 {
        #if arch(arm64)
        return Float16(value).bitPattern
        #else
        let x = value.bitPattern
        let sign = UInt16((x >> 16) & 0x8000)
        let fexp = Int((x >> 23) & 0xFF)
        let fmant = x & 0x007F_FFFF
        if fexp == 0xFF {                                         // Inf / NaN
            return sign | 0x7C00 | (fmant != 0 ? 0x0200 : 0)      // quiet NaN keeps a payload bit
        }
        let e = fexp - 127 + 15
        if e >= 0x1F { return sign | 0x7C00 }                     // overflow → Inf
        if e <= 0 {
            if e < -10 { return sign }                            // far below subnormal → ±0
            // Subnormal: restore the implicit bit and shift, rounding half-up-even.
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
        // Ties to even; a carry out of the mantissa correctly bumps the exponent.
        if low > 0x1000 || (low == 0x1000 && (h & 1) == 1) { h &+= 1 }
        return sign | h
        #endif
    }
}
