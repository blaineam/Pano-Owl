import Testing
import Foundation
import PanoCore
@testable import Pano_Owl

/// The save gate: which stitches interrupt the user, and what they're told.
///
/// The bug this exists to prevent is a silent one — a broken panorama presented with a
/// Save button and no warning — so the mapping is tested exhaustively in both directions:
/// good stitches must never interrupt, bad ones always must, and every warning must have
/// real words attached.
struct StitchQualityGateTests {

    private static func quality(_ grade: StitchQuality.Grade,
                                warnings: [StitchQuality.Warning] = []) -> StitchQuality {
        StitchQuality(grade: grade, warnings: warnings)
    }

    // MARK: - Grade → UI

    @Test("Excellent and good stay completely out of the way")
    func goodGradesAreSilent() {
        #expect(StitchQualityGate.verdict(for: Self.quality(.excellent)) == .silent)
        #expect(StitchQualityGate.verdict(for: Self.quality(.good)) == .silent)
    }

    @Test("Fair and poor interrupt before saving")
    func badGradesWarn() {
        #expect(StitchQualityGate.verdict(for: Self.quality(.fair)) == .warn)
        #expect(StitchQualityGate.verdict(for: Self.quality(.poor)) == .warn)
    }

    @Test("Missing quality is UNKNOWN — neither good nor blocking")
    func nilQualityIsUnknown() {
        #expect(StitchQualityGate.verdict(for: nil) == .unknown)
        #expect(StitchQualityGate.verdict(for: nil) != .silent, "unknown must never be laundered into good")
        #expect(StitchQualityGate.verdict(for: nil) != .warn, "unknown must not block either")
        #expect(!StitchQualityCopy.unknownQualityNote.isEmpty)
    }

