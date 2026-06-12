import Testing
import Foundation
@testable import PanoCore

/// Regression pins for the 2026-06-12 macOS (Designed-for-iPad) tab-switch
/// crash (SIGSEGV in `objc_release` ← `_dispatch_source_cancel_callout`):
/// rapid Library↔Stitch switching created and released a `CMMotionManager`
/// per SwiftUI body evaluation, churning UIKit's `UINSVirtualMotionDevice`
/// shim whose async dispatch-source teardown races itself. The fix is a
/// single creation gate: on a Mac the manager must never exist at all.
struct MotionGateTests {

    @Test func motionDeniedOnMacDesignedForIPad() {
        #expect(!MotionGate.allowsMotion(isiOSAppOnMac: true))
    }

    @Test func motionAllowedOnRealIOSHardware() {
        #expect(MotionGate.allowsMotion(isiOSAppOnMac: false))
    }

    /// Churn-shaped pin: every evaluation under the Mac flag must deny —
    /// rapid tab switching evaluates @State defaults over and over, and a
    /// single allowed creation re-arms the dispatch-source teardown race.
    @Test func motionDeniedOnEveryChurnedEvaluation() {
        for _ in 0..<100 {
            #expect(!MotionGate.allowsMotion(isiOSAppOnMac: true))
        }
    }

    #if canImport(CoreMotion) && !os(macOS)
    /// THE crash pin (device/D4iPad suites — CMMotionManager is unavailable on
    /// native macOS): on a Mac (D4iPad) the factory never instantiates the
    /// manager, so the UINSVirtualMotionDevice shim never exists to race.
    @Test func managerNeverCreatedOnMacDesignedForIPad() {
        #expect(MotionGate.makeMotionManager(isiOSAppOnMac: true) == nil)
    }

    @Test func managerCreatedOnDevice() {
        #expect(MotionGate.makeMotionManager(isiOSAppOnMac: false) != nil)
    }
    #endif
}
