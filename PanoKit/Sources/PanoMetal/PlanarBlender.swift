import Foundation
@preconcurrency import Metal
import simd

/// Per-image warp parameters, laid out to match `WarpHomoParams` in Shaders.metal.
/// `hInv` maps reference/canvas coordinates back to the source image.
public struct WarpHomographyParams {
    public var hInv: simd_float3x3
    public var canvasOrigin: SIMD2<Int32>
    public var srcW: Int32
    public var srcH: Int32
    public var featherMargin: Float
    public var weightExponent: Float
    public init(hInv: simd_float3x3, canvasOrigin: SIMD2<Int32>, srcW: Int32, srcH: Int32,
                featherMargin: Float, weightExponent: Float = 1) {
        self.hInv = hInv; self.canvasOrigin = canvasOrigin
        self.srcW = srcW; self.srcH = srcH
        self.featherMargin = featherMargin; self.weightExponent = weightExponent
    }
}

/// Matches `BandParams` in Shaders.metal — controls the two-band blend split.
public struct BandParams {
    public var factor: Int32
    public var exponent: Float
    public init(factor: Int32, exponent: Float) { self.factor = factor; self.exponent = exponent }
}

/// Matches `PyrParams` in Shaders.metal — one level of the Laplacian-pyramid blend.
///
/// `scale` exists purely for numerics: the detail bands' steepened weights and the
/// linear-light colours they multiply are both small, and rgba16Float accumulators
/// underflow long before the blend itself would be wrong. Scaling every weight by a
/// constant parks the sums in half-float's well-conditioned range and cancels exactly
/// in the normalize.
public struct PyramidParams {
    public var isBase: Int32
    public var normalize: Int32
    public var hasCoarser: Int32
    public var _pad: Int32 = 0
    public var beta: Float
    public var scale: Float
    public var gate: Float
    public var _pad2: Float = 0
    public init(isBase: Bool = false, normalize: Bool = false, hasCoarser: Bool = false,
                beta: Float = 0, scale: Float = 1, gate: Float = 0) {
        self.isBase = isBase ? 1 : 0
        self.normalize = normalize ? 1 : 0
        self.hasCoarser = hasCoarser ? 1 : 0
        self.beta = beta; self.scale = scale; self.gate = gate
    }
}

/// Warps a set of registered source textures into one canvas with feathered
/// linear blending — the Apple-native planar stitch. (Multi-band blending is a
/// later quality upgrade; feathering already hides seams well for typical sets.)
public struct PlanarBlender: Sendable {
    private let ctx: MetalContext
    public init(context: MetalContext) { self.ctx = context }

    /// One source image plus the homography placing it into the canvas.
    public struct Placement {
        public let texture: MTLTexture
        public let params: WarpHomographyParams
        public init(texture: MTLTexture, params: WarpHomographyParams) {
            self.texture = texture; self.params = params
        }
    }

    /// Produce a straight-alpha rgba16Float canvas blending all placements.
    public func blend(placements: [Placement], canvasWidth: Int, canvasHeight: Int) throws -> MTLTexture {
        guard canvasWidth > 0, canvasHeight > 0 else {
            throw MetalContext.MetalError.metalRuntime("Invalid canvas size \(canvasWidth)x\(canvasHeight).")
        }
        guard let accum = ctx.makeWorkingTexture(width: canvasWidth, height: canvasHeight),
              let out = ctx.makeWorkingTexture(width: canvasWidth, height: canvasHeight) else {
            throw MetalContext.MetalError.metalRuntime("Could not allocate \(canvasWidth)x\(canvasHeight) canvas.")
        }

        let clear = try ctx.pipeline("clear_rgba")
        let warp = try ctx.pipeline("warp_accumulate_homography")
        let normalize = try ctx.pipeline("normalize_accum")

        guard let cmd = ctx.commandQueue.makeCommandBuffer() else {
            throw MetalContext.MetalError.metalRuntime("No command buffer.")
        }

        // Clear accumulator.
        if let enc = cmd.makeComputeCommandEncoder() {
            enc.setTexture(accum, index: 0)
            ctx.dispatch2D(enc, pipeline: clear, width: canvasWidth, height: canvasHeight)
            enc.endEncoding()
        }

        // Warp + accumulate each image (sequential encoders so the running sum
        // over overlapping pixels is well-defined).
        for placement in placements {
            guard let enc = cmd.makeComputeCommandEncoder() else { continue }
            var params = placement.params
            enc.setTexture(placement.texture, index: 0)
            enc.setTexture(accum, index: 1)
            enc.setBytes(&params, length: MemoryLayout<WarpHomographyParams>.stride, index: 0)
            ctx.dispatch2D(enc, pipeline: warp, width: canvasWidth, height: canvasHeight)
            enc.endEncoding()
        }

        // Resolve to straight alpha.
        if let enc = cmd.makeComputeCommandEncoder() {
            enc.setTexture(accum, index: 0)
            enc.setTexture(out, index: 1)
            ctx.dispatch2D(enc, pipeline: normalize, width: canvasWidth, height: canvasHeight)
            enc.endEncoding()
        }

        cmd.commit()
        cmd.waitUntilCompleted()
        if let err = cmd.error {
            throw MetalContext.MetalError.metalRuntime("Blend failed: \(err.localizedDescription)")
        }
        return out
    }
}
