import XCTest

/// The Stitch tab end to end. "From Files" hands two overlapping generated frames to the
/// REAL engine (registration + Metal compose on the simulator / Mac GPU), so every result
/// below is an actual stitch, not a stub.
final class StitchUITests: PanoUITestCase {

    /// "899 × 400 px · 0.4 MP" — size, then megapixels.
    private let sizeLine = #"^\d+ × \d+ px · \d+\.\d MP$"#

    private func openStitch(_ scenarios: [String] = []) {
        launch(scenarios)
        tab("Stitch")
        wait(screen("Stitch"))
    }

    @discardableResult
    private func waitForResult(file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let size = wait(el("stitch.result.size"), stitchTimeout, file: file, line: line)
        XCTAssertNotNil(str(size).range(of: sizeLine, options: .regularExpression),
                        "result line: \(str(size))", file: file, line: line)
        return size
    }

    private func stitchFromFiles() {
        let files = wait(button("stitch.fromFiles"))
        reveal(files)
        files.hit()
    }

    // MARK: - Setup

    func testSetupDefaultsHintsAndToggles() {
        openStitch()
        XCTAssertEqual(selectedSegment("stitch.projection"), "Spherical")
        XCTAssertEqual(selectedSegment("stitch.geometry"), "Automatic")
        let hint = el("stitch.geometryHint")
        XCTAssertEqual(str(hint), "Worked out from the frames. Override it if a flat subject comes out doubled.")

        tapSegment("Pivot", in: "stitch.geometry")
        wait(hint, text: "BEGINSWITH", "Pivot = you turned on the spot.")
        tapSegment("Flat scan", in: "stitch.geometry")
        wait(hint, text: "BEGINSWITH", "Flat scan = you slid the camera across a flat thing")
        tapSegment("Cylindrical", in: "stitch.projection")
        XCTAssertEqual(selectedSegment("stitch.projection"), "Cylindrical")

        let autoCrop = el("stitch.autoCrop"), deghost = el("stitch.deghost"), multi = el("stitch.multi")
        XCTAssertEqual(autoCrop.value as? String, "1")
        XCTAssertEqual(deghost.value as? String, "0")
        XCTAssertEqual(multi.value as? String, "0")
        deghost.switches.firstMatch.exists ? deghost.switches.firstMatch.hit() : deghost.hit()
        wait(deghost, matches: "value == '1'")

        // Nothing picked yet → both actions wait for at least two photos.
        reveal(button("stitch.fuse"))
        XCTAssertFalse(button("stitch.go").isEnabled)
        XCTAssertFalse(button("stitch.fuse").isEnabled)
        XCTAssertEqual(str(button("stitch.selectPhotos")), "Select Photos")
        XCTAssertTrue(button("stitch.fromVideo").exists)
        XCTAssertFalse(text("Stitching engine offline in this build.").exists, "the real engine is linked")
    }

    // MARK: - A real stitch

    /// From Files → the engine → the result screen; save, re-save, and New back to setup.
    func testFromFilesStitchesToAResultThenNewResets() {
        openStitch()
        stitchFromFiles()
        waitForResult()
        XCTAssertEqual(selectedSegment("stitch.result.projection"), "Spherical")
        XCTAssertTrue(button("stitch.saveFiles").exists, "a good stitch shares straight away")
        XCTAssertFalse(el("stitch.qualityBanner").exists, "a good stitch shows no warning")
        XCTAssertFalse(button("stitch.revert").exists, "nothing edited yet")

        let save = button("stitch.savePhotos")
        XCTAssertEqual(str(save), "Save to Photos")
        save.hit()
        wait(save, text: "==", "Saved ✓")
        XCTAssertTrue(save.isEnabled, "re-saveable")

        button("stitch.new").hit()
        wait(button("stitch.fromFiles"))
        XCTAssertFalse(el("stitch.result.size").exists)
        XCTAssertFalse(button("stitch.new").exists)
    }

    /// Re-projecting renders the SAME frames again (no re-import), and switching back is
    /// served from the per-projection cache; the deghost toggle re-stitches too.
    func testReprojectAndDeghostRestitchTheSameFrames() {
        openStitch()
        stitchFromFiles()
        waitForResult()

        tapSegment("Planar", in: "stitch.result.projection")
        waitSelected("Planar", in: "stitch.result.projection", stitchTimeout)
        waitForResult()

        // Back to Spherical: already rendered this session, so it comes from the cache.
        tapSegment("Spherical", in: "stitch.result.projection")
        waitSelected("Spherical", in: "stitch.result.projection", stitchTimeout)
        waitForResult()

        let deghost = el("stitch.result.deghost")
        XCTAssertEqual(deghost.value as? String, "0")
        deghost.switches.firstMatch.exists ? deghost.switches.firstMatch.hit() : deghost.hit()
        wait(el("stitch.result.deghost"), matches: "value == '1'", stitchTimeout)
        waitForResult()
    }

