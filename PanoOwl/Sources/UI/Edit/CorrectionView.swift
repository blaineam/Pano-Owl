import SwiftUI
import PanoCore

/// Correction editor: straighten the horizon, drag corners to fix distortion
/// (Pano-Stitcher style), and adjust the inset crop. Live preview; on Done it
/// returns the full-resolution corrected image.
struct CorrectionView: View {
    @State private var model: CorrectionModel
    @State private var applying = false
    let onApply: (CorrectionModel.Applied) -> Void
    private let isSpherical: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var mode: Mode = .straighten
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @GestureState private var pinch: CGFloat = 1
    @GestureState private var dragPan: CGSize = .zero

    enum Mode: String, CaseIterable, Identifiable {
        case reorient = "Reorient", straighten = "Straighten", distort = "Distort", perspective = "Perspective", crop = "Crop"
        var id: String { rawValue }
    }

    /// Reorient is a 360-only sphere operation; the rest are the flat tools.
    private var modes: [Mode] {
        isSpherical ? Mode.allCases : Mode.allCases.filter { $0 != .reorient }
    }

    init(image: PlatformImage, fullResURL: URL? = nil, isSpherical: Bool = false,
         onApply: @escaping (CorrectionModel.Applied) -> Void) {
        _model = State(initialValue: CorrectionModel(image: image, fullResURL: fullResURL))
        self.isSpherical = isSpherical
        self.onApply = onApply
        _mode = State(initialValue: isSpherical ? .reorient : .straighten)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                previewArea
                resolutionBanner
                controls
            }
            .background(Color.black)
            .navigationTitle("Adjust")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .overlay { if applying { applyOverlay } }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(applying).accessibilityIdentifier("adjust.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    if applying {
                        ProgressView()
                    } else {
                        Button("Done") {
                            // The full-resolution render happens off the main actor — a
                            // 200+ MP edit takes tens of seconds and used to freeze this
                            // view shut with no sign of life.
                            applying = true
                            Task {
                                if let final = await model.apply() { onApply(final) }
                                dismiss()
                            }
                        }.bold()
                        .accessibilityIdentifier("adjust.done")
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(applying)
    }

    // MARK: - Resolution honesty

    /// Editing is full-resolution as a matter of course. On the rare panorama where it
    /// cannot be — a container that has to be decoded whole, or a volume with no room
    /// for the scratch — the user is told **before** they commit, because a quiet drop
    /// from 232 MP to 92 MP is exactly the kind of loss nobody can be expected to spot.
    @ViewBuilder
    private var resolutionBanner: some View {
        if let notice = model.resolutionNotice {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Reduced resolution").font(.footnote.weight(.semibold))
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                    Text("Your original panorama is not changed — Revert restores it.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.ultraThinMaterial)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Reduced resolution. \(notice) Your original panorama is not changed.")
        }
    }

