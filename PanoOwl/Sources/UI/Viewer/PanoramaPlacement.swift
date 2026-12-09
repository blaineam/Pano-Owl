import Foundation
import CoreGraphics
import ImageIO
import PanoMetadata

/// Places a PARTIAL equirectangular panorama onto the full sphere for viewing.
///
/// The stitched band carries GPano CroppedArea/FullPano metadata that says which part of
/// the sphere it covers; ignoring it (wrapping the band around the whole sphere) stretches
/// e.g. a 120° sweep across 360°. This reads the XMP (PNG/HEIC via ImageIO, BigTIFF via
/// its XMP tag — both written by the stitcher) and, when the image is a crop, composites a
/// bounded-size preview onto a black full-sphere canvas at the correct offsets.
enum PanoramaPlacement {

    /// Ceiling on the composed sphere's pixel count (a 4096x2048 sphere is 8.4 M).
    static let maxCanvasPixels = 1 << 25

    /// A viewer-ready equirectangular image for `url` (≤ `maxPixel` wide). Returns nil when
    /// the file can't be read; returns the plain (downsampled) image when there's no GPano
    /// crop (already full sphere, or no metadata).
    static func viewerImage(for url: URL, maxPixel: CGFloat = 4096) -> PlatformImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        guard let meta = gpano(from: src),
              meta.croppedAreaImageWidthPixels < meta.fullPanoWidthPixels
                || meta.croppedAreaImageHeightPixels < meta.fullPanoHeightPixels else {
            return PlatformImage.downsampled(contentsOf: url, maxPixel: Int(maxPixel))
        }
        let scale = min(1, Double(maxPixel) / Double(meta.fullPanoWidthPixels))
        let fullW = max(2, Int((Double(meta.fullPanoWidthPixels) * scale).rounded()))
        let fullH = max(1, Int((Double(meta.fullPanoHeightPixels) * scale).rounded()))
        let cropW = max(1, Int((Double(meta.croppedAreaImageWidthPixels) * scale).rounded()))
        let cropH = max(1, Int((Double(meta.croppedAreaImageHeightPixels) * scale).rounded()))
        let left = Int((Double(meta.croppedAreaLeftPixels) * scale).rounded())
        let top = Int((Double(meta.croppedAreaTopPixels) * scale).rounded())
        // The scale only normalises the WIDTH, so a packet claiming a very tall sphere
        // (the metadata is untrusted — it rides inside whatever file was opened) would
        // otherwise ask for a canvas of any height. A real 2:1 sphere is well inside this.
        guard fullW * fullH <= maxCanvasPixels else {
            return PlatformImage.downsampled(contentsOf: url, maxPixel: Int(maxPixel))
        }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: max(cropW, cropH)]
        guard let band = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary),
              let ctx = CGContext(data: nil, width: fullW, height: fullH, bitsPerComponent: 8,
                                  bytesPerRow: fullW * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return PlatformImage.downsampled(contentsOf: url, maxPixel: Int(maxPixel))
        }
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: fullW, height: fullH))
        // CGContext origin is bottom-left; GPano top offset is from the image top.
        ctx.draw(band, in: CGRect(x: left, y: fullH - top - cropH, width: cropW, height: cropH))
        guard let cg = ctx.makeImage() else { return nil }
        #if os(iOS)
        return PlatformImage(cgImage: cg)
        #else
        return PlatformImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
    }

    /// How far a width:height ratio may stray from 2:1 and still be TAGGED as a full
    /// 360×180 sphere on export. Real equirectangular renders are 2:1 to within a few
    /// pixels (4096×2048, 4096×2050, 8000×4096 = 1.95:1). This is deliberately much
    /// tighter than the workbench's ±0.25 "offer the 360 button" test: that one only
    /// changes how Pano Owl previews the image, while the tag is written into the file
    /// and makes Photos and Vision Pro wrap it around you — at ±0.25 an ordinary 16:9
    /// photo (1.78:1) would have been saved as a 360.
    static let fullSphereAspectTolerance = 0.05

    /// True when an image of `width`×`height` is shaped like a full equirectangular sphere.
    static func isFullSphereAspect(width: Double, height: Double) -> Bool {
        height > 0 && width > 0 && abs(width / height - 2) < fullSphereAspectTolerance
    }

    /// The gallery's Save to Photos / Save to Files export: `image` as a PNG in `directory`,
    /// GPano-tagged as a full sphere when it is ~2:1. Returns the file, or nil when the
    /// image has no bitmap or the write fails.
    static func libraryExportPNG(_ image: PlatformImage,
                                 in directory: URL = FileManager.default.temporaryDirectory) -> URL? {
        guard let cg = image.cgImageValue else { return nil }
        let url = directory.appendingPathComponent("PanoOwl-\(UUID().uuidString).png")
        let spherical = isFullSphereAspect(width: Double(cg.width), height: Double(cg.height))
        return writePNG(cg, spherical: spherical, to: url) ? url : nil
    }

    /// Write `image` as PNG. When `spherical`, it's tagged as a full 360×180 equirect with
    /// GPano XMP — a bare PNG (e.g. a Twinmotion render) carries no panorama signal, so
    /// Photos and Vision Pro showed it as a flat photo even though the in-app viewer
    /// wrapped it fine.
    @discardableResult
    static func writePNG(_ image: CGImage, spherical: Bool, to url: URL) -> Bool {
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)
        else { return false }
        if spherical {
            let packet = GPanoMetadata.fullSphere(width: image.width, height: image.height).xmpPacket()
            guard let md = CGImageMetadataCreateFromXMPData(Data(packet.utf8) as CFData) else { return false }
            CGImageDestinationAddImageAndMetadata(dst, image, md, nil)
        } else {
            CGImageDestinationAddImage(dst, image, nil)
        }
        return CGImageDestinationFinalize(dst)
    }

    /// GPano metadata from the file's XMP (ImageIO surfaces XMP for PNG/HEIC/TIFF alike).
    private static func gpano(from src: CGImageSource) -> GPanoMetadata? {
        guard let meta = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
              let xmpData = CGImageMetadataCreateXMPData(meta, nil) as Data?,
              let xmp = String(data: xmpData, encoding: .utf8) else { return nil }
        return GPanoParser.parse(xmp: xmp)
    }
}
