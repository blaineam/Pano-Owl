import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PanoCore
@testable import Pano_Owl

/// Regression cover for the **Apply crash**, and for the fix that replaced its
/// stop-gap.
///
/// Tapping Done on a 20301×11436 (232 MP) stitch used to kill the app: the correction
/// chain ran stage by stage, each stage realising another full canvas, at a peak that
/// scales linearly with the canvas — about **16.5 bytes per output pixel**:
///
///     synthetic 20301×11436:   9 MP → 226 MB ·  37 MP →  678 MB
///                            126 MP → 2089 MB · 232 MP → 3788 MB
///     device 12490×8072:      43 MP → 769 MB · 101 MP → 1688 MB
///
/// So a 232 MP edit wanted ~3.8 GB on a phone with roughly 2 GB of headroom.
///
/// The first fix bounded the *decode* against a memory budget, which stopped the crash
/// by quietly editing a 232 MP panorama at 92 MP with nothing on screen saying so.
/// That trade is now gone: `CorrectionRenderer` composes the whole chain into one
/// inverse map and renders it band by band from a mapped source at a measured
/// **0.02 B/px**, so the canvas size no longer enters the memory equation at all.
/// What these tests pin is that the editor asks for full resolution, gets it, and —
/// in the residual cases where it genuinely cannot — *says so*.
///
/// These tests use `PANO_AVAIL_MB` / `Stitcher.availMemoryOverrideMB`, which are
/// process-global, so they must hold `StitchGate` while it is set.
@Suite(.serialized)
struct CorrectionApplyBudgetTests {

    /// A panorama on disk in the container the engine produces for large canvases: an
    /// uncompressed single-strip BigTIFF, byte-compatible with `StreamingTIFF`'s output.
    ///
    /// Header and IFD are written for real; the pixel block is **sparse** (`ftruncate`),
    /// so a 232 MP fixture costs a few hundred bytes of memory and no real disk.
    /// `CorrectionRenderer.plan` reads dimensions and layout straight from the IFD and
    /// never touches a pixel, which is the whole point of these tests — and materialising
    /// the canvas instead means a 928 MB allocation that took the Simulator's test host
    /// down with it, failing three unrelated stitch tests that happened to be in flight.
    private static func writeTIFF(w: Int, h: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cap-\(UUID().uuidString).tiff")
        let rowBytes = w * 4
        var d = Data()
        func le(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func le64(_ v: UInt64) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        le(0x4949); le(43); le(8); le(0); le64(16)          // BigTIFF header, IFD at 16

        // tag, type, count, inline value
        let pack8: UInt64 = 8 | (8 << 16) | (8 << 32) | (8 << 48)
        let pack1: UInt64 = 1 | (1 << 16) | (1 << 32) | (1 << 48)
        let ifdBytes = 8 + 11 * 20 + 8
        let dataOffset = UInt64(16 + ifdBytes)
        let entries: [(UInt16, UInt16, UInt64, UInt64)] = [
            (256, 4, 1, UInt64(w)),                     // ImageWidth
            (257, 4, 1, UInt64(h)),                     // ImageLength
            (258, 3, 4, pack8),                         // BitsPerSample
            (259, 3, 1, 1),                             // Compression = none
            (262, 3, 1, 2),                             // Photometric = RGB
            (273, 16, 1, dataOffset),                   // StripOffsets
            (277, 3, 1, 4),                             // SamplesPerPixel
            (278, 4, 1, UInt64(h)),                     // RowsPerStrip = all
            (279, 16, 1, UInt64(rowBytes * h)),         // StripByteCounts
            (338, 3, 1, 2),                             // ExtraSamples = unassociated alpha
            (339, 3, 4, pack1),                         // SampleFormat = uint
        ]
        le64(UInt64(entries.count))
        for e in entries { le(e.0); le(e.1); le64(e.2); le64(e.3) }
        le64(0)                                          // no next IFD
        try d.write(to: url)

        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        try fh.truncate(atOffset: dataOffset + UInt64(rowBytes * h))
        return url
    }

    /// The crash, and its old stop-gap, in one assertion: on a device-like budget a
    /// 232 MP panorama must now plan for a **232 MP** edit, not a 92 MP one.
    @Test("A 232 MP panorama plans a full-resolution edit on a 2 GB budget")
    func giantPanoramaEditsAtFullResolution() async throws {
        let url = try Self.writeTIFF(w: 20301, h: 11436)
        defer { try? FileManager.default.removeItem(at: url) }

        await withStitchGate {
            setenv("PANO_AVAIL_MB", "2000", 1)
            defer { unsetenv("PANO_AVAIL_MB") }
            let work = FileManager.default.temporaryDirectory
            guard let plan = CorrectionRenderer.plan(source: url, correction: PanoCorrection(),
                                                     workDirectory: work) else {
                Issue.record("plan returned nil for a readable panorama")
                return
            }
            #expect(plan.outputWidth == 20301 && plan.outputHeight == 11436,
                    "the edit must keep every pixel: \(plan.outputWidth)×\(plan.outputHeight)")
            #expect(plan.outputPixels > 232_000_000 - 1_000_000)
            let refused = "a 232 MP edit was refused full resolution on a 2 GB budget — that is "
                + "the silent downscale coming back"
            #expect(plan.isFullResolution, "\(refused)")
            // The whole claim in one number: the peak does not scale with the canvas.
            let peak = "planned peak \(plan.estimatedPeakBytes / 1_048_576) MB should be O(band), "
                + "not the 3788 MB the staged chain needed"
            #expect(plan.estimatedPeakBytes < 128 * 1_048_576, "\(peak)")
        }
    }

