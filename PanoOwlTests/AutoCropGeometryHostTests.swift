import Testing
import Foundation
import simd
import PanoTypes
@testable import PanoStitch
import PanoMetal

/// The geometry that decides how big a stitch canvas is and where auto-crop cuts it. These
/// are the numbers that turn into the panorama's final width and height, so each test uses a
/// hand-computable layout (two frames offset by exactly 300 px, a plus-shaped mask whose
/// largest rectangle is obvious) and asserts the exact answer.
struct AutoCropGeometryHostTests {

    // MARK: Canvas planning

    private static func translation(_ x: Float, _ y: Float) -> simd_float3x3 {
        simd_float3x3(SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(x, y, 1))
    }

    @Test("Two frames offset by 300 px make a canvas exactly 300 px wider")
    func canvasUnion() {
        let sizes = [(w: 800, h: 600), (w: 800, h: 600)]
        let plan = CanvasGeometry.plan(homographies: [matrix_identity_float3x3, Self.translation(300, 0)], sizes: sizes)
        #expect(plan.canvasWidth == 1100 && plan.canvasHeight == 600)
        #expect(plan.originX == 0 && plan.originY == 0)
        #expect(plan.params.count == 2)
        #expect(plan.params[1].srcW == 800 && plan.params[1].srcH == 600)
        // The inverse maps a canvas point back into the second frame's pixels.
        let p = plan.params[1].hInv * SIMD3<Float>(300, 10, 1)
        #expect(abs(p.x - 0) < 1e-3 && abs(p.y - 10) < 1e-3, "canvas (300,10) is source (0,10), got \(p)")
    }

    @Test("A negative offset moves the canvas origin instead of clipping")
    func canvasNegativeOrigin() {
        let sizes = [(w: 400, h: 300), (w: 400, h: 300)]
        let plan = CanvasGeometry.plan(homographies: [matrix_identity_float3x3, Self.translation(-120, -40)], sizes: sizes)
        #expect(plan.originX == -120 && plan.originY == -40)
        #expect(plan.canvasWidth == 520 && plan.canvasHeight == 340)
        #expect(plan.params.allSatisfy { $0.canvasOrigin == SIMD2<Int32>(-120, -40) })
    }

    @Test("An oversized layout is shrunk uniformly to the pixel ceiling")
    func canvasShrinksToCeiling() {
        let sizes = [(w: 4000, h: 3000), (w: 4000, h: 3000)]
        let plan = CanvasGeometry.plan(homographies: [matrix_identity_float3x3, Self.translation(4000, 0)],
                                       sizes: sizes, maxCanvasPixels: 1_000_000)
        let pixels = plan.canvasWidth * plan.canvasHeight
        #expect(pixels <= 1_010_000 && pixels > 900_000, "canvas \(plan.canvasWidth)x\(plan.canvasHeight)")
        // Aspect is preserved: 8000 x 3000.
        #expect(abs(Double(plan.canvasWidth) / Double(plan.canvasHeight) - 8000.0 / 3000.0) < 0.02)
    }

    // MARK: Grid + rectangles

    @Test("The coverage grid caps the long side and keeps the aspect")
    func gridSizing() {
        let g = AutoCrop.grid(canvasW: 4096, canvasH: 1024)
        #expect(g.cellsX == 512 && g.cellsY == 128)
        #expect(abs(g.scale - 0.125) < 1e-9)
        let small = AutoCrop.grid(canvasW: 100, canvasH: 40)
        #expect(small.cellsX == 100 && small.cellsY == 40 && small.scale == 1)
        let thin = AutoCrop.grid(canvasW: 10_000, canvasH: 1)
        #expect(thin.cellsY == 1 && thin.cellsX == 512)
    }

    @Test("The largest rectangle in a plus-shaped mask is the longer arm")
    func largestRectInPlus() throws {
        // 9 x 9, a plus: a 9x3 horizontal bar through rows 3...5 and a 3x9 vertical bar through cols 3...5.
        var bits = [Bool](repeating: false, count: 81)
        for y in 0..<9 { for x in 0..<9 where (3...5).contains(x) || (3...5).contains(y) { bits[y * 9 + x] = true } }
        let r = try #require(AutoCrop.largestRect(mask: bits, width: 9, height: 9))
        #expect(r.w * r.h == 27, "both arms are 27 cells, got \(r)")
        #expect((r.w == 9 && r.h == 3 && r.y == 3) || (r.w == 3 && r.h == 9 && r.x == 3))
        #expect(AutoCrop.largestRect(mask: [Bool](repeating: false, count: 16), width: 4, height: 4) == nil)
        #expect(AutoCrop.largestRect(mask: [true, true], width: 4, height: 4) == nil, "size mismatch is rejected")
        let full = try #require(AutoCrop.largestRect(mask: [Bool](repeating: true, count: 12), width: 4, height: 3))
        #expect(full.x == 0 && full.y == 0 && full.w == 4 && full.h == 3)
    }

