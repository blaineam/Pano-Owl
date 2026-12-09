import Foundation
import CoreImage
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@preconcurrency import Metal
import PanoTypes
import PanoMetadata

/// The engine's memory budget, published so modules above `PanoStitch` size their own
/// work against the same number the stitcher does (and honour the same `PANO_AVAIL_MB`
/// override, which is what lets the Simulator and the memory tests pin a device-like
/// budget). One source of truth beats three approximations of `os_proc_available_memory`.
public enum PanoMemoryBudget {
    /// App-available memory before jetsam on iOS; physical RAM elsewhere.
    public static func availableBytes() -> Int { Stitcher.availBytes() }
}

/// Writes a finished **raw RGBA canvas** to an image file, routing exactly the way the
/// compositor's own encode does.
///
/// ImageIO has no strip-wise PNG/HEIC encoder: a single-image encode realises the whole
/// canvas inside `CGImageDestinationFinalize` (measured at 24 B/px for 16-bit PNG,
/// 10 B/px for a narrowed 8-bit source). So a compressed full-resolution output is
/// inherently canvas-proportional, and above what memory can hold the only honest answer
/// is a container that *can* be streamed. `StreamingTIFF` writes BigTIFF strip by strip
/// at ≈ one strip of peak, so that is where large canvases go — **explicitly**, with the
/// caller told which file it got, rather than silently shrinking the image to suit the
/// encoder.
public enum CorrectedExport {

    public struct Written: Sendable {
        public let url: URL
        public let isTIFF: Bool
    }

    /// Render and write in one step. `render` appends the canvas (top-down RGBA,
    /// `sampleBytes` per channel) to the handle it is given, from the current offset.
    ///
    /// For a TIFF-bound canvas that handle is the TIFF's own pixel block, so the edit is
    /// written to disk once. A PNG needs the whole canvas to encode from, so it is staged
    /// in `rawURL` (which the caller removes).
    public static func write(width: Int, height: Int, sampleBytes: Int,
                             rawURL: URL, destinationBase: URL,
                             render: (FileHandle) throws -> Void) throws -> Written {
        precondition(sampleBytes == 1 || sampleBytes == 2)
        let bitDepth: BitDepth = sampleBytes == 2 ? .sixteen : .eight
        guard OutOfCoreCompositor.needsStreamingEncode(width: width, height: height, bitDepth: bitDepth) else {
            FileManager.default.createFile(atPath: rawURL.path, contents: nil)
            guard let fh = try? FileHandle(forWritingTo: rawURL) else {
                throw PanoError.io("Couldn't open the edit scratch file.")
            }
            defer { try? fh.close() }
            try render(fh)
            return try encode(rawURL: rawURL, width: width, height: height,
                              sampleBytes: sampleBytes, destinationBase: destinationBase)
        }
        let url = destinationBase.deletingPathExtension().appendingPathExtension("tiff")
        let canvas = try StreamingTIFF.Canvas(url: url, width: width, height: height, bitDepth: bitDepth)
        defer { canvas.discard() }
        try canvas.pixels.handle.seek(toOffset: UInt64(canvas.pixels.dataOffset))
        try render(canvas.pixels.handle)
        try Task.checkCancellation()
        try canvas.commit(xmpPacket: nil)
        return Written(url: url, isTIFF: true)
    }

