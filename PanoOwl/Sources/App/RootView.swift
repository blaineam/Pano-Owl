import SwiftUI
import PanoCore

/// Hands captured frames from the Capture tab to the Stitch tab. Setting `pendingURLs`
/// switches to Stitch and kicks off the stitch there (the full editor/save flow).
@MainActor @Observable final class CaptureHandoff {
    var pendingURLs: [URL]?
    var pendingDirections: [SIMD3<Float>]?   // parallel to pendingURLs — speeds registration
    var pendingPlanar = false                // a planar (surface) capture → flat mosaic
    /// HDR: raw exposure layers (each parallel to pendingURLs) for layer stitching.
    var pendingLayers: [[URL]]?
}

/// Top-level navigation. The four v1 clusters map to tabs; Step 1 ships the shell
/// with a Library home and an About/diagnostics screen, and the Capture / Stitch /
/// Viewer tabs are filled in by later steps.
struct RootView: View {
    @State private var handoff = CaptureHandoff()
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

            #if os(iOS)
            ARCaptureView(isActive: selection == .capture)
                .tabItem { Label("Capture", systemImage: "camera.viewfinder") }
                .tag(Tab.capture)
            #endif

            StitchView()
                .tabItem { Label("Stitch", systemImage: "square.grid.3x3.square") }
                .tag(Tab.stitch)
        }
        .environment(handoff)
        .onChange(of: handoff.pendingURLs) { _, urls in
            if urls != nil { selection = .stitch }   // jump to Stitch when capture hands off
        }
        .panoCover(isPresented: $showDemo) {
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
