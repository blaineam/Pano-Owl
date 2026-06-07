#if os(iOS)
import SwiftUI
import ARKit
import PanoCore

/// ARKit panorama capture: a live world-tracked viewfinder with a frontier grid that
/// stays anchored in space, snap-to-grid guidance, and full-resolution still capture.
struct ARCaptureView: View {
    @Environment(CaptureHandoff.self) private var handoff
    @Environment(\.scenePhase) private var scenePhase
    @State private var cam = ARCaptureController()
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            ZStack {
                if ARCaptureController.isSupported {
                    ARSceneContainer(controller: cam).ignoresSafeArea()
                    overlay
                    // Capture transition — fade to black while ARKit pauses, AVCapture
                    // grabs the full-res still, and ARKit resumes; then fade back from
                    // black to the live view, so the camera swap is invisible.
                    CaptureBackdrop()
                        .opacity(cam.flash ? 1 : 0)
                        .allowsHitTesting(false)
                        .animation(.easeInOut(duration: 0.28), value: cam.flash)
                    // While it's black, ask the user to hold still (the still is taken a
                    // beat after the swap, so any drift here lands the frame off its cell)
                    // and show a live level so they keep the same framing.
                    holdStillOverlay
                        .opacity(cam.flash ? 1 : 0)
                        .animation(.easeInOut(duration: 0.28), value: cam.flash)
                        .allowsHitTesting(false)
                    if cam.canResume { resumePrompt }
                } else {
                    PanoTheme.backgroundGradient.opacity(0.2).ignoresSafeArea()
                    ContentUnavailableView("AR Not Supported",
                        systemImage: "arkit",
                        description: Text("This device doesn’t support world-tracked capture."))
                }
            }
            .navigationTitle("Capture")
            .navigationBarTitleDisplayMode(.inline)
            .keepAwake(cam.running)
            .task { cam.start() }
            .onDisappear { cam.persistSession(); cam.stop() }
            .onChange(of: scenePhase) { _, p in if p == .background { cam.persistSession() } }
        }
    }

    /// Offered on return/relaunch when a live session can be re-entered (world map + frames).
    private var resumePrompt: some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .font(.system(size: 44)).foregroundStyle(PanoTheme.accent)
            Text("Resume last capture?").font(.headline).foregroundStyle(.white)
            Text("\(PendingCaptureStore.count) frames saved. Stand roughly where you were and tap Resume so it lines up.")
                .font(.footnote).foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center).padding(.horizontal, 36)
            HStack(spacing: 14) {
                Button("Start Fresh", role: .destructive) { cam.discardSession() }
                    .buttonStyle(.bordered).tint(.white)
                Button("Resume") { cam.resumeSession() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(26)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 20))
        .padding(30)
    }

    /// Shown over the black capture pause: "hold still" + a level so the framing doesn't
    /// drift while the high-resolution photo is grabbed.
    private var holdStillOverlay: some View {
        VStack(spacing: 22) {
            ProgressView().controlSize(.large).tint(.white)
            Text("Hold still")
                .font(.title2.bold()).foregroundStyle(.white)
            Text("Capturing the high-resolution photo — keep the phone steady until the view returns.")
                .font(.callout).foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center).padding(.horizontal, 40)
            // A simple roll level: align the bar flat (green) and don't move.
            ZStack {
                Capsule().fill(.white.opacity(0.3)).frame(width: 150, height: 3)
                Capsule().fill(abs(cam.roll) < 1.5 ? Color.green : Color.yellow)
                    .frame(width: 150, height: 3)
                    .rotationEffect(.degrees(-cam.roll))
            }
            .animation(.easeOut(duration: 0.1), value: cam.roll)
        }
    }

    // MARK: - Overlay

    private var overlay: some View {
        ZStack {
            // Reticle + dots live in the FULL-SCREEN space so they share ARKit's
            // projection viewport — otherwise the white guide (drawn in the safe-area
            // inset) and the projected centre disagree and on-target never fires.
            reticleLayer

            VStack {
                statusBar
                Spacer()
                controls
            }
            .padding()
        }
    }

    private var reticleLayer: some View {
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
            // White guide ring at the viewport centre (= where the camera is pointing);
            // auto-capture fires once the purple ring is engulfed by it.
            Circle().stroke(.white.opacity(0.6), lineWidth: 2.5).frame(width: 120, height: 120)
            if let ring = cam.activeRing {
                Circle()
                    .stroke(cam.onTargetNow ? Color.green : PanoTheme.accent, lineWidth: 4)
                    .frame(width: cam.onTargetNow ? 84 : 44, height: cam.onTargetNow ? 84 : 44)
                    .position(ring)
                    .animation(.easeOut(duration: 0.12), value: ring)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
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
            .accessibilityLabel(cam.started ? "Capture frame" : "Start capture")

            HStack {
                Button(role: .destructive) { cam.reset() } label: {
                    Image(systemName: "arrow.counterclockwise").font(.title3).frame(width: 30)
                }.buttonStyle(.bordered).tint(.white)

                Button { showSettings = true } label: {
                    Image(systemName: "slider.horizontal.3").font(.title3).frame(width: 30)
                }.buttonStyle(.bordered).tint(.white)

                Spacer()

                // Hand the captures to the Stitch tab — full editor/save flow lives there.
                Button {
                    handoff.pendingPlanar = cam.captureMode == .planar
                    handoff.pendingDirections = cam.captureMode == .pivot
                        ? cam.captures.map { PendingCaptureStore.direction(yaw: $0.yaw, pitch: $0.pitch) } : nil
                    handoff.pendingURLs = cam.capturedURLs
                } label: {
                    Label("\(cam.captures.count)", systemImage: "square.grid.3x3.square").font(.headline)
                }
                .buttonStyle(.borderedProminent)
                .disabled(cam.captures.count < 2)
            }
        }
        .padding(14)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 16))
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                Form {
                    Section {
                        Picker("Mode", selection: Binding(get: { cam.captureMode },
                                                          set: { cam.setCaptureMode($0) })) {
                            ForEach(ARCaptureController.Mode.allCases) { Text($0.rawValue).tag($0) }
                        }.pickerStyle(.segmented)
                    } footer: {
                        Text(cam.captureMode == .pivot
                             ? "Pivot in place to build a spherical/360 panorama."
                             : "Point at a flat surface (wall, floor, ceiling) and slide the phone across it to build a flat mosaic.")
                    }
                    if cam.availableLenses.count > 1 {
                        Picker("Lens", selection: Binding(get: { cam.currentLens },
                                                          set: { cam.selectLens($0) })) {
                            ForEach(cam.availableLenses) { Text($0.rawValue).tag($0) }
                        }.pickerStyle(.segmented)
                    }
                    Toggle("Auto-capture on target", isOn: $cam.autoCapture)
                    Toggle("Lock focus & exposure", isOn: $cam.settingsLocked)
                    if !cam.captures.isEmpty {
                        Section("Captured frames (\(cam.captures.count))") {
                            Button {
                                Task { await cam.saveFramesToPhotos() }
                            } label: { Label("Save frames to Photos", systemImage: "photo.on.rectangle.angled") }
                            // Export the raw frames to Files (iCloud Drive, a folder, etc.)
                            // to stitch or use later.
                            ShareLink(items: cam.capturedURLs) {
                                Label("Save frames to Files…", systemImage: "folder.badge.plus")
                            }
                        }
                    }
                }
                .navigationTitle("Capture Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showSettings = false } } }
            }.presentationDetents([.medium])
        }
    }

}

