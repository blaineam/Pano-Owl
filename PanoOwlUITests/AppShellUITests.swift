import XCTest

/// The tab shell, the screenshot rig's deep-link arguments, About, and the Shortcuts overlay.
final class AppShellUITests: PanoUITestCase {

    func testTabsSwitchAndShowTheirScreens() {
        launch()
        wait(screen("Pano Owl"))
        wait(el("library.grid"))

        tab("Stitch")
        wait(screen("Stitch"))
        wait(text("1. Choose projection & options"))

        tab("About")
        wait(screen("About"))
        wait(el("about.engine"))

        #if os(iOS)
        // The simulator has no ARKit, so the Capture tab says so instead of starting a session.
        tab("Capture")
        wait(screen("Capture"))
        wait(text("AR Not Supported"))
        wait(text("This device doesn’t support world-tracked capture."))
        #endif

        tab("Library")
        wait(screen("Pano Owl"))
    }

    /// `-PanoOwlTab` (the screenshot rig's deep link) lands on that tab, and puts the
    /// library into its synthetic, PII-free demo grid.
    func testScreenshotDeepLinkArguments() {
        launch(extra: ["-PanoOwlTab", "about"])
        wait(screen("About"))
        app.terminate()

        launch(extra: ["-PanoOwlTab", "library"])
        wait(el("library.demoGrid"))
        for i in 0..<6 { XCTAssertTrue(el("library.demoTile.\(i)").exists, "demo tile \(i)") }
        XCTAssertFalse(el("library.tile.uitest-equirect").exists, "demo mode never shows the real library")
    }

    /// `-PanoOwlDemo 360` opens the immersive viewer on the bundled demo panorama; dragging
    /// looks around without dismissing it, and the close button returns to the app.
    func testDemo360ViewerOpensLooksAroundAndCloses() {
        launch(extra: ["-PanoOwlDemo", "360"])
        let scene = wait(viewer360())
        wait(app.staticTexts["Demo Panorama"])
        drag(scene, dx: -150, dy: 0)
        drag(scene, dx: 0, dy: 120)
        XCTAssertTrue(scene.exists, "a look-around drag must not dismiss the viewer")
        #if os(iOS)
        XCTAssertTrue(el("viewer360.gyro").exists, "the gyro toggle is offered on iPhone/iPad")
        #endif
        button("viewer360.close").hit()
        waitGone(scene)
        wait(el("library.demoGrid"))
    }

    // MARK: - About

    func testAboutShowsVersionEngineAndBackend() {
        launch()
        tab("About")
        reveal(el("about.version"), in: app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : nil)
        let version = wait(el("about.version"))
        XCTAssertNotNil(str(version).range(of: #"^(Version, )?\d+\.\d+(\.\d+)? \(\d+\)$"#, options: .regularExpression),
                        "version row: \(str(version))")
        XCTAssertTrue(["Engine, Online", "Online"].contains(str(el("about.engine"))), "the real engine is linked in this build: \(str(el("about.engine")))")
        XCTAssertTrue(str(el("about.backend")).lowercased().contains("opencv"), str(el("about.backend")))
        wait(text(containing: "hybrid stitching core"))
        wait(anyElement(containing: "Diagnostics"))
    }

    /// The only contact/rating surface in the app. Presence and labels only — the rows
    /// open Mail / the App Store, which are out of scope for a hermetic run.
    func testSupportAndRatingRowsPresent() {
        launch()
        tab("About")
        // Below the plan rows now: a phone's list only has them once they are scrolled to.
        for row in ["Report an Issue", "Suggest a Feature", "Ask a Question"] {
            reveal(app.buttons[row], in: app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : nil)
            wait(app.buttons[row])
        }
        let enjoying = anyElement(containing: "Enjoying Pano Owl")
        reveal(enjoying, in: app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : nil)
        wait(enjoying)
    }

    // MARK: - Shortcuts stitch overlay

    /// A Shortcuts stitch running in this process covers the app with the owl screen;
    /// Hide tucks it into a live chip, and the chip brings it back.
    func testIntentOverlayHidesToChipAndChipRestoresIt() {
        launch(["intent-overlay"])
        let message = wait(el("intent.message"))
        XCTAssertTrue(str(message).hasPrefix("Stitching 6 photos from Shortcuts"), str(message))
        XCTAssertEqual(str(el("progress.stage")), "Blending")

        button("intent.hide").hit()
        waitGone(message)
        let chip = wait(button("intent.chip"))
        XCTAssertEqual(str(chip), "Stitching 42%")
        // The app underneath is usable while the stitch carries on.
        wait(el("library.grid"))

        chip.hit()
        wait(el("intent.message"))
        waitGone(chip)
    }

    #if os(iOS)
    /// iOS expires a continued-processing stitch when the phone locks; the job survives on
    /// disk and the next foreground offers to finish it. Discard deletes it for good.
    func testPausedShortcutsJobAlertDiscard() {
        launch(["paused-job"])
        let alert = wait(app.alerts["Finish your panorama?"])
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS 'A Shortcuts stitch of 2 photos was interrupted'")).firstMatch.exists)
        XCTAssertTrue(alert.buttons["Resume"].exists)
        alert.buttons["Discard"].hit()
        waitGone(alert)

        // Background → foreground re-scans for paused jobs: a discarded one stays gone.
        XCUIDevice.shared.press(.home)
        app.activate()
        wait(el("library.grid"))
        XCTAssertFalse(app.alerts["Finish your panorama?"].waitForExistence(timeout: 3),
                       "the discarded job was offered again")
    }
    #endif
}
