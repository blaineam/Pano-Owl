import Foundation
import Observation
import StoreKit
import CryptoKit
import MillerSuite
#if DEBUG
import os
#endif

// Who has paid. `PanoGate` (PanoPlan.swift) holds the answer and the free tier's rules; this file
// asks the App Store and the Miller Suite and tells it.

/// Everything here has to agree with App Store Connect and with the release that goes free.
enum PanoSuiteConfig {
    static let bundleID = "com.blainemiller.OwlPano"

    static let monthlyID = "com.blainemiller.OwlPano.pro.monthly"
    static let yearlyID = "com.blainemiller.OwlPano.pro.yearly"
    static let lifetimeID = "com.blainemiller.OwlPano.lifetime"
    static let subscriptionIDs = [monthlyID, yearlyID]
    /// Miller Suite monthly and yearly, and Ultimate monthly, yearly and lifetime, as this app sells them.
    static let bundleIDs = StoreKitSuiteSource.productIDs(bundleID: bundleID, family: .utility)
    /// Every purchase on the plans screen.
    static let productIDs = subscriptionIDs + [lifetimeID] + bundleIDs

    /// People who bought Pano Owl while it cost money keep everything, forever. All three values
    /// name the release that goes out with the free price:
    ///   • no build sold for money may be numbered `firstFreeBuild` or higher;
    ///   • `freeSince` is when the price drops. Earlier is safe (the build number still covers a
    ///     later buyer), and must be checked on release day.
    /// Release order: price to free first, then this version, so nobody can pay for a version
    /// that counts as free.
    static let earlierBuyers = SuiteGrandfather.Cutoff(
        firstFreeBuild: 150,
        firstFreeMacVersion: "2.7.0",
        freeSince: Date(timeIntervalSince1970: 1_798_416_000),   // 2026-12-28 00:00 UTC
        stillPaid: false)

    static let termsURL = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!
    static let privacyURL = URL(string: "https://wemiller.com/privacy/")!
    static let manageSubscriptionsURL = URL(string: "https://apps.apple.com/account/subscriptions")!

    /// The list of apps the Suite covers is private and added at build time.
    static let registryJSON = Bundle.main.url(forResource: "MillerSuiteRegistry", withExtension: "json")
        .flatMap { try? Data(contentsOf: $0) }

    /// Pano Owl itself always counts, so a plan bought here opens it even in a build without the list.
    /// Plans bought in the other apps need the list.
    static func catalog(registryJSON: Data?) -> SuiteCatalog {
        var catalog = registryJSON.flatMap { try? SuiteCatalog(registryJSON: $0) } ?? SuiteCatalog()
        if catalog.families[bundleID] == nil { catalog.families[bundleID] = .utility }
        return catalog
    }
}

/// What this person already has, so the plans screen never sells it to them again.
struct PanoOwned: Equatable, Sendable {
    /// Bought Pano Owl while it cost money.
    var boughtEarlier = false
    /// Unlocked, but the App Store can't say right now what for.
    var unconfirmed = false
    /// Active product ids: this app's own, and the Miller Suite plan it shares with the other apps.
    var products: Set<String> = []

    private var plans: [SuiteProductID] { products.compactMap(SuiteProductID.parse) }
    /// A Miller Suite or Ultimate plan. Player Won covers games only.
    var hasBundle: Bool { plans.contains { $0.tier.covers(.utility) } }
    /// Ultimate includes every app and game, so there is nothing left to sell.
    var ownsEverything: Bool { plans.contains { $0.tier == .ultimate } }

    func has(_ productID: String, tier: SuiteTier?) -> Bool {
        if ownsEverything { return true }
        // With only the smaller plan, Ultimate stays for sale.
        if let tier { return plans.contains { $0.tier == tier } }
        if boughtEarlier || unconfirmed || hasBundle || products.contains(PanoSuiteConfig.lifetimeID) { return true }
        // From yearly there is no step down to monthly.
        if productID == PanoSuiteConfig.monthlyID, products.contains(PanoSuiteConfig.yearlyID) { return true }
        return products.contains(productID)
    }
}

/// Pano Owl's own reasons to be unlocked: bought before it went free, or Pano Owl Pro.
/// Miller Suite and Ultimate plans are checked by `SuiteAccess`.
struct PanoOwnEntitlement: SuiteAppEntitlement {
    var appID: String { PanoSuiteConfig.bundleID }
    var ownProductIDs: [String] { [PanoSuiteConfig.lifetimeID] + PanoSuiteConfig.subscriptionIDs }

    static func boughtEarlier() async -> SuiteGrandfather.Answer {
        await SuiteGrandfather.answer(cutoff: PanoSuiteConfig.earlierBuyers)
    }

    func hasOwnEntitlement() async -> Bool {
        if await Self.boughtEarlier() == .yes { return true }
        return await !Self.activeProducts().isEmpty
    }

    /// What was bought in this app and still counts: Pano Owl Pro, or a Suite or Ultimate plan. The
    /// plans are also here, so one bought in Pano Owl opens it whatever the shared record says.
    static func activeProducts() async -> Set<String> {
        var active: Set<String> = []
        for await result in StoreKit.Transaction.currentEntitlements {
            guard case .verified(let tx) = result, PanoSuiteConfig.productIDs.contains(tx.productID),
                  tx.revocationDate == nil else { continue }
            if let end = tx.expirationDate, end < .now { continue }
            active.insert(tx.productID)
        }
        return active
    }
}