/// A deep-navy → blue gradient that slowly drifts, masking the AVCapture lens swap during
/// the capture pause while looking nicer than a flat black hold while it processes.
private struct CaptureBackdrop: View {
    @State private var shift = false
    var body: some View {
        LinearGradient(colors: [Color(red: 0.02, green: 0.04, blue: 0.16),
                                Color(red: 0.04, green: 0.10, blue: 0.30),
                                Color(red: 0.02, green: 0.18, blue: 0.42)],
                       startPoint: shift ? .topLeading : .bottomTrailing,
                       endPoint: shift ? .bottomTrailing : .topLeading)
            .overlay(
                // A soft moving highlight so the wait feels alive, not frozen.
                RadialGradient(colors: [Color(red: 0.10, green: 0.30, blue: 0.60).opacity(0.55), .clear],
                               center: shift ? .topTrailing : .bottomLeading,
                               startRadius: 4, endRadius: 520)
            )
            .ignoresSafeArea()
            .onAppear {
                withAnimation(.easeInOut(duration: 2.6).repeatForever(autoreverses: true)) { shift = true }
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
        // Keep the controller's orientation in sync so the grid spacing + dot projection
        // match how the phone is held (landscape needs more rows than portrait).
        if let o = view.window?.windowScene?.interfaceOrientation {
            controller.interfaceOrientation = o
        }
    }
}
#endif
