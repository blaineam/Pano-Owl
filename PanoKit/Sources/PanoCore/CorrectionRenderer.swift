import Foundation
import CoreGraphics
import Dispatch
import PanoStitch
import simd

/// Applies a `PanoCorrection` at **full resolution with bounded memory**.
///
/// The whole chain is one closed-form inverse map (`CorrectionGeometry`), so an
/// output band can be rendered without either the whole output or the whole input
/// being resident: for each band, compute each pixel's source coordinate, sample the
/// mapped source, write the band, move on. Peak is O(band) — the same shape as
/// `OutOfCoreCompositor`'s tile loop, and independent of canvas size.
///
/// The staged alternative it replaces measured **16.3 B/px** end to end (3788 MB at
/// 232 MP), which is why edits were being silently downscaled.
public enum CorrectionRenderer {

    // MARK: - Feasibility

    /// What a full-resolution edit of `source` would cost, and whether it fits.
    ///
    /// Callers use this *before* starting, so the only case that ever degrades
    /// resolution is one the user can be told about up front — never a silent shrink
    /// discovered after the fact.
    public struct Plan: Sendable {
        public let sourceWidth: Int
        public let sourceHeight: Int
        public let outputWidth: Int
        public let outputHeight: Int
        /// How the source will be read ("mapped TIFF", "banded decode", "single decode").
        public let sourceStrategy: String
        /// Peak transient the render is expected to cost, in bytes.
        public let estimatedPeakBytes: Int
        /// Temporary disk the render needs (source scratch + the raw output canvas).
        public let requiredDiskBytes: Int
        /// Nil when a full-resolution edit fits; otherwise a user-facing reason it does not.
        public let limitation: String?

        public var isFullResolution: Bool { limitation == nil }
        public var outputPixels: Int { outputWidth * outputHeight }
    }

    /// Bands are sized to a few MB of output, so the render's own transient is a
    /// constant rather than a fraction of the canvas. 4 MB spans 51 rows of a 20301-px
    /// wide 232 MP panorama and 512 rows of a 2048-px one.
    static let bandBudgetBytes = 4 * 1_048_576

    /// Headroom to leave free on the volume beyond what the edit itself needs, so a
    /// full-resolution edit never fills a user's disk. Mirrors `SourceScratch`'s reserve.
    static let diskReserveBytes = 2 * 1_024 * 1_024 * 1_024

    public static func plan(source: URL, correction: PanoCorrection,
                            workDirectory: URL) -> Plan? {
        guard let dims = CorrectionSource.dimensions(of: source) else { return nil }
        let geo = CorrectionGeometry(correction, sourceWidth: dims.width, sourceHeight: dims.height)
        let read = CorrectionSource.plan(for: source)
        let outSampleBytes = CorrectionSource.sampleBytes(for: source)

        // The render's own transient is the band buffer and whatever the write path has
        // in flight — measured at +1 MB on a full 232 MP edit, so two band budgets is
        // already generous. Everything canvas-proportional in this number comes from the
        // SOURCE decode, which is exactly the thing that can make an edit infeasible.
        let sourcePixels = dims.width * dims.height
        let peak = Int(read.bytesPerPixel * Double(sourcePixels)) + 2 * bandBudgetBytes
        let scratch = CorrectionSource.scratchBytes(for: source, width: dims.width, height: dims.height)
        let raw = geo.outputWidth * geo.outputHeight * 4 * outSampleBytes
        let disk = scratch + raw

        var limitation: String?
        let available = PanoMemoryBudget.availableBytes()
        if peak > available * 3 / 4 {
            limitation = "This panorama's format has to be decoded whole before it can be edited, "
                + "and there isn't enough free memory to do that at full size."
        } else if let free = freeDiskBytes(at: workDirectory), free - disk < diskReserveBytes {
            limitation = "There isn't enough free storage to edit this panorama at full size."
        }
        return Plan(sourceWidth: dims.width, sourceHeight: dims.height,
                    outputWidth: geo.outputWidth, outputHeight: geo.outputHeight,
                    sourceStrategy: read.label, estimatedPeakBytes: peak,
                    requiredDiskBytes: disk, limitation: limitation)
    }

    /// The engine's memory budget, re-exposed so the app can size the reduced-resolution
    /// fallback against the same number every other budget in the pipeline uses (and
    /// honour the same `PANO_AVAIL_MB` override the tests and the Simulator rely on).
    public static func availableMemoryBytes() -> Int { PanoMemoryBudget.availableBytes() }

