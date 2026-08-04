import Testing
import Foundation
import CoreImage
import CoreGraphics
@testable import PanoCore

struct CorrectionTests {
    private let img = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 400, height: 200))

    @Test("Identity correction leaves the image unchanged")
    func identity() {
        let c = PanoCorrection()
        #expect(c.isIdentity)
        #expect(c.apply(to: img).extent.width == 400)
    }

    @Test("Crop reduces the extent by the inset fractions")
    func crop() {
        var c = PanoCorrection()
        c.cropLeft = 0.1; c.cropRight = 0.1; c.cropTop = 0.25; c.cropBottom = 0.25
        let out = c.apply(to: img).extent
        #expect(abs(out.width - 320) <= 2)   // 400 * 0.8
        #expect(abs(out.height - 100) <= 2)  // 200 * 0.5
        #expect(out.minX == 0 && out.minY == 0)
    }

    /// `autoInscribe` derives cropTop/cropBottom from a top-down mask, so which edge
    /// each inset actually trims is a contract, not a detail. The existing crop test
    /// uses symmetric insets and would not notice them being swapped.
    @Test("cropTop trims the TOP edge, cropBottom the bottom (asymmetric)")
    func cropEdgesAreNotSwapped() {
        let w = 16, h = 16
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let o = (y * w + x) * 4
            if y < h / 2 { buf[o] = 255 } else { buf[o + 2] = 255 }   // red top, blue bottom
            buf[o + 3] = 255
        } }
        let cg = Self.image(fromTopDown: buf, w: w, h: h)

        var c = PanoCorrection(); c.cropTop = 0.5          // remove the RED top half
        let out = c.apply(to: CIImage(cgImage: cg))
        let rendered = CIContext().createCGImage(out, from: out.extent)!
        #expect(rendered.height == h / 2)
        let red = Self.rowMeans(rendered, channel: 0), blue = Self.rowMeans(rendered, channel: 2)
        #expect(blue.allSatisfy { $0 > 200 } && red.allSatisfy { $0 < 60 },
                "cropTop must keep the BLUE bottom half (red=\(red) blue=\(blue))")
    }

    @Test("Corner pull changes geometry without crashing")
    func perspective() {
        var c = PanoCorrection()
        c.cornerOffsets[0] = CGPoint(x: 0.1, y: -0.05)
        #expect(!c.isIdentity)
        let out = c.apply(to: img)
        #expect(out.extent.width > 0 && out.extent.height > 0)
    }

    @Test("Equirect reorient: identity is a no-op, rotations resample")
    func equirectReorient() {
        // A small equirect (2:1) with a recognizable horizontal gradient.
        let w = 64, h = 32
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [CGColor(red: 1, green: 0, blue: 0, alpha: 1),
                                       CGColor(red: 0, green: 0, blue: 1, alpha: 1)] as CFArray,
                              locations: [0, 1])!
        ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: w, y: 0), options: [])
        let cg = ctx.makeImage()!

        // Identity → unchanged size, returns input.
        var c = PanoCorrection()
        #expect(c.reorient(cg).width == w && c.reorient(cg).height == h)
        #expect(c.isIdentity)

        // A yaw spin keeps the size and changes isIdentity.
        c.reorientYaw = 90
        #expect(!c.isIdentity)
        let out = c.reorient(cg)
        #expect(out.width == w && out.height == h)

        // 360° yaw ≈ identity (sampling wraps): center pixel ~ unchanged.
        var full = PanoCorrection(); full.reorientYaw = 360
        let r = EquirectReorient.rotation(yawDeg: 360, pitchDeg: 0, rollDeg: 0)
        #expect(abs(r.columns.0.x - 1) < 1e-6)   // cos(360°) ≈ 1
    }

    @Test("Reorient does not vertically flip (top stays on top under yaw)")
    func reorientNoFlip() {
        let w = 32, h = 16, bpr = w * 4
        let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let space = CGColorSpaceCreateDeviceRGB()
        // Top-down buffer: top half red, bottom half blue.
        var buf = [UInt8](repeating: 0, count: bpr * h)
        for y in 0..<h { for x in 0..<w {
            let o = (y * w + x) * 4
            if y < h / 2 { buf[o] = 255; buf[o + 3] = 255 } else { buf[o + 2] = 255; buf[o + 3] = 255 }
        } }
        let prov = CGDataProvider(data: Data(buf) as CFData)!
        let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bpr,
                         space: space, bitmapInfo: CGBitmapInfo(rawValue: bitmap), provider: prov,
                         decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        var c = PanoCorrection(); c.reorientYaw = 30   // pure horizontal spin: vertical stays put
        let out = c.reorient(cg)

        // Read back top-down. NOTE: a plain `draw` into a CGBitmapContext already
        // lands row 0 = the image's TOP scanline. This read-back used to add
        // `translateBy(0, h) + scaleBy(1, -1)`, which inverted it — exactly
        // cancelling the identical inversion inside `EquirectReorient.apply`, so this
        // test passed green while the shipped app mirrored every reorientation.
        var rb = [UInt8](repeating: 0, count: bpr * h)
        let rctx = CGContext(data: &rb, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
                             space: space, bitmapInfo: bitmap)!
        rctx.draw(out, in: CGRect(x: 0, y: 0, width: w, height: h))
        let topO = (2 * w + w / 2) * 4, botO = ((h - 3) * w + w / 2) * 4
        #expect(rb[topO] > rb[topO + 2], "top must stay RED (r=\(rb[topO]) b=\(rb[topO + 2])) — flipped if blue")
        #expect(rb[botO + 2] > rb[botO], "bottom must stay BLUE")
    }

    /// The flip regression, pinned WITHOUT depending on which vertical convention is
    /// "right": decode the input and the output through the *same* decoder and require
    /// a yaw-only reorientation (a pure horizontal spin) to leave the row order alone.
    /// Any mirror inside `apply` — decode flipped but encode not, or vice versa — shows
    /// up as reversed rows no matter what convention the decoder itself uses.
    @Test("Reorient round-trips through one decoder without flipping")
    func reorientRoundTripsThroughOneDecoderWithoutFlipping() {
        let w = 64, h = 32
        // Vertical ramp in RED (catches any mirror) + horizontal ramp in BLUE (proves
        // the yaw actually resampled rather than short-circuiting to a passthrough).
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let o = (y * w + x) * 4
            buf[o] = UInt8(y * 255 / (h - 1))
            buf[o + 2] = UInt8(x * 255 / (w - 1))
            buf[o + 3] = 255
        } }
        let cg = Self.image(fromTopDown: buf, w: w, h: h)

        var c = PanoCorrection(); c.reorientYaw = 90
        let out = c.reorient(cg)
        #expect(out.width == w && out.height == h)

        let before = Self.rowMeans(cg, channel: 0), after = Self.rowMeans(out, channel: 0)
        // Row order preserved: the red ramp must still climb top → bottom.
        #expect(after.first! < after.last!,
                "vertical ramp inverted — reorient mirrored the image (first=\(after.first!) last=\(after.last!))")
        for y in 0..<h {
            #expect(abs(after[y] - before[y]) <= 6,
                    "row \(y) moved vertically under a yaw-only spin: \(before[y]) → \(after[y])")
        }
        // …and the spin really happened (blue ramp shifted horizontally).
        let colBefore = Self.columnMeans(cg, channel: 2), colAfter = Self.columnMeans(out, channel: 2)
        #expect(zip(colBefore, colAfter).contains { abs($0 - $1) > 20 }, "yaw=90 did not spin the image")
    }

    /// Reorient's vertical direction is a real contract (row 0 is the ZENITH), not an
    /// accident of the buffer convention: a positive pitch must resample the centre of
    /// the output from ABOVE the equator, i.e. move content downward. With the decode
    /// mirrored this ran backwards, which is why the flip hid for so long.
    @Test("Reorient pitch samples from above the equator (vertical direction is pinned)")
    func reorientPitchDirection() {
        let w = 64, h = 32
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let o = (y * w + x) * 4
            buf[o] = UInt8(y * 255 / (h - 1))   // dark at top, bright at bottom
            buf[o + 3] = 255
        } }
        let cg = Self.image(fromTopDown: buf, w: w, h: h)

        var c = PanoCorrection(); c.reorientPitch = 20
        // Sample ON the prime meridian (x = w/2, where longitude ≈ 0). A pitch tilts the
        // sphere about the x-axis, so the shift is +p at lon 0 and −p at lon 180 — a
        // whole-row mean averages it back to zero and measures nothing.
        let base = Self.pixel(cg, x: w / 2, y: h / 2, channel: 0)
        let mid = Self.pixel(c.reorient(cg), x: w / 2, y: h / 2, channel: 0)
        #expect(mid < base - 10,
                "positive pitch must pull content down from above the equator (centre \(base) → \(mid))")
    }

    // MARK: - Orientation helpers (one decoder, used for both sides of a comparison)

    /// Build a CGImage from an explicitly top-down RGBA8 buffer. `CGImage(provider:)`
    /// is unambiguous: the first row of data IS the top scanline.
    private static func image(fromTopDown buf: [UInt8], w: Int, h: Int) -> CGImage {
        let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: bitmap),
                       provider: CGDataProvider(data: Data(buf) as CFData)!,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    /// Decode to RGBA8. A plain `draw` into a CGBitmapContext puts row 0 at the top —
    /// no y-flip transform. Both sides of every comparison go through this one function.
    private static func decode(_ cg: CGImage) -> [UInt8] {
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmap)!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return px
    }

    private static func pixel(_ cg: CGImage, x: Int, y: Int, channel: Int) -> Double {
        Double(decode(cg)[(y * cg.width + x) * 4 + channel])
    }

    private static func rowMeans(_ cg: CGImage, channel: Int) -> [Double] {
        let w = cg.width, h = cg.height, px = decode(cg)
        return (0..<h).map { y in
            (0..<w).reduce(0.0) { $0 + Double(px[(y * w + $1) * 4 + channel]) } / Double(w)
        }
    }

    private static func columnMeans(_ cg: CGImage, channel: Int) -> [Double] {
        let w = cg.width, h = cg.height, px = decode(cg)
        return (0..<w).map { x in
            (0..<h).reduce(0.0) { $0 + Double(px[($1 * w + x) * 4 + channel]) } / Double(h)
        }
    }

    @Test("Largest inscribed rectangle finds the biggest valid box")
    func inscribedRect() {
        // 6×4 mask, full except an invalid notch in the top-left 2×1 corner.
        let w = 6, h = 4
        var mask = [Bool](repeating: true, count: w * h)
        mask[0] = false; mask[1] = false                 // top row, two invalid cells
        let r = InscribedRect.largest(mask: mask, width: w, height: h)
        #expect(r != nil)
        // Biggest solid box is rows 1–3 full width (6×3 = 18) — beats the 4-wide top band.
        #expect(r?.height == 3 && r?.width == 6, "got \(String(describing: r))")
        #expect(r?.y == 1)
    }

    @Test("Inscribed rectangle is nil for an empty mask")
    func inscribedEmpty() {
        #expect(InscribedRect.largest(mask: [Bool](repeating: false, count: 9), width: 3, height: 3) == nil)
    }

    @Test("applyGeometry leaves the crop out (full extent preserved)")
    func geometryNoCrop() {
        var c = PanoCorrection()
        c.cropLeft = 0.3; c.cropRight = 0.3
        let g = c.applyGeometry(to: img)
        #expect(g.extent.width == 400)   // crop not applied by applyGeometry
    }

    @Test("Horizon bend arches at center, anchored at edges, sign follows amplitude")
    func horizonBendCurve() {
        var c = PanoCorrection()
        #expect(c.isIdentity)
        c.horizonBend = 0.2
        #expect(!c.isIdentity)
        let h = 1000.0
        let center = c.bendDisplacement(at: 0.5, height: h)
        let edge = c.bendDisplacement(at: 0.0, height: h)
        #expect(abs(center - 200) <= 1)        // 0.2 * 1000 at the peak
        #expect(abs(edge) <= 1)                // pinned at the edge
        #expect(c.bendDisplacement(at: 0.25, height: h) > 0)  // smooth hump in between
        c.horizonBend = -0.2
        #expect(c.bendDisplacement(at: 0.5, height: h) < 0)   // down bows negative
    }

    @Test("Bend re-centers the arch peak")
    func horizonBendOffCenter() {
        var c = PanoCorrection()
        c.horizonBend = 0.2; c.horizonBendCenter = 0.25
        #expect(c.bendDisplacement(at: 0.25, height: 1000) > c.bendDisplacement(at: 0.5, height: 1000))
    }

    @Test("Bend renders a CGImage of the same size with no bend = passthrough")
    func bendPassthrough() {
        let cg = CIContext().createCGImage(img, from: img.extent)!
        let c = PanoCorrection()
        #expect(c.bend(cg).width == cg.width && c.bend(cg).height == cg.height)
        var b = PanoCorrection(); b.horizonBend = 0.15
        let out = b.bend(cg)
        #expect(out.width == cg.width && out.height == cg.height)
    }
}
