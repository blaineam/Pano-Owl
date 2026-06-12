#if os(iOS)
import SwiftUI
import SceneKit
import simd
import PanoCore
import PanoCapture

/// Screenshot-only stand-in for the live AR capture screen (`-PanoOwlDemo capture`):
/// the "camera feed" is a rectilinear reprojection INTO the canonical demo 360
/// panorama (a SceneKit sphere with a fixed, deterministic camera pose), the purple
/// alignment dots sit at the REAL capture-grid positions (the same `CapturePlan` /
/// `CaptureGuidance` math the live controller uses, projected with the same pinhole
/// model), and one captured frame hangs ANCHORED at its sphere orientation — a
/// rectilinear crop of the panorama at that cell, slightly offset from the current
/// view. No camera, no ARKit, no PII: safe and reproducible on any simulator.
struct DemoCaptureView: View {

    /// `-PanoOwlDemo capture` → show this scene instead of the live AR session.
    static var isDemo: Bool {
        let a = ProcessInfo.processInfo.arguments
        if let i = a.firstIndex(of: "-PanoOwlDemo"), i + 1 < a.count { return a[i + 1] == "capture" }
        return false
    }

    // Deterministic pose: aimed between the captured cell and the upper frontier
    // dot so the thumb (down-right), two purple dots (down-left, up-right), and
    // the centre guide ring are all in frame at once.
    private static let cameraYawDeg = 18.0
    private static let cameraPitchDeg = 22.0
    private static let fovVDeg = 92.0   // stub viewfinder FOV — ultra-wide lens look

    /// The EXACT plan the live controller builds (ARCaptureController line 63):
    /// 50°×64° frame FOV, full 360 sweep, ±70° vertical → a 5×10 wrap-around grid.
    private static let plan = CapturePlan(geometry: .rotational, projection: .spherical,
                                          horizontalFOV: 50, verticalFOV: 64,
                                          horizontalSweep: 360, verticalSweep: 140)

    /// Mid-capture state: one frame captured (cell 21 = yaw 36°, pitch 0°). The
    /// frontier (purple dots) and the active ring come from the real guidance math.
    private static let capturedCell = 21

    private static var guidance: CaptureGuidance = {
        var g = CaptureGuidance(plan: plan)
        g.markCaptured(capturedCell)
        return g
    }()

    var body: some View {
        ZStack {
            // Feed + world-anchored reticle share ONE full-screen coordinate space
            // (like ARKit's projection viewport in the live view).
            GeometryReader { geo in
                ZStack {
                    DemoSphereFeed(yawDeg: Self.cameraYawDeg, pitchDeg: Self.cameraPitchDeg,
                                   fovVDeg: Self.fovVDeg)
                    reticle(viewport: geo.size)
                }
            }
            .ignoresSafeArea()

            VStack {
                statusBar
                Spacer()
                controls
            }
            .padding()
        }
        .navigationTitle("Capture")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Overlay (mirrors ARCaptureView's reticle/status/control styling)

    private func reticle(viewport: CGSize) -> some View {
        let proj = DemoProjection(viewport: viewport, fovVDeg: Self.fovVDeg,
                                  yawDeg: Self.cameraYawDeg, pitchDeg: Self.cameraPitchDeg)
        let guidance = Self.guidance
        // Active (snap-ring) target via the real hysteretic chooser; remaining
        // frontier cells render as the faint purple dots.
        let active = guidance.stableTarget(current: nil,
                                           yaw: Self.cameraYawDeg, pitch: Self.cameraPitchDeg,
                                           contiguous: true)
        let frontier = guidance.frontierTargets().filter { $0.id != active?.id }
        let capturedTarget = Self.plan.targets.first { $0.id == Self.capturedCell }

        return ZStack {
            ForEach(frontier) { t in
                if let p = proj.point(yawDeg: t.yawDegrees, pitchDeg: t.pitchDegrees) {
                    Circle().fill(PanoTheme.accent.opacity(0.30))
                        .frame(width: 18, height: 18)
                        .overlay(Circle().stroke(.white.opacity(0.55), lineWidth: 1.5))
                        .position(p)
                }
            }
            if let t = capturedTarget,
               let p = proj.point(yawDeg: t.yawDegrees, pitchDeg: t.pitchDegrees) {
                capturedThumb(yawDeg: t.yawDegrees, pitchDeg: t.pitchDegrees).position(p)
            }
            Circle().stroke(.white.opacity(0.6), lineWidth: 2.5).frame(width: 120, height: 120)
            if let t = active, let p = proj.point(yawDeg: t.yawDegrees, pitchDeg: t.pitchDegrees) {
                Circle().stroke(PanoTheme.accent, lineWidth: 4)
                    .frame(width: 44, height: 44)
                    .position(p)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The anchored captured frame: a rectilinear crop of the panorama AT the
    /// captured cell's orientation (what the camera saw when it fired there).
    private func capturedThumb(yawDeg: Double, pitchDeg: Double) -> some View {
        ZStack(alignment: .topTrailing) {
            Image(platformImage: DemoCaptureRender.frameThumb(yawDeg: yawDeg, pitchDeg: pitchDeg))
                .resizable().scaledToFill()
                .frame(width: 50, height: 50)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(0.6), lineWidth: 1))
            Image(systemName: "arrow.counterclockwise.circle.fill")
                .symbolRenderingMode(.palette).foregroundStyle(.white, .red).font(.system(size: 18))
                .offset(x: 7, y: -7)
        }
    }

    private var statusBar: some View {
        VStack(spacing: 6) {
            HStack {
                Text("Aim at a purple dot").font(.callout.bold())
                Spacer()
                Text("1").font(.caption.monospacedDigit())
            }.foregroundStyle(.white)
        }
        .padding(12)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))
    }

    private var controls: some View {
        ZStack {
            ZStack {
                Circle().stroke(.white, lineWidth: 4).frame(width: 72, height: 72)
                Circle().fill(.white).frame(width: 58, height: 58)
            }
            HStack {
                Button(role: .destructive) {} label: {
                    Image(systemName: "arrow.counterclockwise").font(.title3).frame(width: 30)
                }.buttonStyle(.bordered).tint(.white)
                Button {} label: {
                    Image(systemName: "slider.horizontal.3").font(.title3).frame(width: 30)
                }.buttonStyle(.bordered).tint(.white)
                Spacer()
                Button {} label: {
                    Label("1", systemImage: "square.grid.3x3.square").font(.headline)
                }
                .buttonStyle(.borderedProminent)
                .disabled(true)
            }
        }
        .padding(14)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 16))
    }
}

