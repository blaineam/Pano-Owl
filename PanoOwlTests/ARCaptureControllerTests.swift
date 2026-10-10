#if os(iOS)
import Testing
import Foundation
import UIKit
import simd
import PanoCore
@testable import Pano_Owl

/// The capture controller's device-independent logic: mode switching, the Rig Guide grid
/// configuration, the scene-derived drift budget, frame bookkeeping and session recovery.
/// None of it starts ARKit — the simulator has no world tracking, and `start()` /
/// `resumeSession()` are gated on `isSupported`, which is part of what's checked here.
@MainActor
@Suite("ARCaptureController logic", .serialized)
struct ARCaptureControllerTests {

    /// Run `body` with the pending-capture store pointed at a fresh folder. Synchronous on
    /// the main actor, so no other suite can observe the process-global override.
    private func withStore(_ body: (URL) throws -> Void) rethrows {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ARCaptureTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        PendingCaptureStore.directoryOverride = dir
        defer {
            PendingCaptureStore.directoryOverride = nil
            try? FileManager.default.removeItem(at: dir)
        }
        try body(dir)
    }

    private func frame(_ cell: Int, in dir: URL, brackets: Int = 0, camera: SourceCamera? = nil) throws -> ARCapturedFrame {
        let url = dir.appendingPathComponent("f\(cell).heic")
        try Data("frame".utf8).write(to: url)
        var bracketURLs: [URL]?
        if brackets > 0 {
            bracketURLs = try (0..<brackets).map { i in
                let u = dir.appendingPathComponent("f\(cell)-e\(i).heic")
                try Data("b".utf8).write(to: u)
                return u
            }
        }
        return ARCapturedFrame(cellID: cell, url: url, yaw: Double(cell) * 20, pitch: 0, thumbnail: nil,
                               brackets: bracketURLs, camera: camera)
    }

    /// Let the deferred `reset()` that mode switches schedule run.
    private func settle(_ c: ARCaptureController, until done: () -> Bool) async {
        for _ in 0..<200 where !done() { await Task.yield() }
    }

    // MARK: - Modes

    @Test("Fresh controller: pivot capture, idle, nothing captured")
    func defaults() {
        let c = ARCaptureController()
        #expect(c.captureMode == .pivot)
        #expect(!c.isGuide && !c.usesPlane)
        #expect(!c.started && !c.running)
        #expect(c.captures.isEmpty && c.capturedURLs.isEmpty)
        #expect(c.capturedExposureLayers == nil)
        #expect(c.capturedCameras == nil)
        #expect(c.statusText == "Move the phone slowly to start tracking")
        #expect(c.autoCapture && c.settingsLocked && !c.rawCapture)
        #expect(c.hdrMode == .off)
        #expect(ARCaptureController.Mode.allCases.map(\.rawValue) == ["Pivot", "Planar", "Rig Guide"])
    }

    @Test("Switching mode commits at once, then resets for the new mode")
    func modeSwitch() async {
        let c = ARCaptureController()
        c.setCaptureMode(.planar)
        #expect(c.captureMode == .planar && c.usesPlane)
        await settle(c) { c.statusText == "Point at the surface to detect it" }
        #expect(c.statusText == "Point at the surface to detect it")

        c.setCaptureMode(.guide)
        #expect(c.isGuide && !c.usesPlane)
        await settle(c) { c.statusText.hasPrefix("Pan slowly") }
        #expect(c.statusText == "Pan slowly to start tracking, then anchor your start point")

        c.setGuidePlanar(true)
        #expect(c.guidePlanar && c.usesPlane, "a planar Rig Guide lays its cells on the surface")
        c.setGuidePlanar(true)   // no-op
        #expect(c.guidePlanar)

        c.setCaptureMode(.pivot)
        await settle(c) { c.statusText.hasPrefix("Move") }
        #expect(c.statusText == "Move the phone slowly to start tracking")
        c.setCaptureMode(.pivot)   // same mode: nothing to do
        #expect(c.captureMode == .pivot)
    }

    // MARK: - Rig Guide

