import Foundation

/// EXIF GPS, serialized by hand.
///
/// Why hand-rolled: attaching GPS through ImageIO's ordinary
/// `CGImageDestinationAddImage` path re-*encodes* the pixels. On HEIC that is a
/// second generation of lossy compression for the sake of a metadata field
/// (measured at ~46 dB PSNR against the pre-injection file — a real, permanent
/// quality loss users who geotag would pay and never be able to explain), and on
/// every format it realizes the whole canvas in RAM. For the container formats
/// ImageIO can rewrite metadata-only (`CGImageDestinationCopyImageSource`) that
/// is enough; PNG is the exception — see `PNGMetadataWriter` — so PNG gets the
/// EXIF block spliced in as a chunk instead.
public struct ExifGPS: Sendable, Equatable {

    public var latitude: Double
    public var longitude: Double
    public var altitude: Double?
    public var headingDegrees: Double?

    public init(latitude: Double, longitude: Double,
                altitude: Double? = nil, headingDegrees: Double? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.headingDegrees = headingDegrees
    }

    // MARK: - TIFF/EXIF block

    private struct Rational { let n: UInt32; let d: UInt32 }
    private enum FieldValue { case ascii(String); case byte([UInt8]); case rational([Rational]) }

    private static func rational(_ v: Double, scale: UInt32) -> Rational {
        Rational(n: UInt32(max(0, (v * Double(scale)).rounded())), d: scale)
    }

    /// Degrees / minutes / seconds, the encoding EXIF GPSLatitude & GPSLongitude use.
    private static func dms(_ degrees: Double) -> [Rational] {
        let a = abs(degrees)
        let d = floor(a)
        let m = floor((a - d) * 60)
        let s = (a - d - m / 60) * 3600
        return [Rational(n: UInt32(d), d: 1), Rational(n: UInt32(m), d: 1), rational(s, scale: 1000)]
    }

    private var fields: [(tag: UInt16, value: FieldValue)] {
        var f: [(UInt16, FieldValue)] = [
            (0, .byte([2, 3, 0, 0])),                                  // GPSVersionID 2.3.0.0
            (1, .ascii(latitude >= 0 ? "N" : "S")),                    // GPSLatitudeRef
            (2, .rational(Self.dms(latitude))),                        // GPSLatitude
            (3, .ascii(longitude >= 0 ? "E" : "W")),                   // GPSLongitudeRef
            (4, .rational(Self.dms(longitude))),                       // GPSLongitude
        ]
        if let altitude {
            f.append((5, .byte([altitude >= 0 ? 0 : 1])))              // GPSAltitudeRef (1 = below sea level)
            f.append((6, .rational([Self.rational(abs(altitude), scale: 100)])))
        }
        if let headingDegrees {
            f.append((16, .ascii("T")))                                // GPSImgDirectionRef, True north
            f.append((17, .rational([Self.rational(headingDegrees, scale: 100)])))
        }
        return f
    }

    /// A complete little-endian TIFF block: header → IFD0 (whose only entry is the
    /// GPS IFD pointer) → GPS IFD → value area. This is exactly the payload a PNG
    /// `eXIf` chunk carries, and the body of a JPEG APP1/Exif segment after its
    /// `Exif\0\0` introducer.
    public func tiffBlock() -> Data {
        var out = Data()
        out.append(contentsOf: [0x49, 0x49, 0x2A, 0x00])               // "II", 42 → little-endian TIFF
        out.append(Self.le32(8))                                       // IFD0 begins at byte 8

        // IFD0: a single entry pointing at the GPS IFD (LONG, count 1), then "no IFD1".
        let gpsIFDOffset = UInt32(8 + 2 + 12 + 4)
        out.append(Self.le16(1))
        out.append(Self.le16(0x8825)); out.append(Self.le16(4))
        out.append(Self.le32(1)); out.append(Self.le32(gpsIFDOffset))
        out.append(Self.le32(0))

        // GPS IFD. Entries must be tag-ascending; values longer than 4 bytes live in
        // a value area after the directory and are referenced by absolute offset.
        let entries = fields.sorted { $0.tag < $1.tag }
        var valueOffset = gpsIFDOffset + UInt32(2 + 12 * entries.count + 4)
        var dir = Data(), values = Data()
        dir.append(Self.le16(UInt16(entries.count)))
        for e in entries {
            dir.append(Self.le16(e.tag))
            switch e.value {
            case .byte(let bytes):
                dir.append(Self.le16(1))                               // BYTE
                dir.append(Self.le32(UInt32(bytes.count)))
                Self.appendInline(bytes, to: &dir, values: &values, offset: &valueOffset)
            case .ascii(let s):
                var bytes = Array(s.utf8); bytes.append(0)             // NUL-terminated
                dir.append(Self.le16(2))                               // ASCII
                dir.append(Self.le32(UInt32(bytes.count)))
                Self.appendInline(bytes, to: &dir, values: &values, offset: &valueOffset)
            case .rational(let rs):
                dir.append(Self.le16(5))                               // RATIONAL (always 8 bytes each → out of line)
                dir.append(Self.le32(UInt32(rs.count)))
                dir.append(Self.le32(valueOffset))
                for r in rs { values.append(Self.le32(r.n)); values.append(Self.le32(r.d)) }
                valueOffset += UInt32(rs.count * 8)
            }
        }
        dir.append(Self.le32(0))                                       // no next IFD
        out.append(dir); out.append(values)
        return out
    }