    /// Adjust on a result writes the edit at full resolution; Revert brings back the original.
    func testAdjustThenRevert() {
        openStitch()
        stitchFromFiles()
        let size = waitForResult()
        let original = str(size)

        button("stitch.adjust").hit()
        wait(screen("Adjust"))
        // A finished stitch is spherical → the editor opens on Reorient.
        XCTAssertEqual(selectedSegment("adjust.mode"), "Reorient")
        button("adjust.rotateRight").hit()
        button("adjust.done").hit()

        let revert = wait(button("stitch.revert"), stitchTimeout)
        wait(size, text: "!=", "\(original)")   // a quarter turn swaps width and height
        revert.hit()
        waitGone(revert)
        wait(size, text: "==", "\(original)")
    }

    // MARK: - Failure, abort, retry

    func testSingleFileFailsWithAClearMessageAndTryAgain() {
        openStitch(["files-one"])
        stitchFromFiles()
        wait(text("Couldn't Stitch"), stitchTimeout)
        XCTAssertEqual(str(el("stitch.failed.message")), "Select at least two overlapping images (or one video).")
        button("stitch.tryAgain").hit()
        wait(button("stitch.fromFiles"))
    }

    /// Abort mid-stitch → Cancelled (frames kept) → Retry runs again → Start Over.
    func testAbortShowsCancelledThenRetryAndStartOver() {
        openStitch(["slow-stitch"])
        stitchFromFiles()
        wait(el("progress.stage"), stitchTimeout)
        XCTAssertEqual(str(el("progress.stage")), "Ui Test Hold")
        wait(text("A large panorama can take a few minutes — take a break,\nPano Owl’s doing the heavy lifting."))

        button("stitch.abort").hit()
        wait(text("Stitch Cancelled"))
        wait(text("The stitch was aborted. Retry with the same frames, or start over."))

        button("stitch.retry").hit()
        wait(button("stitch.abort")).hit()
        wait(text("Stitch Cancelled"))

        button("stitch.startOver").hit()
        wait(button("stitch.fromFiles"))
        XCTAssertFalse(text("Stitch Cancelled").exists)
    }

    // MARK: - Interrupted capture recovery

    func testResumeCardStitchesTheSavedFrames() {
        openStitch(["resume"])
        wait(text("Resume last capture"))
        XCTAssertEqual(str(el("stitch.resume.count")), "2 captured frames from an interrupted session were saved.")
        let go = button("stitch.resume.go")
        XCTAssertEqual(str(go), "Stitch 2 Frames")
        go.hit()
        waitForResult()
    }

    func testResumeCardDiscard() {
        openStitch(["resume"])
        wait(button("stitch.resume.discard")).hit()
        waitGone(text("Resume last capture"))
        // The frames are gone from disk: the card stays away when the tab reappears.
        tab("About")
        tab("Stitch")
        wait(button("stitch.fromFiles"))
        XCTAssertFalse(text("Resume last capture").exists)
    }

    // MARK: - Seeded result (2:1 spherical)

    /// Unknown quality is said out loud (never laundered into "good"), and a 2:1 spherical
    /// result opens in the 360 viewer.
    func testSeededResultUnknownQualityAndViewIn360() {
        openStitch(["result"])
        let size = wait(el("stitch.result.size"))
        XCTAssertEqual(str(size), "1024 × 512 px · 0.5 MP")
        XCTAssertTrue(str(el("stitch.unknownQuality")).hasPrefix("Pano Owl couldn’t measure this one’s quality"))
        XCTAssertTrue(button("stitch.saveFiles").exists)

        button("stitch.view360").hit()
        let scene = wait(viewer360())
        drag(scene, dx: -150, dy: 0)
        button("viewer360.close").hit()
        waitGone(scene)
        wait(el("stitch.result.size"))
    }

    /// Aborting a projection change returns to the result that was on screen, not to the
    /// "cancelled" screen.
    func testAbortedReprojectRestoresThePreviousResult() {
        openStitch(["result", "slow-stitch"])
        wait(el("stitch.result.size"))
        tapSegment("Cylindrical", in: "stitch.result.projection")
        wait(el("progress.stage"))
        button("stitch.abort").hit()
        wait(el("stitch.result.size"))
        XCTAssertEqual(str(el("stitch.result.size")), "1024 × 512 px · 0.5 MP")
        XCTAssertEqual(selectedSegment("stitch.result.projection"), "Spherical")
        XCTAssertFalse(text("Stitch Cancelled").exists)
    }
}
