import XCTest

/// Shared plumbing for the Pano Owl UI tests (iPhone, iPad and Mac — one source folder).
///
/// Every launch passes `-UITestMode` (DEBUG-only, see `PanoOwl/Sources/App/UITestMode.swift`):
/// scratch storage per launch, a generated fake photo library, no Photos writes, and "From
/// Files" fed fixture frames that the real engine stitches. `scenarios` seed extra state.
class PanoUITestCase: XCTestCase {

    var app: XCUIApplication!

    /// Generous: the stitch tests run the real registration + Metal compose, and the
    /// simulator shares this Mac with other work.
    let stitchTimeout: TimeInterval = 120
    let uiTimeout: TimeInterval = 15

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
    }

    @discardableResult
    func launch(_ scenarios: [String] = [], extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        // Every flag is a "-key value" PAIR: a bare "-UITestMode" swallows the next flag as
        // its value, and on macOS the stray word left over is opened as a document — so the
        // app launches with no window at all.
        var args = ["-UITestMode", "YES", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        if !scenarios.isEmpty { args += ["-UITestScenario", scenarios.joined(separator: ",")] }
        #if os(macOS)
        args += ["-ApplePersistenceIgnoreState", "YES"]
        #endif
        app.launchArguments = args + extra
        app.launch()
        self.app = app
        #if os(macOS)
        app.activate()
        enlargeWindow()
        #endif
        return app
    }

    #if os(macOS)
    /// The window opens at its minimum size (900×450), which cuts the Stitch setup in half;
    /// drag its corner out so whole screens fit, as anyone using the app would.
    private func enlargeWindow() {
        let window = app.windows.firstMatch
        guard window.waitForExistence(timeout: uiTimeout) else { return }
        let before = window.frame
        // A corner drag on the QA guest left the window unresponsive to the next click (the app took 5 s to idle and the
        // toolbar tab never switched), so the window is zoomed with its own button instead of being dragged out.
        if window.buttons["_XCUI:ZoomWindow"].exists { window.buttons["_XCUI:ZoomWindow"].click() }
        _ = before
        // The resize or zoom animates: a click that lands while the window is still moving is lost (the QA guest's
        // About tab click never changed the selection). Wait until the frame has stopped changing.
        var last = window.frame
        var stable = 0
        for _ in 0..<40 where stable < 3 {
            Thread.sleep(forTimeInterval: 0.25)
            let now = window.frame
            stable = (now == last) ? stable + 1 : 0
            last = now
        }
    }
    #endif

    // MARK: - Queries

    /// Any element with this accessibility identifier.
    func el(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }
    func button(_ id: String) -> XCUIElement { app.buttons.matching(identifier: id).firstMatch }
    /// A static text showing exactly `string` (iOS exposes it as the label, macOS as the value).
    func text(_ string: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@ OR title == %@", string, string, string)).firstMatch
    }

    /// Anything on screen whose label, value or title contains `fragment` — for section headers, which macOS 27.2 exposes as
    /// something other than a plain static text in the query's eyes even though the hierarchy lists them as one.
    func anyElement(containing fragment: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@ OR title CONTAINS %@", fragment, fragment, fragment)).firstMatch
    }

    /// A static text containing `fragment`.
    func text(containing fragment: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@ OR title CONTAINS %@", fragment, fragment, fragment)).firstMatch
    }

    /// The text an element shows: its label, or — for macOS static texts — its value.
    func str(_ e: XCUIElement) -> String {
        if !e.label.isEmpty { return e.label }
        return (e.valueText) ?? ""
    }

    /// The 360 viewer's sphere. macOS doesn't expose the SceneKit view to accessibility, so
    /// there it is the sheet the viewer is presented in.
    func viewer360() -> XCUIElement {
        #if os(macOS)
        return app.sheets.containing(.button, identifier: "viewer360.close").firstMatch
        #else
        return el("viewer360.scene")
        #endif
    }

    /// The element that proves a screen is showing. iOS: its navigation bar. macOS draws
    /// no navigation bars (and sheets have no title), so each screen is identified by an
    /// element only it has.
    func screen(_ title: String) -> XCUIElement {
        #if os(macOS)
        let anchors = ["Pano Owl": "library.openFiles", "About": "about.engine",
                       "Panorama": "workbench.edit", "Adjust": "adjust.mode",
                       "Before You Save": "quality.keep"]
        if let id = anchors[title] { return el(id) }
        // A root tab with no unique anchor: its toolbar tab is the selected one.
        return app.tabs.matching(NSPredicate(format: "label == %@ AND value == 1", title)).firstMatch
        #else
        return app.navigationBars[title]
        #endif
    }

    // MARK: - Waiting (never sleep)

    @discardableResult
    func wait(_ e: XCUIElement, _ timeout: TimeInterval? = nil,
              file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        XCTAssertTrue(e.waitForExistence(timeout: timeout ?? uiTimeout),
                      "timed out waiting for \(e)", file: file, line: line)
        return e
    }

    func waitGone(_ e: XCUIElement, _ timeout: TimeInterval? = nil,
                  file: StaticString = #filePath, line: UInt = #line) {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: e)
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: timeout ?? uiTimeout), .completed,
                       "\(e) did not go away", file: file, line: line)
    }

    /// Wait until `e`'s label (or value) satisfies `predicate` (`label` / `value` keys).
    func wait(_ e: XCUIElement, matches predicate: String, _ timeout: TimeInterval? = nil,
              file: StaticString = #filePath, line: UInt = #line) {
        let exp = XCTNSPredicateExpectation(predicate: NSPredicate(format: predicate), object: e)
        XCTAssertEqual(XCTWaiter().wait(for: [exp], timeout: timeout ?? uiTimeout), .completed,
                       "\(e) never matched \(predicate) — label '\(e.exists ? e.label : "<gone>")'",
                       file: file, line: line)
    }

    /// Wait until the text `e` shows satisfies `op` (==, !=, BEGINSWITH, CONTAINS) against `string`.
    func wait(_ e: XCUIElement, text op: String, _ string: String, _ timeout: TimeInterval? = nil,
              file: StaticString = #filePath, line: UInt = #line) {
        let format: String
        if op == "!=" {
            format = "(label != '' AND label != %@) OR (label == '' AND value != %@)"
        } else {
            format = "label \(op) %@ OR value \(op) %@"
        }
        let exp = XCTNSPredicateExpectation(predicate: NSPredicate(format: format, string, string), object: e)
        XCTAssertEqual(XCTWaiter().wait(for: [exp], timeout: timeout ?? uiTimeout), .completed,
                       "\(e) never showed text \(op) '\(string)' — it shows '\(e.exists ? str(e) : "<gone>")'",
                       file: file, line: line)
    }

    func waitEnabled(_ e: XCUIElement, _ enabled: Bool = true, _ timeout: TimeInterval? = nil,
                     file: StaticString = #filePath, line: UInt = #line) {
        wait(e, matches: "enabled == \(enabled ? "true" : "false")", timeout, file: file, line: line)
    }

    // MARK: - Navigation

    /// Select a root tab by its title ("Library", "Capture", "Stitch", "About").
    func tab(_ title: String, file: StaticString = #filePath, line: UInt = #line) {
        let byLabel = NSPredicate(format: "label == %@", title)
        #if os(macOS)
        // macOS draws TabView as a segmented control in the window toolbar.
        let candidates = [app.tabs.matching(byLabel), app.radioButtons.matching(byLabel), app.buttons.matching(byLabel)]
        #else
        let candidates = [app.tabBars.buttons.matching(byLabel), app.buttons.matching(byLabel)]
        #endif
        for q in candidates where q.firstMatch.waitForExistence(timeout: 2) {
            // iPadOS's top tab bar exposes each tab more than once; tap the one that's on screen.
            let hittable = q.allElementsBoundByIndex.first { $0.isHittable }
            (hittable ?? q.firstMatch).hit()
            return
        }
        XCTFail("no tab named \(title)\n\(app.debugDescription)", file: file, line: line)
    }

    /// The selected segment of a segmented picker, by identifier.
    func selectedSegment(_ pickerID: String) -> String? {
        let picker = el(pickerID)
        guard picker.exists else { return nil }
        let selected = picker.buttons.matching(NSPredicate(format: "isSelected == true")).firstMatch
        if selected.exists { return selected.label }
        let radio = picker.radioButtons.matching(NSPredicate(format: "value == 1 OR isSelected == true")).firstMatch
        return radio.exists ? radio.label : nil
    }

    /// Wait until segment `title` of picker `pickerID` is the selected one (the picker may
    /// disappear and come back meanwhile, e.g. while a re-projection runs).
    func waitSelected(_ title: String, in pickerID: String, _ timeout: TimeInterval? = nil,
                      file: StaticString = #filePath, line: UInt = #line) {
        let pred = NSPredicate(format: "label == %@ AND (isSelected == true OR value == 1)", title)
        let seg = el(pickerID).descendants(matching: .any).matching(pred).firstMatch
        let exp = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true"), object: seg)
        XCTAssertEqual(XCTWaiter().wait(for: [exp], timeout: timeout ?? uiTimeout), .completed,
                       "\(title) never became the selected segment of \(pickerID)", file: file, line: line)
    }

    /// Tap a segment (iOS buttons, macOS radio buttons) inside a segmented picker.
    func tapSegment(_ title: String, in pickerID: String, file: StaticString = #filePath, line: UInt = #line) {
        let picker = wait(el(pickerID), file: file, line: line)
        let b = picker.buttons[title]
        if b.exists { b.hit(); return }
        let r = picker.radioButtons[title]
        if r.exists { r.hit(); return }
        XCTFail("no segment \(title) in \(pickerID)\n\(picker.debugDescription)", file: file, line: line)
    }

    var isPad: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad
        #else
        return false
        #endif
    }

    /// Scroll a scrollable container until `e` is hittable (setup screens run long on iPhone).
    func reveal(_ e: XCUIElement, in container: XCUIElement? = nil, maxSwipes: Int = 6) {
        var n = 0
        while !(e.exists && e.isHittable) && n < maxSwipes {
            let c = container ?? app.scrollViews.firstMatch
            #if os(macOS)
            c.scroll(byDeltaX: 0, deltaY: -300)
            #else
            c.swipeUp()
            #endif
            n += 1
        }
    }

    /// Turn a switch on or off and wait until it says so.
    ///
    /// SwiftUI exposes a toggle row as a switch holding a second switch. On iPhone the inner one is
    /// the control itself, so its centre is the control. If the inner one reports the whole row's
    /// frame instead, its centre is empty space between the label and the control on a wide iPad row.
    /// The tap therefore aims at the control: the inner switch when it is control-sized, and
    /// otherwise the trailing end of the row, where the control is drawn. One tap, never repeated:
    /// a switch that ignores a tap must fail. When it does fail, the screenshot and the frames say
    /// whether the tap missed or the app didn't react.
    func flip(_ toggle: XCUIElement, to on: Bool, _ timeout: TimeInterval? = nil,
              file: StaticString = #filePath, line: UInt = #line) {
        let target = on ? "1" : "0"
        XCTAssertNotEqual(toggle.valueText, target, "\(toggle) is already \(on ? "on" : "off")", file: file, line: line)
        let inner = toggle.switches.firstMatch
        let row = toggle.frame
        let innerFrame = inner.exists ? inner.frame : .null
        #if os(iOS)
        let controlSized = !innerFrame.isNull && innerFrame.width > 0 && innerFrame.width <= 100
        // Held as long as a finger holds it: on iPad's half-height settings sheet an instantaneous tap
        // has left the switch unchanged.
        if controlSized {
            inner.press(forDuration: 0.1)
        } else {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
                .withOffset(CGVector(dx: -32, dy: 0)).press(forDuration: 0.1)
        }
        #else
        inner.exists ? inner.hit() : toggle.hit()
        #endif
        let deadline = Date().addingTimeInterval(timeout ?? uiTimeout)
        while Date() < deadline {
            if toggle.exists, toggle.valueText == target { return }
            Thread.sleep(forTimeInterval: 0.25)
        }
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "switch-did-not-flip"
        shot.lifetime = .keepAlways
        add(shot)
        XCTFail("""
            \(toggle) stayed '\(toggle.exists ? toggle.valueText ?? "nil" : "<gone>")', expected '\(target)'. Row \(row), \
            inner switch \(innerFrame) value '\(inner.exists ? inner.valueText ?? "nil" : "<none>")', \
            window \(app.windows.firstMatch.frame)
            """, file: file, line: line)
    }

    /// Drag across `e` by (dx, dy) points — a look-around in the 360 viewer, a handle drag.
    func drag(_ e: XCUIElement, dx: CGFloat, dy: CGFloat) {
        let start = e.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = start.withOffset(CGVector(dx: dx, dy: dy))
        #if os(macOS)
        start.click(forDuration: 0.1, thenDragTo: end)
        #else
        start.press(forDuration: 0.05, thenDragTo: end)
        #endif
    }

    /// Drag `e` onto `target` (a corner handle onto the preview's centre).
    func drag(_ e: XCUIElement, to target: XCUIElement) {
        #if os(macOS)
        e.click(forDuration: 0.1, thenDragTo: target)
        #else
        e.press(forDuration: 0.1, thenDragTo: target)
        #endif
    }
}


extension XCUIElement {
    /// A tap on iOS; on the Mac a click at the element's centre. `XCUIElement.tap()` on a macOS control took about 5 s to
    /// synthesize on the QA guest (macOS 27.2) and often changed nothing; a click at the centre goes straight to the event.
    func hit() {
        #if os(macOS)
        coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        #else
        tap()
        #endif
    }
}

extension XCUIElement {
    /// The element's value as text. A switch or slider reports its value as a string on some macOS releases and as a number on
    /// others (the QA guest's 27.2 gives `1`, not `"1"`), so `value as? String` alone reads nil there.
    var valueText: String? {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }
}

extension PanoUITestCase {
    /// Wait until the element's value, read as text (see `valueText`), equals — or with `equal: false`, differs from — `expected`.
    func waitValue(_ e: XCUIElement, equal: Bool = true, _ expected: String, _ timeout: TimeInterval? = nil,
                   file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout ?? uiTimeout)
        while Date() < deadline {
            if e.exists, (e.valueText == expected) == equal { return }
            Thread.sleep(forTimeInterval: 0.25)
        }
        XCTFail("\(e) value stayed '\(e.valueText ?? "nil")', expected \(equal ? "==" : "!=") '\(expected)'", file: file, line: line)
    }
}
