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

    /// Full-resolution source decodes this ingest has performed — **the thermal
    /// number**. The compositor's `sourceLoads` counts LRU misses; this counts the
    /// JPEG decode + RGBA8 conversion those misses actually paid for, which the
    /// decode-once scratch (`SourceScratch`) collapses from one-per-tile-visit to
    /// one-per-frame. Registration's small working decodes are deliberately not
    /// counted — only the full-resolution loads the compose loop drives.
    ///
    /// A reference so it survives the struct being copied into loader closures, and
    /// PER-RUN rather than process-wide: Swift Testing runs suites concurrently, and
    /// a global would let any neighbouring stitch land in a decode-count assertion
    /// (the same hazard `MemoryMeasurementGate` exists for).
    let fullDecodes = Counter()

    init(device: MTLDevice?) {
        self.device = device
    }

    /// Minimal thread-safe tally.
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func bump() { lock.lock(); n += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return n }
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
        fullDecodes.bump()
        let cg = try loadWorkingCGImage(url: url, maxLongSide: cap)
        let tex = try makeTexture(from: cg)
        return (tex, cg.width, cg.height)
    }

    /// CPU-backend twin of `loadFullTexture`: the SAME decode (same cap, same
    /// RGBA8 layout and top-left orientation the texture upload uses), returned
    /// as a plain buffer for the CPU compositor.
    func loadFullCPU(url: URL, cap: Int = 16384) throws -> CPUCompute.Image {
        fullDecodes.bump()
        let cg = try loadWorkingCGImage(url: url, maxLongSide: cap)
        return CPUCompute.Image(pixels: try decodeRGBA8(from: cg), width: cg.width, height: cg.height)
    }

    // MARK: - Decode-once scratch (see `SourceScratch`)

    /// Rebuild a source texture from an already-decoded, already-gain-corrected
    /// RGBA8 scratch file — the reload half of the decode-once path.
    ///
    /// The file is **memory-mapped**, not read: mapped pages are clean and
    /// file-backed, so they never enter `phys_footprint` (the metric jetsam kills
    /// on) however much of the frame the upload touches. The transient cost of a
    /// reload is therefore the texture alone (~195 MB on a 48.8 MP frame) instead
    /// of the decode path's CGImage backing + staging array + texture (~585 MB).
    /// Same trick, same reason, as `OutOfCoreCompositor.encodeRaw`.
    ///
    /// The descriptor matches `makeTexture(from:)` exactly (rgba8Unorm, `.shared`,
    /// shaderRead+shaderWrite), and the bytes are the ones `writeScratch` copied
    /// straight out of the texture the decode path produced — so the kernels see
    /// the identical texture either way.
    func loadScratchTexture(url: URL, width w: Int, height h: Int) throws -> MTLTexture {
        let mapped = try NSData(contentsOf: url, options: [.mappedIfSafe])
        guard mapped.count == w * h * 4 else { throw PanoError.io("Source scratch is the wrong size.") }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                            width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        guard let tex = device?.makeTexture(descriptor: desc) else {
            throw PanoError.io("Couldn't allocate source texture.")
        }
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                    withBytes: mapped.bytes, bytesPerRow: w * 4)
        return tex
    }

    /// CPU twin of `loadScratchTexture`. The `Image` has to own a `[UInt8]` (that is
    /// what every `CPUCompute` kernel indexes), so one copy out of the mapping is
    /// unavoidable — but it is still half the decode path's transient (no CGImage
    /// backing alongside it) and skips the JPEG decode and the gain pass entirely.
    func loadScratchCPU(url: URL, width w: Int, height h: Int) throws -> CPUCompute.Image {
        let mapped = try NSData(contentsOf: url, options: [.mappedIfSafe])
        let count = w * h * 4
        guard mapped.count == count else { throw PanoError.io("Source scratch is the wrong size.") }
        let px = [UInt8](unsafeUninitializedCapacity: count) { buf, initialized in
            memcpy(buf.baseAddress!, mapped.bytes, count)
            initialized = count
        }
        return CPUCompute.Image(pixels: px, width: w, height: h)
    }

    /// Copy a source texture's pixels out to `url`, **band by band**, so the write
    /// costs a few MB of transient rather than a second full-frame staging buffer.
    static func writeScratch(texture tex: MTLTexture, to url: URL) throws {
        let w = tex.width, h = tex.height, rowBytes = w * 4
        let rows = max(1, (4 * 1_048_576) / max(1, rowBytes))   // ~4 MB bands
        var band = [UInt8](repeating: 0, count: rows * rowBytes)
        try writeStream(to: url) { fh in
            var y = 0
            while y < h {
                let n = min(rows, h - y)
                band.withUnsafeMutableBytes { raw in
                    tex.getBytes(raw.baseAddress!, bytesPerRow: rowBytes,
                                 from: MTLRegionMake2D(0, y, w, n), mipmapLevel: 0)
                }
                try band.withUnsafeBytes { raw in
                    try fh.write(contentsOf: UnsafeRawBufferPointer(start: raw.baseAddress!, count: n * rowBytes))
                }
                y += n
            }
        }
    }

    /// CPU twin of `writeScratch` — the pixels are already in RAM, so this streams
    /// straight out of the array without materialising a second copy.
    static func writeScratch(image img: CPUCompute.Image, to url: URL) throws {
        let rowBytes = img.width * 4
        let chunk = max(1, (4 * 1_048_576) / max(1, rowBytes)) * rowBytes
        try writeStream(to: url) { fh in
            try img.pixels.withUnsafeBytes { raw in
                var off = 0
                while off < raw.count {
                    let n = min(chunk, raw.count - off)
                    try fh.write(contentsOf: UnsafeRawBufferPointer(start: raw.baseAddress! + off, count: n))
                    off += n
                }
            }
        }
    }

    /// Create/truncate `url` and hand a file handle to `body`, closing it on every
    /// exit path. A partially written scratch file must not survive a failed write
    /// (a short file would be silently loaded as a wrong-size frame), so the file is
    /// removed if `body` throws.
    private static func writeStream(to url: URL, _ body: (FileHandle) throws -> Void) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: url) else {
            throw PanoError.io("Couldn't open source scratch for writing.")
        }
        do {
            try body(fh)
            try fh.close()
        } catch {
            try? fh.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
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

    /// Deterministic RGBA8 decode (premultipliedLast + byteOrder32Big) — the single
    /// source of truth both backends load pixels through.
    ///
    /// **The buffer this returns is BOTTOM-UP**: row 0 holds the image's *last*
    /// scanline. That is the opposite of what this comment claimed for years, and it is
    /// the flip below that causes it — probed with an image whose top and bottom rows
    /// differ, a plain `CGContext.draw` already lands the image's TOP scanline in row 0
    /// (the bitmap backing store is top-down even though CoreGraphics' drawing space is
    /// bottom-left), and `translateBy(0, h) + scaleBy(1, -1)` inverts it.
    ///
    /// Nothing here is broken: `makeTexture(from:)` uploads this buffer as-is and every
    /// consumer — registration, the warp kernels, `CVBackend.topLeftRGBA` — agrees on
    /// the same convention, so the round trip is consistent. But the comment was wrong,
    /// and a wrong comment about *this* is expensive: the same misreading shipped a
    /// mirrored `EquirectReorient` and a `cropTop`/`cropBottom` swap in
    /// `CorrectionModel.autoInscribe`. `CorrectionGeometryTests.conventionProbe` pins
    /// the measurement so the next person does not have to re-derive it.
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
        ctx.translateBy(x: 0, y: CGFloat(h))   // flips the backing store to BOTTOM-UP
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        return data
    }
}

