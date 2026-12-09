import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import PanoCore
@testable import PanoMetadata
@testable import PanoStitch
import PanoTypes

/// Hostile-input regression tests: a file the user opens (a TIFF/PNG from Files, with
/// whatever metadata it carries) must be refused or ignored, never crash the app.
///
/// Every refusal below is paired with a CONTROL that is the same construction minus the
/// one hostile value and is accepted — otherwise "returns nil" would pass for any
/// malformed fixture and prove nothing about the guard under test.
@Suite struct UntrustedInputTests {

    static func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory
            .appendingPathComponent("UntrustedInput-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    // MARK: - A hand-built TIFF, so each header field can be made hostile

    struct TIFFSpec {
        var big = false
        var width: UInt64 = 4
        var height: UInt64 = 3
        var rowsPerStrip: UInt64 = 3
        /// Declared entry count of the IFD; nil = the real one.
        var ifdEntryCount: UInt64?
        /// Declared count of the StripOffsets / StripByteCounts values (real one is 1).
        var stripCountField: UInt64 = 1
        /// Truncate the whole file to this many bytes (for the short-header case).
        var truncateTo: Int?
        /// Override the first-IFD offset in the header / the BitsPerSample array offset
        /// (classic only) with something pointing far outside the file.
        var ifdOffset: UInt64?
        var bitsPerSampleOffset: UInt64?
    }

    static func tiff(_ s: TIFFSpec) -> Data {
        var d = Data()
        func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u64(_ v: UInt64) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }

        let pixelBytes = 4 * 3 * 4                     // 4x3 RGBA8, the real data
        // (tag, type, count, value-or-offset) in tag order. BitsPerSample (4 shorts = 8
        // bytes) is inline in BigTIFF and external in classic TIFF.
        let entryCount = 9
        let entrySize = s.big ? 20 : 12
        let headerSize = s.big ? 16 : 8
        let ifdSize = (s.big ? 8 : 2) + entryCount * entrySize + (s.big ? 8 : 4)
        let bpsOffset = UInt64(headerSize + ifdSize)
        let dataOffset = bpsOffset + (s.big ? 0 : 8)
        let packedBps: UInt64 = 8 | 8 << 16 | 8 << 32 | 8 << 48

        d.append(contentsOf: [0x49, 0x49])
        if s.big { u16(43); u16(8); u16(0); u64(s.ifdOffset ?? UInt64(headerSize)) }
        else { u16(42); u32(UInt32(truncatingIfNeeded: s.ifdOffset ?? UInt64(headerSize))) }

        if s.big { u64(s.ifdEntryCount ?? UInt64(entryCount)) } else { u16(UInt16(entryCount)) }
        func entry(_ tag: UInt16, _ type: UInt16, _ count: UInt64, _ value: UInt64) {
            u16(tag); u16(type)
            if s.big { u64(count); u64(value) } else { u32(UInt32(count)); u32(UInt32(truncatingIfNeeded: value)) }
        }
        entry(256, 4, 1, s.width)
        entry(257, 4, 1, s.height)
        entry(258, 3, 4, s.big ? packedBps : (s.bitsPerSampleOffset ?? bpsOffset))
        entry(259, 3, 1, 1)                             // uncompressed
        entry(262, 3, 1, 2)                             // RGB
        entry(273, s.big ? 16 : 4, s.stripCountField, dataOffset)
        entry(277, 3, 1, 4)
        entry(278, 4, 1, s.rowsPerStrip)
        entry(279, s.big ? 16 : 4, s.stripCountField, UInt64(pixelBytes))
        if s.big { u64(0) } else { u32(0) }
        if !s.big { u64(packedBps) }                    // the external BitsPerSample array
        d.append(Data(repeating: 0x7F, count: pixelBytes))
        if let n = s.truncateTo { d = d.prefix(n) }
        return d
    }

    private func layout(_ s: TIFFSpec, in dir: URL) throws -> CorrectionSource.TIFFLayout? {
        let url = dir.appendingPathComponent("t-\(UUID().uuidString).tiff")
        try Self.tiff(s).write(to: url)
        return CorrectionSource.tiffLayout(url)
    }

    @Test("Controls: the hand-built classic and BigTIFF fixtures ARE mappable")
    func fixturesAreValid() throws {
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        for big in [false, true] {
            let l = try #require(try layout(TIFFSpec(big: big), in: dir), "big=\(big)")
            #expect(l.width == 4 && l.height == 3 && l.samplesPerPixel == 4 && l.sampleBytes == 1)
            #expect(l.rowStride == 16)
        }
    }

