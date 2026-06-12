import Foundation
import CoreGraphics

/// Output surface geometry for a stitch.
public enum PanoProjection: String, Codable, Sendable, CaseIterable {
    case planar
    case cylindrical
    case spherical // equirectangular — the 360/HDRI/web/AVP-friendly target

    public var displayName: String {
        switch self {
        case .planar: return "Planar"
        case .cylindrical: return "Cylindrical"
        case .spherical: return "Spherical"   // full OR partial 360 — whatever arc you capture
        }
    }
}

/// How the frames were captured — drives the bundle-adjustment camera model.
public enum CaptureGeometry: String, Codable, Sendable, CaseIterable {
    case rotational // camera pivots about the nodal point (tripod / handheld pan)
    case planar     // camera translates across a flat subject (scanner / wall)

    public var displayName: String { self == .rotational ? "Rotational (pivot)" : "Planar (scan)" }
}

/// Working / output bit depth. The pipeline is 16-bit float internally regardless;
/// this governs the *exported* container so RAW sources can keep their depth.
public enum BitDepth: String, Codable, Sendable, CaseIterable {
    case eight      // 8-bit (JPEG/HEIF) — smallest
    case ten        // 10-bit HEIF
    case sixteen    // 16-bit TIFF/PNG — preserves RAW depth

    public var bytesPerComponent: Int { self == .eight ? 1 : 2 }
}

/// A source frame fed to the engine — referenced by file URL to keep memory low
/// (gigapixel sets never all reside in RAM). EXIF/GPS read lazily at ingest.
public struct PanoSourceImage: Identifiable, Sendable, Hashable {
    public let id: UUID
    public let url: URL
    /// Optional exposure time (seconds) for HDR bracketing / merge.
    public var exposureTime: Double?
    public init(id: UUID = UUID(), url: URL, exposureTime: Double? = nil) {
        self.id = id; self.url = url; self.exposureTime = exposureTime
    }
}

/// Where the per-pixel composite work (warp/blend) runs. Registration, seams,
/// exposure gains, and warp-map GEOMETRY are OpenCV (CPU) on both backends.
///   - `.metal`: the GPU pipeline — fastest, but iOS reclaims GPU work the
///     moment the process leaves the foreground (unless the continued-
///     processing task was granted the background-GPU resource, iPad M3+).
///   - `.cpu`: the same compositor math on CPU buffers — slower, but legal in
///     a CPU-only `BGContinuedProcessingTask`, so a background stitch runs to
///     completion after the user leaves the app.
public enum ComputeBackend: String, Sendable, Codable, Equatable {
    case metal, cpu
}

/// Everything that tunes a stitch job.
public struct StitchOptions: Sendable, Codable, Equatable {
    public var projection: PanoProjection
    public var geometry: CaptureGeometry
    public var bitDepth: BitDepth
    public var hdrMerge: Bool       // fuse multi-exposure brackets
    public var deghost: Bool        // remove moving-object ghosts at seams
    public var exposureCompensation: Bool
    public var autoCrop: Bool       // auto inset-crop to valid pixels
    public var matchConfidence: Float // pairwise match threshold (0.3–1.0)
    /// Split a mixed image set into multiple panoramas (connected components of
    /// the match graph). Costs an extra match pass, so it's opt-in.
    public var detectMultiplePanoramas: Bool
    /// Runtime compute choice — NOT persisted (omitted from CodingKeys): a
    /// stored preset must never pin a stitch to a backend; the caller decides
    /// per run (e.g. the continued-processing runner picks `.cpu` when the
    /// task was granted no GPU).
    public var compute: ComputeBackend = .metal

    private enum CodingKeys: String, CodingKey {
        case projection, geometry, bitDepth, hdrMerge, deghost,
             exposureCompensation, autoCrop, matchConfidence, detectMultiplePanoramas
    }

    public init(projection: PanoProjection = .spherical,
                geometry: CaptureGeometry = .rotational,
                bitDepth: BitDepth = .sixteen,
                hdrMerge: Bool = false,
                deghost: Bool = false,   // off by default: its winner-take-all seam
                                         // weighting hardens overlaps. Enable only
                                         // when moving objects ghost.
                exposureCompensation: Bool = true,
                autoCrop: Bool = true,
                matchConfidence: Float = 0.5,   // permissive enough for handheld
                                                // video/photo overlaps to register

                detectMultiplePanoramas: Bool = false) {
        self.projection = projection
        self.geometry = geometry
        self.bitDepth = bitDepth
        self.hdrMerge = hdrMerge
        self.deghost = deghost
        self.exposureCompensation = exposureCompensation
        self.autoCrop = autoCrop
        self.matchConfidence = matchConfidence
        self.detectMultiplePanoramas = detectMultiplePanoramas
    }
}

