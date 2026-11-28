import Foundation
import PanoTypes

/// Streams a (potentially gigapixel) RGBA16 raw canvas file to an uncompressed **BigTIFF**
/// without ever holding the full image in memory — peak RAM ≈ one strip (~4 MB). This is the
/// gigapixel-safe alternative to realizing the whole canvas as one CGImage for PNG/HEIC
/// (which is what OOM-kills a phone above a few hundred MP). BigTIFF carries 64-bit offsets,
/// so it has no 4 GB / dimension ceiling, and ImageIO reads it back for previews/Photos.
enum StreamingTIFF {

    /// `raw16URL` is top-down RGBA, `sourceBits`-per-channel little-endian, width×height —
    /// 16 bits (8 B/px) is exactly what `OutOfCoreCompositor` streams to disk. Output is
    /// RGBA BigTIFF, 16-bit when `bitDepth == .sixteen` else 8-bit (high byte of each
    /// channel).
    ///
    /// `sourceBits == 8` exists for the correction renderer, which produces its raw canvas
    /// at the SOURCE panorama's depth: an 8-bit edit then streams 4 B/px through here
    /// instead of paying to widen every sample to 16 bits and narrow it straight back.
    /// Widening 8 → 16 output replicates the byte (`v << 8 | v`) so full white stays full
    /// white rather than landing at 65280.
    static func write(raw16URL: URL, width: Int, height: Int, bitDepth: BitDepth, to outURL: URL,
                      xmpPacket: Data? = nil, sourceBits: Int = 16) throws {
        precondition(width > 0 && height > 0)
        precondition(sourceBits == 8 || sourceBits == 16)
        let sixteen = (bitDepth == .sixteen)
        let sampleBytes = sixteen ? 2 : 1
        let inSampleBytes = sourceBits / 8
        let outRowBytes = width * 4 * sampleBytes
        let stripRows = rowsPerStrip(height: height, rowBytes: outRowBytes)
        let nStrips = (height + stripRows - 1) / stripRows

        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        guard let out = try? FileHandle(forWritingTo: outURL),
              let inH = try? FileHandle(forReadingFrom: raw16URL) else { throw TIFFError.io }
        defer { try? out.close(); try? inH.close() }

        try out.write(contentsOf: header())

        // --- stream the strips right after the header ---
        let inRowBytes = width * 4 * inSampleBytes
        for s in 0..<nStrips {
            // Pool per strip: FileHandle read/write traffic in NSData is AUTORELEASED,
            // so without a drain the "streaming" encode retains every strip it has
            // already written — the whole raw canvas (~790 MB at 100 MP), defeating
            // the point of streaming (measured as the TIFF memory test's entire peak).
            try autoreleasepool {
                try Task.checkCancellation()   // user aborted → stop streaming the gigapixel encode promptly
                let r0 = s * stripRows, rows = min(stripRows, height - r0)
                try inH.seek(toOffset: UInt64(r0 * inRowBytes))
                let inData = inH.readData(ofLength: rows * inRowBytes)
                guard inData.count == rows * inRowBytes else { throw TIFFError.io }
                var outData = Data(count: rows * outRowBytes)
                outData.withUnsafeMutableBytes { dst in
                    inData.withUnsafeBytes { src in
                        let samples = rows * width * 4
                        switch (inSampleBytes, sixteen) {
                        case (2, true), (1, false):
                            dst.copyMemory(from: src)                      // depths already agree
                        case (2, false):
                            let s16 = src.bindMemory(to: UInt16.self)
                            let d8 = dst.bindMemory(to: UInt8.self)
                            for i in 0..<samples { d8[i] = UInt8(truncatingIfNeeded: s16[i] >> 8) }
                        default:                                            // (1, true)
                            let s8 = src.bindMemory(to: UInt8.self)
                            let d16 = dst.bindMemory(to: UInt16.self)
                            for i in 0..<samples { d16[i] = UInt16(s8[i]) << 8 | UInt16(s8[i]) }
                        }
                    }
                }
                out.write(outData)
            }
        }

        try appendDirectory(to: out, width: width, height: height, bitDepth: bitDepth, xmpPacket: xmpPacket)
    }

    /// Where the pixel data starts in every file this type produces: right after the header.
    static let pixelDataOffset = 16

