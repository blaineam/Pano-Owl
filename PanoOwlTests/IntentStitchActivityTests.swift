import Testing
import Foundation
@testable import Pano_Owl

/// The in-app twin of the Shortcuts progress pill: what RootView's owl overlay and chip
/// read. Uses a private instance — `shared` belongs to the running app.
@MainActor
@Suite("IntentStitchActivity")
struct IntentStitchActivityTests {

    @Test("begin → update → end walks idle → stitching → idle and re-shows a hidden overlay")
    func lifecycle() {
        let a = IntentStitchActivity()
        #expect(a.phase == .idle && !a.hidden && a.pausedJob == nil)

        a.update(stage: "Blending", fraction: 0.5)
        #expect(a.phase == .idle, "progress for a stitch that never began is ignored")

        a.hidden = true
        a.begin(photoCount: 6)
        #expect(!a.hidden, "a new job shows the overlay again")
        guard case .stitching(_, let f0, let n0) = a.phase else { Issue.record("not stitching"); return }
        #expect(f0 == 0 && n0 == 6)

        a.update(stage: "Blending", fraction: 0.42)
        #expect(a.phase == .stitching(stage: "Blending", fraction: 0.42, photoCount: 6))

        a.hidden = true
        a.end()
        #expect(a.phase == .idle && !a.hidden)
    }

    @Test("A paused job is plain data the alert presents")
    func pausedJob() {
        let a = IntentStitchActivity()
        a.pausedJob = .init(id: "job-1", photoCount: 5)
        #expect(a.pausedJob == IntentStitchActivity.PausedJob(id: "job-1", photoCount: 5))
        a.pausedJob = nil
        #expect(a.pausedJob == nil)
    }
}