/// **Decode once, then map** — the compositor's source cache below the LRU.
///
/// ## The problem it removes
///
/// `compositeStreaming` visits every overlapping source once per output TILE, and
/// its LRU holds nowhere near a tile's working set: on the 232 MP / 16-frame
/// capture the cache budget (12% of live memory, 350 MB) held exactly ONE 195 MB
/// frame while the densest tiles overlapped eleven. An LRU on a cyclic access
/// pattern has a 0% hit rate below full residency, so the measured result was
/// **1069 decodes for 1090 source-visits across 227 tiles — a 98% miss rate**, i.e.
/// 67× more decoding than the job contains. Each of those is a full 48.8 MP JPEG
/// decode plus RGBA8 conversion plus a texture upload, and that sustained ISP/CPU
/// load — not the blend arithmetic — is what cooked an iPhone 17 Pro Max and
/// stretched the compose to ~15 minutes. Growing the cache does not help (still 0%
/// below full residency) and reordering the per-tile source loop would change
/// deghost tie-breaking and float accumulation order, which is exactly what the
/// bit-identity tests forbid.
///
/// ## What it does instead
///
/// The first time a frame is loaded it is decoded and exposure-corrected as before,
/// and the resulting RGBA8 pixels are copied out to a scratch file in the stitch's
/// work directory. Every later load maps that file and uploads it. Decodes collapse
/// to one per frame, and so does the exposure-gain pass (the scratch stores
/// **post-gain** pixels — nothing mutates a source between loads, and the gains are
/// solved long before the first tile).
///
/// ## Why it cannot change a pixel
///
/// The scratch holds the exact bytes the decode path produced — copied out of the
/// source texture / CPU image after the gain pass and re-uploaded verbatim — so the
/// same bytes reach the same kernels in the same order. Nothing about batching,
/// visit order, or accumulation changes.
///
/// ## Why it also lowers memory
///
/// Reloads map the file instead of decoding it: clean, file-backed pages never
/// enter `phys_footprint`, so a reload's transient is the texture alone (~195 MB)
/// rather than CGImage backing + staging array + texture (~585 MB).
///
/// ## Why it is optional
///
/// It costs real disk — ~3.1 GB for that capture, on top of the ~1.85 GB raw canvas
/// the out-of-core path already streams — and this app deliberately avoids
/// gratuitous writes (see `Stitcher.inMemoryBudgetBytes`: iOS jetsams on disk-write
/// volume). So it is gated on free space up front, gives up silently if a write ever
/// fails, and every path degrades to the ordinary decode-per-tile loader rather than
/// failing the stitch. The files live in the work directory the stitch already
/// removes in a `defer`.
final class SourceScratch: @unchecked Sendable {

