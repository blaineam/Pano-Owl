import SwiftUI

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

    /// Pixel dimensions (NSImage.size is in points; use the bitmap rep).
    var pixelSize: CGSize {
        #if os(iOS)
        return CGSize(width: size.width * scale, height: size.height * scale)
        #else
        if let rep = representations.first { return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh) }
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
