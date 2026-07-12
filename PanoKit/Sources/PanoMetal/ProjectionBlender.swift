import Foundation
@preconcurrency import Metal
import simd

/// Layout matches `SeamParams` in Shaders.metal.
public struct SeamParams {
    public var offset: SIMD2<Float>
    public var ratio: Float
    public var _pad: Float = 0
    public init(offset: SIMD2<Float>, ratio: Float) { self.offset = offset; self.ratio = ratio }
}

/// Layout matches `WarpMapParams` in Shaders.metal.
public struct WarpMapParams {
    public var tileOrigin: SIMD2<Int32>
    public var tileW: Int32
    public var tileH: Int32
    public var srcW: Int32
    public var srcH: Int32
    public var featherMargin: Float
    public var weightExponent: Float
    public init(tileOrigin: SIMD2<Int32>, tileW: Int32, tileH: Int32,
                srcW: Int32, srcH: Int32, featherMargin: Float, weightExponent: Float = 1) {
        self.tileOrigin = tileOrigin; self.tileW = tileW; self.tileH = tileH
        self.srcW = srcW; self.srcH = srcH
        self.featherMargin = featherMargin; self.weightExponent = weightExponent
    }
}

/// Blends source images into a canvas using precomputed projection warp maps
/// (the equirectangular / cylindrical path). OpenCV supplies the per-pixel
/// source coordinates; this resamples + feathers + composes on the GPU.
public struct ProjectionBlender: Sendable {
    private let ctx: MetalContext
    public init(context: MetalContext) { self.ctx = context }

    public struct Placement {
        public let texture: MTLTexture       // source image
        public let xmap: [Float]             // tileW*tileH source-x
        public let ymap: [Float]             // tileW*tileH source-y
        public let params: WarpMapParams
        public init(texture: MTLTexture, xmap: [Float], ymap: [Float], params: WarpMapParams) {
            self.texture = texture; self.xmap = xmap; self.ymap = ymap; self.params = params
        }
    }

    public func blend(placements: [Placement], canvasWidth: Int, canvasHeight: Int) throws -> MTLTexture {
        guard canvasWidth > 0, canvasHeight > 0 else {
            throw MetalContext.MetalError.metalRuntime("Invalid canvas size \(canvasWidth)x\(canvasHeight).")
        }
        guard let accum = ctx.makeWorkingTexture(width: canvasWidth, height: canvasHeight),
              let out = ctx.makeWorkingTexture(width: canvasWidth, height: canvasHeight) else {
            throw MetalContext.MetalError.metalRuntime("Could not allocate \(canvasWidth)x\(canvasHeight) canvas.")
        }
        let clear = try ctx.pipeline("clear_rgba")
        let warp = try ctx.pipeline("warp_maps_accumulate")
        let normalize = try ctx.pipeline("normalize_accum")

        guard let cmd = ctx.commandQueue.makeCommandBuffer() else {
            throw MetalContext.MetalError.metalRuntime("No command buffer.")
        }
        if let enc = cmd.makeComputeCommandEncoder() {
            enc.setTexture(accum, index: 0)
            ctx.dispatch2D(enc, pipeline: clear, width: canvasWidth, height: canvasHeight)
            enc.endEncoding()
        }

        for p in placements {
            let tw = Int(p.params.tileW), th = Int(p.params.tileH)
            guard tw > 0, th > 0,
                  let xtex = floatTexture(p.xmap, width: tw, height: th),
                  let ytex = floatTexture(p.ymap, width: tw, height: th),
                  let enc = cmd.makeComputeCommandEncoder() else { continue }
            var params = p.params
            enc.setTexture(p.texture, index: 0)
            enc.setTexture(xtex, index: 1)
            enc.setTexture(ytex, index: 2)
            enc.setTexture(accum, index: 3)
            enc.setBytes(&params, length: MemoryLayout<WarpMapParams>.stride, index: 0)
            ctx.dispatch2D(enc, pipeline: warp, width: tw, height: th)
            enc.endEncoding()
        }

        if let enc = cmd.makeComputeCommandEncoder() {
            enc.setTexture(accum, index: 0)
            enc.setTexture(out, index: 1)
            ctx.dispatch2D(enc, pipeline: normalize, width: canvasWidth, height: canvasHeight)
            enc.endEncoding()
        }
        cmd.commit()
        cmd.waitUntilCompleted()
        if let err = cmd.error {
            throw MetalContext.MetalError.metalRuntime("Projection blend failed: \(err.localizedDescription)")
        }
        return out
    }

    /// Upload a float array as an R32Float texture for sampling in the kernel.
    private func floatTexture(_ data: [Float], width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r32Float, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = ctx.device.makeTexture(descriptor: desc) else { return nil }
        data.withUnsafeBytes { raw in
            tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: raw.baseAddress!, bytesPerRow: width * MemoryLayout<Float>.stride)
        }
        return tex
    }
}
