import Foundation
import Observation
import StoreKit
import Security
import CryptoKit
import MillerSuite

// Who has paid. `PanoGate` (PanoPlan.swift) holds the answer and the free tier's rules; this file
// asks the App Store and the Miller Suite and tells it.

/// Everything here has to agree with App Store Connect and with the release that goes free.
enum PanoSuiteConfig {
    static let bundleID = "com.blainemiller.OwlPano"

    static let monthlyID = "com.blainemiller.OwlPano.pro.monthly"
    static let yearlyID = "com.blainemiller.OwlPano.pro.yearly"
    static let lifetimeID = "com.blainemiller.OwlPano.lifetime"
    static let subscriptionIDs = [monthlyID, yearlyID]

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

    static let keychainGroup = "com.blainemiller.suite.entitlement"
    static let keychainService = "suite"
    static let cloudContainer = "iCloud.com.blainemiller.suite"

    static let termsURL = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")
    static let privacyURL = URL(string: "https://wemiller.com/privacy/")
    static let manageSubscriptionsURL = URL(string: "https://apps.apple.com/account/subscriptions")!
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
        for await result in StoreKit.Transaction.currentEntitlements {
            guard case .verified(let tx) = result, ownProductIDs.contains(tx.productID),
                  tx.revocationDate == nil else { continue }
            if let end = tx.expirationDate, end < .now { continue }
            return true
        }
        return false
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

        // The list of apps the Suite covers is private and added at build time. Without it the
        // Suite covers nothing here; Pano Owl's own plans still work.
        let catalog: SuiteCatalog
        if let url = Bundle.main.url(forResource: "MillerSuiteRegistry", withExtension: "json"),
           let data = try? Data(contentsOf: url), let loaded = try? SuiteCatalog(registryJSON: data) {
            catalog = loaded
        } else {
            catalog = SuiteCatalog()
        }

        let verifier = SuiteVerifier(trust: trust,
                                     allowedBundleIDs: catalog.sellingBundleIDs.union([PanoSuiteConfig.bundleID]),
                                     acceptedEnvironments: SuiteEnvironment.forThisBuild)
        var stores: [SuiteEntitlementStore] = [KeychainEntitlementStore(accessGroup: Self.keychainAccessGroup(),
                                                                        service: PanoSuiteConfig.keychainService)]
        // CloudKit stops the app outright when the build isn't signed for the container, which no
        // simulator build is.
        #if !targetEnvironment(simulator)
        stores.append(CloudKitEntitlementStore(containerID: PanoSuiteConfig.cloudContainer))
        #endif
        access = SuiteAccess(verifier: verifier, stores: stores,
                             own: StoreKitSuiteSource(bundleID: PanoSuiteConfig.bundleID), catalog: catalog)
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
            _ = await access.refresh()
            var pro = await access.isUnlocked(for: PanoOwnEntitlement())
            if !pro, await PanoOwnEntitlement.boughtEarlier() == .unknown {
                // The purchase record couldn't be read (offline, App Store down). That isn't a no.
                pro = gate.isPro || Self.installPredatesFreeTier
            }
            gate.apply(isPro: pro)
        }
        refreshing = task
        await task.value
        refreshing = nil
        isSettled = true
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

    /// The shared keychain group with its team prefix, read off an item in the app's own group so
    /// no build setting has to be threaded through. `nil` when the build has no keychain access.
    private static func keychainAccessGroup() -> String? {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: "PanoSuitePrefixProbe",
                                   kSecAttrAccount as String: "probe"]
        var query = base
        query[kSecReturnAttributes as String] = true
        var out: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound {
            var add = base
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            add[kSecReturnAttributes as String] = true
            status = SecItemAdd(add as CFDictionary, &out)
        }
        guard status == errSecSuccess, let attributes = out as? [String: Any],
              let group = attributes[kSecAttrAccessGroup as String] as? String,
              let team = group.split(separator: ".").first, !team.isEmpty else { return nil }
        return "\(team).\(PanoSuiteConfig.keychainGroup)"
    }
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
