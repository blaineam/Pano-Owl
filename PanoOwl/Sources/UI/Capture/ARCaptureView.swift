#if os(iOS)
import SwiftUI
import ARKit
import PanoCore

/// ARKit panorama capture: a live world-tracked viewfinder with a frontier grid that
/// stays anchored in space, snap-to-grid guidance, and full-resolution still capture.
struct ARCaptureView: View {
    /// True only while the Capture tab is the selected one. TabView keeps every tab's view
    /// alive, so `.onDisappear` does NOT fire when you switch to Stitch — the live ARKit
    /// camera would keep running (and holding ~½ GB) right through the heavy stitch and
    /// jetsam-kill the app. Driving start/stop off this flag tears the session down the
    /// instant you leave Capture, freeing that memory before the stitch allocates.
    let isActive: Bool
    @Environment(CaptureHandoff.self) private var handoff
    @Environment(\.scenePhase) private var scenePhase
    // The SHARED controller, not `ARCaptureController()`: @State default values
    // are evaluated on every view init (every RootView body re-evaluation, i.e.
    // every tab switch) and the fresh value is discarded when state already
    // exists. The throwaway controllers churned CMMotionManager create/release,
    // which on a Mac (Designed-for-iPad) races the virtual-motion shim's async
    // dispatch-source teardown → SIGSEGV on fast Library↔Stitch switching
    // (QA .ips ×2, 2026-06-12). The singleton makes view-init churn free.
    @State private var cam = ARCaptureController.shared
    @State private var showSettings = false
    @State private var gate = PanoGate.shared

    var body: some View {
        // Screenshot/demo launches: deterministic stub capture scene (no camera,
        // no ARKit — the simulator has neither) instead of "AR Not Supported".
        if DemoCaptureView.isDemo {
            NavigationStack { DemoCaptureView() }
        } else {
            liveBody
        }
    }

    private var liveBody: some View {
        NavigationStack {
            ZStack {
                if showsLiveCapture {
                    cameraFeed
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
                    if ProcessInfo.processInfo.isiOSAppOnMac {
                        ContentUnavailableView("Capture Isn’t Available on Mac",
                            systemImage: "camera.viewfinder",
                            description: Text("Macs don’t have the rear camera + ARKit tracking capture needs. Shoot on your iPhone or iPad, then stitch, view, and export here."))
                            .accessibilityIdentifier("capture.unavailable")
                    } else {
                        ContentUnavailableView("AR Not Supported",
                            systemImage: "arkit",
                            description: Text("This device doesn’t support world-tracked capture."))
                            .accessibilityIdentifier("capture.unavailable")
                    }
                }
            }
            .navigationTitle("Capture")
            .navigationBarTitleDisplayMode(.inline)
            .keepAwake(cam.running && isActive)
            .onChange(of: isActive, initial: true) { _, active in
                if active { cam.start() } else { cam.persistSession(); cam.stop() }
            }
            .onDisappear { cam.persistSession(); cam.stop() }
            .onChange(of: scenePhase) { _, p in if p == .background { cam.persistSession() } }
        }
    }

    /// The live AR path. UI-test launches (`capture-controls`) render it on the simulator,
    /// which has no ARKit: the overlay and settings run for real over a black backdrop,
    /// and the session itself is never started (`start()` is gated on `isSupported`).
    private var showsLiveCapture: Bool {
        #if DEBUG
        if UITestMode.has(.captureControls) { return true }
        #endif
        return ARCaptureController.isSupported
    }

