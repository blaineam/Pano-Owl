import SwiftUI
import SceneKit
import PanoCore
#if os(iOS)
import CoreMotion
#endif

/// Immersive equirectangular viewer: maps the panorama onto the inside of a sphere
/// with the camera at the centre. Drag to look around ("grab the world" — drag the
/// scene the way you'd push the image), or use the gyro on iOS. Camera control is
/// hand-driven (SceneKit's built-in orbit feels inverted from inside a sphere).
struct Pano360View: View {
    let image: PlatformImage
    let title: String
    var initialPitchDegrees: Double = 0
    @Environment(\.dismiss) private var dismiss
    @State private var useGyro = false
    @State private var yaw = 0.0
    @State private var pitch = 0.0
    @GestureState private var dragYaw = 0.0
    @GestureState private var dragPitch = 0.0

    private let sensitivity = 0.005   // rad per point

    var body: some View {
        ZStack(alignment: .topTrailing) {
            SphereSceneView(image: image,
                            yaw: yaw + dragYaw,
                            pitch: clampPitch(pitch + dragPitch),
                            useGyro: useGyro)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .gesture(lookGesture)

            HStack(spacing: 12) {
                #if os(iOS)
                Button { useGyro.toggle() } label: {
                    Image(systemName: useGyro ? "gyroscope" : "hand.draw")
                        .padding(10).background(.ultraThinMaterial, in: Circle())
                }
                #endif
                Button { dismiss() } label: {
                    Image(systemName: "xmark").padding(10).background(.ultraThinMaterial, in: Circle())
                }
            }
            .padding()
        }
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .preferredColorScheme(.dark)
        .onAppear { pitch = -initialPitchDegrees * .pi / 180 }
    }

    /// Drag-to-look. Grab-the-world: drag right → scene moves right (you look left);
    /// drag down → scene moves down (you look up). No-op while the gyro drives it.
    private var lookGesture: some Gesture {
        DragGesture()
            .updating($dragYaw) { v, s, _ in if !useGyro { s = v.translation.width * sensitivity } }
            .updating($dragPitch) { v, s, _ in if !useGyro { s = v.translation.height * sensitivity } }
            .onEnded { v in
                guard !useGyro else { return }
                yaw += v.translation.width * sensitivity
                pitch = clampPitch(pitch + v.translation.height * sensitivity)
            }
    }

    private func clampPitch(_ p: Double) -> Double { max(-.pi / 2 + 0.01, min(.pi / 2 - 0.01, p)) }
}

/// SceneKit equirectangular sphere, camera at centre. Manual look (yaw/pitch) or gyro.
private struct SphereSceneView: PlatformViewRepresentable {
    let image: PlatformImage
    var yaw: Double = 0
    var pitch: Double = 0
    let useGyro: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    private func makeView(_ coordinator: Coordinator) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .black
        view.scene = coordinator.makeScene(image: image)
        view.pointOfView = coordinator.cameraNode
        view.allowsCameraControl = false      // we drive the camera ourselves
        view.antialiasingMode = .multisampling4X
        return view
    }
    private func update(_ view: SCNView, _ coordinator: Coordinator) {
        coordinator.setGyro(useGyro)
        if !useGyro {
            coordinator.cameraNode.eulerAngles = SCNVector3(Float(pitch), Float(yaw), 0)
        }
    }

    #if os(iOS)
    func makeUIView(context: Context) -> SCNView { makeView(context.coordinator) }
    func updateUIView(_ view: SCNView, context: Context) { update(view, context.coordinator) }
    static func dismantleUIView(_ view: SCNView, coordinator: Coordinator) { coordinator.setGyro(false) }
    #else
    func makeNSView(context: Context) -> SCNView { makeView(context.coordinator) }
    func updateNSView(_ view: SCNView, context: Context) { update(view, context.coordinator) }
    static func dismantleNSView(_ view: SCNView, coordinator: Coordinator) { coordinator.setGyro(false) }
    #endif

    final class Coordinator {
        let cameraNode = SCNNode()
        #if os(iOS)
        private let motion = CMMotionManager()
        #endif

        func makeScene(image: PlatformImage) -> SCNScene {
            let scene = SCNScene()
            let sphere = SCNSphere(radius: 10)
            sphere.segmentCount = 96
            let mat = SCNMaterial()
            mat.diffuse.contents = image
            mat.isDoubleSided = true
            mat.cullMode = .front
            sphere.firstMaterial = mat
            let node = SCNNode(geometry: sphere)
            node.scale = SCNVector3(-1, 1, 1)   // un-mirror the equirectangular map
            scene.rootNode.addChildNode(node)

            let camera = SCNCamera()
            camera.fieldOfView = 75
            cameraNode.camera = camera
            cameraNode.position = SCNVector3Zero
            scene.rootNode.addChildNode(cameraNode)
            return scene
        }

        func setGyro(_ on: Bool) {
            #if os(iOS)
            if on {
                guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
                motion.deviceMotionUpdateInterval = 1.0 / 60.0
                motion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] m, _ in
                    guard let self, let a = m?.attitude else { return }
                    // Hold the phone up to look around: pitch − 90° puts the horizon at
                    // eye level; yaw turns you; roll lets you tilt your head.
                    self.cameraNode.eulerAngles = SCNVector3(Float(a.pitch - .pi / 2), Float(a.yaw), Float(a.roll))
                }
            } else if motion.isDeviceMotionActive {
                motion.stopDeviceMotionUpdates()
            }
            #endif
        }
    }
}
