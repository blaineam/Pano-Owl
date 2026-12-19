#if os(iOS)
import XCTest

/// Landscape: the app supports it on iPhone and iPad, so the workbench and the Stitch
/// result must keep their controls on screen when the device is turned.
final class LayoutUITests: PanoUITestCase {

    override func tearDownWithError() throws {
        XCUIDevice.shared.orientation = .portrait
        try super.tearDownWithError()
    }

    func testLandscapeKeepsWorkbenchAndResultControlsReachable() {
        launch(["result"])
        XCUIDevice.shared.orientation = .landscapeLeft

        wait(button("library.tile.uitest-wide")).hit()
        let save = wait(button("workbench.savePhotos"))
        XCTAssertTrue(save.isHittable, "Save to Photos is off screen in landscape")
        XCTAssertTrue(button("workbench.edit").isHittable)
        save.hit()
        wait(save, text: "==", "Saved")
        button("workbench.done").hit()

        tab("Stitch")
        let resultSave = wait(button("stitch.savePhotos"))
        XCTAssertTrue(resultSave.isHittable, "the result's Save is off screen in landscape")
        XCTAssertTrue(button("stitch.adjust").isHittable)
        resultSave.hit()
        wait(resultSave, text: "==", "Saved ✓")

        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(wait(button("stitch.view360")).isHittable)
    }
}
#endif
