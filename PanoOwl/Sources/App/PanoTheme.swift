import SwiftUI
import PanoCore

/// Pano Owl brand theming — the refreshed violet→blue identity carried from the
/// app icon into the UI.
enum PanoTheme {
    static let violet = Color(red: 0.36, green: 0.16, blue: 0.74)
    static let royalBlue = Color(red: 0.16, green: 0.28, blue: 0.86)
    static let accent = Color(red: 0.42, green: 0.28, blue: 0.86)

    static var backgroundGradient: LinearGradient {
        LinearGradient(colors: [violet, royalBlue],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

// Make the shared engine reachable from any view.
private struct PanoEngineKey: EnvironmentKey {
    static let defaultValue = PanoEngine()
}

extension EnvironmentValues {
    var panoEngine: PanoEngine {
        get { self[PanoEngineKey.self] }
        set { self[PanoEngineKey.self] = newValue }
    }
}
