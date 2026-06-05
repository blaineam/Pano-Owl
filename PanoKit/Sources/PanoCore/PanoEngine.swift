import Foundation
import PanoTypes
import PanoStitch

/// Public entry point the app talks to. Serializes stitch jobs (they are heavy)
/// and streams progress. Delegates the actual hybrid pipeline to `PanoStitch`.
public actor PanoEngine {

    private let stitcher: Stitcher

    public init() {
        self.stitcher = Stitcher()
    }

    /// Identity of the registration backend currently linked (e.g. "stub …" or
    /// "opencv …"). Useful for diagnostics and the About screen.
    public nonisolated var backendDescription: String { Stitcher.backendDescription }

    /// True once a real CV backend is linked (Step 2+). While false, `stitch`
    /// throws `.engineOffline` so the UI can show an honest state.
    public nonisolated var isEngineOnline: Bool { Stitcher.isOnline }

    /// Stitch a set of frames into one or more panoramas.
    /// - Parameter progress: called on the engine's executor as stages advance.
    public func stitch(_ request: StitchRequest,
                       progress: (@Sendable (StitchProgress) -> Void)? = nil) async throws -> [PanoResult] {
        guard !request.images.isEmpty else {
            throw PanoError.invalidInput("No source images were provided.")
        }
        return try await stitcher.run(request, progress: progress)
    }

    /// Merge exposure brackets of the same scene into one well-exposed image
    /// (Mertens exposure fusion). Brackets should be roughly aligned.
    public func fuseExposures(_ images: [PanoSourceImage], outputDirectory: URL,
                              bitDepth: BitDepth = .eight) async throws -> PanoResult {
        guard images.count >= 2 else { throw PanoError.invalidInput("Need at least two exposures.") }
        return try stitcher.fuseExposures(urls: images.map(\.url), outputDirectory: outputDirectory, bitDepth: bitDepth)
    }
}
