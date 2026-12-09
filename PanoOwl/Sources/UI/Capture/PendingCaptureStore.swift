import Foundation
import simd
import PanoCore

/// Persists captured frames + a small manifest to a durable folder (Application Support),
/// so a capture interrupted by a crash, backgrounding, or a full app close can be
/// recovered and stitched after relaunch. The frames live here (not in /tmp, which iOS
/// purges) until a new capture session starts or the user discards them.
enum PendingCaptureStore {

    /// A `SourceCamera` in a form JSON can carry, so a resumed session keeps the
    /// measured capture geometry instead of falling back to the coarse look-direction.
    /// Every field is plain scalars — `simd` types aren't `Codable`.
    struct StoredCamera: Codable, Sendable {
        var rotation: [Float]          // 9, column-major (matching simd_float3x3)
        var focalPx: Float
        var aspect: Float
        var principalPoint: [Float]    // 2
        var referenceSize: [Float]     // 2
        var radialDistortion: [Float]? // 2
        var gravity: [Float]?          // 3

        init(_ c: SourceCamera) {
            rotation = (0..<3).flatMap { col in (0..<3).map { row in c.rotation[col][row] } }
            focalPx = c.focalPx
            aspect = c.aspect
            principalPoint = [c.principalPoint.x, c.principalPoint.y]
            referenceSize = [c.referenceSize.x, c.referenceSize.y]
            radialDistortion = c.radialDistortion.map { [$0.x, $0.y] }
            gravity = c.gravity.map { [$0.x, $0.y, $0.z] }
        }

        var sourceCamera: SourceCamera? {
            guard rotation.count == 9, principalPoint.count == 2, referenceSize.count == 2 else { return nil }
            let m = simd_float3x3(columns: (SIMD3(rotation[0], rotation[1], rotation[2]),
                                            SIMD3(rotation[3], rotation[4], rotation[5]),
                                            SIMD3(rotation[6], rotation[7], rotation[8])))
            return SourceCamera(rotation: m, focalPx: focalPx, aspect: aspect,
                                principalPoint: SIMD2(principalPoint[0], principalPoint[1]),
                                referenceSize: SIMD2(referenceSize[0], referenceSize[1]),
                                radialDistortion: radialDistortion.flatMap {
                                    $0.count == 2 ? SIMD2($0[0], $0[1]) : nil
                                },
                                gravity: gravity.flatMap { $0.count == 3 ? SIMD3($0[0], $0[1], $0[2]) : nil })
        }
    }

    struct Entry: Codable, Sendable {
        let cellID: Int
        let file: String        // filename within `dir` (0 EV / single frame)
        let yaw: Double
        let pitch: Double
        /// HDR: raw bracket filenames (one per exposure, dark→bright), within `dir`.
        /// nil/absent for non-HDR captures — decodes from old manifests too.
        var bracketFiles: [String]?
        /// Measured capture-time camera state. Absent in manifests written before 2.3
        /// (and whenever ARKit had no frame at the shutter) — optional so old manifests
        /// still decode.
        var camera: StoredCamera?

        init(cellID: Int, file: String, yaw: Double, pitch: Double, bracketFiles: [String]? = nil,
             camera: StoredCamera? = nil) {
            self.cellID = cellID; self.file = file; self.yaw = yaw; self.pitch = pitch
            self.bracketFiles = bracketFiles
            self.camera = camera
        }
    }

