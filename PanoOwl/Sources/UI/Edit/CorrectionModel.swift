import SwiftUI
import CoreImage
import PanoCore

/// Backs the correction editor: renders a `PanoCorrection` over a downscaled
/// preview live, and the full-resolution result on apply.
@MainActor
@Observable
final class CorrectionModel {
    let fullImage: UIImage
    private let preview: UIImage
    var correction = PanoCorrection() { didSet { render() } }
    var rendered: UIImage?

    private let context = CIContext(options: [.useSoftwareRenderer: false])

    init(image: UIImage) {
        fullImage = image
        preview = image.downscaled(maxDimension: 1400)
        render()
    }

    func render() { rendered = apply(to: preview) }

    /// Full-resolution corrected image (for save / view).
    func finalImage() -> UIImage? { apply(to: fullImage) }

    private func apply(to image: UIImage) -> UIImage? {
        guard let input = CIImage(image: image) else { return nil }
        let out = correction.apply(to: input)
        guard let cg = context.createCGImage(out, from: out.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

extension UIImage {
    func downscaled(maxDimension: CGFloat) -> UIImage {
        let longest = max(size.width, size.height)
        guard longest > maxDimension else { return self }
        let scale = maxDimension / longest
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: newSize, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}
