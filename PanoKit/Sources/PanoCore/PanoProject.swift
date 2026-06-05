import Foundation
import PanoTypes

/// A persisted panorama project — the unit behind "capture now, stitch later".
/// Frames are captured against a `CapturePlan`, saved to disk with their
/// orientation/GPS metadata, and stitched on demand. Codable so the app can
/// persist a library of in-progress and finished panoramas.
public struct PanoProject: Identifiable, Codable, Sendable, Equatable {

    public enum State: String, Codable, Sendable {
        case capturing      // still collecting frames
        case readyToStitch  // all targets captured
        case stitched       // has an output
    }

    public let id: UUID
    public var name: String
    public var createdAt: Date
    public var state: State
    public var options: StitchOptions
    public var frameURLs: [URL]
    /// Captured location/orientation for GPano injection at export time.
    public var latitude: Double?
    public var longitude: Double?
    public var altitude: Double?
    public var headingDegrees: Double?
    public var outputURL: URL?

    public init(id: UUID = UUID(),
                name: String,
                createdAt: Date = Date(),
                state: State = .capturing,
                options: StitchOptions = .init(),
                frameURLs: [URL] = [],
                latitude: Double? = nil,
                longitude: Double? = nil,
                altitude: Double? = nil,
                headingDegrees: Double? = nil,
                outputURL: URL? = nil) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.state = state
        self.options = options
        self.frameURLs = frameURLs
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.headingDegrees = headingDegrees
        self.outputURL = outputURL
    }

    /// Build a stitch request for this project into the given output directory.
    public func makeStitchRequest(outputDirectory: URL) -> StitchRequest {
        StitchRequest(images: frameURLs.map { PanoSourceImage(url: $0) },
                      options: options,
                      outputDirectory: outputDirectory)
    }
}
