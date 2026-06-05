import Foundation
import PanoTypes

/// Configuration for the in-app 360 viewer. The actual renderer (RealityKit
/// `ImagePresentationComponent` where available, Metal equirectangular sphere
/// fallback) is built in Step 5; this model carries what the view needs.
public struct PanoViewerModel: Sendable {
    public let imageURL: URL
    public let projection: PanoProjection
    /// Initial look direction (degrees) — seeded from GPano pose metadata.
    public var initialYaw: Double
    public var initialPitch: Double
    /// Use device gyro to look around (vs. drag only).
    public var gyroEnabled: Bool

    public init(imageURL: URL,
                projection: PanoProjection = .spherical,
                initialYaw: Double = 0,
                initialPitch: Double = 0,
                gyroEnabled: Bool = true) {
        self.imageURL = imageURL
        self.projection = projection
        self.initialYaw = initialYaw
        self.initialPitch = initialPitch
        self.gyroEnabled = gyroEnabled
    }

    public var isImmersive: Bool { projection == .spherical }
}
