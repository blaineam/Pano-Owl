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

    /// Someone who bought the app before it was free is thanked, and only offered the bigger plans.
    func testEarlierBuyerIsThankedAndOnlyOfferedBundles() {
        launch(["earlier-buyer"])
        tab("About")
        XCTAssertEqual(str(wait(el("about.plan"))), "You have Pano Owl Pro")
        button("about.seePlans").hit()
        wait(el("SuiteShowcaseHeadline"))
        wait(el("SuiteOffer.\(Self.id)suite.suite.yearly"))
        for id in Self.ownPlans { XCTAssertFalse(el("SuiteOffer.\(id)").exists, "\(id) is already theirs") }
        wait(text(containing: "Thank you for buying Pano Owl"))
        picture("earlier-buyer")
        button("SuiteShowcaseClose").hit()
        waitGone(el("SuiteShowcaseHeadline"))
    }

    func testAboutLeadsToThePlans() {
        launch(["free"])
        tab("About")
        XCTAssertTrue(str(wait(el("about.plan"))).contains("is ready to use"))
        picture("about-free")
        button("about.seePlans").hit()
        wait(el("SuiteShowcaseHeadline"))
        wait(el("SuiteOffer.\(Self.id)pro.yearly"))
        #if os(iOS)
        XCTAssertTrue(el("SuiteOffer.\(Self.id)pro.yearly").isSelected, "Pano Owl's own yearly plan comes first")
        #endif
        for id in Self.ownPlans { XCTAssertTrue(el("SuiteOffer.\(id)").exists, id) }
        XCTAssertTrue(str(el("SuiteRenewalLine")).contains("$29.99 per year"), str(el("SuiteRenewalLine")))
        for id in ["SuiteShowcaseRestore", "SuiteShowcaseTerms", "SuiteShowcasePrivacy", "SuiteBundle.suite", "SuiteBundle.ultimate"] {
            XCTAssertTrue(el(id).exists, id)
        }
        let note = str(el("SuiteSupportNote"))
        XCTAssertTrue(note.contains("completely optional") && note.contains("the app keeps working either way"), note)
        picture("plans-screen")
        button("SuiteShowcaseClose").hit()
        waitGone(el("SuiteShowcaseHeadline"))
    }

    fileprivate static let id = "com.blainemiller.OwlPano."
    fileprivate static let ownPlans = ["pro.monthly", "pro.yearly", "lifetime"].map { id + $0 }
    fileprivate static let bundlePlans = ["suite.monthly", "suite.yearly", "ultimate.monthly", "ultimate.yearly", "ultimate.lifetime"]
        .map { id + "suite." + $0 }

    #if os(iOS)
    /// One picture for each purchase in App Store Connect, opened on that purchase (attachments `review-<product id>`).
    func testReviewPictureOfEveryPurchase() {
        for id in Self.ownPlans + Self.bundlePlans {
            launch(["free"], extra: ["-PanoOwlPlans", id])
            let tile = wait(el("SuiteOffer.\(id)"))
            XCTAssertTrue(tile.isSelected, "\(id) must be the selected purchase")
            Thread.sleep(forTimeInterval: 3)   // the sheet and its pictures settle
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "review-\(id)"
            shot.lifetime = .keepAlways
            add(shot)
            app.terminate()
        }
    }

    private func storeSession() throws -> SKTestSession {
        let session = try SKTestSession(configurationFileNamed: "PanoOwl")
        session.resetToDefaultState()
        session.clearTransactions()
        session.disableDialogs = true
        return session
    }

    private func openPlansFromAbout() {
        launch(["store"])
        tab("About")
        wait(button("about.seePlans")).hit()
        wait(el("SuiteShowcaseHeadline"))
    }

    /// The plans screen with real product data (the local StoreKit configuration), a purchase, and
    /// the app unlocking.
    func testPlansAndPurchase() throws {
        let session = try storeSession()
        openPlansFromAbout()
        for (id, price) in zip(Self.ownPlans, ["$3.99", "$29.99", "$79.99"]) {
            let tile = wait(el("SuiteOffer.\(id)"))
            XCTAssertTrue(tile.label.contains(price), "\(id): \(tile.label)")
        }
        wait(el("SuiteRenewalLine"))
        picture("store-prices")

        el("SuiteOffer.\(Self.id)lifetime").hit()
        wait(button("SuiteShowcaseBuy"), text: "CONTAINS", "$79.99")
        button("SuiteShowcaseBuy").hit()
        wait(el("about.plan"), text: "==", "You have Pano Owl Pro", 30)
        waitGone(el("SuiteShowcaseHeadline"))
        picture("unlocked")
        _ = session
    }

    /// A Miller Suite plan bought here opens Pano Owl, and then only Ultimate is still for sale.
    func testBuyingMillerSuiteUnlocksPanoOwl() throws {
        let session = try storeSession()
        openPlansFromAbout()
        let suite = wait(button("SuiteBundle.suite"))
        reveal(suite, in: el("SuiteShowcasePage"))
        suite.hit()
        let yearly = wait(el("SuiteOffer.\(Self.id)suite.suite.yearly"))
        XCTAssertTrue(yearly.isSelected)
        XCTAssertTrue(yearly.label.contains("$119.99"), yearly.label)
        picture("suite-plans")
        button("SuiteShowcaseBuy").hit()
        wait(el("about.plan"), text: "==", "You have Pano Owl Pro", 30)
        waitGone(el("SuiteShowcaseHeadline"))

        button("about.seePlans").hit()
        wait(el("SuiteOffer.\(Self.id)suite.ultimate.yearly"))
        XCTAssertFalse(el("SuiteBundle.suite").exists)
        for id in Self.ownPlans { XCTAssertFalse(el("SuiteOffer.\(id)").exists, id) }
        picture("after-suite")
        _ = session
    }
    #endif
}

