import Foundation

/// Streaming Mertens-style exposure fusion of N composed canvas layers (the raw16
/// RGBA16-LE files the out-of-core compositor writes), strip by strip — peak RAM ≈
/// (layers + 1) strips, independent of canvas size, so a gigapixel HDR fuse fits on a
/// phone. Each pixel is the well-exposedness-weighted average of the layers; canvas
/// values are sRGB-encoded throughout (no transfer-function changes → no double gamma).
enum StreamingFuse {

    /// Fuse `layerURLs` (each width×height RGBA16-LE, top-down, rows `layerRowBytes`
    /// apart — nil ⇒ tightly packed) into `outURL` (same format, always tightly packed).
    static func fuseRaw16(layerURLs: [URL], width: Int, height: Int, layerRowBytes: Int? = nil,
                          to outURL: URL,
                          progress: (Double) -> Void = { _ in }) throws {
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        guard let out = try? FileHandle(forWritingTo: outURL) else { throw OutOfCoreCompositor.CompError.io("fuse out") }
        defer { try? out.close() }
        try fuseRaw16(layerURLs: layerURLs, width: width, height: height, layerRowBytes: layerRowBytes,
                      into: CanvasFile(handle: out), progress: progress)
    }

    /// As above, into an already-open canvas of either sample depth.
    static func fuseRaw16(layerURLs: [URL], width: Int, height: Int, layerRowBytes: Int? = nil,
                          into out: CanvasFile, progress: (Double) -> Void = { _ in }) throws {
        try FootprintProbe.measure("fuse \(layerURLs.count)x \(width)x\(height)") {
            try fuseRaw16Impl(layerURLs: layerURLs, width: width, height: height,
                              layerRowBytes: layerRowBytes ?? width * 8, into: out, progress: progress)
        }
    }

    private static func fuseRaw16Impl(layerURLs: [URL], width: Int, height: Int, layerRowBytes: Int,
                                      into out: CanvasFile,
                                      progress: (Double) -> Void) throws {
        precondition(layerURLs.count >= 2)
        let rowBytes = layerRowBytes
        let rowSamples = rowBytes / 2
        let stripRows = max(1, min(height, 8_000_000 / max(rowBytes, 1)))   // ~8 MB strips
        let handles = try layerURLs.map { try FileHandle(forReadingFrom: $0) }
        defer { handles.forEach { try? $0.close() } }

        // Well-exposedness weight LUT over 8-bit luma (gaussian around mid-grey) — the
        // inner loop runs width×height×layers times, so no transcendentals in it.
        let lut: [Float] = (0...255).map { l in
            let d = Float(l) / 255 - 0.5
            return expf(-(d * d) / 0.08) + 0.02
        }

        var row0 = 0
        var acc = [Float](repeating: 0, count: stripRows * width * 4)   // rgb·w sums + w sum
        var outBuf = [UInt16](repeating: 0, count: stripRows * width * 4)
        while row0 < height {
            // Pool per strip: FileHandle.readData returns AUTORELEASED NSData, so without
            // a drain every strip of every layer stays resident until the fuse returns —
            // layers × canvas bytes (~3 GB for a 3-layer 100 MP HDR), which is what
            // actually OOMs, not the strip math. Measured as the HDR memory test's peak.
            try autoreleasepool {
            let rows = min(stripRows, height - row0)
            try Task.checkCancellation()
            let n = rows * width
            for i in 0..<(n * 4) { acc[i] = 0 }
            for h in handles {
                try h.seek(toOffset: UInt64(row0 * rowBytes))
                let data = h.readData(ofLength: rows * rowBytes)
                guard data.count == rows * rowBytes else { throw OutOfCoreCompositor.CompError.io("fuse read") }
                data.withUnsafeBytes { raw in
                    let px = raw.bindMemory(to: UInt16.self)
                    acc.withUnsafeMutableBufferPointer { a in
                        for y in 0..<rows {
                            for x in 0..<width {
                                let s = y * rowSamples + x * 4   // layer rows may be padded
                                let i = (y * width + x) * 4      // the accumulator is tight
                                let alpha = px[s + 3]
                                if alpha == 0 { continue }
                                let r = Float(px[s]), g = Float(px[s + 1]), b = Float(px[s + 2])
                                let luma8 = Int((0.299 * r + 0.587 * g + 0.114 * b) * (255.0 / 65535.0))
                                let w = lut[min(255, max(0, luma8))]
                                a[i] += r * w; a[i + 1] += g * w; a[i + 2] += b * w; a[i + 3] += w
                            }
                        }
                    }
                }
            }
            outBuf.withUnsafeMutableBufferPointer { o in
                acc.withUnsafeBufferPointer { a in
                    for p in 0..<n {
                        let i = p * 4
                        let w = a[i + 3]
                        if w > 0 {
                            o[i]     = UInt16(min(65535, max(0, a[i] / w)))
                            o[i + 1] = UInt16(min(65535, max(0, a[i + 1] / w)))
                            o[i + 2] = UInt16(min(65535, max(0, a[i + 2] / w)))
                            o[i + 3] = 65535
                        } else {
                            o[i] = 0; o[i + 1] = 0; o[i + 2] = 0; o[i + 3] = 0
                        }
                    }
                }
            }
            try outBuf.withUnsafeBufferPointer { o in
                try out.write(UnsafeBufferPointer(rebasing: o[0..<(n * 4)]), atPixel: row0 * width)
            }
            row0 += rows
            progress(Double(row0) / Double(height))
            }   // autoreleasepool
        }
    }
}
