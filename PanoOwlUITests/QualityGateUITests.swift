import XCTest

/// The save gate: a stitch measured FAIR (one of three frames dropped + misalignment) must
/// never be saved or shared before the user has seen why. Seeded with `result-warn`.
final class QualityGateUITests: PanoUITestCase {

    private func openWarnedResult() -> XCUIElement {
        launch(["result-warn"])
        tab("Stitch")
        // A fair/poor result raises the report on its own, as it does after a real stitch.
        return wait(screen("Before You Save"))
    }

    private var report: XCUIElement { screen("Before You Save") }

    private func dismissReportBySwipe() {
        #if os(iOS)
        // Drag the sheet down by its title bar, as a person would.
        let start = report.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1.0))
        start.press(forDuration: 0.05, thenDragTo: end)
        #else
        app.typeKey(.escape, modifierFlags: [])
        #endif
        waitGone(report)
    }

    func testReportListsEveryMeasuredProblemAndAllChoices() {
        _ = openWarnedResult()
        wait(text(containing: "This panorama came out rough"))
        wait(text(containing: "It’s usable, but there are visible problems."))
        let rows = app.descendants(matching: .any).matching(identifier: "quality.warning")
        XCTAssertEqual(rows.count, 2, "one row per warning")
        XCTAssertTrue(str(wait(button("quality.restitch"))).contains("Stitch Without the Missing Shots"))
        #if os(iOS)
        XCTAssertTrue(str(button("quality.retake")).contains("Shoot It Again"))
        #else
        XCTAssertTrue(str(button("quality.retake")).contains("Start Over"))
        #endif
        XCTAssertTrue(str(button("quality.keep")).contains("Keep It Anyway"))
    }

    /// Dismissing the report without choosing doesn't let anything through: Save to Photos
    /// and Save to Files both bring the report back, and nothing is marked saved.
    func testSaveAndShareAreInterceptedUntilAcknowledged() {
        _ = openWarnedResult()
        dismissReportBySwipe()
        let banner = wait(el("stitch.qualityBanner"))
        XCTAssertTrue(str(banner).hasPrefix("This panorama came out rough."), str(banner))

        button("stitch.savePhotos").hit()
        wait(report)
        dismissReportBySwipe()
        XCTAssertEqual(str(button("stitch.savePhotos")), "Save to Photos", "nothing was written")

        XCTAssertFalse(button("stitch.saveFiles").exists, "no live share link while gated")
        button("stitch.saveFiles.gated").hit()
        wait(report)
        dismissReportBySwipe()

        // The banner reopens it too.
        banner.hit()
        wait(report)
    }

    /// "Keep It Anyway" lifts the gate: the save goes through and Save to Files becomes a
    /// real share link. The banner stays, so the warning is still on record.
    func testKeepAnywayThenSaveSucceeds() {
        _ = openWarnedResult()
        button("quality.keep").hit()
        waitGone(report)
        wait(el("stitch.qualityBanner"))
        let save = button("stitch.savePhotos")
        save.hit()
        wait(save, text: "==", "Saved ✓")
        XCTAssertFalse(report.exists)
        XCTAssertTrue(button("stitch.saveFiles").exists)
        XCTAssertFalse(button("stitch.saveFiles.gated").exists)
    }

    /// Re-stitching from only the placed frames runs the engine again on those two.
    func testRestitchWithoutTheMissingShots() {
        _ = openWarnedResult()
        button("quality.restitch").hit()
        waitGone(report)
        let size = wait(el("stitch.result.size"), stitchTimeout)
        wait(size, text: "!=", "1024 × 512 px · 0.5 MP", stitchTimeout)
        XCTAssertNotNil(str(size).range(of: #"^\d+ × \d+ px · \d+\.\d MP$"#, options: .regularExpression), str(size))
        XCTAssertFalse(el("stitch.qualityBanner").exists, "the re-stitch of the placed frames is clean")
    }

    func testRetakeLeavesTheResult() {
        _ = openWarnedResult()
        button("quality.retake").hit()
        waitGone(report)
        #if os(iOS)
        // "Shoot It Again" swings the app back to the camera.
        wait(screen("Capture"))
        wait(text("AR Not Supported"))
        tab("Stitch")
        #endif
        // Either way the warned result is gone and the Stitch tab is back at setup.
        wait(button("stitch.fromFiles"))
        XCTAssertFalse(el("stitch.result.size").exists)
    }
}
