import SwiftUI
import PanoCore

/// The panorama library — finished and in-progress projects. Step 1 shows the
/// empty state and brand header; Step 5 wires Photos import and the 360 viewer.
struct LibraryView: View {
    @State private var projects: [PanoProject] = []

    var body: some View {
        NavigationStack {
            ZStack {
                PanoTheme.backgroundGradient.opacity(0.18).ignoresSafeArea()
                if projects.isEmpty {
                    ContentUnavailableView {
                        Label("No Panoramas Yet", systemImage: "photo.on.rectangle.angled")
                    } description: {
                        Text("Capture a new sweep or import frames to stitch your first panorama.")
                    } actions: {
                        Button("Import Frames") {}
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    List(projects) { project in
                        Text(project.name)
                    }
                }
            }
            .navigationTitle("Pano Owl")
        }
    }
}

#Preview {
    LibraryView().preferredColorScheme(.dark)
}
