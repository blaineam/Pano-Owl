import Testing
import Foundation
@testable import PanoStitch
import PanoTypes

/// Locks in the planar canvas guards (`Stitcher.planarComposeScale`) — the checks
/// that keep a degenerate fallback homography (rotational registration failed) from
/// composing a runaway canvas. The motivating incident: a 14-frame ~160 MP capture
/// slipped past the old 24×-area soft cap as a 30645×49658 (1.5 GP) canvas with an
/// 847 MP single footprint and was killed mid-compose.
struct PlanarCanvasCapTests {

    /// ~11.4 MP frames, the incident's shape.
    private let frame = (w: 3900, h: 2925)

    @Test("A sane mosaic (canvas < inputs) composes at full scale")
    func saneMosaicUnscaled() throws {
        let sizes = Array(repeating: frame, count: 4)
        // 4 frames in a strip with overlap: canvas smaller than the summed inputs.
        let s = try Stitcher.planarComposeScale(canvasW: frame.w * 3, canvasH: frame.h,
                                                footprints: sizes, srcSizes: sizes,
                                                longSideCap: 65536)
        #expect(s == 1.0)
    }

    @Test("The incident geometry (847 MP footprint from an 11 MP frame) hard-fails")
    func incidentHardFails() {
        let sizes = Array(repeating: frame, count: 14)
        // One frame stretched to ~847 MP (×74 its own pixels) inside a 30645×49658 canvas.
        var footprints = Array(repeating: frame, count: 14)
        footprints[5] = (w: 26_000, h: 32_600)
        expectNeedMoreImages {
            _ = try Stitcher.planarComposeScale(canvasW: 30_645, canvasH: 49_658,
                                                footprints: footprints, srcSizes: sizes,
                                                longSideCap: 65536)
        }
    }

    @Test("Frames scattered far apart (huge canvas, unstretched footprints) hard-fail")
    func scatteredFramesHardFail() {
        let sizes = Array(repeating: frame, count: 4)
        // Footprints stay frame-sized but the bounding box is ~50× the total input.
        expectNeedMoreImages {
            _ = try Stitcher.planarComposeScale(canvasW: frame.w * 16, canvasH: frame.h * 16,
                                                footprints: sizes, srcSizes: sizes,
                                                longSideCap: 65536)
        }
    }

    /// PanoError isn't Equatable, so match the case by hand.
    private func expectNeedMoreImages(_ body: () throws -> Void) {
        do { try body(); Issue.record("expected PanoError.needMoreImages, nothing thrown") }
        catch PanoError.needMoreImages {}
        catch { Issue.record("expected PanoError.needMoreImages, got \(error)") }
    }

    @Test("A moderately oversized canvas is downscaled to the 4×-input detail cap")
    func detailCapDownscales() throws {
        let sizes = Array(repeating: frame, count: 4)
        // Diagonal-ish capture: bbox ~9× the input area, no per-frame stretch → compose,
        // but scaled back so the canvas lands on 4× the input pixels.
        let canvasW = frame.w * 6, canvasH = frame.h * 6
        let s = try Stitcher.planarComposeScale(canvasW: canvasW, canvasH: canvasH,
                                                footprints: sizes, srcSizes: sizes,
                                                longSideCap: 65536)
        #expect(s < 1.0)
        let total = Double(4 * frame.w * frame.h)
        let scaledArea = Double(canvasW) * Double(canvasH) * s * s
        #expect(abs(scaledArea - 4 * total) / (4 * total) < 0.01,
                "scaled canvas \(scaledArea / 1_000_000)MP should be ≈ 4× input \(4 * total / 1_000_000)MP")
    }

    @Test("The long-side cap still applies and combines with the detail cap")
    func longSideCapWins() throws {
        let sizes = Array(repeating: frame, count: 4)
        let s = try Stitcher.planarComposeScale(canvasW: frame.w * 4, canvasH: frame.h,
                                                footprints: sizes, srcSizes: sizes,
                                                longSideCap: 8000)
        #expect(abs(s - 8000.0 / Double(frame.w * 4)) < 1e-9)
    }
}