    private static func appendInline(_ bytes: [UInt8], to dir: inout Data,
                                     values: inout Data, offset: inout UInt32) {
        if bytes.count <= 4 {
            var padded = bytes
            while padded.count < 4 { padded.append(0) }
            dir.append(contentsOf: padded)
        } else {
            dir.append(le32(offset))
            values.append(contentsOf: bytes)
            offset += UInt32(bytes.count)
        }
    }

    private static func le16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    private static func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }

    // MARK: - XMP

    /// The same fix as an XMP packet, in the `exif:` namespace.
    ///
    /// PNG needs this for a second reason beyond XMP-only readers: ImageIO's PNG
    /// writer will not *create* an XMP (`iTXt`) chunk in a file that already
    /// carries GPS — measured — so a geotagged PNG with no XMP chunk can never
    /// afterwards receive the GPano packet. Seeding one here keeps the later
    /// `injectGPano` merge working.
    public func xmpPacket() -> String {
        var attrs = [
            "exif:GPSLatitude=\"\(Self.xmpCoordinate(latitude, positive: "N", negative: "S"))\"",
            "exif:GPSLongitude=\"\(Self.xmpCoordinate(longitude, positive: "E", negative: "W"))\"",
        ]
        if let altitude {
            attrs.append("exif:GPSAltitude=\"\(Int((abs(altitude) * 100).rounded()))/100\"")
            attrs.append("exif:GPSAltitudeRef=\"\(altitude >= 0 ? 0 : 1)\"")
        }
        if let headingDegrees {
            attrs.append("exif:GPSImgDirection=\"\(Int((headingDegrees * 100).rounded()))/100\"")
            attrs.append("exif:GPSImgDirectionRef=\"T\"")
        }
        let body = attrs.map { "      \($0)" }.joined(separator: "\n")
        return """
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about=""
              xmlns:exif="http://ns.adobe.com/exif/1.0/"
        \(body)/>
          </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """
    }

    /// XMP writes coordinates as "deg,min.mmmmH".
    private static func xmpCoordinate(_ v: Double, positive: String, negative: String) -> String {
        let a = abs(v)
        let d = Int(floor(a))
        let m = (a - Double(d)) * 60
        return String(format: "%d,%.4f%@", d, m, v >= 0 ? positive : negative)
    }
}

/// Byte-level PNG chunk editing: attach metadata without touching a single pixel
/// byte and without ever holding the image in memory.
///
/// ImageIO's metadata-only rewrite (`CGImageDestinationCopyImageSource`) does work
/// on PNG, but it will not create an XMP chunk in a GPS-bearing PNG, which silently
/// destroys the GPano packet the export writes immediately afterwards. Splicing the
/// chunks ourselves sidesteps that entirely: IDAT and every other chunk is copied
/// through verbatim in bounded-size blocks.
public enum PNGMetadataWriter {

    public enum WriteError: Error { case notPNG, io(String) }

