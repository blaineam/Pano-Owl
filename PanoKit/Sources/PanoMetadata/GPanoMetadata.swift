import Foundation
import PanoTypes

/// Google Photo Sphere (GPano) XMP metadata. Injecting this into an exported
/// equirectangular panorama makes it render correctly in HTML5 web viewers
/// (Photo Sphere Viewer, Pannellum, Marzipano), the Photos app, and on Apple
/// Vision Pro. Namespace + field set per Google's Photo Sphere XMP spec.
public struct GPanoMetadata: Sendable, Equatable {

    public var projectionType: String          // "equirectangular"
    public var usePanoramaViewer: Bool
    public var fullPanoWidthPixels: Int
    public var fullPanoHeightPixels: Int
    public var croppedAreaImageWidthPixels: Int
    public var croppedAreaImageHeightPixels: Int
    public var croppedAreaLeftPixels: Int
    public var croppedAreaTopPixels: Int
    public var poseHeadingDegrees: Double?     // compass heading, 0–360 from North
    public var posePitchDegrees: Double?       // -90…90, above horizon positive
    public var poseRollDegrees: Double?        // level horizon = 0

    public init(projectionType: String = "equirectangular",
                usePanoramaViewer: Bool = true,
                fullPanoWidthPixels: Int,
                fullPanoHeightPixels: Int,
                croppedAreaImageWidthPixels: Int,
                croppedAreaImageHeightPixels: Int,
                croppedAreaLeftPixels: Int = 0,
                croppedAreaTopPixels: Int = 0,
                poseHeadingDegrees: Double? = nil,
                posePitchDegrees: Double? = nil,
                poseRollDegrees: Double? = nil) {
        self.projectionType = projectionType
        self.usePanoramaViewer = usePanoramaViewer
        self.fullPanoWidthPixels = fullPanoWidthPixels
        self.fullPanoHeightPixels = fullPanoHeightPixels
        self.croppedAreaImageWidthPixels = croppedAreaImageWidthPixels
        self.croppedAreaImageHeightPixels = croppedAreaImageHeightPixels
        self.croppedAreaLeftPixels = croppedAreaLeftPixels
        self.croppedAreaTopPixels = croppedAreaTopPixels
        self.poseHeadingDegrees = poseHeadingDegrees
        self.posePitchDegrees = posePitchDegrees
        self.poseRollDegrees = poseRollDegrees
    }

    /// Convenience: a full-frame (uncropped) 360×180 sphere of the given size.
    public static func fullSphere(width: Int, height: Int,
                                  heading: Double? = nil,
                                  pitch: Double? = nil,
                                  roll: Double? = nil) -> GPanoMetadata {
        GPanoMetadata(fullPanoWidthPixels: width,
                      fullPanoHeightPixels: height,
                      croppedAreaImageWidthPixels: width,
                      croppedAreaImageHeightPixels: height,
                      croppedAreaLeftPixels: 0,
                      croppedAreaTopPixels: 0,
                      poseHeadingDegrees: heading,
                      posePitchDegrees: pitch,
                      poseRollDegrees: roll)
    }

    public static let namespaceURI = "http://ns.google.com/photos/1.0/panorama/"

    /// Serialize to the GPano rdf:Description body (attribute form, as most
    /// writers emit). Wrapped in a complete XMP packet by `xmpPacket()`.
    func rdfAttributes() -> String {
        var attrs: [(String, String)] = [
            ("GPano:UsePanoramaViewer", usePanoramaViewer ? "True" : "False"),
            ("GPano:ProjectionType", projectionType),
            ("GPano:FullPanoWidthPixels", String(fullPanoWidthPixels)),
            ("GPano:FullPanoHeightPixels", String(fullPanoHeightPixels)),
            ("GPano:CroppedAreaImageWidthPixels", String(croppedAreaImageWidthPixels)),
            ("GPano:CroppedAreaImageHeightPixels", String(croppedAreaImageHeightPixels)),
            ("GPano:CroppedAreaLeftPixels", String(croppedAreaLeftPixels)),
            ("GPano:CroppedAreaTopPixels", String(croppedAreaTopPixels)),
        ]
        if let h = poseHeadingDegrees { attrs.append(("GPano:PoseHeadingDegrees", trimmed(h))) }
        if let p = posePitchDegrees { attrs.append(("GPano:PosePitchDegrees", trimmed(p))) }
        if let r = poseRollDegrees { attrs.append(("GPano:PoseRollDegrees", trimmed(r))) }
        return attrs.map { "      \($0.0)=\"\($0.1)\"" }.joined(separator: "\n")
    }

    /// A complete, standalone XMP packet ready to embed via ImageIO.
    public func xmpPacket() -> String {
        """
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about=""
              xmlns:GPano="\(Self.namespaceURI)"
        \(rdfAttributes())/>
          </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """
    }

    private func trimmed(_ v: Double) -> String {
        // `Int(_:)` traps on non-finite or out-of-range values; those go through the format path.
        v == v.rounded() && abs(v) < 1e15 ? String(Int(v)) : String(format: "%.4f", v)
    }
}
