import SwiftUI
import PanoCore
import MillerKit

@main
struct PanoOwlApp: App {
    /// One engine for the app lifetime. Stitch jobs serialize through its actor.
    @State private var engine = PanoEngine()
    // .utility gates: 10 launches / 7 days / 3 completed stitches.
    @StateObject private var rating = RatingManager(gates: .utility)

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(\.panoEngine, engine)
                .environmentObject(rating)
                .task { rating.recordLaunch() }
                .tint(PanoTheme.accent)
                .preferredColorScheme(.dark)
        }
    }
}
