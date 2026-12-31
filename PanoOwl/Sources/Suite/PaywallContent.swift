//
//  PaywallContent.swift
//  Pano Owl
//
//  What Pano Owl's paywall shows. Buying stays in the app's own store.
//

import SwiftUI
import MillerSuite

extension SuiteShowcaseStyle {
    static let panoOwl = SuiteShowcaseStyle(always: .dark, SuiteTheme(background: ["#0A0A2A", "#141050"], surface: "#1C1860", surfaceStroke: "#3C3876", accent: ["#4F3BE0", "#8B2FD6"],
                                  textPrimary: "#ffffff", textSecondary: "#C3C2F2", titleDesign: .rounded))
}

extension SuiteShowcaseContent {
    /// - Parameter thanks: takes the place of the "free for everyone" line, for example for someone who bought the app before it went free.
    @MainActor static func panoOwl(thanks: String? = nil) -> SuiteShowcaseContent {
        func picture(_ name: String, from: CGFloat = 520) -> AnyViewBox { AnyViewBox(PaywallPicture(narrow: "Paywall-\(name)", wide: "Paywall-\(name)-wide", from: from)) }
        return SuiteShowcaseContent(
            appName: "Pano Owl",
            headline: String(localized: "The whole view,\nevery time"),
            subheadline: String(localized: "Keep every panorama you make, at its full size."),
            hero: picture("hero"),
            sections: [
                .card(.init(title: String(localized: "Keep every one"),
                            detail: String(localized: "Free keeps one panorama a month."),
                            artHeight: 214, art: picture("keep-every-one"))),
                .card(.init(title: String(localized: "Every last detail"),
                            detail: String(localized: "Free panoramas stop at 100 megapixels. Pro removes that limit."),
                            artHeight: 206, art: picture("every-last-detail"))),
                .card(.init(title: String(localized: "Big enough for the wall"),
                            detail: String(localized: "Full size files hold up in a large print."),
                            artHeight: 206, art: picture("big-enough-for-the-wall"))),
            ],
            featured: [PanoSuiteConfig.monthlyID, PanoSuiteConfig.yearlyID, PanoSuiteConfig.lifetimeID],
            preselected: PanoSuiteConfig.yearlyID,
            bundlesTitle: String(localized: "Or unlock every app I make"),
            bundles: [
                .init(tier: .suite, title: String(localized: "Miller Suite"), detail: String(localized: "Pano Owl and every utility."),
                      art: AnyViewBox(PaywallBundles.wall(.suite, own: PanoSuiteConfig.bundleID, colors: [Color(red: 0.247, green: 0.420, blue: 1.000), Color(red: 0.059, green: 0.639, blue: 0.780)]))),
                .init(tier: .ultimate, title: String(localized: "Ultimate"), detail: String(localized: "Every app and every game."),
                      art: AnyViewBox(PaywallBundles.wall(.ultimate, own: PanoSuiteConfig.bundleID, colors: [Color(red: 0.247, green: 0.420, blue: 1.000), Color(red: 0.627, green: 0.169, blue: 0.878)]))),
            ],
            freeNote: thanks ?? String(localized: "Free for everyone: stitch, adjust, view in 360, and keep one panorama a month."),
            supportNote: PanoPlans.supportNote,
            termsURL: PanoSuiteConfig.termsURL,
            privacyURL: PanoSuiteConfig.privacyURL)
    }
}
