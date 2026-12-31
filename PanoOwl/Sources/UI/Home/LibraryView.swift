import SwiftUI
import Photos
import PanoCore
import UniformTypeIdentifiers

/// Wraps a non-Sendable PlatformImage so it can cross a PhotoKit callback → async
/// boundary under strict concurrency (we never mutate it across threads).
struct SendableImage: @unchecked Sendable, Identifiable {
    let id = UUID()
    let image: PlatformImage
    var url: URL?
}

/// Panorama library: auto-pulls panorama-shaped photos from the user's library
/// (with permission), opens panoramas from the Files app (single images or a whole
/// folder), and routes any of them into the 360 viewer or the editor.
struct LibraryView: View {
    @State private var model = LibraryModel()
    @State private var opened: SendableImage?
    @State private var showFiles = false
    @State private var loading = false

    // Two even, flexible columns with explicit gaps — guarantees the same horizontal
    // spacing as the vertical spacing (the adaptive grid was collapsing the gaps).
    private let columns = [GridItem(.flexible(), spacing: 10),
                           GridItem(.flexible(), spacing: 10)]

    var body: some View {
        NavigationStack {
            ZStack {
                PanoTheme.backgroundGradient.opacity(0.18).ignoresSafeArea()
                content
                if loading { ProgressView().controlSize(.large) }
            }
            .navigationTitle("Pano Owl")
            .toolbar {
                ToolbarItem(placement: .primaryAction) { PlansCornerButton() }
                ToolbarItem(placement: .primaryAction) {
                    Button { presentFiles() } label: { Label("Open from Files", systemImage: "folder") }
                        .accessibilityIdentifier("library.openFiles")
                }
            }
            .task { await model.refresh() }
            .refreshable { await model.refresh() }
            .fileImporter(isPresented: $showFiles,
                          allowedContentTypes: [.image, .folder],
                          allowsMultipleSelection: true) { result in
                Task { await openFromFiles(result) }
            }
            .panoCover(item: $opened) { wrapped in
                PanoWorkbench(initial: wrapped)
            }
        }
    }

    /// Screenshot/demo launches show synthetic panoramas (no Photos access, no PII).
    private var demoMode: Bool {
        let a = ProcessInfo.processInfo.arguments
        return a.contains("-PanoOwlTab") || a.contains("-PanoOwlDemo")
    }

    @ViewBuilder
    private var content: some View {
        if demoMode {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(0..<6, id: \.self) { i in
                        Image(platformImage: DemoPanorama.equirect(width: 512, height: 256))
                            .resizable().aspectRatio(2, contentMode: .fill)
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .hueRotation(.degrees(Double(i) * 47))
                            .accessibilityIdentifier("library.demoTile.\(i)")
                    }
                }
                .padding(10)
            }
            .accessibilityIdentifier("library.demoGrid")
        } else if model.authorized && !model.assetIDs.isEmpty {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(model.assetIDs, id: \.self) { id in
                        AssetThumb(id: id, model: model)
                            .onTapGesture { Task { await openAsset(id) } }
                            .accessibilityAddTraits(.isButton)
                            .accessibilityIdentifier("library.tile.\(id)")
                    }
                }
                .padding(10)
            }
            .accessibilityIdentifier("library.grid")
        } else {
            ContentUnavailableView {
                Label("Your Panoramas", systemImage: "photo.stack")
            } description: {
                Text(model.authorized
                     ? "No panoramas found in your photo library yet. Stitch one, or open a panorama from Files."
                     : "Allow photo access to see your panoramas here, or open one from the Files app.")
            } actions: {
                if !model.authorized {
                    Button("Allow Photo Access") { Task { await model.refresh() } }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("library.allowPhotos")
                }
                Button { presentFiles() } label: { Label("Open from Files", systemImage: "folder") }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("library.emptyOpenFiles")
            }
        }
    }

    /// Open from Files. UI-test launches skip the out-of-process document picker and
    /// "pick" a fixture folder instead, through the same import path.
    private func presentFiles() {
        #if DEBUG
        if UITestMode.isActive {
            Task { await openFromFiles(.success([UITestMode.libraryFolder()])) }
            return
        }
        #endif
        showFiles = true
    }

    private func openAsset(_ id: String) async {
        loading = true; defer { loading = false }
        if let img = await model.fullImage(id) { opened = SendableImage(image: img, url: nil) }
    }

    private func openFromFiles(_ result: Result<[URL], Error>) async {
        loading = true; defer { loading = false }
        guard let urls = try? result.get() else { return }
        var first: SendableImage?
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            for file in Self.imageFiles(in: url) {
                if first == nil, let img = PlatformImage.downsampled(contentsOf: file, maxPixel: 6000) {
                    first = SendableImage(image: img, url: file)
                }
            }
        }
        if let first { opened = first }
    }

    /// Expand a folder selection into its image files; pass a single image through.
    nonisolated static func imageFiles(in url: URL) -> [URL] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return [] }
        if !isDir.boolValue { return [url] }
        let exts: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff"]
        let items = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        return items.filter { exts.contains($0.pathExtension.lowercased()) }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

