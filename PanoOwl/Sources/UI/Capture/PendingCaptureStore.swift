import Foundation

/// Persists captured frames + a small manifest to a durable folder (Application Support),
/// so a capture interrupted by a crash, backgrounding, or a full app close can be
/// recovered and stitched after relaunch. The frames live here (not in /tmp, which iOS
/// purges) until a new capture session starts or the user discards them.
enum PendingCaptureStore {
    struct Entry: Codable, Sendable {
        let cellID: Int
        let file: String        // filename within `dir` (0 EV / single frame)
        let yaw: Double
        let pitch: Double
        /// HDR: raw bracket filenames (one per exposure, dark→bright), within `dir`.
        /// nil/absent for non-HDR captures — decodes from old manifests too.
        var bracketFiles: [String]?

        init(cellID: Int, file: String, yaw: Double, pitch: Double, bracketFiles: [String]? = nil) {
            self.cellID = cellID; self.file = file; self.yaw = yaw; self.pitch = pitch
            self.bracketFiles = bracketFiles
        }
    }

    /// Durable folder holding the pending frames + manifest.
    static let dir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("PendingCapture", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    private static var manifestURL: URL { dir.appendingPathComponent("manifest.json") }

    static func save(_ entries: [Entry]) {
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: manifestURL) }
    }

    /// Manifest entries whose frame file still exists.
    static func entries() -> [Entry] {
        guard let data = try? Data(contentsOf: manifestURL),
              let list = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return list.filter { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.file).path) }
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
