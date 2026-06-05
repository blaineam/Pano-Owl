import SwiftUI
import PanoCore

/// Top-level navigation. The four v1 clusters map to tabs; Step 1 ships the shell
/// with a Library home and an About/diagnostics screen, and the Capture / Stitch /
/// Viewer tabs are filled in by later steps.
struct RootView: View {
    /// Tab identifiers — also let `-PanoOwlTab <id>` launch arg deep-link a tab
    /// (used by screenshot automation and quick previews).
    enum Tab: String { case library, capture, stitch, about }

    @State private var selection: Tab = {
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-PanoOwlTab"), i + 1 < args.count,
           let tab = Tab(rawValue: args[i + 1]) { return tab }
        return .library
    }()

    /// `-PanoOwlDemo 360` opens the immersive viewer on a synthetic panorama —
    /// for previews, screenshots, and no-device verification.
    private static var demoViewer: Bool {
        let a = ProcessInfo.processInfo.arguments
        if let i = a.firstIndex(of: "-PanoOwlDemo"), i + 1 < a.count { return a[i + 1] == "360" }
        return false
    }
    @State private var showDemo = RootView.demoViewer

    var body: some View {
        TabView(selection: $selection) {
            LibraryView()
                .tabItem { Label("Library", systemImage: "photo.stack") }
                .tag(Tab.library)

            ComingSoonView(
                title: "Capture",
                systemImage: "camera.viewfinder",
                blurb: "Guided panorama capture with motion-tracked targets, blur detection, and lens selection.")
                .tabItem { Label("Capture", systemImage: "camera.viewfinder") }
                .tag(Tab.capture)

            StitchView()
                .tabItem { Label("Stitch", systemImage: "square.grid.3x3.square") }
                .tag(Tab.stitch)

            AboutView()
                .tabItem { Label("About", systemImage: "info.circle") }
                .tag(Tab.about)
        }
        .fullScreenCover(isPresented: $showDemo) {
            NavigationStack {
                Pano360View(image: DemoPanorama.equirect(), title: "Demo Panorama")
            }
        }
    }
}

/// Placeholder used by tabs whose features land in later steps.
struct ComingSoonView: View {
    let title: String
    let systemImage: String
    let blurb: String

    var body: some View {
        NavigationStack {
            ZStack {
                PanoTheme.backgroundGradient.opacity(0.18).ignoresSafeArea()
                ContentUnavailableView {
                    Label(title, systemImage: systemImage)
                } description: {
                    Text(blurb)
                }
            }
            .navigationTitle(title)
        }
    }
}

#Preview {
    RootView().preferredColorScheme(.dark)
}
