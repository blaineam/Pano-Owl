import SwiftUI
import PanoCore

/// The result screen's quality banner — shown only when the stitch actually came out
/// fair or poor. Tapping it opens the full report.
///
/// Deliberately quiet for `.excellent` / `.good`: a warning users see on good panoramas
/// is one they learn to dismiss, and then it's worth nothing.
struct StitchQualityBanner: View {
    let quality: StitchQuality
    var action: () -> Void

    private var tint: Color { quality.grade == .poor ? .red : .orange }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: quality.grade == .poor
                      ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(StitchQualityCopy.title(for: quality.grade))
                        .font(.subheadline.weight(.semibold))
                    Text(StitchQualityCopy.bannerHeadline(for: quality))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(StitchQualityCopy.title(for: quality.grade)). \(StitchQualityCopy.bannerHeadline(for: quality))")
        .accessibilityHint("Shows what went wrong and your options.")
    }
}

/// The full report: every measured problem in plain language, and real choices —
/// keep it, re-stitch without the shots that wouldn't fit, or go and shoot it again.
struct StitchQualityReportView: View {
    let quality: StitchQuality
    /// Offer "re-stitch without the shots that failed to place" (only meaningful when
    /// frames were dropped and enough placed ones remain).
    let canRestitchWithoutDroppedFrames: Bool
    var onKeep: () -> Void
    var onRestitchPlacedOnly: () -> Void
    var onRetake: () -> Void

    @Environment(\.dismiss) private var dismiss

    private var tint: Color { quality.grade == .poor ? .red : .orange }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    VStack(spacing: 12) {
                        ForEach(Array(quality.warnings.enumerated()), id: \.offset) { _, warning in
                            row(for: warning)
                        }
                    }
                    actions
                }
                .padding()
            }
            .background(PanoTheme.backgroundGradient.opacity(0.18).ignoresSafeArea())
            .navigationTitle("Before You Save")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(StitchQualityCopy.title(for: quality.grade),
                  systemImage: quality.grade == .poor
                  ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
                .font(.title3.weight(.semibold))
                .foregroundStyle(tint)
            Text(StitchQualityCopy.summary(for: quality.grade))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func row(for warning: StitchQuality.Warning) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: StitchQualityCopy.symbolName(for: warning))
                .font(.body)
                .foregroundStyle(tint)
                .frame(width: 26, alignment: .center)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(StitchQualityCopy.headline(for: warning))
                    .font(.subheadline.weight(.semibold))
                Text(StitchQualityCopy.detail(for: warning))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(StitchQualityCopy.accessibilityLabel(for: warning))
        .accessibilityIdentifier("quality.warning")
    }

    @ViewBuilder
    private var actions: some View {
        VStack(spacing: 10) {
            if canRestitchWithoutDroppedFrames {
                Button {
                    dismiss(); onRestitchPlacedOnly()
                } label: {
                    Label("Stitch Without the Missing Shots", systemImage: "wand.and.sparkles")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityHint("Rebuilds the panorama using only the shots that lined up.")
                .accessibilityIdentifier("quality.restitch")
            }

            // Re-stitching, when offered, is the better first move — so it takes the
            // prominent style and "shoot it again" steps down to bordered.
            if canRestitchWithoutDroppedFrames {
                retakeButton.buttonStyle(.bordered)
            } else {
                retakeButton.buttonStyle(.borderedProminent)
            }

            Button {
                dismiss(); onKeep()
            } label: {
                Label("Keep It Anyway", systemImage: "checkmark")
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
            .tint(.secondary)
            .accessibilityHint("Dismisses this warning so you can save or share the panorama as it is.")
            .accessibilityIdentifier("quality.keep")
        }
    }

    private var retakeButton: some View {
        Button {
            dismiss(); onRetake()
        } label: {
            Label(Self.retakeTitle, systemImage: "camera")
                .frame(maxWidth: .infinity).padding(.vertical, 6)
        }
        .accessibilityIdentifier("quality.retake")
    }

    private static var retakeTitle: String {
        #if os(iOS)
        "Shoot It Again"
        #else
        "Start Over"
        #endif
    }
}

#Preview {
    StitchQualityReportView(
        // `.coverageGap` is in here to exercise a fourth row; a real stitch cannot
        // currently produce it (see `PanoQuality.coverageGrades`).
        quality: StitchQuality(framesUsed: 9, framesSupplied: 12,
                               grade: .poor,
                               warnings: [.framesDropped(dropped: 3, supplied: 12),
                                          .misalignment(pixels: 18.2),
                                          .coverageGap(fraction: 0.2),
                                          .exposureStep(ratio: 9)]),
        canRestitchWithoutDroppedFrames: true,
        onKeep: {}, onRestitchPlacedOnly: {}, onRetake: {})
    .preferredColorScheme(.dark)
}