    /// One decoded frame on disk.
    struct Entry {
        let url: URL
        let width: Int, height: Int
    }

    private let dir: URL
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var nextID = 0
    private var live = true

    /// Frames written to scratch (== decodes performed, once this is enabled).
    private(set) var writes = 0
    /// Loads served from scratch — the decodes that did NOT happen.
    private(set) var reuses = 0
    /// Bytes committed to disk.
    private(set) var bytesWritten = 0
    /// Set when a write failed and caching was abandoned mid-compose.
    private(set) var abandoned: String?

    /// Floor on the headroom left free beyond the scratch itself.
    static let minimumFreeReserveBytes = 3 * 1_024 * 1_024 * 1_024

    /// Headroom the gate insists on leaving beyond the scratch: enough for the raw
    /// canvas the out-of-core path streams, the encode, and whatever else shares the
    /// volume. Scaled with the job — the crash capture's 3.1 GB of scratch sat
    /// alongside a 1.85 GB raw canvas, so "at least as much again as the scratch,
    /// never less than 3 GB" tracks a gigapixel job instead of being calibrated for
    /// one capture. Deliberately generous: the fallback costs only time, while
    /// filling a user's disk mid-stitch costs them the panorama.
    static func reserveBytes(forScratch bytes: Int) -> Int { max(minimumFreeReserveBytes, bytes) }

