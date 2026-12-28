import Testing
import Foundation
import CoreGraphics
import MillerSuite
import PanoCore
@testable import Pano_Owl

/// The free tier through the Stitch tab's model and the real engine: what uses the month's
/// panorama, what doesn't, and what a plan changes.
@Suite("Free tier, stitching", .serialized)
@MainActor
struct FreeTierStitchTests {

    private let engine = PanoEngine()

    private func freeGate(maxPixels: Int = PanoPlan.freeMaxPixels) -> PanoGate {
        PanoGate(defaults: UserDefaults(suiteName: "FreeTierStitch-\(UUID().uuidString)")!, freeMaxPixels: maxPixels)
    }

    private func model(_ gate: PanoGate) -> StitchModel {
        let m = StitchModel(gate: gate)
        m.options = StitchOptions(projection: .planar, geometry: .planar, bitDepth: .eight)
        m.geometryChoice = .planar
        return m
    }

    /// Two overlapping halves of a scene; another `seed` is another set of photos.
    private func halves(_ dir: URL, seed: UInt64) throws -> [URL] {
        let full = AppTestFixtures.texturedImage(900, 400, seed: seed)
        let l = try #require(full.cropping(to: CGRect(x: 0, y: 0, width: 560, height: 400)))
        let r = try #require(full.cropping(to: CGRect(x: 340, y: 0, width: 560, height: 400)))
        let lu = dir.appendingPathComponent("l-\(seed).png"), ru = dir.appendingPathComponent("r-\(seed).png")
        try AppTestFixtures.writePNG(l, lu); try AppTestFixtures.writePNG(r, ru)
        return [lu, ru]
    }

    @Test("Keeping uses the month's panorama; that set stays open and other photos wait")
    func keepThenLock() async throws {
        guard engine.isEngineOnline else { return }
        let dir = try StitchModelTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = try halves(dir, seed: 11), b = try halves(dir, seed: 22)
        let gate = freeGate(), m = model(gate)

        await m.stitchFromFiles(a, using: engine)
        try #require(m.phase == .done, "fixture stitch failed: \(m.phase)")
        #expect(gate.freeLeft == 1, "looking at a result is free")
        #expect(m.needsKeep)
        await m.saveToPhotos()
        #expect(!m.didSave, "nothing is written before the panorama is kept")
        #expect(m.phase == .done)

        m.qualityAcknowledged = true
        #expect(m.keep())
        #expect(!m.needsKeep && gate.freeLeft == 0)

        // Re-rendering, and starting over with the same photos in another order.
        await m.reproject(to: .cylindrical, using: engine)
        #expect(!m.needsKeep)
        m.reset()
        await m.stitchFromFiles(a.reversed(), using: engine)
        #expect(m.phase == .done && !m.needsKeep)

        // Other photos stop before the engine runs.
        m.reset()
        await m.stitchFromFiles(b, using: engine)
        #expect(m.phase == .locked)
        #expect(m.resultImage == nil && m.sourceURLs.count == 2)

        // A plan picks up with those photos.
        gate.apply(isPro: true)
        m.stitchLocked(using: engine)
        await m.stitchTask?.value
        #expect(m.phase == .done && !m.needsKeep)
    }

    @Test("A stitch that fails or is thrown away doesn't use it")
    func failuresAreFree() async throws {
        guard engine.isEngineOnline else { return }
        let dir = try StitchModelTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let gate = freeGate(), m = model(gate)
        await m.stitchFromFiles([try halves(dir, seed: 11)[0], try halves(dir, seed: 22)[1]], using: engine)
        guard case .failed = m.phase else { Issue.record("unrelated photos should not stitch: \(m.phase)"); return }
        #expect(gate.freeLeft == 1)
        m.reset()
        await m.stitchFromFiles(try halves(dir, seed: 11), using: engine)
        #expect(m.phase == .done)
        m.reset()   // "New" without keeping
        #expect(gate.freeLeft == 1)
        await m.stitchFromFiles(try halves(dir, seed: 22), using: engine)
        #expect(m.phase == .done, "still free to try another set")
    }

    @Test("The free size limit reaches the engine, and a plan renders the rest")
    func sizeLimit() async throws {
        guard engine.isEngineOnline else { return }
        let dir = try StitchModelTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let gate = freeGate(maxPixels: 90_000), m = model(gate)
        await m.stitchFromFiles(try halves(dir, seed: 11), using: engine)
        try #require(m.phase == .done, "fixture stitch failed: \(m.phase)")
        #expect(m.resultSize.width * m.resultSize.height <= 90_000)
        let full = try #require(m.fullResultSize)
        #expect(full.width > 760)
        #expect(m.options.maxOutputPixels == nil, "the limit isn't one of the user's options")
        #expect(!m.canRenderFullSize)

        gate.apply(isPro: true)
        #expect(m.canRenderFullSize)
        await m.renderFullSize(using: engine)
        #expect(m.phase == .done && m.fullResultSize == nil)
        #expect(abs(m.resultSize.width - full.width) <= 4)
    }

    // MARK: Who already paid

    @Test("Everyone who paid for the app before it went free keeps everything", arguments: [
        ("148", nil, true), ("149", nil, true), ("2.6.3", nil, true), ("1.0", nil, true),
        ("150", nil, false), ("163", nil, false), ("2.7.0", nil, false), ("2.10", nil, false),
        ("150", "2026-12-27T00:00:00Z", true), ("150", "2027-01-05T00:00:00Z", false),
        ("149", "2027-01-05T00:00:00Z", true),
    ] as [(String, String?, Bool)])
    func earlierBuyers(version: String, bought: String?, keeps: Bool) {
        let date = bought.flatMap { ISO8601DateFormatter().date(from: $0) }
        #expect(SuiteGrandfather.isGrandfathered(originalAppVersion: version, originalPurchaseDate: date,
                                                 environment: .production, cutoff: PanoSuiteConfig.earlierBuyers) == keeps)
        #expect(!SuiteGrandfather.isGrandfathered(originalAppVersion: version, originalPurchaseDate: date,
                                                  environment: .sandbox, cutoff: PanoSuiteConfig.earlierBuyers))
    }

    /// If these drift apart, either new free users get everything or a paying buyer loses it.
    @Test("This build is the one the cutoff names")
    func cutoffMatchesThisBuild() throws {
        let info = try #require(Bundle.main.infoDictionary)
        let build = try #require(Int(info["CFBundleVersion"] as? String ?? ""))
        let first = try #require(PanoSuiteConfig.earlierBuyers.firstFreeBuild)
        #expect(build >= first, "build \(build) would count its own free users as buyers (cutoff \(first))")
        #expect(PanoSuiteConfig.earlierBuyers.stillPaid == false)
    }

    @Test("Plans use this app's product ids and keep to the brand colours")
    func plans() {
        for id in PanoSuiteConfig.subscriptionIDs + [PanoSuiteConfig.lifetimeID] {
            #expect(id.hasPrefix("com.blainemiller.OwlPano."))
        }
        #expect(PanoPlans.theme.forbiddenColors.isEmpty)
        #expect(PanoPlans.content.termsURL != nil && PanoPlans.content.privacyURL != nil)
        #expect(Bundle.main.url(forResource: "AppleRootCA-G3", withExtension: "cer") != nil,
                "without Apple's root certificate no Suite plan is ever recognised")
    }
}