// MARK: - Shared camera math

/// One yaw/pitch → world-direction convention shared by the sphere feed, the dot
/// projection, and the thumb reprojection, so all three always agree. +yaw turns
/// right, +pitch looks up; yaw 0 / pitch 0 looks down −Z.
enum DemoCameraMath {
    static func direction(yawDeg: Double, pitchDeg: Double) -> simd_double3 {
        let y = yawDeg * .pi / 180, p = pitchDeg * .pi / 180
        return simd_double3(sin(y) * cos(p), sin(p), -cos(y) * cos(p))
    }

    /// Camera world orientation looking at (yawDeg, pitchDeg): yaw about world-Y,
    /// then pitch in the yawed frame. forward = R·(0,0,−1).
    static func orientation(yawDeg: Double, pitchDeg: Double) -> simd_quatd {
        simd_quatd(angle: -yawDeg * .pi / 180, axis: simd_double3(0, 1, 0))
            * simd_quatd(angle: pitchDeg * .pi / 180, axis: simd_double3(1, 0, 0))
    }

    /// Equirectangular UV for a world direction (u: 0 at −Z increasing with +yaw,
    /// v: 0 at the zenith) — matches the SceneKit sphere's texture mapping.
    static func equirectUV(_ d: simd_double3) -> (u: Double, v: Double) {
        let lon = atan2(d.x, -d.z)                       // +yaw → east
        let lat = asin(max(-1, min(1, d.y)))
        return (0.5 + lon / (2 * .pi), 0.5 - lat / .pi)
    }
}

/// Pinhole projection of plan targets into the viewport — the same model the
/// SceneKit camera renders with (vertical FOV, symmetric frustum).
struct DemoProjection {
    let viewport: CGSize
    let focal: Double           // points
    let rotation: simd_quatd    // camera world orientation

    init(viewport: CGSize, fovVDeg: Double, yawDeg: Double, pitchDeg: Double) {
        self.viewport = viewport
        self.focal = Double(viewport.height) / 2 / tan(fovVDeg * .pi / 360)
        self.rotation = DemoCameraMath.orientation(yawDeg: yawDeg, pitchDeg: pitchDeg)
    }

