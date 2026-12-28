import XCTest
#if os(iOS)
import StoreKitTest
#endif

/// The free tier as people meet it: what's left, keeping a panorama, what happens after, and the
/// plans. Every screen is attached as a picture (`plans-…`), pass or fail.
final class PlansUITests: PanoUITestCase {

    private func picture(_ name: String) {
        #if os(macOS)
        let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        #else
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        #endif
        shot.name = "plans-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func open(_ scenarios: [String]) {
        launch(scenarios)
        tab("Stitch")
        wait(screen("Stitch"))
    }

    /// Free, nothing kept yet: the setup says so, a stitch runs, Save waits for Keep, and keeping
    /// is asked for once.
    func testKeepingTheFreePanorama() {
        open(["free"])
        XCTAssertTrue(str(wait(el("plan.status"))).contains("is ready to use"), str(el("plan.status")))
        picture("free-ready")

        let files = wait(button("stitch.fromFiles"))
        reveal(files)
        files.hit()
        wait(el("stitch.result.size"), stitchTimeout)
        XCTAssertFalse(button("stitch.savePhotos").exists, "nothing to save until it's kept")
        XCTAssertFalse(button("stitch.saveFiles").exists)
        XCTAssertTrue(str(wait(el("stitch.keep.note"))).hasPrefix("Keeping this uses your free panorama for"))
        picture("keep")

        button("stitch.keep").hit()
        let save = wait(button("stitch.savePhotos"))
        XCTAssertTrue(button("stitch.saveFiles").exists)
        save.hit()
        wait(save, text: "==", "Saved ✓")

        // The same photos again: no second question.
        button("stitch.new").hit()
        XCTAssertTrue(str(wait(el("plan.status"))).contains("The next one is free on"))
        reveal(files)
        files.hit()
        wait(el("stitch.result.size"), stitchTimeout)
        XCTAssertTrue(wait(button("stitch.savePhotos")).exists)
        XCTAssertFalse(button("stitch.keep").exists)
    }

    /// Free, already used on another set: said up front, and new photos stop before any waiting.
    func testAfterTheFreePanoramaIsUsed() {
        open(["free-used"])
        XCTAssertTrue(str(wait(el("plan.status"))).contains("The next one is free on"), str(el("plan.status")))
        picture("free-used")

        let files = wait(button("stitch.fromFiles"))
        reveal(files)
        files.hit()
        XCTAssertTrue(str(wait(el("stitch.locked.message"))).hasPrefix("You kept your free panorama for"))
        picture("locked")
        XCTAssertFalse(button("stitch.locked.go").exists)
        button("stitch.locked.back").hit()
        wait(el("plan.status"))
    }

    #if os(iOS)
    func testCaptureSaysSoBeforeTheSweep() {
        launch(["free-used", "capture-controls"])
        tab("Capture")
        XCTAssertTrue(str(wait(el("capture.planNotice"))).hasPrefix("Free panorama used."))
        picture("capture-notice")
    }
    #endif

    /// With Pro there is no trace of limits anywhere.
    func testProShowsNoLimits() {
        open([])
        XCTAssertTrue(wait(button("stitch.selectPhotos")).exists)
        XCTAssertFalse(el("plan.status").exists)
        tab("About")
        XCTAssertEqual(str(wait(el("about.plan"))), "You have Pano Owl Pro")
        picture("about-pro")
    }

    func testAboutLeadsToThePlans() {
        launch(["free"])
        tab("About")
        XCTAssertTrue(str(wait(el("about.plan"))).contains("is ready to use"))
        picture("about-free")
        button("about.seePlans").hit()
        wait(text("Every panorama, at full size"))
    }

    #if os(iOS)
    /// The plans screen with real product data (the local StoreKit configuration), a purchase, and
    /// the app unlocking.
    func testPlansAndPurchase() throws {
        let session = try SKTestSession(configurationFileNamed: "PanoOwl")
        session.resetToDefaultState()
        session.clearTransactions()
        session.disableDialogs = true

        launch(["store"])
        tab("About")
        button("about.seePlans").hit()
        for (name, price) in [("Pano Owl Monthly", "$3.99"), ("Pano Owl Yearly", "$29.99"), ("Lifetime", "$79.99")] {
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
            wait(row)
            XCTAssertTrue(row.label.contains(price), "\(name): \(row.label)")
        }
        wait(el("SuiteRenewalLine"))
        XCTAssertTrue(app.buttons["Restore purchases"].exists)
        picture("plans-screen")

        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Lifetime'")).firstMatch.hit()
        app.buttons["Unlock for good"].hit()
        wait(el("about.plan"), text: "==", "You have Pano Owl Pro", 30)
        picture("unlocked")
    }
    #endif
}
