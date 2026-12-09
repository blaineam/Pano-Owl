import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import simd
#if canImport(Darwin)
import Darwin
#endif

/// A read-only, **memory-mapped** plane of interleaved samples that the correction
/// renderer samples tile-wise.
///
/// Mapped pages are clean and file-backed, so however much of the panorama a band
/// touches, none of it enters `phys_footprint` — the metric jetsam kills on. That is
/// what makes a *global* resample (the equirect reorient reads any source row from
/// any output row) affordable out of core: locality is irrelevant when the working
/// set is the page cache's problem rather than the heap's.
///
/// Layout is described rather than fixed, so the same sampler serves both source
/// strategies: our own uncompressed BigTIFF mapped **in place** (RGBA/RGB, 8 or
/// 16-bit, either endianness) and the scratch a PNG/HEIC decode produces (RGBA at the
/// source's own depth — a 16-bit panorama is not narrowed on its way through).
public final class MappedPlane: @unchecked Sendable {

    /// How the backing bytes were obtained — the only thing `deinit` needs to know.
    enum Backing {
        /// `mmap`ed; clean, file-backed pages that never enter `phys_footprint`.
        case mapped
        /// A plain heap allocation (previews, tests — small canvases where the whole
        /// image is already resident and a scratch file would be pure overhead).
        case heap
    }

    private let base: UnsafeMutableRawPointer
    private let mapLength: Int
    private let backing: Backing
    private let scratchURL: URL?

    public let width: Int
    public let height: Int
    let rowStride: Int
    let pixelStride: Int
    let sampleBytes: Int
    let samplesPerPixel: Int
    let littleEndian: Bool
    private let dataOffset: Int

    /// 16-bit input means the whole edit can stay 16-bit end to end; 8-bit stays 8-bit.
    public var isSixteenBit: Bool { sampleBytes == 2 }

    init(base: UnsafeMutableRawPointer, mapLength: Int, backing: Backing, dataOffset: Int,
         scratchURL: URL?, width: Int, height: Int, rowStride: Int, pixelStride: Int,
         sampleBytes: Int, samplesPerPixel: Int, littleEndian: Bool) {
        self.base = base; self.mapLength = mapLength; self.backing = backing
        self.dataOffset = dataOffset
        self.scratchURL = scratchURL
        self.width = width; self.height = height
        self.rowStride = rowStride; self.pixelStride = pixelStride
        self.sampleBytes = sampleBytes; self.samplesPerPixel = samplesPerPixel
        self.littleEndian = littleEndian
    }

    deinit {
        switch backing {
        case .mapped:
            #if canImport(Darwin)
            munmap(base, mapLength)
            #endif
        case .heap:
            base.deallocate()
        }
        if let scratchURL { try? FileManager.default.removeItem(at: scratchURL) }
    }

