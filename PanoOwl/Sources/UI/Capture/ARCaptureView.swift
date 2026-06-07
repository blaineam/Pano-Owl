#if os(iOS)
import SwiftUI
import ARKit
import PanoCore

/// ARKit panorama capture: a live world-tracked viewfinder with a frontier grid that
/// stays anchored in space, snap-to-grid guidance, and full-resolution still capture.
struct ARCaptureView: View {
    @Environment(\.panoEngine) private var engine
    @State private var cam = ARCaptureController()
    @State private var stitching = false
    @State private var stitchTask: Task<Void, Never>?
    @State private var showSettings = false
    @State private var resultImage: UIImage?
    @State private var show360 = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            ZStack {
                if ARCaptureController.isSupported {
                    ARSceneContainer(controller: cam).ignoresSafeArea()
                    overlay
                    // Capture flash — a quick white wash to mark each grabbed frame.
                    Color.white.opacity(cam.flash ? 0.85 : 0).ignoresSafeArea()
                        .allowsHitTesting(false)
                        .animation(.easeOut(duration: 0.18), value: cam.flash)
                } else {
                    PanoTheme.backgroundGradient.opacity(0.2).ignoresSafeArea()
                    ContentUnavailableView("AR Not Supported",
                        systemImage: "arkit",
                        description: Text("This device doesn’t support world-tracked capture."))
                }
            }
            .navigationTitle("Capture")
            .navigationBarTitleDisplayMode(.inline)
            .keepAwake(cam.running || stitching)
            .task { cam.start() }
            .onDisappear { cam.stop() }
            .fullScreenCover(isPresented: $show360) {
                if let img = resultImage { NavigationStack { Pano360View(image: img, title: "Panorama") } }
            }
            .alert("Couldn’t Stitch", isPresented: Binding(get: { errorText != nil },
                                                           set: { if !$0 { errorText = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(errorText ?? "") }
        }
    }

    // MARK: - Overlay

    private var overlay: some View {
        ZStack {
            // The growing frontier (faint dots) + the active snap ring + captured frames,
            // all placed by ARKit's own projection so they stay locked in world space.
            ForEach(cam.frontierPoints, id: \.id) { f in
                Circle().fill(PanoTheme.accent.opacity(0.30))
                    .frame(width: 18, height: 18)
                    .overlay(Circle().stroke(.white.opacity(0.55), lineWidth: 1.5))
                    .position(f.point)
            }
            ForEach(cam.capturedPoints, id: \.frame.id) { c in
                capturedThumb(c.frame).position(c.point)
            }
            Circle().stroke(.white.opacity(0.5), lineWidth: 2).frame(width: 80, height: 80)   // centre
            if let ring = cam.activeRing {
                Circle()
                    .stroke(cam.onTargetNow ? Color.green : PanoTheme.accent, lineWidth: 4)
                    .frame(width: cam.onTargetNow ? 92 : 66, height: cam.onTargetNow ? 92 : 66)
                    .position(ring)
                    .animation(.easeOut(duration: 0.12), value: ring)
            }

            VStack {
                statusBar
                Spacer()
                controls
            }
            .padding()

            if stitching { stitchingOverlay }
        }
    }

    private func capturedThumb(_ f: ARCapturedFrame) -> some View {
        ZStack(alignment: .topTrailing) {
            if let t = f.thumbnail {
                Image(platformImage: t).resizable().scaledToFill()
                    .frame(width: 50, height: 50)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(0.6), lineWidth: 1))
            }
            Button { cam.redo(f.id) } label: {
                Image(systemName: "arrow.counterclockwise.circle.fill")
                    .symbolRenderingMode(.palette).foregroundStyle(.white, .red).font(.system(size: 18))
            }.offset(x: 7, y: -7)
        }
    }

    private var statusBar: some View {
        VStack(spacing: 6) {
            HStack {
                Text(cam.statusText).font(.callout.bold())
                Spacer()
                Text("\(cam.captures.count)").font(.caption.monospacedDigit())
            }.foregroundStyle(.white)
            if cam.lastWasBlurry {
                Label("Soft focus — re-aim this spot", systemImage: "camera.metering.unknown")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(12)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))
    }

    private var controls: some View {
        ZStack {
            Button { cam.shutterTapped() } label: {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 72, height: 72)
                    Circle().fill(cam.onTargetNow ? Color.green : .white).frame(width: 58, height: 58)
                    if !cam.started { Image(systemName: "play.fill").foregroundStyle(.black).font(.title3) }
                }
            }
            .disabled(stitching)
            .accessibilityLabel(cam.started ? "Capture frame" : "Start capture")

            HStack {
                Button(role: .destructive) { cam.reset() } label: {
                    Image(systemName: "arrow.counterclockwise").font(.title3).frame(width: 30)
                }.buttonStyle(.bordered).tint(.white)

                Button { showSettings = true } label: {
                    Image(systemName: "slider.horizontal.3").font(.title3).frame(width: 30)
                }.buttonStyle(.bordered).tint(.white)

                Spacer()

                Button { stitchTask = Task { await stitch() } } label: {
                    Label("\(cam.captures.count)", systemImage: "square.grid.3x3.square").font(.headline)
                }
                .buttonStyle(.borderedProminent)
                .disabled(cam.captures.count < 2 || stitching)
            }
        }
        .padding(14)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 16))
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                Form {
                    Toggle("Auto-capture on target", isOn: $cam.autoCapture)
                }
                .navigationTitle("Capture Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showSettings = false } } }
            }.presentationDetents([.height(160)])
        }
    }

    private var stitchingOverlay: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()
            VStack(spacing: 18) {
                ProgressView()
                Text("Stitching \(cam.captures.count) frames…").foregroundStyle(.white)
                Button(role: .destructive) { stitchTask?.cancel() } label: {
                    Label("Abort", systemImage: "xmark.circle.fill").padding(.vertical, 8).padding(.horizontal, 18)
                }.buttonStyle(.borderedProminent).tint(.red)
            }
        }
    }

    private func stitch() async {
        stitching = true
        defer { stitching = false }
        cam.stop()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CaptureOut-\(UUID().uuidString)")
        let request = StitchRequest(
            images: cam.capturedURLs.map { PanoSourceImage(url: $0) },
            options: StitchOptions(projection: .spherical, geometry: .rotational),
            outputDirectory: dir)
        do {
            let results = try await engine.stitch(request)
            guard let first = results.first else { errorText = "No panorama produced."; cam.start(); return }
            resultImage = UIImage(contentsOfFile: first.outputURL.path)
            show360 = true
        } catch is CancellationError {
            cam.start()   // resume the viewfinder; captured frames are kept
        } catch let e as PanoError {
            errorText = e.description; cam.start()
        } catch {
            errorText = error.localizedDescription; cam.start()
        }
    }
}

/// Hosts the world-tracking session in an `ARSCNView` (which renders the camera feed)
/// and keeps the controller's viewport size in sync for accurate projection.
private struct ARSceneContainer: UIViewRepresentable {
    let controller: ARCaptureController

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.session = controller.session
        view.automaticallyUpdatesLighting = true
        view.rendersContinuously = true
        return view
    }

    func updateUIView(_ view: ARSCNView, context: Context) {
        if view.bounds.size != .zero { controller.viewportSize = view.bounds.size }
    }
}
#endif