    /// Delete working files an earlier edit left behind.
    ///
    /// The happy path removes its own raw canvas and source scratch, but a crash or a
    /// jetsam mid-render does not — and at 232 MP those are ~930 MB *each*. Only files
    /// this renderer creates are touched, and only ones older than an hour, so a
    /// concurrent edit's scratch is never pulled out from under it. Finished results
    /// (`corrected-*`) are deliberately left alone: one of them is the panorama the user
    /// is currently looking at. An unfinished one (`*.partial`, a TIFF the render was
    /// still filling) is scratch like the rest.
    static func sweepStaleScratch(in dir: URL) {
        let cutoff = Date().addingTimeInterval(-3600)
        let names = ["edit-raw-", "edit-src-"]
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return }
        for url in items where url.pathExtension == "partial"
            || names.contains(where: { url.lastPathComponent.hasPrefix($0) }) {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
            if let modified, modified > cutoff { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func freeDiskBytes(at url: URL) -> Int? {
        guard let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let free = v.volumeAvailableCapacityForImportantUsage else { return nil }
        return Int(free)
    }

    // MARK: - Full-resolution render to a file

    public struct Output: Sendable {
        public let url: URL
        public let width: Int
        public let height: Int
        public let isSixteenBit: Bool
        /// True when the result had to be written as a BigTIFF because no ImageIO
        /// encoder can produce a compressed file this large within memory.
        public let isStreamingTIFF: Bool
    }

    /// Render `correction` over `source` at full resolution and write the result next
    /// to `destinationBase`. Returns the file that was actually written — `.png` when
    /// ImageIO can encode the canvas inside the memory budget, `.tiff` when it cannot
    /// (see `CorrectedExport`).
    public static func renderToFile(source: URL,
                                    correction: PanoCorrection,
                                    workDirectory: URL,
                                    destinationBase: URL,
                                    progress: (@Sendable (Double) -> Void)? = nil) async throws -> Output {
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        sweepStaleScratch(in: workDirectory)
        let plane = try CorrectionSource.open(source, scratchDirectory: workDirectory)
        let geo = CorrectionGeometry(correction, sourceWidth: plane.width, sourceHeight: plane.height)
        let sampleBytes = plane.isSixteenBit ? 2 : 1

        let rawURL = workDirectory.appendingPathComponent("edit-raw-\(UUID().uuidString).raw")
        defer { try? FileManager.default.removeItem(at: rawURL) }
        let written = try CorrectedExport.write(width: geo.outputWidth, height: geo.outputHeight,
                                                sampleBytes: sampleBytes, rawURL: rawURL,
                                                destinationBase: destinationBase) { fh in
            try renderBands(plane: plane, geometry: geo, sampleBytes: sampleBytes, into: fh) { f in
                progress?(f * 0.85)
            }
        }
        progress?(1)
        return Output(url: written.url, width: geo.outputWidth, height: geo.outputHeight,
                      isSixteenBit: sampleBytes == 2, isStreamingTIFF: written.isTIFF)
    }

    /// The band loop: the whole memory story of this file.
    ///
    /// Nothing canvas-sized is ever allocated. One band of output (`bandBudgetBytes`)
    /// is filled in parallel across its rows, appended to the output, and reused for the
    /// next band; the source is read through a mapping whose pages are file-backed and
    /// therefore never counted against the process. Peak is a constant.
    /// `rowsPerBand` is a test seam: the band size must not be able to change a single
    /// output byte, and the only way to prove that is to render the same canvas at
    /// several band sizes and compare.
    static func renderRaw(plane: MappedPlane, geometry geo: CorrectionGeometry,
                          sampleBytes: Int, to rawURL: URL, rowsPerBand: Int? = nil,
                          progress: (@Sendable (Double) -> Void)? = nil) throws {
        FileManager.default.createFile(atPath: rawURL.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: rawURL) else {
            throw PanoError.io("Couldn't open the edit scratch file.")
        }
        defer { try? fh.close() }
        try renderBands(plane: plane, geometry: geo, sampleBytes: sampleBytes, into: fh,
                        rowsPerBand: rowsPerBand, progress: progress)
    }

    /// `renderRaw` into an already-open file, appending from its current offset.
    private static func renderBands(plane: MappedPlane, geometry geo: CorrectionGeometry,
                                    sampleBytes: Int, into fh: FileHandle, rowsPerBand: Int? = nil,
                                    progress: ((Double) -> Void)? = nil) throws {
        let w = geo.outputWidth, h = geo.outputHeight
        let rowBytes = w * 4 * sampleBytes
        let bandRows = max(1, min(h, rowsPerBand ?? (bandBudgetBytes / max(rowBytes, 1))))
        let edge: MappedPlane.Edge = geo.wrapsHorizontally ? .wrapClampY : .transparent

        var band = [UInt8](repeating: 0, count: bandRows * rowBytes)
        var y0 = 0
        while y0 < h {
            let rows = min(bandRows, h - y0)
            try Task.checkCancellation()
            try band.withUnsafeMutableBytes { raw -> Void in
                // Each iteration writes only its own row, so the rows never overlap and
                // the pointer is safe to share across the concurrentPerform workers. The
                // compiler can't see that; `nonisolated(unsafe)` records that we can.
                nonisolated(unsafe) let dst = raw.baseAddress!
                let base = y0
                DispatchQueue.concurrentPerform(iterations: rows) { i in
                    renderRow(plane: plane, geo: geo, edge: edge, sampleBytes: sampleBytes,
                              outRow: base + i, into: dst.advanced(by: i * rowBytes), width: w)
                }
                // `FileHandle.write(contentsOf:)` on a raw buffer avoids materialising a
                // second copy of the band as `Data`.
                try fh.write(contentsOf: UnsafeRawBufferPointer(start: dst, count: rows * rowBytes))
            }
            y0 += rows
            progress?(Double(y0) / Double(h))
        }
    }

    @inline(__always)
    private static func renderRow(plane: MappedPlane, geo: CorrectionGeometry, edge: MappedPlane.Edge,
                                  sampleBytes: Int, outRow: Int,
                                  into dst: UnsafeMutableRawPointer, width w: Int) {
        if sampleBytes == 2 {
            let p = dst.assumingMemoryBound(to: UInt16.self)
            for x in 0..<w {
                guard let s = geo.stage1Point(col: x, row: outRow) else {
                    for c in 0..<4 { p[x * 4 + c] = 0 }
                    continue
                }
                let v = plane.sampleStage1(geo, u: s.x, v: s.y, edge: edge)
                for c in 0..<4 {
                    p[x * 4 + c] = UInt16(max(0, min(65535, (v[c] * 65535).rounded())))
                }
            }
        } else {
            let p = dst.assumingMemoryBound(to: UInt8.self)
            for x in 0..<w {
                guard let s = geo.stage1Point(col: x, row: outRow) else {
                    for c in 0..<4 { p[x * 4 + c] = 0 }
                    continue
                }
                let v = plane.sampleStage1(geo, u: s.x, v: s.y, edge: edge)
                for c in 0..<4 {
                    p[x * 4 + c] = UInt8(max(0, min(255, (v[c] * 255).rounded())))
                }
            }
        }
    }

    // MARK: - In-memory render (previews, and the reference the tiled path is checked against)

    /// The same map over a resident image, producing one `CGImage`. Used for the live
    /// preview — so what is previewed goes through exactly the arithmetic that is
    /// applied — and as the reference the out-of-core path is proven bit-identical to.
    public static func renderInMemory(_ correction: PanoCorrection, source cg: CGImage) -> CGImage? {
        guard let plane = MappedPlane.inMemory(cg) else { return nil }
        return renderInMemory(correction, plane: plane)
    }

    public static func renderInMemory(_ correction: PanoCorrection, plane: MappedPlane) -> CGImage? {
        let geo = CorrectionGeometry(correction, sourceWidth: plane.width, sourceHeight: plane.height)
        let w = geo.outputWidth, h = geo.outputHeight
        let rowBytes = w * 4
        let bytes = rowBytes * h
        guard bytes > 0 else { return nil }
        let edge: MappedPlane.Edge = geo.wrapsHorizontally ? .wrapClampY : .transparent
        // Disjoint rows per iteration, as in the tiled path above.
        nonisolated(unsafe) let dst = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 64)
        DispatchQueue.concurrentPerform(iterations: h) { r in
            renderRow(plane: plane, geo: geo, edge: edge, sampleBytes: 1,
                      outRow: r, into: dst.advanced(by: r * rowBytes), width: w)
        }
        // Top-down provider-backed image: row 0 IS the top row, which is what
        // `CGImage(provider:)` publishes — matching the geometry's convention with no
        // flip anywhere. The provider takes ownership; no copy.
        let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let provider = CGDataProvider(dataInfo: nil, data: dst, size: bytes,
                                            releaseData: { _, d, _ in
                                                UnsafeMutableRawPointer(mutating: d).deallocate()
                                            }) else {
            dst.deallocate()
            return nil
        }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: rowBytes, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: bitmap), provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