    /// Durable folder holding the pending frames + manifest.
    static var dir: URL { directoryOverride ?? defaultDir }
    private static let defaultDir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("PendingCapture", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    /// Test seam: point the store at a scratch folder. Always nil in the app.
    nonisolated(unsafe) static var directoryOverride: URL?
    private static var manifestURL: URL { dir.appendingPathComponent("manifest.json") }

    static func save(_ entries: [Entry]) {
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: manifestURL) }
    }

    /// Write one captured cell into `dir`: the registration frame plus, for HDR, every raw
    /// bracket frame alongside (dark→bright) for layer stitching. Bracket URLs are nil
    /// unless every bracket landed.
    ///
    /// When the registration frame IS one of the brackets (the HDR path hands over the
    /// middle exposure), it's never written twice: its URL is that bracket's file. With
    /// ~75 MB ProRAW frames the copy was a third of every bracketed cell's disk writes.
    static func writeFrame(_ data: Data, brackets: [Data]?, cellID: Int,
                           ext: String) throws -> (url: URL, brackets: [URL]?) {
        if let brackets, brackets.count >= 2 {
            var urls: [URL] = []
            for (i, d) in brackets.enumerated() {
                let u = dir.appendingPathComponent("ar-\(cellID)-e\(i)-\(UUID().uuidString).\(ext)")
                if (try? d.write(to: u)) != nil { urls.append(u) }
            }
            if urls.count == brackets.count {
                if let i = brackets.firstIndex(of: data) { return (urls[i], urls) }
            } else {
                urls.forEach { try? FileManager.default.removeItem(at: $0) }
                urls = []
            }
            let url = dir.appendingPathComponent("ar-\(cellID)-\(UUID().uuidString).\(ext)")
            do { try data.write(to: url) } catch { urls.forEach { try? FileManager.default.removeItem(at: $0) }; throw error }
            return (url, urls.isEmpty ? nil : urls)
        }
        let url = dir.appendingPathComponent("ar-\(cellID)-\(UUID().uuidString).\(ext)")
        try data.write(to: url)
        return (url, nil)
    }

    /// A manifest name must be one plain filename inside `dir` — never a path. The
    /// manifest is read back as data, so a `../` (or absolute) name must not steer a read
    /// of, or a later delete of, a file outside the folder.
    static func isPlainFilename(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
            && name == (name as NSString).lastPathComponent
    }

    /// Manifest entries whose frame file still exists. Entries naming a non-plain file
    /// are dropped; a non-plain bracket name drops that entry's brackets only.
    static func entries() -> [Entry] {
        guard let data = try? Data(contentsOf: manifestURL),
              let list = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return list.compactMap { entry in
            guard isPlainFilename(entry.file),
                  FileManager.default.fileExists(atPath: dir.appendingPathComponent(entry.file).path)
            else { return nil }
            var e = entry
            if let b = e.bracketFiles, !b.allSatisfy(isPlainFilename) { e.bracketFiles = nil }
            return e
        }
    }

    static func urls() -> [URL] { entries().map { dir.appendingPathComponent($0.file) } }

    /// HDR exposure layers (parallel to `urls()`): layer i = each cell's i-th bracket frame;
    /// cells without brackets reuse their single frame. nil when no cell carries brackets.
    static func exposureLayers() -> [[URL]]? {
        let list = entries()
        let counts = list.compactMap { $0.bracketFiles?.count }
        guard let n = counts.max(), n >= 2 else { return nil }
        return (0..<n).map { i in
            list.map { e in
                if let b = e.bracketFiles, b.count == n,
                   FileManager.default.fileExists(atPath: dir.appendingPathComponent(b[i]).path) {
                    return dir.appendingPathComponent(b[i])
                }
                return dir.appendingPathComponent(e.file)
            }
        }
    }

    // MARK: - Resumable AR session (world map + capture frame-of-reference)

    /// The capture session's frame-of-reference, saved alongside the ARWorldMap so a
    /// relaunch can drop straight back into the live overlay with anchors in place.
    struct SessionState: Codable, Sendable {
        var mode: String                 // "pivot" / "planar"
        var center: [Float]              // pivot sphere centre
        var hFwd0: [Float]; var hRight0: [Float]
        var planeOrigin: [Float]; var planeNormal: [Float]
        var planeU: [Float]; var planeV: [Float]
        var planeSpacing: Float; var planeDistance: Float
    }

    static var worldMapURL: URL { dir.appendingPathComponent("worldmap.arwm") }
    private static var stateURL: URL { dir.appendingPathComponent("session.json") }

    static func saveState(_ s: SessionState) {
        if let data = try? JSONEncoder().encode(s) { try? data.write(to: stateURL) }
    }
    static func loadState() -> SessionState? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONDecoder().decode(SessionState.self, from: data)
    }

    /// A live capture can be resumed (anchors + frames) when all three pieces are present.
    static var hasResumableSession: Bool {
        let fm = FileManager.default
        return hasPending && fm.fileExists(atPath: worldMapURL.path) && fm.fileExists(atPath: stateURL.path)
    }

    /// Unit world direction for a grid cell (consistent reference — only relative angles
    /// matter for the registration match mask).
    static func direction(yaw: Double, pitch: Double) -> SIMD3<Float> {
        let y = Float(yaw * .pi / 180), p = Float(pitch * .pi / 180)
        return SIMD3(cos(p) * cos(y), cos(p) * sin(y), sin(p))
    }
    static func directions() -> [SIMD3<Float>] { entries().map { direction(yaw: $0.yaw, pitch: $0.pitch) } }

    /// Measured per-frame cameras (parallel to `urls()`), or nil when no entry has one —
    /// e.g. a manifest written before the capture path recorded them.
    static func cameras() -> [SourceCamera?]? {
        let cams = entries().map { $0.camera?.sourceCamera }
        return cams.contains(where: { $0 != nil }) ? cams : nil
    }
    static var count: Int { entries().count }
    static var hasPending: Bool { count >= 2 }

    /// Drop everything (start a fresh session, or the user discards the recovery).
    static func clear() {
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            items.forEach { try? fm.removeItem(at: $0) }
        }
    }
}