    /// A determinate bar, not a bare spinner: a full-resolution 232 MP edit is tens of
    /// seconds of work, and an indeterminate spinner for that long reads as a hang.
    private var applyOverlay: some View {
        VStack(spacing: 14) {
            ProgressView(value: model.applyProgress ?? 0) {
                Text("Applying at full resolution")
            } currentValueLabel: {
                let s = model.outputSize
                Text("\(Int(s.width)) × \(Int(s.height)) — \(pixelCountLabel(s))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .progressViewStyle(.linear)
            .frame(maxWidth: 320)
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Applying at full resolution")
        .accessibilityIdentifier("adjust.applying")
        .accessibilityValue("\(Int((model.applyProgress ?? 0) * 100)) percent")
    }

    private func pixelCountLabel(_ size: CGSize) -> String {
        let mp = size.width * size.height / 1_000_000
        return mp >= 1000 ? String(format: "%.1f GP", mp / 1000) : String(format: "%.0f MP", mp)
    }

    // MARK: - Preview + corner handles

    /// Zoom/pan is available in every mode except Perspective, whose corner handles
    /// need a stable image-to-screen mapping (so they stay pinned to the corners).
    private var canZoom: Bool { mode != .perspective }

    private var previewArea: some View {
        GeometryReader { geo in
            ZStack {
                if let img = model.rendered {
                    Image(platformImage: img).resizable().scaledToFit()
                        .accessibilityIdentifier("adjust.preview")
                        .scaleEffect(canZoom ? zoom * pinch : 1)
                        .offset(canZoom
                                ? CGSize(width: pan.width + dragPan.width, height: pan.height + dragPan.height)
                                : .zero)
                }
                if mode == .perspective { cornerHandles(in: geo.size) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .clipped()
            .gesture(zoomPanGesture)
            .onTapGesture(count: 2) { withAnimation(.easeOut(duration: 0.2)) { zoom = 1; pan = .zero } }
            .overlay(alignment: .bottomTrailing) {
                if canZoom && (zoom > 1.01 || pan != .zero) {
                    Text("Double-tap to reset").font(.caption2).padding(6)
                        .background(.ultraThinMaterial, in: Capsule()).padding(8)
                }
            }
        }
    }

    /// Pinch to zoom (1–8×) + drag to pan, starting at fit (zoom = 1). No-op in
    /// Perspective so it doesn't fight the corner-handle drags.
    private var zoomPanGesture: some Gesture {
        let magnify = MagnificationGesture()
            .updating($pinch) { v, state, _ in if canZoom { state = v } }
            .onEnded { v in
                guard canZoom else { return }
                zoom = min(8, max(1, zoom * v))
                if zoom <= 1.01 { pan = .zero }
            }
        let move = DragGesture()
            .updating($dragPan) { v, state, _ in if canZoom && zoom > 1.01 { state = v.translation } }
            .onEnded { v in
                guard canZoom, zoom > 1.01 else { return }
                pan.width += v.translation.width
                pan.height += v.translation.height
            }
        return magnify.simultaneously(with: move)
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
                .accessibilityIdentifier("adjust.corner.\(i)")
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
            // Always-available whole-image rotation (fixes upside-down / sideways).
            HStack(spacing: 18) {
                Button { model.correction.rotationQuarters -= 1 } label: { Image(systemName: "rotate.left") }
                    .accessibilityIdentifier("adjust.rotateLeft")
                Button { model.correction.rotationQuarters += 2 } label: { Text("180°").font(.callout.bold()) }
                    .accessibilityIdentifier("adjust.rotate180")
                Button { model.correction.rotationQuarters += 1 } label: { Image(systemName: "rotate.right") }
                    .accessibilityIdentifier("adjust.rotateRight")
            }.buttonStyle(.bordered).tint(.white)

            Picker("Mode", selection: $mode) {
                ForEach(modes) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            .accessibilityIdentifier("adjust.mode")

            switch mode {
            case .reorient:
                Text("Rotate the 360° sphere — spin, lift the horizon, or level a tilt.")
                    .font(.footnote).foregroundStyle(.secondary)
                labeledSlider("Spin", value: Binding(
                    get: { model.correction.reorientYaw },
                    set: { model.correction.reorientYaw = $0 }), range: -180...180,
                    onEditing: { model.live = $0 })
                labeledSlider("Horizon", value: Binding(
                    get: { model.correction.reorientPitch },
                    set: { model.correction.reorientPitch = $0 }), range: -45...45,
                    onEditing: { model.live = $0 })
                labeledSlider("Level", value: Binding(
                    get: { model.correction.reorientRoll },
                    set: { model.correction.reorientRoll = $0 }), range: -45...45,
                    onEditing: { model.live = $0 })
                Button("Reset reorientation") {
                    model.correction.reorientYaw = 0; model.correction.reorientPitch = 0; model.correction.reorientRoll = 0
                }.buttonStyle(.bordered)
                .accessibilityIdentifier("adjust.reset")
            case .straighten:
                labeledSlider("Angle", value: Binding(
                    get: { Double(model.correction.straightenRadians) },
                    set: { model.correction.straightenRadians = Float($0) }), range: -0.26...0.26)
                Button("Reset") { model.correction.straightenRadians = 0 }.buttonStyle(.bordered)
                    .accessibilityIdentifier("adjust.reset")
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
                .accessibilityIdentifier("adjust.reset")
            case .perspective:
                Text("Drag the corners to correct distortion.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Reset corners") {
                    model.correction.cornerOffsets = [.zero, .zero, .zero, .zero]
                }.buttonStyle(.bordered)
                .accessibilityIdentifier("adjust.reset")
            case .crop:
                HStack {
                    Button { model.autoInscribe() } label: {
                        Label("Auto-inscribe largest area", systemImage: "rectangle.dashed")
                    }.buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("adjust.autoInscribe")
                    Button("Reset") {
                        model.correction.cropLeft = 0; model.correction.cropRight = 0
                        model.correction.cropTop = 0; model.correction.cropBottom = 0
                    }.buttonStyle(.bordered)
                    .accessibilityIdentifier("adjust.reset")
                }
                cropSlider("Left", \.cropLeft)
                cropSlider("Right", \.cropRight)
                cropSlider("Top", \.cropTop)
                cropSlider("Bottom", \.cropBottom)
            }
        }
        .padding()
        .background(.ultraThinMaterial)
    }

    private func labeledSlider(_ label: String, value: Binding<Double>, range: ClosedRange<Double>,
                               onEditing: ((Bool) -> Void)? = nil) -> some View {
        HStack {
            Text(label).frame(width: 70, alignment: .leading)
            Slider(value: value, in: range, onEditingChanged: { onEditing?($0) })
                .accessibilityIdentifier("adjust.slider.\(label)")
        }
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
