import SwiftUI
import PhotosUI
import PanoCore

/// Pick photos → choose projection/geometry → stitch → preview + save.
struct StitchView: View {
    @Environment(\.panoEngine) private var engine
    @State private var model = StitchModel()
    @State private var show360 = false
    @State private var showAdjust = false
    @State private var videoItem: PhotosPickerItem?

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
            .toolbar {
                if model.resultImage != nil || !model.pickerItems.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button("New") { model.reset() }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .done:
            resultView
        case .stitching(let stage, let fraction):
            progressView(stage: stage, fraction: fraction)
        case .preparing:
            progressView(stage: "Preparing frames", fraction: 0.02)
        case .failed(let message):
            failureView(message)
        case .idle:
            setupView
        }
    }

    // MARK: - Setup

    private var setupView: some View {
        ScrollView {
            VStack(spacing: 24) {
                // 1. Choose projection + options FIRST — media (especially video) is
                //    processed as soon as it's picked, so settings come before it.
                Text("1. Choose projection & options")
                    .font(.subheadline.bold()).frame(maxWidth: .infinity, alignment: .leading)
                projectionControls

                // 2. Then select the source media.
                Text("2. Select source media")
                    .font(.subheadline.bold()).frame(maxWidth: .infinity, alignment: .leading)

                PhotosPicker(selection: $model.pickerItems,
                             maxSelectionCount: 100,
                             selectionBehavior: .ordered,
                             matching: .images) {
                    Label(model.pickerItems.isEmpty ? "Select Photos" : "\(model.pickerItems.count) Photos Selected",
                          systemImage: "photo.on.rectangle.angled")
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                }

                PhotosPicker(selection: $videoItem, matching: .videos) {
                    Label("From Video", systemImage: "video.badge.plus")
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
                .onChange(of: videoItem) { _, item in
                    guard let item else { return }
                    Task {
                        if let movie = try? await item.loadTransferable(type: Movie.self) {
                            await model.stitchFromVideo(movie.url, using: engine)
                        }
                        videoItem = nil
                    }
                }

                Button {
                    Task { await model.stitch(using: engine) }
                } label: {
                    Label("Stitch Panorama", systemImage: "square.grid.3x3.square")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canStitch)

                Button {
                    Task { await model.fuseExposures(using: engine) }
                } label: {
                    Label("Fuse Exposures (HDR)", systemImage: "camera.aperture")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .disabled(!model.canStitch)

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
    }

    private var projectionControls: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading) {
                Text("Projection").font(.subheadline.bold())
                Picker("Projection", selection: $model.options.projection) {
                    ForEach(PanoProjection.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }.pickerStyle(.segmented)
            }
            VStack(alignment: .leading) {
                Text("Capture Type").font(.subheadline.bold())
                Picker("Capture", selection: $model.options.geometry) {
                    ForEach(CaptureGeometry.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }.pickerStyle(.segmented)
            }
            Toggle("Auto-crop edges", isOn: $model.options.autoCrop)
            Toggle("Reduce ghosting (moving objects)", isOn: $model.options.deghost)
            Toggle("Detect multiple panoramas", isOn: $model.options.detectMultiplePanoramas)
        }
        .padding()
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - Progress / result / failure

    private func progressView(stage: String, fraction: Double) -> some View {
        VStack(spacing: 18) {
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .frame(maxWidth: 260)
            Text(stage.capitalized).foregroundStyle(.secondary)
        }
        .padding()
    }

    private var resultView: some View {
        VStack(spacing: 0) {
            if let image = model.resultImage {
                ScrollView([.horizontal, .vertical]) {
                    Image(platformImage: image)
                        .resizable().scaledToFit()
                        .frame(minWidth: 320)
                }
            }
            VStack(spacing: 12) {
                Text("\(Int(model.resultSize.width)) × \(Int(model.resultSize.height)) px"
                     + (model.extraResultURLs.isEmpty ? "" : " · +\(model.extraResultURLs.count) more panoramas"))
                    .font(.footnote).foregroundStyle(.secondary)

                // Re-project the SAME frames if the wrong projection was chosen.
                if model.canReproject {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Projection").font(.caption).foregroundStyle(.secondary)
                        Picker("Projection", selection: Binding(
                            get: { model.options.projection },
                            set: { proj in Task { await model.reproject(to: proj, using: engine) } })) {
                            ForEach(PanoProjection.allCases, id: \.self) { Text($0.displayName).tag($0) }
                        }.pickerStyle(.segmented)
                    }
                }

                Button { showAdjust = true } label: {
                    Label("Adjust (straighten · distort · perspective · crop)", systemImage: "slider.horizontal.3")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                HStack {
                    Button {
                        Task { await model.saveToPhotos() }
                    } label: {
                        Label(model.didSave ? "Saved" : "Save to Photos",
                              systemImage: model.didSave ? "checkmark.circle.fill" : "square.and.arrow.down")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.didSave)

                    if let url = model.resultURL {
                        ShareLink(item: url) {
                            Label("Save to Files", systemImage: "folder.badge.plus")
                                .frame(maxWidth: .infinity).padding(.vertical, 6)
                        }
                        .buttonStyle(.bordered)
                    }
                }

                // A 360 sphere viewer only makes sense for an equirectangular result.
                if model.options.projection == .spherical, model.resultImage != nil {
                    Button { show360 = true } label: {
                        Label("View in 360", systemImage: "rotate.3d")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding()
            .background(.ultraThinMaterial)
        }
        .panoCover(isPresented: $show360) {
            if let img = model.resultImage {
                NavigationStack { Pano360View(image: img, title: "Panorama") }
            }
        }
        .panoCover(isPresented: $showAdjust) {
            if let img = model.resultImage {
                CorrectionView(image: img) { corrected in model.applyCorrected(corrected) }
            }
        }
    }

    private func failureView(_ message: String) -> some View {
        ContentUnavailableView {
            Label("Couldn't Stitch", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Try Again") { model.reset() }.buttonStyle(.borderedProminent)
        }
    }
}

#Preview {
    StitchView().preferredColorScheme(.dark)
}
