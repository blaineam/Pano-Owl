import SwiftUI
import ImageIO
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Owl-themed progress indicator using the original Pano Owl animated owl (the
/// `owl-simple.gif` carried over from the legacy app, licensed for in-app use).
/// Falls back to a simple spinner if the asset is missing.
struct OwlProgressView: View {
    var fraction: Double
    var stage: String

    var body: some View {
        VStack(spacing: 22) {
            GIFView(dataAsset: "OwlAnimation")
                .frame(width: 200, height: 150)
            VStack(spacing: 10) {
                ProgressView(value: max(0.02, fraction)).progressViewStyle(.linear).frame(maxWidth: 240)
                Text(stage.capitalized).font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityIdentifier("progress.stage")
            }
        }
        .padding()
    }
}

/// Plays an animated GIF bundled as a loose resource. Decodes the frames + per-frame
/// delays once with ImageIO, then advances them with a TimelineView (cross-platform,
/// no UIKit GIF dependency).
struct GIFView: View {
    let dataAsset: String
    @State private var frames: [PlatformImage] = []
    @State private var delays: [Double] = []
    @State private var total: Double = 0

    var body: some View {
        TimelineView(.animation) { timeline in
            let img = frameAt(timeline.date.timeIntervalSinceReferenceDate)
            ZStack {
                if let img { Image(platformImage: img).resizable().scaledToFit() }
                else { ProgressView() }
            }
        }
        .task { load() }
    }

    private func frameAt(_ t: TimeInterval) -> PlatformImage? {
        guard !frames.isEmpty, total > 0 else { return frames.first }
        var into = t.truncatingRemainder(dividingBy: total)
        for (i, d) in delays.enumerated() {
            if into < d { return frames[i] }
            into -= d
        }
        return frames.last
    }

    private func load() {
        guard frames.isEmpty, let data = NSDataAsset(name: dataAsset)?.data,
              let src = CGImageSourceCreateWithData(data as CFData, nil) else { return }
        let count = CGImageSourceGetCount(src)
        var imgs: [PlatformImage] = []; var ds: [Double] = []
        for i in 0..<count {
            guard let cg = CGImageSourceCreateImageAtIndex(src, i, nil) else { continue }
            #if os(iOS)
            imgs.append(UIImage(cgImage: cg))
            #else
            imgs.append(NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
            #endif
            ds.append(Self.delay(src, i))
        }
        frames = imgs; delays = ds; total = ds.reduce(0, +)
    }

    private static func delay(_ src: CGImageSource, _ i: Int) -> Double {
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any],
              let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] else { return 0.1 }
        let unclamped = gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double
        let clamped = gif[kCGImagePropertyGIFDelayTime] as? Double
        let d = unclamped ?? clamped ?? 0.1
        return d < 0.011 ? 0.1 : d
    }
}

#Preview {
    OwlProgressView(fraction: 0.4, stage: "Warping frame 3/8").preferredColorScheme(.dark)
}
