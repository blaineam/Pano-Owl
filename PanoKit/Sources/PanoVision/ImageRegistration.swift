import Foundation
import Vision
import CoreGraphics
import simd
import PanoTypes

/// Apple-native registration via `VNHomographicImageRegistrationRequest`.
///
/// NOTE: Vision homographic alignment assumes the two images **almost fully
/// overlap** (burst frames / small motion). It does NOT reliably register true
/// panorama frames that overlap only ~30% — there it returns a near-identity
/// transform. So the stitcher uses the OpenCV feature-matching path (`CVBackend`)
/// for panoramas; this type is kept as a capture-time pre-alignment helper and a
/// fast path for near-fully-overlapping sets only.
public struct ImageRegistration: Sendable {

    public init() {}

    /// Homography for each input mapping its pixels → reference pixels.
    /// `result[0]` is identity. Frames must be the same pixel size.
    public func register(cgImages: [CGImage]) throws -> [simd_float3x3] {
        guard cgImages.count >= 2 else {
            if cgImages.count == 1 { return [matrix_identity_float3x3] }
            throw PanoError.needMoreImages
        }

        var chained: [simd_float3x3] = [matrix_identity_float3x3]
        for i in 1..<cgImages.count {
            let reference = cgImages[i - 1]
            let floating = cgImages[i]
            let pairwise = try homography(floating: floating, reference: reference)
            // H_i(→0) = H_{i-1}(→0) · W_{i→i-1}
            chained.append(chained[i - 1] * pairwise)
        }
        return chained
    }

    /// Warp aligning `floating` to `reference` (Vision's pixel-space transform).
    func homography(floating: CGImage, reference: CGImage) throws -> simd_float3x3 {
        let request = VNHomographicImageRegistrationRequest(targetedCGImage: reference, options: [:])
        let handler = VNImageRequestHandler(cgImage: floating, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw PanoError.homographyFailed
        }
        guard let obs = request.results?.first as? VNImageHomographicAlignmentObservation else {
            throw PanoError.homographyFailed
        }
        return obs.warpTransform
    }
}