    @ViewBuilder private var cameraFeed: some View {
        #if DEBUG
        if UITestMode.has(.captureControls) {
            Color.black.ignoresSafeArea()
        } else {
            ARSceneContainer(controller: cam).ignoresSafeArea()
        }
        #else
        ARSceneContainer(controller: cam).ignoresSafeArea()
        #endif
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
                .accessibilityIdentifier("capture.resume.message")
            HStack(spacing: 14) {
                Button("Start Fresh", role: .destructive) { cam.discardSession() }
                    .buttonStyle(.bordered).tint(.white)
                    .accessibilityIdentifier("capture.resume.fresh")
                Button("Resume") { cam.resumeSession() }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("capture.resume.go")
            }
        }
        .padding(26)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 20))
        .padding(30)
    }

    /// Shown over the black capture pause: "hold still" + a level so the framing doesn't
    /// drift while the high-resolution photo is grabbed.
    private var holdStillOverlay: some View {
        VStack(spacing: 18) {
            ProgressView().controlSize(.large).tint(.white)
            Text("Hold still")
                .font(.title2.bold()).foregroundStyle(.white)
            Text("Capturing the high-resolution photo — keep the dot centred. Moving past the ring discards the frame.")
                .font(.callout).foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center).padding(.horizontal, 40)
            driftBubble
            // Roll level: keep the bar flat (green).
            ZStack {
                Capsule().fill(.white.opacity(0.3)).frame(width: 150, height: 3)
                Capsule().fill(abs(cam.roll) < 1.5 ? Color.green : Color.yellow)
                    .frame(width: 150, height: 3)
                    .rotationEffect(.degrees(-cam.roll))
            }
            .animation(.easeOut(duration: 0.1), value: cam.roll)
        }
    }

    /// Live translation bubble for the capture pause: the dot is the phone's movement in
    /// space (from CoreMotion — ARKit is paused during the still), the ring is the discard
    /// threshold. Tilt shows alongside so the user sees BOTH kinds of drift.
    private var driftBubble: some View {
        let ringR: CGFloat = 52                                    // ring radius (pt)
        let scale = ringR / ARCaptureController.driftLimitCM       // pt per cm
        let drift = cam.captureDriftScreenCM                       // capture-orientation screen axes
        let mag = (drift.x * drift.x + drift.y * drift.y).squareRoot()
        let clampF = mag > 0 ? min(1, Double(ringR / scale) / mag) : 1
        let dx = CGFloat(drift.x * clampF) * scale
        let dy = CGFloat(drift.y * clampF) * scale
        let ok = mag < ARCaptureController.driftLimitCM * 0.7 && cam.captureTiltDeg < ARCaptureController.tiltLimitDeg * 0.7
        return VStack(spacing: 8) {
            ZStack {
                Circle().fill(.white.opacity(0.10)).frame(width: ringR * 2, height: ringR * 2)
                Circle().stroke(ok ? Color.green.opacity(0.8) : Color.orange, lineWidth: 2)
                    .frame(width: ringR * 2, height: ringR * 2)
                // Centre crosshair
                Image(systemName: "plus").font(.caption).foregroundStyle(.white.opacity(0.5))
                Circle().fill(ok ? Color.green : Color.orange)
                    .frame(width: 16, height: 16)
                    .offset(x: dx, y: dy)
                    .animation(.linear(duration: 0.05), value: CGSize(width: dx, height: dy))
            }
            Text(String(format: "%.1f cm · %.1f°", mag, cam.captureTiltDeg))
                .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.8))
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
            // Rig Guide: green check dots for cells the operator already shot.
            ForEach(cam.guideCapturedPoints, id: \.id) { c in
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 22)).symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .green)
                    .position(c.point)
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
                    .accessibilityIdentifier("capture.status")
                Spacer()
                Text("\(cam.isGuide ? cam.guideCount : cam.captures.count)").font(.caption.monospacedDigit())
                    .accessibilityIdentifier("capture.count")
            }.foregroundStyle(.white)
            // Before the sweep, not after: capturing is free, but these frames would wait.
            if !cam.started, gate.showsLimits, gate.freeLeft == 0 {
                Label("Free panorama used. You can capture now and stitch on \(PanoPlan.resetText()).",
                      systemImage: "calendar")
                    .font(.caption).foregroundStyle(.white.opacity(0.85))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("capture.planNotice")
            }
            if cam.lastWasBlurry {
                Label("Soft focus — re-aim this spot", systemImage: "camera.metering.unknown")
                    .font(.caption).foregroundStyle(.orange)
            }
            if cam.autoSaveFrames, let problem = cam.frameAutoSaver.problem {
                Label(autoSaveMessage(problem), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            if cam.pivotDriftActive {
                pivotDriftCoach
            } else if cam.started, cam.pivotBudgetIsBinding {
                pivotBudgetNote
            }
        }
        .padding(12)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))
    }

    /// Session-long stance-drift coaching: shows how far the camera has wandered from
    /// the pivot anchor and an arrow pointing the way back. Every centimetre of drift
    /// becomes parallax the stitcher can't fully hide on close objects, so the earlier
    /// the user corrects, the cleaner the seams.
    /// Quiet, pre-emptive note shown when the scene itself is the constraint: a close
    /// subject makes the tolerable drift much smaller than the fixed 8 cm warning
    /// threshold, and the user has no way to know that by looking. Stating it up front
    /// is the difference between a clean capture and discovering the parallax later —
    /// and it deliberately does NOT gate the shutter or escalate in colour, because a
    /// 1 cm pivot is hard and being nagged about it for a whole sweep helps nobody.
    private var pivotBudgetNote: some View {
        let cm = cam.pivotDriftBudgetCM
        let budget = cm < 1 ? String(format: "%.1f cm", cm) : String(format: "%.0f cm", cm)
        return Label(
            String(format: "Closest subject %.1f m — keep your pivot within ~%@",
                   cam.nearestDepthM ?? 0, budget),
            systemImage: "scope"
        )
        .font(.caption)
        .foregroundStyle(.white.opacity(0.75))
    }

    private var pivotDriftCoach: some View {
        let d = cam.pivotDriftScreenDir
        let hard = cam.pivotDriftCM > ARCaptureController.pivotDriftHardCM
        return HStack(spacing: 6) {
            if d != .zero {
                Image(systemName: "arrow.up")
                    .font(.caption.bold())
                    .rotationEffect(.radians(atan2(d.x, -d.y)))
            }
            // With a close subject the fixed wording understates the problem, so say
            // what the scene actually allows — 9 cm reads as "a bit off" until you
            // know the wall in front of you only tolerates 1.
            Text(cam.pivotBudgetIsBinding
                 ? String(format: "%.0f cm off your pivot — this scene allows ~%.1f cm",
                          cam.pivotDriftCM, cam.pivotDriftBudgetCM)
                 : String(format: hard ? "%.0f cm off your pivot — step back to keep seams clean"
                                       : "%.0f cm off your pivot — drift back as you go",
                          cam.pivotDriftCM))
                .font(.caption)
        }
        .foregroundStyle(hard ? Color.red : Color.yellow)
        .animation(.easeOut(duration: 0.2), value: hard)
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
            .accessibilityIdentifier("capture.shutter")

            HStack {
                Button(role: .destructive) { cam.reset() } label: {
                    Image(systemName: "arrow.counterclockwise").font(.title3).frame(width: 30)
                }.buttonStyle(.bordered).tint(.white)
                .accessibilityIdentifier("capture.reset")

                Button { showSettings = true } label: {
                    Image(systemName: "slider.horizontal.3").font(.title3).frame(width: 30)
                }.buttonStyle(.bordered).tint(.white)
                .accessibilityIdentifier("capture.settings")

                Spacer()

                // Hand the captures to the Stitch tab — full editor/save flow lives there.
                Button {
                    // Tear the live camera session DOWN before the stitch begins so its
                    // ~½ GB doesn't stack on top of the stitch and OOM-kill the app.
                    cam.persistSession(); cam.stop()
                    handoff.pendingPlanar = cam.captureMode == .planar
                    handoff.pendingDirections = cam.captureMode == .pivot
                        ? cam.captures.map { PendingCaptureStore.direction(yaw: $0.yaw, pitch: $0.pitch) } : nil
                    // The full measured cameras when ARKit gave them to us — these subsume
                    // the directions above and additionally seed the solve / level the horizon.
                    handoff.pendingCameras = cam.capturedCameras
                    handoff.pendingLayers = cam.capturedExposureLayers
                    handoff.pendingURLs = cam.capturedURLs
                } label: {
                    Label("\(cam.isGuide ? cam.guideCount : cam.captures.count)",
                          systemImage: cam.isGuide ? "checkmark.circle.fill" : "square.grid.3x3.square").font(.headline)
                }
                .buttonStyle(.borderedProminent)
                .disabled(cam.isGuide || cam.captures.count < 2)   // Guide takes no phone frames to stitch
                .accessibilityIdentifier("capture.handoff")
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
                        .accessibilityIdentifier("captureSettings.mode")
                    } footer: {
                        Text(modeFooter).accessibilityIdentifier("captureSettings.modeFooter")
                    }
                    if cam.isGuide {
                        guideConfigSection
                    } else {
                        if !cam.photoResolutions.isEmpty {
                            Picker("Resolution", selection: Binding(
                                get: { cam.selectedResolution ?? cam.photoResolutions[0] },
                                set: { cam.selectResolution($0) })) {
                                ForEach(cam.photoResolutions) { Text($0.label).tag($0) }
                            }
                        }
                        if cam.availableLenses.count > 1 {
                            Picker("Lens", selection: Binding(get: { cam.currentLens },
                                                              set: { cam.selectLens($0) })) {
                                ForEach(cam.availableLenses) { Text($0.rawValue).tag($0) }
                            }.pickerStyle(.segmented)
                        }
                        Toggle("Auto-capture on target", isOn: $cam.autoCapture)
                            .accessibilityIdentifier("captureSettings.autoCapture")
                        Toggle("Lock focus & exposure", isOn: $cam.settingsLocked)
                            .accessibilityIdentifier("captureSettings.lockFocus")
                        Picker("HDR", selection: $cam.hdrMode) {
                            ForEach(HDRBracket.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .accessibilityIdentifier("captureSettings.hdr")
                        Toggle("ProRAW (DNG) frames", isOn: Binding(get: { cam.rawCapture },
                                                                    set: { cam.setRAWCapture($0) }))
                            .accessibilityIdentifier("captureSettings.raw")
                        if cam.rawCapture {
                            Text("True sensor data — ≈75 MB per 48 MP frame (×3 with HDR). Falls back to HEIC on lenses without ProRAW.")
                                .font(.caption2).foregroundStyle(.secondary)
                                .accessibilityIdentifier("captureSettings.rawNote")
                        }
                        Section {
                            Toggle("Auto-save frames to Photos",
                                   isOn: Binding(get: { cam.autoSaveFrames },
                                                 set: { cam.setAutoSaveFrames($0) }))
                                .accessibilityIdentifier("captureSettings.autoSave")
                        } footer: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Saves each unstitched frame to your photo library as you capture it, including every HDR exposure. Uses additional storage.")
                                if let problem = cam.frameAutoSaver.problem {
                                    Text(autoSaveMessage(problem)).foregroundStyle(.orange)
                                        .accessibilityIdentifier("captureSettings.autoSaveProblem")
                                }
                            }
                        }
                    }
                    if !cam.captures.isEmpty {
                        Section("Captured frames (\(cam.captures.count))") {
                            // One Save: the share sheet covers Files, Photos ("Save Images"),
                            // AirDrop, etc. — a separate Photos button was redundant.
                            ShareLink(items: cam.capturedURLs) {
                                Label("Save", systemImage: "square.and.arrow.up")
                            }
                            .accessibilityIdentifier("captureSettings.saveFrames")
                        }
                    }
                }
                .navigationTitle("Capture Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showSettings = false }.accessibilityIdentifier("captureSettings.done")
                    }
                }
            }
            // iPad opens at full height: at half height over the capture screen, quick taps on
            // these switches were sometimes lost.
            .presentationDetents(UIDevice.current.userInterfaceIdiom == .pad ? [.large] : [.medium, .large])
            // Quiet the 60 Hz AR frame handler while the sheet is up so its controls
            // (the mode Picker especially) respond to the first tap.
            .onAppear { cam.settingsOpen = true }
            .onDisappear { cam.settingsOpen = false }
        }
    }

    private func autoSaveMessage(_ problem: FrameAutoSaver.Problem) -> LocalizedStringKey {
        switch problem {
        case .denied: return "Frames aren’t being saved to Photos. Allow access in Settings."
        case .failed: return "A frame couldn’t be saved to Photos yet. Check free storage."
        }
    }

    private var modeFooter: String {
        switch cam.captureMode {
        case .pivot:  return "Pivot in place to build a spherical / 360 panorama."
        case .planar: return "Point at a flat surface (wall, floor, ceiling) and slide the phone across it to build a flat mosaic."
        case .guide:  return "Mount the phone on your camera rig. Set your lens and sensor below — the grid spaces itself to that field of view. Pan/tilt to each dot, fire your camera, then tap the shutter to check it off. The phone takes no photos in this mode."
        }
    }

    /// Pro Rig Guide config: external lens focal length + sensor format → grid spacing.
    @ViewBuilder private var guideConfigSection: some View {
        Section {
            Picker("Rig style", selection: Binding(get: { cam.guidePlanar },
                                                   set: { cam.setGuidePlanar($0) })) {
                Text("Pivot").tag(false)
                Text("Planar").tag(true)
            }.pickerStyle(.segmented)
            .accessibilityIdentifier("captureSettings.rigStyle")
        } footer: {
            Text(cam.guidePlanar
                 ? "Slide the rig along a flat surface (artwork, façade) — cells space to your lens at the anchored distance."
                 : "Pan / tilt in place around the rig's no-parallax point.")
        }
        Section("Lens") {
            Stepper(value: Binding(get: { cam.guideFocalMM },
                                   set: { cam.guideFocalMM = $0; cam.rebuildGuidePlan() }),
                    in: 8...800, step: 1) {
                Text("Focal length: \(Int(cam.guideFocalMM)) mm")
            }
            .accessibilityIdentifier("captureSettings.focal")
            Picker("Sensor", selection: Binding(get: { cam.guideSensor },
                                                set: { cam.guideSensor = $0; cam.rebuildGuidePlan() })) {
                ForEach(SensorFormat.allCases) { Text($0.rawValue).tag($0) }
            }
            .accessibilityIdentifier("captureSettings.sensor")
            if cam.guideSensor == .custom {
                sensorField("Sensor width", value: Binding(get: { cam.guideSensorCustomW },
                                                           set: { cam.guideSensorCustomW = $0; cam.rebuildGuidePlan() }))
                sensorField("Sensor height", value: Binding(get: { cam.guideSensorCustomH },
                                                            set: { cam.guideSensorCustomH = $0; cam.rebuildGuidePlan() }))
            }
            Toggle("Shooting landscape", isOn: Binding(get: { cam.guideLandscape },
                                                       set: { cam.guideLandscape = $0; cam.rebuildGuidePlan() }))
                .accessibilityIdentifier("captureSettings.landscape")
        }
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Frame overlap: \(Int(cam.guideOverlap * 100))%")
                    .accessibilityIdentifier("captureSettings.overlapLabel")
                Slider(value: Binding(get: { cam.guideOverlap },
                                      set: { cam.guideOverlap = $0; cam.rebuildGuidePlan() }),
                       in: 0.1...0.6, step: 0.05)
                    .accessibilityIdentifier("captureSettings.overlap")
            }
        } footer: {
            let fov = cam.guideFOV
            let h = cam.guideLandscape ? fov.h : fov.v
            let v = cam.guideLandscape ? fov.v : fov.h
            Text(String(format: "Each shot covers ≈ %.0f° × %.0f°. Checked off: %d cells.", h, v, cam.guideCount))
                .accessibilityIdentifier("captureSettings.coverage")
        }
    }

    private func sensorField(_ label: String, value: Binding<Double>) -> some View {
        HStack {
            Text(label)
            Spacer()
            TextField("mm", value: value, format: .number)
                .keyboardType(.decimalPad).multilineTextAlignment(.trailing).frame(width: 70)
                .accessibilityIdentifier("captureSettings.\(label)")
            Text("mm").foregroundStyle(.secondary)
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
        // windowScene.interfaceOrientation is deprecated in iOS 26 — read it
        // from the scene's effectiveGeometry instead.
        if let o = view.window?.windowScene?.effectiveGeometry.interfaceOrientation {
            controller.interfaceOrientation = o
        }
    }
}
#endif
