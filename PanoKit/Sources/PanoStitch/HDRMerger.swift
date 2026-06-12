import Foundation
@preconcurrency import Metal
import simd
import PanoTypes
import PanoMetal

/// Mertens-style exposure fusion: blends a set of exposure brackets of the same
/// scene into one well-exposed image, weighting each pixel by well-exposedness ×
/// local contrast × saturation. Runs entirely in Metal (no `photo` OpenCV module).
struct HDRMerger {
    let ctx: MetalContext
    var maxLongSide = 6144

    struct FuseParams { var offset: SIMD2<Int32> }

    /// Fuse the bracket images at `urls` (assumed roughly aligned, e.g. tripod /
    /// burst) into a single texture.
    func fuse(urls: [URL]) throws -> MTLTexture {
        precondition(urls.count >= 2)
        let ingest = ImageIngest(device: ctx.device)
        let frames = try urls.map { try ingest.loadFullTexture(url: $0, cap: maxLongSide) }
        let w = frames.map(\.width).min()!, h = frames.map(\.height).min()!

        guard let accum = ctx.makeWorkingTexture(width: w, height: h),
              let out = ctx.makeWorkingTexture(width: w, height: h) else {
            throw MetalContext.MetalError.metalRuntime("Couldn't allocate HDR buffers.")
        }
        let clear = try ctx.pipeline("clear_rgba")
        let fuse = try ctx.pipeline("exposure_fuse_accumulate")
        // Floorless resolve: fuse weights are quality products (~1e-3 per pixel),
        // which normalize_accum's feather-noise floor (0.01) would zero to black.
        let normalize = try ctx.pipeline("normalize_fuse")
        guard let cmd = ctx.commandQueue.makeCommandBuffer() else {
            throw MetalContext.MetalError.metalRuntime("No command buffer.")
        }
        if let enc = cmd.makeComputeCommandEncoder() {
            enc.setTexture(accum, index: 0)
            ctx.dispatch2D(enc, pipeline: clear, width: w, height: h)
            enc.endEncoding()
        }
        for frame in frames {
            guard let enc = cmd.makeComputeCommandEncoder() else { continue }
            var params = FuseParams(offset: SIMD2(0, 0))   // tripod/burst alignment assumed
            enc.setTexture(frame.texture, index: 0)
            enc.setTexture(accum, index: 1)
            enc.setBytes(&params, length: MemoryLayout<FuseParams>.stride, index: 0)
            ctx.dispatch2D(enc, pipeline: fuse, width: w, height: h)
            enc.endEncoding()
        }
        if let enc = cmd.makeComputeCommandEncoder() {
            enc.setTexture(accum, index: 0)
            enc.setTexture(out, index: 1)
            ctx.dispatch2D(enc, pipeline: normalize, width: w, height: h)
            enc.endEncoding()
        }
        cmd.commit(); cmd.waitUntilCompleted()
        if let e = cmd.error { throw MetalContext.MetalError.metalRuntime("HDR fuse failed: \(e.localizedDescription)") }
        return out
    }
}