    /// A plane over a heap copy of `cg` — the preview path, and the reference the
    /// out-of-core renderer is proven bit-identical against. RGBA8, top-down.
    public static func inMemory(_ cg: CGImage) -> MappedPlane? {
        let w = cg.width, h = cg.height
        guard w > 0, h > 0 else { return nil }
        let bytes = w * h * 4
        let p = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 64)
        p.initializeMemory(as: UInt8.self, repeating: 0, count: bytes)
        let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(data: p, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: bitmap) else {
            p.deallocate()
            return nil
        }
        // No y-flip: a plain draw already lands the image's top scanline in row 0 (probed).
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return MappedPlane(base: p, mapLength: bytes, backing: .heap, dataOffset: 0, scratchURL: nil,
                           width: w, height: h, rowStride: w * 4, pixelStride: 4,
                           sampleBytes: 1, samplesPerPixel: 4, littleEndian: true)
    }

    /// One pixel as unit-range RGBA. Alpha is 1 for a 3-sample (RGB) source.
    @inline(__always)
    public func pixel(col: Int, row: Int) -> SIMD4<Float> {
        let p = base.advanced(by: dataOffset + row * rowStride + col * pixelStride)
            .assumingMemoryBound(to: UInt8.self)
        if sampleBytes == 1 {
            let inv = Float(1.0 / 255.0)
            return SIMD4(Float(p[0]) * inv, Float(p[1]) * inv, Float(p[2]) * inv,
                         samplesPerPixel > 3 ? Float(p[3]) * inv : 1)
        }
        let inv = Float(1.0 / 65535.0)
        @inline(__always) func s(_ i: Int) -> Float {
            let a = Float(p[i * 2]), b = Float(p[i * 2 + 1])
            return (littleEndian ? b * 256 + a : a * 256 + b) * inv
        }
        return SIMD4(s(0), s(1), s(2), samplesPerPixel > 3 ? s(3) : 1)
    }

    /// How the sampler treats taps outside the plane.
    enum Edge {
        /// Longitude wraps, latitude clamps — the equirect sphere.
        case wrapClampY
        /// Outside is nothing (the flat stages, and the region outside a perspective quad).
        case transparent
    }

    /// Bilinear tap in **stage-1** space (the image after `rotate`), permuting each of
    /// the four taps through `rotate⁻¹`.
    ///
    /// Sampling here rather than in source space is exactly equivalent — `rotate` is an
    /// index permutation, so permuting the taps and permuting the result are the same
    /// thing — and it is the only place longitude wrapping is meaningful: the sphere is
    /// periodic in *stage-1* columns, which after a 90° rotation are source **rows**.
    @inline(__always)
    func sampleStage1(_ geo: CorrectionGeometry, u: Double, v: Double, edge: Edge) -> SIMD4<Float> {
        let w1 = geo.rotatedWidth, h1 = geo.rotatedHeight
        let fu = u - 0.5, fv = v - 0.5
        let x0f = fu.rounded(.down), y0f = fv.rounded(.down)
        let fx = Float(fu - x0f), fy = Float(fv - y0f)
        var x0 = Int(x0f), y0 = Int(y0f)
        var x1 = x0 + 1, y1 = y0 + 1

        switch edge {
        case .wrapClampY:
            x0 = ((x0 % w1) + w1) % w1
            x1 = ((x1 % w1) + w1) % w1
            y0 = min(max(y0, 0), h1 - 1)
            y1 = min(max(y1, 0), h1 - 1)
        case .transparent:
            // Any tap outside contributes nothing, which reproduces the soft edge a
            // Core Image warp leaves where the quad crosses the output.
            let zero = SIMD4<Float>(repeating: 0)
            @inline(__always) func tap(_ x: Int, _ y: Int) -> SIMD4<Float> {
                guard x >= 0, x < w1, y >= 0, y < h1 else { return zero }
                let s = geo.sourceIndex(stage1Col: x, stage1Row: y)
                return pixel(col: s.col, row: s.row)
            }
            let p00 = tap(x0, y0), p10 = tap(x1, y0), p01 = tap(x0, y1), p11 = tap(x1, y1)
            let top = p00 + (p10 - p00) * fx, bot = p01 + (p11 - p01) * fx
            return top + (bot - top) * fy
        }

        @inline(__always) func tap(_ x: Int, _ y: Int) -> SIMD4<Float> {
            let s = geo.sourceIndex(stage1Col: x, stage1Row: y)
            return pixel(col: s.col, row: s.row)
        }
        let p00 = tap(x0, y0), p10 = tap(x1, y0), p01 = tap(x0, y1), p11 = tap(x1, y1)
        let top = p00 + (p10 - p00) * fx, bot = p01 + (p11 - p01) * fx
        return top + (bot - top) * fy
    }
}

// MARK: - Opening a panorama file as a mapped plane

