import Foundation

/// Minimal GPano XMP reader — pulls the GPano:* fields back out of an XMP packet
/// (attribute or element form). Used to verify round-trips and to read imported
/// panoramas' existing orientation metadata.
public enum GPanoParser {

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
        func double(_ key: String) -> Double? { string(key).flatMap { Double($0) } }

        guard let fullW = int("FullPanoWidthPixels"),
              let fullH = int("FullPanoHeightPixels") else { return nil }

        return GPanoMetadata(
            projectionType: string("ProjectionType") ?? "equirectangular",
            usePanoramaViewer: (string("UsePanoramaViewer") ?? "True").lowercased() == "true",
            fullPanoWidthPixels: fullW,
            fullPanoHeightPixels: fullH,
            croppedAreaImageWidthPixels: int("CroppedAreaImageWidthPixels") ?? fullW,
            croppedAreaImageHeightPixels: int("CroppedAreaImageHeightPixels") ?? fullH,
            croppedAreaLeftPixels: int("CroppedAreaLeftPixels") ?? 0,
            croppedAreaTopPixels: int("CroppedAreaTopPixels") ?? 0,
            poseHeadingDegrees: double("PoseHeadingDegrees"),
            posePitchDegrees: double("PosePitchDegrees"),
            poseRollDegrees: double("PoseRollDegrees")
        )
    }
}
