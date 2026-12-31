import Foundation
import CoreImage
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@preconcurrency import Metal
import PanoTypes
import PanoMetadata

/// Turns the blended canvas texture into a file: optional auto inset-crop to the
/// covered region, bit-depth-aware encoding, and GPano metadata for spherical
/// panoramas (so web viewers / Photos / Vision Pro orient them on the equator).
struct PanoExporter {

    /// Placement of the exported canvas within the full equirectangular sphere
    /// (OpenCV warper coords). Drives the GPano CroppedArea fields for an
    /// equatorial band.
    struct SphereInfo { let scale: Double; let originX: Int; let originY: Int }

    let ciContext: CIContext

    init(device: MTLDevice) {
        self.ciContext = CIContext(mtlDevice: device, options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB) as Any,
        ])
    }

    struct Output { let url: URL; let width: Int; let height: Int }

    func export(texture: MTLTexture,
                to url: URL,
                options: StitchOptions,
                autoCrop: Bool,
                sphere: SphereInfo? = nil) throws -> Output {
        // The canvas texture holds sRGB-ENCODED samples (the source frames were
        // ingested as sRGB bytes and the fuse/blend math is a spatial weighted
        // average — it never linearizes). Tag the CIImage as sRGB so CoreImage
        // decodes it correctly into the working space; writing back to sRGB is then
        // an identity round-trip. (Without the tag, CoreImage treats the float
        // samples as linear and re-encodes them to sRGB on write — a one-way gamma
        // boost that pushed mid-grey 128 → ~200.)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        guard var ci = CIImage(mtlTexture: texture, options: [.colorSpace: srgb]) else {
            throw PanoError.io("Couldn't read the blended canvas.")
        }
        // CIImage(mtlTexture:) already maps texel (0,0) to the image's top-left in
        // the rendered output, so no vertical flip is needed here — the retired flip
        // turned the fused panorama upside-down. Just normalize the extent origin.
        ci = ci.transformed(by: CGAffineTransform(translationX: -ci.extent.origin.x,
                                                  y: -ci.extent.origin.y))

        if autoCrop, let cropped = autoCropRect(in: ci) {
            ci = ci.cropped(to: cropped)
            ci = ci.transformed(by: CGAffineTransform(translationX: -ci.extent.origin.x,
                                                      y: -ci.extent.origin.y))
        }

        let width = Int(ci.extent.width.rounded())
        let height = Int(ci.extent.height.rounded())
        guard width > 0, height > 0 else { throw PanoError.io("Empty panorama after crop.") }

        let outputColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        try writeImage(ci, to: url, options: options, colorSpace: outputColorSpace)

        // Equirectangular panoramas get GPano XMP so web viewers, Photos, and
        // Vision Pro render them as 360 and place the equatorial band correctly.
        if options.projection == .spherical, let sphere {
            try? Self.injectEquirectGPano(into: url, width: width, height: height, sphere: sphere)
        }
        return Output(url: url, width: width, height: height)
    }

    // MARK: - Encoding

    private func writeImage(_ ci: CIImage, to url: URL,
                            options: StitchOptions, colorSpace: CGColorSpace) throws {
        switch options.bitDepth {
        case .sixteen:
            // 16-bit PNG preserves high-bit-depth sources through the pipeline.
            let fmt = CIFormat.RGBA16
            do {
                try ciContext.writePNGRepresentation(of: ci, to: url, format: fmt,
                                                     colorSpace: colorSpace, options: [:])
            } catch {
                throw PanoError.io("Couldn't write 16-bit PNG: \(error.localizedDescription)")
            }
        case .ten, .eight:
            do {
                try ciContext.writeHEIFRepresentation(of: ci, to: url, format: .RGBA8,
                                                      colorSpace: colorSpace, options: [:])
            } catch {
                // HEIF can be unavailable on some configs — fall back to PNG8.
                try? ciContext.writePNGRepresentation(of: ci, to: url, format: .RGBA8,
                                                      colorSpace: colorSpace, options: [:])
            }
        }
    }

    // MARK: - Auto inset crop

    /// Largest filled axis-aligned rect estimate: trims fully-transparent borders.
    private func autoCropRect(in ci: CIImage) -> CGRect? {
        // Use Core Image's alpha bounding region: render a small alpha map and
        // find the tight bbox of covered pixels.
        let extent = ci.extent
        guard extent.width >= 2, extent.height >= 2 else { return nil }
        // CIAreaAlphaWeightedHistogram-free approach: sample a downscaled alpha mask.
        let scale = min(1, 512 / max(extent.width, extent.height))
        let small = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let w = Int(small.extent.width.rounded()), h = Int(small.extent.height.rounded())
        guard w > 1, h > 1 else { return nil }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        ciContext.render(small, toBitmap: &bytes, rowBytes: w * 4,
                         bounds: small.extent, format: .RGBA8, colorSpace: nil)
        var minX = w, minY = h, maxX = 0, maxY = 0
        for y in 0..<h {
            for x in 0..<w where bytes[(y * w + x) * 4 + 3] > 8 {
                minX = min(minX, x); minY = min(minY, y)
                maxX = max(maxX, x); maxY = max(maxY, y)
            }
        }
        guard maxX > minX, maxY > minY else { return nil }
        // Map back to full-res extent coordinates.
        let inv = 1 / scale
        return CGRect(x: extent.origin.x + CGFloat(minX) * inv,
                      y: extent.origin.y + CGFloat(minY) * inv,
                      width: CGFloat(maxX - minX + 1) * inv,
                      height: CGFloat(maxY - minY + 1) * inv)
    }

    // MARK: - GPano XMP injection

    /// GPano CroppedArea/FullPano fields for an equirectangular band — shared by the
    /// ImageIO injection (PNG/HEIC) and the streaming BigTIFF's XMP tag.
    static func equirectGPanoMeta(width: Int, height: Int,
                                  sphere: SphereInfo, heading: Double? = nil) -> GPanoMetadata {
        let fullW = Int((2 * Double.pi * sphere.scale).rounded())
        let fullH = Int((Double.pi * sphere.scale).rounded())
        let left = min(max(sphere.originX + fullW / 2, 0), max(fullW - width, 0))
        // The out-of-core compositor writes rows top-down in warper coords (y grows
        // downward from the sphere top), so the cropped-area top offset is direct.
        // (The old flip here came from the retired CIImage export path — it pushed an
        // aimed-down band ABOVE the horizon, the "panorama floats way too high" bug.)
        let top = min(max(sphere.originY + fullH / 2, 0), max(fullH - height, 0))
        return GPanoMetadata(
            fullPanoWidthPixels: max(fullW, width),
            fullPanoHeightPixels: max(fullH, height),
            croppedAreaImageWidthPixels: width,
            croppedAreaImageHeightPixels: height,
            croppedAreaLeftPixels: left,
            croppedAreaTopPixels: top,
            poseHeadingDegrees: heading)
    }

    /// Compute the GPano CroppedArea/FullPano fields for an equirectangular band
    /// and embed them. Static so the out-of-core path can call it after encoding.
    static func injectEquirectGPano(into url: URL, width: Int, height: Int,
                                    sphere: SphereInfo, heading: Double? = nil) throws {
        try injectGPano(equirectGPanoMeta(width: width, height: height,
                                          sphere: sphere, heading: heading), into: url)
    }

    /// Write GPS (lat/lon/alt/heading) EXIF into the file via a **lossless
    /// metadata-only rewrite** — the same `CGImageDestinationCopyImageSource`
    /// trick as `injectGPano`, so the pixels are copied byte-for-byte instead of
    /// decoded and re-encoded.
    ///
    /// This used to be a full ImageIO re-encode (`CreateImageAtIndex` +
    /// `AddImage` + `Finalize`), which realized the whole panorama a second time:
    /// `FootprintProbe` measured a single encode of the 12449×8091 (100 MP)
    /// canvas transiently allocating ~1.6 GB inside `CGImageDestinationFinalize`,
    /// so every geotagged export paid that peak TWICE (once in
    /// `OutOfCoreCompositor.encodeRaw`, once here) — plus a second lossy HEIC
    /// generation. The metadata copy has no such peak.
    ///
    /// The `merge` flag is load-bearing and container-dependent: with
    /// `kCGImageDestinationMergeMetadata: true` the HEIC writer silently DROPS
    /// `exif:`-namespace tags (GPano's own namespace survives merge fine, which
    /// is why `injectGPano` can use it), and the file comes back with no GPS
    /// dictionary at all. Replace mode writes them. To make replace safe we seed
    /// the metadata from the source's own tags, so replacing loses nothing —
    /// including a GPano packet written earlier.
    ///
    /// The readback is verified; if a container ever refuses the metadata path
    /// entirely we fall back to the old re-encode rather than silently dropping
    /// the geotag. Verified against HEIC/JPEG/PNG, so the fallback is cold in
    /// practice — it exists for platform/format drift.
    static func injectGPS(_ geo: PanoGeoTag, into url: URL) {
        guard let lat = geo.latitude, let lon = geo.longitude else { return }
        if writeGPSMetadata(lat: lat, lon: lon, geo: geo, into: url),
           readsBackGPS(lat: lat, from: url) { return }
        reencodeWithGPS(lat: lat, lon: lon, geo: geo, into: url)
    }

    /// EXIF GPS coordinates travel through XMP as `"DDD,MM.mmmK"` (degrees, decimal
    /// minutes, hemisphere letter) — ImageIO's own writer emits exactly this form,
    /// and it's what its XMP→EXIF mapping parses back into the GPS dictionary.
    private static func gpsDMS(_ v: Double, positive: String, negative: String) -> String {
        let a = abs(v)
        let degrees = Int(a)
        let minutes = (a - Double(degrees)) * 60
        return "\(degrees),\(String(format: "%.6f", minutes))\(v >= 0 ? positive : negative)"
    }

    /// Scalar EXIF GPS fields are rationals in XMP (`"50/1"`). A fixed 1000
    /// denominator keeps sub-metre altitude and fractional headings exact enough.
    private static func gpsRational(_ v: Double) -> String {
        let den = 1000.0
        return "\(Int((abs(v) * den).rounded()))/\(Int(den))"
    }

    /// The metadata-only path. Returns false only if ImageIO refused the copy.
    private static func writeGPSMetadata(lat: Double, lon: Double,
                                         geo: PanoGeoTag, into url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(src) else { return false }
        // Seed from the file's existing tags so the replace-mode write below is
        // additive in effect: GPano, EXIF dims, everything already there survives.
        let md = CGImageSourceCopyMetadataAtIndex(src, 0, nil)
            .flatMap { CGImageMetadataCreateMutableCopy($0) } ?? CGImageMetadataCreateMutable()
        CGImageMetadataRegisterNamespaceForPrefix(md, kCGImageMetadataNamespaceExif,
                                                  kCGImageMetadataPrefixExif, nil)
        func set(_ key: String, _ value: String) {
            CGImageMetadataSetValueWithPath(md, nil, "exif:\(key)" as CFString, value as CFString)
        }
        set("GPSLatitude", gpsDMS(lat, positive: "N", negative: "S"))
        set("GPSLatitudeRef", lat >= 0 ? "N" : "S")
        set("GPSLongitude", gpsDMS(lon, positive: "E", negative: "W"))
        set("GPSLongitudeRef", lon >= 0 ? "E" : "W")
        if let alt = geo.altitude {
            // GPSAltitude is unsigned; the ref carries the sign (0 above sea level, 1 below).
            set("GPSAltitude", gpsRational(alt))
            set("GPSAltitudeRef", alt >= 0 ? "0" : "1")
        }
        if let h = geo.headingDegrees {
            set("GPSImgDirection", gpsRational(h))
            set("GPSImgDirectionRef", "T")   // true north, not magnetic
        }

        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".gps-\(UUID().uuidString).\(url.pathExtension)")
        guard let dst = CGImageDestinationCreateWithURL(tmp as CFURL, type, 1, nil) else { return false }
        let options: [CFString: Any] = [
            kCGImageDestinationMergeMetadata: false,   // see note above: merge drops exif: on HEIC
            kCGImageDestinationMetadata: md,
        ]
        guard CGImageDestinationCopyImageSource(dst, src, options as CFDictionary, nil) else {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
        guard (try? FileManager.default.replaceItemAt(url, withItemAt: tmp)) != nil else {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
        return true
    }

    /// Cheap confirmation that the XMP→EXIF mapping actually produced a GPS
    /// dictionary — reads properties only, never decodes pixels.
    private static func readsBackGPS(lat: Double, from url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
              let readLat = gps[kCGImagePropertyGPSLatitude] as? Double else { return false }
        return abs(readLat - abs(lat)) < 0.001
    }

    /// Fallback only: the old full re-encode. Realizes the whole image (see the
    /// footprint note on `injectGPS`) and drops any XMP already in the file, so
    /// it stays the last resort and must run before `injectGPano`.
    private static func reencodeWithGPS(lat: Double, lon: Double,
                                        geo: PanoGeoTag, into url: URL) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(src),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
        var gps: [CFString: Any] = [
            kCGImagePropertyGPSLatitude: abs(lat),
            kCGImagePropertyGPSLatitudeRef: lat >= 0 ? "N" : "S",
            kCGImagePropertyGPSLongitude: abs(lon),
            kCGImagePropertyGPSLongitudeRef: lon >= 0 ? "E" : "W",
        ]
        if let alt = geo.altitude {
            gps[kCGImagePropertyGPSAltitude] = abs(alt)
            gps[kCGImagePropertyGPSAltitudeRef] = alt >= 0 ? 0 : 1
        }
        if let h = geo.headingDegrees {
            gps[kCGImagePropertyGPSImgDirection] = h
            gps[kCGImagePropertyGPSImgDirectionRef] = "T"
        }
        // Keep whatever properties the encoder wrote (EXIF dims, color model…)
        // and add GPS — replacing the dict wholesale would strip them.
        var props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        props[kCGImagePropertyGPSDictionary] = gps
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, type, 1, nil) else { return }
        CGImageDestinationAddImage(dst, image, props as CFDictionary)
        CGImageDestinationFinalize(dst)
    }

    /// Embed the GPano fields as XMP via a **lossless metadata-only rewrite**
    /// (`CGImageDestinationCopyImageSource` + merge): pixel data is copied, not
    /// re-encoded (no second HEIC generation loss), and every existing property —
    /// EXIF pixel dimensions, GPS, color profile — survives. This is what makes
    /// visionOS panorama environments / Photos / web viewers treat the export as
    /// a 360: ProjectionType + Full/CroppedArea dims + (optional) full pose.
    static func injectGPano(_ meta: GPanoMetadata, into url: URL) throws {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(src) else { return }

        let md = CGImageMetadataCreateMutable()
        let ns = GPanoMetadata.namespaceURI as CFString
        CGImageMetadataRegisterNamespaceForPrefix(md, ns, "GPano" as CFString, nil)
        func set(_ key: String, _ value: String) {
            CGImageMetadataSetValueWithPath(md, nil, "GPano:\(key)" as CFString, value as CFString)
        }
        set("ProjectionType", meta.projectionType)
        set("UsePanoramaViewer", meta.usePanoramaViewer ? "True" : "False")
        set("FullPanoWidthPixels", String(meta.fullPanoWidthPixels))
        set("FullPanoHeightPixels", String(meta.fullPanoHeightPixels))
        set("CroppedAreaImageWidthPixels", String(meta.croppedAreaImageWidthPixels))
        set("CroppedAreaImageHeightPixels", String(meta.croppedAreaImageHeightPixels))
        set("CroppedAreaLeftPixels", String(meta.croppedAreaLeftPixels))
        set("CroppedAreaTopPixels", String(meta.croppedAreaTopPixels))
        // Full pose, per the Photo Sphere spec (heading 0–360 from North, pitch
        // -90…90, roll level-horizon 0). Previously only heading was written.
        if let h = meta.poseHeadingDegrees { set("PoseHeadingDegrees", String(h)) }
        if let p = meta.posePitchDegrees { set("PosePitchDegrees", String(p)) }
        if let r = meta.poseRollDegrees { set("PoseRollDegrees", String(r)) }

        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".gpano-\(UUID().uuidString).\(url.pathExtension)")
        guard let dst = CGImageDestinationCreateWithURL(tmp as CFURL, type, 1, nil) else { return }
        let options: [CFString: Any] = [
            kCGImageDestinationMergeMetadata: true,   // keep existing EXIF/XMP, add GPano
            kCGImageDestinationMetadata: md,
        ]
        var err: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(dst, src, options as CFDictionary, &err) else {
            try? FileManager.default.removeItem(at: tmp)
            throw PanoError.io("Couldn't write GPano metadata: "
                + ((err?.takeRetainedValue()).map { String(describing: $0) } ?? "unknown"))
        }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
    }
}