    func point(yawDeg: Double, pitchDeg: Double) -> CGPoint? {
        let world = DemoCameraMath.direction(yawDeg: yawDeg, pitchDeg: pitchDeg)
        let v = rotation.inverse.act(world)
        guard v.z < 0 else { return nil }   // behind the camera
        let x = viewport.width / 2 + CGFloat(focal * v.x / -v.z)
        let y = viewport.height / 2 - CGFloat(focal * v.y / -v.z)
        guard x > -viewport.width, x < viewport.width * 2,
              y > -viewport.height, y < viewport.height * 2 else { return nil }
        return CGPoint(x: x, y: y)
    }
}

// MARK: - Reprojection renderers

enum DemoCaptureRender {
    /// CPU rectilinear reprojection of the demo panorama at a capture cell's
    /// orientation — the content the camera "saw" when that frame was taken.
    /// Small (thumb-sized ×3) so it's instant even in debug builds.
    static func frameThumb(yawDeg: Double, pitchDeg: Double,
                           fovDeg: Double = 64, size: Int = 192) -> PlatformImage {
        let pano = DemoPanorama.equirect()
        guard let src = pano.cgImage else { return pano }
        let pw = src.width, ph = src.height

        // Decode the pano once into RGBA8 for direct sampling.
        var panoPx = [UInt8](repeating: 0, count: pw * ph * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let bmp = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        if let c = CGContext(data: &panoPx, width: pw, height: ph, bitsPerComponent: 8,
                             bytesPerRow: pw * 4, space: cs, bitmapInfo: bmp) {
            c.draw(src, in: CGRect(x: 0, y: 0, width: pw, height: ph))
        }

        let rot = DemoCameraMath.orientation(yawDeg: yawDeg, pitchDeg: pitchDeg)
        let f = Double(size) / 2 / tan(fovDeg * .pi / 360)
        var out = [UInt8](repeating: 255, count: size * size * 4)
        for py in 0..<size {
            for px in 0..<size {
                let cam = simd_double3(Double(px) + 0.5 - Double(size) / 2,
                                       Double(size) / 2 - (Double(py) + 0.5),
                                       -f)
                let (u, v) = DemoCameraMath.equirectUV(simd_normalize(rot.act(cam)))
                let sx = min(pw - 1, max(0, Int((u - floor(u)) * Double(pw))))
                // CGContext draw is top-down in this bitmap: v 0 = zenith = row 0.
                let sy = min(ph - 1, max(0, Int(v * Double(ph))))
                let si = (sy * pw + sx) * 4, di = (py * size + px) * 4
                out[di] = panoPx[si]; out[di + 1] = panoPx[si + 1]; out[di + 2] = panoPx[si + 2]
            }
        }
        guard let ctx = CGContext(data: &out, width: size, height: size, bitsPerComponent: 8,
                                  bytesPerRow: size * 4, space: cs, bitmapInfo: bmp),
              let cg = ctx.makeImage() else { return pano }
        return PlatformImage(cgImage: cg)
    }
}

/// The stub "camera feed": the canonical demo panorama on a SceneKit sphere with
/// a fixed camera at its centre — a GPU rectilinear reprojection of the 360 at
/// the deterministic demo pose. Same sphere setup as the immersive viewer.
private struct DemoSphereFeed: UIViewRepresentable {
    let yawDeg: Double
    let pitchDeg: Double
    let fovVDeg: Double

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .black
        view.antialiasingMode = .multisampling4X
        view.allowsCameraControl = false

        let scene = SCNScene()
        let sphere = SCNSphere(radius: 10)
        sphere.segmentCount = 96
        let mat = SCNMaterial()
        mat.diffuse.contents = DemoPanorama.equirect()
        mat.isDoubleSided = true
        mat.cullMode = .front
        sphere.firstMaterial = mat
        let node = SCNNode(geometry: sphere)
        node.scale = SCNVector3(-1, 1, 1)   // un-mirror the equirectangular map
        scene.rootNode.addChildNode(node)

        let camera = SCNCamera()
        camera.projectionDirection = .vertical
        camera.fieldOfView = fovVDeg
        let cameraNode = SCNNode()
        cameraNode.camera = camera
        cameraNode.position = SCNVector3Zero
        cameraNode.simdOrientation = simd_quatf(
            DemoCameraMath.orientation(yawDeg: yawDeg, pitchDeg: pitchDeg))
        scene.rootNode.addChildNode(cameraNode)
        view.scene = scene
        view.pointOfView = cameraNode
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {}
}

private extension simd_quatf {
    init(_ q: simd_quatd) {
        self.init(vector: simd_float4(Float(q.vector.x), Float(q.vector.y),
                                      Float(q.vector.z), Float(q.vector.w)))
    }
}

#Preview {
    NavigationStack { DemoCaptureView() }.preferredColorScheme(.dark)
}
#endif
