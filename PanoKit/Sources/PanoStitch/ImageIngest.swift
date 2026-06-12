import Foundation
import CoreGraphics
import ImageIO
@preconcurrency import Metal
import PanoTypes

/// Loads source frames at a bounded working resolution. The SAME oriented
/// CGImage feeds both Vision registration and the GPU source texture, so their
/// pixel coordinate systems are identical (no flips between stages).
struct ImageIngest {
    /// nil on the CPU backend — every texture method then throws, and callers
    /// use `loadFullCPU` instead.
    let device: MTLDevice?

    init(device: MTLDevice?) {
        self.device = device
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

    /// CPU-backend twin of `loadFullTexture`: the SAME decode (same cap, same
    /// RGBA8 layout and top-left orientation the texture upload uses), returned
    /// as a plain buffer for the CPU compositor.
    func loadFullCPU(url: URL, cap: Int = 16384) throws -> CPUCompute.Image {
        let cg = try loadWorkingCGImage(url: url, maxLongSide: cap)
        return CPUCompute.Image(pixels: try decodeRGBA8(from: cg), width: cg.width, height: cg.height)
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

    /// GPU source texture from a CGImage, decoded into an **explicit RGBA8 buffer**
    /// so the channel order is deterministic on every GPU. (MTKTextureLoader infers
    /// the pixel format from the CGImage and can pick a BGRA/swizzled layout that
    /// differs between the Mac and an iPhone GPU — which showed up on-device as a
    /// red/blue swap, i.e. "only the blue channel". A hand-rolled CGContext with
    /// `premultipliedLast` + `byteOrder32Big` guarantees R,G,B,A in memory.)
    /// The context is y-flipped so texel (0,0) is the image's top-left pixel,
    /// matching the CGImage that registration aligned against.
    func makeTexture(from cgImage: CGImage) throws -> MTLTexture {
        let w = cgImage.width, h = cgImage.height
        let data = try decodeRGBA8(from: cgImage)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                            width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]   // shaderWrite: in-place exposure-gain pass
        desc.storageMode = .shared
        guard let tex = device?.makeTexture(descriptor: desc) else {
            throw PanoError.io("Couldn't allocate source texture.")
        }
        data.withUnsafeBytes { raw in
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                        withBytes: raw.baseAddress!, bytesPerRow: w * 4)
        }
        return tex
    }

    /// Deterministic RGBA8 decode (premultipliedLast + byteOrder32Big, top-left
    /// origin) — the single source of truth both backends load pixels through.
    private func decodeRGBA8(from cgImage: CGImage) throws -> [UInt8] {
        let w = cgImage.width, h = cgImage.height
        let bytesPerRow = w * 4
        var data = [UInt8](repeating: 0, count: bytesPerRow * h)
        let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: bitmap) else {
            throw PanoError.io("Couldn't prepare source pixels.")
        }
        ctx.translateBy(x: 0, y: CGFloat(h))   // top-left origin: texel (0,0) = top row
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        return data
    }
}
