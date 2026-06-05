import Testing
import Foundation
@testable import PanoCore
@testable import PanoStitch
@testable import PanoCapture

struct EngineTests {

    @Test("Engine reports a coherent backend + online state")
    func backendState() {
        let engine = PanoEngine()
        #expect(engine.backendDescription.contains("Metal"))
        // Online iff the OpenCV registration binary is linked (stub → offline).
        if engine.isEngineOnline {
            #expect(engine.backendDescription.contains("opencv"))
        } else {
            #expect(engine.backendDescription.contains("offline"))
        }
    }

    @Test("An undecodable frame surfaces a PanoError, not a crash")
    func badFrameThrows() async {
        let engine = PanoEngine()
        let tmp = FileManager.default.temporaryDirectory
        // Junk bytes — ingest can't decode this, so it should throw cleanly.
        let frame = tmp.appendingPathComponent("frame-\(UUID().uuidString).png")
        FileManager.default.createFile(atPath: frame.path, contents: Data([0, 1, 2, 3]))
        defer { try? FileManager.default.removeItem(at: frame) }

        let request = StitchRequest(
            images: [PanoSourceImage(url: frame)],
            options: StitchOptions(projection: .spherical),
            outputDirectory: tmp)

        await #expect(throws: PanoError.self) {
            _ = try await engine.stitch(request)
        }
    }

    @Test("Empty image set is rejected before touching the engine")
    func emptyRejected() async {
        let engine = PanoEngine()
        let request = StitchRequest(images: [], outputDirectory: FileManager.default.temporaryDirectory)
        await #expect(throws: PanoError.self) {
            _ = try await engine.stitch(request)
        }
    }

    @Test("Capture plan builds a 360° row with sane overlap")
    func capturePlanGrid() {
        // 60° horizontal FOV, 30% overlap → step 42° → ceil(360/42)=9 frames, 1 row.
        let plan = CapturePlan(geometry: .rotational, projection: .spherical,
                               horizontalFOV: 60, verticalFOV: 45,
                               horizontalSweep: 360, verticalSweep: 0, overlap: 0.3)
        #expect(plan.rows == 1)
        #expect(plan.columns == 9)
        #expect(plan.targets.count == 9)
        #expect(plan.targets.first?.yawDegrees == 0)
    }
}
