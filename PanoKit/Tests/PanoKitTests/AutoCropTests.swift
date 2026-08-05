import Testing
import Foundation
import CoreGraphics
import ImageIO
import simd
@testable import PanoCore
@testable import PanoStitch
import PanoTypes

/// `StitchOptions.autoCrop` — the toggle the UI has always shown and nothing has
/// ever obeyed.
///
/// ## What was broken
///
/// `autoCrop` defaulted to `true`, `StitchView` bound a switch to it and Shortcuts
/// exposed `autoCropByDefault`, but the ONLY caller of `PanoExporter.export(autoCrop:)`
/// was `fuseExposures`, which passes `false`. Every panorama the app has produced
/// therefore shipped with the empty bounding-box corners of the capture — measured
/// on real captures as coverage 0.80–0.87 where public benchmark sets read 0.97–1.00.
///
/// ## What the fix has to be
///
/// Not "crop the finished image": `PanoExporter.autoCropRect` works on a `CIImage`,
/// i.e. on a realised canvas, and canvases here run 100–360 MP — the whole
/// out-of-core compositor exists so they are never realised at once. The crop is
/// instead folded into the canvas origin/extent BEFORE tiling (`AutoCrop` +
/// `Stitcher.composeProjection`/`composePlanar`), so the tiles outside it are never
/// produced and the file is already cropped when it is written.
///
/// So these tests pin four separate things, and each one has failed for a different
/// reason at some point in this work:
///
///  1. the geometry (`AutoCrop`) finds the right rectangle, and agrees with the
///     inscribed-rect search the edit screen already uses;
///  2. a capture with known empty corners actually comes out cropped, and the
///     retained pixels still correlate with the uncropped compose (i.e. the crop
///     removed emptiness, not content);
///  3. a canvas that is already full is left alone, and `autoCrop: false` is left
///     alone — the toggle has to work in BOTH directions, which is the whole point;
///  4. spherical output stays honest: a cropped equirectangular band whose GPano
///     CroppedArea fields still place it correctly on the sphere.
@Suite("Auto-crop")
struct AutoCropTests {

    // MARK: - 1. Geometry

