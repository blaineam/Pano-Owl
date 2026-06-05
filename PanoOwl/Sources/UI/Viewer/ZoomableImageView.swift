import SwiftUI

/// A flat panorama viewer that **aspect-fits** the image to the screen, then lets
/// you **pinch to zoom** (1–12×) and **drag to pan**, with double-tap to toggle.
/// Used for non-360 results and for inspecting any panorama up close.
struct ZoomableImageView: View {
    let image: PlatformImage

    @State private var zoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @GestureState private var pinch: CGFloat = 1
    @GestureState private var drag: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            let z = zoom * pinch
            Image(platformImage: image)
                .resizable()
                .scaledToFit()                          // aspect-fit baseline
                .scaleEffect(z)
                .offset(x: offset.width + drag.width, y: offset.height + drag.height)
                .frame(width: geo.size.width, height: geo.size.height)
                .contentShape(Rectangle())
                .gesture(magnify(geo.size).simultaneously(with: pan(geo.size)))
                .onTapGesture(count: 2) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        if zoom > 1.01 { zoom = 1; offset = .zero } else { zoom = 3 }
                    }
                }
                .clipped()
        }
        .background(Color.black)
    }

    private func magnify(_ size: CGSize) -> some Gesture {
        MagnificationGesture()
            .updating($pinch) { v, s, _ in s = v }
            .onEnded { v in
                zoom = min(12, max(1, zoom * v))
                if zoom <= 1.01 { zoom = 1; offset = .zero }
                else { offset = clamp(offset, zoom: zoom, in: size) }
            }
    }

    private func pan(_ size: CGSize) -> some Gesture {
        DragGesture()
            .updating($drag) { v, s, _ in if zoom > 1.01 { s = v.translation } }
            .onEnded { v in
                guard zoom > 1.01 else { return }
                offset = clamp(CGSize(width: offset.width + v.translation.width,
                                      height: offset.height + v.translation.height),
                               zoom: zoom, in: size)
            }
    }

    /// Keep the zoomed image from being dragged entirely off-screen.
    private func clamp(_ o: CGSize, zoom: CGFloat, in size: CGSize) -> CGSize {
        let maxX = size.width * (zoom - 1) / 2
        let maxY = size.height * (zoom - 1) / 2
        return CGSize(width: min(maxX, max(-maxX, o.width)),
                      height: min(maxY, max(-maxY, o.height)))
    }
}
