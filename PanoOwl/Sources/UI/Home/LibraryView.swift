import SwiftUI
import PhotosUI
import PanoCore

/// The panorama library. Step 5 wires Photos import → open any panorama in the
/// in-app 360 viewer. (Persisted project history lands with the capture step.)
struct LibraryView: View {
    @State private var pickerItem: PhotosPickerItem?
    @State private var viewerImage: PlatformImage?
    @State private var loading = false

    var body: some View {
        NavigationStack {
            ZStack {
                PanoTheme.backgroundGradient.opacity(0.18).ignoresSafeArea()
                ContentUnavailableView {
                    Label("View a Panorama", systemImage: "rotate.3d")
                } description: {
                    Text("Open a panorama from your photos and look around it in immersive 360.")
                } actions: {
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        Label(loading ? "Loading…" : "Open Panorama", systemImage: "photo.on.rectangle.angled")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(loading)
                }
            }
            .navigationTitle("Pano Owl")
            .onChange(of: pickerItem) { _, newItem in
                guard let newItem else { return }
                loading = true
                Task {
                    if let data = try? await newItem.loadTransferable(type: Data.self),
                       let img = PlatformImage.load(data: data) {
                        viewerImage = img
                    }
                    loading = false
                }
            }
            .panoCover(item: Binding(
                get: { viewerImage.map { IdentifiableImage(image: $0) } },
                set: { if $0 == nil { viewerImage = nil; pickerItem = nil } }
            )) { wrapped in
                NavigationStack { Pano360View(image: wrapped.image, title: "Panorama") }
            }
        }
    }
}

private struct IdentifiableImage: Identifiable {
    let id = UUID()
    let image: PlatformImage
}

#Preview {
    LibraryView().preferredColorScheme(.dark)
}