// MARK: - Photos fetch model

@MainActor
@Observable
final class LibraryModel {
    var authorized = false
    private(set) var assetIDs: [String] = []
    private var assets: [String: PHAsset] = [:]
    private let manager = PHCachingImageManager()

    func refresh() async {
        // Screenshot/demo launches (-PanoOwlTab / -PanoOwlDemo) must never trigger the
        // system Photos permission sheet — it covers the entire App Store screenshot.
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-PanoOwlTab") || args.contains("-PanoOwlDemo") {
            authorized = true; assetIDs = []; return
        }
        #if DEBUG
        // Unit tests run inside the app: a Photos sheet raised there stays on screen after the run and
        // covers whatever the next test clicks.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            authorized = false; assetIDs = []; return
        }
        // UI tests: a fixed fake library, and never the system permission sheet.
        if UITestMode.isActive {
            authorized = !UITestMode.has(.photosDenied)
            assetIDs = authorized && !UITestMode.has(.photosEmpty) ? UITestMode.libraryIDs : []
            return
        }
        #endif
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        authorized = (status == .authorized || status == .limited)
        guard authorized else { assetIDs = []; return }

        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        let result = PHAsset.fetchAssets(with: opts)

        var ids: [String] = []; var map: [String: PHAsset] = [:]
        var scanned = 0
        result.enumerateObjects { asset, _, stop in
            scanned += 1
            // Panorama-shaped: very wide aspect, OR tagged as a captured panorama.
            let wide = asset.pixelHeight > 0 && Double(asset.pixelWidth) >= 2.0 * Double(asset.pixelHeight)
            let tagged = asset.mediaSubtypes.contains(.photoPanorama)
            if wide || tagged {
                ids.append(asset.localIdentifier); map[asset.localIdentifier] = asset
            }
            if ids.count >= 80 || scanned >= 4000 { stop.pointee = true }
        }
        assets = map; assetIDs = ids
    }

    func thumbnail(_ id: String, side: CGFloat) async -> PlatformImage? {
        #if DEBUG
        if UITestMode.isActive { return UITestMode.libraryImage(id) }
        #endif
        guard let asset = assets[id] else { return nil }
        let opts = PHImageRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .fast
        let target = CGSize(width: side * 2, height: side * 2)
        return await withCheckedContinuation { (cont: CheckedContinuation<PlatformImage?, Never>) in
            manager.requestImage(for: asset, targetSize: target, contentMode: .aspectFill, options: opts) { img, _ in
                cont.resume(returning: SendableImage(image: img ?? PlatformImage()).image)
            }
        }
    }

    /// Full (bounded) image for viewing/editing. Decodes the asset's data to ≤6000px
    /// so a large panorama doesn't exhaust memory.
    func fullImage(_ id: String) async -> PlatformImage? {
        #if DEBUG
        if UITestMode.isActive { return UITestMode.libraryImage(id) }
        #endif
        guard let asset = assets[id] else { return nil }
        let opts = PHImageRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.deliveryMode = .highQualityFormat
        opts.isSynchronous = false
        let data: Data? = await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
            manager.requestImageDataAndOrientation(for: asset, options: opts) { data, _, _, _ in
                cont.resume(returning: data)
            }
        }
        guard let data else { return nil }
        return PlatformImage.downsampled(data: data, maxPixel: 6000)
    }
}

// MARK: - Grid cell

private struct AssetThumb: View {
    let id: String
    let model: LibraryModel
    @State private var image: PlatformImage?

