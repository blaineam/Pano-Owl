#if os(iOS)
import Foundation
import Observation
import Photos

/// Optionally copies each captured frame — the untouched, pre-stitch DNG / HEIC — into the
/// photo library as it's shot.
///
/// Redo, Reset and "Start Fresh" delete the session's frame files immediately, and a
/// ProRAW save can still be in flight when they do. So each frame is first hard-linked
/// into a queue folder of its own (no extra bytes written) and saved from there. The
/// folder IS the queue: a save cut short by a crash or app close, or one that failed
/// (e.g. a full disk), is retried at the next capture or the next time capture starts.
@MainActor
@Observable
final class FrameAutoSaver {

    enum Problem: Equatable {
        /// Photos access is off, so nothing can be saved.
        case denied
        /// Photos rejected a save; the frame stays queued.
        case failed
    }

    /// The most recent reason a frame didn't reach Photos; nil once saving works.
    private(set) var problem: Problem?

    @ObservationIgnored private let queueDir: URL
    @ObservationIgnored private let authorize: @MainActor () async -> Bool
    @ObservationIgnored private let save: @MainActor (URL) async throws -> Void
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var needsAnotherPass = false

    init(queueDir: URL = FrameAutoSaver.defaultQueueDir,
         authorize: @escaping @MainActor () async -> Bool = FrameAutoSaver.requestPhotosAccess,
         save: @escaping @MainActor (URL) async throws -> Void = FrameAutoSaver.saveToLibrary) {
        self.queueDir = queueDir
        self.authorize = authorize
        self.save = save
    }

    /// Deliberately outside `PendingCaptureStore.dir`, which a new session wipes.
    static var defaultQueueDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FrameAutoSaveQueue", isDirectory: true)
    }

    static func requestPhotosAccess() async -> Bool {
        #if DEBUG
        if UITestMode.isActive { return true }
        #endif
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        return status == .authorized || status == .limited
    }

    static func saveToLibrary(_ url: URL) async throws {
        #if DEBUG
        // UI tests never touch the real library — the save is recorded, not written.
        if UITestMode.isActive { UITestMode.recordPhotosSave(); return }
        #endif
        try await addToPhotoLibrary([url])
    }

    /// Ask for Photos access up front (when the user switches the feature on), so the
    /// system prompt doesn't land in the middle of a capture.
    func requestAccess() async -> Bool {
        let granted = await authorize()
        problem = granted ? nil : .denied
        return granted
    }

    /// Queue frames for saving. Must be called while the files still exist; once this
    /// returns the caller is free to delete them.
    func enqueue(_ urls: [URL]) {
        let fm = FileManager.default
        try? fm.createDirectory(at: queueDir, withIntermediateDirectories: true)
        for url in urls {
            let queued = queueDir.appendingPathComponent(url.lastPathComponent)
            do {
                do { try fm.linkItem(at: url, to: queued) }
                catch { try fm.copyItem(at: url, to: queued) }
            } catch {
                problem = .failed
            }
        }
        drain()
    }

    /// Files still waiting to reach Photos.
    var queued: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: queueDir, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Save everything queued, one at a time. Safe to call at any time; does nothing (and
    /// never prompts) when the queue is empty.
    func drain() {
        guard worker == nil else { needsAnotherPass = true; return }
        guard !queued.isEmpty else { return }
        worker = Task {
            repeat {
                needsAnotherPass = false
                await savePass()
            } while needsAnotherPass
            worker = nil
        }
    }

    /// Wait for the current round of saves (tests).
    func waitUntilIdle() async { await worker?.value }

    private func savePass() async {
        let files = queued
        guard !files.isEmpty else { return }
        guard await authorize() else {
            // Don't hoard ~75 MB frames that can never be saved. The session keeps its
            // own copies, which Capture Settings → Save can still export.
            files.forEach { try? FileManager.default.removeItem(at: $0) }
            problem = .denied
            return
        }
        var anyFailed = false
        for file in files {
            do {
                try await save(file)
                try? FileManager.default.removeItem(at: file)
            } catch {
                anyFailed = true   // stays queued; the others still get their turn
            }
        }
        problem = anyFailed ? .failed : nil
    }
}
#endif
