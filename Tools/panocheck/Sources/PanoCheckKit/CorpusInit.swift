import Foundation
import PanoTypes

/// `panocheck corpus-init <folder-of-frames>` — scaffolding so that adding a
/// sample set is genuinely a one-liner.
///
/// The corpus only grows if adding to it is trivial. Everything that can be
/// inferred (frame count, camera from EXIF, a plausible id) is inferred, and the
/// skeleton it writes asserts only the things that are knowable before the first
/// run: the frame count and the projection. Numeric thresholds come later, from
/// `--update-baseline`, because guessing them is how you get a corpus that is
/// either permanently red or permanently green.
public enum CorpusInit {

    public struct Options: Sendable {
        public var framesDirectory: URL
        /// When set, the case is created at `<corpusRoot>/<id>` and the frames
        /// are linked/copied into it. When nil, `framesDirectory` itself becomes
        /// the case directory and only `case.json` is written.
        public var corpusRoot: URL?
        public var id: String?
        public var projection: PanoProjection
        public var geometry: CaptureGeometry
        public var scenario: [String]
        /// Copy the frames instead of symlinking them.
        public var copyFrames: Bool
        /// Overwrite an existing case.json.
        public var force: Bool

        public init(framesDirectory: URL, corpusRoot: URL? = nil, id: String? = nil,
                    projection: PanoProjection = .spherical,
                    geometry: CaptureGeometry = .rotational,
                    scenario: [String] = [], copyFrames: Bool = false, force: Bool = false) {
            self.framesDirectory = framesDirectory; self.corpusRoot = corpusRoot
            self.id = id; self.projection = projection; self.geometry = geometry
            self.scenario = scenario; self.copyFrames = copyFrames; self.force = force
        }
    }

    public struct Outcome: Sendable {
        public var caseDirectory: URL
        public var manifestPath: URL
        public var frameCount: Int
        public var camera: String?
        public var linked: Bool
    }

    /// Normalise a folder name into a stable case id.
    public static func slug(_ raw: String) -> String {
        let lowered = raw.lowercased()
        var out = ""
        var lastWasDash = false
        for ch in lowered {
            if ch.isLetter || ch.isNumber {
                out.append(ch); lastWasDash = false
            } else if !lastWasDash, !out.isEmpty {
                out.append("-"); lastWasDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "case" : out
    }

    public static func scaffold(_ opts: Options, fileManager: FileManager = .default) throws -> Outcome {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: opts.framesDirectory.path, isDirectory: &isDir), isDir.boolValue else {
            throw CorpusError.usage("Not a directory: \(opts.framesDirectory.path)")
        }

        let sourceFrames = ((try? fileManager.contentsOfDirectory(
            at: opts.framesDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .filter { Corpus.imageExtensions.contains($0.pathExtension.lowercased()) }
            .filter { !$0.lastPathComponent.hasPrefix("._") }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        guard !sourceFrames.isEmpty else {
            throw CorpusError.usage("No images found in \(opts.framesDirectory.path). Supported: "
                                    + Corpus.imageExtensions.sorted().joined(separator: ", "))
        }

        let id = opts.id ?? slug(opts.framesDirectory.lastPathComponent)
        let caseDir: URL
        var linked = false
        if let root = opts.corpusRoot {
            caseDir = root.appendingPathComponent(id)
            try fileManager.createDirectory(at: caseDir, withIntermediateDirectories: true)
            for frame in sourceFrames {
                let dest = caseDir.appendingPathComponent(frame.lastPathComponent)
                if fileManager.fileExists(atPath: dest.path) { continue }
                if opts.copyFrames {
                    try fileManager.copyItem(at: frame, to: dest)
                } else {
                    // Symlink by default: the corpus is gigabytes, and a case
                    // that points at the originals cannot silently diverge from
                    // them. Use --copy when the corpus must be self-contained
                    // (e.g. before syncing it to another machine).
                    try fileManager.createSymbolicLink(at: dest, withDestinationURL: frame)
                    linked = true
                }
            }
        } else {
            caseDir = opts.framesDirectory
        }

        let manifestPath = caseDir.appendingPathComponent(Corpus.manifestName)
        if fileManager.fileExists(atPath: manifestPath.path), !opts.force {
            throw CorpusError.usage("\(manifestPath.path) already exists — pass --force to overwrite.")
        }

        let camera = ImageUtil.cameraDescription(sourceFrames[0])
        let json = skeleton(id: id, camera: camera, frameCount: sourceFrames.count,
                            projection: opts.projection, geometry: opts.geometry,
                            scenario: opts.scenario)
        try Data(json.utf8).write(to: manifestPath, options: .atomic)

        // Fail fast if what we just wrote does not parse — a scaffolder that
        // emits an invalid manifest would be a very silly way to break the gate.
        _ = try CaseManifest.decode(data: Data(json.utf8), path: manifestPath, defaultID: id)

        return Outcome(caseDirectory: caseDir, manifestPath: manifestPath,
                       frameCount: sourceFrames.count, camera: camera, linked: linked)
    }

    /// The `case.json` skeleton. Hand-rolled rather than `JSONEncoder`-ed so the
    /// key order reads top-to-bottom the way a person would write it.
    public static func skeleton(id: String, camera: String?, frameCount: Int,
                                projection: PanoProjection, geometry: CaptureGeometry,
                                scenario: [String]) -> String {
        func q(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let tags = scenario.isEmpty
            ? "[]"
            : "[" + scenario.map(q).joined(separator: ", ") + "]"
        let cameraField = camera ?? "UNKNOWN — fill this in: body + lens, e.g. iPhone 15 Pro 0.5x"
        return """
        {
          "schemaVersion": \(CaseManifest.schemaVersion),
          "id": \(q(id)),
          "camera": \(q(cameraField)),
          "scenario": \(tags),
          "frames": \(frameCount),
          "geometry": \(q(geometry.rawValue)),
          "projection": \(q(projection.rawValue)),
          "deghost": false,
          "notes": "Scaffolded by `panocheck corpus-init`. Add scenario tags from the matrix in docs/corpus.md, then run `panocheck --filter \(id) --baseline <baseline.json> --update-baseline` to freeze the numbers. Add numeric expects below only for properties that must hold regardless of engine drift.",
          "expect": {
            "framesUsed": \(frameCount),
            "projection": \(q(projection.rawValue))
          }
        }

        """
    }
}