    /// BigTIFF header (16 bytes); the first-IFD offset is patched by `appendDirectory`.
    private static func header() -> Data {
        var header = Data()
        header.appendLE(UInt16(0x4949))   // little-endian
        header.appendLE(UInt16(43))       // BigTIFF magic
        header.appendLE(UInt16(8))        // bytesize of offsets
        header.appendLE(UInt16(0))        // reserved
        header.appendLE(UInt64(0))        // first IFD offset (patched later)
        return header
    }

    private static func rowsPerStrip(height: Int, rowBytes: Int) -> Int {
        max(1, min(height, 4_000_000 / max(rowBytes, 1)))
    }

    /// Append the IFD after the pixel data and point the header at it. The pixels are one
    /// contiguous block at `pixelDataOffset`, so the strip table follows from the size.
    private static func appendDirectory(to out: FileHandle, width: Int, height: Int, bitDepth: BitDepth,
                                        xmpPacket: Data?) throws {
        let sixteen = (bitDepth == .sixteen)
        let outRowBytes = width * 4 * (sixteen ? 2 : 1)
        let stripRows = rowsPerStrip(height: height, rowBytes: outRowBytes)
        let nStrips = (height + stripRows - 1) / stripRows
        var stripOffsets = [UInt64](), stripByteCounts = [UInt64]()
        for s in 0..<nStrips {
            stripOffsets.append(UInt64(pixelDataOffset + s * stripRows * outRowBytes))
            stripByteCounts.append(UInt64(min(stripRows, height - s * stripRows) * outRowBytes))
        }

        // --- IFD (BigTIFF: 8-byte tag count, 20-byte entries, 8-byte next-IFD) ---
        // External arrays (strip offsets/counts, when >1 strip) are laid out right after the IFD.
        let bps = UInt16(sixteen ? 16 : 8)
        let ifdOffset = UInt64(pixelDataOffset + height * outRowBytes)
        // `externalBytes`: raw byte payloads (e.g. the XMP packet, tag 700) laid out after
        // the numeric external arrays.
        var entries: [(tag: UInt16, type: UInt16, count: UInt64, inline: UInt64?, external: [UInt64]?, externalBytes: Data?)] = [
            (256, 4, 1, UInt64(width), nil, nil),                              // ImageWidth (LONG)
            (257, 4, 1, UInt64(height), nil, nil),                             // ImageLength
            (258, 3, 4, packShorts4(bps, bps, bps, bps), nil, nil),            // BitsPerSample (4×SHORT, inline)
            (259, 3, 1, 1, nil, nil),                                          // Compression = none
            (262, 3, 1, 2, nil, nil),                                          // Photometric = RGB
            (273, 16, UInt64(nStrips), nStrips == 1 ? stripOffsets[0] : nil,   // StripOffsets (LONG8)
             nStrips == 1 ? nil : stripOffsets, nil),
            (277, 3, 1, 4, nil, nil),                                          // SamplesPerPixel
            (278, 4, 1, UInt64(stripRows), nil, nil),                          // RowsPerStrip
            (279, 16, UInt64(nStrips), nStrips == 1 ? stripByteCounts[0] : nil,// StripByteCounts (LONG8)
             nStrips == 1 ? nil : stripByteCounts, nil),
            (338, 3, 1, 2, nil, nil),                                          // ExtraSamples = unassociated alpha
            (339, 3, 4, packShorts4(1, 1, 1, 1), nil, nil),                    // SampleFormat = uint
        ]
        if let xmp = xmpPacket, !xmp.isEmpty {
            entries.append((700, 1, UInt64(xmp.count), nil, nil, xmp))          // XMP packet (BYTE)
        }
        // Offsets of the external payloads: after the IFD block (tagCount + entries + nextOffset).
        let ifdBytes = 8 + entries.count * 20 + 8
        var extCursor = ifdOffset + UInt64(ifdBytes)
        var ifd = Data()
        ifd.appendLE(UInt64(entries.count))
        var externalBlob = Data()
        for e in entries {
            ifd.appendLE(e.tag); ifd.appendLE(e.type); ifd.appendLE(e.count)
            if let arr = e.external {
                ifd.appendLE(extCursor)
                for v in arr { externalBlob.appendLE(v) }
                extCursor += UInt64(arr.count * 8)
            } else if let bytes = e.externalBytes {
                ifd.appendLE(extCursor)
                externalBlob.append(bytes)
                if bytes.count % 2 == 1 { externalBlob.append(0) }   // keep offsets even
                extCursor += UInt64(bytes.count + (bytes.count % 2))
            } else {
                ifd.appendLE(e.inline ?? 0)
            }
        }
        ifd.appendLE(UInt64(0))   // next IFD = none
        ifd.append(externalBlob)
        try out.seek(toOffset: ifdOffset)
        try out.write(contentsOf: ifd)

        // --- patch the first-IFD offset in the header ---
        try out.seek(toOffset: 8)
        var off = ifdOffset.littleEndian
        try out.write(contentsOf: Data(bytes: &off, count: 8))
    }

