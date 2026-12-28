import Foundation
import Observation
import MillerSuite

/// What Pano Owl gives away, and the arithmetic around it. No StoreKit and no UI, so all of it can
/// be tested anywhere.
///
/// The free tier: capture, stitch, preview, adjust and view as much as you like. Each calendar
/// month you can KEEP one panorama, at up to 100 MP. Pro removes both limits.
enum PanoPlan {
    /// Panoramas a free user may keep in one calendar month.
    static let freePanoramasPerMonth = 1
    /// Largest free export. iPhone's own Panorama mode tops out at 63 MP, so a free panorama is
    /// still bigger than the one the Camera app makes.
    static let freeMaxPixels = 100_000_000

    /// Midnight on the 1st of the next month, when the free panorama comes back.
    static func nextReset(after date: Date, calendar: Calendar = .current) -> Date {
        calendar.dateInterval(of: .month, for: date)?.end ?? date.addingTimeInterval(31 * 86_400)
    }

    /// "January 1", in the reader's language.
    static func resetText(after date: Date = .now, calendar: Calendar = .current) -> String {
        nextReset(after: date, calendar: calendar).formatted(.dateTime.month(.wide).day())
    }

    /// "December", in the reader's language.
    static func monthText(_ date: Date = .now) -> String {
        date.formatted(.dateTime.month(.wide))
    }
}

/// Recognises a set of source photos (or one video), so the panorama someone kept this month can
/// be stitched, adjusted and saved again without being counted twice.
enum PanoSetID {
    /// Bytes read from each end of a file. Camera files differ within the first few hundred bytes
    /// (EXIF time, thumbnail), so there is no need to read 100 photos end to end.
    private static let sample = 64 * 1024

    /// Same files, in any order, under any name → same id. `nil` if a file can't be read.
    static func make(for urls: [URL]) -> String? {
        guard !urls.isEmpty else { return nil }
        var prints: [UInt64] = []
        for url in urls {
            guard let p = fingerprint(url) else { return nil }
            prints.append(p)
        }
        var h = Hash()
        for p in prints.sorted() { h.add(p) }
        return "set-\(urls.count)-" + String(h.value, radix: 16)
    }

    private static func fingerprint(_ url: URL) -> UInt64? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd(), size > 0 else { return nil }
        var h = Hash()
        h.add(size)
        guard (try? file.seek(toOffset: 0)) != nil, let head = try? file.read(upToCount: sample) else { return nil }
        h.add(head)
        if size > UInt64(sample) {
            guard (try? file.seek(toOffset: size - UInt64(sample))) != nil,
                  let tail = try? file.read(upToCount: sample) else { return nil }
            h.add(tail)
        }
        return h.value
    }

    /// FNV-1a, 64-bit: this tells one person's photo sets apart, it isn't a security check.
    private struct Hash {
        private(set) var value: UInt64 = 0xcbf2_9ce4_8422_2325
        mutating func add(_ byte: UInt8) { value = (value ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        mutating func add(_ data: Data) { for b in data { add(b) } }
        mutating func add(_ n: UInt64) { for shift in stride(from: 0, to: 64, by: 8) { add(UInt8(truncatingIfNeeded: n >> UInt64(shift))) } }
    }
}

/// The one place that answers "may this person do that?". The Stitch tab, the Shortcuts actions
/// and the plan notices all ask here; `PanoSuite` tells it who has paid.
@MainActor
@Observable
final class PanoGate {
    static let shared = PanoGate()

    /// Everything unlocked: a past buyer, Pano Owl Pro, or a Miller Suite plan.
    private(set) var isPro: Bool

    @ObservationIgnored private let quota: SuiteMonthlyQuota
    @ObservationIgnored private let defaults: UserDefaults
    /// The quota lives in UserDefaults, which SwiftUI can't observe; bumped whenever it changes.
    private var changes = 0

    private static let proKey = "pano.pro.lastKnown"

    @ObservationIgnored private let freeMaxPixels: Int

    init(defaults: UserDefaults? = nil, freeMaxPixels: Int = PanoPlan.freeMaxPixels, calendar: Calendar = .current,
         now: @escaping @Sendable () -> Date = { Date() }) {
        let store = defaults ?? Self.standardDefaults
        self.defaults = store
        self.freeMaxPixels = freeMaxPixels
        // The last answer, so someone who paid isn't shown limits while offline or for the
        // moment it takes the App Store to reply.
        isPro = store.bool(forKey: Self.proKey) || (defaults == nil && Self.isUnitTest)
        quota = SuiteMonthlyQuota(key: "panoowl.kept", limit: PanoPlan.freePanoramasPerMonth,
                                  defaults: store, calendar: calendar, now: now)
    }

    /// The unit tests' host app shares the App Store app's bundle id. There, `shared` is unlocked and
    /// keeps its state in a throwaway store; tests of the free tier make their own gate.
    private static let isUnitTest = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    private static var standardDefaults: UserDefaults {
        #if DEBUG && canImport(SwiftUI)
        if let d = UITestMode.defaults { return d }
        #endif
        if isUnitTest, let d = UserDefaults(suiteName: "PanoOwlUnitTests") {
            d.removePersistentDomain(forName: "PanoOwlUnitTests")
            return d
        }
        return .standard
    }

    func apply(isPro value: Bool) {
        defaults.set(value, forKey: Self.proKey)
        if isPro != value { isPro = value }
    }

    // MARK: Limits

    /// For `StitchOptions.maxOutputPixels`; `nil` means no limit.
    var maxOutputPixels: Int? { isPro ? nil : freeMaxPixels }

    /// Free panoramas still to keep this month.
    var freeLeft: Int { _ = changes; return quota.remaining }

    /// Whether to spend minutes stitching this set: Pro, a free panorama left, or the set already
    /// kept this month. Checked BEFORE the engine runs, so nobody waits for a result they can't keep.
    func canStitch(_ set: String?) -> Bool {
        _ = changes
        if isPro || quota.remaining > 0 { return true }
        return set.map(quota.allows) ?? false
    }

    /// True when keeping this set would use up the free panorama. False for Pro, and for a set that
    /// was already kept this month.
    func keepingUsesFree(_ set: String?) -> Bool {
        _ = changes
        guard !isPro else { return false }
        guard let set else { return true }
        // Out of allowance but still allowed → it is the one that was counted.
        return !(quota.remaining == 0 && quota.allows(set))
    }

    /// Count this set as kept. Returns false, counting nothing, if the month's panorama was already
    /// used on another set. Never counts for Pro.
    @discardableResult
    func keep(_ set: String?) -> Bool {
        if isPro { return true }
        // A set that couldn't be read back gets a one-off id: it counts once and can't be reused.
        let ok = quota.consume(set ?? "unreadable-\(UUID().uuidString)")
        changes += 1
        return ok
    }
}