/// Optional capture location/orientation written into the panorama (GPS EXIF +
/// GPano pose) so web/Photos/AVP viewers orient it correctly.
public struct PanoGeoTag: Sendable, Equatable {
    public var latitude: Double?
    public var longitude: Double?
    public var altitude: Double?
    public var headingDegrees: Double?
    public init(latitude: Double? = nil, longitude: Double? = nil,
                altitude: Double? = nil, headingDegrees: Double? = nil) {
        self.latitude = latitude; self.longitude = longitude
        self.altitude = altitude; self.headingDegrees = headingDegrees
    }
    public var isEmpty: Bool { latitude == nil && longitude == nil && altitude == nil && headingDegrees == nil }
}

/// A request to stitch one set of frames (which may resolve to multiple panoramas).
public struct StitchRequest: Sendable {
    public var images: [PanoSourceImage]
    public var options: StitchOptions
    /// Where to write outputs. One file per detected panorama.
    public var outputDirectory: URL
    /// Optional capture geo/orientation metadata to embed.
    public var geoTag: PanoGeoTag
    /// Optional per-image world look-direction (unit vector), parallel to `images`. When
    /// present (e.g. from the guided capture grid) registration only matches frame pairs
    /// that are angularly close — turning the O(n²) match into O(n·k) for large sets.
    public var sourceDirections: [SIMD3<Float>]?
    /// HDR: the RAW exposure-bracket layers, each parallel to `images` (which is the 0 EV
    /// layer used for registration). Every layer is stitched with the SAME geometry, then
    /// the layer canvases are exposure-fused into the final bit-depth-preserving output —
    /// no per-frame pre-fusing (which strips EXIF and breaks the focal prior).
    public var exposureLayers: [[URL]]?
    public init(images: [PanoSourceImage], options: StitchOptions = .init(),
                outputDirectory: URL, geoTag: PanoGeoTag = .init(),
                sourceDirections: [SIMD3<Float>]? = nil,
                exposureLayers: [[URL]]? = nil) {
        self.images = images; self.options = options
        self.outputDirectory = outputDirectory; self.geoTag = geoTag
        self.sourceDirections = sourceDirections
        self.exposureLayers = exposureLayers
    }
}

/// One finished panorama.
public struct PanoResult: Sendable {
    public let outputURL: URL
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let bitDepth: BitDepth
    public let projection: PanoProjection
    /// Indices (into the request's images) that contributed to this panorama.
    public let sourceImageIndices: [Int]
    public init(outputURL: URL, pixelWidth: Int, pixelHeight: Int,
                bitDepth: BitDepth, projection: PanoProjection, sourceImageIndices: [Int]) {
        self.outputURL = outputURL; self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
        self.bitDepth = bitDepth; self.projection = projection; self.sourceImageIndices = sourceImageIndices
    }
}

/// Progress across the pipeline stages.
public struct StitchProgress: Sendable {
    public enum Stage: String, Sendable {
        case ingest, register, warp, exposure, seam, blend, compose, export
    }
    public var stage: Stage
    public var fraction: Double // 0…1 within the overall job
    public var detail: String?
    public init(stage: Stage, fraction: Double, detail: String? = nil) {
        self.stage = stage; self.fraction = fraction; self.detail = detail
    }
}

/// User-facing engine errors. Messages mirror the legacy app's informative copy.
public enum PanoError: Error, CustomStringConvertible, Sendable {
    case engineOffline          // stub build — OpenCV not linked yet
    case needMoreImages         // insufficient overlap
    case homographyFailed       // subject too close / not pure rotation
    case cameraParamsFailed     // mismatched focal/exposure between shots
    case invalidInput(String)
    case metal(String)
    case io(String)

    public var description: String {
        switch self {
        case .engineOffline:
            return "The stitching engine isn't wired up in this build yet."
        case .needMoreImages:
            return "Not enough overlap between frames. Aim for ~30% overlap between adjacent shots."
        case .homographyFailed:
            return "Couldn't align these frames. Keep the subject far away and rotate about one point."
        case .cameraParamsFailed:
            return "The shots have mismatched focal length or exposure. Lock exposure/focus and retry."
        case .invalidInput(let m): return m
        case .metal(let m): return "GPU error: \(m)"
        case .io(let m): return "File error: \(m)"
        }
    }
}
