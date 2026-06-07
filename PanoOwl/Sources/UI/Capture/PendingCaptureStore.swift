import Foundation

/// Persists captured frames + a small manifest to a durable folder (Application Support),
/// so a capture interrupted by a crash, backgrounding, or a full app close can be
/// recovered and stitched after relaunch. The frames live here (not in /tmp, which iOS
/// purges) until a new capture session starts or the user discards them.
enum PendingCaptureStore {
    struct Entry: Codable, Sendable {
        let cellID: Int
        let file: String        // filename within `dir`
        let yaw: Double
        let pitch: Double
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
