import SwiftUI
import MillerSuite

/// The plans screen's store and the words around it. What it shows is in PaywallContent.swift.
/// Buying stays in the shared `SuitePaywallModel`, and `PanoSuite` answers what is already owned.
@MainActor
enum PanoPlans {
    /// Wording Blaine approved; the same in every app.
    static var supportNote: String {
        String(localized: "Paid features are completely optional. This is one of more than 24 apps that one person makes as a hobby project, not as a full-time job. Your support funds new features and the fixes each new device and software update requires. If you find it useful, it is appreciated, and the app keeps working either way.")
    }

    static func content(for owned: PanoOwned) -> SuiteShowcaseContent {
        .panoOwl(thanks: owned.boughtEarlier
                 ? String(localized: "Thank you for buying Pano Owl when it was a paid app. You keep everything.") : nil)
    }

    /// Pano Owl Pro (monthly, yearly, lifetime), Miller Suite and Ultimate, with the App Store's own prices.
    static func store(owned: @escaping @MainActor () -> PanoOwned = { PanoSuite.shared.owned },
                      refresh: @escaping @MainActor () async -> Void = { await PanoSuite.shared.refreshAfterPurchase() })
        -> SuiteModelShowcaseStore {
        let model = SuitePaywallModel(bundleID: PanoSuiteConfig.bundleID, family: .utility,
                                      lifetimeProductID: PanoSuiteConfig.lifetimeID,
                                      ownSubscriptionIDs: PanoSuiteConfig.subscriptionIDs, ownName: "Pano Owl")
        model.onPurchased = refresh
        return SuiteModelShowcaseStore(model: model) { id, tier in owned().has(id, tier: tier) }
    }

    fileprivate static func storeForThisLaunch() -> any SuiteShowcaseStore {
        #if DEBUG
        if PlansCapture.usesListedPrices { return CapturePlansStore() }
        #endif
        return store()
    }

    fileprivate static var focus: String? {
        #if DEBUG
        return PlansCapture.focus
        #else
        return nil
        #endif
    }
}

/// The plans, as a sheet. Closes itself once something is unlocked.
struct PanoPlansSheet: View {
    @State private var store = PanoPlans.storeForThisLaunch()
    @State private var suite = PanoSuite.shared
    @State private var gate = PanoGate.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SuiteShowcaseView(store: store, content: PanoPlans.content(for: suite.owned), style: .panoOwl, focus: PanoPlans.focus) { _ in
            dismiss()
        }
        .onAppear { PlansOffer.center.plansOpened() }
        .task { await suite.refresh() }
        // Restored, or unlocked by a purchase in another app while this was open.
        .onChange(of: gate.isPro) { _, isPro in if isPro { dismiss() } }
    }
}

#if DEBUG
/// App Review pictures and UI tests: `-PanoOwlPlans <product id>` opens the plans at launch with that purchase selected.
enum PlansCapture {
    static let focus: String? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-PanoOwlPlans"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }()
    /// The simulator has no App Store catalogue, so these launches show the listed prices and can't buy anything.
    /// UI tests with the `store` scenario use a local StoreKit configuration instead.
    static var usesListedPrices: Bool { UITestMode.has(.store) ? false : focus != nil || UITestMode.isActive }
}

@MainActor @Observable
final class CapturePlansStore: SuiteShowcaseStore {
    private static let listed: [(id: String, price: String)] = [
        (PanoSuiteConfig.monthlyID, "3.99"), (PanoSuiteConfig.yearlyID, "29.99"), (PanoSuiteConfig.lifetimeID, "79.99"),
        ("com.blainemiller.OwlPano.suite.suite.monthly", "14.99"), ("com.blainemiller.OwlPano.suite.suite.yearly", "119.99"),
        ("com.blainemiller.OwlPano.suite.ultimate.monthly", "17.99"), ("com.blainemiller.OwlPano.suite.ultimate.yearly", "149.99"),
        ("com.blainemiller.OwlPano.suite.ultimate.lifetime", "499.99"),
    ]

    var offers: [SuiteShowcaseOffer] {
        let owned = PanoSuite.shared.owned
        return Self.listed.map { id, price in
            let tier = SuiteProductID.parse(id)?.tier
            let (name, term): (String, SuiteShowcaseOffer.Term) = id.hasSuffix("monthly") ? ("Monthly", .monthly(trialDays: nil))
                : id.hasSuffix("yearly") ? ("Yearly", .yearly(trialDays: nil)) : ("Lifetime", .once)
            return SuiteShowcaseOffer(id: id, name: name, displayPrice: "$" + price, price: Decimal(string: price) ?? 0, term: term,
                                      owned: owned.has(id, tier: tier), bundle: tier)
        }
    }
    var busy: Bool { false }
    var message: String? { nil }
    func load() async {}
    func buy(_ id: String) async -> SuiteShowcaseOutcome { .cancelled }
    func restore() async {}
}
#endif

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

/// The way to the plans from the library's top corner, in the screen's own colors. Quiet once something is owned, and until the App Store has answered,
/// so someone who paid never sees it bright.
struct PlansCornerButton: View {
    @State private var gate = PanoGate.shared
    @State private var showPlans = false

    var body: some View {
        SuitePlansButton(owned: !gate.showsLimits, colors: [PanoTheme.violet, PanoTheme.royalBlue]) { showPlans = true }
            .sheet(isPresented: $showPlans) { PanoPlansSheet() }
    }
}

/// About tab: which plan this is, and how to change it.
struct PlanSection: View {
    @State private var gate = PanoGate.shared
    @State private var suite = PanoSuite.shared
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
            }
            // One button for both cases, so the sheet it carries survives the moment of the purchase.
            // With Pro it still leads to the bigger plans, until there is nothing left to buy.
            if gate.isPro ? !suite.owned.ownsEverything : gate.showsLimits {
                Button("See Plans") { showPlans = true }
                    .accessibilityIdentifier("about.seePlans")
                    .sheet(isPresented: $showPlans) { PanoPlansSheet() }
            }
        } header: {
            Text("Plan")
        } footer: {
            Text(gate.isPro ? String(localized: "No limits on panoramas or export size.") : PanoPlans.supportNote)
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
            productIDs: PanoSuiteConfig.productIDs,
            ownership: {
                await PanoSuite.shared.refresh()
                guard PanoSuite.shared.isSettled else { return .unknown }
                return await .check(alreadyPaid: PanoGate.shared.isPro)
            })
        // Launch arguments that stage a screen for pictures.
        let staged = ProcessInfo.processInfo.arguments.contains { $0 == "-PanoOwlTab" || $0 == "-PanoOwlDemo" }
        center.isEnabled = !staged
        #if DEBUG
        if UITestMode.isActive || PlansCapture.focus != nil { center.isEnabled = false }
        #endif
        return center
    }
}
