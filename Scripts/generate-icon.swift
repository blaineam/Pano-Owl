#!/usr/bin/env swift
//
// generate-icon.swift — renders the refreshed Pano Owl app icon.
//
// Keeps the original owl + panorama-bracket silhouette (sourced from the legacy
// transparent logo) but refreshes the backing: a modern deep indigo→violet→blue
// diagonal gradient with a soft top glow, owl rendered crisp white for contrast.
//
// Usage: swift Scripts/generate-icon.swift [sourceLogo.png] [out_icon_1024.png]

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// args: [scriptPath, sourceLogo?, outIcon?]
let args = CommandLine.arguments
let defaultSource = "Legacy/OwlPano/Images.xcassets/Owl Pano Logo Transparent.imageset/Owl Pano Logo Transparent.png"
let defaultOut = "PanoOwl/Resources/Assets.xcassets/AppIcon.appiconset/icon_1024.png"
let sourcePath = args.count > 1 ? args[1] : defaultSource
let outPath = args.count > 2 ? args[2] : defaultOut

let S = 1024
let cs = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(data: nil, width: S, height: S, bitsPerComponent: 8,
                          bytesPerRow: 0, space: cs,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
    FileHandle.standardError.write(Data("Failed to create context\n".utf8)); exit(1)
}

func color(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor {
    CGColor(colorSpace: cs, components: [CGFloat(r), CGFloat(g), CGFloat(b), CGFloat(a)])!
}

// Refreshed brand gradient: deep indigo → violet → royal blue (diagonal).
let bg = CGGradient(colorsSpace: cs, colors: [
    color(0.36, 0.16, 0.74),  // violet top-left
    color(0.28, 0.20, 0.80),
    color(0.16, 0.28, 0.86),  // royal blue bottom-right
] as CFArray, locations: [0.0, 0.5, 1.0])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: S), end: CGPoint(x: S, y: 0), options: [])

// Soft top glow for depth.
let glow = CGGradient(colorsSpace: cs, colors: [
    color(1, 1, 1, 0.16), color(1, 1, 1, 0)
] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(glow,
    startCenter: CGPoint(x: Double(S) * 0.5, y: Double(S) * 0.92), startRadius: 0,
    endCenter: CGPoint(x: Double(S) * 0.5, y: Double(S) * 0.92), endRadius: Double(S) * 0.75,
    options: [])

// Composite the owl silhouette (clip to its alpha, fill white).
let srcURL = URL(fileURLWithPath: sourcePath)
if let src = CGImageSourceCreateWithURL(srcURL as CFURL, nil),
   let owl = CGImageSourceCreateImageAtIndex(src, 0, nil) {
    let scale = 0.82
    let side = Double(S) * scale
    let rect = CGRect(x: (Double(S) - side) / 2, y: (Double(S) - side) / 2, width: side, height: side)
    ctx.saveGState()
    ctx.clip(to: rect, mask: owl)        // paint only where the owl is opaque
    ctx.setFillColor(color(1, 1, 1, 1))
    ctx.fill(rect)
    ctx.restoreGState()
} else {
    FileHandle.standardError.write(Data("WARN: could not load owl source at \(sourcePath)\n".utf8))
}

guard let image = ctx.makeImage() else { exit(1) }
let outURL = URL(fileURLWithPath: outPath)
try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(),
                                         withIntermediateDirectories: true)
guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    exit(1)
}
CGImageDestinationAddImage(dest, image, nil)
if CGImageDestinationFinalize(dest) {
    print("Wrote \(outPath) (\(S)x\(S))")
} else {
    FileHandle.standardError.write(Data("Failed to write icon\n".utf8)); exit(1)
}
