import Foundation

/// The single decision point for whether a Shortcuts-invoked stitch may touch
/// the Metal engine — and the only sanctioned path from an App Intent into
/// `PanoEngine`.
///
/// Why this exists — Shortcuts QA failure, 2026-06-12 (build 129): running
/// `Stitch Panorama` from the Shortcuts app "dies after a short while with an
/// unknown error". App Intents declared in the app target run inside the app
/// process, which the system launches IN THE BACKGROUND for a Shortcuts
/// invocation — and iOS throttles/kills GPU work in background processes, so
/// the Metal warp/blend pipeline never survives a real panorama. Stitching can
/// therefore only ever start once the app is in the foreground.
///
/// This type mirrors the AppIntents execution-mode semantics (`IntentModes.
/// Current`) without importing AppIntents, so the policy is hermetically
/// testable on any host:
///   - foreground            → proceed (Metal is safe)
///   - background, can hop   → request the foreground continuation FIRST
///   - background, can't hop → refuse — never attempt Metal work
public enum IntentForegroundGate {

    /// What a stitch intent run must do before any engine (Metal) work.
    public enum Decision: Equatable, Sendable {
        /// Already foreground — stitch now.
        case proceed
        /// Background, but the system can bring the app forward — request the
        /// continuation (and only stitch after it succeeds).
        case continueInForeground
        /// Background with no foreground capability — refuse outright.
        case refuse
    }

    public static func decision(isForeground: Bool, canContinueInForeground: Bool) -> Decision {
        if isForeground { return .proceed }
        return canContinueInForeground ? .continueInForeground : .refuse
    }

    /// Runs Metal-backed `work` only once the process is — or has been
    /// brought — to the foreground. `requestForeground` performs the system
    /// hop (it throws if the user declines, which aborts before any engine
    /// work); `refusalError` is thrown when no hop is even possible.
    public static func run<Value: Sendable>(
        isForeground: Bool,
        canContinueInForeground: Bool,
        requestForeground: () async throws -> Void,
        refusalError: () -> any Error,
        work: () async throws -> Value
    ) async throws -> Value {
        switch decision(isForeground: isForeground,
                        canContinueInForeground: canContinueInForeground) {
        case .proceed:
            break
        case .continueInForeground:
            try await requestForeground()
        case .refuse:
            throw refusalError()
        }
        return try await work()
    }
}
