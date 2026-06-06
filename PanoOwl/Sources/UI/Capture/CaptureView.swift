import SwiftUI
import PanoCore
import PanoCapture

/// Motion-guided panorama capture: live preview + a guidance overlay that walks
/// you through the frames, auto-capturing when you're on target, then stitches.
struct CaptureView: View {
    @Environment(\.panoEngine) private var engine
    @State private var cam = CameraController()
    @State private var stitching = false
    @State private var stitchTask: Task<Void, Never>?
    @State private var showSettings = false
    @State private var resultImage: UIImage?
    @State private var resultProjection: PanoProjection = .spherical
    @State private var show360 = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            ZStack {
                if cam.authorized {
                    CameraPreview(session: cam.session).ignoresSafeArea()
                    overlay
                } else {
                    PanoTheme.backgroundGradient.opacity(0.2).ignoresSafeArea()
                    ContentUnavailableView("Camera Access Needed",
                        systemImage: "camera.fill",
                        description: Text("Allow camera access in Settings to capture panoramas."))
                }
            }
            .navigationTitle("Capture")
            .navigationBarTitleDisplayMode(.inline)
            .keepAwake(cam.running || stitching)
            .task {
                // Give the controller a way to fuse an HDR bracket using the engine.
                cam.fuseBracket = { urls in
                    let dir = FileManager.default.temporaryDirectory
                        .appendingPathComponent("hdr-\(UUID().uuidString)", isDirectory: true)
                    return try? await engine.fuseExposures(urls.map { PanoSourceImage(url: $0) },
                                                           outputDirectory: dir, bitDepth: .eight).outputURL
                }
                await cam.start()
            }
            .onDisappear { cam.stop() }
            .fullScreenCover(isPresented: $show360) {
                if let img = resultImage {
                    NavigationStack { Pano360View(image: img, title: "Panorama") }
                }
            }
            .alert("Couldn’t Stitch", isPresented: Binding(get: { errorText != nil },
                                                           set: { if !$0 { errorText = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(errorText ?? "") }
        }
    }

    // MARK: - Overlay

    private var overlay: some View {
        GeometryReader { geo in
            ZStack {
                // Pivot mode: no guide until the user taps to anchor; then a SINGLE ring
                // snaps to the next grid cell, with captured frames pinned in space.
                if cam.started && cam.captureMode == .pivot {
                    reticle(in: geo.size)
                    capturedFramesOverlay(in: geo.size)
                }
                levelIndicator(in: geo.size)

                VStack {
                    statusBar
                    Spacer()
                    controls
                }
                .padding()

                if stitching { stitchingOverlay }
            }
        }
    }

    private func reticle(in size: CGSize) -> some View {
        let target = cam.aimTarget
        // Project the target's WORLD direction into the current view (gimbal-free), so
        // the ring sits exactly where the next frame belongs and stays put as you pan.
        let placed = target.map {
            screenOffset(cam.targetWorldDir(yawDegrees: $0.yawDegrees, pitchDegrees: $0.pitchDegrees), in: size)
        }
        // Clamp to the screen edge so an off-screen / behind-you target still points the way.
        let raw = placed?.offset ?? .zero
        let lim = min(size.width, size.height) * 0.42
        let mag = max(hypot(raw.width, raw.height), 0.0001)
        let scale = mag > lim ? lim / mag : 1
        let offset = CGSize(width: raw.width * scale, height: raw.height * scale)
        return ZStack {
            Circle().stroke(.white.opacity(0.5), lineWidth: 2).frame(width: 80, height: 80)   // center
            if target != nil {
                Circle()
                    .stroke(cam.onTargetNow ? Color.green : PanoTheme.accent, lineWidth: 4)
                    .frame(width: cam.onTargetNow ? 90 : 64, height: cam.onTargetNow ? 90 : 64)
                    .offset(offset)
                    .animation(.easeOut(duration: 0.12), value: offset)
            }
        }
    }

    /// AR-style review: each captured frame floats at its real world capture direction
    /// projected into the current view — so it stays pinned in space as you look
    /// around (no drift when you tilt up/down), with a redo badge to retake a bad shot.
    private func capturedFramesOverlay(in size: CGSize) -> some View {
        ForEach(cam.captures) { f in
            let p = screenOffset(f.worldDir, in: size)
            if p.front, abs(p.offset.width) < size.width * 0.6, abs(p.offset.height) < size.height * 0.6 {
                capturedThumb(f)
                    .position(x: size.width / 2 + p.offset.width,
                              y: size.height / 2 + p.offset.height)
            }
        }
    }

    /// Perspective-project a world direction to a screen offset (points) from center.
    /// `front` is false when the direction is behind the camera. Uses the lens vertical
    /// FOV; horizontal FOV is derived from the view aspect (portrait aspect-fill).
    private func screenOffset(_ world: SIMD3<Double>, in size: CGSize) -> (offset: CGSize, front: Bool) {
        let d = cam.deviceDirection(forWorld: world)
        let front = d.z < -1e-4
        let z = front ? -d.z : 1e-4
        let vf = tan(cam.verticalFOVDegrees * .pi / 180 / 2)
        let hf = max(vf * Double(size.width / max(size.height, 1)), 1e-4)
        let nx = (d.x / z) / hf
        let ny = -(d.y / z) / vf
        return (CGSize(width: nx * Double(size.width) / 2, height: ny * Double(size.height) / 2), front)
    }

    private func capturedThumb(_ f: CapturedFrame) -> some View {
        ZStack(alignment: .topTrailing) {
            if let t = f.thumbnail {
                Image(platformImage: t).resizable().scaledToFill()
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(0.6), lineWidth: 1))
            }
            Button { cam.redo(f.id) } label: {
                Image(systemName: "arrow.counterclockwise.circle.fill")
                    .symbolRenderingMode(.palette).foregroundStyle(.white, .red)
                    .font(.system(size: 20))
            }
            .offset(x: 8, y: -8)
        }
    }

    /// iOS-Camera-style level: a fixed white reference bar (locked to the phone) and
    /// a horizon bar that shows true level (counter-rotated by the device's roll).
    /// Tilt the phone until the two bars merge and turn green — then you're level.
    private func levelIndicator(in size: CGSize) -> some View {
        let r = cam.roll
        let level = abs(r) < 1.2
        let w = size.width * 0.46
        return ZStack {
            // Fixed reference (attached to the screen / phone frame).
            Capsule().fill(.white.opacity(0.35)).frame(width: w * 0.45, height: 3)
            // True-horizon bar: counter-rotates the device roll, so it reads level.
            Capsule().fill(level ? Color.green : Color.yellow).frame(width: w, height: 3)
                .rotationEffect(.degrees(-r))
            if !level {
                Text("\(abs(Int(r.rounded())))° \(r > 0 ? "↩︎" : "↪︎")")
                    .font(.caption2.monospacedDigit().bold())
                    .foregroundStyle(.yellow).offset(y: -24)
            }
        }
        .animation(.easeOut(duration: 0.1), value: r)
        .allowsHitTesting(false)
    }

    private var statusBar: some View {
        VStack(spacing: 8) {
            ProgressView(value: cam.guidance.fraction)
                .tint(.green)
            HStack {
                Text(cam.statusText).font(.callout.bold())
                Spacer()
                Text("\(cam.guidance.capturedCount)/\(cam.guidance.total)")
                    .font(.caption.monospacedDigit())
            }
            .foregroundStyle(.white)
            if cam.lastWasBlurry {
                Label("Blurry — re-shoot this spot", systemImage: "camera.metering.unknown")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(12)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))
    }

    /// Lean capture bar: Reset · Settings · big Shutter · Stitch(count). Everything
    /// else lives in the settings sheet so the viewfinder isn't crowded. Stop and
    /// stitch whenever you like — a full sphere is never required.
    private var controls: some View {
        // ZStack so the shutter is centered on screen regardless of the side controls'
        // widths (it was visibly shoved right before).
        ZStack {
            // Centered shutter — first tap STARTS the capture (anchors here), then it
            // takes manual frames; auto-capture handles the rest once started.
            Button { cam.shutterTapped() } label: {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 72, height: 72)
                    Circle().fill(cam.onTargetNow ? Color.green : .white).frame(width: 58, height: 58)
                    if !cam.started {
                        Image(systemName: "play.fill").foregroundStyle(.black).font(.title3)
                    }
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
                    Label("\(cam.capturedURLs.count)", systemImage: "square.grid.3x3.square")
                        .font(.headline)
                }
                .buttonStyle(.borderedProminent)
                .disabled(cam.capturedURLs.count < 2 || stitching)
            }
        }
        .padding(14)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 16))
        .sheet(isPresented: $showSettings) { settingsSheet }
    }

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Mode", selection: Binding(get: { cam.captureMode },
                                                      set: { cam.setCaptureMode($0) })) {
                        ForEach(CameraController.CaptureMode.allCases) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented)
                } footer: {
                    Text(cam.captureMode == .pivot
                         ? "Pivot in place — rotate the phone around you for a spherical/360 panorama."
                         : "Slide along a flat surface (wall, ground, overhead), keeping the phone parallel, for a flat planar mosaic.")
                }
                if cam.availableLenses.count > 1 {
                    Picker("Lens", selection: Binding(get: { cam.currentLens }, set: { cam.selectLens($0) })) {
                        ForEach(cam.availableLenses) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented)
                }
                Toggle("Auto-capture when steady", isOn: $cam.autoCapture)
                Toggle("Lock exposure & focus", isOn: Binding(get: { cam.settingsLocked },
                                                              set: { cam.setSettingsLocked($0) }))
                if cam.supportsBracketing {
                    Toggle("HDR (bracketed exposures)", isOn: $cam.hdrCapture)
                }
            }
            .navigationTitle("Capture Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showSettings = false } } }
        }
        .presentationDetents([.medium])
    }

    private var stitchingOverlay: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()
            VStack(spacing: 18) {
                ProgressView()
                Text("Stitching \(cam.capturedURLs.count) frames…").foregroundStyle(.white)
                // Abort returns to the captured frames — nothing is lost, retry anytime.
                Button(role: .destructive) { stitchTask?.cancel() } label: {
                    Label("Abort", systemImage: "xmark.circle.fill").padding(.vertical, 8).padding(.horizontal, 18)
                }.buttonStyle(.borderedProminent).tint(.red)
            }
        }
    }

    // MARK: - Stitch the captured frames

    private func stitch() async {
        stitching = true
        defer { stitching = false }
        cam.stop()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CaptureOut-\(UUID().uuidString)")
        // Pivot → spherical/rotational; Slide → planar mosaic of a flat surface.
        let options = cam.captureMode == .slide
            ? StitchOptions(projection: .planar, geometry: .planar)
            : StitchOptions(projection: .spherical, geometry: .rotational)
        let request = StitchRequest(
            images: cam.capturedURLs.map { PanoSourceImage(url: $0) },
            options: options,
            outputDirectory: dir,
            geoTag: PanoGeoTag(latitude: cam.coordinate?.latitude,
                               longitude: cam.coordinate?.longitude,
                               altitude: cam.altitude,
                               headingDegrees: cam.heading))
        do {
            let results = try await engine.stitch(request)
            guard let first = results.first else { errorText = "No panorama produced."; return }
            resultProjection = first.projection
            resultImage = UIImage(contentsOfFile: first.outputURL.path)
            show360 = true
        } catch is CancellationError {
            // Aborted — captured frames are kept; tap Stitch again to retry.
        } catch let e as PanoError {
            errorText = e.description
        } catch {
            errorText = error.localizedDescription
        }
    }
}
