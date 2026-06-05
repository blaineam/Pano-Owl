import SwiftUI
import PanoCore

@main
struct PanoOwlApp: App {
    /// One engine for the app lifetime. Stitch jobs serialize through its actor.
    @State private var engine = PanoEngine()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(\.panoEngine, engine)
                .tint(PanoTheme.accent)
                .preferredColorScheme(.dark)
        }
    }
}