    @Test("Every grade maps somewhere, and only warrantsWarning interrupts")
    func gradeMappingIsTotal() {
        for grade in StitchQuality.Grade.allCases {
            let verdict = StitchQualityGate.verdict(for: Self.quality(grade))
            #expect(verdict == (grade.warrantsWarning ? .warn : .silent),
                    "\(grade) mapped to \(verdict)")
            #expect(!StitchQualityCopy.title(for: grade).isEmpty)
            #expect(!StitchQualityCopy.summary(for: grade).isEmpty)
        }
    }

    // MARK: - Warning → copy

    /// One sample per `StitchQuality.Warning` case.
    ///
    /// `exhaustivenessGuard` below is a switch with no `default`, so adding a case to the
    /// engine's enum breaks THIS FILE's compile — which is the point: a new warning must
    /// not be able to reach a user as silence or as filler text.
    ///
    /// Three of these — `.ghosting`, `.lowAgreement`, `.coverageGap` — are currently
    /// UNREACHABLE from a real stitch: `PanoQuality.grade` measures those metrics but no
    /// longer lets them vote or warn (`PanoQuality.ghostEnergyGrades` /
    /// `overlapAgreementGrades` / `coverageGrades`). They stay in this list on purpose.
    /// Their copy is what re-enabling a metric would ship, so it must stay written,
    /// jargon-free and covered — otherwise flipping one flag quietly becomes a writing
    /// job, and the temptation is then to ship the metric without the words.
    static let everyWarning: [StitchQuality.Warning] = [
        .framesDropped(dropped: 3, supplied: 12),
        .framesDropped(dropped: 1, supplied: 4),      // singular wording
        .projectionFellBack(requested: .spherical, actual: .planar),
        .misalignment(pixels: 18.4),
        .ghosting(energy: 0.42),
        .lowAgreement(ncc: 0.61),
        .exposureStep(ratio: 9.3),
        .coverageGap(fraction: 0.22),
    ]

    private func exhaustivenessGuard(_ warning: StitchQuality.Warning) {
        switch warning {
        case .framesDropped: break
        case .projectionFellBack: break
        case .misalignment: break
        case .ghosting: break
        case .lowAgreement: break
        case .exposureStep: break
        case .coverageGap: break
        }   // no `default` — a new case must be handled here and in StitchQualityCopy
    }

    @Test("Every warning has a headline, a detail, and an icon")
    func copyIsTotal() {
        for warning in Self.everyWarning {
            exhaustivenessGuard(warning)
            let headline = StitchQualityCopy.headline(for: warning)
            let detail = StitchQualityCopy.detail(for: warning)
            #expect(!headline.isEmpty, "no headline for \(warning)")
            #expect(!detail.isEmpty, "no detail for \(warning)")
            #expect(headline != detail)
            #expect(detail.count > headline.count, "the detail should explain, not repeat")
            #expect(!StitchQualityCopy.symbolName(for: warning).isEmpty)
            #expect(StitchQualityCopy.accessibilityLabel(for: warning).contains(headline))
        }
    }

    @Test("Copy is plain language — no metric names, units, or severity jargon")
    func copyAvoidsJargon() {
        let banned = ["px", "pixels", "ncc", "luma", "energy", "severity", "residual",
                      "fraction", "projectionFellBack", "nan", "0."]
        for warning in Self.everyWarning {
            let text = (StitchQualityCopy.headline(for: warning) + " "
                        + StitchQualityCopy.detail(for: warning)).lowercased()
            for word in banned {
                #expect(!text.contains(word), "“\(word)” leaked into the copy for \(warning): \(text)")
            }
        }
    }

    @Test("Frame counts read naturally in both singular and plural")
    func droppedFrameWording() {
        #expect(StitchQualityCopy.headline(for: .framesDropped(dropped: 1, supplied: 5))
                    .contains("One shot"))
        #expect(StitchQualityCopy.headline(for: .framesDropped(dropped: 4, supplied: 20))
                    .contains("4 shots"))
        // The detail names both numbers so the user knows how much is missing.
        let detail = StitchQualityCopy.detail(for: .framesDropped(dropped: 4, supplied: 20))
        #expect(detail.contains("4") && detail.contains("20"))
    }

    @Test("The fallback warning names both the shape asked for and the shape delivered")
    func projectionFallbackWording() {
        let text = StitchQualityCopy.detail(for: .projectionFellBack(requested: .spherical,
                                                                     actual: .planar))
        #expect(text.contains("360°"))
        #expect(text.contains("flat mosaic"))
    }

    // MARK: - Re-stitch affordance

    @Test("Dropped frames are recognised, and only dropped frames")
    func droppedFrameDetection() {
        #expect(StitchQualityCopy.droppedFrameCount(in: [.misalignment(pixels: 4),
                                                         .framesDropped(dropped: 2, supplied: 9)]) == 2)
        #expect(StitchQualityCopy.droppedFrameCount(in: [.ghosting(energy: 0.5)]) == nil)
        #expect(StitchQualityCopy.droppedFrameCount(in: []) == nil)
        #expect(StitchQualityCopy.droppedFrameCount(in: [.framesDropped(dropped: 0, supplied: 9)]) == nil,
                "zero dropped is not an actionable drop")
    }

    // MARK: - Model wiring

    @MainActor
    @Test("A fresh model has nothing to warn about and blocks nothing")
    func freshModelIsSilent() {
        let model = StitchModel()
        #expect(model.quality == nil)
        #expect(model.qualityVerdict == .unknown)
        #expect(!model.needsQualityGate, "unknown quality must not block saving")
        #expect(!model.showQualityReport)
        #expect(!model.canRestitchWithoutDroppedFrames)
    }

    @MainActor
    @Test("Reset clears a previous panorama's verdict")
    func resetClearsVerdict() {
        let model = StitchModel()
        model.showQualityReport = true
        model.qualityAcknowledged = true
        model.reset()
        #expect(!model.showQualityReport)
        #expect(!model.qualityAcknowledged)
        #expect(model.quality == nil)
    }
}
