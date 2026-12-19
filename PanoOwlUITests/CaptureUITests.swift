#if os(iOS)
import XCTest

/// The Capture tab (iPhone/iPad only). The simulator has no ARKit, so the live overlay is
/// rendered with `capture-controls`: the real status bar, shutter, settings sheet and
/// controller state over a black backdrop, with no AR session ever started.
final class CaptureUITests: PanoUITestCase {

    private func openCapture(_ scenarios: [String]) {
        launch(scenarios)
        tab("Capture")
        wait(app.navigationBars["Capture"])
    }

    private func openSettings() {
        button("capture.settings").hit()
        wait(app.navigationBars["Capture Settings"])
    }

    /// The screenshot rig's stub viewfinder (`-PanoOwlDemo capture`).
    func testDemoCaptureScene() {
        launch(extra: ["-PanoOwlTab", "capture", "-PanoOwlDemo", "capture"])
        wait(app.navigationBars["Capture"])
        wait(text("Aim at a purple dot"))
        XCTAssertTrue(text("1").exists, "one demo frame captured")
        XCTAssertFalse(text("AR Not Supported").exists)
    }

    func testLiveOverlayIdleState() {
        openCapture(["capture-controls"])
        let status = wait(el("capture.status"))
        XCTAssertEqual(str(status), "Move the phone slowly to start tracking")
        XCTAssertEqual(str(el("capture.count")), "0")
        let shutter = button("capture.shutter")
        XCTAssertEqual(str(shutter), "Start capture")
        XCTAssertFalse(button("capture.handoff").isEnabled, "nothing to stitch yet")

        // No tracking → the first tap can't anchor a capture, and Reset keeps the idle state.
        shutter.hit()
        XCTAssertEqual(str(shutter), "Start capture")
        button("capture.reset").hit()
        wait(status, text: "==", "Move the phone slowly to start tracking")
    }

    /// Mode switching: each mode explains itself, and Rig Guide swaps the phone settings for
    /// the external lens + sensor grid configuration.
    func testSettingsModeSwitchUpdatesFootersAndSections() {
        openCapture(["capture-controls"])
        openSettings()
        XCTAssertEqual(selectedSegment("captureSettings.mode"), "Pivot")
        XCTAssertEqual(str(el("captureSettings.modeFooter")), "Pivot in place to build a spherical / 360 panorama.")
        wait(el("captureSettings.autoCapture"))

        tapSegment("Planar", in: "captureSettings.mode")
        wait(el("captureSettings.modeFooter"), text: "BEGINSWITH", "Point at a flat surface")

        tapSegment("Rig Guide", in: "captureSettings.mode")
        wait(el("captureSettings.modeFooter"), text: "BEGINSWITH", "Mount the phone on your camera rig.")
        wait(el("captureSettings.focal"))
        XCTAssertFalse(el("captureSettings.autoCapture").exists, "the phone takes no photos in Rig Guide")

        button("captureSettings.done").hit()
        waitGone(app.navigationBars["Capture Settings"])
        wait(el("capture.status"), text: "==", "Pan slowly to start tracking, then anchor your start point")
        XCTAssertFalse(button("capture.handoff").isEnabled, "Rig Guide never hands phone frames to Stitch")
    }

    /// Rig Guide: focal length, sensor, orientation and overlap re-space the grid, and the
    /// per-shot coverage footer follows them.
    func testRigGuideLensSensorAndOverlap() {
        openCapture(["capture-controls"])
        openSettings()
        tapSegment("Rig Guide", in: "captureSettings.mode")
        // Rig style first (it sits at the top of the guide section): planar explains itself.
        XCTAssertEqual(selectedSegment("captureSettings.rigStyle"), "Pivot")
        wait(text("Pan / tilt in place around the rig's no-parallax point."))
        tapSegment("Planar", in: "captureSettings.rigStyle")
        wait(text(containing: "Slide the rig along a flat surface"))

        let focal = wait(el("captureSettings.focal"))
        XCTAssertTrue(str(focal).contains("Focal length: 35 mm"), str(focal))
        let coverage = el("captureSettings.coverage")
        reveal(coverage, in: app.collectionViews.firstMatch)
        XCTAssertEqual(str(coverage), "Each shot covers ≈ 54° × 38°. Checked off: 0 cells.")

        reveal(focal, in: app.collectionViews.firstMatch)
        button("captureSettings.focal-Increment").hit()
        wait(focal, text: "CONTAINS", "Focal length: 36 mm")
        XCTAssertEqual(str(coverage), "Each shot covers ≈ 53° × 37°. Checked off: 0 cells.")

        // Portrait rig: the long side of the sensor goes vertical.
        let landscape = el("captureSettings.landscape")
        XCTAssertEqual(landscape.valueText, "1")
        landscape.switches.firstMatch.hit()
        wait(coverage, text: "==", "Each shot covers ≈ 37° × 53°. Checked off: 0 cells.")

        // Custom sensor: width/height fields appear.
        let sensor = el("captureSettings.sensor")
        reveal(sensor, in: app.collectionViews.firstMatch)
        sensor.hit()
        wait(app.buttons["Custom"]).hit()
        wait(el("captureSettings.Sensor width"))
        wait(el("captureSettings.Sensor height"))

        let overlapLabel = el("captureSettings.overlapLabel")
        reveal(overlapLabel, in: app.collectionViews.firstMatch)
        XCTAssertEqual(str(overlapLabel), "Frame overlap: 30%")
        el("captureSettings.overlap").adjust(toNormalizedSliderPosition: 1.0)
        wait(overlapLabel, text: "==", "Frame overlap: 60%")

    }