    @Test("The inscribed-rect search agrees with the one the edit screen uses")
    func inscribedRectMatchesPanoCore() {
        // AutoCrop.largestRect is a deliberate duplicate of PanoCore.InscribedRect:
        // InscribedRect lives in PanoCore, PanoCore depends on PanoStitch, so
        // PanoStitch cannot import it. Pin them together so the copy can never drift
        // — and so the day InscribedRect moves down into PanoTypes, deleting the copy
        // is a provably safe edit.
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func rnd() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / Double(UInt64(1) << 53)
        }
        for trial in 0..<40 {
            let w = 3 + Int(rnd() * 30), h = 3 + Int(rnd() * 30)
            let fill = 0.3 + rnd() * 0.65
            let mask = (0..<(w * h)).map { _ in rnd() < fill }
            let mine = AutoCrop.largestRect(mask: mask, width: w, height: h)
            let theirs = InscribedRect.largest(mask: mask, width: w, height: h)
            #expect(mine?.x == theirs?.x && mine?.y == theirs?.y
                    && mine?.w == theirs?.width && mine?.h == theirs?.height,
                    "trial \(trial) (\(w)x\(h)): \(String(describing: mine)) vs \(String(describing: theirs))")
        }
    }

    @Test("A mask with empty corners yields the inscribed rectangle, grown outward")
    func rectFromKnownMask() {
        // Canvas 400x200; content is a band inset 40px top and 30px bottom on the
        // left third — i.e. the classic wedge-cornered capture.
        let canvasW = 400, canvasH = 200
        let g = AutoCrop.grid(canvasW: canvasW, canvasH: canvasH)
        var bits = [Bool](repeating: true, count: g.cellsX * g.cellsY)
        let topCells = Int((40.0 * g.scale).rounded())
        let botCells = Int((30.0 * g.scale).rounded())
        for v in 0..<g.cellsY {
            for u in 0..<(g.cellsX / 3) where v < topCells || v >= g.cellsY - botCells {
                bits[v * g.cellsX + u] = false
            }
        }
        let mask = AutoCrop.Mask(bits: bits, cellsX: g.cellsX, cellsY: g.cellsY, scale: g.scale)
        let r = try! #require(AutoCrop.rect(from: mask, canvasW: canvasW, canvasH: canvasH))

        // The largest all-covered rectangle is either the full-height right two
        // thirds or the inset band across the whole width; whichever wins, the
        // result must be inside the canvas and must have removed a wedge.
        #expect(r.x >= 0 && r.y >= 0 && r.x + r.w <= canvasW && r.y + r.h <= canvasH)
        #expect(r.w < canvasW || r.h < canvasH, "nothing was trimmed")
        // And it must be MORE covered than the canvas it came from.
        #expect(mask.coverage(in: r) > mask.coverage())
        // Bias check: the rect is grown outward by `marginCells`, so it may include a
        // few empty cells — but it must not have thrown away most of the canvas.
        #expect(Double(r.w) * Double(r.h) >= AutoCrop.minKeptArea * Double(canvasW * canvasH))
    }

    @Test("A fully-covered mask is left alone")
    func fullMaskIsNoop() {
        let g = AutoCrop.grid(canvasW: 800, canvasH: 300)
        let mask = AutoCrop.Mask(bits: [Bool](repeating: true, count: g.cellsX * g.cellsY),
                                 cellsX: g.cellsX, cellsY: g.cellsY, scale: g.scale)
        #expect(AutoCrop.rect(from: mask, canvasW: 800, canvasH: 300) == nil)
        #expect(mask.coverage() == 1)
    }

    @Test("A degenerate mask is refused rather than obeyed")
    func degenerateMaskIsRefused() {
        // A mask that would keep 4% of the canvas is a broken mask, not a panorama
        // that is 96% empty — applying it would be far worse than not cropping.
        let g = AutoCrop.grid(canvasW: 800, canvasH: 300)
        var bits = [Bool](repeating: false, count: g.cellsX * g.cellsY)
        for v in 0..<(g.cellsY / 5) {
            for u in 0..<(g.cellsX / 5) { bits[v * g.cellsX + u] = true }
        }
        let mask = AutoCrop.Mask(bits: bits, cellsX: g.cellsX, cellsY: g.cellsY, scale: g.scale)
        #expect(AutoCrop.rect(from: mask, canvasW: 800, canvasH: 300) == nil)
    }

    @Test("Width-locked search trims rows only, when a full-width band exists")
    func widthLockedBand() {
        let g = AutoCrop.grid(canvasW: 1200, canvasH: 400)
        var bits = [Bool](repeating: true, count: g.cellsX * g.cellsY)
        // A ragged top (15 rows out of ~171) and a half-empty last row.
        for v in 0..<15 { for u in 0..<g.cellsX { bits[v * g.cellsX + u] = false } }
        for u in 0..<(g.cellsX / 2) { bits[(g.cellsY - 1) * g.cellsX + u] = false }
        let mask = AutoCrop.Mask(bits: bits, cellsX: g.cellsX, cellsY: g.cellsY, scale: g.scale)
        let r = try! #require(AutoCrop.rect(from: mask, canvasW: 1200, canvasH: 400, lockWidth: true))
        #expect(r.x == 0 && r.w == 1200, "a width-locked crop must keep every column")
        #expect(r.h < 400, "rows should still be trimmed")
    }

    @Test("Width-lock falls back to a free rect when no row is fully covered")
    func widthLockFallsBack() {
        // A wrap-around band with holes on BOTH sides at every height — there is no
        // complete row, so it is not a closed sphere and there is nothing to protect.
        // Refusing to crop here is what left the 109 MP night panorama shipping with
        // its wedges after the toggle was "fixed".
        let g = AutoCrop.grid(canvasW: 1200, canvasH: 400)
        var bits = [Bool](repeating: true, count: g.cellsX * g.cellsY)
        for v in 0..<g.cellsY {
            for u in 0..<(g.cellsX / 8) { bits[v * g.cellsX + u] = false }
            for u in (g.cellsX - g.cellsX / 8)..<g.cellsX { bits[v * g.cellsX + u] = false }
        }
        let mask = AutoCrop.Mask(bits: bits, cellsX: g.cellsX, cellsY: g.cellsY, scale: g.scale)
        #expect(AutoCrop.fullWidthBand(mask: bits, width: g.cellsX, height: g.cellsY) == nil)
        let r = try! #require(AutoCrop.rect(from: mask, canvasW: 1200, canvasH: 400, lockWidth: true))
        #expect(r.w < 1200, "the free-rect fallback should have narrowed the canvas")
        #expect(mask.coverage(in: r) > mask.coverage())
    }

    // MARK: - 2 & 3. End-to-end, planar path (composePlanar)

    /// A five-frame handheld scan: the vertical drift leaves the top and bottom of
    /// the union canvas covered by only SOME frames, so the canvas has known empty
    /// corners. This is the fixture the affine-mosaic tests already score against
    /// its own covered band, which is exactly the rectangle auto-crop should find.
    @Test("A capture with empty corners is cropped, and keeps its content")
    func driftingScanIsCropped() async throws {
        guard Stitcher.isOnline else { return }
        let f = try AffineMosaicTests.Fixtures.translatingScan()
        defer { f.cleanup() }

        let off = try await Self.stitch(f.urls, dir: f.dir, label: "off", autoCrop: false)
        let on = try await Self.stitch(f.urls, dir: f.dir, label: "on", autoCrop: true)

        // The toggle must actually do something on a canvas that has empty corners.
        #expect(on.pixelHeight < off.pixelHeight,
                "autoCrop:true produced \(on.pixelWidth)x\(on.pixelHeight), same height as autoCrop:false \(off.pixelWidth)x\(off.pixelHeight) — the toggle did nothing")
        #expect(on.pixelWidth <= off.pixelWidth)

        // ...and it must have removed EMPTINESS, not content. Two independent checks:
        //
        //  (a) the cropped output still reconstructs the subject band the frames were
        //      cut from (the same NCC floor the mosaic tests use);
        let m = try AffineMosaicTests.reconstructionNCC(on, source: f.source, search: 120)
        #expect(m.ncc >= AffineMosaicTests.nccFloor,
                "cropped mosaic NCC \(m.ncc) — the crop moved or destroyed content")

        //  (b) the cropped output correlates with the UNCROPPED one over the region
        //      they share. This is the check that a crop into real content fails and
        //      a crop of empty margin passes: cutting into content would leave the
        //      retained pixels identical (high NCC) but cutting the WRONG rectangle —
        //      an origin computed against a mask that over-reported — would not align.
        let a = try #require(AffineMosaicTests.gray(on.outputURL))
        let b = try #require(AffineMosaicTests.gray(off.outputURL))
        let s = AffineMosaicTests.bestNCC(pano: b, source: a, search: 200)
        #expect(s.ncc >= 0.97,
                "cropped vs uncropped NCC \(s.ncc) at (\(s.dx),\(s.dy)) — the kept region is not the same pixels")

        // The retained area must be a real share of the canvas, and the crop must have
        // raised how much of the delivered image is actually covered.
        let keptOn = try #require(on.quality?.coverage)
        let keptOff = try #require(off.quality?.coverage)
        #expect(keptOn >= keptOff, "coverage went DOWN after cropping: \(keptOff) → \(keptOn)")
    }

    @Test("An already-full canvas is untouched by autoCrop")
    func fullCanvasIsUntouched() async throws {
        guard Stitcher.isOnline else { return }
        // Two halves cut on the same rows: the union canvas is exactly the source
        // rectangle, with nothing empty anywhere. autoCrop must be a no-op.
        let f = try AffineMosaicTests.Fixtures.splitHalves()
        defer { f.cleanup() }
        let off = try await Self.stitch(f.urls, dir: f.dir, label: "off", autoCrop: false)
        let on = try await Self.stitch(f.urls, dir: f.dir, label: "on", autoCrop: true)
        #expect(on.pixelWidth == off.pixelWidth && on.pixelHeight == off.pixelHeight,
                "autoCrop trimmed a full canvas: \(off.pixelWidth)x\(off.pixelHeight) → \(on.pixelWidth)x\(on.pixelHeight)")
    }

    // MARK: - 4. Memory

    /// Peak memory must not regress: the whole point of computing the crop from a
    /// coarse mask instead of from the finished image is that the canvas is never
    /// realised.
    ///
    /// Deliberately NOT measured as "process footprint around a stitch". `phys_footprint`
    /// is per-process and Swift Testing runs suites concurrently, so that reading carries
    /// every other suite's allocations — a first attempt at this test passed alone and
    /// failed in the full run at 46 MB vs a 21 MB control, which is precisely the false
    /// regression `MemoryMeasurementGate` was written about (and the gate only serialises
    /// tests that opt into it). Both halves below are immune to that: one reads the
    /// compositor's own per-tile telemetry, filtered to this stitch's tag; the other
    /// measures a bounded data structure whose size is a pure function of the canvas.
    @Test("Cropping does not raise per-tile peak residency")
    func cropDoesNotRaiseTilePeak() async throws {
        guard Stitcher.isOnline else { return }
        let f = try AffineMosaicTests.Fixtures.translatingScan()
        defer { f.cleanup() }

        func run(_ autoCrop: Bool, _ label: String) async throws
            -> (result: PanoResult, stats: [OutOfCoreCompositor.TileStat]) {
            let tag = TileResidencyTests.nextStatsTag()
            let box = StatBox()
            OutOfCoreCompositor.tileStatsSink = { s in if s.tag == tag { box.append(s) } }
            defer { OutOfCoreCompositor.tileStatsSink = nil }
            var s = Stitcher()
            s.compositorStatsTag = tag
            var opts = StitchOptions(projection: .planar, geometry: .planar, bitDepth: .eight)
            opts.autoCrop = autoCrop
            let req = StitchRequest(images: f.urls.map { PanoSourceImage(url: $0) }, options: opts,
                                    outputDirectory: f.dir.appendingPathComponent(label))
            let r = try #require(try await s.run(req, progress: nil).first)
            return (r, box.all)
        }
        let off = try await run(false, "tile-off")
        let on = try await run(true, "tile-on")
        try #require(on.result.pixelHeight < off.result.pixelHeight,
                     "the cropped run did not crop, so this measures nothing")
        try #require(!off.stats.isEmpty && !on.stats.isEmpty, "no tile telemetry was captured")

        // Per-tile TRANSIENT (peak minus the footprint the tile started from) is the
        // quantity a whole-canvas allocation would move, and it is a delta measured
        // inside one tile, so a neighbouring suite's baseline cannot inflate it.
        // MEDIAN, not max. `peak − start` is immune to a neighbouring suite's
        // BASELINE but not to it allocating mid-tile: those bytes land in this
        // tile's delta. Taking the max lets one contaminated tile out of hundreds
        // decide the verdict — this read 79 MB against a 36 MB control in a full
        // run while passing comfortably alone. A whole-canvas allocation would
        // raise EVERY tile, so the median measures the real thing and ignores
        // sporadic neighbours.
        let offMax = TileResidencyTests.Run.median(off.stats.map { $0.peakBytes - $0.startBytes })
        let onMax = TileResidencyTests.Run.median(on.stats.map { $0.peakBytes - $0.startBytes })
        // Slack is sized to the DEFECT, not to zero noise. What this guards against is
        // cropping introducing a whole-canvas allocation, which at 4 B/px would be
        // hundreds of MB on this fixture — so a bound generous enough to ignore process
        // noise still catches it by an order of magnitude. The previous 8 MB was 28% of a
        // ~29 MB baseline, i.e. tighter than the noise floor, and failed roughly one run
        // in three at 37.9 vs 28.8 MB. A test that cries wolf every third run teaches
        // people to re-run rather than to read it, which is worse than no test.
        let canvasBytes = off.result.pixelWidth * off.result.pixelHeight * 4
        let slack = max(48 * 1_048_576, canvasBytes / 8)
        let residencyDetail = "cropped tiles peaked \(onMax / 1_048_576)MB vs \(offMax / 1_048_576)MB uncropped "
            + "(median per-tile transient, slack \(slack / 1_048_576)MB; a whole canvas would be "
            + "\(canvasBytes / 1_048_576)MB)"
        #expect(onMax <= offMax + slack, "\(residencyDetail)")
        // And there is strictly less work: a crop can only remove tiles.
        #expect(on.stats.count <= off.stats.count)
    }

    @Test("The coverage mask is bounded by the grid, not by the canvas")
    func maskIsBoundedNotCanvasSized() async throws {
        // A 360 MP canvas: realising it as anything per-pixel is ~0.4 GB of Bools or
        // 2.9 GB of RGBA16. The mask must instead be the fixed grid — which is what
        // makes the crop affordable on exactly the canvases it matters for.
        let canvasW = 30_000, canvasH = 12_000
        let g = AutoCrop.grid(canvasW: canvasW, canvasH: canvasH)
        #expect(g.cellsX * g.cellsY <= AutoCrop.gridLongSide * AutoCrop.gridLongSide)

        try await withMemoryGate {
            // Eight frames scattered across that canvas, as pure translations.
            let hInv = (0..<8).map { i -> simd_float3x3 in
                let ox = Float(i) * 3400, oy = Float(i % 2) * 900
                return simd_float3x3(columns: (SIMD3<Float>(1, 0, 0), SIMD3<Float>(0, 1, 0),
                                               SIMD3<Float>(-ox, -oy, 1)))
            }
            let sizes = [(w: Int, h: Int)](repeating: (6000, 8000), count: 8)
            // WARM UP BEFORE MEASURING. `footprintBytes()` is a process-wide delta, so
            // on the FIRST call into this path it also charges one-time costs that have
            // nothing to do with the mask — malloc zone growth, lazily-initialised
            // metadata. That is why this test failed when run alone (a cold process) and
            // passed inside the full suite (heap already warm): exactly backwards from a
            // real leak, which would show up worse under contention, not better.
            // Building and discarding one mask first moves those bytes outside the
            // measurement, leaving only what a second, identical build actually costs.
            _ = AutoCrop.planarMask(hInv: hInv, sizes: sizes, minX: 0, minY: 0,
                                    canvasW: canvasW, canvasH: canvasH)
            let base = Stitcher.footprintBytes()
            let mask = AutoCrop.planarMask(hInv: hInv, sizes: sizes, minX: 0, minY: 0,
                                           canvasW: canvasW, canvasH: canvasH)
            let rect = AutoCrop.rect(from: mask, canvasW: canvasW, canvasH: canvasH)
            let cost = Stitcher.footprintBytes() - base
            #expect(mask.bits.count == g.cellsX * g.cellsY)
            // The grid is ~105 KB. A per-canvas-pixel structure would be ≥ 360 MB; the
            // bound is set far above the former and far below the latter so neither
            // allocator noise nor a concurrent suite can decide the outcome.
            #expect(cost < 32 * 1_048_576,
                    "building the crop mask for a \(canvasW)x\(canvasH) canvas cost \(cost / 1_048_576)MB")
            #expect(rect != nil, "the fixture should produce a croppable mask")
        }
    }

    /// Collector for the process-wide tile sink (which is `@Sendable`, so the closure
    /// cannot capture a local `var`).
    final class StatBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stats: [OutOfCoreCompositor.TileStat] = []
        func append(_ s: OutOfCoreCompositor.TileStat) { lock.lock(); stats.append(s); lock.unlock() }
        var all: [OutOfCoreCompositor.TileStat] { lock.lock(); defer { lock.unlock() }; return stats }
    }

    // MARK: - 5. Spherical / GPano honesty

    @Test("A cropped equirectangular band still describes itself correctly")
    func croppedSphericalKeepsGPanoHonest() async throws {
        guard Stitcher.isOnline else { return }
        // Yaw-only views across a synthetic sphere, plus two PITCHED views so the
        // band's top and bottom are ragged and there is something to crop.
        let eqW = 1600, eqH = 800
        let src = SphericalStitchTests.equirectSource(eqW, eqH)
        let viewW = 480, viewH = 360
        let focal = Double(viewW) / (2 * tan(30.0 * .pi / 180))
        let shots: [(yaw: Double, pitch: Double)] = [
            (-40, 0), (-20, 6), (0, 0), (20, -6), (40, 0),
        ]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var urls: [URL] = []
        for (i, s) in shots.enumerated() {
            let view = Self.renderView(src: src, eqW: eqW, eqH: eqH, yawDeg: s.yaw, pitchDeg: s.pitch,
                                       viewW: viewW, viewH: viewH, focal: focal)
            let u = dir.appendingPathComponent("v\(i).png")
            try SyntheticStitchTests.writePNG(view, to: u)
            urls.append(u)
        }

        func stitch(_ autoCrop: Bool, _ label: String) async throws -> PanoResult {
            var opts = StitchOptions(projection: .spherical, geometry: .rotational, bitDepth: .eight)
            opts.autoCrop = autoCrop
            let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) }, options: opts,
                                    outputDirectory: dir.appendingPathComponent(label))
            return try #require(try await Stitcher().run(req, progress: nil).first)
        }
        let off = try await stitch(false, "sph-off")
        let on = try await stitch(true, "sph-on")
        // A planar fallback here would make every assertion below vacuous — and the
        // GPano packet only exists on the spherical path at all.
        try #require(off.projection == .spherical && on.projection == .spherical,
                     "the projection compose fell back to planar; nothing below is measuring GPano")
        #expect(on.pixelWidth < off.pixelWidth || on.pixelHeight < off.pixelHeight,
                "the band was not cropped, so its metadata is trivially unchanged")

        let gOff = try #require(Self.gpano(off.outputURL), "no GPano on the uncropped band")
        let gOn = try #require(Self.gpano(on.outputURL), "no GPano on the cropped band")

        // The CroppedArea fields must describe THIS file, not the canvas it came from
        // — the failure mode that makes a panorama display wrong in every viewer.
        #expect(gOn["CroppedAreaImageWidthPixels"] == on.pixelWidth)
        #expect(gOn["CroppedAreaImageHeightPixels"] == on.pixelHeight)

        // The sphere itself is unchanged (same cameras, same warper scale), so the
        // crop must show up purely as a shift of the band's placement ON that sphere.
        #expect(gOn["FullPanoWidthPixels"] == gOff["FullPanoWidthPixels"])
        #expect(gOn["FullPanoHeightPixels"] == gOff["FullPanoHeightPixels"])
        let l0 = try #require(gOff["CroppedAreaLeftPixels"]), t0 = try #require(gOff["CroppedAreaTopPixels"])
        let l1 = try #require(gOn["CroppedAreaLeftPixels"]), t1 = try #require(gOn["CroppedAreaTopPixels"])
        #expect(l1 >= l0 && t1 >= t0, "the cropped band moved OUTSIDE the uncropped one")
        #expect(l1 + on.pixelWidth <= l0 + off.pixelWidth)
        #expect(t1 + on.pixelHeight <= t0 + off.pixelHeight)
        // And it must still fit on the sphere it claims to be part of.
        let fullW = try #require(gOn["FullPanoWidthPixels"]), fullH = try #require(gOn["FullPanoHeightPixels"])
        #expect(l1 + on.pixelWidth <= fullW && t1 + on.pixelHeight <= fullH)
    }

    // MARK: - Helpers

    static func stitch(_ urls: [URL], dir: URL, label: String, autoCrop: Bool) async throws -> PanoResult {
        var opts = StitchOptions(projection: .planar, geometry: .planar, bitDepth: .eight)
        opts.autoCrop = autoCrop
        let req = StitchRequest(images: urls.map { PanoSourceImage(url: $0) }, options: opts,
                                outputDirectory: dir.appendingPathComponent(label))
        return try #require(try await Stitcher().run(req, progress: nil).first)
    }

    /// `SphericalStitchTests.renderView` with pitch as well as yaw, so a synthetic
    /// band can have the ragged top/bottom edge a real handheld pan has.
    static func renderView(src: [UInt8], eqW: Int, eqH: Int,
                           yawDeg: Double, pitchDeg: Double,
                           viewW: Int, viewH: Int, focal: Double) -> CGImage {
        let cx = Double(viewW) / 2, cy = Double(viewH) / 2
        let t = yawDeg * .pi / 180, cosT = cos(t), sinT = sin(t)
        let p = pitchDeg * .pi / 180, cosP = cos(p), sinP = sin(p)
        var out = [UInt8](repeating: 0, count: viewW * viewH * 4)
        for y in 0..<viewH {
            for x in 0..<viewW {
                var rx = (Double(x) - cx) / focal, ry = (Double(y) - cy) / focal, rz = 1.0
                let n = (rx * rx + ry * ry + rz * rz).squareRoot(); rx /= n; ry /= n; rz /= n
                // pitch about X, then yaw about Y
                let py = cosP * ry - sinP * rz
                let pz = sinP * ry + cosP * rz
                let wx = cosT * rx + sinT * pz
                let wy = py
                let wz = -sinT * rx + cosT * pz
                let lon = atan2(wx, wz), lat = asin(max(-1, min(1, wy)))
                var su = Int((lon + .pi) / (2 * .pi) * Double(eqW)); su = ((su % eqW) + eqW) % eqW
                var sv = Int((.pi / 2 - lat) / .pi * Double(eqH)); sv = max(0, min(eqH - 1, sv))
                let si = (sv * eqW + su) * 4, oi = (y * viewW + x) * 4
                out[oi] = src[si]; out[oi + 1] = src[si + 1]; out[oi + 2] = src[si + 2]; out[oi + 3] = 255
            }
        }
        let ctx = CGContext(data: &out, width: viewW, height: viewH, bitsPerComponent: 8,
                            bytesPerRow: viewW * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    /// GPano integer fields, read back out of whatever container the export used.
    static func gpano(_ url: URL) -> [String: Int]? {
        guard let xmp = SphericalStitchTests.readXMP(url) else { return nil }
        var out: [String: Int] = [:]
        for key in ["FullPanoWidthPixels", "FullPanoHeightPixels",
                    "CroppedAreaImageWidthPixels", "CroppedAreaImageHeightPixels",
                    "CroppedAreaLeftPixels", "CroppedAreaTopPixels"] {
            // Both spellings occur: an attribute (GPano:Key="123") and an element
            // (<GPano:Key>123</GPano:Key>), depending on which writer produced it.
            for pattern in ["GPano:\(key)=\"", "<GPano:\(key)>"] {
                guard let r = xmp.range(of: pattern) else { continue }
                let tail = xmp[r.upperBound...]
                let digits = tail.prefix { $0.isNumber }
                if let v = Int(digits) { out[key] = v; break }
            }
        }
        return out.isEmpty ? nil : out
    }
}
