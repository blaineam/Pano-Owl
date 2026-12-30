import SwiftUI
import MillerKit
import PhotosUI
import UniformTypeIdentifiers
import PanoCore

/// Pick photos → choose projection/geometry → stitch → preview + save.
struct StitchView: View {
    @EnvironmentObject private var rating: RatingManager
    @Environment(\.panoEngine) private var engine
    @Environment(CaptureHandoff.self) private var handoff
    @State private var model = StitchModel()
    @State private var show360 = false
    @State private var showAdjust = false
    @State private var showFiles = false
    @State private var videoItem: PhotosPickerItem?
    @State private var pendingCount = 0   // recoverable frames from an interrupted capture
    @State private var gate = PanoGate.shared
    @State private var showPlans = false

    /// A picked video copied to a temp file the extractor can read.
    private struct Movie: Transferable {
        let url: URL
        static var transferRepresentation: some TransferRepresentation {
            FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
                let copy = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString + ".mov")
                try? FileManager.default.removeItem(at: copy)
                try FileManager.default.copyItem(at: received.file, to: copy)
                return Movie(url: copy)
            }
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                PanoTheme.backgroundGradient.opacity(0.18).ignoresSafeArea()
                content
            }
            .navigationTitle("Stitch")
            // Only on a finished stitch — .failed and .cancelled must never ask.
            .requestReviewAfterSuccess(rating, when: didFinishStitch && PlansOffer.center.mayAskForReview)
            .onChange(of: didFinishStitch) { _, finished in
                if finished {
                    PlansOffer.center.finishedSomething()
                } else if model.phase == .idle {
                    PlansOffer.center.calmMoment()   // "New": the panorama was put away
                }
            }
            .keepAwake(model.isBusy)
            // Consume a capture hand-off both on change AND on appear — the change can
            // land while the Stitch tab is offscreen (so its onChange never fires).
            .onChange(of: handoff.pendingURLs) { _, _ in consumeHandoff() }
            .onAppear { consumeHandoff() }
            #if DEBUG
            .task { model.seedForUITest() }
            #endif
            .toolbar {
                if model.resultImage != nil || !model.pickerItems.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button("New") { model.reset() }
                            .accessibilityIdentifier("stitch.new")
                    }
                }
            }
        }
    }

    /// Start stitching frames handed over from the Capture tab (once).
    private func consumeHandoff() {
        guard let urls = handoff.pendingURLs, !model.isBusy else { return }
        let dirs = handoff.pendingDirections, planar = handoff.pendingPlanar, layers = handoff.pendingLayers
        let cams = handoff.pendingCameras
        handoff.pendingURLs = nil; handoff.pendingDirections = nil; handoff.pendingPlanar = false
        handoff.pendingLayers = nil; handoff.pendingCameras = nil
        model.stitchTask = Task {
            await model.stitchFromCaptured(urls, directions: dirs, cameras: cams, planar: planar,
                                           exposureLayers: layers, using: engine)
        }
    }

    /// True only in the finished state — .failed and .cancelled deliberately
    /// don't count, and never trigger the ask.
    private var didFinishStitch: Bool {
        if case .done = model.phase { return true }
        return false
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .done:
            resultView
                .onAppear { rating.recordSignificantAction() }
        case .stitching(let stage, let fraction):
            progressView(stage: stage, fraction: fraction)
        case .preparing:
            progressView(stage: "Preparing frames", fraction: 0.02)
        case .failed(let message):
            failureView(message)
        case .cancelled:
            cancelledView
        case .locked:
            lockedView
        case .idle:
            setupView
        }
    }

    private var cancelledView: some View {
        ContentUnavailableView {
            Label("Stitch Cancelled", systemImage: "xmark.circle")
        } description: {
            Text("The stitch was aborted. Retry with the same frames, or start over.")
        } actions: {
            if model.canReproject {
                Button { model.retry(using: engine) } label: {
                    Label("Retry Stitch", systemImage: "arrow.clockwise")
                }.buttonStyle(.borderedProminent)
                .accessibilityIdentifier("stitch.retry")
            }
            Button("Start Over") { model.reset() }.buttonStyle(.bordered)
                .accessibilityIdentifier("stitch.startOver")
        }
    }

    /// The month's free panorama went to another set. Nothing was stitched and nothing is lost: a
    /// plan picks up with these same frames.
    private var lockedView: some View {
        ContentUnavailableView {
            Label("Free Panorama Used", systemImage: "calendar")
        } description: {
            VStack(spacing: 8) {
                Text(PanoGate.usedText()).accessibilityIdentifier("stitch.locked.message")
                Text("Your photos are untouched. With a plan you can stitch them right now.")
                Text("Bought Pano Owl before it was free? Open the plans and tap Restore purchases.")
                    .font(.caption)
            }
        } actions: {
            if gate.isPro {
                Button { model.stitchLocked(using: engine) } label: {
                    Label("Stitch Panorama", systemImage: "square.grid.3x3.square")
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("stitch.locked.go")
            } else {
                Button("See Plans") { showPlans = true }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("stitch.locked.plans")
            }
            Button("Back") { model.reset() }.buttonStyle(.bordered)
                .accessibilityIdentifier("stitch.locked.back")
        }
        .sheet(isPresented: $showPlans, onDismiss: {
            // Bought from here: carry on without another tap.
            if gate.isPro { model.stitchLocked(using: engine) }
        }) { PanoPlansSheet() }
    }

    // MARK: - Setup

    private var setupView: some View {
        ScrollView {
            VStack(spacing: 24) {
                FreePlanCard()
                if pendingCount >= 2 { resumeCard }

                // 1. Choose projection + options FIRST — media (especially video) is
                //    processed as soon as it's picked, so settings come before it.
                Text("1. Choose projection & options")
                    .font(.subheadline.bold()).frame(maxWidth: .infinity, alignment: .leading)
                projectionControls

                // 2. Then select the source media.
                Text("2. Select source media")
                    .font(.subheadline.bold()).frame(maxWidth: .infinity, alignment: .leading)

                let selectedCount = model.pickerItems.count
                PhotosPicker(selection: $model.pickerItems,
                             maxSelectionCount: 100,
                             selectionBehavior: .ordered,
                             matching: .images) {
                    Label(selectedCount == 0 ? "Select Photos" : "\(selectedCount) Photos Selected",
                          systemImage: "photo.on.rectangle.angled")
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
                .accessibilityIdentifier("stitch.selectPhotos")

                PhotosPicker(selection: $videoItem, matching: .videos) {
                    Label("From Video", systemImage: "video.badge.plus")
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
                .accessibilityIdentifier("stitch.fromVideo")
                .onChange(of: videoItem) { _, item in
                    guard let item else { return }
                    model.beginVideoImport()   // show the loader NOW — the copy below can take seconds
                    model.stitchTask = Task {
                        if let movie = try? await item.loadTransferable(type: Movie.self) {
                            await model.stitchFromVideo(movie.url, using: engine)
                        } else {
                            model.fail("Couldn't read that video file.")
                        }
                        videoItem = nil
                    }
                }

                // Import photos OR a video from the Files app (iCloud Drive, etc.) —
                // not everything lives in the Photos library.
                Button { presentFiles() } label: {
                    Label("From Files", systemImage: "folder")
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
                .accessibilityIdentifier("stitch.fromFiles")
                .fileImporter(isPresented: $showFiles,
                              allowedContentTypes: [.image, .movie],
                              allowsMultipleSelection: true) { result in
                    if case .success(let urls) = result, !urls.isEmpty {
                        model.stitchTask = Task { await model.stitchFromFiles(urls, using: engine) }
                    }
                }

                Button {
                    model.stitchTask = Task { await model.stitch(using: engine) }
                } label: {
                    Label("Stitch Panorama", systemImage: "square.grid.3x3.square")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canStitch)
                .accessibilityIdentifier("stitch.go")

                Button {
                    model.stitchTask = Task { await model.fuseExposures(using: engine) }
                } label: {
                    Label("Fuse Exposures (HDR)", systemImage: "camera.aperture")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .disabled(!model.canStitch)
                .accessibilityIdentifier("stitch.fuse")

                if model.pickerItems.count == 1 {
                    Text("Select at least two overlapping photos.")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                if !engine.isEngineOnline {
                    Label("Stitching engine offline in this build.", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.orange)
                }
            }
            .padding()
        }
        .onAppear { pendingCount = PendingCaptureStore.count }
    }

    /// From Files. UI-test launches skip the out-of-process document picker and hand
    /// generated, overlapping fixture frames to the same import path.
    private func presentFiles() {
        #if DEBUG
        if UITestMode.isActive {
            let urls = UITestMode.frameURLs()
            model.stitchTask = Task { await model.stitchFromFiles(urls, using: engine) }
            return
        }
        #endif
        showFiles = true
    }

    /// Recovery for an interrupted capture — its frames are saved durably.
    private var resumeCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Resume last capture", systemImage: "arrow.uturn.backward.circle")
                .font(.headline)
            Text("\(pendingCount) captured frames from an interrupted session were saved.")
                .font(.footnote).foregroundStyle(.secondary)
                .accessibilityIdentifier("stitch.resume.count")
            HStack {
                Button {
                    let urls = PendingCaptureStore.urls(), dirs = PendingCaptureStore.directions()
                    let layers = PendingCaptureStore.exposureLayers()
                    let cams = PendingCaptureStore.cameras()
                    model.stitchTask = Task {
                        await model.stitchFromCaptured(urls, directions: dirs, cameras: cams,
                                                       exposureLayers: layers, using: engine)
                    }
                } label: {
                    Label("Stitch \(pendingCount) Frames", systemImage: "square.grid.3x3.square")
                        .frame(maxWidth: .infinity).padding(.vertical, 4)
                }.buttonStyle(.borderedProminent)
                .accessibilityIdentifier("stitch.resume.go")
                Button(role: .destructive) {
                    PendingCaptureStore.clear(); pendingCount = 0
                } label: { Label("Discard", systemImage: "trash").padding(.vertical, 4) }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("stitch.resume.discard")
            }
        }
        .padding()
        .background(PanoTheme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
    }

    private var projectionControls: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading) {
                Text("Projection").font(.subheadline.bold())
                Picker("Projection", selection: $model.options.projection) {
                    ForEach(PanoProjection.allCases, id: \.self) { Text($0.localizedName).tag($0) }
                }.pickerStyle(.segmented)
                .accessibilityIdentifier("stitch.projection")
                Text("Planar = flat mosaic · Cylindrical = wide pan · Spherical = 360.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            // Projection is the surface the result is painted onto. This is the
            // other thing entirely: how the camera moved while the frames were
            // taken. The engine works it out from the frames and is right often
            // enough that "Automatic" is the answer nobody should have to leave —
            // but it is inferred, and a flat subject shot as a scan is exactly
            // where an inference can go wrong quietly, so the answer is sayable.
            VStack(alignment: .leading) {
                Text("How it was shot").font(.subheadline.bold())
                Picker("How it was shot", selection: $model.geometryChoice) {
                    ForEach(StitchModel.GeometryChoice.allCases) { Text($0.label).tag($0) }
                }.pickerStyle(.segmented)
                .accessibilityIdentifier("stitch.geometry")
                Text(geometryHint).font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("stitch.geometryHint")
            }
            Toggle("Auto-crop edges", isOn: $model.options.autoCrop)
                .accessibilityIdentifier("stitch.autoCrop")
            Toggle("Reduce ghosting (moving objects)", isOn: $model.options.deghost)
                .accessibilityIdentifier("stitch.deghost")
            Toggle("Detect multiple panoramas", isOn: $model.options.detectMultiplePanoramas)
                .accessibilityIdentifier("stitch.multi")
        }
        .padding()
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var geometryHint: String {
        switch model.geometryChoice {
        case .automatic:
            return String(localized: "Worked out from the frames. Override it if a flat subject comes out doubled.")
        case .rotational:
            return String(localized: "Pivot = you turned on the spot. Most pans, and every handheld sweep.")
        case .planar:
            return String(localized: "Flat scan = you slid the camera across a flat thing — a page, a wall, sheet music.")
        }
    }

    /// Human-readable pixel count: megapixels, or gigapixels past 1000 MP.
    static func megapixels(_ size: CGSize) -> String {
        let mp = size.width * size.height / 1_000_000
        return mp >= 1000 ? String(format: "%.2f GP", mp / 1000) : String(format: "%.1f MP", mp)
    }

    // MARK: - Progress / result / failure

    private func progressView(stage: String, fraction: Double) -> some View {
        // Owl + progress + caption flow in a VStack (no overlay → nothing to collide with in
        // landscape); Abort sits in the top-trailing corner, clear of the centred content.
        ZStack(alignment: .topTrailing) {
            VStack(spacing: 12) {
                OwlProgressView(fraction: fraction, stage: stage)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Text("A large panorama can take a few minutes — take a break,\nPano Owl’s doing the heavy lifting.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 16)
            }
            Button(role: .destructive) { model.cancelStitch() } label: {
                Label("Abort", systemImage: "xmark.circle.fill")
                    .padding(.vertical, 8).padding(.horizontal, 14)
            }
            .buttonStyle(.borderedProminent).tint(.red)
            .accessibilityIdentifier("stitch.abort")
            .padding(.top, 8).padding(.trailing, 16)
        }
    }

    private var resultView: some View {
        VStack(spacing: 0) {
            if let image = model.resultImage {
                ZoomableImageView(image: image)
            }
            VStack(spacing: 12) {
                Text("\(Int(model.resultSize.width)) × \(Int(model.resultSize.height)) px · \(Self.megapixels(model.resultSize))"
                     + (model.extraResultURLs.isEmpty ? "" : " · +\(model.extraResultURLs.count) more panoramas"))
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("stitch.result.size")

                // Measured quality. `.excellent`/`.good` show NOTHING — the whole point of
                // the gate is that a warning still means something when it appears.
                switch model.qualityVerdict {
                case .silent:
                    EmptyView()
                case .unknown:
                    Text(StitchQualityCopy.unknownQualityNote)
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("stitch.unknownQuality")
                case .warn:
                    if let q = model.quality {
                        StitchQualityBanner(quality: q) { model.showQualityReport = true }
                            .accessibilityIdentifier("stitch.qualityBanner")
                    }
                }

                // Re-project / re-stitch the SAME frames from the result screen.
                if model.canReproject {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Projection").font(.caption).foregroundStyle(.secondary)
                        Picker("Projection", selection: Binding(
                            get: { model.options.projection },
                            set: { proj in model.stitchTask = Task { await model.reproject(to: proj, using: engine) } })) {
                            ForEach(PanoProjection.allCases, id: \.self) { Text($0.localizedName).tag($0) }
                        }.pickerStyle(.segmented)
                        .accessibilityIdentifier("stitch.result.projection")
                        Toggle("Reduce ghosting (moving objects)", isOn: Binding(
                            get: { model.options.deghost },
                            set: { on in model.stitchTask = Task { await model.setDeghost(on, using: engine) } }))
                            .font(.caption)
                            .accessibilityIdentifier("stitch.result.deghost")
                    }
                }

                // An edit that could not be applied at full resolution says so here as
                // well as in the editor. Losing pixels is allowed to happen; losing them
                // silently is not.
                if let notice = model.editResolutionNotice {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.yellow).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Edited at reduced resolution").font(.footnote.weight(.semibold))
                            Text(notice).font(.caption).foregroundStyle(.secondary)
                            if model.canRevert {
                                Text("Revert restores the original panorama.")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Edited at reduced resolution. \(notice)")
                    .accessibilityIdentifier("stitch.editNotice")
                }

                fullSizeRow

                // (Rotation lives in Adjust — the result screen stays decluttered.)
                HStack {
                    Button { showAdjust = true } label: {
                        Label("Adjust", systemImage: "slider.horizontal.3").frame(maxWidth: .infinity).padding(.vertical, 6)
                    }.buttonStyle(.bordered)
                    .accessibilityIdentifier("stitch.adjust")
                    if model.canRevert {
                        Button { model.revertToOriginal() } label: {
                            Label("Revert", systemImage: "arrow.uturn.backward").frame(maxWidth: .infinity).padding(.vertical, 6)
                        }.buttonStyle(.bordered).tint(.orange)
                        .accessibilityIdentifier("stitch.revert")
                    }
                }
                if model.needsKeep {
                    keepControls
                } else {
                    saveControls
                }

                // A 360 sphere viewer only makes sense for a (near-)full equirectangular
                // pano — i.e. ~2:1. A partial spherical band isn't a 360.
                if model.options.projection == .spherical, model.resultImage != nil,
                   model.resultSize.height > 0, abs(model.resultSize.width / model.resultSize.height - 2) < 0.4 {
                    Button { show360 = true } label: {
                        Label("View in 360", systemImage: "rotate.3d")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("stitch.view360")
                }
            }
            .padding()
            .background(.ultraThinMaterial)
        }
        .panoCover(isPresented: $show360) {
            // Place a PARTIAL band onto the full sphere from its GPano metadata — wrapping
            // the band around the whole sphere stretches e.g. a 120° sweep across 360°.
            if let url = model.resultURL, let placed = PanoramaPlacement.viewerImage(for: url) {
                NavigationStack { Pano360View(image: placed, title: "Panorama") }
            } else if let img = model.resultImage {
                NavigationStack { Pano360View(image: img, title: "Panorama") }
            }
        }
        .sheet(isPresented: $model.showQualityReport) {
            if let q = model.quality {
                StitchQualityReportView(
                    quality: q,
                    canRestitchWithoutDroppedFrames: model.canRestitchWithoutDroppedFrames,
                    onKeep: { model.qualityAcknowledged = true },
                    onRestitchPlacedOnly: {
                        model.stitchTask = Task { await model.restitchWithPlacedFramesOnly(using: engine) }
                    },
                    onRetake: {
                        model.reset()
                        handoff.requestRetake = true   // RootView swings back to Capture (iOS)
                    })
            }
        }
        .panoCover(isPresented: $showAdjust) {
            if let img = model.resultImage {
                CorrectionView(image: img, fullResURL: model.resultURL,
                               isSpherical: model.options.projection == .spherical) { corrected in
                    model.applyCorrected(corrected)
                }
            }
        }
    }

    private var saveControls: some View {
        HStack {
            Button {
                // A fair/poor stitch is never saved out from under the user: the
                // report comes first, with real choices, and only "Keep it anyway"
                // lets the write through.
                if model.needsQualityGate { model.showQualityReport = true }
                else { Task { await model.saveToPhotos() } }
            } label: {
                Label(model.didSave ? "Saved ✓" : "Save to Photos",
                      systemImage: model.didSave ? "checkmark.circle.fill" : "square.and.arrow.down")
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)   // re-saveable: not disabled after a save
            .accessibilityIdentifier("stitch.savePhotos")

            if let url = model.resultURL {
                // ShareLink can't intercept its own tap, so an unacknowledged
                // warning swaps it for a button that opens the report instead.
                if model.needsQualityGate {
                    Button { model.showQualityReport = true } label: {
                        Label("Save to Files", systemImage: "folder.badge.plus")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("stitch.saveFiles.gated")
                } else {
                    ShareLink(item: url) {
                        Label("Save to Files", systemImage: "folder.badge.plus")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("stitch.saveFiles")
                }
            }
        }
    }

    /// In place of Save and Share while this panorama would use up the free one: say so before it
    /// does, once, instead of letting a save spend it.
    private var keepControls: some View {
        VStack(spacing: 8) {
            Text("Keeping this uses your free panorama for \(PanoPlan.monthText()). You can adjust, redo and save it as often as you like until the month ends.")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("stitch.keep.note")
            HStack {
                Button {
                    // False with no quality report up means Shortcuts used the free one meanwhile.
                    if !model.keep(), !model.showQualityReport { showPlans = true }
                } label: {
                    Label("Keep This Panorama", systemImage: "checkmark.circle")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("stitch.keep")
                Button { showPlans = true } label: {
                    Text("See Plans").padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("stitch.keep.plans")
            }
        }
        .sheet(isPresented: $showPlans) { PanoPlansSheet() }
    }

    /// Only for a panorama the free limit made smaller: its real size, or the button that renders
    /// it once a plan is active.
    @ViewBuilder
    private var fullSizeRow: some View {
        if let full = model.fullResultSize {
            if model.canRenderFullSize {
                Button {
                    model.stitchTask = Task { await model.renderFullSize(using: engine) }
                } label: {
                    Label("Render at Full Size (\(Self.megapixels(full)))",
                          systemImage: "arrow.up.left.and.arrow.down.right")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("stitch.fullSize")
            } else {
                Text("Free size. The full panorama is \(Self.megapixels(full)).")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("stitch.reducedNote")
            }
        }
    }

    private func failureView(_ message: String) -> some View {
        ContentUnavailableView {
            Label("Couldn't Stitch", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message).accessibilityIdentifier("stitch.failed.message")
        } actions: {
            Button("Try Again") { model.reset() }.buttonStyle(.borderedProminent)
                .accessibilityIdentifier("stitch.tryAgain")
        }
    }
}

extension PanoProjection {
    /// The projection's name in the reader's language.
    ///
    /// `displayName` lives in PanoKit, which has no string catalog and returns
    /// plain English — `Text(String)` renders a String verbatim, so the segmented
    /// control said "Planar / Cylindrical / Spherical" on a Chinese iPhone, right
    /// above a translated picker. Written as literals here so Xcode extracts them.
    var localizedName: String {
        switch self {
        case .planar:      return String(localized: "Planar")
        case .cylindrical: return String(localized: "Cylindrical")
        case .spherical:   return String(localized: "Spherical")
        }
    }
}

#Preview {
    StitchView().environment(CaptureHandoff()).preferredColorScheme(.dark)
}