/// Trusts nothing. Used if the bundled Apple root certificate is missing.
private struct NoTrust: SuiteTrust {
    func leafKey(chain: [Data], at date: Date) throws -> P256.Signing.PublicKey { throw SuiteError.untrustedChain }
}

@MainActor
@Observable
final class PanoSuite {
    static let shared = PanoSuite()

    /// False until the App Store has answered once (or didn't in time). Limits aren't shown before
    /// that, so someone who paid never sees them flash by after an update.
    private(set) var isSettled = false
    private(set) var owned = PanoOwned()

    @ObservationIgnored private let gate = PanoGate.shared
    @ObservationIgnored private var access: SuiteAccess?
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var updates: Task<Void, Never>?

    /// Test runs never ask the App Store: unit tests set the gate themselves, UI tests seed it.
    private static let isLive: Bool = {
        #if DEBUG
        if UITestMode.isActive { return UITestMode.has(.store) }
        #endif
        return ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    }()

    private init() {
        guard Self.isLive else { isSettled = true; return }

        let trust: SuiteTrust
        if let url = Bundle.main.url(forResource: "AppleRootCA-G3", withExtension: "cer"),
           let der = try? Data(contentsOf: url) {
            trust = AppleChainTrust(rootCertificateDER: der)
        } else {
            trust = NoTrust()
        }

        let catalog = PanoSuiteConfig.catalog(registryJSON: PanoSuiteConfig.registryJSON)
        #if DEBUG
        // UI tests never touch the shared keychain or iCloud.
        if UITestMode.isActive {
            access = SuiteAccess(verifier: .forThisBuild(trust: trust, allowedBundleIDs: catalog.sellingBundleIDs),
                                 stores: [], own: StoreKitSuiteSource(bundleID: PanoSuiteConfig.bundleID), catalog: catalog)
            return
        }
        for problem in SuiteSharing.configurationProblems() {
            Logger(subsystem: PanoSuiteConfig.bundleID, category: "suite").warning("\(problem, privacy: .public)")
        }
        #endif
        // MillerSuite picks the shared places and environments, the same ones in every app.
        access = .standard(bundleID: PanoSuiteConfig.bundleID, catalog: catalog, trust: trust)
    }

    /// Call once at launch: asks now, and again whenever a purchase changes anywhere.
    func start() {
        guard access != nil else { return }
        if updates == nil {
            updates = Task { [weak self] in
                for await update in StoreKit.Transaction.updates {
                    if case .verified(let tx) = update { await tx.finish() }
                    await self?.refresh()
                }
            }
        }
        Task { await settled() }
    }

    /// Ask every source again. Callers at the same time share one pass.
    func refresh() async {
        guard let access else { return }
        if let refreshing { await refreshing.value; return }
        let gate = gate
        let task = Task {
            let shared = await access.refresh()
            var pro = await access.isUnlocked(for: PanoOwnEntitlement())
            let earlier = await PanoOwnEntitlement.boughtEarlier()
            var owned = PanoOwned(boughtEarlier: earlier == .yes, products: await PanoOwnEntitlement.activeProducts())
            if let shared { owned.products.insert(shared.productID) }
            if !pro, earlier == .unknown {
                // The purchase record couldn't be read (offline, App Store down). That isn't a no.
                pro = gate.isPro || Self.installPredatesFreeTier
                owned.unconfirmed = pro
            }
            self.owned = owned
            gate.apply(isPro: pro)
            self.refreshing = nil
            self.isSettled = true
        }
        refreshing = task
        await task.value
    }

    /// After a purchase or a restore. A pass that was already under way may have looked before it.
    func refreshAfterPurchase() async {
        if let refreshing { await refreshing.value }
        await refresh()
    }

    /// Wait for the first answer, but not forever: a stitch shouldn't hang on a slow connection.
    func settled() async {
        guard !isSettled else { return }
        Task { await refresh() }
        for _ in 0..<40 where !isSettled { try? await Task.sleep(for: .milliseconds(200)) }
        guard !isSettled else { return }
        if Self.installPredatesFreeTier { gate.apply(isPro: true) }   // a later answer corrects it
        isSettled = true
    }

    /// Pano Owl was already on this device before it had a free tier, so it was paid for. Only used
    /// while the App Store can't say.
    private static let installPredatesFreeTier: Bool = {
        #if os(macOS)
        // Without a sandbox container the home folder's age says nothing about this app.
        guard ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil else { return false }
        #endif
        guard let since = PanoSuiteConfig.earlierBuyers.freeSince else { return false }
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let made = [home, home.appendingPathComponent("Library"), home.appendingPathComponent("Documents")]
            .compactMap { try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate }
            .min()
        return made.map { $0 < since } ?? false
    }()

    #if DEBUG
    /// UI tests only: stage what someone owns.
    func seedForUITest(_ value: PanoOwned) { owned = value }
    #endif
}

extension PanoGate {
    /// Before a Shortcuts stitch starts: identify its photos, wait for the App Store's first answer
    /// (a shortcut can be what launches the app), and refuse a second free panorama up front.
    func admitShortcut(_ files: [URL]) async throws -> String {
        let set = await Task.detached(priority: .userInitiated) { PanoSetID.make(for: files) }.value
            ?? "unreadable-\(UUID().uuidString)"
        await PanoSuite.shared.settled()
        guard canStitch(set) else { throw PanoIntentError.freePanoramaUsed }
        return set
    }
}