    /// Pivot/planar phone settings: HDR bracket, ProRAW (with its file-size warning), and the
    /// auto-capture / focus-lock toggles.
    func testPhoneCaptureSettingsToggles() {
        openCapture(["capture-controls"])
        openSettings()
        let auto = wait(el("captureSettings.autoCapture"))
        XCTAssertEqual(auto.valueText, "1")
        auto.switches.firstMatch.hit()
        wait(auto, matches: "value == '0' OR value == 0")
        let lock = el("captureSettings.lockFocus")
        XCTAssertEqual(lock.valueText, "1")
        lock.switches.firstMatch.hit()
        wait(lock, matches: "value == '0' OR value == 0")

        let raw = el("captureSettings.raw")
        XCTAssertFalse(el("captureSettings.rawNote").exists)
        raw.switches.firstMatch.hit()
        wait(el("captureSettings.rawNote"))
        XCTAssertTrue(str(el("captureSettings.rawNote")).hasPrefix("True sensor data — ≈75 MB per 48 MP frame"))

        let hdr = el("captureSettings.hdr")
        hdr.hit()
        wait(app.buttons["3-stop"]).hit()
        wait(hdr, matches: "label CONTAINS '3-stop' OR value CONTAINS '3-stop'")
    }

    /// Auto-save: off by default, switches on, and is still on when the sheet reopens.
    func testAutoSaveFramesToggle() {
        openCapture(["capture-controls"])
        openSettings()
        let toggle = el("captureSettings.autoSave")
        reveal(toggle, in: app.collectionViews.firstMatch)
        wait(toggle, matches: "value == '0' OR value == 0")
        toggle.switches.firstMatch.hit()
        wait(toggle, matches: "value == '1' OR value == 1")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "auto-save-toggle"; shot.lifetime = .keepAlways
        add(shot)
        button("captureSettings.done").hit()
        openSettings()
        reveal(toggle, in: app.collectionViews.firstMatch)
        wait(toggle, matches: "value == '1' OR value == 1")
    }

    /// Two captured frames: the counter, the settings sheet's "Captured frames" export, and
    /// the hand-off button, which switches to Stitch and stitches them there.
    func testCapturedFramesHandOffToStitch() {
        openCapture(["capture-controls", "capture-frames"])
        XCTAssertEqual(str(wait(el("capture.count"))), "2")
        openSettings()
        let save = el("captureSettings.saveFrames")
        reveal(save, in: app.collectionViews.firstMatch)
        wait(save)
        wait(text("Captured frames (2)"))
        button("captureSettings.done").hit()

        let handoff = button("capture.handoff")
        XCTAssertTrue(handoff.isEnabled)
        XCTAssertEqual(str(handoff), "2")
        handoff.hit()
        wait(app.navigationBars["Stitch"])
        let size = wait(el("stitch.result.size"), stitchTimeout)
        XCTAssertNotNil(str(size).range(of: #"^\d+ × \d+ px · \d+\.\d MP$"#, options: .regularExpression), str(size))
        // A guided capture goes in as spherical with deghosting on.
        XCTAssertEqual(selectedSegment("stitch.result.projection"), "Spherical")
        XCTAssertEqual(el("stitch.result.deghost").valueText, "1")
    }

    /// A saved live session offers to resume; Start Fresh discards it.
    func testResumePromptStartFresh() {
        openCapture(["capture-controls", "resume"])
        wait(text("Resume last capture?"))
        XCTAssertEqual(str(el("capture.resume.message")),
                       "2 frames saved. Stand roughly where you were and tap Resume so it lines up.")
        XCTAssertTrue(button("capture.resume.go").exists)
        button("capture.resume.fresh").hit()
        waitGone(text("Resume last capture?"))
        XCTAssertEqual(str(el("capture.count")), "0")

        // The pending frames went with it — the Stitch tab has nothing to recover.
        tab("Stitch")
        wait(button("stitch.fromFiles"))
        XCTAssertFalse(text("Resume last capture").exists)
    }
}
#endif