#if os(iOS)
/// Every purchase buys and unlocks, and comes back after a relaunch and Restore.
extension PlansUITests {
    private func sweepSession() throws -> SKTestSession {
        let session = try SKTestSession(configurationFileNamed: "PanoOwl")
        session.resetToDefaultState(); session.clearTransactions(); session.disableDialogs = true
        return session
    }
    func testSweepBuyEveryPurchase() throws {
        for id in Self.ownPlans + Self.bundlePlans {
            let session = try sweepSession()
            launch(["store"], extra: ["-PanoOwlPlans", id])
            XCTAssertTrue(wait(el("SuiteOffer.\(id)")).isSelected, id)
            wait(button("SuiteShowcaseBuy")).hit()
            waitGone(el("SuiteShowcaseHeadline"))
            tab("About")
            wait(el("about.plan"), text: "==", "You have Pano Owl Pro", 30)
            app.terminate()
            // the same purchase, met again by a fresh launch
            launch(["store"]); tab("About")
            wait(el("about.plan"), text: "==", "You have Pano Owl Pro", 30)
            app.terminate()
            _ = session
        }
    }
    @MainActor func testSweepRestore() async throws {   // async, so it needs saying: the app is launched on the main thread
        let session = try sweepSession()
        for id in [Self.ownPlans[2], Self.bundlePlans[4]] {
            session.clearTransactions()
            launch(["store"]); tab("About")
            wait(button("about.seePlans")).hit()
            wait(el("SuiteShowcaseHeadline"))
            _ = try await session.buyProduct(identifier: id)
            let restore = el("SuiteShowcaseRestore")
            // The app may hear of the purchase by itself and close the plans; Restore is tapped while it is there.
            if !restore.waitForNonExistence(timeout: 5) { restore.hit() }
            wait(el("about.plan"), text: "==", "You have Pano Owl Pro", 30)
            app.terminate()
        }
    }
}
#endif
