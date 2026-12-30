import SwiftUI
import MillerSuite

/// The plans screen and the notices that lead to it. Prices always come from the App Store.
enum PanoPlans {
    /// Pano Owl's violet to royal blue, lightened until it reads on the dark ground: the accent is
    /// 5.2:1 or better there, and the dark label on the button 6.3:1.
    static let theme = SuiteTheme(
        background: ["#120B2B", "#16173F"],
        surface: "#231A47",
        surfaceStroke: "#3D3170",
        accent: ["#9B7DFF", "#6D8BFF"],
        textPrimary: "#F5F2FF",
        textSecondary: "#B9B0DB",
        onAccent: "#0D0824",
        cornerRadius: 16,
        surfaceStyle: .solid)

    @MainActor static var content: SuitePaywallContent {
        SuitePaywallContent(
            appName: "Pano Owl",
            headline: String(localized: "Every panorama, at full size"),
            covers: String(localized: "Get Pano Owl Pro, or have it included with Miller Suite or Ultimate."),
            features: [
                .init(title: String(localized: "Unlimited panoramas"),
                      detail: String(localized: "Keep as many as you like. Free includes one each month."),
                      symbol: "infinity"),
                .init(title: String(localized: "Full-size export"),
                      detail: String(localized: "Save every pixel your photos hold. Free panoramas are up to 100 MP."),
                      symbol: "arrow.up.left.and.arrow.down.right"),
                .init(title: String(localized: "Shortcuts too"),
                      detail: String(localized: "The Stitch Panorama action runs as often as you want, at full size."),
                      symbol: "square.stack.3d.up"),
            ],
            hero: AnyViewBox(PlansHero()),
            termsURL: PanoSuiteConfig.termsURL,
            privacyURL: PanoSuiteConfig.privacyURL)
    }
}

/// iPad and Mac: three overlapping frames settling into one wide panorama.
private struct PlansHero: View {
    var body: some View {
        ZStack {
            PanoTheme.backgroundGradient
            HStack(spacing: -34) {
                ForEach(0..<3, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(.white.opacity(0.10 + Double(i) * 0.05))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.45), lineWidth: 1.5))
                        .frame(width: 118, height: 132)
                        .rotationEffect(.degrees(Double(i - 1) * 5))
                }
            }
            Image(systemName: "pano")
                .font(.system(size: 54, weight: .light))
                .foregroundStyle(.white)
        }
    }
}

/// The plans, as a sheet. Closes itself once something is unlocked.
struct PanoPlansSheet: View {
    @State private var model = SuitePaywallModel(bundleID: PanoSuiteConfig.bundleID, family: .utility,
                                                 lifetimeProductID: PanoSuiteConfig.lifetimeID,
                                                 ownSubscriptionIDs: PanoSuiteConfig.subscriptionIDs,
                                                 ownName: "Pano Owl")
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SuitePaywallView(model: model, content: PanoPlans.content, theme: PanoPlans.theme)
            .onAppear { PlansOffer.center.plansOpened() }
            .task {
                model.onPurchased = {
                    await PanoSuite.shared.refresh()
                    if PanoGate.shared.isPro { dismiss() }
                }
            }
            #if os(macOS)
            .frame(minWidth: 760, idealWidth: 860, minHeight: 620, idealHeight: 700)
            #endif
    }
}

extension PanoGate {
    /// Whether to show anything about limits: never to someone who paid, and not before we know.
    var showsLimits: Bool { !isPro && PanoSuite.shared.isSettled }

    nonisolated static func usedText() -> String {
        String(localized: "You kept your free panorama for \(PanoPlan.monthText()). The next one is free on \(PanoPlan.resetText()).")
    }
}

/// What a free user has left, with a way to the plans. Shown before any work starts.
struct FreePlanCard: View {
    @State private var gate = PanoGate.shared
    @State private var showPlans = false

    var body: some View {
        if gate.showsLimits {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: gate.freeLeft > 0 ? "gift" : "calendar")
                    .font(.title3).foregroundStyle(.white.opacity(0.9)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    if gate.freeLeft > 0 {
                        Text("Your free panorama for \(PanoPlan.monthText()) is ready to use.")
                            .font(.footnote.weight(.semibold))
                        Text("Keep one a month, up to 100 MP. Trying things out never counts.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(PanoGate.usedText()).font(.footnote.weight(.semibold))
                        Text("You can still redo and save that one.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("plan.status")
                Spacer(minLength: 0)
                Button("See Plans") { showPlans = true }
                    .buttonStyle(.bordered).controlSize(.small)
                    .accessibilityIdentifier("plan.seePlans")
            }
            .padding(12)
            .background(PanoTheme.accent.opacity(0.18), in: RoundedRectangle(cornerRadius: 14))
            .sheet(isPresented: $showPlans) { PanoPlansSheet() }
        }
    }
}

/// About tab: which plan this is, and how to change it.
struct PlanSection: View {
    @State private var gate = PanoGate.shared
    @State private var showPlans = false

    var body: some View {
        Section {
            if gate.isPro {
                Label("You have Pano Owl Pro", systemImage: "checkmark.seal.fill")
                    .accessibilityIdentifier("about.plan")
                Link("Manage Subscriptions", destination: PanoSuiteConfig.manageSubscriptionsURL)
                    .accessibilityIdentifier("about.manageSubscriptions")
            } else if gate.showsLimits {
                Text(gate.freeLeft > 0
                     ? String(localized: "Your free panorama for \(PanoPlan.monthText()) is ready to use.")
                     : PanoGate.usedText())
                    .accessibilityIdentifier("about.plan")
                Button("See Plans") { showPlans = true }
                    .accessibilityIdentifier("about.seePlans")
                    .sheet(isPresented: $showPlans) { PanoPlansSheet() }
            }
        } header: {
            Text("Plan")
        } footer: {
            Text(gate.isPro ? String(localized: "No limits on panoramas or export size.") : SuiteCopy.supportNote)
        }
    }
}

/// Offers the plans on its own, once, after the first finished panorama was seen and put away, and
/// then rarely (`SuiteOfferPolicy` has the rules). Never to someone who paid.
@MainActor
enum PlansOffer {
    static let center = makeCenter()

    private static func makeCenter() -> SuiteOfferCenter {
        let center = SuiteOfferCenter(
            policy: SuiteOfferPolicy(appID: PanoSuiteConfig.bundleID, rules: .utility),
            productIDs: PanoSuiteConfig.subscriptionIDs + [PanoSuiteConfig.lifetimeID],
            ownership: {
                await PanoSuite.shared.refresh()
                guard PanoSuite.shared.isSettled else { return .unknown }
                return await .check(alreadyPaid: PanoGate.shared.isPro)
            })
        // Launch arguments that stage a screen for pictures.
        let staged = ProcessInfo.processInfo.arguments.contains { $0 == "-PanoOwlTab" || $0 == "-PanoOwlDemo" }
        center.isEnabled = !staged
        #if DEBUG
        if UITestMode.isActive { center.isEnabled = false }
        #endif
        return center
    }
}
