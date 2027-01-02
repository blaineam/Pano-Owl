#if os(macOS)
import Testing
import SwiftUI
import AppKit
import MillerSuite
@testable import Pano_Owl

/// The plans screen's pictures, and the screens that show it, built in a real window.
@Suite("Plans layout")
@MainActor
struct PlansLayoutTests {

    /// Puts a view in a window, lets SwiftUI build it, and returns the size it wants.
    private func lay(_ view: some View, width: CGFloat, height: CGFloat) async -> CGSize {
        let host = NSHostingView(rootView: view.frame(width: width, height: height))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(700))
        window.displayIfNeeded()
        let size = host.fittingSize
        window.close()
        return size
    }

    @Test("Ultimate's picture shows every app of both kinds once")
    func bundleApps() {
        let suite = PaywallBundles.ids(.suite), games = PaywallBundles.ids(.playerWon), all = PaywallBundles.ids(.ultimate)
        #expect(all.count == suite.count + games.count)
        #expect(Set(all) == Set(suite).union(games))
        #expect(Set(all).count == all.count, "no app twice")
    }

    @Test("The plans screen lays out narrow and wide", arguments: [CGSize(width: 400, height: 800), CGSize(width: 900, height: 700)])
    func plans(size: CGSize) async {
        let screen = SuiteShowcaseView(store: CapturePlansStore(), content: PanoPlans.content(for: PanoOwned()),
                                       style: .panoOwl, focus: PanoSuiteConfig.yearlyID) { _ in }
        let laid = await lay(screen, width: size.width, height: size.height)
        #expect(laid == size)
    }

    @Test("Each picture and bundle wall lays out")
    func pictures() async {
        let picture = await lay(PaywallPicture(narrow: "Paywall-hero", wide: "Paywall-hero-wide"), width: 600, height: 300)
        #expect(picture == CGSize(width: 600, height: 300))
        for tier in [SuiteTier.suite, .ultimate] {
            let wall = await lay(PaywallBundles.wall(tier, own: PanoSuiteConfig.bundleID, colors: [.blue, .purple]),
                                 width: 400, height: 220)
            #expect(wall == CGSize(width: 400, height: 220))
        }
    }

    @Test("The About tab, with its plan rows, lays out")
    func about() async {
        let laid = await lay(AboutView(), width: 700, height: 900)
        #expect(laid == CGSize(width: 700, height: 900))
    }
}
#endif
