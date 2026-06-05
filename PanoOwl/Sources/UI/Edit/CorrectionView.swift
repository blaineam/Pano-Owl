import SwiftUI
import PanoCore

/// Correction editor: straighten the horizon, drag corners to fix distortion
/// (Pano-Stitcher style), and adjust the inset crop. Live preview; on Done it
/// returns the full-resolution corrected image.
struct CorrectionView: View {
    @State private var model: CorrectionModel
    let onApply: (PlatformImage) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var mode: Mode = .perspective

    enum Mode: String, CaseIterable, Identifiable {
        case straighten = "Straighten", distort = "Distort", perspective = "Perspective", crop = "Crop"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .straighten: return "level"
            case .distort: return "wave.3.forward"
            case .perspective: return "skew"
            case .crop: return "crop"
            }
        }
    }

    init(image: PlatformImage, onApply: @escaping (PlatformImage) -> Void) {
        _model = State(initialValue: CorrectionModel(image: image))
        self.onApply = onApply
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                previewArea
                controls
            }
            .background(Color.black)
            .navigationTitle("Adjust")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        if let final = model.finalImage() { onApply(final) }
                        dismiss()
                    }.bold()
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Preview + corner handles

    private var previewArea: some View {
        GeometryReader { geo in
            ZStack {
                if let img = model.rendered {
                    Image(platformImage: img).resizable().scaledToFit()
                }
                if mode == .perspective { cornerHandles(in: geo.size) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Four draggable corners. Offsets are normalized to image size; +y is up in
    /// image space, so on-screen downward drag decreases y.
    private func cornerHandles(in size: CGSize) -> some View {
        let rect = fittedRect(imageSize: model.rendered?.pixelSize ?? size, in: size)
        let positions = [CGPoint(x: rect.minX, y: rect.minY),  // TL
                         CGPoint(x: rect.maxX, y: rect.minY),  // TR
                         CGPoint(x: rect.maxX, y: rect.maxY),  // BR
                         CGPoint(x: rect.minX, y: rect.maxY)]  // BL
        return ForEach(0..<4, id: \.self) { i in
            Circle()
                .fill(PanoTheme.accent.opacity(0.9))
                .frame(width: 26, height: 26)
                .overlay(Circle().stroke(.white, lineWidth: 2))
                .position(x: positions[i].x + model.correction.cornerOffsets[i].x * rect.width,
                          y: positions[i].y - model.correction.cornerOffsets[i].y * rect.height)
                .gesture(DragGesture()
                    .onChanged { value in
                        var c = model.correction
                        c.cornerOffsets[i].x = clampOffset((positions[i].x.distance(to: value.location.x)) / rect.width)
                        c.cornerOffsets[i].y = clampOffset(-(positions[i].y.distance(to: value.location.y)) / rect.height)
                        model.correction = c
                    })
        }
    }

    // MARK: - Controls

    private var controls: some View {
        VStack(spacing: 14) {
            Picker("Mode", selection: $mode) {
                ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)

            switch mode {
            case .straighten:
                labeledSlider("Angle", value: Binding(
                    get: { Double(model.correction.straightenRadians) },
                    set: { model.correction.straightenRadians = Float($0) }), range: -0.26...0.26)
            case .distort:
                Text("Bend the horizon up or down along a curve.")
                    .font(.footnote).foregroundStyle(.secondary)
                labeledSlider("Amplitude", value: Binding(
                    get: { Double(model.correction.horizonBend) },
                    set: { model.correction.horizonBend = Float($0) }), range: -0.3...0.3)
                labeledSlider("Center", value: Binding(
                    get: { Double(model.correction.horizonBendCenter) },
                    set: { model.correction.horizonBendCenter = Float($0) }), range: 0...1)
                Button("Reset bend") {
                    model.correction.horizonBend = 0
                    model.correction.horizonBendCenter = 0.5
                }.buttonStyle(.bordered)
            case .perspective:
                Text("Drag the corners to correct distortion.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Reset corners") {
                    model.correction.cornerOffsets = [.zero, .zero, .zero, .zero]
                }.buttonStyle(.bordered)
            case .crop:
                cropSlider("Left", \.cropLeft)
                cropSlider("Right", \.cropRight)
                cropSlider("Top", \.cropTop)
                cropSlider("Bottom", \.cropBottom)
            }
        }
        .padding()
        .background(.ultraThinMaterial)
    }

    private func labeledSlider(_ label: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack { Text(label).frame(width: 70, alignment: .leading); Slider(value: value, in: range) }
    }

    private func cropSlider(_ label: String, _ key: WritableKeyPath<PanoCorrection, Double>) -> some View {
        labeledSlider(label, value: Binding(
            get: { model.correction[keyPath: key] },
            set: { model.correction[keyPath: key] = $0 }), range: 0...0.45)
    }

    // MARK: - Geometry helpers

    private func fittedRect(imageSize: CGSize, in container: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return CGRect(origin: .zero, size: container) }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let w = imageSize.width * scale, h = imageSize.height * scale
        return CGRect(x: (container.width - w) / 2, y: (container.height - h) / 2, width: w, height: h)
    }

    private func clampOffset(_ v: CGFloat) -> CGFloat { max(-0.4, min(0.4, v)) }
}

private extension CGFloat {
    func distance(to other: CGFloat) -> CGFloat { other - self }
}