    static let xmpKeyword = "XML:com.adobe.xmp"
    private static let signature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    /// Insert an EXIF block (as `eXIf`) and, when the file has no XMP chunk yet, an
    /// XMP packet (as `iTXt`). Any pre-existing `eXIf` is replaced; a pre-existing
    /// XMP chunk is left alone so this never clobbers a GPano packet.
    ///
    /// Rewrites through a sibling temp file and swaps atomically, so a failure
    /// leaves the original untouched.
    @discardableResult
    public static func insert(exif: Data, xmpIfAbsent xmp: String?, into url: URL) throws -> Bool {
        guard try hasPNGSignature(url) else { throw WriteError.notPNG }
        let hasXMP = try containsXMPChunk(url)

        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        _ = try input.read(upToCount: signature.count)

        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".exif-\(UUID().uuidString).png")
        guard FileManager.default.createFile(atPath: tmp.path, contents: nil) else {
            throw WriteError.io("couldn't create \(tmp.lastPathComponent)")
        }
        var succeeded = false
        defer { if !succeeded { try? FileManager.default.removeItem(at: tmp) } }
        let output = try FileHandle(forWritingTo: tmp)
        defer { try? output.close() }

        try output.write(contentsOf: signature)
        var inserted = false
        while true {
            guard let header = try input.read(upToCount: 8), header.count == 8 else { break }
            let length = Int(header.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) })
            let type = String(decoding: header[header.startIndex + 4..<header.startIndex + 8], as: UTF8.self)

            if type == "eXIf" {                             // superseded by ours
                // Seek over it: `length` is untrusted and read(upToCount:) allocates up front.
                try input.seek(toOffset: try input.offset() + UInt64(length) + 4)
                continue
            }
            if !inserted, type != "IHDR" {                  // metadata goes right after IHDR
                try output.write(contentsOf: chunk(type: "eXIf", payload: exif))
                if let xmp, !hasXMP {
                    try output.write(contentsOf: chunk(type: "iTXt", payload: xmpPayload(xmp)))
                }
                inserted = true
            }
            try output.write(contentsOf: header)
            var remaining = length + 4                      // data + CRC
            while remaining > 0 {
                guard let block = try input.read(upToCount: min(remaining, 1 << 20)), !block.isEmpty else { break }
                try output.write(contentsOf: block)
                remaining -= block.count
            }
            if type == "IEND" { break }
        }
        guard inserted else { throw WriteError.io("no chunk followed IHDR") }
        try output.close()
        try input.close()
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        succeeded = true
        return true
    }

    // MARK: - Chunk plumbing

    private static func hasPNGSignature(_ url: URL) throws -> Bool {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        return try h.read(upToCount: signature.count) == signature
    }

    /// Header-only scan (chunk payloads are seeked over, never read) for an
    /// existing XMP packet.
    private static func containsXMPChunk(_ url: URL) throws -> Bool {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var offset = UInt64(signature.count)
        try h.seek(toOffset: offset)
        while true {
            guard let header = try h.read(upToCount: 8), header.count == 8 else { return false }
            let length = Int(header.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) })
            let type = String(decoding: header[header.startIndex + 4..<header.startIndex + 8], as: UTF8.self)
            if type == "iTXt" || type == "tEXt" || type == "zTXt" {
                let keyword = try h.read(upToCount: min(length, xmpKeyword.utf8.count)) ?? Data()
                if String(decoding: keyword, as: UTF8.self) == xmpKeyword { return true }
            }
            if type == "IEND" { return false }
            offset += UInt64(12 + length)
            try h.seek(toOffset: offset)
        }
    }

    /// An uncompressed iTXt payload: keyword\0 compressionFlag compressionMethod
    /// languageTag\0 translatedKeyword\0 text.
    private static func xmpPayload(_ xmp: String) -> Data {
        var payload = Data(xmpKeyword.utf8)
        payload.append(contentsOf: [0, 0, 0, 0, 0])
        payload.append(contentsOf: Array(xmp.utf8))
        return payload
    }

    private static func chunk(type: String, payload: Data) -> Data {
        var out = Data()
        var length = UInt32(payload.count).bigEndian
        out.append(Data(bytes: &length, count: 4))
        var body = Data(type.utf8)
        body.append(payload)
        out.append(body)
        var checksum = crc32(body).bigEndian
        out.append(Data(bytes: &checksum, count: 4))
        return out
    }

    private static let crcTable: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
        return c
    }

    private static func crc32(_ bytes: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in bytes { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }
}