    @Test("Guide field of view follows lens, sensor preset and custom sensor size")
    func guideFOV() {
        let c = ARCaptureController()
        let ff = c.guideFOV
        #expect(abs(ff.h - 54.43) < 0.05 && abs(ff.v - 37.85) < 0.05, "\(ff)")
        c.guideFocalMM = 24
        #expect(abs(c.guideFOV.h - 73.74) < 0.05)
        c.guideSensor = .mft
        #expect(c.guideFOV.h < 40)
        c.guideSensor = .custom
        c.guideSensorCustomW = 10; c.guideSensorCustomH = 10
        #expect(abs(c.guideFOV.h - c.guideFOV.v) < 1e-9, "a square custom sensor has equal FOVs")
    }

    @Test("Rebuilding the guide plan clears check-offs only in Rig Guide")
    func rebuildGuidePlan() {
        let c = ARCaptureController()
        c.guideCount = 4
        c.rebuildGuidePlan()
        #expect(c.guideCount == 4, "not in Rig Guide → untouched")
        c.captureMode = .guide
        c.rebuildGuidePlan()
        #expect(c.guideCount == 0 && c.guideCapturedPoints.isEmpty)
    }

    // MARK: - Drift

    @Test("Hold-still drift maps into the capture orientation's screen axes")
    func captureDriftScreenAxes() {
        let c = ARCaptureController()
        c.captureDriftCM = SIMD2(1, 2)
        c.interfaceOrientation = .portrait
        #expect(c.captureDriftScreenCM == SIMD2(1, -2))
        c.interfaceOrientation = .landscapeLeft
        #expect(c.captureDriftScreenCM == SIMD2(2, 1))
        c.interfaceOrientation = .landscapeRight
        #expect(c.captureDriftScreenCM == SIMD2(-2, -1))
        c.interfaceOrientation = .portraitUpsideDown
        #expect(c.captureDriftScreenCM == SIMD2(-1, 2))
    }

    @Test("The pivot drift budget is derived from scene depth, falling back to the fixed limit")
    func pivotDriftBudget() {
        let c = ARCaptureController()
        #expect(c.pivotDriftBudgetCM == ARCaptureController.pivotDriftSoftCM, "no depth yet")
        #expect(c.pivotParallaxPx(frameWidth: 8064) == nil)
        #expect(!c.pivotBudgetIsBinding)

        c.focalPerWidth = 0.67
        c.nearestDepthM = 3          // a fence three metres away
        let budget = c.pivotDriftBudgetCM
        #expect(abs(budget - 100 * 3 * ARCaptureController.acceptableParallaxFrac / 0.67) < 1e-9)
        #expect(budget < 2 && c.pivotBudgetIsBinding, "a close subject tightens the budget: \(budget)")
        c.pivotDriftCM = 9
        let px = c.pivotParallaxPx(frameWidth: 8064) ?? 0
        #expect(px > 150, "9 cm against 3 m is ruinous parallax: \(px) px")

        c.nearestDepthM = 50         // open landscape
        #expect(c.pivotDriftBudgetCM > ARCaptureController.pivotDriftSoftCM)
        #expect(!c.pivotBudgetIsBinding)
        c.nearestDepthM = 0.1        // implausible depth → ignored
        #expect(c.pivotDriftBudgetCM == ARCaptureController.pivotDriftSoftCM)

        #expect(!c.pivotDriftActive, "coaching only shows once a pivot capture has started")
    }

    // MARK: - Frames

