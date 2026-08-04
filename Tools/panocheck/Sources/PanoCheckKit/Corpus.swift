import Foundation

/// A case ready to run: its manifest plus the frames found on disk.
public struct CorpusCase: Sendable, Equatable {
    public var manifest: CaseManifest
    public var frames: [URL]
    public init(manifest: CaseManifest, frames: [URL]) {
        self.manifest = manifest; self.frames = frames
    }
    public var id: String { manifest.id }
}

/// Locating and loading the corpus.
///
/// The corpus itself lives OUTSIDE the repository — it is gigabytes of camera
/// originals and is versioned separately (see docs/corpus.md). Everything here is
/// therefore written around "the images are somewhere else and might not be
/// there", and the failure messages say what to do about it rather than throwing
/// a file-not-found.
public enum Corpus {

    public static let manifestName = "case.json"

    public static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "dng", "raf", "cr2", "cr3", "nef", "arw",
    ]

    /// Resolve the corpus root from `--corpus`, else `PANO_CORPUS`.
    public static func resolveRoot(explicit: String?,
                                   environment: [String: String] = ProcessInfo.processInfo.environment,
                                   fileManager: FileManager = .default) throws -> URL {
        let raw = explicit ?? environment["PANO_CORPUS"]
        guard let raw, !raw.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw CorpusError.corpusRootUnspecified
        }
        let url = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw CorpusError.corpusRootMissing(path: url.path)
        }
        return url
    }

    /// Find every case under `root`. A case is any directory containing a
    /// `case.json`; case directories are not descended into, so frames may sit in
    /// subfolders without being mistaken for nested cases.
    public static func discover(root: URL, maxDepth: Int = 6,
                                fileManager: FileManager = .default) throws -> [CaseManifest] {
        var found: [CaseManifest] = []

        func walk(_ dir: URL, depth: Int) throws {
            let manifestURL = dir.appendingPathComponent(manifestName)
            if fileManager.fileExists(atPath: manifestURL.path) {
                let data: Data
                do { data = try Data(contentsOf: manifestURL) }
                catch {
                    throw CorpusError.malformedManifest(path: manifestURL.path,
                                                        detail: "unreadable — \(error.localizedDescription)")
                }
                found.append(try CaseManifest.decode(data: data, path: manifestURL,
                                                     defaultID: dir.lastPathComponent))
                return  // do not descend into a case
            }
            guard depth < maxDepth else { return }
            let children = (try? fileManager.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles])) ?? []
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let isDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                if isDir { try walk(child, depth: depth + 1) }
            }
        }

        try walk(root, depth: 0)
        guard !found.isEmpty else { throw CorpusError.corpusEmpty(path: root.path) }

        // Duplicate ids would silently overwrite each other in the scorecard and
        // in the baseline — that is a corpus bug, not a warning.
        var seen: Set<String> = []
        for m in found {
            guard seen.insert(m.id).inserted else {
                throw CorpusError.malformedManifest(
                    path: m.directory.appendingPathComponent(manifestName).path,
                    detail: "duplicate case id \"\(m.id)\" — ids must be unique across the corpus")
            }
        }
        return found.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    /// The frames belonging to a case, in capture order (natural sort, so
    /// `IMG_0002` precedes `IMG_0010`).
    public static func frames(for manifest: CaseManifest,
                              fileManager: FileManager = .default) throws -> [URL] {
        let dir = manifest.framesDirectory.map { manifest.directory.appendingPathComponent($0) }
            ?? manifest.directory
        let contents = (try? fileManager.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        let frames = contents
            .filter { imageExtensions.contains($0.pathExtension.lowercased()) }
            .filter { !$0.lastPathComponent.hasPrefix("._") }   // AppleDouble resource forks
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        guard !frames.isEmpty else {
            throw CorpusError.noFrames(caseID: manifest.id, path: dir.path)
        }
        // A case that quietly lost or gained a frame shifts every metric and
        // reads as an engine regression. Catch it here instead.
        if let declared = manifest.declaredFrameCount, declared != frames.count {
            throw CorpusError.malformedManifest(
                path: manifest.directory.appendingPathComponent(manifestName).path,
                detail: "manifest says \(declared) frames but \(frames.count) are on disk in \(dir.path). "
                      + "Fix the corpus or update \"frames\".")
        }
        return frames
    }

    /// Load every enabled case matching the filters. Manifests are ALL parsed
    /// first, even the filtered-out ones, so a typo in a case you are not running
    /// still fails the run rather than lying in wait.
    public static func load(root: URL, filters: [String] = [],
                            fileManager: FileManager = .default) throws -> (cases: [CorpusCase], skipped: [CaseManifest]) {
        let manifests = try discover(root: root, fileManager: fileManager)
        var cases: [CorpusCase] = []
        var skipped: [CaseManifest] = []
        for m in manifests {
            let matched = filters.isEmpty || filters.contains { m.matches(filter: $0) }
            guard matched, m.enabled else { skipped.append(m); continue }
            cases.append(CorpusCase(manifest: m, frames: try frames(for: m, fileManager: fileManager)))
        }
        return (cases, skipped)
    }
}
