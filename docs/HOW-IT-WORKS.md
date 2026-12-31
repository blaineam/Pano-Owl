# How Pano Owl works

This is the tour of the nest, for people who read the code. If you only want to make a panorama, the [readme](../README.md) is the friendlier place to start.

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
  Optionally auto-save each unstitched frame (ProRAW DNG or HEIC) to Photos as
  you shoot it.
- **GPS + compass/heading** captured and written as **GPano / GSpherical XMP** so
  panoramas orient correctly in HTML5 web viewers, the Photos app, and on Apple
  Vision Pro.
- **In-app 360 viewer**, Photos import, drag-to-correct distortion, auto horizon
  leveling, and auto + adjustable crop. **Video → panorama** keyframe extraction.
- **Shortcuts (App Intents, v2.1)** — `Stitch Panorama` runs the real engine
  from the Shortcuts app, plus `Get Export Presets` and curated
  `Get/Set Setting`. Stitching runs ENTIRELY in the background — the shortcut
  submits an iOS 26 continued-processing task (system progress pill,
  background-GPU entitlement so Metal keeps running) and finishes instantly,
  without ever opening Pano Owl; the panorama lands in your Photos library +
  Files, announced by a notification. Run it from inside Pano Owl with a
  small photo set to get the finished file returned directly for chaining.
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

The lean `opencv2.xcframework` that `CVBridge` links is **gitignored** (~60 MB),
so a fresh clone has to build it once — roughly 20 minutes, and only again when
`OPENCV_VERSION` changes:

```bash
./CVPrebuilt/build-opencv-xcframework.sh   # vendors into PanoKit/Vendor + cv_headers
```

Then:

```bash
xcodegen generate                 # project.yml is the source of truth
open PanoOwl.xcodeproj
# or:
xcodebuild -scheme PanoOwl -destination 'generic/platform=iOS Simulator' build
```

Engine tests:

```bash
cd PanoKit && swift test --no-parallel
```

`--no-parallel` is required, not a preference: a dozen suites measure
`phys_footprint`, which is per-process, while Swift Testing runs suites
concurrently — so in parallel a neighbour's allocation lands inside another
test's measurement window and fails it. See the note in `soren.config.mjs`.

Commands that start with `../_shared/` use the author's own test and release tools, which
aren't in this repository.

App and UI tests run through Soren (`node ../_shared/soren/soren.mjs run "Pano Owl" <suite>`):
`ios` / `macos-unit` are the app unit bundles, `ui` / `ui-ipad` / `ui-macos` the XCUITest
suites, and `all-iphone` runs unit + UI together for the merged coverage figure. The UI
tests launch the app with the DEBUG-only `-UITestMode` argument
(`PanoOwl/Sources/App/UITestMode.swift`): scratch storage per launch, a generated photo
library, Photos writes recorded instead of made, and "From Files" fed generated frames
that the real engine stitches. `-UITestScenario` seeds the rest (the quality gate, the
capture and Shortcuts recoveries, the Capture tab's overlay on a simulator without ARKit).
The Mac UI tests drive `PanoOwlMacUITestHost`, the Mac app under its own bundle id, so a
test run never touches an installed Pano Owl's data.

## App Store screenshots

```bash
./Tools/capture_screenshots.sh            # iPhone + iPad, English + the eight other languages
zsh ../_shared/update-screenshots.sh --skip-capture --no-upload   # frame + review
node ../_shared/rocket/rocket.mjs shots "Pano Owl" --upload          # capture, frame, upload
```

The rig runs on its own simulators, sets each one's system language, and uses
the no-PII demo mode: `-PanoOwlDemo capture` shows the Capture screen over
bundled imagery, so no camera is needed. Every language gets all four scenes.

Bundle id `com.blainemiller.OwlPano` is preserved from v1 — this ships as the
next major App Store version, not a new listing.

## Status

Shipping. The OpenCV backend is linked (`PANO_CV_STUB=0`) and the full engine —
registration, bundle adjustment, multi-band blending, HDR, the out-of-core
compositor and the reference-free quality gate — is live; see the [changelog](../CHANGELOG.md) for
what landed when. The **About** tab reports the engine state at runtime.

## Read on

- [The stitch-quality test photos](corpus.md): how a bad stitch gets caught before you see it.
- [The OpenCV recipe](../CVPrebuilt/README.md): what goes into the small OpenCV build, and why.