    @Test("Captured frames expose URLs, HDR layers and measured cameras in order")
    func capturedFrameViews() throws {
        try withStore { dir in
            let c = ARCaptureController()
            let cam = SourceCamera(rotation: matrix_identity_float3x3, focalPx: 1400,
                                   principalPoint: SIMD2(960, 540), referenceSize: SIMD2(1920, 1080))
            c.captures = [try frame(0, in: dir, brackets: 3, camera: cam), try frame(1, in: dir)]
            #expect(c.capturedURLs.map(\.lastPathComponent) == ["f0.heic", "f1.heic"])
            let layers = try #require(c.capturedExposureLayers)
            #expect(layers.count == 3)
            #expect(layers[0].map(\.lastPathComponent) == ["f0-e0.heic", "f1.heic"],
                    "a cell without brackets reuses its single frame in every layer")
            #expect(layers[2][0].lastPathComponent == "f0-e2.heic")
            let cams = try #require(c.capturedCameras)
            #expect(cams.count == 2 && cams[0] != nil && cams[1] == nil)
        }
    }

    @Test("Redo drops one frame and its files; reset drops everything")
    func redoAndReset() throws {
        try withStore { dir in
            let c = ARCaptureController()
            let a = try frame(0, in: dir, brackets: 2), b = try frame(1, in: dir)
            c.captures = [a, b]
            c.redo(a.id)
            #expect(c.captures.map(\.cellID) == [1])
            #expect(!FileManager.default.fileExists(atPath: a.url.path))
            #expect(!FileManager.default.fileExists(atPath: a.brackets![0].path))
            #expect(c.statusText == "Removed — re-aim to recapture.")
            c.redo(UUID())   // unknown id → nothing
            #expect(c.captures.count == 1)

            c.guideCount = 3; c.pivotDriftCM = 12; c.nearestDepthM = 2
            c.reset()
            #expect(c.captures.isEmpty && c.guideCount == 0)
            #expect(c.pivotDriftCM == 0 && c.nearestDepthM == nil)
            #expect(!FileManager.default.fileExists(atPath: b.url.path), "reset clears the pending store")
        }
    }

    // MARK: - Session lifecycle on a device without ARKit

    @Test("Without world tracking nothing starts, and a saved session can only be discarded")
    func noARKitLifecycle() throws {
        #expect(!ARCaptureController.isSupported, "the simulator has no ARKit")
        try withStore { dir in
            let c = ARCaptureController()
            c.start()
            #expect(!c.running && c.photoResolutions.isEmpty, "start() is gated on isSupported")
            c.shutterTapped()   // no AR frame → cannot anchor
            #expect(!c.started && c.captures.isEmpty)
            c.persistSession()  // not started → writes nothing
            #expect(!PendingCaptureStore.hasResumableSession)

            // A resumable session on disk: two frames + state + world map.
            for i in 0..<2 { try Data("f".utf8).write(to: dir.appendingPathComponent("p\(i).heic")) }
            PendingCaptureStore.save([.init(cellID: 0, file: "p0.heic", yaw: 0, pitch: 0),
                                      .init(cellID: 1, file: "p1.heic", yaw: 30, pitch: 0)])
            PendingCaptureStore.saveState(.init(mode: "pivot", center: [0, 0, 0], hFwd0: [0, 0, -1],
                                                hRight0: [1, 0, 0], planeOrigin: [0, 0, 0], planeNormal: [0, 0, 1],
                                                planeU: [1, 0, 0], planeV: [0, 1, 0], planeSpacing: 0.2, planeDistance: 1))
            try Data("map".utf8).write(to: PendingCaptureStore.worldMapURL)
            #expect(c.canResume)
            c.resumeSession()
            #expect(!c.started && c.captures.isEmpty, "no ARKit → never re-enters the session")
            c.discardSession()
            #expect(!c.canResume && PendingCaptureStore.count == 0)
            c.stop()
            #expect(!c.running)
        }
    }

    @Test("Lens, resolution and RAW choices are recorded for the next still")
    func stillSettings() {
        let c = ARCaptureController()
        c.selectLens(.ultraWide)
        #expect(c.currentLens == .ultraWide)
        c.selectLens(.ultraWide)   // same lens: no-op
        #expect(c.currentLens == .ultraWide)
        let r = PhotoResolutionOption(width: 4032, height: 3024)
        c.selectResolution(r)
        #expect(c.selectedResolution == r)
        c.setRAWCapture(true)
        #expect(c.rawCapture)
        c.setRAWCapture(false)
        #expect(!c.rawCapture)
        _ = c.hdrAvailable
        #expect(CameraLens.allCases.map(\.rawValue) == ["0.5×", "1×", "Tele"])
        #expect(CameraLens.wide.deviceType == .builtInWideAngleCamera)
    }
}
#endif
