import SwiftUI
import SceneKit
import PanoCore
#if os(iOS)
import CoreMotion
#endif

/// Immersive equirectangular viewer: maps the panorama onto the inside of a
/// sphere with the camera at the centre, so dragging (or, on iOS, moving the
/// device) looks around the scene. Works for full 360 and partial bands.
struct Pano360View: View {
    let image: PlatformImage
    let title: String
    /// Initial downward look (degrees) — handy for equatorial-band panos whose
    /// content sits below the equator. 0 = look at the horizon.
    var initialPitchDegrees: Double = 0
    @Environment(\.dismiss) private var dismiss
    @State private var useGyro = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            SphereSceneView(image: image, useGyro: useGyro, initialPitch: initialPitchDegrees)
                .ignoresSafeArea()

            HStack(spacing: 12) {
                #if os(iOS)
                Button { useGyro.toggle() } label: {
                    Image(systemName: useGyro ? "gyroscope" : "hand.draw")
                        .padding(10).background(.ultraThinMaterial, in: Circle())
                }
                #endif
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .padding(10).background(.ultraThinMaterial, in: Circle())
                }
            }
            .padding()
        }
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .preferredColorScheme(.dark)
    }
}

/// SceneKit equirectangular sphere. UIKit/AppKit live in the app target; the
/// package stays UI-free.
private struct SphereSceneView: PlatformViewRepresentable {
    let image: PlatformImage
    let useGyro: Bool
    var initialPitch: Double = 0

    func makeCoordinator() -> Coordinator { Coordinator() }

    private func makeView(_ coordinator: Coordinator) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .black
        view.scene = coordinator.makeScene(image: image, initialPitch: initialPitch)
        view.pointOfView = coordinator.cameraNode
        view.allowsCameraControl = true
        view.antialiasingMode = .multisampling4X
        return view
    }
    private func update(_ view: SCNView, _ coordinator: Coordinator) {
        view.allowsCameraControl = !useGyro
        coordinator.setGyro(useGyro)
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

        func makeScene(image: PlatformImage, initialPitch: Double = 0) -> SCNScene {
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
            camera.fieldOfView = 80
            cameraNode.camera = camera
            cameraNode.position = SCNVector3Zero
            cameraNode.eulerAngles = SCNVector3(Float(-initialPitch * .pi / 180), 0, 0)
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
                    self.cameraNode.eulerAngles = SCNVector3(Float(a.pitch - .pi / 2),
                                                             Float(a.yaw), Float(a.roll))
                }
            } else if motion.isDeviceMotionActive {
                motion.stopDeviceMotionUpdates()
            }
            #endif
        }
    }
}