/// Turns a stitched panorama on disk into a `MappedPlane`, choosing the cheapest
/// strategy the container allows.
///
/// All three numbers below were **measured** on an 8000×5000 (40 MP) fixture with a
/// polling `phys_footprint` sampler, peak minus baseline:
///
/// | source                    | strategy                          | peak      | time  |
/// |---------------------------|-----------------------------------|-----------|-------|
/// | uncompressed BigTIFF      | map the strip block **in place**  | 0.00 B/px | 0.21s |
/// | uncompressed BigTIFF      | ImageIO decode → mapped context   | 12.05 B/px| 0.27s |
/// | HEIC                      | `cropping(to:)` bands → mapped ctx| 3.23 B/px | 1.54s |
/// | HEIC                      | one decode → mapped context       | 8.43 B/px | 0.64s |
/// | 16-bit PNG                | one decode → mapped context       | 8.01 B/px | 1.14s |
/// | 16-bit PNG                | `cropping(to:)` bands             | 8.23 B/px | 19.4s |
/// | 16-bit PNG                | one decode → **heap** buffer      | 12.00 B/px| 1.00s |
///
/// Two conclusions drive the code:
///
///  * **The container that carries the big canvases is the one that maps for free.**
///    `OutOfCoreCompositor.encodeRaw` routes any canvas whose ImageIO encode would
///    exceed half of available memory to a streaming BigTIFF — so the 232 MP case is
///    *always* a BigTIFF, and reading it costs nothing. Going through ImageIO instead
///    would cost 12 B/px, more than the whole edit is allowed to spend.
///  * **Band-wise decoding only helps a tiled container.** HEIC is internally tiled,
///    so `cropping(to:)` genuinely decodes a sub-region (3.23 vs 8.43 B/px). PNG's
///    deflate stream is sequential: banding it saves nothing (8.23 vs 8.01 B/px) and
///    costs 17× the time, because ImageIO re-decodes from the top for every band.
///
/// Whatever the route, the decode happens **once** and every later stage reads the
/// mapping — versus today's chain, where each stage realises another full canvas.
public enum CorrectionSource {

    public struct Plan: Sendable {
        /// Bytes of transient this strategy is expected to cost, per source pixel.
        public let bytesPerPixel: Double
        public let describesScratch: Bool
        public let label: String
    }

    /// What opening `url` will cost, without opening it — so a caller can decide to
    /// fall back *before* attempting an allocation the process cannot survive.
    public static func plan(for url: URL) -> Plan {
        if tiffLayout(url) != nil {
            return Plan(bytesPerPixel: 0, describesScratch: false, label: "mapped TIFF")
        }
        let sixteen = sourceIsSixteenBit(url)
        if isTiled(url) {
            // Measured 3.23 B/px on an 8-bit HEIC; rounded up, and again for a deep
            // source whose scratch (and therefore ImageIO's conversion) is twice as wide.
            return Plan(bytesPerPixel: sixteen ? 6 : 4, describesScratch: true, label: "banded decode")
        }
        // Measured 8.01 B/px for a 16-bit PNG decode into a mapped context (ImageIO's
        // own full-canvas intermediate), ~4 for an 8-bit one. Rounded up.
        return Plan(bytesPerPixel: sixteen ? 10 : 6, describesScratch: true, label: "single decode")
    }

    /// Bytes of scratch file `open` will write (0 when the source maps in place).
    public static func scratchBytes(for url: URL, width: Int, height: Int) -> Int {
        guard tiffLayout(url) == nil else { return 0 }
        return width * height * 4 * (sourceIsSixteenBit(url) ? 2 : 1)
    }

    /// Samples-per-channel width an edit of `url` will carry end to end. A 16-bit
    /// panorama stays 16-bit: the whole point of this pipeline is that nothing is
    /// quietly thrown away, and narrowing a deep source to 8 bits on its way through the
    /// editor is exactly that.
    public static func sampleBytes(for url: URL) -> Int {
        if let l = tiffLayout(url) { return l.sampleBytes }
        return sourceIsSixteenBit(url) ? 2 : 1
    }