    var body: some View {
        // A uniform 4:3 cell: the background defines the cell size from the column
        // width; the thumbnail fills it and is clipped to the rounded rect. Every cell
        // is the same shape with the same insets, so the grid spacing is even.
        RoundedRectangle(cornerRadius: 10)
            .fill(.ultraThinMaterial)
            .aspectRatio(4.0 / 3.0, contentMode: .fit)
            .overlay {
                if let image {
                    Image(platformImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "photo.stack").foregroundStyle(.secondary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
            .task(id: id) { image = await model.thumbnail(id, side: 300) }
    }
}

// MARK: - View + edit workbench

/// Opens a panorama for look-around (360 if it's equirectangular-shaped) and
/// editing (straighten · distort · perspective · crop), then save to Files/Photos.
private struct PanoWorkbench: View {
    @State private var current: PlatformImage
    @Environment(\.dismiss) private var dismiss
    @State private var showEdit = false
    @State private var show360 = false
    @State private var saved = false
    @State private var exportURL: URL?

    init(initial: SendableImage) {
        _current = State(initialValue: initial.image)
    }

    private var looksSpherical: Bool {
        let s = current.pixelSize
        return s.height > 0 && abs(s.width / s.height - 2) < 0.25
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZoomableImageView(image: current)
                    .accessibilityIdentifier("workbench.image")
                HStack {
                    Button { showEdit = true } label: {
                        Label("Edit", systemImage: "slider.horizontal.3").frame(maxWidth: .infinity).padding(.vertical, 6)
                    }.buttonStyle(.bordered)
                    .accessibilityIdentifier("workbench.edit")
                    if looksSpherical {
                        Button { show360 = true } label: {
                            Label("360", systemImage: "rotate.3d").frame(maxWidth: .infinity).padding(.vertical, 6)
                        }.buttonStyle(.bordered)
                        .accessibilityIdentifier("workbench.360")
                    }
                }.padding(.horizontal)
                HStack {
                    Button { Task { await saveToPhotos() } } label: {
                        Label(saved ? "Saved" : "Save to Photos", systemImage: saved ? "checkmark.circle.fill" : "square.and.arrow.down")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }.buttonStyle(.borderedProminent).disabled(saved)
                    .accessibilityIdentifier("workbench.savePhotos")
                    if let url = exportURL {
                        ShareLink(item: url) {
                            Label("Save to Files", systemImage: "folder.badge.plus").frame(maxWidth: .infinity).padding(.vertical, 6)
                        }.buttonStyle(.bordered)
                        .accessibilityIdentifier("workbench.saveFiles")
                    }
                }.padding([.horizontal, .bottom])
            }
            .background(Color.black)
            // Encode the export once per image, not on every body pass — a 4096×2048
            // PNG encode per redraw stalled the sheet and left a temp file each time.
            // (Re-runs on reappear too, e.g. back from Edit; the old file is replaced.)
            .task(id: ObjectIdentifier(current)) { refreshExport() }
            .navigationTitle("Panorama")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("workbench.done")
                }
            }
            .panoCover(isPresented: $showEdit) {
                // No `fullResURL` here: the library edits the image it already holds, so
                // `Applied.image` IS the whole result rather than a preview of a file.
                CorrectionView(image: current, isSpherical: looksSpherical) { edited in
                    current = edited.image
                    saved = false
                }
            }
            .panoCover(isPresented: $show360) {
                NavigationStack { Pano360View(image: current, title: "Panorama") }
            }
        }
        .preferredColorScheme(.dark)
    }

    /// Persist the current image to a temp PNG for Files/Photos export — GPano-tagged
    /// when it's 2:1 (see `PanoramaPlacement.isFullSphereAspect`), so Photos and Vision
    /// Pro open it as a 360.
    private func refreshExport() {
        if let old = exportURL { try? FileManager.default.removeItem(at: old) }
        exportURL = PanoramaPlacement.libraryExportPNG(current)
    }

    private func saveToPhotos() async {
        #if DEBUG
        // UI tests never touch the real library — the save is recorded, not written.
        if UITestMode.isActive {
            if exportURL == nil { refreshExport() }
            UITestMode.recordPhotosSave(); saved = true; return
        }
        #endif
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        if exportURL == nil { refreshExport() }
        guard status == .authorized || status == .limited, let url = exportURL else { return }
        try? await addToPhotoLibrary([url])   // nonisolated — avoids the main-actor trap
        saved = true
    }
}

#Preview {
    LibraryView().preferredColorScheme(.dark)
}
