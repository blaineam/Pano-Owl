import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PanoCore
@testable import PanoOwl

/// Regression cover for the **Apply crash**: tapping Done on a 20301×11436 (232 MP)
/// stitch killed the app. `finalImage()` decoded the original at full resolution
/// unconditionally and then ran the whole correction chain over it.
///
/// The Apply path's peak was measured against a real 16-bit panorama TIFF and scales
/// linearly with the canvas it renders — about **16.5 bytes per output pixel**:
///
///     synthetic 20301×11436:   9 MP → 226 MB ·  37 MP →  678 MB
///                            126 MP → 2089 MB · 232 MP → 3788 MB
///     device 12490×8072:      43 MP → 769 MB · 101 MP → 1688 MB
///
/// So a 232 MP edit wants ~3.8 GB, on a phone whose own stitch log for that panorama
/// reports roughly 2 GB of headroom. `editPixelCap()` turns the process's reported
/// available memory into a pixel budget, and `loadForEditing` decodes *downsampled*
/// rather than materialising a canvas the process cannot survive.
///
/// These tests use `PANO_AVAIL_MB` — the same process-global override the stitcher
/// honours — so they must hold `StitchGate` while it is set.
@Suite(.serialized)
struct CorrectionApplyBudgetTests {

    /// Write a TIFF of the given size. Content is irrelevant; only the dimensions and
    /// the fact that ImageIO can report them without a full decode matter here.
    private static func writeTIFF(w: Int, h: Int) throws -> URL {
        let bpr = w * 4
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bpr * h, alignment: 64)
        defer { buf.deallocate() }
        memset(buf, 0x80, bpr * h)
        let bmp = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = CGContext(data: buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bmp)!
        let img = ctx.makeImage()!
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cap-\(UUID().uuidString).tiff")
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, nil)
        #expect(CGImageDestinationFinalize(dest))
        return url
    }

    @Test("Edit pixel cap tracks the memory actually available")
    func capTracksAvailableMemory() async {
        await withStitchGate {
            setenv("PANO_AVAIL_MB", "2000", 1)
            let tight = CorrectionModel.editPixelCap()
            setenv("PANO_AVAIL_MB", "6000", 1)
            let roomy = CorrectionModel.editPixelCap()
            unsetenv("PANO_AVAIL_MB")

            #expect(roomy > tight, "a bigger budget must permit a bigger edit")
            // 2 GB of headroom cannot fund a 232 MP edit at the measured ~16.5 B/px.
            #expect(tight < 232_000_000,
                    "a 2 GB budget still allowed a \(tight / 1_000_000) MP edit — that is the crash")
            // …and the ratio should follow the budget rather than being a fixed constant.
            #expect(Double(roomy) / Double(tight) > 2.0)
        }
    }

    /// The crash in one assertion: with a device-like budget, asking to edit the
    /// 20301×11436 panorama must NOT hand back a 232 MP canvas.
    @Test("loadForEditing bounds a 232 MP panorama to the budget")
    func loadForEditingBoundsAGiantPanorama() async throws {
        let url = try Self.writeTIFF(w: 20301, h: 11436)
        defer { try? FileManager.default.removeItem(at: url) }

        await withStitchGate {
            setenv("PANO_AVAIL_MB", "2000", 1)
            let cap = CorrectionModel.editPixelCap()
            let cg = CorrectionModel.loadForEditing(url)
            unsetenv("PANO_AVAIL_MB")

            guard let cg else { Issue.record("loadForEditing returned nil"); return }
            let px = cg.width * cg.height
            #expect(px <= cap,
                    "decoded \(px / 1_000_000) MP against a \(cap / 1_000_000) MP budget")
            #expect(px < 232_000_000)
            // Aspect ratio must survive the downsample, or the edit would be distorted.
            let srcAspect = 20301.0 / 11436.0, outAspect = Double(cg.width) / Double(cg.height)
            #expect(abs(srcAspect - outAspect) < 0.01,
                    "aspect drifted: \(srcAspect) → \(outAspect)")
        }
    }

    /// The cap must not punish ordinary panoramas: anything that fits is loaded whole.
    @Test("A panorama that fits the budget is loaded at full resolution")
    func smallPanoramaIsNotDownscaled() async throws {
        let url = try Self.writeTIFF(w: 2400, h: 1200)
        defer { try? FileManager.default.removeItem(at: url) }

        await withStitchGate {
            setenv("PANO_AVAIL_MB", "2000", 1)
            let cg = CorrectionModel.loadForEditing(url)
            unsetenv("PANO_AVAIL_MB")
            #expect(cg?.width == 2400 && cg?.height == 1200,
                    "a 2.9 MP panorama must not be downscaled")
        }
    }

    /// A reorient-only edit is the default for a 360, and it produces a finished
    /// CGImage before Core Image is ever involved. Rendering it through CIContext
    /// anyway costs another full canvas — at 232 MP, ~928 MB for a no-op copy.
    @Test("A reorient-only edit skips the Core Image stage")
    func reorientOnlyEditSkipsCoreImage() {
        var c = PanoCorrection()
        c.reorientYaw = 30
        #expect(!c.isIdentity)
        #expect(!c.needsCoreImageStage, "reorient alone must not drag in a CI render")

        c.cropTop = 0.1
        #expect(c.needsCoreImageStage, "a crop does need the CI stage")
    }
}