    /// A canvas composed **directly into** its output BigTIFF, so every output pixel is
    /// written to disk exactly once. Going through `write(raw16URL:…)` instead stores the
    /// whole canvas as `.raw16` and then writes it all a second time — gigabytes per
    /// stitch, enough for iOS to file a disk-writes diagnostic against the app.
    ///
    /// The pixels build up in a `.partial` sibling that only takes the `.tiff` name in
    /// `commit`: the Stitcher treats an existing `.tiff` as the finished panorama.
    struct Canvas {
        let url: URL
        let pixels: CanvasFile
        private let partialURL: URL
        private let width: Int, height: Int
        private let bitDepth: BitDepth

        init(url: URL, width: Int, height: Int, bitDepth: BitDepth) throws {
            precondition(width > 0 && height > 0)
            self.url = url; self.width = width; self.height = height; self.bitDepth = bitDepth
            partialURL = url.appendingPathExtension("partial")
            let sampleBytes = bitDepth == .sixteen ? 2 : 1
            FileManager.default.createFile(atPath: partialURL.path, contents: nil)
            guard let h = try? FileHandle(forWritingTo: partialURL) else { throw TIFFError.io }
            try h.write(contentsOf: StreamingTIFF.header())
            // Sized up front (sparsely): pixels no source covers stay zero without being written.
            try h.truncate(atOffset: UInt64(StreamingTIFF.pixelDataOffset + width * height * 4 * sampleBytes))
            pixels = CanvasFile(handle: h, dataOffset: StreamingTIFF.pixelDataOffset, sampleBytes: sampleBytes)
        }

        func commit(xmpPacket: Data?) throws {
            try StreamingTIFF.appendDirectory(to: pixels.handle, width: width, height: height,
                                              bitDepth: bitDepth, xmpPacket: xmpPacket)
            try pixels.handle.close()
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: partialURL, to: url)
        }

        /// Close and remove an unfinished canvas. A no-op after `commit`.
        func discard() {
            try? pixels.handle.close()
            try? FileManager.default.removeItem(at: partialURL)
        }
    }

    enum TIFFError: Error { case io }

    /// Pack four 16-bit values into one 8-byte little-endian field (BigTIFF inline value).
    private static func packShorts4(_ a: UInt16, _ b: UInt16, _ c: UInt16, _ d: UInt16) -> UInt64 {
        UInt64(a) | (UInt64(b) << 16) | (UInt64(c) << 32) | (UInt64(d) << 48)
    }
}

/// An open on-disk canvas of top-down RGBA pixels, `sampleBytes` per channel, starting
/// `dataOffset` bytes into the file. Producers hand it RGBA16 whatever it stores.
struct CanvasFile {
    let handle: FileHandle
    var dataOffset = 0
    var sampleBytes = 2

    /// Write a run of RGBA16 samples starting at pixel index `pixel` (row-major). A
    /// 1-byte canvas keeps each sample's high byte, as `StreamingTIFF.write` does.
    func write(_ rgba16: UnsafeBufferPointer<UInt16>, atPixel pixel: Int) throws {
        try handle.seek(toOffset: UInt64(dataOffset + pixel * 4 * sampleBytes))
        if sampleBytes == 2 {
            try handle.write(contentsOf: Data(buffer: rgba16))
        } else {
            var narrow = Data(count: rgba16.count)
            narrow.withUnsafeMutableBytes { dst in
                let d8 = dst.bindMemory(to: UInt8.self)
                for i in 0..<rgba16.count { d8[i] = UInt8(truncatingIfNeeded: rgba16[i] >> 8) }
            }
            try handle.write(contentsOf: narrow)
        }
    }
}

private extension Data {
    mutating func appendLE(_ v: UInt16) { var x = v.littleEndian; Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) } }
    mutating func appendLE(_ v: UInt64) { var x = v.littleEndian; Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) } }
}