    /// A small panorama is of course unaffected — and takes the same path, so there is
    /// no size-dependent branch that can drift.
    @Test("A small panorama plans the same full-resolution path")
    func smallPanoramaIsNotDownscaled() async throws {
        let url = try Self.writeTIFF(w: 2400, h: 1200)
        defer { try? FileManager.default.removeItem(at: url) }
        await withStitchGate {
            setenv("PANO_AVAIL_MB", "2000", 1)
            defer { unsetenv("PANO_AVAIL_MB") }
            let plan = CorrectionRenderer.plan(source: url, correction: PanoCorrection(),
                                               workDirectory: FileManager.default.temporaryDirectory)
            #expect(plan?.outputWidth == 2400 && plan?.outputHeight == 1200)
            #expect(plan?.isFullResolution == true)
        }
    }

    /// A crop changes the output size, and the editor's status line reads it from the
    /// same geometry the render uses — so what it promises is what gets written.
    @Test("The planned output size is the cropped size")
    func planReportsTheCroppedSize() async throws {
        let url = try Self.writeTIFF(w: 2400, h: 1200)
        defer { try? FileManager.default.removeItem(at: url) }
        var correction = PanoCorrection()
        correction.cropLeft = 0.25; correction.cropRight = 0.25; correction.cropTop = 0.5
        let c = correction
        await withStitchGate {
            setenv("PANO_AVAIL_MB", "2000", 1)
            defer { unsetenv("PANO_AVAIL_MB") }
            let plan = CorrectionRenderer.plan(source: url, correction: c,
                                               workDirectory: FileManager.default.temporaryDirectory)
            #expect(plan?.outputWidth == 1200 && plan?.outputHeight == 600)
        }
    }

    /// The residual fallback still exists — a container that must be decoded whole on a
    /// device with no room for it. What must never happen again is it firing *silently*:
    /// `limitation` is the string the editor puts on screen before the user commits.
    @Test("When full resolution genuinely cannot fit, the plan says why")
    func infeasibleEditIsAnnounced() async throws {
        // A PNG cannot be mapped in place, so it has to be decoded whole — the one
        // remaining canvas-proportional cost in the edit path.
        let png = FileManager.default.temporaryDirectory
            .appendingPathComponent("huge-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: png) }
        let w = 4000, h = 2500
        let bpr = w * 4
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bpr * h, alignment: 64)
        defer { buf.deallocate() }
        memset(buf, 0x80, bpr * h)
        let bmp = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = CGContext(data: buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bmp)!
        let dest = CGImageDestinationCreateWithURL(png as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(dest))

        await withStitchGate {
            setenv("PANO_AVAIL_MB", "16", 1)      // no room for any whole-canvas decode
            defer { unsetenv("PANO_AVAIL_MB") }
            let plan = CorrectionRenderer.plan(source: png, correction: PanoCorrection(),
                                               workDirectory: FileManager.default.temporaryDirectory)
            #expect(plan?.sourceStrategy == "single decode")
            #expect(plan?.isFullResolution == false)
            let notice = plan?.limitation ?? ""
            #expect(!notice.isEmpty, "an edit that loses resolution must carry a reason to show")
            // The message is user-facing, not a diagnostic — no byte counts, no jargon.
            #expect(!notice.contains("B/px") && !notice.lowercased().contains("mmap"))
        }
    }

    /// The engine's own large-canvas container maps in place, so no decode budget applies
    /// to it at all. This is what makes the 232 MP case work rather than merely warn.
    @Test("The container large canvases are written to costs nothing to read")
    func engineTIFFNeedsNoDecodeBudget() async throws {
        let url = try Self.writeTIFF(w: 2400, h: 1200)
        defer { try? FileManager.default.removeItem(at: url) }
        await withStitchGate {
            // 128 MB — less than a tenth of what the staged chain needed for a canvas a
            // fraction of this size, and far below anything canvas-proportional.
            setenv("PANO_AVAIL_MB", "128", 1)
            defer { unsetenv("PANO_AVAIL_MB") }
            let plan = CorrectionRenderer.plan(source: url, correction: PanoCorrection(),
                                               workDirectory: FileManager.default.temporaryDirectory)
            #expect(plan?.sourceStrategy == "mapped TIFF")
            #expect(plan?.isFullResolution == true,
                    "a mapped panorama must be editable at full size on any plausible budget")
        }
    }

    /// A reorient-only edit is the default for a 360. The composed map has no Core Image
    /// stage at all, but `needsCoreImageStage` still decides whether the output extent
    /// can move — so the flag has to keep meaning what it says.
    @Test("A reorient-only edit does not engage the Core Image stage")
    func reorientOnlyEditSkipsCoreImage() {
        var c = PanoCorrection()
        c.reorientYaw = 30
        #expect(!c.isIdentity)
        #expect(!c.needsCoreImageStage, "reorient alone must not drag in a CI render")
        let geo = CorrectionGeometry(c, sourceWidth: 4000, sourceHeight: 2000)
        #expect(geo.outputWidth == 4000 && geo.outputHeight == 2000,
                "a sphere reorientation preserves the canvas exactly")
        #expect(geo.wrapsHorizontally, "the sphere is periodic in longitude")

        c.cropTop = 0.1
        #expect(c.needsCoreImageStage, "a crop does need the CI stage")
        #expect(CorrectionGeometry(c, sourceWidth: 4000, sourceHeight: 2000).outputHeight == 1800)
    }
}
