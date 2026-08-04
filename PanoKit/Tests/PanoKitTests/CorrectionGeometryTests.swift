import Testing
import Foundation
import CoreGraphics
import CoreImage
import simd
@testable import PanoCore

/// Proves the composed inverse map (`CorrectionGeometry`) really is the chain it
/// claims to replace.
///
/// ## The method: a self-describing image
///
/// Every test here renders a **coordinate ramp** — a 16-bit image whose red channel
/// encodes its own column and whose green channel encodes its own row — through the
/// legacy stage, then reads the output back and *decodes the source coordinate* each
/// output pixel came from. Comparing that against `CorrectionGeometry`'s answer tests
/// the geometry directly, to a fraction of a pixel, and says nothing about resampling
/// kernels (a linear ramp is preserved exactly by any sane one).
///
/// It is also **convention-independent** in the way this codebase has repeatedly been
/// bitten by: the ramp is decoded through exactly one decoder, so a flip cannot cancel
/// itself out. `EquirectReorient` once passed a round-trip test while producing
/// mirrored output for precisely that reason, and `CorrectionModel.autoInscribe` had
/// the same bug swapping `cropTop`/`cropBottom`.
///
/// ## The measured orientation convention
///
/// Probed with an image whose top and bottom rows differ:
///
///  * `CGContext.draw` with the identity CTM → backing **row 0 is the image's TOP**
///    row. The bitmap backing store is top-down even though CoreGraphics' drawing
///    space is bottom-left.
///  * Adding `translateBy(0, h) + scaleBy(1, -1)` makes the buffer **bottom-up**. So
///    `ImageIngest.decodeRGBA8`'s doc comment ("top-left origin: texel (0,0) = top
///    row") describes the opposite of what that code produces — the flip is what makes
///    it bottom-up. It round-trips consistently with the texture upload, so nothing is
///    broken there, but the comment is wrong.
///  * `CIContext.render(toBitmap:bounds:)` → row 0 is the TOP of `bounds` (max y).
///  * `CGImage.cropping(to:)` measures its rect from the **top**.
///
/// `CorrectionGeometry` and `MappedPlane` are top-down throughout, with no flip
/// anywhere, and `conventionProbe` below pins that empirically rather than by comment.
@Suite struct CorrectionGeometryTests {

    // MARK: - Ramp fixture

    static let rampW = 512, rampH = 320
    /// Column and row are stored scaled up into 16 bits so the recovered coordinate is
    /// good to ~1/120 px, far below any tolerance asserted here.
    static let scaleX = 120.0, scaleY = 200.0

