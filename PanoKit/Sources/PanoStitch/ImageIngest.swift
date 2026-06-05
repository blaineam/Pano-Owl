import Foundation
import CoreGraphics
import ImageIO
@preconcurrency import Metal
@preconcurrency import MetalKit
import PanoTypes

/// Loads source frames at a bounded working resolution. The SAME oriented
/// CGImage feeds both Vision registration and the GPU source texture, so their
/// pixel coordinate systems are identical (no flips between stages).
struct ImageIngest {
    let device: MTLDevice
    private let loader: MTKTextureLoader

    init(device: MTLDevice) {
        self.device = device
        self.loader = MTKTextureLoader(device: device)
    }

    struct WorkingFrame {
        let cgImage: CGImage      // oriented, downscaled — used by Vision
        let texture: MTLTexture   // rgba source, top-left origin matching cgImage
        var width: Int { cgImage.width }
        var height: Int { cgImage.height }
    }

    /// Decode an oriented, downscaled CGImage (EXIF rotation baked in).
    func loadWorkingCGImage(url: URL, maxLongSide: Int) throws -> CGImage {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw PanoError.io("Couldn't read \(url.lastPathComponent).")
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,   // apply EXIF orientation
            kCGImageSourceThumbnailMaxPixelSize: maxLongSide,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            throw PanoError.io("Couldn't decode \(url.lastPathComponent).")
        }
        return cg
    }

    /// Full working frame (CGImage + GPU texture) for a source URL.
    func load(url: URL, maxLongSide: Int) throws -> WorkingFrame {
        let cg = try loadWorkingCGImage(url: url, maxLongSide: maxLongSide)
        let tex = try makeTexture(from: cg)
        return WorkingFrame(cgImage: cg, texture: tex)
    }

    /// A full-resolution source texture for the out-of-core warp. Capped at the
    /// Metal 2D texture limit (16384) so a single frame always fits as one
    /// texture; the panorama itself is unbounded (tiled compositing). Loaded one
    /// frame at a time so RAM holds only the current source.
    func loadFullTexture(url: URL, cap: Int = 16384) throws -> (texture: MTLTexture, width: Int, height: Int) {
        let cg = try loadWorkingCGImage(url: url, maxLongSide: cap)
        let tex = try makeTexture(from: cg)
        return (tex, cg.width, cg.height)
    }

    /// Oriented full working size (px) WITHOUT decoding pixels — capped to the
    /// same limit `loadFullTexture` uses so geometry matches the warp texture.
    func fullWorkingSize(url: URL, cap: Int = 16384) -> (w: Int, h: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let nw = props[kCGImagePropertyPixelWidth] as? Int,
              let nh = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let orient = (props[kCGImagePropertyOrientation] as? UInt32) ?? 1
        var (w, h) = orient >= 5 ? (nh, nw) : (nw, nh)   // 5–8 swap axes
        let longest = max(w, h)
        if longest > cap {
            let s = Double(cap) / Double(longest)
            w = Int((Double(w) * s).rounded()); h = Int((Double(h) * s).rounded())
        }
        return (w, h)
    }

    /// GPU source texture from a CGImage. MTKTextureLoader keeps top-left origin
    /// so texel (0,0) matches the CGImage pixel Vision aligned against.
    func makeTexture(from cgImage: CGImage) throws -> MTLTexture {
        let opts: [MTKTextureLoader.Option: Any] = [
            .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
            .textureStorageMode: NSNumber(value: MTLStorageMode.private.rawValue),
            .SRGB: false,
            .origin: MTKTextureLoader.Origin.topLeft,
        ]
        return try loader.newTexture(cgImage: cgImage, options: opts)
    }
}
