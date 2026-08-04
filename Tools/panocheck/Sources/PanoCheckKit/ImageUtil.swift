import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers
import CryptoKit

/// Image helpers for the report and the determinism check.
///
/// Everything here is macOS/ImageIO-only, which is fine: `panocheck` is a
/// developer tool that runs on a Mac, never in the shipping app.
public enum ImageUtil {

    // MARK: Previews

    /// A downsampled JPEG of a panorama, base64-encoded as a `data:` URI.
    ///
    /// The contact sheet must be a single file you can mail to yourself or open
    /// from a CI artefact with no server and no sidecar images, so previews are
    /// inlined. `maxPixel` is the long side; 900 px keeps a 40-case sheet in the
    /// low tens of MB while still showing a torn seam.
    public static func previewDataURI(for url: URL, maxPixel: Int = 900,
                                      quality: Double = 0.62) -> String? {
        guard let cg = thumbnail(url, maxPixel: maxPixel) else { return nil }
        guard let data = CFDataCreateMutable(nil, 0),
              let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        let base64 = (data as Data).base64EncodedString()
        return "data:image/jpeg;base64,\(base64)"
    }

    public static func thumbnail(_ url: URL, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Pixel dimensions without decoding the image.
    public static func dimensions(_ url: URL) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }

    /// Camera make/model + focal length from the first frame, used to prefill a
    /// scaffolded manifest's `camera` field.
    public static func cameraDescription(_ url: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        else { return nil }
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        var parts: [String] = []
        if let model = tiff[kCGImagePropertyTIFFModel] as? String {
            parts.append(model.trimmingCharacters(in: .whitespaces))
        } else if let make = tiff[kCGImagePropertyTIFFMake] as? String {
            parts.append(make.trimmingCharacters(in: .whitespaces))
        }
        if let f35 = exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? Double, f35 > 0 {
            parts.append("\(Int(f35))mm-equiv")
        } else if let f = exif[kCGImagePropertyExifFocalLength] as? Double, f > 0 {
            parts.append(String(format: "%.1fmm", f))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    // MARK: Digests (determinism)

    /// SHA-256 of the file's bytes.
    ///
    /// Advisory only for the determinism gate: an exporter is entitled to write a
    /// timestamp into the container without a single pixel changing, and failing
    /// the corpus for that would train people to ignore it.
    public static func byteDigest(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "unreadable" }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            // Read in chunks inside an autorelease pool: FileHandle.readData
            // retains every returned Data until the pool drains, which on a
            // gigapixel TIFF means holding the whole file in memory.
            let chunk: Data? = autoreleasepool {
                let d = try? handle.read(upToCount: 4 << 20)
                return (d?.isEmpty ?? true) ? nil : d
            }
            guard let chunk else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// SHA-256 of the DECODED pixels — the real determinism gate.
    ///
    /// Panoramas can be enormous, so anything above `fullDecodeMegapixelCap` is
    /// hashed at a 4096 px downsample instead; the digest is prefixed so a
    /// scorecard never compares a full-res digest against a downsampled one.
    public static func pixelDigest(_ url: URL, fullDecodeMegapixelCap: Double = 80) -> String {
        let dims = dimensions(url)
        let mp = dims.map { Double($0.width * $0.height) / 1e6 } ?? .infinity
        let downsampled = mp > fullDecodeMegapixelCap
        let image: CGImage?
        if downsampled {
            image = thumbnail(url, maxPixel: 4096)
        } else if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
            image = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
        } else {
            image = nil
        }
        guard let image, let data = image.dataProvider?.data else { return "undecodable" }
        var hasher = SHA256()
        hasher.update(data: data as Data)
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (downsampled ? "ds4096:" : "full:") + digest
    }
}
