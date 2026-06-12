# Pano Owl

**The one-stop shop for panoramas — capture, stitch, correct, and view in 360°,
built on a modern SwiftUI + Metal pipeline.**

Pano Owl 2.0 is a ground-up rebuild of the original OpenCV/UIKit app. It keeps a
proven native core for the hard geometry (feature matching, bundle adjustment,
seam finding) and moves every per-pixel stage — projection warp, exposure, HDR,
deghosting, multi-band blend, tone-map — onto the GPU with Metal. A tile-based,
out-of-core compositor lets it stitch multi-gigapixel panoramas within a mobile
memory budget while preserving the bit depth of RAW sources.

## Highlights (v2.0 target)

- **Reliable N-image stitching** — planar, cylindrical, and 360° spherical
  projections; rotational (pivot) and planar (scan) capture; grid layouts up to
  full 360×180; multiple panoramas detected from one mixed set.
- **HDR + deghosting**, exposure compensation, and **16-bit / RAW depth** kept
  end to end.
- **Guided capture** — motion-tracked target reticles, on-device blur detection
  with re-shoot guidance, telephoto high-res pans, and capture-now / stitch-later.
- **GPS + compass/heading** captured and written as **GPano / GSpherical XMP** so
  panoramas orient correctly in HTML5 web viewers, the Photos app, and on Apple
  Vision Pro.
- **In-app 360 viewer**, Photos import, drag-to-correct distortion, auto horizon
  leveling, and auto + adjustable crop. **Video → panorama** keyframe extraction.
- **Shortcuts (App Intents, v2.1)** — `Stitch Panorama` runs the real engine
  from the Shortcuts app (image files in → finished panorama out), plus
  `Get Export Presets` and curated `Get/Set Setting`. The engine needs the
  GPU, so the shortcut briefly opens Pano Owl; small photo sets stitch inline
  and return the file directly, while big sets continue in the background as
  an iOS 26 continued-processing task (system progress pill, background-GPU
  entitlement) — the shortcut finishes immediately and the panorama lands in
  your Photos library + Files, announced by a notification.
- **visionOS-ready exports (v2.1)** — the full GPano set (projection,
  Full/CroppedArea dims, complete pose) embedded via a lossless metadata
  rewrite that preserves EXIF and GPS, so Photos, web viewers, and visionOS
  panorama environments recognize every export as a 360.

## Architecture

| Layer | What it does |
|-------|--------------|
| `PanoOwl/` | SwiftUI app (iOS + iPadOS). Thin — imports only `PanoKit`. |
| `PanoKit/` | Platform-agnostic engine (SwiftPM). `PanoCore` façade over `PanoStitch`, `PanoMetal`, `PanoVision`, `PanoMetadata`, `PanoCapture`, `PanoViewer`. |
| `CVBridge` | Narrow C API over a lean `opencv2.xcframework`. OpenCV never leaks past here. |
| `CVPrebuilt/` | Reproducible recipe for the lean OpenCV binary. |

Keeping the engine UIKit-free means the planned **macOS** (and later visionOS)
targets are additive, not a rewrite.

## Build

```bash
xcodegen generate                 # project.yml is the source of truth
open PanoOwl.xcodeproj
# or:
xcodebuild -scheme PanoOwl -destination 'generic/platform=iOS Simulator' build
```

Engine tests:

```bash
cd PanoKit && swift test
```

Bundle id `com.blainemiller.OwlPano` is preserved from v1 — this ships as the
next major App Store version, not a new listing.

## Status

Built in sequenced milestones (see `CHANGELOG.md`). The current foundation builds
and archives with the stitching core stubbed; the **About** tab reports the engine
state honestly until the OpenCV backend is linked.
