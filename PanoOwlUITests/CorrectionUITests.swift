import XCTest

/// The Adjust editor (CorrectionView), reached from the library workbench.
final class CorrectionUITests: PanoUITestCase {

    private func openEditor(_ tile: String) {
        launch()
        wait(button("library.tile.\(tile)")).hit()
        wait(button("workbench.edit")).hit()
        wait(screen("Adjust"))
        wait(el("adjust.preview"))
    }

    private func segments(_ id: String) -> [String] {
        let picker = wait(el(id))
        let buttons = picker.buttons.allElementsBoundByIndex.map(\.label)
        return buttons.isEmpty ? picker.radioButtons.allElementsBoundByIndex.map(\.label) : buttons
    }

    private func sliderValue(_ name: String) -> String {
        (wait(el("adjust.slider.\(name)")).value as? String) ?? ""
    }

    /// A flat panorama gets the flat tools only, and each mode shows its own controls.
    func testFlatImageModesAndTheirControls() {
        openEditor("uitest-wide")
        XCTAssertEqual(segments("adjust.mode"), ["Straighten", "Distort", "Perspective", "Crop"])
        XCTAssertEqual(selectedSegment("adjust.mode"), "Straighten")
        wait(el("adjust.slider.Angle"))

        tapSegment("Distort", in: "adjust.mode")
        wait(text("Bend the horizon up or down along a curve."))
        wait(el("adjust.slider.Amplitude"))
        wait(el("adjust.slider.Center"))
        XCTAssertFalse(el("adjust.slider.Angle").exists)

        tapSegment("Perspective", in: "adjust.mode")
        wait(text("Drag the corners to correct distortion."))
        for i in 0..<4 { wait(el("adjust.corner.\(i)")) }

        tapSegment("Crop", in: "adjust.mode")
        wait(button("adjust.autoInscribe"))
        for side in ["Left", "Right", "Top", "Bottom"] { wait(el("adjust.slider.\(side)")) }
        XCTAssertFalse(el("adjust.corner.0").exists, "corner handles are Perspective-only")
    }

    /// A 2:1 panorama opens on Reorient (the 360-only sphere tool) with its three sliders.
    func testSphericalImageOpensOnReorient() {
        openEditor("uitest-equirect")
        XCTAssertEqual(segments("adjust.mode"), ["Reorient", "Straighten", "Distort", "Perspective", "Crop"])
        XCTAssertEqual(selectedSegment("adjust.mode"), "Reorient")
        wait(text("Rotate the 360° sphere — spin, lift the horizon, or level a tilt."))
        let spin = wait(el("adjust.slider.Spin"))
        let before = sliderValue("Spin")
        spin.adjust(toNormalizedSliderPosition: 0.8)
        XCTAssertNotEqual(sliderValue("Spin"), before, "dragging Spin moves the slider")
        el("adjust.slider.Horizon").adjust(toNormalizedSliderPosition: 0.3)
        el("adjust.slider.Level").adjust(toNormalizedSliderPosition: 0.6)
        button("adjust.reset").hit()
        wait(el("adjust.slider.Spin"), matches: "value == '\(before)'")
    }

    /// Straighten, bend and drag a corner, then Cancel: nothing is applied — the workbench
    /// keeps its unsaved state and its 360 button (a rotated 2:1 image would lose it).
    func testEditsThenCancelLeaveTheImageAlone() {
        openEditor("uitest-equirect")
        button("adjust.rotateRight").hit()
        button("adjust.rotate180").hit()
        button("adjust.rotateLeft").hit()
        tapSegment("Straighten", in: "adjust.mode")
        el("adjust.slider.Angle").adjust(toNormalizedSliderPosition: 0.7)
        tapSegment("Distort", in: "adjust.mode")
        el("adjust.slider.Amplitude").adjust(toNormalizedSliderPosition: 0.2)
        button("adjust.reset").hit()
        tapSegment("Perspective", in: "adjust.mode")
        let corner = wait(el("adjust.corner.0"))
        drag(corner, to: el("adjust.preview"))
        button("adjust.reset").hit()

        button("adjust.cancel").hit()
        wait(screen("Panorama"))
        XCTAssertTrue(wait(button("workbench.360")).exists)
        XCTAssertEqual(str(button("workbench.savePhotos")), "Save to Photos")
    }

    /// Done applies the edit: a quarter turn makes the 2:1 panorama 1:2, so the workbench
    /// no longer offers it as a 360 — and a previously saved image is unsaved again.
    func testDoneAppliesTheEditAndResetsSaved() {
        launch()
        wait(button("library.tile.uitest-equirect")).hit()
        let save = wait(button("workbench.savePhotos"))
        save.hit()
        wait(save, text: "==", "Saved")

        button("workbench.edit").hit()
        wait(screen("Adjust"))
        button("adjust.rotateRight").hit()
        button("adjust.done").hit()
        wait(screen("Panorama"), stitchTimeout)
        waitGone(button("workbench.360"))
        wait(save, text: "==", "Save to Photos")
        waitEnabled(save)
    }

    /// Auto-inscribe replaces hand-set crop insets with the largest clean rectangle; Reset
    /// clears them.
    func testCropAutoInscribeAndReset() {
        openEditor("uitest-wide")
        tapSegment("Crop", in: "adjust.mode")
        let left = wait(el("adjust.slider.Left"))
        let zero = sliderValue("Left")
        left.adjust(toNormalizedSliderPosition: 0.9)
        let handSet = sliderValue("Left")
        XCTAssertNotEqual(handSet, zero)

        button("adjust.autoInscribe").hit()
        wait(left, matches: "value != '\(handSet)'")

        el("adjust.slider.Top").adjust(toNormalizedSliderPosition: 0.5)
        button("adjust.reset").hit()
        wait(left, matches: "value == '\(zero)'")
        wait(el("adjust.slider.Top"), matches: "value == '\(zero)'")

        button("adjust.done").hit()
        wait(screen("Panorama"), stitchTimeout)
    }
}