    /// Largest side (px) any header-declared dimension may have before it is distrusted.
    static let maxSide = 1 << 24

    /// Pixel dimensions without decoding.
    public static func dimensions(of url: URL) -> (width: Int, height: Int)? {
        if let t = tiffLayout(url) { return (t.width, t.height) }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int,
              let h = p[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 else { return nil }
        // The header is untrusted: a forged PNG/TIFF can claim ~2^31+ pixels a side in a
        // few dozen bytes, and every caller multiplies these (`w * h * bytes`), where an
        // Int overflow traps. Same ceiling `tiffLayout` applies; real panoramas are far
        // below it, and a file above it is simply not editable.
        guard w <= maxSide, h <= maxSide else { return nil }
        return (w, h)
    }

    /// Map `url`'s pixels, writing a decoded scratch into `scratchDirectory` when the
    /// container cannot be mapped in place.
    public static func open(_ url: URL, scratchDirectory: URL) throws -> MappedPlane {
        if let plane = try? mapTIFFInPlace(url) { return plane }
        return try decodeToScratch(url, scratchDirectory: scratchDirectory)
    }

    // MARK: - Uncompressed TIFF, mapped in place

    struct TIFFLayout {
        var width = 0, height = 0
        var samplesPerPixel = 0
        var sampleBytes = 0
        var littleEndian = true
        var dataOffset = 0
        var rowStride = 0
    }

    /// Parse enough of a classic TIFF **or BigTIFF** IFD to know whether the pixel data
    /// is one uncompressed, chunky block we can map and index directly: rows either
    /// back to back, or evenly spaced at one row per strip (the compositor's padded
    /// canvas). Returns nil for anything else (compressed, planar, palette, tiled, out-of-order
    /// strips) — those take the decode path.
    static func tiffLayout(_ url: URL) -> TIFFLayout? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 16), head.count >= 8 else { return nil }
        let le: Bool
        switch (head[0], head[1]) {
        case (0x49, 0x49): le = true
        case (0x4D, 0x4D): le = false
        default: return nil
        }
        func u16(_ d: Data, _ o: Int) -> UInt16 {
            let v = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt16.self) }
            return le ? UInt16(littleEndian: v) : UInt16(bigEndian: v)
        }
        func u32(_ d: Data, _ o: Int) -> UInt32 {
            let v = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) }
            return le ? UInt32(littleEndian: v) : UInt32(bigEndian: v)
        }
        func u64(_ d: Data, _ o: Int) -> UInt64 {
            let v = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt64.self) }
            return le ? UInt64(littleEndian: v) : UInt64(bigEndian: v)
        }

        let magic = u16(head, 2)
        let big = magic == 43
        guard magic == 42 || big else { return nil }
        let entrySize = big ? 20 : 12
        let ifdOffset: UInt64
        if big {
            // A BigTIFF header is 16 bytes; reading the offset from a shorter file would
            // run past the buffer.
            guard head.count >= 16 else { return nil }
            guard u16(head, 4) == 8 else { return nil }   // 8-byte offsets only
            ifdOffset = u64(head, 8)
        } else {
            ifdOffset = UInt64(u32(head, 4))
        }
        guard (try? fh.seek(toOffset: ifdOffset)) != nil else { return nil }
        let countBytes = big ? 8 : 2
        guard let cd = try? fh.read(upToCount: countBytes), cd.count == countBytes else { return nil }
        // Compare as UInt64 first: `Int(_:)` of a 64-bit value >= 2^63 traps.
        let rawN = big ? u64(cd, 0) : UInt64(u16(cd, 0))
        guard rawN > 0, rawN < 4096 else { return nil }
        let n = Int(rawN)
        guard let ents = try? fh.read(upToCount: n * entrySize), ents.count == n * entrySize else { return nil }

        // Only the tags the layout actually needs are read, and the bytes fetched out of
        // line are budgeted across all of them: a header whose thousands of entries each
        // point a multi-megabyte array at the same region would otherwise cost gigabytes
        // of reads (a hang, not a crash) before the layout is refused.
        let wanted: Set<UInt16> = [256, 257, 258, 259, 262, 273, 277, 278, 279, 284, 322, 324, 339]
        var externalBudget = 64 << 20

        /// Values of a numeric tag, following the offset when they don't fit inline.
        func values(_ i: Int) -> (tag: UInt16, type: UInt16, values: [UInt64])? {
            let o = i * entrySize
            let tag = u16(ents, o), type = u16(ents, o + 2)
            guard wanted.contains(tag) else { return nil }
            let rawCount = big ? u64(ents, o + 4) : UInt64(u32(ents, o + 4))
            let width: Int
            switch type {
            case 1, 2, 6, 7: width = 1
            case 3, 8: width = 2
            case 4, 9, 11: width = 4
            case 5, 10, 12, 16, 17, 18: width = 8
            default: width = 0
            }
            guard width > 0, rawCount > 0, rawCount < 1 << 22 else { return nil }
            let count = Int(rawCount)
            let inlineCapacity = big ? 8 : 4
            var raw: Data
            if count * width <= inlineCapacity {
                raw = ents.subdata(in: (o + (big ? 12 : 8))..<(o + entrySize))
            } else {
                let off = big ? u64(ents, o + 12) : UInt64(u32(ents, o + 8))
                externalBudget -= count * width
                guard externalBudget >= 0,
                      (try? fh.seek(toOffset: off)) != nil,
                      let d = try? fh.read(upToCount: count * width), d.count == count * width else { return nil }
                raw = d
            }
            var out = [UInt64]()
            out.reserveCapacity(count)
            for k in 0..<count {
                switch width {
                case 1: out.append(UInt64(raw[raw.startIndex + k]))
                case 2: out.append(UInt64(u16(raw, k * 2)))
                case 4: out.append(UInt64(u32(raw, k * 4)))
                default: out.append(u64(raw, k * 8))
                }
            }
            return (tag, type, out)
        }

        var tags: [UInt16: [UInt64]] = [:]
        for i in 0..<n { if let v = values(i) { tags[v.tag] = v.values } }

        guard let w = tags[256]?.first, let h = tags[257]?.first,
              let bits = tags[258], let spp = tags[277]?.first,
              let offsets = tags[273], let counts = tags[279],
              let rowsPerStrip = tags[278]?.first else { return nil }
        guard (tags[259]?.first ?? 1) == 1 else { return nil }             // uncompressed only
        guard (tags[284]?.first ?? 1) == 1 else { return nil }             // chunky only
        guard (tags[262]?.first ?? 2) == 2 else { return nil }             // RGB only
        guard tags[322] == nil, tags[324] == nil else { return nil }       // not tiled
        if let fmt = tags[339] { guard fmt.allSatisfy({ $0 == 1 }) else { return nil } }  // uint samples
        guard spp == 3 || spp == 4, bits.count >= Int(spp),
              bits.prefix(Int(spp)).allSatisfy({ $0 == bits[0] }),
              bits[0] == 8 || bits[0] == 16 else { return nil }
        guard offsets.count == counts.count, !offsets.isEmpty,
              w > 0, h > 0, rowsPerStrip > 0 else { return nil }
        // The header is untrusted. Bound every value before it reaches Int arithmetic,
        // where an overflow traps (a crash on a crafted file). Real panoramas sit far
        // below these limits; anything above takes the ImageIO decode path.
        guard w <= UInt64(maxSide), h <= UInt64(maxSide),
              offsets.allSatisfy({ $0 < 1 << 48 }), counts.allSatisfy({ $0 < 1 << 48 }) else { return nil }
        // A single-strip file commonly declares rowsPerStrip as 0xFFFFFFFF.
        let rps = min(rowsPerStrip, h)

        let sampleBytes = Int(bits[0]) / 8
        let rowBytes = Int(w) * Int(spp) * sampleBytes
        var rowStride = rowBytes
        if rps == 1, offsets.count > 1, offsets[1] > offsets[0] {
            let spacing = offsets[1] - offsets[0]
            guard spacing >= UInt64(rowBytes), spacing <= UInt64(rowBytes + 65_536) else { return nil }
            rowStride = Int(spacing)
        }
        // The strips must sit in order, each exactly its rows, with every row one
        // `rowStride` after the last.
        // …and exactly as many strips as the image needs. Fewer would map a `height` the
        // strips don't describe (the header trusted over the data), leaving the file-size
        // check in `mapTIFFInPlace` as the only thing between the sampler and unrelated
        // bytes of the file.
        guard offsets.count == (Int(h) + Int(rps) - 1) / Int(rps) else { return nil }
        var expected = offsets[0]
        for i in 0..<offsets.count {
            let rows = min(Int(rps), Int(h) - i * Int(rps))
            guard rows > 0, offsets[i] == expected, Int(counts[i]) == rows * rowBytes else { return nil }
            expected += UInt64(rows * rowStride)
        }
        var l = TIFFLayout()
        l.width = Int(w); l.height = Int(h)
        l.samplesPerPixel = Int(spp); l.sampleBytes = sampleBytes
        l.littleEndian = le
        l.dataOffset = Int(offsets[0]); l.rowStride = rowStride
        return l
    }

    private static func mapTIFFInPlace(_ url: URL) throws -> MappedPlane {
        guard let l = tiffLayout(url) else { throw PanoError.io("Not a mappable TIFF.") }
        // The last row needs no padding after it.
        let need = l.dataOffset + l.rowStride * (l.height - 1) + l.width * l.samplesPerPixel * l.sampleBytes
        #if canImport(Darwin)
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { throw PanoError.io("Couldn't open the panorama.") }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, Int(st.st_size) >= need else {
            throw PanoError.io("The panorama file is truncated.")
        }
        let length = Int(st.st_size)
        let p = mmap(nil, length, PROT_READ, MAP_FILE | MAP_SHARED, fd, 0)
        guard let p, p != MAP_FAILED else { throw PanoError.io("Couldn't map the panorama.") }
        return MappedPlane(base: p, mapLength: length, backing: .mapped, dataOffset: l.dataOffset,
                           scratchURL: nil,
                           width: l.width, height: l.height, rowStride: l.rowStride,
                           pixelStride: l.samplesPerPixel * l.sampleBytes,
                           sampleBytes: l.sampleBytes, samplesPerPixel: l.samplesPerPixel,
                           littleEndian: l.littleEndian)
        #else
        throw PanoError.io("Memory mapping is unavailable on this platform.")
        #endif
    }

    // MARK: - Decode once into a mapped scratch

    static func sourceIsSixteenBit(_ url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let depth = p[kCGImagePropertyDepth] as? Int else { return false }
        return depth > 8
    }

    /// True for containers that genuinely decode sub-regions. HEIF stores tiles, so a
    /// banded decode reads only the bands it needs; PNG and JPEG are sequential streams
    /// and re-decode from the top for every band.
    static func isTiled(_ url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(src) as String?,
              let ut = UTType(type) else { return false }
        return ut.conforms(to: .heic) || ut.conforms(to: .heif)
    }

    private static func decodeToScratch(_ url: URL, scratchDirectory: URL) throws -> MappedPlane {
        guard let dims = dimensions(of: url) else { throw PanoError.io("Couldn't read the panorama.") }
        let w = dims.width, h = dims.height
        // A deep source keeps its depth through the scratch. It costs twice the disk and
        // nothing in memory (the scratch is mapped), and the alternative is narrowing a
        // 16-bit panorama to 8 bits merely because it happened to be stored as a PNG.
        let sampleBytes = sourceIsSixteenBit(url) ? 2 : 1
        let bytes = w * h * 4 * sampleBytes
        try FileManager.default.createDirectory(at: scratchDirectory, withIntermediateDirectories: true)
        let scratch = scratchDirectory.appendingPathComponent("edit-src-\(UUID().uuidString).raw")

        #if canImport(Darwin)
        FileManager.default.createFile(atPath: scratch.path, contents: nil)
        let fd = Darwin.open(scratch.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { throw PanoError.io("Couldn't open the edit scratch file.") }
        var mapped: UnsafeMutableRawPointer?
        do {
            guard ftruncate(fd, off_t(bytes)) == 0 else { throw PanoError.io("Not enough disk space for the edit.") }
            let p = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
            guard let p, p != MAP_FAILED else { throw PanoError.io("Couldn't map the edit scratch file.") }
            mapped = p
            try drawSource(url, into: p, width: w, height: h, sampleBytes: sampleBytes)
            msync(p, bytes, MS_SYNC)
            close(fd)
            return MappedPlane(base: p, mapLength: bytes, backing: .mapped, dataOffset: 0,
                               scratchURL: scratch,
                               width: w, height: h, rowStride: w * 4 * sampleBytes,
                               pixelStride: 4 * sampleBytes,
                               sampleBytes: sampleBytes, samplesPerPixel: 4, littleEndian: true)
        } catch {
            if let mapped { munmap(mapped, bytes) }
            close(fd)
            try? FileManager.default.removeItem(at: scratch)
            throw error
        }
        #else
        throw PanoError.io("Memory mapping is unavailable on this platform.")
        #endif
    }

    /// Fill `dst` with top-down interleaved RGBA at `sampleBytes` per channel, from `url`.
    ///
    /// **Origin, measured not assumed.** A plain `CGContext.draw` into a bitmap context
    /// lands the image's TOP scanline in backing row 0 — the backing store is top-down
    /// even though CoreGraphics' drawing space is bottom-left. A probe with distinct top
    /// and bottom rows confirms it, and confirms that adding the familiar
    /// `translateBy(0, h) + scaleBy(1, -1)` makes the buffer **bottom-up** instead. No
    /// flip here: `CorrectionGeometry` is defined in top-down rows throughout, and this
    /// plane must agree with it. (The same probe shows `CGImage.cropping(to:)` measures
    /// its rect from the TOP, which is what the banded path below relies on.)
    private static func drawSource(_ url: URL, into dst: UnsafeMutableRawPointer,
                                   width w: Int, height h: Int, sampleBytes: Int) throws {
        let bitmap = sampleBytes == 2
            ? CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
            : CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let rowBytes = w * 4 * sampleBytes
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw PanoError.io("Couldn't read the panorama.")
        }
        // `ShouldCache: false` keeps ImageIO from retaining the decoded canvas after the
        // draw — the scratch is the cache from here on.
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false,
                                     kCGImageSourceShouldCacheImmediately: false]
        guard let cg = CGImageSourceCreateImageAtIndex(src, 0, opts as CFDictionary) else {
            throw PanoError.io("Couldn't decode the panorama.")
        }
        let banded = isTiled(url)
        let bandRows = banded ? max(64, min(h, 4_194_304 / max(w * 4, 1))) : h
        var y = 0
        while y < h {
            let rows = min(bandRows, h - y)
            try autoreleasepool {
                try Task.checkCancellation()
                let piece = banded
                    ? cg.cropping(to: CGRect(x: 0, y: y, width: w, height: rows))
                    : cg
                guard let piece,
                      let ctx = CGContext(data: dst.advanced(by: y * rowBytes), width: w, height: rows,
                                          bitsPerComponent: sampleBytes * 8, bytesPerRow: rowBytes,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmap) else {
                    throw PanoError.io("Couldn't prepare the panorama for editing.")
                }
                ctx.draw(piece, in: CGRect(x: 0, y: 0, width: w, height: rows))
            }
            y += rows
        }
    }
}
