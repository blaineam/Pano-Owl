import Foundation
import PanoCore

/// Whether a finished stitch should interrupt the user before they save or share it.
///
/// A warning users see on good panoramas is one they learn to dismiss, so `.excellent`
/// and `.good` are completely silent. `nil` quality means the stitch was never scored
/// (the single-image pass-through) — that is *unknown*, never "good": it must not be
/// presented as verified, and it must not block either.
enum StitchQualityGate {

    enum Verdict: Equatable, Sendable {
        /// Stay out of the way entirely.
        case silent
        /// Not measured. Say so quietly; never interrupt.
        case unknown
        /// Fair or poor — surface the specific problems before saving/sharing.
        case warn
    }

    static func verdict(for quality: StitchQuality?) -> Verdict {
        guard let quality else { return .unknown }
        return quality.grade.warrantsWarning ? .warn : .silent
    }
}

/// Plain-language, user-facing copy for `StitchQuality`.
///
/// Numbers and severity words are for the regression corpus, not for people: "Three
/// shots didn't line up" is actionable, "misalignment: 12.4 px" is not. Every switch
/// here is total by construction — no `default` — so a new `StitchQuality.Warning`
/// case fails the build instead of silently falling through to filler text.
///
/// `.ghosting`, `.lowAgreement` and `.coverageGap` are currently UNREACHABLE from a
/// real stitch: `PanoQuality.grade` measures those three but no longer lets them vote
/// or warn (see `PanoQuality.ghostEnergyGrades` / `overlapAgreementGrades` /
/// `coverageGrades`). Their copy is kept, and kept covered by
/// `StitchQualityGateTests`, so that re-enabling a metric is one flag in `PanoQuality`
/// and not also a writing job here.
enum StitchQualityCopy {

    // MARK: - Overall verdict

    static func title(for grade: StitchQuality.Grade) -> String {
        switch grade {
        case .excellent, .good: return "Panorama looks good"
        case .fair:             return "This panorama came out rough"
        case .poor:            return "This panorama didn’t come out"
        }
    }

    static func summary(for grade: StitchQuality.Grade) -> String {
        switch grade {
        case .excellent, .good:
            return "Nothing to flag."
        case .fair:
            return "It’s usable, but there are visible problems. Here’s what Pano Owl found — keep it anyway, or try again."
        case .poor:
            return "Pano Owl couldn’t put these shots together properly. Here’s what went wrong — you can still keep it, but re-shooting will look far better."
        }
    }

    /// One-line banner shown on the result screen itself.
    static func bannerHeadline(for quality: StitchQuality) -> String {
        if let first = quality.warnings.first { return headline(for: first) }
        return title(for: quality.grade)
    }

    /// Shown when quality could not be measured. Not a warning — an absence of one.
    static let unknownQualityNote =
        "Pano Owl couldn’t measure this one’s quality — give it a look before you save."

    // MARK: - Per-warning copy

    /// Short, specific, human. Never a number-with-units, never a severity word.
    static func headline(for warning: StitchQuality.Warning) -> String {
        switch warning {
        case .framesDropped(let dropped, _):
            return dropped == 1 ? "One shot was left out" : "\(dropped) shots were left out"
        case .projectionFellBack(_, let actual):
            return "It came out as a \(shapeName(actual)) instead"
        case .misalignment:
            return "The shots don’t line up at the joins"
        case .ghosting:
            return "Something moved between shots"
        case .lowAgreement:
            return "Two shots don’t match where they overlap"
        case .exposureStep:
            return "Brightness jumps across a join"
        case .coverageGap:
            return "Part of the panorama is empty"
        }
    }

    /// What it looks like, and what to do differently. Two sentences, no jargon.
    static func detail(for warning: StitchQuality.Warning) -> String {
        switch warning {
        case .framesDropped(let dropped, let supplied):
            let missing = dropped == 1 ? "it isn’t" : "they aren’t"
            return "\(dropped) of your \(supplied) shots couldn’t be fitted to the rest, so \(missing) in the picture. "
                + "That’s usually too little overlap — aim for about a third of each shot to repeat in the next one."
        case .projectionFellBack(let requested, let actual):
            return "The \(shapeName(requested)) you asked for couldn’t be built from these shots, so Pano Owl made a \(shapeName(actual)) instead. "
                + "Straight lines and proportions won’t match what you framed."
        case .misalignment:
            return "Where two shots join, the picture is offset — look for doubled or broken lines along the seams. "
                + "Pivoting the phone on one spot, instead of walking as you shoot, is the usual fix."
        case .ghosting:
            return "People, cars or branches that moved between shots appear twice, or half-erased, in the overlaps. "
                + "Turning on “Reduce ghosting” and stitching again normally clears it up."
        case .lowAgreement:
            return "One pair of overlapping shots doesn’t agree — the overlap may be too small, too blurry, or the scene changed between them. "
                + "Re-shoot that part more slowly, with more overlap."
        case .exposureStep:
            return "The panorama gets noticeably lighter or darker as you pan across a join. "
                + "Leaving “Lock focus & exposure” on before you start keeps every shot matched."
        case .coverageGap:
            return "There are blank areas where nothing was photographed. "
                + "Fill them in by aiming at the remaining guide dots, or crop them away in Adjust."
        }
    }

    /// SF Symbol for the row. Total switch — a new case must be given an icon.
    static func symbolName(for warning: StitchQuality.Warning) -> String {
        switch warning {
        case .framesDropped:      return "rectangle.on.rectangle.slash"
        case .projectionFellBack: return "globe.badge.chevron.backward"
        case .misalignment:       return "arrow.left.arrow.right"
        case .ghosting:           return "person.2.slash"
        case .lowAgreement:       return "questionmark.square.dashed"
        case .exposureStep:       return "sun.max.trianglebadge.exclamationmark"
        case .coverageGap:        return "square.dashed"
        }
    }

    /// Combined string for VoiceOver — the icon carries no meaning of its own.
    static func accessibilityLabel(for warning: StitchQuality.Warning) -> String {
        "\(headline(for: warning)). \(detail(for: warning))"
    }

    /// True when the warning is "some frames were dropped", which the user can act on
    /// directly: re-stitch from just the frames that actually placed.
    static func droppedFrameCount(in warnings: [StitchQuality.Warning]) -> Int? {
        for w in warnings {
            if case .framesDropped(let dropped, _) = w, dropped > 0 { return dropped }
        }
        return nil
    }

    // MARK: - Helpers

    /// Projections named the way a person would describe the picture, not the maths.
    private static func shapeName(_ projection: PanoProjection) -> String {
        switch projection {
        case .planar:      return "flat mosaic"
        case .cylindrical: return "wide panorama"
        case .spherical:   return "360° panorama"
        }
    }
}
