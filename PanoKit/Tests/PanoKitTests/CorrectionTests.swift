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
}
