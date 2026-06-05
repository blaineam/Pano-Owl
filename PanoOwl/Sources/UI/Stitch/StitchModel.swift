import SwiftUI
import PhotosUI
import PanoCore

/// Drives the Stitch screen: collect picked photos → run the engine → show the
/// panorama → save to Photos. `@MainActor` so all UI state stays on the main actor.
@MainActor
@Observable
final class StitchModel {

    enum Phase: Equatable {
        case idle
        case preparing
        case stitching(stage: String, fraction: Double)
        case done
        case failed(String)
    }

    var phase: Phase = .idle
    var options = StitchOptions(projection: .spherical, geometry: .rotational)
    var pickerItems: [PhotosPickerItem] = []
    var resultURL: URL?
    var resultImage: UIImage?
    var resultSize: CGSize = .zero
    var didSave = false

    private let workDir: URL = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PanoOwlWork", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    var isBusy: Bool {
        switch phase { case .preparing, .stitching: return true; default: return false }
    }

    var canStitch: Bool { pickerItems.count >= 2 && !isBusy }

    func reset() {
        phase = .idle
        pickerItems = []
        resultURL = nil
        resultImage = nil
        didSave = false
    }

    /// Materialize the picked photos to disk and run the stitch.
    func stitch(using engine: PanoEngine) async {
        guard pickerItems.count >= 2 else { return }
        phase = .preparing
        didSave = false
        resultImage = nil

        do {
            let urls = try await loadFrames()
            let outDir = workDir.appendingPathComponent("out-\(UUID().uuidString)", isDirectory: true)
            let request = StitchRequest(images: urls.map { PanoSourceImage(url: $0) },
                                        options: options, outputDirectory: outDir)

            let results = try await engine.stitch(request) { [weak self] progress in
                Task { @MainActor in
                    self?.phase = .stitching(stage: progress.detail ?? progress.stage.rawValue,
                                             fraction: progress.fraction)
                }
            }
            guard let first = results.first else {
                phase = .failed("No panorama was produced."); return
            }
            resultURL = first.outputURL
            resultSize = CGSize(width: first.pixelWidth, height: first.pixelHeight)
            resultImage = UIImage(contentsOfFile: first.outputURL.path)
            phase = .done
        } catch let error as PanoError {
            phase = .failed(error.description)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Write each picked item's data to a temp file the engine can read.
    private func loadFrames() async throws -> [URL] {
        var urls: [URL] = []
        for (i, item) in pickerItems.enumerated() {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                throw PanoError.io("Couldn't load photo \(i + 1).")
            }
            let url = workDir.appendingPathComponent("frame-\(UUID().uuidString).img")
            try data.write(to: url)
            urls.append(url)
        }
        return urls
    }

    /// Save the finished panorama to the user's photo library.
    func saveToPhotos() async {
        guard let url = resultURL else { return }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                req.addResource(with: .photo, fileURL: url, options: nil)
            }
            didSave = true
        } catch {
            phase = .failed("Couldn't save to Photos: \(error.localizedDescription)")
        }
    }
}
