import SwiftUI
import PanoCore
import MillerKit

@main
struct PanoOwlApp: App {
    /// One engine for the app lifetime. Stitch jobs serialize through its actor.
    @State private var engine = PanoEngine()
    @Environment(\.scenePhase) private var scenePhase
    // .utility gates: 10 launches / 7 days / 3 completed stitches.
    #if DEBUG
    // UI-test launches count against a throwaway gate, so a test run never earns a review prompt.
    @StateObject private var rating = RatingManager(gates: .utility, defaults: UITestMode.defaults ?? .standard)

    init() { UITestMode.configure() }
    #else
    @StateObject private var rating = RatingManager(gates: .utility)
    #endif

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(\.panoEngine, engine)
                .environmentObject(rating)
                .task { rating.recordLaunch() }
                .task { PanoSuite.shared.start() }
                // A plan bought or ended elsewhere (another device, another Suite app) shows up here.
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { Task { await PanoSuite.shared.refresh() } }
                }
                .tint(PanoTheme.accent)
                .preferredColorScheme(.dark)
        }
    }
}
