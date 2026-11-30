#if os(iOS)
import Testing
import Foundation
@testable import Pano_Owl

/// Auto-save to Photos, with Photos itself faked: the queue must outlive the session's
/// own files, never lose a frame to a failed save, and never prompt for nothing.
@MainActor
struct FrameAutoSaverTests {

    /// Records saves; can refuse access or fail named files.
    final class Library {
        var granted = true
        var failing: Set<String> = []
        var saved: [String: Data] = [:]
        var prompts = 0
    }

    private let root: URL
    private let library = Library()

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("autosave-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func saver() -> FrameAutoSaver {
        let library = library
        return FrameAutoSaver(
            queueDir: root.appendingPathComponent("queue", isDirectory: true),
            authorize: { library.prompts += 1; return library.granted },
            save: { url in
                if library.failing.contains(url.lastPathComponent) { throw CocoaError(.fileWriteOutOfSpace) }
                library.saved[url.lastPathComponent] = try Data(contentsOf: url)
            })
    }

    private func frame(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return url
    }

    @Test("A frame deleted right after capture (Redo / Reset) still saves, byte for byte")
    func survivesDeletion() async throws {
        let s = saver()
        let urls = [try frame("a.dng"), try frame("b.dng")]
        s.enqueue(urls)
        for u in urls { try FileManager.default.removeItem(at: u) }
        await s.waitUntilIdle()
        #expect(library.saved == ["a.dng": Data("a.dng".utf8), "b.dng": Data("b.dng".utf8)])
        #expect(s.queued.isEmpty)
        #expect(s.problem == nil)
    }

    @Test("The session's own file is left in place for stitching")
    func keepsOriginal() async throws {
        let s = saver()
        let url = try frame("a.heic")
        s.enqueue([url])
        await s.waitUntilIdle()
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("A failed save stays queued, doesn't block the others, and is retried by a new instance")
    func retries() async throws {
        let s = saver()
        library.failing = ["a.dng"]
        s.enqueue([try frame("a.dng"), try frame("b.dng")])
        await s.waitUntilIdle()
        #expect(Array(library.saved.keys) == ["b.dng"])
        #expect(s.queued.map(\.lastPathComponent) == ["a.dng"])
        #expect(s.problem == .failed)

        library.failing = []
        let relaunched = saver()
        relaunched.drain()
        await relaunched.waitUntilIdle()
        #expect(library.saved.keys.sorted() == ["a.dng", "b.dng"])
        #expect(relaunched.queued.isEmpty)
        #expect(relaunched.problem == nil)
    }

    @Test("Without Photos access nothing is hoarded and the session file survives")
    func denied() async throws {
        let s = saver()
        library.granted = false
        let url = try frame("a.dng")
        s.enqueue([url])
        await s.waitUntilIdle()
        #expect(library.saved.isEmpty)
        #expect(s.queued.isEmpty)
        #expect(s.problem == .denied)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Draining an empty queue never asks for Photos access")
    func noIdlePrompt() async {
        let s = saver()
        s.drain()
        await s.waitUntilIdle()
        #expect(library.prompts == 0)
    }

    @Test("The auto-save choice is stored and read back by a fresh controller")
    func remembered() {
        let key = ARCaptureController.autoSaveFramesKey
        let before = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }

        UserDefaults.standard.removeObject(forKey: key)
        let first = ARCaptureController()
        #expect(!first.autoSaveFrames, "must be off until the user opts in")
        first.autoSaveFrames = true
        #expect(ARCaptureController().autoSaveFrames)
        first.autoSaveFrames = false
        #expect(!ARCaptureController().autoSaveFrames)
    }

    @Test("requestAccess reports and records the answer")
    func access() async {
        let s = saver()
        library.granted = false
        #expect(await s.requestAccess() == false)
        #expect(s.problem == .denied)
        library.granted = true
        #expect(await s.requestAccess())
        #expect(s.problem == nil)
    }
}
#endif
