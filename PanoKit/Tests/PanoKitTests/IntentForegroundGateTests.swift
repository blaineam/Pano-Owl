import Testing
import Foundation
@testable import PanoCore

/// Regression pins for the 2026-06-12 Shortcuts QA failure (build 129):
/// `Stitch Panorama` invoked from Shortcuts launched the app process in the
/// BACKGROUND and ran the Metal pipeline there — iOS kills background GPU
/// work, so the shortcut "died after a short while with an unknown error".
/// The fix routes every intent stitch through `IntentForegroundGate`: Metal
/// work may only begin in the foreground, a background invocation must
/// request the foreground continuation FIRST, and a background invocation
/// with no foreground capability must refuse without touching the engine.
struct IntentForegroundGateTests {

    private enum Marker: Error { case refused, declined }

    /// THE regression: a background invocation that cannot hop to the
    /// foreground (no foreground capability) requests/raises the
    /// continuation error and never attempts the Metal work.
    @Test func backgroundWithoutForegroundCapabilityRefusesBeforeMetal() async {
        var requestedForeground = false
        var touchedMetal = false
        await #expect(throws: Marker.refused) {
            try await IntentForegroundGate.run(
                isForeground: false,
                canContinueInForeground: false,
                requestForeground: { requestedForeground = true },
                refusalError: { Marker.refused }
            ) {
                touchedMetal = true
            }
        }
        #expect(!touchedMetal, "background run without foreground capability must never reach the engine")
        #expect(!requestedForeground, "no hop exists to request — the gate must refuse outright")
    }

    /// A background invocation that CAN hop must request the continuation
    /// before any engine work — and in that order.
    @Test func backgroundRequestsContinuationBeforeMetalWork() async throws {
        var order: [String] = []
        try await IntentForegroundGate.run(
            isForeground: false,
            canContinueInForeground: true,
            requestForeground: { order.append("foreground") },
            refusalError: { Marker.refused }
        ) {
            order.append("metal")
        }
        #expect(order == ["foreground", "metal"])
    }

    /// If the user declines the foreground hop, the engine is never touched.
    @Test func declinedContinuationNeverTouchesMetal() async {
        var touchedMetal = false
        await #expect(throws: Marker.declined) {
            try await IntentForegroundGate.run(
                isForeground: false,
                canContinueInForeground: true,
                requestForeground: { throw Marker.declined },
                refusalError: { Marker.refused }
            ) {
                touchedMetal = true
            }
        }
        #expect(!touchedMetal)
    }

    /// Already foreground: no hop is requested, the stitch runs immediately,
    /// and the work's value comes back (the intent returns the file).
    @Test func foregroundProceedsStraightToMetalAndReturnsValue() async throws {
        var requestedForeground = false
        let value = try await IntentForegroundGate.run(
            isForeground: true,
            canContinueInForeground: false,
            requestForeground: { requestedForeground = true },
            refusalError: { Marker.refused }
        ) {
            "panorama"
        }
        #expect(value == "panorama")
        #expect(!requestedForeground)
    }

    /// The full decision table, pinned.
    @Test func decisionTable() {
        #expect(IntentForegroundGate.decision(isForeground: true, canContinueInForeground: true) == .proceed)
        #expect(IntentForegroundGate.decision(isForeground: true, canContinueInForeground: false) == .proceed)
        #expect(IntentForegroundGate.decision(isForeground: false, canContinueInForeground: true) == .continueInForeground)
        #expect(IntentForegroundGate.decision(isForeground: false, canContinueInForeground: false) == .refuse)
    }
}