    static func makeRamp(width: Int = rampW, height: Int = rampH) -> CGImage {
        var px = [UInt16](repeating: 0, count: width * height * 4)
        for r in 0..<height {
            for c in 0..<width {
                let o = (r * width + c) * 4
                px[o] = UInt16(Double(c) * scaleX)
                px[o + 1] = UInt16(Double(r) * scaleY)
                px[o + 2] = 0
                px[o + 3] = 65535
            }
        }
        let data = px.withUnsafeBufferPointer { Data(buffer: $0) } as CFData
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
                       bytesPerRow: width * 8, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: info),
                       provider: CGDataProvider(data: data)!, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)!
    }

    /// Colour management OFF — the ramp values must survive the render untouched.
    static let ciContext = CIContext(options: [.useSoftwareRenderer: true, .workingColorSpace: NSNull()])

    struct Rendered {
        var px: [Float]; var w: Int; var h: Int
        /// The **top-down** source coordinate that landed at output pixel (c, r), or nil
        /// where the output is transparent. Pixel centres, so (col + 0.5, row + 0.5).
        func source(_ c: Int, _ r: Int) -> SIMD2<Double>? {
            let o = (r * w + c) * 4
            guard Double(px[o + 3]) > 0.995 else { return nil }
            let col = Double(px[o]) * 65535.0 / CorrectionGeometryTests.scaleX
            let row = Double(px[o + 1]) * 65535.0 / CorrectionGeometryTests.scaleY
            return SIMD2(col + 0.5, row + 0.5)
        }
    }

    static func renderCI(_ img: CIImage) -> Rendered {
        let b = img.extent
        let w = Int(b.width.rounded()), h = Int(b.height.rounded())
        var px = [Float](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBytes { raw in
            ciContext.render(img, toBitmap: raw.baseAddress!, rowBytes: w * 16, bounds: b,
                             format: .RGBAf, colorSpace: nil)
        }
        return Rendered(px: px, w: w, h: h)
    }

    // MARK: - The convention, measured

    @Test("Buffer origin convention is top-down, and the flip is what inverts it")
    func conventionProbe() {
        // A probe image whose first and last rows are unmistakably different.
        let w = 4, h = 8
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        for r in 0..<h {
            for c in 0..<w {
                let o = (r * w + c) * 4
                bytes[o] = UInt8(r * 30); bytes[o + 1] = 0; bytes[o + 2] = 0; bytes[o + 3] = 255
            }
        }
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: info),
                         provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
                         shouldInterpolate: false, intent: .defaultIntent)!

        func draw(flip: Bool) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: w * h * 4)
            let ctx = CGContext(data: &out, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)!
            if flip { ctx.translateBy(x: 0, y: CGFloat(h)); ctx.scaleBy(x: 1, y: -1) }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return out
        }
        // Plain draw: row 0 of the backing store holds the image's TOP row (red = 0).
        #expect(draw(flip: false)[0] == 0, "a plain draw should land the top scanline in row 0")
        #expect(draw(flip: false)[(h - 1) * w * 4] == UInt8((h - 1) * 30))
        // The familiar flip produces a BOTTOM-UP buffer — the opposite of what
        // `ImageIngest.decodeRGBA8`'s comment claims for it.
        #expect(draw(flip: true)[0] == UInt8((h - 1) * 30), "the flip should invert the buffer")

        // `MappedPlane` must agree with the plain draw, and the renderer must round-trip
        // an identity correction unchanged — read back through ONE decoder, so a double
        // inversion cannot hide.
        let plane = MappedPlane.inMemory(cg)!
        #expect(plane.pixel(col: 0, row: 0).x == 0)
        #expect(abs(plane.pixel(col: 0, row: h - 1).x - Float(h - 1) * 30 / 255) < 0.01)

        let out = CorrectionRenderer.renderInMemory(PanoCorrection(), source: cg)!
        let backPlane = MappedPlane.inMemory(out)!
        #expect(backPlane.pixel(col: 0, row: 0).x == 0, "identity render must not flip the image")
        #expect(abs(backPlane.pixel(col: 0, row: h - 1).x - Float(h - 1) * 30 / 255) < 0.01)
    }

    // MARK: - CIStraightenFilter

    @Test("The straighten model reproduces CIStraightenFilter's own inverse map",
          arguments: [0.05, 0.2, -0.35, 0.26])
    func straightenMatchesCoreImage(angle: Double) {
        let ramp = Self.makeRamp()
        var c = PanoCorrection()
        c.straightenRadians = Float(angle)
        let legacy = Self.renderCI(c.apply(to: CIImage(cgImage: ramp)))
        let geo = CorrectionGeometry(c, sourceWidth: ramp.width, sourceHeight: ramp.height)

        // The filter crops back to the input extent, so the output is the same size.
        #expect(geo.outputWidth == ramp.width && geo.outputHeight == ramp.height)
        #expect(legacy.w == geo.outputWidth && legacy.h == geo.outputHeight)

        var worst = 0.0, n = 0
        for r in stride(from: 8, to: legacy.h - 8, by: 13) {
            for cc in stride(from: 8, to: legacy.w - 8, by: 17) {
                guard let want = legacy.source(cc, r), let got = geo.stage1Point(col: cc, row: r) else { continue }
                worst = max(worst, max(abs(want.x - got.x), abs(want.y - got.y))); n += 1
            }
        }
        #expect(n > 300, "the sampling grid should be dense enough to mean something")
        // 0.05 px: the ramp's own 16-bit quantisation is ~0.008 px, so this is two orders
        // of magnitude tighter than a sign or origin error could possibly survive.
        #expect(worst < 0.05, "straighten inverse map is off by \(worst) px at angle \(angle)")
    }

    @Test("The cover scale is what keeps the straightened extent unchanged")
    func straightenScaleIsTheCoverScale() {
        // Both edge constraints, and the larger one winning, are what stops the rotated
        // rectangle showing transparent corners inside the preserved extent.
        let s = CorrectionGeometry.straightenCoverScale(width: 512, height: 320, angle: 0.2)
        let c = abs(cos(0.2)), sn = abs(sin(0.2))
        #expect(abs(s - max((512 * c + 320 * sn) / 512, (320 * c + 512 * sn) / 320)) < 1e-12)
        #expect(CorrectionGeometry.straightenCoverScale(width: 512, height: 320, angle: 0) == 1)
    }

    // MARK: - CIPerspectiveTransform

    @Test("The perspective model reproduces CIPerspectiveTransform's extent and inverse map")
    func perspectiveMatchesCoreImage() {
        let ramp = Self.makeRamp()
        var c = PanoCorrection()
        c.cornerOffsets = [CGPoint(x: 0.10, y: -0.05), CGPoint(x: -0.08, y: 0.03),
                           CGPoint(x: 0.04, y: 0.06), CGPoint(x: -0.02, y: -0.07)]
        let legacy = Self.renderCI(c.apply(to: CIImage(cgImage: ramp)))
        let geo = CorrectionGeometry(c, sourceWidth: ramp.width, sourceHeight: ramp.height)

        // Core Image reports the INTEGRAL bounding box of the quad; so must we.
        #expect(geo.outputWidth == legacy.w, "perspective output width \(geo.outputWidth) != CI's \(legacy.w)")
        #expect(geo.outputHeight == legacy.h, "perspective output height \(geo.outputHeight) != CI's \(legacy.h)")

        var worst = 0.0, n = 0
        for r in stride(from: 2, to: legacy.h - 2, by: 11) {
            for cc in stride(from: 2, to: legacy.w - 2, by: 13) {
                guard let want = legacy.source(cc, r) else { continue }
                // Skip the quad boundary: partial coverage blends an edge pixel with
                // transparency, which moves the DECODED coordinate even though the
                // geometry is right.
                guard want.x > 2, want.x < Double(ramp.width) - 2,
                      want.y > 2, want.y < Double(ramp.height) - 2 else { continue }
                guard let got = geo.stage1Point(col: cc, row: r) else { continue }
                worst = max(worst, max(abs(want.x - got.x), abs(want.y - got.y))); n += 1
            }
        }
        #expect(n > 300)
        #expect(worst < 0.05, "perspective inverse map is off by \(worst) px")
    }

    @Test("Straighten composed with perspective still matches Core Image")
    func straightenAndPerspectiveCompose() {
        let ramp = Self.makeRamp()
        var c = PanoCorrection()
        c.straightenRadians = -0.13
        c.cornerOffsets = [CGPoint(x: 0.06, y: 0.02), CGPoint(x: -0.05, y: -0.04),
                           CGPoint(x: 0.03, y: 0.05), CGPoint(x: -0.07, y: -0.02)]
        let legacy = Self.renderCI(c.apply(to: CIImage(cgImage: ramp)))
        let geo = CorrectionGeometry(c, sourceWidth: ramp.width, sourceHeight: ramp.height)
        #expect(geo.outputWidth == legacy.w && geo.outputHeight == legacy.h)

        var worst = 0.0, n = 0
        for r in stride(from: 2, to: legacy.h - 2, by: 11) {
            for cc in stride(from: 2, to: legacy.w - 2, by: 13) {
                guard let want = legacy.source(cc, r) else { continue }
                guard want.x > 3, want.x < Double(ramp.width) - 3,
                      want.y > 3, want.y < Double(ramp.height) - 3 else { continue }
                guard let got = geo.stage1Point(col: cc, row: r) else { continue }
                worst = max(worst, max(abs(want.x - got.x), abs(want.y - got.y))); n += 1
            }
        }
        #expect(n > 200)
        #expect(worst < 0.05, "composed straighten·perspective is off by \(worst) px")
    }

    // MARK: - Crop, and crop composed with the rest

    @Test("Crop is a translation of the map, and does not move the geometry under it")
    func cropIsATranslation() {
        let ramp = Self.makeRamp()
        var c = PanoCorrection()
        c.straightenRadians = 0.17
        // Integral insets on a 512×320 extent so the crop rect lands on pixel boundaries
        // and Core Image's extent rounding cannot introduce a sub-pixel offset of its own.
        c.cropLeft = 0.125; c.cropRight = 0.25; c.cropTop = 0.1; c.cropBottom = 0.2
        let legacy = Self.renderCI(c.apply(to: CIImage(cgImage: ramp)))
        let geo = CorrectionGeometry(c, sourceWidth: ramp.width, sourceHeight: ramp.height)
        #expect(geo.outputWidth == 512 - 64 - 128 && geo.outputHeight == 320 - 32 - 64)
        #expect(legacy.w == geo.outputWidth && legacy.h == geo.outputHeight)

        var worst = 0.0, n = 0
        for r in stride(from: 4, to: legacy.h - 4, by: 7) {
            for cc in stride(from: 4, to: legacy.w - 4, by: 11) {
                guard let want = legacy.source(cc, r), let got = geo.stage1Point(col: cc, row: r) else { continue }
                worst = max(worst, max(abs(want.x - got.x), abs(want.y - got.y))); n += 1
            }
        }
        #expect(n > 300)
        #expect(worst < 0.05, "crop·straighten is off by \(worst) px")

        // cropTop must trim the TOP. Row 0 of the cropped output should come from a
        // source row 32 px further down than row 0 of the uncropped output — the exact
        // failure mode `autoInscribe` shipped when its mask was read bottom-up.
        var uncropped = c; uncropped.cropLeft = 0; uncropped.cropRight = 0
        uncropped.cropTop = 0; uncropped.cropBottom = 0
        let g0 = CorrectionGeometry(uncropped, sourceWidth: ramp.width, sourceHeight: ramp.height)
        let a = g0.stage1Point(col: 64, row: 32)!
        let b = geo.stage1Point(col: 0, row: 0)!
        #expect(abs(a.x - b.x) < 1e-9 && abs(a.y - b.y) < 1e-9,
                "cropTop/cropLeft must translate the map by exactly the inset")
    }

    // MARK: - rotate

    @Test("rotate⁻¹ is the exact inverse of PanoCorrection.rotate", arguments: [1, 2, 3])
    func rotateInverseMatchesLegacy(quarters: Int) {
        // A small asymmetric image so a wrong quadrant cannot pass by symmetry.
        let w = 7, h = 5
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        for r in 0..<h {
            for cc in 0..<w {
                let o = (r * w + cc) * 4
                bytes[o] = UInt8(cc * 30 + 1); bytes[o + 1] = UInt8(r * 50 + 1); bytes[o + 2] = 0; bytes[o + 3] = 255
            }
        }
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: info),
                         provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
                         shouldInterpolate: false, intent: .defaultIntent)!

        var c = PanoCorrection(); c.rotationQuarters = quarters
        let legacy = MappedPlane.inMemory(c.rotate(cg))!
        let geo = CorrectionGeometry(c, sourceWidth: w, sourceHeight: h)
        let source = MappedPlane.inMemory(cg)!
        #expect(legacy.width == geo.rotatedWidth && legacy.height == geo.rotatedHeight)

        for r in 0..<legacy.height {
            for cc in 0..<legacy.width {
                let s = geo.sourceIndex(stage1Col: cc, stage1Row: r)
                let want = source.pixel(col: s.col, row: s.row)
                let got = legacy.pixel(col: cc, row: r)
                #expect(abs(want.x - got.x) < 0.01 && abs(want.y - got.y) < 0.01,
                        "q\(quarters): out(\(cc),\(r)) should be src(\(s.col),\(s.row))")
            }
        }
    }

    // MARK: - reorient

    @Test("The composed reorient matches EquirectReorient pixel for pixel")
    func reorientMatchesLegacy() {
        // 2:1 equirect with structure at every latitude and longitude.
        let w = 128, h = 64
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        var rng: UInt64 = 0x243F6A8885A308D3
        for i in 0..<(w * h) {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17
            bytes[i * 4] = UInt8(truncatingIfNeeded: rng)
            bytes[i * 4 + 1] = UInt8(truncatingIfNeeded: rng >> 8)
            bytes[i * 4 + 2] = UInt8(truncatingIfNeeded: rng >> 16)
            bytes[i * 4 + 3] = 255
        }
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: info),
                         provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
                         shouldInterpolate: false, intent: .defaultIntent)!

        var c = PanoCorrection()
        c.reorientYaw = 37; c.reorientPitch = -11; c.reorientRoll = 6
        let legacy = MappedPlane.inMemory(c.reorient(cg))!
        let composed = MappedPlane.inMemory(CorrectionRenderer.renderInMemory(c, source: cg)!)!
        #expect(composed.width == w && composed.height == h)

        var worst: Float = 0
        for r in 0..<h {
            for cc in 0..<w {
                let a = legacy.pixel(col: cc, row: r), b = composed.pixel(col: cc, row: r)
                for k in 0..<3 { worst = max(worst, abs(a[k] - b[k])) }
            }
        }
        // Both do the identical bilinear resample of the identical sphere rotation; the
        // only difference is Double vs Float accumulation, which can only move a rounded
        // 8-bit sample by one least-significant bit. Anything larger is a real divergence
        // — a mirrored decode, say, would show up as ~1.0 here.
        #expect(worst <= 1.5 / 255, "composed reorient differs from EquirectReorient by \(worst * 255) levels")
    }

    @Test("Reorient composed with crop crops the reoriented image, not the original")
    func reorientComposedWithCrop() {
        let w = 128, h = 64
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        for r in 0..<h {
            for cc in 0..<w {
                let o = (r * w + cc) * 4
                bytes[o] = UInt8(cc * 2 % 256); bytes[o + 1] = UInt8(r * 4 % 256)
                bytes[o + 2] = 0; bytes[o + 3] = 255
            }
        }
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: info),
                         provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
                         shouldInterpolate: false, intent: .defaultIntent)!

        var c = PanoCorrection()
        c.reorientYaw = 40; c.reorientPitch = 5
        c.cropLeft = 0.25; c.cropTop = 0.125; c.cropRight = 0.125; c.cropBottom = 0.25
        let geo = CorrectionGeometry(c, sourceWidth: w, sourceHeight: h)
        #expect(geo.outputWidth == 128 - 32 - 16 && geo.outputHeight == 64 - 8 - 16)

        // The crop must be applied AFTER the sphere resample — i.e. output (0,0) must be
        // whatever the *reoriented* image has at (32, 8), not what the source has there.
        var uncropped = c
        uncropped.cropLeft = 0; uncropped.cropTop = 0; uncropped.cropRight = 0; uncropped.cropBottom = 0
        let full = MappedPlane.inMemory(CorrectionRenderer.renderInMemory(uncropped, source: cg)!)!
        let cropped = MappedPlane.inMemory(CorrectionRenderer.renderInMemory(c, source: cg)!)!
        for (r, cc) in [(0, 0), (3, 9), (20, 40), (39, 79)] {
            let a = full.pixel(col: cc + 32, row: r + 8)
            let b = cropped.pixel(col: cc, row: r)
            #expect(abs(a.x - b.x) < 0.01 && abs(a.y - b.y) < 0.01,
                    "crop must translate the reoriented image at (\(cc),\(r))")
        }
    }

    // MARK: - bend

    @Test("bend shifts each column by its own displacement, in the right direction")
    func bendDirection() {
        let w = 64, h = 64
        // A single bright row so the shift is unambiguous.
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        for r in 0..<h {
            for cc in 0..<w {
                let o = (r * w + cc) * 4
                bytes[o] = r == 32 ? 255 : 0; bytes[o + 3] = 255
            }
        }
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: info),
                         provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
                         shouldInterpolate: false, intent: .defaultIntent)!

        var c = PanoCorrection()
        c.horizonBend = 0.125          // 8 px at the centre of a 64-px-tall image
        let geo = CorrectionGeometry(c, sourceWidth: w, sourceHeight: h)
        // output(x, r) = input(x, r + d(x)), evaluated at the pixel CENTRE. Note d is a
        // raised cosine over the continuous width, so it reaches its exact peak at x = w/2
        // and exact zero at x = 0 — neither of which is a pixel centre. Comparing against
        // `bendDisplacement` itself keeps this a test of the composition rather than a
        // restatement of the arithmetic with the same off-by-half baked in.
        for (col, row) in [(32, 24), (0, 24), (63, 40), (17, 5)] {
            let x = Double(col) + 0.5
            let want = Double(row) + 0.5 + c.bendDisplacement(at: x / Double(w), height: Double(h))
            let got = geo.stage1Point(col: col, row: row)!
            #expect(abs(got.x - x) < 1e-9, "bend must not move a column sideways")
            #expect(abs(got.y - want) < 1e-9, "bend at column \(col) should shift by d(x)")
        }
        // Direction and shape: the centre lifts by ~8 px (the horizon bows UP for a
        // positive amplitude, as documented) and the edges barely move at all.
        #expect(abs(geo.stage1Point(col: 32, row: 24)!.y - 32.5) < 0.01)
        #expect(abs(geo.stage1Point(col: 0, row: 24)!.y - 24.5) < 0.01)

        let out = MappedPlane.inMemory(CorrectionRenderer.renderInMemory(c, source: cg)!)!
        #expect(out.pixel(col: 32, row: 24).x > 0.9, "the bright row should have moved up to 24")
        #expect(out.pixel(col: 32, row: 32).x < 0.1)
        #expect(out.pixel(col: 0, row: 32).x > 0.9, "the edge column should not move")
    }

    @Test("An identity correction is the identity map")
    func identityIsIdentity() {
        let geo = CorrectionGeometry(PanoCorrection(), sourceWidth: 200, sourceHeight: 120)
        #expect(geo.outputWidth == 200 && geo.outputHeight == 120)
        #expect(!geo.wrapsHorizontally)
        for (c, r) in [(0, 0), (5, 7), (199, 119)] {
            let p = geo.stage1Point(col: c, row: r)!
            #expect(abs(p.x - (Double(c) + 0.5)) < 1e-12 && abs(p.y - (Double(r) + 0.5)) < 1e-12)
        }
    }
}
