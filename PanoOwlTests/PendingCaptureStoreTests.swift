import Testing
import Foundation
import simd
import PanoCore
@testable import Pano_Owl

/// Crash/background recovery for guided capture ("capture now, stitch later").
///
/// `PendingCaptureStore` is the only thing standing between a jetsam mid-capture and
/// the user losing every frame they just shot, so each test drives the real store
/// against its own scratch folder (via `directoryOverride`) and checks what a relaunch
/// would actually read back. Serialized: the override is process-global.
@Suite("PendingCaptureStore crash recovery", .serialized)
@MainActor
struct PendingCaptureStoreTests {

    /// Run `body` with the store pointed at a fresh empty folder.
    private func withStore(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PendingCaptureTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        PendingCaptureStore.directoryOverride = dir
        defer {
            PendingCaptureStore.directoryOverride = nil
            try? FileManager.default.removeItem(at: dir)
        }
        try body(dir)
    }

    @discardableResult
    private func touch(_ name: String, in dir: URL, bytes: String = "frame") throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(bytes.utf8).write(to: url)
        return url
    }

    private static func camera(focal: Float) -> SourceCamera {
        SourceCamera(rotation: matrix_identity_float3x3, focalPx: focal,
                     principalPoint: SIMD2(960, 540), referenceSize: SIMD2(1920, 1080),
                     radialDistortion: SIMD2(0.01, -0.002), gravity: SIMD3(0, 1, 0))
    }

    // MARK: - Manifest

    @Test("save → entries round-trips every field, in order")
    func saveEntriesRoundTrip() throws {
        try withStore { dir in
            try touch("a.heic", in: dir); try touch("b.heic", in: dir)
            try touch("b-0.heic", in: dir); try touch("b-1.heic", in: dir)
            PendingCaptureStore.save([
                .init(cellID: 7, file: "a.heic", yaw: 30, pitch: -10),
                .init(cellID: 9, file: "b.heic", yaw: 60, pitch: 15, bracketFiles: ["b-0.heic", "b-1.heic"],
                      camera: .init(Self.camera(focal: 1400))),
            ])
            let back = PendingCaptureStore.entries()
            try #require(back.count == 2)
            #expect(back.map(\.cellID) == [7, 9])
            #expect(back.map(\.file) == ["a.heic", "b.heic"])
            #expect(back[0].yaw == 30 && back[0].pitch == -10)
            #expect(back[1].yaw == 60 && back[1].pitch == 15)
            #expect(back[0].bracketFiles == nil && back[0].camera == nil)
            #expect(back[1].bracketFiles == ["b-0.heic", "b-1.heic"])
            #expect(back[1].camera?.sourceCamera?.focalPx == 1400)
            #expect(PendingCaptureStore.urls() == [dir.appendingPathComponent("a.heic"),
                                                   dir.appendingPathComponent("b.heic")])
            #expect(PendingCaptureStore.count == 2)
        }
    }

    @Test("Rows whose frame file is gone are dropped (a partial write never surfaces)")
    func missingFramesDropped() throws {
        try withStore { dir in
            try touch("keep1.heic", in: dir); try touch("keep2.heic", in: dir)
            PendingCaptureStore.save([
                .init(cellID: 1, file: "keep1.heic", yaw: 0, pitch: 0),
                .init(cellID: 2, file: "gone.heic", yaw: 30, pitch: 0),
                .init(cellID: 3, file: "keep2.heic", yaw: 60, pitch: 0),
            ])
            #expect(PendingCaptureStore.entries().map(\.cellID) == [1, 3])
            #expect(PendingCaptureStore.urls().map(\.lastPathComponent) == ["keep1.heic", "keep2.heic"])
            // directions() stays parallel to the surviving rows, not the manifest.
            #expect(PendingCaptureStore.directions().count == 2)
        }
    }

    @Test("A pre-2.3 manifest (no camera, no brackets) still decodes")
    func oldManifestDecodes() throws {
        try withStore { dir in
            try touch("f0.jpg", in: dir); try touch("f1.jpg", in: dir)
            let legacy = """
            [{"cellID":0,"file":"f0.jpg","yaw":0,"pitch":0},
             {"cellID":1,"file":"f1.jpg","yaw":45.5,"pitch":-20}]
            """
            try Data(legacy.utf8).write(to: dir.appendingPathComponent("manifest.json"))
            let back = PendingCaptureStore.entries()
            #expect(back.count == 2)
            #expect(back[1].yaw == 45.5 && back[1].pitch == -20)
            #expect(back.allSatisfy { $0.camera == nil && $0.bracketFiles == nil })
            #expect(PendingCaptureStore.hasPending)
            #expect(PendingCaptureStore.cameras() == nil, "no measured cameras in an old manifest")
            #expect(PendingCaptureStore.exposureLayers() == nil)
        }
    }

    @Test("A corrupt or missing manifest reads as nothing pending, not a crash")
    func corruptManifest() throws {
        try withStore { dir in
            #expect(PendingCaptureStore.entries().isEmpty, "no manifest at all")
            try touch("f0.jpg", in: dir)
            try Data("{ this is not json".utf8).write(to: dir.appendingPathComponent("manifest.json"))
            #expect(PendingCaptureStore.entries().isEmpty)
            #expect(!PendingCaptureStore.hasPending)
            #expect(!PendingCaptureStore.hasResumableSession)
        }
    }

    @Test("Manifest names that are paths, not plain filenames, never surface")
    func manifestNamesMustBePlainFilenames() throws {
        try withStore { dir in
            try touch("a.jpg", in: dir)
            try touch("b.jpg", in: dir)
            // A file one level above the store that "../" would reach.
            let outside = dir.deletingLastPathComponent().appendingPathComponent("pcs-outside-\(UUID().uuidString).jpg")
            try Data("x".utf8).write(to: outside)
            defer { try? FileManager.default.removeItem(at: outside) }

            PendingCaptureStore.save([
                .init(cellID: 0, file: "a.jpg", yaw: 0, pitch: 0, bracketFiles: ["a.jpg", "../\(outside.lastPathComponent)"]),
                .init(cellID: 1, file: "../\(outside.lastPathComponent)", yaw: 10, pitch: 0),
                .init(cellID: 2, file: outside.path, yaw: 20, pitch: 0),
                .init(cellID: 3, file: "b.jpg", yaw: 30, pitch: 0),
            ])
            let entries = PendingCaptureStore.entries()
            #expect(entries.map(\.cellID) == [0, 3], "only plain-filename rows survive")
            #expect(entries[0].bracketFiles == nil, "a path in the bracket list drops the brackets")
            #expect(PendingCaptureStore.urls().allSatisfy { $0.deletingLastPathComponent().path == dir.path })
        }
    }

    @Test("hasPending needs at least two frames — one frame can't be stitched")
    func hasPendingThreshold() throws {
        try withStore { dir in
            try touch("a.jpg", in: dir); try touch("b.jpg", in: dir)
            PendingCaptureStore.save([.init(cellID: 0, file: "a.jpg", yaw: 0, pitch: 0)])
            #expect(!PendingCaptureStore.hasPending)
            PendingCaptureStore.save([.init(cellID: 0, file: "a.jpg", yaw: 0, pitch: 0),
                                      .init(cellID: 1, file: "b.jpg", yaw: 30, pitch: 0)])
            #expect(PendingCaptureStore.hasPending)
        }
    }

    @Test("A live session resumes only with frames AND world map AND session state")
    func resumableNeedsAllThree() throws {
        try withStore { dir in
            try touch("a.jpg", in: dir); try touch("b.jpg", in: dir)
            PendingCaptureStore.save([.init(cellID: 0, file: "a.jpg", yaw: 0, pitch: 0),
                                      .init(cellID: 1, file: "b.jpg", yaw: 30, pitch: 0)])
            #expect(!PendingCaptureStore.hasResumableSession, "frames only")
            try Data([1, 2, 3]).write(to: PendingCaptureStore.worldMapURL)
            #expect(!PendingCaptureStore.hasResumableSession, "frames + world map, no session.json")
            PendingCaptureStore.saveState(Self.sessionState)
            #expect(PendingCaptureStore.hasResumableSession)
            try FileManager.default.removeItem(at: PendingCaptureStore.worldMapURL)
            #expect(!PendingCaptureStore.hasResumableSession, "world map gone")
        }
    }

    @Test("The resumable session needs the frames too, not just the AR files")
    func resumableNeedsFrames() throws {
        try withStore { _ in
            try Data([1]).write(to: PendingCaptureStore.worldMapURL)
            PendingCaptureStore.saveState(Self.sessionState)
            #expect(!PendingCaptureStore.hasResumableSession)
        }
    }

    // MARK: - HDR layers

    @Test("exposureLayers is nil when no cell was bracketed")
    func noBracketsNoLayers() throws {
        try withStore { dir in
            try touch("a.jpg", in: dir); try touch("b.jpg", in: dir)
            PendingCaptureStore.save([.init(cellID: 0, file: "a.jpg", yaw: 0, pitch: 0),
                                      .init(cellID: 1, file: "b.jpg", yaw: 30, pitch: 0)])
            #expect(PendingCaptureStore.exposureLayers() == nil)
        }
    }

    @Test("Bracketed cells give one layer per exposure; unbracketed and broken cells fall back to the 0 EV frame")
    func layersFromBrackets() throws {
        try withStore { dir in
            for n in ["a.jpg", "a-d.jpg", "a-m.jpg", "a-b.jpg",
                      "b.jpg",
                      "c.jpg", "c-d.jpg", "c-b.jpg"] { try touch(n, in: dir) }
            PendingCaptureStore.save([
                .init(cellID: 0, file: "a.jpg", yaw: 0, pitch: 0, bracketFiles: ["a-d.jpg", "a-m.jpg", "a-b.jpg"]),
                .init(cellID: 1, file: "b.jpg", yaw: 30, pitch: 0),                         // no brackets
                .init(cellID: 2, file: "c.jpg", yaw: 60, pitch: 0,
                      bracketFiles: ["c-d.jpg", "c-m-MISSING.jpg", "c-b.jpg"]),             // one bracket lost
            ])
            let layers = try #require(PendingCaptureStore.exposureLayers())
            #expect(layers.count == 3, "one layer per bracket exposure")
            #expect(layers.allSatisfy { $0.count == 3 }, "every layer stays parallel to urls()")
            let names = layers.map { $0.map(\.lastPathComponent) }
            #expect(names[0] == ["a-d.jpg", "b.jpg", "c-d.jpg"])
            #expect(names[1] == ["a-m.jpg", "b.jpg", "c.jpg"], "missing bracket file → the 0 EV frame")
            #expect(names[2] == ["a-b.jpg", "b.jpg", "c-b.jpg"])
        }
    }

    @Test("A cell with fewer brackets than the set reuses its single frame on every layer")
    func shortBracketCell() throws {
        try withStore { dir in
            for n in ["a.jpg", "a0.jpg", "a1.jpg", "a2.jpg", "b.jpg", "b0.jpg", "b1.jpg"] { try touch(n, in: dir) }
            PendingCaptureStore.save([
                .init(cellID: 0, file: "a.jpg", yaw: 0, pitch: 0, bracketFiles: ["a0.jpg", "a1.jpg", "a2.jpg"]),
                .init(cellID: 1, file: "b.jpg", yaw: 30, pitch: 0, bracketFiles: ["b0.jpg", "b1.jpg"]),
            ])
            let layers = try #require(PendingCaptureStore.exposureLayers())
            #expect(layers.count == 3)
            #expect(layers.map { $0[1].lastPathComponent } == ["b.jpg", "b.jpg", "b.jpg"])
        }
    }

    // MARK: - Frame writes

    /// Total bytes of every file in `dir` (what the capture actually cost the disk).
    private func bytesOnDisk(_ dir: URL) throws -> Int {
        try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])
            .reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
    }

    @Test("A single frame is written once, byte for byte")
    func writeSingleFrame() throws {
        try withStore { dir in
            let frame = Data(repeating: 7, count: 4096)
            let (url, brackets) = try PendingCaptureStore.writeFrame(frame, brackets: nil, cellID: 3, ext: "heic")
            #expect(brackets == nil)
            #expect(try Data(contentsOf: url) == frame)
            #expect(try bytesOnDisk(dir) == frame.count)
        }
    }

    /// App Store disk-write diagnostic (2.5.4): the HDR path wrote the 0 EV frame AND the
    /// same bytes again as the middle bracket — with 75 MB ProRAW frames, a third of every
    /// bracketed cell's writes were a duplicate.
    @Test("An HDR cell writes each bracket once — the 0 EV frame is the middle bracket's file, not a copy")
    func writeBracketsWithoutDuplicate() throws {
        try withStore { dir in
            let brackets = (0..<3).map { Data(repeating: UInt8($0), count: 4096 * ($0 + 1)) }
            let frame = brackets[brackets.count / 2]
            let (url, urls) = try PendingCaptureStore.writeFrame(frame, brackets: brackets, cellID: 5, ext: "dng")
            let bracketURLs = try #require(urls)
            #expect(bracketURLs.count == 3)
            #expect(try bracketURLs.map { try Data(contentsOf: $0) } == brackets, "dark→bright, intact")
            #expect(try Data(contentsOf: url) == frame)
            #expect(url == bracketURLs[1], "the registration frame reuses the middle bracket file")
            #expect(try bytesOnDisk(dir) == brackets.reduce(0) { $0 + $1.count },
                    "no byte is written twice")
        }
    }

    @Test("A registration frame that isn't one of the brackets is still written")
    func writeBracketsDistinctFrame() throws {
        try withStore { dir in
            let brackets = [Data(repeating: 1, count: 100), Data(repeating: 2, count: 100)]
            let frame = Data(repeating: 9, count: 100)
            let (url, urls) = try PendingCaptureStore.writeFrame(frame, brackets: brackets, cellID: 1, ext: "heic")
            #expect(try Data(contentsOf: url) == frame)
            #expect(try #require(urls).contains(url) == false)
            #expect(try bytesOnDisk(dir) == 300)
        }
    }

    // MARK: - Cameras

    @Test("cameras() is nil with no measured camera, and parallel to urls() otherwise")
    func camerasParallel() throws {
        try withStore { dir in
            for n in ["a.jpg", "b.jpg", "c.jpg"] { try touch(n, in: dir) }
            PendingCaptureStore.save([.init(cellID: 0, file: "a.jpg", yaw: 0, pitch: 0),
                                      .init(cellID: 1, file: "b.jpg", yaw: 30, pitch: 0)])
            #expect(PendingCaptureStore.cameras() == nil)

            PendingCaptureStore.save([
                .init(cellID: 0, file: "a.jpg", yaw: 0, pitch: 0, camera: .init(Self.camera(focal: 1000))),
                .init(cellID: 1, file: "b.jpg", yaw: 30, pitch: 0),
                .init(cellID: 2, file: "c.jpg", yaw: 60, pitch: 0, camera: .init(Self.camera(focal: 1200))),
            ])
            let cams = try #require(PendingCaptureStore.cameras())
            #expect(cams.count == PendingCaptureStore.urls().count)
            #expect(cams[0]?.focalPx == 1000)
            #expect(cams[1] == nil, "a frame without a camera keeps its slot")
            #expect(cams[2]?.focalPx == 1200)
            #expect(cams[0]?.radialDistortion == SIMD2(0.01, -0.002))
            #expect(cams[0]?.gravity == SIMD3(0, 1, 0))
        }
    }

    @Test("A stored camera with a malformed rotation decodes to nil, not garbage")
    func malformedStoredCamera() throws {
        var stored = PendingCaptureStore.StoredCamera(Self.camera(focal: 900))
        stored.rotation = [1, 0, 0]
        #expect(stored.sourceCamera == nil)
    }

    // MARK: - Session state + clear

    static let sessionState = PendingCaptureStore.SessionState(
        mode: "planar", center: [0.1, 1.2, -0.5], hFwd0: [0, 0, -1], hRight0: [1, 0, 0],
        planeOrigin: [0, 1, -2], planeNormal: [0, 0, 1], planeU: [1, 0, 0], planeV: [0, 1, 0],
        planeSpacing: 0.35, planeDistance: 1.8)

    @Test("SessionState round-trips through session.json")
    func sessionStateRoundTrip() throws {
        try withStore { _ in
            #expect(PendingCaptureStore.loadState() == nil)
            PendingCaptureStore.saveState(Self.sessionState)
            let back = try #require(PendingCaptureStore.loadState())
            #expect(back.mode == "planar")
            #expect(back.center == [0.1, 1.2, -0.5])
            #expect(back.hFwd0 == [0, 0, -1] && back.hRight0 == [1, 0, 0])
            #expect(back.planeOrigin == [0, 1, -2] && back.planeNormal == [0, 0, 1])
            #expect(back.planeU == [1, 0, 0] && back.planeV == [0, 1, 0])
            #expect(back.planeSpacing == 0.35 && back.planeDistance == 1.8)
        }
    }

    @Test("clear() empties the folder — frames, manifest, world map and state")
    func clearEmpties() throws {
        try withStore { dir in
            try touch("a.jpg", in: dir); try touch("b.jpg", in: dir)
            PendingCaptureStore.save([.init(cellID: 0, file: "a.jpg", yaw: 0, pitch: 0),
                                      .init(cellID: 1, file: "b.jpg", yaw: 30, pitch: 0)])
            try Data([1]).write(to: PendingCaptureStore.worldMapURL)
            PendingCaptureStore.saveState(Self.sessionState)
            #expect(PendingCaptureStore.hasResumableSession)

            PendingCaptureStore.clear()
            let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(left.isEmpty, "left behind: \(left)")
            #expect(!PendingCaptureStore.hasPending)
            #expect(PendingCaptureStore.loadState() == nil)
        }
    }

    // MARK: - Directions

    @Test("direction(yaw:pitch:) is a unit vector pointing where the angles say")
    func cardinalDirections() {
        func close(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Bool { simd_length(a - b) < 1e-5 }
        #expect(close(PendingCaptureStore.direction(yaw: 0, pitch: 0), SIMD3(1, 0, 0)))
        #expect(close(PendingCaptureStore.direction(yaw: 90, pitch: 0), SIMD3(0, 1, 0)))
        #expect(close(PendingCaptureStore.direction(yaw: 180, pitch: 0), SIMD3(-1, 0, 0)))
        #expect(close(PendingCaptureStore.direction(yaw: -90, pitch: 0), SIMD3(0, -1, 0)))
        #expect(close(PendingCaptureStore.direction(yaw: 0, pitch: 90), SIMD3(0, 0, 1)))
        #expect(close(PendingCaptureStore.direction(yaw: 123, pitch: -90), SIMD3(0, 0, -1)))
        for yaw in stride(from: -180.0, through: 180, by: 37) {
            for pitch in stride(from: -80.0, through: 80, by: 20) {
                #expect(abs(simd_length(PendingCaptureStore.direction(yaw: yaw, pitch: pitch)) - 1) < 1e-5)
            }
        }
        // Relative angle is what registration's match mask uses: 30° apart stays 30° apart.
        let a = PendingCaptureStore.direction(yaw: 10, pitch: 0)
        let b = PendingCaptureStore.direction(yaw: 40, pitch: 0)
        #expect(abs(acos(simd_dot(a, b)) * 180 / .pi - 30) < 1e-3)
    }
}