    @Test("The full-width band finds the tallest run of complete rows")
    func fullWidthBandRuns() throws {
        // rows: partial, full, full, partial, full, full, full, partial
        let rows: [[Bool]] = [
            [true, false, true, true], [true, true, true, true], [true, true, true, true], [false, true, true, true],
            [true, true, true, true], [true, true, true, true], [true, true, true, true], [true, true, false, true],
        ]
        let band = try #require(AutoCrop.fullWidthBand(mask: rows.flatMap { $0 }, width: 4, height: 8))
        #expect(band.x == 0 && band.w == 4 && band.y == 4 && band.h == 3)
        #expect(AutoCrop.fullWidthBand(mask: [Bool](repeating: false, count: 8), width: 4, height: 2) == nil)
    }

    @Test("Mask coverage is the covered fraction of the asked region")
    func maskCoverage() {
        var bits = [Bool](repeating: false, count: 100)
        for y in 0..<10 { for x in 0..<5 { bits[y * 10 + x] = true } }   // left half covered
        let m = AutoCrop.Mask(bits: bits, cellsX: 10, cellsY: 10, scale: 0.5)
        #expect(m.coverage() == 0.5)
        // scale 0.5: canvas rect x 0..<10 -> cells 0..<5 (all covered); x 10..<20 -> cells 5..<10 (none).
        #expect(m.coverage(in: (x: 0, y: 0, w: 10, h: 20)) == 1)
        #expect(m.coverage(in: (x: 10, y: 0, w: 10, h: 20)) == 0)
        #expect(m.coverage(in: (x: 500, y: 500, w: 4, h: 4)) == 0, "off-grid region is empty, not a crash")
    }

    // MARK: Planar mask -> crop rectangle

    @Test("Auto-crop of a staggered pair trims the uncovered corners, aligned to the blend grid")
    func planarCropRect() throws {
        // Frame B sits 40 px lower than A, so the canvas has an empty strip on top of B and under A.
        let sizes = [(w: 600, h: 400), (w: 600, h: 400)]
        let Hs: [simd_float3x3] = [matrix_identity_float3x3, Self.translation(500, 40)]
        let plan = CanvasGeometry.plan(homographies: Hs, sizes: sizes)
        #expect(plan.canvasWidth == 1100 && plan.canvasHeight == 440)
        let mask = AutoCrop.planarMask(hInv: plan.params.map(\.hInv), sizes: sizes,
                                       minX: plan.originX, minY: plan.originY,
                                       canvasW: plan.canvasWidth, canvasH: plan.canvasHeight)
        #expect(mask.coverage() > 0.9 && mask.coverage() < 1)
        let r = try #require(AutoCrop.rect(from: mask, canvasW: plan.canvasWidth, canvasH: plan.canvasHeight))
        // The usable rectangle sits between y=40 and y=400, and the origin is snapped to the pyramid grid.
        #expect(r.y >= 0 && r.y % AutoCrop.originAlign == 0 && r.x % AutoCrop.originAlign == 0)
        #expect(r.h < 440 && r.h >= 300, "kept height \(r.h)")
        #expect(r.w > 900 && r.w <= 1100)
        // Locking the width keeps the full horizontal span.
        if let locked = AutoCrop.rect(from: mask, canvasW: plan.canvasWidth, canvasH: plan.canvasHeight, lockWidth: true) {
            #expect(locked.x == 0 && locked.w == plan.canvasWidth)
        }
    }

    @Test("A mask that is already a clean rectangle is not cropped; a sliver is refused")
    func cropTrustGates() {
        let full = AutoCrop.Mask(bits: [Bool](repeating: true, count: 400), cellsX: 20, cellsY: 20, scale: 1)
        #expect(AutoCrop.rect(from: full, canvasW: 20, canvasH: 20) == nil, "nothing to trim")
        var sliver = [Bool](repeating: false, count: 400)
        for x in 0..<20 { sliver[x] = true }   // one covered row out of twenty: far below the kept-area floor
        let m = AutoCrop.Mask(bits: sliver, cellsX: 20, cellsY: 20, scale: 1)
        #expect(AutoCrop.rect(from: m, canvasW: 20, canvasH: 20) == nil)
        #expect(AutoCrop.rect(from: m, canvasW: 0, canvasH: 0) == nil)
    }
}
