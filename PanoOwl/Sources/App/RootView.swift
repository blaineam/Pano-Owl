import SwiftUI
import MillerSuite
import PanoCore

/// Hands captured frames from the Capture tab to the Stitch tab. Setting `pendingURLs`
/// switches to Stitch and kicks off the stitch there (the full editor/save flow).
@MainActor @Observable final class CaptureHandoff {
    var pendingURLs: [URL]?
    var pendingDirections: [SIMD3<Float>]?   // parallel to pendingURLs — speeds registration
    /// Measured per-frame camera state (rotation/intrinsics/gravity), parallel to
    /// pendingURLs. Strictly richer than `pendingDirections`; nil for older captures.
    var pendingCameras: [SourceCamera?]?
    var pendingPlanar = false                // a planar (surface) capture → flat mosaic
    /// HDR: raw exposure layers (each parallel to pendingURLs) for layer stitching.
    var pendingLayers: [[URL]]?
    /// Set by the Stitch tab when the user answers a quality warning with "Retake" —
    /// RootView swings the app back to the Capture tab.
    var requestRetake = false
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
    #if DEBUG
    /// `-PanoOwlPlans <product id>`: the App Review picture of one purchase.
    @State private var showCapturePlans = PlansCapture.focus != nil
    #endif
    /// Shortcuts-initiated stitch running in this process (continued task or
    /// inline) — the owl progress screen overlays the tabs while it works.
    @State private var intentActivity = IntentStitchActivity.shared
    @Environment(\.scenePhase) private var scenePhase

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

            // About carries the only contact/rating surface in the app. It had
            // a `Tab` case and a fully built screen but no tab, so the whole
            // support path — and the `-PanoOwlTab about` launch arg — was dead.
            AboutView()
                .tabItem { Label("About", systemImage: "info.circle") }
                .tag(Tab.about)
        }
        .environment(handoff)
        .suiteOffer(PlansOffer.center) { PanoPlansSheet() }
        #if DEBUG
        .sheet(isPresented: $showCapturePlans) { PanoPlansSheet() }
        #endif
        // Back in the library after a stitch. The capture tab is never a calm moment.
        .onChange(of: selection) { _, tab in
            if tab == .library { PlansOffer.center.calmMoment() } else { PlansOffer.center.startedSomething() }
        }
        .onChange(of: handoff.pendingURLs) { _, urls in
            if urls != nil { selection = .stitch }   // jump to Stitch when capture hands off
        }
        #if os(iOS)
        .onChange(of: handoff.requestRetake) { _, retake in
            // "Retake" from the quality report — go back to the camera (iOS only; the Mac
            // build has no Capture tab).
            if retake { selection = .capture; handoff.requestRetake = false }
        }
        #endif
        .panoCover(isPresented: $showDemo) {
            NavigationStack {
                Pano360View(image: DemoPanorama.equirect(), title: String(localized: "Demo Panorama"))
            }
        }
        .overlay {
            if !intentActivity.hidden,
               case .stitching(let stage, let fraction, let count) = intentActivity.phase {
                IntentStitchOverlay(stage: stage, fraction: fraction, photoCount: count) {
                    intentActivity.hidden = true
                }
                .transition(.opacity)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            // Hidden but still stitching → a floating chip brings the owl
            // screen back any time (live percentage keeps it honest).
            if intentActivity.hidden,
               case .stitching(_, let fraction, _) = intentActivity.phase {
                Button {
                    intentActivity.hidden = false
                } label: {
                    Label("Stitching \(Int(fraction * 100))%", systemImage: "square.grid.3x3.square")
                        .font(.footnote.weight(.semibold))
                        .padding(.vertical, 8).padding(.horizontal, 12)
                        .background(.regularMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("intent.chip")
                .padding(.trailing, 16)
                .padding(.bottom, 64)   // clear of the tab bar
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: intentActivity.phase)
        .animation(.easeInOut(duration: 0.25), value: intentActivity.hidden)
        #if os(iOS)
        // iOS expires a continued-processing stitch when the device locks —
        // the job survives on disk; offer to finish it whenever the app
        // comes (back) to the foreground.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { ContinuedStitchRunner.checkForPausedJob() }
        }
        .task { ContinuedStitchRunner.checkForPausedJob() }
        .alert("Finish your panorama?",
               isPresented: Binding(get: { intentActivity.pausedJob != nil },
                                    set: { if !$0 { intentActivity.pausedJob = nil } }),
               presenting: intentActivity.pausedJob) { paused in
            Button("Resume") {
                ContinuedStitchRunner.resume(id: paused.id)
                intentActivity.pausedJob = nil
            }
            Button("Discard", role: .destructive) {
                ContinuedStitchRunner.discard(id: paused.id)
                intentActivity.pausedJob = nil
            }
        } message: { paused in
            Text("A Shortcuts stitch of \(paused.photoCount) photos was interrupted — iOS pauses background stitches when the phone locks. Resume it now?")
        }
        #endif
    }
}

/// The owl progress screen for a Shortcuts-initiated stitch — same
/// `OwlProgressView` the Stitch tab shows, overlaid over the whole app while
/// the intent's engine run is live in this process. Hide tucks it away (a
/// continued task still shows the system pill); the stitch itself is not
/// interrupted.
struct IntentStitchOverlay: View {
    var stage: String
    var fraction: Double
    var photoCount: Int
    var onHide: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Rectangle().fill(.regularMaterial).ignoresSafeArea()
            PanoTheme.backgroundGradient.opacity(0.18).ignoresSafeArea()
            VStack(spacing: 12) {
                OwlProgressView(fraction: fraction, stage: stage)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Text("Stitching \(photoCount) photos from Shortcuts — the finished panorama lands in your Photos library and Files.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("intent.message")
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
            }
            Button {
                onHide()
            } label: {
                Label("Hide", systemImage: "chevron.down.circle.fill")
                    .padding(.vertical, 8).padding(.horizontal, 14)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("intent.hide")
            .padding(.top, 8).padding(.trailing, 16)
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
