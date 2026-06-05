import Foundation
@preconcurrency import Metal

/// Shared GPU context for the engine: device, command queue, and the compiled
/// shader library loaded from this package's bundle. All per-pixel stages of the
/// pipeline (warp, blend, blur scoring, HDR, tone-map) run through here so the
/// app never holds full-resolution pixels on the CPU.
public final class MetalContext: @unchecked Sendable {

    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    public let library: MTLLibrary

    private var pipelineCache: [String: MTLComputePipelineState] = [:]
    private let lock = NSLock()

    public enum MetalError: Error, CustomStringConvertible {
        case noDevice
        case noQueue
        case noLibrary
        case unknownFunction(String)
        case metalRuntime(String)
        public var description: String {
            switch self {
            case .noDevice: return "No Metal device available on this machine."
            case .noQueue: return "Could not create a Metal command queue."
            case .noLibrary: return "PanoMetal shader library not found in bundle."
            case .unknownFunction(let n): return "Metal function '\(n)' not found."
            case .metalRuntime(let m): return m
            }
        }
    }

    public init() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw MetalError.noDevice }
        guard let queue = device.makeCommandQueue() else { throw MetalError.noQueue }
        self.device = device
        self.commandQueue = queue
        // Preferred: the precompiled metallib SwiftPM/Xcode builds from
        // Shaders.metal into Bundle.module. Fallback: compile the bundled .metal
        // source at runtime (covers `swift build` on hosts whose command-line
        // toolchain copies the source instead of compiling it, and any config
        // where the metallib is absent).
        if let lib = try? device.makeDefaultLibrary(bundle: Bundle.module) {
            self.library = lib
        } else if let url = Bundle.module.url(forResource: "Shaders", withExtension: "metal"),
                  let source = try? String(contentsOf: url, encoding: .utf8),
                  let lib = try? device.makeLibrary(source: source, options: nil) {
            self.library = lib
        } else {
            throw MetalError.noLibrary
        }
    }

    /// Fetch (and cache) a compute pipeline by Metal function name.
    public func pipeline(_ function: String) throws -> MTLComputePipelineState {
        lock.lock(); defer { lock.unlock() }
        if let cached = pipelineCache[function] { return cached }
        guard let fn = library.makeFunction(name: function) else {
            throw MetalError.unknownFunction(function)
        }
        let state = try device.makeComputePipelineState(function: fn)
        pipelineCache[function] = state
        return state
    }

    /// Convenience: a 16-bit float working texture, the engine's canonical format.
    /// Use `cpuReadable: true` (shared storage) when the CPU must `getBytes` it —
    /// private storage is GPU-only and crashes on CPU readback.
    public func makeWorkingTexture(width: Int, height: Int,
                                   usage: MTLTextureUsage = [.shaderRead, .shaderWrite],
                                   cpuReadable: Bool = false) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: max(1, width), height: max(1, height), mipmapped: false)
        desc.usage = usage
        desc.storageMode = cpuReadable ? .shared : .private
        return device.makeTexture(descriptor: desc)
    }

    /// Standard 16x16 dispatch for a 2D grid.
    public func dispatch2D(_ encoder: MTLComputeCommandEncoder,
                           pipeline: MTLComputePipelineState,
                           width: Int, height: Int) {
        encoder.setComputePipelineState(pipeline)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let groups = MTLSize(width: (width + 15) / 16, height: (height + 15) / 16, depth: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
    }
}