    /// Free space on the volume holding `url`, or nil when it can't be determined
    /// (in which case the caller must not enable scratch — an unknown budget is not
    /// a large one).
    static func availableDiskBytes(at url: URL) -> Int? {
        guard let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let free = v.volumeAvailableCapacityForImportantUsage else { return nil }
        return Int(free)
    }

    /// Open a scratch area in `dir`, or return nil when `expectedBytes` (plus the
    /// reserve) would not fit — the free-space gate. Callers treat nil as "use the
    /// ordinary decode-per-tile loader".
    static func open(in dir: URL, expectedBytes: Int) -> SourceScratch? {
        guard expectedBytes > 0, let free = availableDiskBytes(at: dir) else { return nil }
        guard free - expectedBytes >= reserveBytes(forScratch: expectedBytes) else { return nil }
        let sub = dir.appendingPathComponent("src", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)) != nil
        else { return nil }
        return SourceScratch(dir: sub)
    }

    /// Open without the free-space gate — `Stitcher.ScratchMode.forced` only, so a
    /// test can exercise the scratch path deterministically.
    static func openUnchecked(in dir: URL) -> SourceScratch? {
        let sub = dir.appendingPathComponent("src", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)) != nil
        else { return nil }
        return SourceScratch(dir: sub)
    }

    private init(dir: URL) { self.dir = dir }

    /// The scratch entry for a source URL, if it has been decoded already.
    func entry(for source: URL) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        return live ? entries[source.path] : nil
    }

    /// Persist a freshly decoded, gain-corrected frame. `write` receives the
    /// destination and streams the pixels into it. Any failure permanently disables
    /// the scratch (every subsequent load simply decodes) — a half-written frame is
    /// removed by `ImageIngest.writeStream`, and a disabled scratch is exactly the
    /// pre-existing behaviour, so there is no path where this loses a stitch.
    func store(source: URL, width: Int, height: Int, write: (URL) throws -> Void) {
        lock.lock()
        guard live, entries[source.path] == nil else { lock.unlock(); return }
        let id = nextID; nextID += 1
        lock.unlock()

        let dest = dir.appendingPathComponent("src-\(id).rgba8")
        do {
            try write(dest)
        } catch {
            lock.lock()
            live = false
            abandoned = "\(error)"
            lock.unlock()
            try? FileManager.default.removeItem(at: dest)
            return
        }
        lock.lock()
        entries[source.path] = Entry(url: dest, width: width, height: height)
        writes += 1; bytesWritten += width * height * 4
        lock.unlock()
    }

    /// Drop every cached frame and delete its file, keeping the counters.
    ///
    /// HDR composes each exposure layer as a full pass over a DIFFERENT set of source
    /// URLs, so without this the scratch would hold every layer at once and blow past
    /// the free-space budget the gate approved (which sized one layer). Resetting
    /// between layers keeps peak scratch at one layer's worth while each layer still
    /// decodes exactly once.
    func reset() {
        lock.lock()
        let old = entries.values.map(\.url)
        entries.removeAll()
        lock.unlock()
        for u in old { try? FileManager.default.removeItem(at: u) }
    }

    /// Count a load served from scratch (telemetry only).
    func noteReuse() {
        lock.lock(); reuses += 1; lock.unlock()
    }

    /// A load from scratch failed (a truncated or vanished file). Drop that entry so
    /// the next visit decodes and re-writes it, rather than failing the frame.
    func invalidate(source: URL) {
        lock.lock(); defer { lock.unlock() }
        if let e = entries.removeValue(forKey: source.path) { try? FileManager.default.removeItem(at: e.url) }
    }

    var summary: String {
        lock.lock(); defer { lock.unlock() }
        return "frames=\(writes) reuses=\(reuses) scratchMB=\(bytesWritten / 1_048_576)"
             + (abandoned.map { " ABANDONED(\($0))" } ?? "")
    }
}
