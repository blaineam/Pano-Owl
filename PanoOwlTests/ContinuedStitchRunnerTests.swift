#if os(iOS)
import Testing
import Foundation
import PanoCore
@testable import Pano_Owl

/// Durability of Shortcuts background stitch jobs. iOS expires a continued-processing
/// task the moment the phone locks, so the job directory + `job.json` are the only
/// thing that lets the user resume instead of silently losing the stitch. These drive
/// the real runner against a scratch jobs root (`jobsRootOverride`).
@Suite("ContinuedStitchRunner job durability", .serialized)
@MainActor
struct ContinuedStitchRunnerTests {

    private func withJobsRoot(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("IntentStitchJobsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        ContinuedStitchRunner.jobsRootOverride = root
        IntentStitchActivity.shared.pausedJob = nil
        defer {
            ContinuedStitchRunner.jobsRootOverride = nil
            IntentStitchActivity.shared.pausedJob = nil
            try? FileManager.default.removeItem(at: root)
        }
        try body(root)
    }

    /// Materialize a job the way `StitchPanoramaIntent.materializeJob` does.
    @discardableResult
    private func makeJob(_ id: String = UUID().uuidString, frames: Int = 3,
                         options: StitchOptions = StitchOptions()) throws -> ContinuedStitchRunner.Job {
        let dir = try ContinuedStitchRunner.makeJobDirectory(id: id)
        let urls = try (0..<frames).map { i -> URL in
            let u = dir.appendingPathComponent("frame-\(i).img")
            try Data("frame \(i)".utf8).write(to: u)
            return u
        }
        let job = ContinuedStitchRunner.Job(id: id, imageURLs: urls, options: options, directory: dir)
        ContinuedStitchRunner.persist(job)
        return job
    }

    private func age(_ url: URL, by seconds: TimeInterval) throws {
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-seconds)],
                                              ofItemAtPath: url.path)
    }

    // MARK: - Manifest

    @Test("persist → loadJob round-trips frame order and every persisted option")
    func manifestRoundTrip() throws {
        try withJobsRoot { root in
            var options = StitchOptions(projection: .cylindrical, geometry: .planar, bitDepth: .ten)
            options.deghost = true
            options.autoCrop = false
            options.matchConfidence = 0.7
            options.detectMultiplePanoramas = true
            let job = try makeJob("job-a", frames: 4, options: options)
            #expect(job.directory == root.appendingPathComponent("job-a", isDirectory: true))

            let back = try #require(ContinuedStitchRunner.loadJob(id: "job-a"))
            #expect(back.id == "job-a")
            #expect(back.imageURLs.map(\.lastPathComponent) == ["frame-0.img", "frame-1.img", "frame-2.img", "frame-3.img"])
            #expect(back.options == options)
            #expect(back.directory.standardizedFileURL == job.directory.standardizedFileURL)
        }
    }

    @Test("Runtime-only options (compute backend, auto-geometry) are not persisted")
    func runtimeOptionsNotPersisted() throws {
        try withJobsRoot { _ in
            var options = StitchOptions()
            options.compute = .cpu
            options.autoGeometry = false
            try makeJob("job-rt", options: options)
            let back = try #require(ContinuedStitchRunner.loadJob(id: "job-rt"))
            #expect(back.options.compute == .metal, "a resumed job must not stay pinned to CPU")
            #expect(back.options.autoGeometry == true)
        }
    }

    @Test("No job.json, a corrupt one, or a missing frame gives no job")
    func unloadableJobs() throws {
        try withJobsRoot { root in
            #expect(ContinuedStitchRunner.loadJob(id: "never-existed") == nil)

            let noManifest = root.appendingPathComponent("no-manifest", isDirectory: true)
            try FileManager.default.createDirectory(at: noManifest, withIntermediateDirectories: true)
            #expect(ContinuedStitchRunner.loadJob(id: "no-manifest") == nil)

            let corrupt = try makeJob("corrupt")
            try Data("{\"id\": 3".utf8).write(to: corrupt.directory.appendingPathComponent("job.json"))
            #expect(ContinuedStitchRunner.loadJob(id: "corrupt") == nil)

            let partial = try makeJob("partial", frames: 3)
            try FileManager.default.removeItem(at: partial.imageURLs[1])
            #expect(ContinuedStitchRunner.loadJob(id: "partial") == nil,
                    "a job missing an input frame must not resume into a short stitch")
        }
    }

    @Test("A manifest naming a path (or nothing) instead of a plain filename is refused")
    func manifestNamesMustBePlainFilenames() throws {
        try withJobsRoot { root in
            // A real file outside the job directory that a traversal would reach.
            let outside = root.appendingPathComponent("outside.img")
            try Data("secret".utf8).write(to: outside)

            for (i, bad) in ["../outside.img", "/etc/hosts", "sub/frame-0.img", "", ".", ".."].enumerated() {
                let id = "traversal-\(i)"
                let job = try makeJob(id, frames: 2)
                // Sanity: the untouched manifest loads, so the refusal below is the name's doing.
                #expect(ContinuedStitchRunner.loadJob(id: id) != nil)
                let manifest = job.directory.appendingPathComponent("job.json")
                var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
                json["frames"] = ["frame-0.img", bad]
                try JSONSerialization.data(withJSONObject: json).write(to: manifest)
                #expect(ContinuedStitchRunner.loadJob(id: id) == nil, "frame name \(bad.debugDescription) must not load")
            }
        }
    }

    @Test("A job with zero frames is not resumable")
    func emptyJob() throws {
        try withJobsRoot { _ in
            try makeJob("empty", frames: 0)
            #expect(ContinuedStitchRunner.loadJob(id: "empty") == nil)
        }
    }

    // MARK: - Stale sweep

    @Test("sweepStaleJobs removes jobs older than 24 h and keeps fresh ones")
    func staleSweep() throws {
        try withJobsRoot { root in
            let fresh = try makeJob("fresh")
            let stale = try makeJob("stale")
            let edge = try makeJob("edge")
            try age(fresh.directory, by: 60)
            try age(stale.directory, by: 25 * 3600)
            try age(edge.directory, by: 23 * 3600)

            ContinuedStitchRunner.sweepStaleJobs()

            let left = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
            #expect(left == ["fresh", "edge"])
        }
    }

    @Test("Making a new job directory sweeps abandoned ones first")
    func makeJobDirectorySweeps() throws {
        try withJobsRoot { root in
            let old = try makeJob("abandoned")
            try age(old.directory, by: 48 * 3600)
            _ = try ContinuedStitchRunner.makeJobDirectory(id: "new")
            #expect(!FileManager.default.fileExists(atPath: old.directory.path))
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("new").path))
        }
    }

    // MARK: - Paused-job detection

    @Test("The newest resumable job is offered, with its photo count")
    func pausedJobPicksNewest() throws {
        try withJobsRoot { _ in
            let older = try makeJob("older", frames: 2)
            let newer = try makeJob("newer", frames: 5)
            try age(older.directory, by: 3600)
            try age(newer.directory, by: 60)

            ContinuedStitchRunner.scanForPausedJob()
            #expect(IntentStitchActivity.shared.pausedJob == .init(id: "newer", photoCount: 5))
        }
    }

    @Test("A stale job is swept, not offered")
    func pausedJobIgnoresStale() throws {
        try withJobsRoot { _ in
            let stale = try makeJob("stale", frames: 3)
            try age(stale.directory, by: 30 * 3600)
            ContinuedStitchRunner.scanForPausedJob()
            #expect(IntentStitchActivity.shared.pausedJob == nil)
            #expect(!FileManager.default.fileExists(atPath: stale.directory.path))
        }
    }

    @Test("Nothing is offered while a stitch is live (its directory also exists)")
    func pausedJobSkippedWhileStitching() throws {
        try withJobsRoot { _ in
            try makeJob("running", frames: 3)
            IntentStitchActivity.shared.begin(photoCount: 3)
            defer { IntentStitchActivity.shared.end() }
            ContinuedStitchRunner.scanForPausedJob()
            #expect(IntentStitchActivity.shared.pausedJob == nil)
        }
    }

    @Test("Discard deletes the job so it is never offered again")
    func discardRemoves() throws {
        try withJobsRoot { _ in
            let job = try makeJob("discard-me", frames: 2)
            ContinuedStitchRunner.discard(id: "discard-me")
            #expect(!FileManager.default.fileExists(atPath: job.directory.path))
            #expect(ContinuedStitchRunner.loadJob(id: "discard-me") == nil)
            ContinuedStitchRunner.scanForPausedJob()
            #expect(IntentStitchActivity.shared.pausedJob == nil)
        }
    }

    // MARK: - Delivery naming

    @Test("Delivery is named \"Panorama <timestamp>.<ext>\" and keeps the output's extension")
    func deliveryName() throws {
        try withJobsRoot { root in
            let when = try #require(ISO8601DateFormatter().date(from: "2026-10-05T14:03:22Z"))
            let heic = ContinuedStitchRunner.deliveryDestination(for: URL(fileURLWithPath: "/x/out.heic"),
                                                                 in: root, now: when)
            #expect(heic.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL)
            #expect(heic.lastPathComponent.hasPrefix("Panorama 2026-10-05 "))
            #expect(heic.pathExtension == "heic")
            #expect(!heic.lastPathComponent.contains(":"), "colons are illegal in Files-app names")
            let bare = ContinuedStitchRunner.deliveryDestination(for: URL(fileURLWithPath: "/x/out"),
                                                                 in: root, now: when)
            #expect(bare.pathExtension == "img")
        }
    }

    /// Two Shortcuts stitches finishing in the same second used to target the same
    /// file name; `copyItem` then threw, the runner reported "Stitch failed" and
    /// deleted the job directory — the finished panorama was lost.
    @Test("A second delivery in the same second never collides with the first")
    func deliveryNeverCollides() throws {
        try withJobsRoot { root in
            let when = Date(timeIntervalSince1970: 1_800_000_000)
            let out = URL(fileURLWithPath: "/x/out.png")
            var seen: Set<String> = []
            for _ in 0..<3 {
                let dest = ContinuedStitchRunner.deliveryDestination(for: out, in: root, now: when)
                #expect(!FileManager.default.fileExists(atPath: dest.path),
                        "\(dest.lastPathComponent) already exists — copyItem would fail and the panorama would be lost")
                #expect(dest.pathExtension == "png")
                try Data("pano".utf8).write(to: dest)
                seen.insert(dest.lastPathComponent)
            }
            #expect(seen.count == 3)
        }
    }
}
#endif
