import Testing
import Foundation
import CoreGraphics
import PanoCore
@testable import Pano_Owl

/// The Stitch tab's small formatters: the result line's pixel count and the projection
/// names the segmented controls show.
@MainActor
struct StitchFormattingTests {

    @Test("Pixel counts read as megapixels, and as gigapixels from 1000 MP up")
    func megapixels() {
        #expect(StitchView.megapixels(CGSize(width: 899, height: 400)) == "0.4 MP")
        #expect(StitchView.megapixels(CGSize(width: 4032, height: 3024)) == "12.2 MP")
        #expect(StitchView.megapixels(CGSize(width: 40_000, height: 24_990)) == "999.6 MP")
        #expect(StitchView.megapixels(CGSize(width: 50_000, height: 25_000)) == "1.25 GP")
        #expect(StitchView.megapixels(.zero) == "0.0 MP")
    }

    @Test("Every projection has a (localized) name, distinct from the others")
    func projectionNames() {
        let names = PanoProjection.allCases.map(\.localizedName)
        #expect(names == ["Planar", "Cylindrical", "Spherical"])
    }

    @Test("Geometry choices are labelled in the order the picker shows them")
    func geometryLabels() {
        #expect(StitchModel.GeometryChoice.allCases.map(\.label) == ["Automatic", "Pivot", "Flat scan"])
        #expect(StitchModel.GeometryChoice.allCases.map(\.id) == ["automatic", "rotational", "planar"])
    }

    @Test("Nothing picked: Stitch and Fuse are no-ops that never leave idle")
    func emptyPickerIsInert() async {
        let model = StitchModel()
        #expect(!model.canStitch && !model.isBusy)
        await model.stitch(using: PanoEngine())
        await model.fuseExposures(using: PanoEngine())
        #expect(model.phase == .idle)
        model.beginVideoImport()
        #expect(model.phase == .preparing && model.isBusy && !model.canStitch)
        model.fail("Couldn't read that video file.")
        #expect(model.phase == .failed("Couldn't read that video file."))
        #expect(!model.isBusy)
    }
}
