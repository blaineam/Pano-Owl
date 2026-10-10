import XCTest

/// The Library tab: Photos permission states, the panorama grid, Open from Files, and the
/// view/edit workbench (360 viewer, Save to Photos, Save to Files).
final class LibraryUITests: PanoUITestCase {

    private let deniedCopy = "Allow photo access to see your panoramas here, or open one from the Files app."
    private let emptyCopy = "No panoramas found in your photo library yet. Stitch one, or open a panorama from Files."

    func testDeniedPhotosShowsAllowAndOpenFromFiles() {
        launch(["photos-denied"])
        wait(text(deniedCopy))
        wait(text("Your Panoramas"))
        let allow = wait(button("library.allowPhotos"))
        XCTAssertEqual(str(allow), "Allow Photo Access")
        XCTAssertTrue(button("library.emptyOpenFiles").exists)
        XCTAssertFalse(el("library.grid").exists)

        // Asking again while still denied keeps the honest empty state (no crash, no grid).
        allow.tap()
        wait(text(deniedCopy))
        XCTAssertFalse(el("library.grid").exists)
    }

    func testAuthorizedButEmptyLibrary() {
        launch(["photos-empty"])
        wait(text(emptyCopy))
        XCTAssertFalse(button("library.allowPhotos").exists, "no permission ask once authorized")
        XCTAssertTrue(button("library.emptyOpenFiles").exists)
    }

    /// The empty state's Open from Files imports a folder (the UI-test stand-in for the
    /// document picker): folders expand to their images, non-images are skipped, and the
    /// first image opens in the workbench.
    func testEmptyStateOpenFromFilesOpensWorkbench() {
        launch(["photos-empty"])
        wait(button("library.emptyOpenFiles")).tap()
        wait(screen("Panorama"))
        wait(button("workbench.edit"))
        XCTAssertFalse(button("workbench.360").exists, "a 3:1 flat panorama is not offered as a 360")
        button("workbench.done").tap()
        wait(text(emptyCopy))
    }

    func testGridShowsTheLibraryPanoramas() {
        launch()
        wait(el("library.grid"))
        XCTAssertTrue(wait(button("library.tile.uitest-equirect")).isHittable)
        XCTAssertTrue(button("library.tile.uitest-wide").isHittable)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'library.tile.'")).count, 2)
    }

    /// A 2:1 panorama opens with a 360 button; the sphere viewer opens and closes back to it.
    func testEquirectTileOpensWorkbenchWith360() {
        launch()
        wait(button("library.tile.uitest-equirect")).tap()
        wait(screen("Panorama"))
        wait(el("workbench.image"))
        let open360 = wait(button("workbench.360"))
        XCTAssertTrue(wait(el("workbench.saveFiles")).exists, "Save to Files is offered once the export is encoded")

        open360.tap()
        let scene = wait(viewer360())
        drag(scene, dx: 150, dy: 0)
        button("viewer360.close").tap()
        waitGone(scene)
        wait(button("workbench.360"))

        button("workbench.done").tap()
        wait(el("library.grid"))
    }

    /// Save to Photos flips to a disabled "Saved" (the UI-test build records the save
    /// rather than writing to the simulator's library).
    func testWideTileSaveToPhotosShowsSaved() {
        launch()
        wait(button("library.tile.uitest-wide")).tap()
        let save = wait(button("workbench.savePhotos"))
        XCTAssertFalse(button("workbench.360").exists)
        XCTAssertEqual(str(save), "Save to Photos")
        XCTAssertTrue(save.isEnabled)
        save.tap()
        wait(save, text: "==", "Saved")
        waitEnabled(save, false)
    }

    /// Toolbar Open from Files, then inspect the panorama up close: double-tap zooms in and
    /// back out, pinch and pan move around — and none of it leaves the workbench.
    func testToolbarOpenFromFilesThenZoomAndPan() {
        launch()
        wait(button("library.openFiles")).tap()
        wait(screen("Panorama"))
        wait(button("workbench.edit"))
        XCTAssertFalse(button("workbench.360").exists)

        let image = wait(el("workbench.image"))
        #if os(iOS)
        image.doubleTap()
        drag(image, dx: -80, dy: 30)
        image.doubleTap()
        image.pinch(withScale: 2.5, velocity: 2)
        drag(image, dx: 60, dy: -20)
        image.pinch(withScale: 0.3, velocity: -2)
        #else
        image.doubleClick()
        drag(image, dx: -80, dy: 30)
        image.doubleClick()
        #endif
        XCTAssertTrue(image.exists)
        XCTAssertTrue(button("workbench.savePhotos").isEnabled)
    }
}
