import SwiftUI
import ImageIO
import Photos

/// Add files to the Photos library **off the main actor**. `performChanges` runs its
/// closure on a Photos background queue, so the closure must NOT be main-actor
/// isolated — doing so traps under Swift 6 (`EXC_BREAKPOINT`, the Save-to-Photos
/// crash). This is a free (nonisolated) function, so the closure inherits no actor.
func addToPhotoLibrary(_ urls: [URL]) async throws {
    try await PHPhotoLibrary.shared().performChanges {
        for u in urls {
            let opts = PHAssetResourceCreationOptions()
            opts.shouldMoveFile = false
            PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: u, options: opts)
        }
    }
}

#if os(iOS)
import UIKit
public typealias PlatformImage = UIImage
public typealias PlatformViewRepresentable = UIViewRepresentable
#elseif os(macOS)
import AppKit
public typealias PlatformImage = NSImage
public typealias PlatformViewRepresentable = NSViewRepresentable
#endif

/// Cross-platform image helpers so the shared SwiftUI views compile on iOS and
/// macOS. The engine (PanoKit) is already platform-agnostic; this bridges the
/// thin UIKit/AppKit gap.
extension PlatformImage {
    static func load(contentsOf url: URL) -> PlatformImage? {
        #if os(iOS)
        return UIImage(contentsOfFile: url.path)
        #else
        return NSImage(contentsOf: url)
        #endif
    }

    static func load(data: Data) -> PlatformImage? {
        #if os(iOS)
        return UIImage(data: data)
        #else
        return NSImage(data: data)
        #endif
    }

    /// Decode a *bounded* preview of a possibly-gigapixel file without ever
    /// allocating the full image. Panoramas can be 60000+ px wide (≈1 GP); loading
    /// the whole thing for an on-screen preview blows device memory (blank render +
    /// crash on the next touch). ImageIO downsamples while decoding, so peak memory
    /// is ∝ `maxPixel²`, not the source. The full-res file is kept for export.
    static func downsampled(contentsOf url: URL, maxPixel: Int = 4096) -> PlatformImage? {
        guard let cg = Self.downsampledCGImage(contentsOf: url, maxPixel: maxPixel) else { return nil }
        #if os(iOS)
        return UIImage(cgImage: cg)
        #else
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
    }

    static func downsampledCGImage(contentsOf url: URL, maxPixel: Int = 4096) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return Self.thumbnail(from: src, maxPixel: maxPixel)
    }

    static func downsampled(data: Data, maxPixel: Int = 4096) -> PlatformImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = Self.thumbnail(from: src, maxPixel: maxPixel) else { return nil }
        #if os(iOS)
        return UIImage(cgImage: cg)
        #else
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
    }

    private static func thumbnail(from src: CGImageSource, maxPixel: Int) -> CGImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Fraction of opaque (alpha > ~0) pixels, sampled at low res. ~0 means the
    /// stitch produced an empty/transparent canvas (frames didn't overlap) rather
    /// than a real panorama — so we can fail honestly instead of "saving" a blank.
    static func opaqueFraction(of cg: CGImage, sample: Int = 96) -> Double {
        let w = min(sample, cg.width), h = min(sample, cg.height)
        guard w > 0, h > 0 else { return 0 }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return 1 }   // can't tell → assume content (don't false-fail)
        var opaque = 0
        for i in stride(from: 3, to: px.count, by: 4) where px[i] > 8 { opaque += 1 }
        return Double(opaque) / Double(w * h)
    }

    /// Pixel dimensions (NSImage.size is in points; use the bitmap rep).
    var pixelSize: CGSize {
        #if os(iOS)
        return CGSize(width: size.width * scale, height: size.height * scale)
        #else
        // A bitmap rep knows its pixels. A CGImage-backed NSImage (every stitch result
        // and edit) does NOT: its NSCGImageSnapshotRep reports pixelsWide at the
        // SCREEN's backing scale — 2× on Retina — so a 320 px image claimed 640.
        if let rep = representations.first as? NSBitmapImageRep {
            return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
        }
        if let cg = cgImageValue { return CGSize(width: cg.width, height: cg.height) }
        return size
        #endif
    }

    var cgImageValue: CGImage? {
        #if os(iOS)
        return cgImage
        #else
        return cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
    }

    func pngRepresentation() -> Data? {
        guard let cg = cgImageValue else { return nil }
        #if os(iOS)
        return UIImage(cgImage: cg).pngData()
        #else
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
        #endif
    }
}

#if os(iOS)
/// Reference-counted screen-awake so overlapping requests (e.g. Capture handing off to a
/// Stitch that's keeping awake) don't clobber each other — the idle timer stays disabled
/// while ANY view wants it. (A bare onDisappear→false re-enabled sleep mid-stitch.)
@MainActor enum WakeLock {
    private static var count = 0
    static func adjust(_ delta: Int) {
        count = max(0, count + delta)
        UIApplication.shared.isIdleTimerDisabled = count > 0
    }
}

private struct KeepAwakeModifier: ViewModifier {
    let active: Bool
    @State private var applied = false
    func body(content: Content) -> some View {
        content
            .onChange(of: active, initial: true) { _, on in apply(on) }
            .onDisappear { apply(false) }
    }
    private func apply(_ on: Bool) {
        guard on != applied else { return }
        applied = on
        WakeLock.adjust(on ? 1 : -1)
    }
}
#endif

extension View {
    /// Keep the screen awake while `active` (e.g. during a long stitch or capture).
    /// No-op on macOS.
    @ViewBuilder
    func keepAwake(_ active: Bool) -> some View {
        #if os(iOS)
        self.modifier(KeepAwakeModifier(active: active))
        #else
        self
        #endif
    }
}

extension Image {
    /// `Image(platformImage:)` works on both platforms.
    init(platformImage: PlatformImage) {
        #if os(iOS)
        self.init(uiImage: platformImage)
        #else
        self.init(nsImage: platformImage)
        #endif
    }
}

/// A `View` modifier that uses `fullScreenCover` on iOS and a large `sheet` on
/// macOS (which has no full-screen cover).
extension View {
    @ViewBuilder
    func panoCover<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        #if os(iOS)
        self.fullScreenCover(isPresented: isPresented, content: content)
        #else
        self.sheet(isPresented: isPresented) { content().frame(minWidth: 900, minHeight: 600) }
        #endif
    }

    @ViewBuilder
    func panoCover<Item: Identifiable, Content: View>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        #if os(iOS)
        self.fullScreenCover(item: item, content: content)
        #else
        self.sheet(item: item) { content($0).frame(minWidth: 900, minHeight: 600) }
        #endif
    }
}
