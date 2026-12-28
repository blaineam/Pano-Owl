import Testing
import Foundation
import MillerSuite
@testable import Pano_Owl

/// The free tier's rules: one kept panorama a calendar month, tries never count, and the kept one
/// can be redone freely.
@Suite("Free tier")
@MainActor
struct PanoPlanTests {

    /// A clock the test moves, and preferences nobody else sees.
    private final class World: @unchecked Sendable {
        var date: Date
        let name = "PanoPlanTests-\(UUID().uuidString)"
        let defaults: UserDefaults
        var calendar = Calendar(identifier: .gregorian)
        init(_ iso: String) {
            date = ISO8601DateFormatter().date(from: iso)!
            defaults = UserDefaults(suiteName: name)!
            calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        }
        deinit { defaults.removePersistentDomain(forName: name) }
        @MainActor func gate() -> PanoGate { PanoGate(defaults: defaults, calendar: calendar, now: { self.date }) }
    }

    @Test("Stitching and looking never uses the free panorama; keeping does")
    func onlyKeepingCounts() {
        let w = World("2026-12-10T12:00:00-08:00"), gate = w.gate()
        #expect(!gate.isPro)
        for i in 0..<20 { #expect(gate.canStitch("try-\(i)")) }
        #expect(gate.freeLeft == 1)
        #expect(gate.keepingUsesFree("a"))
        #expect(gate.keep("a"))
        #expect(gate.freeLeft == 0)
    }

    @Test("After it's used, other sets wait but the kept one can be redone")
    func keptSetStaysOpen() {
        let w = World("2026-12-10T12:00:00-08:00"), gate = w.gate()
        gate.keep("a")
        #expect(gate.canStitch("a"))
        #expect(!gate.keepingUsesFree("a"), "saving it again must not ask again")
        #expect(gate.keep("a"))
        #expect(!gate.canStitch("b"))
        #expect(!gate.canStitch(nil))
        #expect(!gate.keep("b"), "a second set can't be kept")
        #expect(gate.canStitch("a"), "and trying didn't displace the first")
    }

    @Test("It comes back at midnight on the 1st, local time")
    func resets() {
        let w = World("2026-12-31T23:59:30-08:00"), gate = w.gate()
        gate.keep("a")
        #expect(!gate.canStitch("b"))
        w.date += 60
        #expect(gate.canStitch("b"))
        #expect(gate.freeLeft == 1)
        #expect(gate.keepingUsesFree("a"), "last month's panorama is new again")
    }

    @Test("It survives a relaunch")
    func persists() {
        let w = World("2026-12-10T12:00:00-08:00")
        w.gate().keep("a")
        let next = w.gate()
        #expect(next.freeLeft == 0)
        #expect(next.canStitch("a") && !next.canStitch("b"))
    }

    @Test("Pro has no limits, uses nothing up, and is remembered offline")
    func pro() {
        let w = World("2026-12-10T12:00:00-08:00"), gate = w.gate()
        #expect(gate.maxOutputPixels == 100_000_000)
        gate.keep("a")
        gate.apply(isPro: true)
        #expect(gate.maxOutputPixels == nil)
        #expect(gate.canStitch("b") && gate.canStitch(nil) && !gate.keepingUsesFree("b") && gate.keep("b"))
        #expect(w.gate().isPro)
        gate.apply(isPro: false)
        #expect(!gate.canStitch("b"), "what Pro kept isn't counted, and the earlier free one still is")
        #expect(gate.canStitch("a"))
    }

    @Test("A set whose files can't be read still counts once")
    func unreadable() {
        let w = World("2026-12-10T12:00:00-08:00"), gate = w.gate()
        #expect(gate.canStitch(nil) && gate.keepingUsesFree(nil) && gate.keep(nil))
        #expect(gate.freeLeft == 0 && !gate.canStitch(nil))
    }

    @Test("The next free date is the 1st of the following month, across a year end")
    func nextReset() {
        let w = World("2026-12-28T09:00:00-08:00")
        let next = PanoPlan.nextReset(after: w.date, calendar: w.calendar)
        #expect(w.calendar.dateComponents([.year, .month, .day, .hour], from: next)
                == DateComponents(year: 2027, month: 1, day: 1, hour: 0))
    }

    // MARK: Recognising a set

    private func file(_ dir: URL, _ name: String, _ bytes: Data) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try bytes.write(to: url)
        return url
    }

    @Test("The same photos are the same set in any order and under any name")
    func setIdentity() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("setid-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let big = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        var tailChanged = big; tailChanged[tailChanged.count - 5] ^= 1
        var headChanged = big; headChanged[40] ^= 1
        let a = try file(dir, "a", big), b = try file(dir, "b", headChanged), c = try file(dir, "c", tailChanged)
        let a2 = try file(dir, "renamed", big), tiny = try file(dir, "tiny", Data([1, 2, 3]))

        let ab = try #require(PanoSetID.make(for: [a, b]))
        #expect(PanoSetID.make(for: [b, a2]) == ab)
        #expect(PanoSetID.make(for: [a, c]) != ab)
        #expect(PanoSetID.make(for: [a, b, c]) != ab)
        #expect(PanoSetID.make(for: [a]) != PanoSetID.make(for: [a, a2]))
        #expect(PanoSetID.make(for: [tiny]) != nil)
        #expect(PanoSetID.make(for: []) == nil)
        #expect(PanoSetID.make(for: [dir.appendingPathComponent("missing")]) == nil)
    }

    @Test("A purchase is remembered and lifts both limits")
    func paidStaysPaid() {
        let w = World("2026-12-10T12:00:00-08:00"), gate = w.gate()
        #expect(gate.maxOutputPixels == PanoPlan.freeMaxPixels)
        gate.apply(isPro: true)
        #expect(gate.maxOutputPixels == nil && gate.canStitch(nil) && gate.keep("a") && gate.freeLeft == 1)
        #expect(w.gate().isPro, "the next launch knows it before the App Store answers")
        gate.apply(isPro: false)
        #expect(!w.gate().isPro)
    }

    @Test("The plans screen names the app and its three reasons, and the wording names the month")
    func plansWording() {
        let content = PanoPlans.content
        #expect(content.appName == "Pano Owl")
        #expect(content.features.count == 3)
        #expect(!PanoPlans.theme.accent.isEmpty)
        #expect(!PanoPlan.monthText().isEmpty && !PanoPlan.resetText().isEmpty)
        #expect(PanoGate.usedText().contains(PanoPlan.resetText()))
    }
}