    @Test("A BigTIFF whose header is cut short is refused, not read past the buffer")
    func shortBigTIFFHeader() throws {
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try layout(TIFFSpec(big: true, truncateTo: 8), in: dir) == nil)
        #expect(try layout(TIFFSpec(big: true, truncateTo: 15), in: dir) == nil)
        #expect(try layout(TIFFSpec(big: true, truncateTo: 16), in: dir) == nil, "header only, no IFD")
    }

    @Test("A BigTIFF IFD or tag count at or above 2^63 is refused (Int(_:) would trap)")
    func hugeCounts() throws {
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        for huge in [UInt64(1) << 63, UInt64.max, UInt64(1) << 40] {
            #expect(try layout(TIFFSpec(big: true, ifdEntryCount: huge), in: dir) == nil,
                    "IFD entry count \(huge)")
            #expect(try layout(TIFFSpec(big: true, stripCountField: huge), in: dir) == nil,
                    "strip count \(huge)")
        }
        // Classic TIFF carries 32-bit counts: the same field at its maximum is also refused.
        #expect(try layout(TIFFSpec(big: false, stripCountField: UInt64(UInt32.max)), in: dir) == nil)
    }

    @Test("Offsets pointing far outside the file are refused (no huge seek, read or trap)")
    func offsetsOutsideTheFile() throws {
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        for off in [UInt64(1) << 40, UInt64(1) << 63, UInt64.max] {
            #expect(try layout(TIFFSpec(big: true, ifdOffset: off), in: dir) == nil, "BigTIFF IFD at \(off)")
        }
        #expect(try layout(TIFFSpec(big: false, ifdOffset: UInt64(UInt32.max)), in: dir) == nil)
        #expect(try layout(TIFFSpec(big: false, bitsPerSampleOffset: UInt64(UInt32.max)), in: dir) == nil)
    }

    @Test("Absurd or overflowing dimensions are refused")
    func hugeDimensions() throws {
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        for big in [false, true] {
            #expect(try layout(TIFFSpec(big: big, width: UInt64(UInt32.max)), in: dir) == nil)
            #expect(try layout(TIFFSpec(big: big, height: UInt64(UInt32.max), rowsPerStrip: 3), in: dir) == nil)
        }
        #expect(try layout(TIFFSpec(big: true, width: UInt64.max), in: dir) == nil)
    }

    @Test("A header claiming more rows than its strips describe is refused")
    func stripsMustCoverEveryRow() throws {
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        // Height 1000 with 3-row strips needs 334 strips; the file declares one.
        for big in [false, true] {
            #expect(try layout(TIFFSpec(big: big, height: 1000, rowsPerStrip: 3), in: dir) == nil, "big=\(big)")
        }
        // Control: the same 4x3 image declared with one strip per the 3 rows it has.
        #expect(try layout(TIFFSpec(big: true, height: 3, rowsPerStrip: 3), in: dir) != nil)
    }

    // MARK: - Header-declared image size from ImageIO

    private static let crcTable: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
        return c
    }
    private static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in bytes { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }

    /// A PNG whose IHDR (with a CORRECT CRC) declares `w`x`h`, followed by an empty IDAT
    /// and IEND: ImageIO reports the declared size from the header without decoding.
    private static func pngDeclaring(width w: UInt32, height h: UInt32) -> Data {
        func be(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)] }
        func chunk(_ type: String, _ payload: [UInt8]) -> [UInt8] {
            let body = Array(type.utf8) + payload
            return be(UInt32(payload.count)) + body + be(crc32(body))
        }
        let ihdr = be(w) + be(h) + [8, 6, 0, 0, 0]          // 8-bit RGBA
        var out: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        out += chunk("IHDR", ihdr) + chunk("IDAT", [0x78, 0x9C, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01])
        out += chunk("IEND", [])
        return Data(out)
    }

    @Test("A forged PNG header cannot make the edit planner overflow")
    func forgedDimensions() throws {
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }

        // Control: the same construction at a sane size reports that size.
        let ok = dir.appendingPathComponent("ok.png")
        try Self.pngDeclaring(width: 64, height: 32).write(to: ok)
        let dims = try #require(CorrectionSource.dimensions(of: ok), "the control must read")
        #expect(dims.width == 64 && dims.height == 32)

        // Hostile: ~2^31 a side. w*h*8 overflows Int; the planner must refuse, not trap.
        let bad = dir.appendingPathComponent("bad.png")
        try Self.pngDeclaring(width: UInt32(Int32.max), height: UInt32(Int32.max)).write(to: bad)
        #expect(CorrectionSource.dimensions(of: bad) == nil)
        #expect(CorrectionRenderer.plan(source: bad, correction: PanoCorrection(), workDirectory: dir) == nil)

        // And just over the documented ceiling, on one axis only.
        let wide = dir.appendingPathComponent("wide.png")
        try Self.pngDeclaring(width: UInt32(CorrectionSource.maxSide + 1), height: 8).write(to: wide)
        #expect(CorrectionSource.dimensions(of: wide) == nil)
    }

    // MARK: - GPano XMP from an opened file

    private func packet(full w: String = "8000", fullH h: String = "4000",
                        extra: String = "") -> String {
        """
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description xmlns:GPano="http://ns.google.com/photos/1.0/panorama/"
          GPano:FullPanoWidthPixels="\(w)" GPano:FullPanoHeightPixels="\(h)" \(extra)/>
        </rdf:RDF></x:xmpmeta>
        """
    }

    @Test("GPano pixel fields outside a sane range make the packet unusable, not dangerous")
    func gpanoRanges() throws {
        let ok = try #require(GPanoParser.parse(xmp: packet()), "control")
        #expect(ok.fullPanoWidthPixels == 8000)

        // Parseable-but-hostile values. (A value that does not parse as an Int at all, such
        // as 20 nines, falls back to the field's default rather than reaching any arithmetic.)
        let hostile = ["9223372036854775807", "-1", "0", "16777217"]
        for v in hostile {
            #expect(GPanoParser.parse(xmp: packet(full: v)) == nil, "FullPanoWidthPixels=\(v)")
            #expect(GPanoParser.parse(xmp: packet(fullH: v)) == nil, "FullPanoHeightPixels=\(v)")
            for key in ["CroppedAreaImageWidthPixels", "CroppedAreaImageHeightPixels",
                        "CroppedAreaLeftPixels", "CroppedAreaTopPixels"] {
                // 0 is a legal offset; every other value here is out of range for every field.
                if v == "0", key.hasSuffix("LeftPixels") || key.hasSuffix("TopPixels") { continue }
                #expect(GPanoParser.parse(xmp: packet(extra: "GPano:\(key)=\"\(v)\"")) == nil, "\(key)=\(v)")
            }
        }
        #expect(GPanoParser.parse(xmp: packet(full: "99999999999999999999"))?.fullPanoWidthPixels == nil,
                "an unparseable width is no width")
        // Control for the per-field loop: a sane value for the same key is accepted.
        let cropped = try #require(GPanoParser.parse(xmp: packet(extra: "GPano:CroppedAreaLeftPixels=\"100\"")))
        #expect(cropped.croppedAreaLeftPixels == 100)
    }

    @Test("Non-finite pose angles are dropped, and the serializer cannot trap on them")
    func gpanoPose() throws {
        let ok = try #require(GPanoParser.parse(xmp: packet(extra: "GPano:PoseHeadingDegrees=\"90\"")))
        #expect(ok.poseHeadingDegrees == 90)
        for bad in ["inf", "-inf", "nan", "1e400", "1e300"] {
            let m = try #require(GPanoParser.parse(xmp: packet(extra: "GPano:PoseHeadingDegrees=\"\(bad)\"")))
            #expect(m.poseHeadingDegrees == nil, "heading \(bad)")
        }
        // Defence in depth: even a hand-built value must serialize rather than trap.
        let meta = GPanoMetadata(fullPanoWidthPixels: 8, fullPanoHeightPixels: 4,
                                 croppedAreaImageWidthPixels: 8, croppedAreaImageHeightPixels: 4,
                                 poseHeadingDegrees: .infinity, posePitchDegrees: .nan, poseRollDegrees: 1e300)
        #expect(meta.xmpPacket().contains("GPano:PoseHeadingDegrees"))
    }

    // MARK: - Geotag

    @Test("A geotag that cannot be real is not written (and does not trap the EXIF serializer)")
    func impossibleGeotag() throws {
        let dir = try Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let png = dir.appendingPathComponent("g.png")
        let ctx = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let dst = try #require(CGImageDestinationCreateWithURL(png as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dst, try #require(ctx.makeImage()), nil)
        #expect(CGImageDestinationFinalize(dst))

        for bad in [PanoGeoTag(latitude: .nan, longitude: 1),
                    PanoGeoTag(latitude: 1, longitude: .infinity),
                    PanoGeoTag(latitude: 91, longitude: 1),
                    PanoGeoTag(latitude: 1, longitude: 2, altitude: 1e300),
                    PanoGeoTag(latitude: 1, longitude: 2, headingDegrees: .nan)] {
            #expect(PanoExporter.injectGPS(bad, into: png) == .failed, "\(bad)")
        }
        // Control: a real geotag on the same file still lands losslessly.
        #expect(PanoExporter.injectGPS(PanoGeoTag(latitude: 37.3349, longitude: -122.009, altitude: 12.5,
                                                  headingDegrees: 270), into: png) == .lossless)
    }
}
