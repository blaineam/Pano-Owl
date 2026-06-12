import Foundation
#if canImport(CoreMotion) && !os(macOS)
import CoreMotion
#endif

/// The single decision point for whether this process may create a
/// `CMMotionManager` — and the only sanctioned way to get one in Pano Owl.
///
/// Why this exists — macOS QA crash, 2026-06-12 (two .ips, build 128):
/// on a Mac running the iOS app (Designed-for-iPad), merely *instantiating*
/// `CMMotionManager` spins up UIKit's `UINSVirtualMotionDevice` shim, which
/// owns libdispatch sources. SwiftUI evaluates `@State` default values on
/// every view init and discards them when state already exists, so rapid
/// Library↔Stitch tab switching created and released a motion manager per
/// switch. That churn races the shim's *asynchronous* dispatch-source
/// cancellation: `_dispatch_source_cancel_callout` disposes a handler block
/// whose captured state is already freed → SIGSEGV in `objc_release`, while
/// the main thread sits blocked in `CMMotionManager` dealloc
/// (`pthread_dependency_wait_np`) mid-body-update.
///
/// Build 128 only guarded *starting* updates; the crash is in *create/destroy*.
/// The only safe number of CMMotionManagers on a Mac is ZERO — there is no
/// real motion hardware there anyway. The platform flag is injectable so the
/// gate is hermetically testable on any host.
public enum MotionGate {
    /// True when this process may create a `CMMotionManager` at all.
    /// False on a Mac running the iOS app (Designed-for-iPad).
    public static func allowsMotion(
        isiOSAppOnMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac
    ) -> Bool {
        !isiOSAppOnMac
    }

    #if canImport(CoreMotion) && !os(macOS)
    /// Returns a fresh `CMMotionManager`, or nil on a Mac (Designed-for-iPad)
    /// so the crashy virtual-motion shim is never even instantiated.
    /// (`CMMotionManager` is API_UNAVAILABLE(macos), so the factory exists
    /// only where the type does; the *policy* above is testable everywhere.)
    public static func makeMotionManager(
        isiOSAppOnMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac
    ) -> CMMotionManager? {
        allowsMotion(isiOSAppOnMac: isiOSAppOnMac) ? CMMotionManager() : nil
    }
    #endif
}