    /// `rawURL` is top-down RGBA at `sampleBytes` per channel (1 or 2). The result is
    /// written as `destinationBase` with a `.png` or `.tiff` extension.
    ///
    /// PNG, not HEIC: an edit is a *re*-encode of an already-encoded panorama, and a
    /// second lossy generation is exactly the kind of quiet quality loss this path exists
    /// to remove. (`PanoExporter.injectGPS` documents the same reasoning — a needless HEIC
    /// re-encode measured 46.4 dB PSNR against its own input.)
    public static func encode(rawURL: URL, width: Int, height: Int, sampleBytes: Int,
                              destinationBase: URL, xmpPacket: Data? = nil) throws -> Written {
        precondition(sampleBytes == 1 || sampleBytes == 2)
        let bitDepth: BitDepth = sampleBytes == 2 ? .sixteen : .eight
        let cost = width * height * OutOfCoreCompositor.imageIOBytesPerPixel(bitDepth)
        if cost > Stitcher.availBytes() / 2 {
            let url = destinationBase.deletingPathExtension().appendingPathExtension("tiff")
            try FootprintProbe.measure("edit-encode-tiff \(width)x\(height) src\(sampleBytes * 8)") {
                try StreamingTIFF.write(raw16URL: rawURL, width: width, height: height,
                                        bitDepth: bitDepth, to: url, xmpPacket: xmpPacket,
                                        sourceBits: sampleBytes * 8)
            }
            return Written(url: url, isTIFF: true)
        }
        let url = destinationBase.deletingPathExtension().appendingPathExtension("png")
        try FootprintProbe.measure("edit-encode-png \(width)x\(height) src\(sampleBytes * 8)") {
            // Map the raw canvas rather than reading it: mapped pages are clean and
            // file-backed, so ImageIO can touch all of it without any of it entering
            // `phys_footprint`. Same trick as `OutOfCoreCompositor.encodeRaw`.
            guard let mapped = try? NSData(contentsOf: rawURL, options: [.mappedIfSafe]),
                  let provider = CGDataProvider(data: mapped as CFData) else {
                throw PanoError.io("Couldn't read the edited canvas.")
            }
            let info: CGBitmapInfo = sampleBytes == 2
                ? [CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), CGBitmapInfo.byteOrder16Little]
                : [CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), CGBitmapInfo.byteOrder32Big]
            guard let cg = CGImage(width: width, height: height,
                                   bitsPerComponent: sampleBytes * 8, bitsPerPixel: sampleBytes * 32,
                                   bytesPerRow: width * 4 * sampleBytes,
                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info,
                                   provider: provider, decode: nil, shouldInterpolate: false,
                                   intent: .defaultIntent) else {
                throw PanoError.io("Couldn't build the edited canvas.")
            }
            guard let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw PanoError.io("Couldn't create the edited file.")
            }
            CGImageDestinationAddImage(dst, cg, nil)
            guard CGImageDestinationFinalize(dst) else { throw PanoError.io("Couldn't write the edited file.") }
        }
        return Written(url: url, isTIFF: false)
    }
}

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
        try FootprintProbe.measure("exporter-write \(width)x\(height)") {
            try writeImage(ci, to: url, options: options, colorSpace: outputColorSpace)
        }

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
        case .ten:
            // 10-bit HEIF proper. `.ten` used to share the `.eight` branch below, so the
            // "10-bit" preset wrote an 8-bit file from this exporter (the HDR exposure
            // fuse is what reaches it — HDRFuseOutputTests pins the depth).
            do {
                try ciContext.writeHEIF10Representation(of: ci, to: url,
                                                        colorSpace: colorSpace, options: [:])
            } catch {
                throw PanoError.io("Couldn't write 10-bit HEIF: \(error.localizedDescription)")
            }
        case .eight:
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

    /// How a geotag got attached — the re-encoding path is a fallback that should
    /// never fire for the formats the pipeline produces, so tests pin it.
    enum GPSInjection: String, Sendable { case lossless, reencoded, failed }

    /// Write GPS (lat/lon/alt/heading) EXIF into the file **without touching the
    /// pixels**.
    ///
    /// This used to re-encode the finished panorama through
    /// `CGImageDestinationAddImage` just to carry a metadata field. For the default
    /// HEIC output that meant a second generation of lossy compression on every
    /// geotagged export — measured at 46.4 dB PSNR (mean |Δ| 0.81/channel, max 13)
    /// against the pre-injection file, i.e. users who geotagged got a
    /// measurably worse image than users who didn't, for a reason they could never
    /// guess. It also realized the whole canvas in RAM (3.9 B/px on HEIC,
    /// 8 B/px on 16-bit PNG), a second full-canvas peak right after the encoder's.
    /// PNG, being a lossless codec, only ever paid the memory half of that.
    ///
    /// Two lossless techniques, picked by container:
    ///
    /// * **HEIC (and anything else ImageIO can rewrite in place)** —
    ///   `CGImageDestinationCopyImageSource` with a mutated copy of the source's own
    ///   `CGImageMetadata`, exactly like `injectGPano`. Note `kCGImageDestinationMergeMetadata`
    ///   is deliberately **false** here: with merge on, ImageIO silently drops the GPS
    ///   IFD (measured). Merging is unnecessary anyway — the metadata we hand it is a
    ///   copy of what's already in the file.
    /// * **PNG** — the EXIF block is spliced in as an `eXIf` chunk by `PNGMetadataWriter`.
    ///   ImageIO *can* metadata-rewrite a PNG, but the result can never afterwards
    ///   receive an XMP chunk, which silently destroys the GPano packet `injectGPano`
    ///   writes next. The splice also seeds an XMP chunk for the same reason.
    ///
    /// Both leave the encoded image data byte-identical, so this is order-independent
    /// with `injectGPano` — but the export still runs GPS first, and `GeoAnd360Tests`
    /// pins that a geotag and a GPano packet survive together, in either order, in
    /// every format. Peak cost is now 0.33 B/px instead of 3.9.
    @discardableResult
    static func injectGPS(_ geo: PanoGeoTag, into url: URL) -> GPSInjection {
        // `Int(_:)`/`UInt32(_:)` in the EXIF/XMP serializers trap on non-finite or
        // out-of-range values; a geotag that cannot be real is not written.
        guard let lat = geo.latitude, let lon = geo.longitude,
              lat.isFinite, lon.isFinite, abs(lat) <= 90, abs(lon) <= 180,
              geo.altitude.map({ $0.isFinite && abs($0) < 1e6 }) ?? true,
              geo.headingDegrees.map({ $0.isFinite && abs($0) < 1e6 }) ?? true,
              let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(src) else { return .failed }
        let isPNG = UTType(type as String)?.conforms(to: .png) ?? false
        let wrote = isPNG
            ? spliceGPSChunks(lat: lat, lon: lon, geo: geo, into: url)
            : copyGPSMetadata(lat: lat, lon: lon, geo: geo, from: src, type: type, into: url)
        // Trust nothing: confirm the geotag actually reads back before declaring the
        // lossless path good. Reading properties doesn't decode pixels, so this is cheap.
        if wrote, readsBackGPS(url) { return .lossless }
        return reencodeWithGPS(lat: lat, lon: lon, geo: geo, into: url) ? .reencoded : .failed
    }

    /// EXIF GPS as ImageIO property keys.
    private static func gpsProperties(lat: Double, lon: Double, geo: PanoGeoTag) -> [CFString: Any] {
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
        return gps
    }

    /// Metadata-only rewrite: pixel data is copied, never decoded or re-compressed.
    private static func copyGPSMetadata(lat: Double, lon: Double, geo: PanoGeoTag,
                                        from src: CGImageSource, type: CFString, into url: URL) -> Bool {
        // Start from the file's own metadata so nothing already written (an XMP
        // packet, TIFF fields) is lost when we hand this back as the whole record.
        let md = CGImageSourceCopyMetadataAtIndex(src, 0, nil)
            .flatMap { CGImageMetadataCreateMutableCopy($0) } ?? CGImageMetadataCreateMutable()
        var props = gpsProperties(lat: lat, lon: lon, geo: geo)
        // Altitude and image direction are EXIF RATIONALs. Handed a number, ImageIO
        // writes denominator 1 and TRUNCATES the fraction (12.5 m → 12, a 359.5°
        // heading → 359); handed the rational as a string it keeps it.
        func rational(_ v: Double) -> String { "\(Int((abs(v) * 100).rounded()))/100" }
        if let alt = geo.altitude { props[kCGImagePropertyGPSAltitude] = rational(alt) }
        if let h = geo.headingDegrees { props[kCGImagePropertyGPSImgDirection] = rational(h) }
        for (key, value) in props {
            guard CGImageMetadataSetValueMatchingImageProperty(
                md, kCGImagePropertyGPSDictionary, key, value as CFTypeRef) else { return false }
        }
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".gps-\(UUID().uuidString).\(url.pathExtension)")
        guard let dst = CGImageDestinationCreateWithURL(tmp as CFURL, type, 1, nil) else { return false }
        let options: [CFString: Any] = [
            kCGImageDestinationMergeMetadata: false,
            kCGImageDestinationMetadata: md,
        ]
        guard CGImageDestinationCopyImageSource(dst, src, options as CFDictionary, nil) else {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
        return (try? FileManager.default.replaceItemAt(url, withItemAt: tmp)) != nil
    }

    /// PNG: splice the EXIF block in as a chunk, streaming the rest of the file
    /// through untouched (bounded memory, whatever the canvas size).
    private static func spliceGPSChunks(lat: Double, lon: Double, geo: PanoGeoTag, into url: URL) -> Bool {
        let exif = ExifGPS(latitude: lat, longitude: lon,
                           altitude: geo.altitude, headingDegrees: geo.headingDegrees)
        return ((try? PNGMetadataWriter.insert(exif: exif.tiffBlock(),
                                               xmpIfAbsent: exif.xmpPacket(), into: url)) ?? false)
    }

    private static func readsBackGPS(_ url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] else { return false }
        return gps[kCGImagePropertyGPSLatitude] != nil && gps[kCGImagePropertyGPSLongitude] != nil
    }

    /// Last resort for a container neither lossless technique handles: decode and
    /// re-encode, merging GPS into the existing properties. Lossy on lossy formats
    /// and canvas-proportional in memory — that's why it's the fallback and why
    /// `injectGPS` reports which path ran. Not private so `GeoTagTests` can measure
    /// it as the control the lossless paths are compared against.
    static func reencodeWithGPS(lat: Double, lon: Double, geo: PanoGeoTag, into url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(src),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return false }
        // Keep whatever properties the encoder wrote (EXIF dims, color model…)
        // and add GPS — replacing the dict wholesale would strip them.
        var props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        props[kCGImagePropertyGPSDictionary] = gpsProperties(lat: lat, lon: lon, geo: geo)
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, type, 1, nil) else { return false }
        CGImageDestinationAddImage(dst, image, props as CFDictionary)
        return CGImageDestinationFinalize(dst)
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
