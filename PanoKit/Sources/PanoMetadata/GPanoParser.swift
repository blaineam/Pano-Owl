import Foundation

/// Minimal GPano XMP reader — pulls the GPano:* fields back out of an XMP packet
/// (attribute or element form). Used to verify round-trips and to read imported
/// panoramas' existing orientation metadata.
public enum GPanoParser {

    /// Upper bound for any pixel-valued GPano field (2^24, the same ceiling the editor
    /// applies to header-declared image sides).
    public static let maxPixelField = 1 << 24

    public static func parse(xmp: String) -> GPanoMetadata? {
        func string(_ key: String) -> String? {
            // attribute form:  GPano:Key="value"
            if let r = xmp.range(of: "GPano:\(key)\\s*=\\s*\"([^\"]*)\"", options: .regularExpression) {
                let match = String(xmp[r])
                if let v = match.range(of: "\"([^\"]*)\"", options: .regularExpression) {
                    return String(match[v]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                }
            }
            // element form:  <GPano:Key>value</GPano:Key>
            if let r = xmp.range(of: "<GPano:\(key)>([^<]*)</GPano:\(key)>", options: .regularExpression) {
                let match = String(xmp[r])
                return match
                    .replacingOccurrences(of: "<GPano:\(key)>", with: "")
                    .replacingOccurrences(of: "</GPano:\(key)>", with: "")
            }
            return nil
        }
        func int(_ key: String) -> Int? { string(key).flatMap { Int($0) } }
        // Finite only: "inf"/"nan" parse as Doubles, and would trap the `Int(_:)` in the
        // serializer (and poison any angle arithmetic) if they were ever echoed back.
        func double(_ key: String) -> Double? {
            string(key).flatMap { Double($0) }.flatMap { $0.isFinite && abs($0) <= 1e6 ? $0 : nil }
        }

        guard let fullW = int("FullPanoWidthPixels"),
              let fullH = int("FullPanoHeightPixels") else { return nil }
        // The packet is untrusted (it rides inside any file the user opens). Pixel fields
        // are only ever consumed as sizes and offsets of a canvas the viewer builds, so a
        // value outside a sane range is a malformed packet, not metadata: reject it rather
        // than let `Int` arithmetic downstream overflow or ask for a terabyte canvas.
        let limit = GPanoParser.maxPixelField
        let cropW = int("CroppedAreaImageWidthPixels") ?? fullW
        let cropH = int("CroppedAreaImageHeightPixels") ?? fullH
        let left = int("CroppedAreaLeftPixels") ?? 0
        let top = int("CroppedAreaTopPixels") ?? 0
        guard (1...limit).contains(fullW), (1...limit).contains(fullH),
              (1...limit).contains(cropW), (1...limit).contains(cropH),
              (0...limit).contains(left), (0...limit).contains(top) else { return nil }

        return GPanoMetadata(
            projectionType: string("ProjectionType") ?? "equirectangular",
            usePanoramaViewer: (string("UsePanoramaViewer") ?? "True").lowercased() == "true",
            fullPanoWidthPixels: fullW,
            fullPanoHeightPixels: fullH,
            croppedAreaImageWidthPixels: cropW,
            croppedAreaImageHeightPixels: cropH,
            croppedAreaLeftPixels: left,
            croppedAreaTopPixels: top,
            poseHeadingDegrees: double("PoseHeadingDegrees"),
            posePitchDegrees: double("PosePitchDegrees"),
            poseRollDegrees: double("PoseRollDegrees")
        )
    }
}
