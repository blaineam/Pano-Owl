import Testing
import Foundation
import MillerSuite
@testable import Pano_Owl

/// The plans screen: every purchase is on it, nobody is sold what they have, earlier buyers keep
/// everything, and Suite plans are looked for where the other apps put them.
@Suite("Plans screen")
@MainActor
struct PlansScreenTests {

    private nonisolated static let own = ["com.blainemiller.OwlPano.pro.monthly", "com.blainemiller.OwlPano.pro.yearly",
                              "com.blainemiller.OwlPano.lifetime"]
    private nonisolated static let suite = ["com.blainemiller.OwlPano.suite.suite.monthly", "com.blainemiller.OwlPano.suite.suite.yearly"]
    private nonisolated static let ultimate = ["com.blainemiller.OwlPano.suite.ultimate.monthly", "com.blainemiller.OwlPano.suite.ultimate.yearly",
                                   "com.blainemiller.OwlPano.suite.ultimate.lifetime"]

    private func forSale(_ owned: PanoOwned) -> Set<String> {
        Set(PanoSuiteConfig.productIDs.filter { !owned.has($0, tier: SuiteProductID.parse($0)?.tier) })
    }

    // MARK: What is on it

    @Test("All eight purchases have a place on the screen")
    func everyPurchaseIsShown() {
        #expect(Set(PanoSuiteConfig.productIDs) == Set(Self.own + Self.suite + Self.ultimate))
        #expect(PanoSuiteConfig.productIDs.count == 8)
        let content = PanoPlans.content(for: PanoOwned())
        #expect(content.featured == Self.own)
        #expect(content.preselected == PanoSuiteConfig.yearlyID)
        #expect(content.bundles.map(\.tier) == [.suite, .ultimate])
        #expect(content.appName == "Pano Owl")
    }

    @Test("The screen says what the free tier really gives, with the approved support note")
    func words() {
        #expect(PanoPlan.freePanoramasPerMonth == 1)
        #expect(PanoPlan.freeMaxPixels == 100_000_000)
        let content = PanoPlans.content(for: PanoOwned())
        #expect(content.freeNote?.isEmpty == false)
        #expect(content.supportNote == PanoPlans.supportNote)
        #expect(!content.supportNote.contains("stays free"))
        #expect(SuiteShowcaseStyle.panoOwl.dark.forbiddenColors.isEmpty)
        #expect(SuiteShowcaseStyle.panoOwl.light == SuiteShowcaseStyle.panoOwl.dark)
    }

    @Test("Only an earlier buyer is thanked for buying the app")
    func thanks() {
        let plain = PanoPlans.content(for: PanoOwned(products: [PanoSuiteConfig.lifetimeID])).freeNote
        let thanked = PanoPlans.content(for: PanoOwned(boughtEarlier: true)).freeNote
        #expect(plain == PanoPlans.content(for: PanoOwned()).freeNote)
        #expect(thanked != plain && thanked?.isEmpty == false)
    }

    #if DEBUG
    @Test("The App Review pictures cover the same purchases")
    func captureStore() {
        let offers = CapturePlansStore().offers
        #expect(offers.map(\.id) == PanoSuiteConfig.productIDs)
        #expect(offers.allSatisfy { $0.price > 0 })
        #expect(offers.filter { $0.bundle == nil }.map(\.id) == Self.own)
    }
    #endif

    // MARK: What is for sale

    @Test("Someone new can buy everything")
    func nothingOwned() { #expect(forSale(PanoOwned()) == Set(PanoSuiteConfig.productIDs)) }

    @Test("Earlier buyers have Pano Owl for good; only the bundles are left")
    func earlierBuyer() {
        #expect(forSale(PanoOwned(boughtEarlier: true)) == Set(Self.suite + Self.ultimate))
        #expect(forSale(PanoOwned(unconfirmed: true)) == Set(Self.suite + Self.ultimate),
                "not sold again while the App Store can't be asked")
    }

    private struct Case: Sendable {
        var owns: String
        var left: [String]
        init(_ owns: String, left: [String]) { self.owns = owns; self.left = left }
    }
    private nonisolated static let cases: [Case] = [
        Case("com.blainemiller.OwlPano.pro.monthly", left: [own[1], own[2]] + suite + ultimate),
        Case("com.blainemiller.OwlPano.pro.yearly", left: [own[2]] + suite + ultimate),
        Case("com.blainemiller.OwlPano.lifetime", left: suite + ultimate),
        Case("com.blainemiller.OwlPano.suite.suite.yearly", left: ultimate),
        // Bought in other apps.
        Case("com.blaineam.Ari.suite.suite.monthly", left: ultimate),
        Case("com.blaineam.Ari.suite.ultimate.yearly", left: []),
        Case("com.cenode.Tri_Add.suite.ultimate.lifetime", left: []),
        // Player Won covers games, not Pano Owl.
        Case("com.cenode.Tri_Add.suite.playerwon.yearly", left: own + suite + ultimate),
    ]

    @Test("A plan leaves only what adds something", arguments: cases)
    private func owned(_ example: Case) {
        #expect(forSale(PanoOwned(products: [example.owns])) == Set(example.left), "\(example.owns)")
    }

    @Test("Only Ultimate leaves nothing to sell")
    func ownsEverything() {
        #expect(PanoOwned(products: [Self.ultimate[2]]).ownsEverything)
        #expect(PanoOwned(products: [Self.ultimate[1]]).ownsEverything)
        #expect(!PanoOwned(products: [Self.suite[1]]).ownsEverything)
        #expect(!PanoOwned(boughtEarlier: true, products: [Self.own[2]]).ownsEverything)
    }

    // MARK: Sharing with the other apps

    @Test("Pano Owl counts as a utility with or without the private list")
    func catalog() throws {
        let bare = PanoSuiteConfig.catalog(registryJSON: nil)
        #expect(bare.family(of: PanoSuiteConfig.bundleID) == .utility)
        #expect(bare.sellingBundleIDs == [PanoSuiteConfig.bundleID])
        let json = Data(#"{"games": ["com.example.game"], "utilities": ["com.example.tool"]}"#.utf8)
        let full = PanoSuiteConfig.catalog(registryJSON: json)
        #expect(full.sellingBundleIDs == [PanoSuiteConfig.bundleID, "com.example.game", "com.example.tool"])
        #expect(full.family(of: "com.example.game") == .game)
    }

    @Test("The shared places are the same ones the other apps use")
    func sharing() {
        #expect(SuiteSharing.keychainGroup == "com.blainemiller.suite")
        #expect(SuiteSharing.keychainService == "com.blainemiller.suite.entitlement")
        #expect(SuiteSharing.legacyKeychainGroup == "com.blainemiller.suite.entitlement")
        #expect(SuiteSharing.cloudContainer == "iCloud.com.blainemiller.suite")
        #if os(iOS)
        #expect(Bundle.main.object(forInfoDictionaryKey: SuiteSharing.cloudInfoKey) as? Bool == true)
        #endif
        #expect(Bundle.main.url(forResource: "AppleRootCA-G3", withExtension: "cer") != nil,
                "without Apple's root certificate no shared Suite plan is ever recognised")
    }

    @Test("TestFlight and App Review purchases count; an App Store install takes real ones only")
    func environments() {
        #expect(SuiteEnvironment.accepted(isDebug: false, receiptFileName: "sandboxReceipt") == [.production, .sandbox])
        #expect(SuiteEnvironment.accepted(isDebug: false, receiptFileName: "receipt") == [.production])
        #expect(SuiteEnvironment.accepted(isDebug: false, receiptFileName: "receipt", install: .sandbox) == [.production, .sandbox])
    }
}
