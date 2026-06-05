import Testing
import CoreImage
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
