import SwiftUI
import SceneKit
import CoreMotion
import PanoCore

/// Immersive equirectangular viewer: maps the panorama onto the inside of a
/// sphere with the camera at the centre, so dragging (or moving the device)
/// looks around the scene. Works for full 360 and partial bands alike.
struct Pano360View: View {
    let image: UIImage
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var useGyro = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            SphereSceneView(image: image, useGyro: useGyro)
                .ignoresSafeArea()

            HStack(spacing: 12) {
                Button {
                    useGyro.toggle()
                } label: {
                    Image(systemName: useGyro ? "gyroscope" : "hand.draw")
                        .padding(10).background(.ultraThinMaterial, in: Circle())
                }
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .padding(10).background(.ultraThinMaterial, in: Circle())
                }
            }
            .padding()
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(.dark)
    }
}

/// SceneKit equirectangular sphere. UIKit lives in the app target; the package
/// stays UI-free.
private struct SphereSceneView: UIViewRepresentable {
    let image: UIImage
    let useGyro: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .black
        view.scene = context.coordinator.makeScene(image: image)
        view.pointOfView = context.coordinator.cameraNode
        view.allowsCameraControl = true        // drag to look around
        view.antialiasingMode = .multisampling4X
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        view.allowsCameraControl = !useGyro
        context.coordinator.setGyro(useGyro)
    }

    static func dismantleUIView(_ view: SCNView, coordinator: Coordinator) {
        coordinator.setGyro(false)
    }

    final class Coordinator {
        let cameraNode = SCNNode()
        private let motion = CMMotionManager()

        func makeScene(image: UIImage) -> SCNScene {
            let scene = SCNScene()
            let sphere = SCNSphere(radius: 10)
            sphere.segmentCount = 96
            let mat = SCNMaterial()
            mat.diffuse.contents = image
            mat.isDoubleSided = true
            mat.cullMode = .front               // view the inside
            sphere.firstMaterial = mat
            let node = SCNNode(geometry: sphere)
            node.scale = SCNVector3(-1, 1, 1)   // un-mirror the equirectangular map
            scene.rootNode.addChildNode(node)

            let camera = SCNCamera()
            camera.fieldOfView = 80
            cameraNode.camera = camera
            cameraNode.position = SCNVector3Zero
            scene.rootNode.addChildNode(cameraNode)
            return scene
        }

        func setGyro(_ on: Bool) {
            if on {
                guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
                motion.deviceMotionUpdateInterval = 1.0 / 60.0
                motion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] m, _ in
                    guard let self, let a = m?.attitude else { return }
                    // Map device attitude to the look direction.
                    self.cameraNode.eulerAngles = SCNVector3(Float(a.pitch - .pi / 2),
                                                             Float(a.yaw), Float(a.roll))
                }
            } else {
                if motion.isDeviceMotionActive { motion.stopDeviceMotionUpdates() }
            }
        }
    }
}
