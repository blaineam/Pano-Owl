import SwiftUI
import MillerKit
import PanoCore

/// About + diagnostics. Honestly reports whether the stitching engine is online
/// (real CV backend linked) so there's never a silent "nothing happens" state.
struct AboutView: View {
    @Environment(\.panoEngine) private var engine

    var body: some View {
        NavigationStack {
            ZStack {
                // Same treatment as LibraryView/CaptureView — About was the one
                // tab without it, so it read as a black slab next to the others.
                PanoTheme.backgroundGradient.opacity(0.18).ignoresSafeArea()

                List {
                    PlanSection()

                    Section {
                        LabeledContent("Version", value: appVersion)
                            .accessibilityIdentifier("about.version")
                        LabeledContent("Engine", value: engine.isEngineOnline ? "Online" : "Offline (foundation build)")
                            .accessibilityIdentifier("about.engine")
                        LabeledContent("Backend", value: engine.backendDescription)
                            .accessibilityIdentifier("about.backend")
                    } header: {
                        Text("Diagnostics")
                    } footer: {
                        Text(engine.isEngineOnline
                             ? "The hybrid stitching core is linked and ready."
                             : "The stitching core isn't linked in this build yet — coming in the next milestone.")
                    }

                    Section("Pano Owl") {
                        Text("The one-stop shop for panoramas: capture, stitch, correct, and view in 360 — built on a modern Metal pipeline.")
                            .font(.callout)
                    }

                    SupportSection(app: .panoOwl, extraContext: [
                        "Engine": engine.isEngineOnline ? "online" : "offline",
                        "Backend": engine.backendDescription,
                    ])
                    LoveThisAppSection(app: .panoOwl)
                    }
                    // A List paints its own opaque background over the ZStack, so
                    // the gradient only shows once that's cleared.
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("About")
        }
    }

    private var appVersion: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        return "\(v) (\(b))"
    }
}

#Preview {
    AboutView().preferredColorScheme(.dark)
}
