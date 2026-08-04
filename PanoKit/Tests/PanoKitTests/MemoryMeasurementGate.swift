import Foundation

/// Serialises every test that measures `phys_footprint`.
///
/// Swift Testing runs suites CONCURRENTLY in one process, and `phys_footprint`
/// is a property of the process — so two memory-measuring suites running at once
/// each see the other's allocations. That is not hypothetical: `TileResidencyTests`
/// and `StreamingFuseMemoryTests` both pass in isolation and both failed in the
/// full run, with symptoms that read like real regressions —
///
///   • "unbounded.transient (339 MB) > many.transient + 4·srcBytes (450 MB)" —
///     the *control* under-allocated, because the neighbouring suite had already
///     driven the allocator's high-water mark up.
///   • "(few.maxHits → 3) == 2" — tile geometry read differently under pressure.
///
/// The app target hit the identical problem and solved it with a process-wide
/// `StitchGate` (see `PanoOwlTests/MemoryBudgetTests.swift`); this is the PanoKit
/// twin, deliberately the same shape so the two behave alike.
///
/// `.serialized` on a suite is NOT sufficient — it orders tests *within* a suite,
/// not across suites. Every memory-measuring test in this package must funnel
/// through here, or it will be flaky in exactly the way that wastes an afternoon
/// chasing a regression that was never there.
actor MemoryMeasurementGate {
    static let shared = MemoryMeasurementGate()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }   // resumed still-busy by release()
    }
    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

/// Run `body` with exclusive access to the process's memory counters, and give
/// the previous holder's frees a moment to land before the caller takes its
/// baseline — a deallocation is not necessarily reflected in `phys_footprint`
/// the instant the last reference drops.
func withMemoryGate<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
    await MemoryMeasurementGate.shared.acquire()
    try? await Task.sleep(nanoseconds: 300_000_000)
    do {
        let value = try await body()
        await MemoryMeasurementGate.shared.release()
        return value
    } catch {
        await MemoryMeasurementGate.shared.release()
        throw error
    }
}
