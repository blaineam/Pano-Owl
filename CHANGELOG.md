# Changelog

All notable changes to Pano Owl are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/), and the project aims to follow
semantic versioning.

## [2.7.0] — Unreleased

The plans are offered once, after the first finished panorama, back in the library or on New. Later offers are at least 30 and 90 days apart, and never near a review request.

Free to use, with Pano Owl Pro.

### Added
- **Free tier**: capture, stitch, preview, adjust and view without limit, and keep
  one panorama each calendar month at up to 100 MP. Trying, failing and throwing
  away never count. The one you keep can be adjusted, redone and saved again all month.
- **Pano Owl Pro** (monthly, yearly or one-time): unlimited panoramas at full size.
  Miller Suite and Ultimate include it.
- A panorama made smaller by the free limit says how big it really is, and renders
  at full size once a plan is active.
- Shortcuts follow the same rules, and say when the free panorama is used before
  doing any work.

- A new plans screen: a picture of each thing Pro adds, the price and renewal terms always in
  view, and Miller Suite and Ultimate (also as a one-time purchase) below Pano Owl's own plans.
  It never offers something you already have.

### Changed
- Everyone who bought Pano Owl before 2.7.0 keeps everything, and is thanked on the plans screen.
- With Pro, About still leads to the plans, for Miller Suite and Ultimate.
- On iPad, Capture Settings opens at full height, so its switches respond to every tap.
- Suite purchases are shared with the owner's other apps the standard way (MillerSuite at ark
  1ec8b2b): both shared keychain groups and your private iCloud database. TestFlight and App
  Review purchases unlock too, also on a Mac, and a refunded plan stops counting.
- A plan bought in Pano Owl opens Pano Owl even if the shared record can't be read.
- The support note has its new wording, in all nine languages.

### Fixed
- Purchases shared between the developer's apps are checked more strictly, and a refunded subscription stops unlocking in the other apps too.
- The app now carries its privacy manifest and third-party notices.

## [2.6.1] — 2026-12-09

### Security
- Hardened parsing of untrusted TIFF headers (bounded dimensions and offsets so a crafted file cannot overflow and crash), PNG metadata chunk skipping (no up-front allocation from an untrusted length), and resumable stitch job manifests (plain filenames only).
- Second security pass: TIFF parsing no longer crashes on a BigTIFF with a truncated header or 64-bit counts at or above 2^63, and refuses headers whose strips do not cover the declared height; a forged PNG/TIFF claiming billions of pixels a side can no longer overflow the edit planner; a GPano XMP packet with out-of-range sizes or non-finite angles is rejected instead of crashing or sizing a gigantic canvas in the 360 viewer; the pending-capture manifest now accepts plain filenames only (as job manifests already did); EXIF focal length and geotag values that cannot be real are ignored. Regression tests added.

## [2.6.0] — 2026-11-30

Auto-save your capture frames.

### Added
- **Auto-save frames to Photos** (Capture Settings, iPhone and iPad): each
  unstitched frame is saved to the photo library as it's captured, as DNG with
  ProRAW on and HEIC otherwise, including every HDR exposure. Off by default,
  and the choice is remembered. Redo and Reset don't remove saved photos, and a
  save that fails or is interrupted is retried.

## [2.5.7] — 2026-11-28

Fewer disk writes.

### Fixed
- **Large stitches write much less to storage** (App Store disk-writes
  diagnostics against 2.5.6):
  - Canvas tiles are written block-aligned. The old row-by-row slivers could be
    billed about twice over.
  - A panorama saved as a BigTIFF is composed straight into the final file, as
    are TIFF-sized HDR merges and edit exports.
  - 8-bit output composes into an 8-bit scratch canvas.
  - Decoded source frames are cached on disk only when they will be read again.

### Changed
- Large stitched BigTIFFs pad each row to a 16 KB boundary and store one row per
  strip, so the files are somewhat larger.

## [2.5.6] — 2026-10-14

Optimized for iPhone Duo.

### Added
- **Optimized for iPhone Duo.** iPhone Duo App Store screenshots in all nine
  listing languages.

### Fixed
- **Revert in the stitch editor restores the original's size.** After a
  quarter-turn edit of a 899×400 stitch, Revert put the original panorama back
  on screen but kept the edit's pixel size, so it was captioned "400 × 899 px"
  and the result line, the megapixel count and the 360° button's 2:1 check all
  read the wrong size.
- **A reduced-resolution edit's notice no longer outlives the edit.** Revert, a
  re-projection or a fresh stitch showed "Edited at reduced resolution" over a
  full-resolution panorama.

### Internal
- Removed the unreachable pre-ARKit capture screen (~1,250 lines).
- XCUITest suites for iPhone, iPad and Mac, driven by a DEBUG-only UI-test
  mode; unit tests for the capture controller, Shortcuts activity and Stitch
  formatters; the Mac UI suite stays out of the release gate for now.
- iPhone Duo screenshot capture rig and Monkr designs.

## [2.5.5] — 2026-10-08

### Fixed
- **Panoramas saved from the gallery now open as 360° in Photos and on Apple
  Vision Pro.** The gallery's Save to Photos and Save to Files wrote a bare PNG
  with no panorama metadata, so a 2:1 equirectangular image — a 4096×2048 render
  from a 3D tool, say — showed up as a flat photo everywhere except Pano Owl's
  own viewer. The export now embeds full-sphere GPano XMP (equirectangular,
  full-pano and cropped-area size, UsePanoramaViewer) when the image is 2:1 to
  within ±0.05 (4096×2048, 8000×4096). Any other shape is saved untagged —
  deliberately not the looser ±0.25 test behind the in-app 360 button, which
  would have saved ordinary 16:9 photos as spheres. The PNG is also encoded once per image instead of on
  every redraw of the workbench, which stalled the sheet on large images and
  left a temp file behind each time.
- **The Standard export preset writes an 8-bit HEIC.** A canvas small enough to
  compose in memory was encoded from the 16-bit buffer, so "8-bit HEIC, smallest
  files" quietly produced a 10-bit one.
- **A 10-bit exposure fuse writes a 10-bit HEIF.** The 10-bit preset was routed
  through the 8-bit writer for HDR fuses.
- **Shortcuts never loses a panorama that finishes in the same second as
  another.** Both targeted the same file name; the second copy failed, the run
  reported "Stitch failed" and its job folder — finished panorama included — was
  deleted. The name now gets a suffix.
- **HDR capture writes each bracket once.** Every bracketed cell saved its 0 EV
  frame twice — once as the registration frame and again as the middle
  bracket — so with ProRAW (~75 MB a frame) a third of an HDR session's disk
  writes were a duplicate, enough for iOS to flag 2.5.4 for excessive writes.
  The registration frame now is the middle bracket's file.
- **macOS: images report their real pixel size.** A CGImage-backed image
  claimed twice its width and height on a Retina display.

### Tests
- `PendingCaptureStoreTests`: an HDR cell's bytes on disk equal its brackets'
  (no byte written twice), with the 0 EV frame resolving to the middle
  bracket; single frames and a non-bracket registration frame still write.
- `LibraryExportTests` (iOS and macOS app bundles): every GPano field read back
  through ImageIO for a 2:1 export, a full 4096×2048 render, the ±0.05 aspect
  boundary on both sides (16:9 never tagged), non-2:1 images left untagged, bit-exact pixel round
  trips tagged and untagged, the tagged file opening in the viewer as a full
  sphere, unique export names, and write failures reported as failures.
- App test bundles for iOS and macOS, a string-catalog gate, export-preset and
  engine-partials tests in PanoKit, and an engine-online gate so a stub build
  can't pass the engine tests vacuously.

## [2.5.4] — 2026-09-24

### Fixed
- **The 360° viewer's title is translated.** The demo panorama's title was
  handed to the viewer as a plain string, which SwiftUI shows verbatim, so it
  read "Demo Panorama" in every language.
- **The projection picker speaks your language.** Planar / Cylindrical /
  Spherical came from the stitching engine, which carries no translations, so
  they stayed English on every non-English iPhone — directly above a fully
  translated picker. They are translated now, in words that match the hint line
  beneath them (Chinese and Korean had used a different word for "cylindrical"
  in the segment than in the hint).
- **Apple's Files and Shortcuts apps are called by their local names.** Ten
  strings in all eight languages said "从 Files 打开" and the like, because the
  translation tool treated both as brand names that never change — but Apple
  ships them as 文件 / ファイル / Dateien / Fichiers and 快捷指令 / Kurzbefehle /
  Raccourcis. The folder path *Pano Owl › Panoramas* is now left untranslated
  everywhere, because that is its name on disk.
- **Stitch-quality warnings are translated.** The report that appears when a
  stitch comes out rough — dropped shots, a shape Pano Owl had to fall back
  from, seams that don't line up — was English in every language, at exactly
  the moment someone most needs to understand it. Each message is now a whole
  translated sentence (never an English frame with words slotted in), and the
  advice quotes the real labels of the controls it points to.

### Store
- **Every language gets its own screenshots, all four of them.** The eight
  translated listings had carried three screenshots each, one of them the
  English viewer shot, and no Stitch screen at all. The capture rig now boots a
  simulator of its own in each language (system language and region, not just
  the app's), captures all four scenes per language on iPhone and iPad, and
  keeps a frame only once two captures agree. The obsolete 5.5-inch set, still
  showing the pre-2.0 app, is gone.

## [2.5.3] — 2026-09-21

### Fixed
- **A flat subject no longer comes out doubled because the stitcher assumed you
  turned on the spot.** Two different questions had been collapsed into one:
  *projection* is the surface the panorama is painted onto, and *capture
  geometry* is how the camera moved while the frames were taken — it pivoted, or
  it slid across something flat. Only the first was ever asked. The second was
  assumed to be a pivot, and when that assumption was wrong it did not fail
  loudly: the solver keeps whichever correspondences fit the model it was handed
  and quietly discards the rest, so a page, a wall, or sheet music photographed
  by sliding the camera across it still produced *a* panorama — thin, or ghosted,
  or a frame short — and nothing downstream could tell it apart from a scene that
  simply looked that way. Registration now checks its own work: a solve that
  placed every frame at a sane residual is taken at its word and costs nothing
  extra, and one that did not is re-registered under the other model with the
  better of the two kept.
- **Changing the projection no longer throws away the capture geometry that made
  the stitch work.** Tapping a different projection on the result screen forced
  registration back to "pivot" every time, on the reasoning that the source was a
  pan — true of most sources, and false of exactly the ones it mattered to. A
  flat scan that only came together because the planar model was reached for lost
  it again the moment you compared projections, and the doubled render came back.
  Which surface the result is painted onto is not evidence about how the camera
  moved, and is no longer treated as any.

### Added
- **"How it was shot" on the Stitch tab.** Automatic by default, and it is right
  often enough that most people should never touch it — but an inference is still
  an inference, so **Pivot** and **Flat scan** are there to say it outright. An
  explicit answer is obeyed: the engine does not second-guess it, and the
  projection fallback no longer sweeps through geometries behind it.


## [2.5.1] — 2026-09-01

Maintenance release: refreshed, fully localized App Store screenshots across all eight additional languages, and small under-the-hood refinements.

## [2.3.1] - 2026-08-05

### Added
- **Capture now tells you how still your pivot has to be for the scene in front
  of you.** Drift away from the pivot point turns into parallax the stitcher
  cannot undo, and how much it matters depends entirely on how close the nearest
  subject is: parallax is `focal × drift ÷ distance`, so distance is in the
  denominator. The app had a single fixed warning at 8 cm, which is wrong in both
  directions — at 50 m that is 8.6 px and invisible, so it nagged for nothing; at
  3 m it is **143 px** and ruinous, and it stayed quiet. A field capture that
  drifted about 9 cm against a 3 m retaining wall was ~161 px of misalignment
  that no amount of warping can remove, because the two frames genuinely saw
  different sides of the wall — and nothing on screen said so. ARKit already
  measures scene depth, so the budget is now derived from it: the closest surface
  in view sets the tolerable drift, and it is shown before you drift rather than
  after. It **informs and never blocks** — the shutter is never gated, because a
  1 cm pivot is genuinely hard and being nagged for a whole sweep helps nobody.
  On devices without scene depth the previous fixed limits apply unchanged.

### Changed
- **Adjust now edits at full resolution, whatever the size of the panorama.**
  Applying a correction used to run the chain a stage at a time — rotate, then
  360 reorient, then horizon bend, then straighten/perspective/crop — with each
  stage realising another complete copy of the canvas. Measured end to end that
  came to **16.3 bytes per pixel**: 3788 MB for a 232 MP panorama, on a phone
  with roughly 2 GB to spend. It crashed, and the stop-gap was to quietly edit a
  smaller copy — a 232 MP panorama silently became a 92 MP one, with nothing on
  screen saying so. Every stage is really a closed-form map from an output pixel
  back to the source pixel it reads, so they now compose into a **single**
  lookup, and the result is rendered a band at a time from a memory-mapped
  original. Peak memory is now a constant instead of a fraction of the canvas:
  **0.007 B/px measured on a full 232 MP edit — +1 MB, versus 3788 MB — in 36
  seconds**. Editing at full size is simply the normal case now, at any
  resolution, and the panorama also comes out slightly sharper, because the
  image is resampled once rather than four times. Two side benefits: a 16-bit
  panorama stays 16-bit through an edit instead of being narrowed to 8, and a
  canvas too large for any compressed encoder is written as a streaming BigTIFF
  — keeping every pixel — rather than being shrunk to suit the encoder.
- **If an edit ever can't be done at full size, the app says so.** On the rare
  panorama that has to be decoded whole before it can be edited, or when there
  isn't room on disk for the working copy, Adjust shows a warning **before** you
  commit — with a reminder that the original is untouched and Revert restores it
  — and repeats it on the result screen. Silent quality loss was the actual
  complaint; a smaller image you were told about is a very different thing.
- **Applying an edit shows real progress.** A full-resolution edit of a very
  large panorama takes tens of seconds, and the spinner it used to show for that
  long was indistinguishable from a hang. There is now a progress bar with the
  output dimensions and megapixel count.
- **Big panoramas blend about twice as fast, and run much cooler.** Blending
  visits every source frame once per output tile, and the frame cache is far
  smaller than a single full-resolution frame — so on the 232 MP / 16-frame
  capture above, the same 16 photos were decoded from JPEG **1069 times** across
  227 tiles (a 98% cache miss rate; a cache too small to hold a tile's working
  set has no hit rate at all below full residency). That sustained decoding, not
  the blending itself, is what heated the phone and consumed most of the run.
  Each frame is now decoded and exposure-corrected exactly **once** into scratch
  storage and memory-mapped back for each tile: 1069 decodes -> 16, and the
  compose fell from 14m 48s to 8m 2s (-46%) on that capture. Peak memory dropped
  too — a mapped file's pages are clean and file-backed, so a reload costs one
  texture (~195 MB) instead of a decode buffer, a staging copy and a texture
  (~585 MB): average per-tile peak 1350-1491 MB -> 1016-1206 MB. The panorama is
  byte-for-byte identical either way (asserted against a full decode-per-tile
  stitch). The scratch needs disk (~3.1 GB for that capture), so free space is
  checked first and blending falls back to the previous decode-per-tile
  behaviour when there isn't room, rather than failing; the files live in the
  work directory the stitch already deletes when it finishes.

### Fixed
- **The Mac app can be submitted to the App Store.** Apple rejected build 33 with
  two macOS packaging requirements the Mac target had never had, both inherited
  from a project that grew up as iOS-only:
  `LSApplicationCategoryType` was simply absent (now
  `public.app-category.photography`), and the app icon had no ICNS containing the
  required 512pt@2x image. The second one was not a missing file — it is a change
  in Xcode 26: `actool` now emits a deliberately minimal legacy `.icns` for macOS
  (measured on this project: only 16, 16@2x, 128 and 128@2x, because the icon the
  system actually draws comes from `Assets.car` now), while App Store validation
  still requires 512pt@2x inside the `.icns`. Confirmed to be the tool's behaviour
  rather than a bad manifest by compiling a Mac-only icon set with a distinct file
  per slot in isolation and getting the same four sizes back. The `.icns` is now
  built by `iconutil` and shipped directly, and the Mac artwork is properly inset
  with the platform's rounded-rect grid instead of reusing the full-bleed iOS
  square — which would have sat in the Dock as a hard-edged tile.

- **OpenCV was being compiled unoptimised, and is now built at `-O3`.** Found
  while fixing the cloud build: the vendored OpenCV — which is where
  registration, feature matching and bundle adjustment actually run — was being
  compiled at **`-O0`, with libc++ debug hardening**, in a directory named
  `Release-iphoneos`. CMake's Xcode generator doesn't put optimisation on the
  compiler command line; it parses `-O` out of the CMake flags and renders it as
  an Xcode build setting. OpenCV overwrites the Release flag string and leaves no
  `-O` in it, so there was nothing to parse and the setting defaulted to zero.
  (`-DCMAKE_BUILD_TYPE=Release` can't help — multi-config generators ignore it.)
  The tell was in the configure log all along, looking like a formatting quirk:
  `C++ flags (Release): -fsigned-char`. It went unnoticed because the binary is
  gitignored and the copy on this machine was built by an older toolchain that
  still emitted `-O3`, so local builds stayed fast while every rebuilt or CI-built
  one was slow.

  Two things are worth being precise about. First, it affected the **iOS device
  and simulator slices only** — the macOS slice always compiled at `-O3`, which is
  exactly why nothing caught it: the engine test suite runs on macOS and therefore
  could not see it (its total moved 350.6s → 346.7s, i.e. noise). Second, no
  speed-up has been *measured* on iOS yet; what is verified is that the compiler
  flags are now correct and that the emitted code matches the last known-good
  binary byte-for-byte in size (the same object file: 94,216 B before, 381,360 B
  unoptimised, 94,224 B now). The practical effect on stitch time on a phone still
  wants measuring against a real capture.

- **Xcode Cloud can build the app again** (no user-visible change; this is what
  gates TestFlight). Every cloud build died in the post-clone step while
  compiling the vendored OpenCV, on a message that points at the wrong thing:
  `python: error: Failed to locate 'python'`. Nothing in Pano Owl runs Python.
  OpenCV's **Obj-C binding generator** does, from inside an Xcode Run Script
  phase — and OpenCV chooses that interpreter at CMake *configure* time, falling
  back to the bare string `python` when it can't find one (the configure log says
  so 1000 lines earlier, in one word: `Python (for build): NO`). A dev Mac has
  Homebrew's `python3`, so CMake bakes in an absolute path and the failure never
  reproduces locally; the cloud image has none, so the phase runs bare `python`
  and hits `/usr/bin/python` — the xcode-select stub for a Python 2 that macOS no
  longer ships. The previous fix chased this with a `python`→`python3` symlink,
  which lost anyway because a Run Script phase gets a PATH we don't control. The
  real fix is that we never wanted those Obj-C bindings: CVBridge is C++ and
  includes the OpenCV C++ headers directly, so the module is now excluded
  outright, deleting the only build step that needed Python at all. The
  framework also gets smaller as a result.

- **"Auto-crop edges" now actually crops.** The switch in the stitch sheet (and
  the matching Shortcuts setting) has been on by default and connected to
  nothing: the only code that honoured it was the HDR exposure-fuse path, which
  passes it as *off*. Every panorama the app has produced therefore shipped with
  the empty wedges the warp leaves in the corners of the capture — measured
  across real captures as 80-87% of the canvas actually covered, where public
  benchmark sets read 97-100%. It could not simply be switched on, either: the
  existing crop works on a fully realised image, and these canvases run 100-360
  MP precisely so they are never realised at once. The crop is now computed from
  where the frames really land (the warp maps' own validity on a ~512-cell grid,
  not the per-frame bounding boxes, which cover the very corners the warp leaves
  blank) and applied to the canvas *before* blending, so the tiles outside it are
  never composed and the file is already cropped when it is written. Peak memory
  goes down, not up. Measured on three real captures: 159 MP -> 80 MP with
  coverage 0.71 -> 1.00, 109 MP -> 64 MP with 0.75 -> 1.00, and 209 MP -> 157 MP
  with 0.85 -> 0.99, with the retained pixels correlating 0.996-0.9998 against
  the uncropped compose (mean difference 0.25-0.50 of 255, nothing above 8) —
  i.e. emptiness removed, content untouched. Turning the switch off is a
  byte-for-byte no-op. Equirectangular exports stay honest: the crop moves the
  canvas origin, so the GPano fields keep describing where the band sits on the
  sphere, and a capture that closes a full 360 keeps its full width whenever a
  complete row of pixels exists to keep.
- **Blending no longer runs out of memory on large captures.** A 16-frame,
  48.8 MP-per-frame capture (232 MP canvas) got the phone hot and was then killed
  by jetsam partway through blending. A Metal command buffer retains every
  resource its encoders bind until it *completes*, and each output tile was one
  command buffer — so a tile overlapping 11 source frames pinned 11 full-resolution
  source textures at once (~195 MB each, ~2.1 GB) no matter what the LRU cache
  did. Tiles are now composed in byte-bounded batches that commit and drain
  between groups, so peak memory is flat in overlap count instead of growing with
  it: transient 2121 MB -> 662 MB at 11 overlapping frames, worst peak 3245 MB ->
  1876 MB, for +2.2% compose time. Blend output is bit-identical (asserted at
  1-per-batch, 2-per-batch and unbatched, with deghost both on and off).

## [2.3.0] - 2026-08-03

### Added
- **Stitch quality is now measured, and a bad one is no longer silent.** Every
  panorama carries a `StitchQuality` score computed from the stitch itself (no
  reference image needed): held-out alignment residuals, dense overlap
  agreement, seam step, coverage, and which frames actually made it in. The
  result screen stays completely out of the way for a good panorama and, for a
  poor one, interrupts before saving with plain-language warnings and real
  choices — keep it, shoot it again, or re-stitch without the shots that
  couldn't be placed. Costs ~140 ms on a 14-frame capture.
- **Capture-time camera geometry reaches the engine.** ARKit already knew each
  frame's full rotation, intrinsics and gravity; the engine was handed only a
  unit look-direction and re-derived worse estimates from image features.
  Measured rotations now seed bundle adjustment, and measured gravity levels the
  horizon — `waveCorrect` only takes a 21.7° roll down to 19.3°, gravity takes
  it to 0.00°.
- **`Tools/panocheck`** — a corpus harness that stitches a fixed set of real
  captures, scores each, and fails on a regression against a frozen baseline.
  Emits a scorecard and an HTML contact sheet. See `docs/corpus.md`.

### Fixed
- **Planar (scan) captures composed uncorrelated garbage.** OpenCV's affine
  estimator stows a 2-D affine matrix in the `R` slot, running
  reference→image — the opposite of the rotational convention — and the
  absolute-homography conversion read it as an orthonormal rotation, applying a
  transpose where an inverse was needed. Measured translation came out
  `−339.93 px` where it should have been `+340.01`, drawing the right half of
  every scan to the left of the left half. Reconstruction against the source
  goes from NCC **0.08 → 0.97**. It produced the correct canvas size, which is
  why dimension-only assertions never caught it.
- **Most high-frequency detail was being discarded.** The two-band blender's
  gate (`Σw⁸ > 0.01`) dropped the entire high band wherever coverage weight fell
  below ~0.56 — most of every frame — leaving a 1/8-scale box-filtered low band.
  Replaced with a 5-level Laplacian pyramid: single-source detail RMS 0.120 →
  0.163. Also fixes a genuine tile-seam bug (sources were selected against the
  tile rect while the tile composed a *padded* region, so a frame overlapping
  only the halo was dropped and neighbouring halos disagreed).
- **Every geotagged HEIC carried a second lossy generation.** `injectGPS`
  re-encoded through ImageIO to attach GPS — measured 46.4 dB PSNR against the
  pre-injection pixels. Geotags are now attached losslessly; pixels are
  bit-identical. PNG needed a hand-written `eXIf` chunk, because an
  ImageIO-rewritten PNG can never afterwards accept the XMP chunk that carries
  the GPano 360 metadata.
- **Exposure gains were computed in gamma space and applied in linear light.**
  The compositor now blends in linear light throughout; the gain solve moved to
  linear to match. A rendered exposure ratio of 1.5 was being recovered as
  1.216 (≈ 1.5^(1/2.2)); it now recovers 1.4993.
- Peak memory on a 100 MP export cut roughly in half (Δ1509 → Δ844 MB). The
  whole excess was `CGImageDestinationFinalize` realising the canvas at 16.1
  B/px, reached because the encoder's router used a fabricated cost estimate
  that under-counted the 8-bit path by a third.
- Vignetting is now modelled and removed (scallop amplitude across a pan 0.255 →
  0.013), exposure compensation converges (4 iterations; 1 left 39.5% of a ramp
  uncorrected), and moving objects are owned by one frame as whole regions
  rather than having the seam routed around them.
- Registration: SIFT on pairs the cheap pass found plausible (pairwise residual
  −32% on repetitive texture), lens distortion estimated and removed, and
  ~2 seconds of wasted work per capture removed when the first bundle-adjust
  goes singular and grinds 1000 LM iterations before reporting failure.
- A stitch that placed only one frame of several reported success instead of
  `needMoreImages`; two panoramas from one multi-pano split overwrote each other
  on disk (second-resolution filenames).

## [2.2.0] - 2026-07-13

### Added
- **Pivot-drift coaching during capture:** the rotation-only stitch model
  assumes every frame shares one optical centre, so stance drift between
  frames becomes parallax that shears close-object seams. ARKit tracks the
  camera's world position continuously, so the capture HUD now shows how far
  you've wandered from the pivot anchor with an arrow pointing back; past a
  soft limit (8 cm) it coaches, and past a hard limit (20 cm) auto-capture
  pauses so parallax isn't silently baked in (manual shutter still fires).
  This is distinct from the existing per-frame hold-still bubble, which only
  covers the ~1 s capture pause.
- **Denser capture grid** (pivot overlap 0.5 → 0.62, ~84 → ~126 cells for a
  full sphere): adjacent frames are captured closer in angle, time, and
  stance, so each seam spans less parallax and has more overlap to route
  around what remains — the main lever left on close-object seam quality once
  registration and blending are solid.
- **Content-aware seam finding in the deghost compositor** (completes the
  2.0 hybrid-design plan item): OpenCV DpSeamFinder (COLOR_GRAD) runs on a
  ~1k-px seam canvas and routes blend boundaries AROUND content disagreement;
  a new `apply_seam_ownership` stage (Metal + CPU mirror, parity pinned)
  multiplies each frame's centrality weight by its pre-blurred ownership mask
  before the band split, so parallax-misaligned close objects come from ONE
  frame. Field-verified: the barstool/dining-chair double exposure is gone.

### Changed
- **Capture directions are corroboration, never placement** (design decision):
  the pose-placement fallback is removed — no frame is ever positioned from AR
  data alone. Directions now only reinforce sparse feature edges in the rescue
  pass (relative-angle agreement within 8° attaches at the relaxed threshold;
  contradiction beyond 25° vetoes; absent directions require strong standalone
  consensus) — and drifted AR frames can't fake agreement because relative
  angles need no global alignment. Frames with no usable feature support stay
  out of the stitch. To recover coverage with feature evidence instead,
  unplaced frames are re-detected at 4× ORB density (10k features) and
  re-matched mask-free — field set 2's isolated pair strengthened from
  11 inliers/0.75 conf to 26/1.15 internally, confirming the island truly
  shares only featureless wall with the rest (correctly excluded).

### Fixed
- **Sheared edges at seams (field report 2026-07-12: cabinet/shutter/chair
  edges visibly broken at 100% zoom despite a clean overview):** three-part
  alignment overhaul, validated on the reporting capture with new
  `mesh-residuals` diag telemetry (pre-mesh misalignment measured at
  p50 17 px / p90 51 px on the full canvas — handheld translation the
  rotation-only model cannot represent).
  1. *Mesh solver actually reaches its targets:* data weight λ 2→10, control
     grid 384→192 px, 500 relaxation iterations — constrained nodes previously
     kept only ~⅓ of their correction, so the mesh removed barely half the
     residual even at its own constraint points.
  2. *Seam-line NCC constraints* (`pano_cv_refine_points`): registration
     inliers sit where ORB found texture, rarely where the seam runs. The
     ownership-transition band of every frame pair is now sampled and
     NCC-refined between the reg-scale frames (periodic-texture distinctness
     gate + per-pair median/MAD outlier filter — floor planks and shutter
     louvers alias template matching one period off), and survivors feed the
     mesh as ordinary correspondences exactly where misalignment is visible.
  3. *Seams recut on mesh-corrected geometry* (`pano_cv_find_seams_remap`):
     pass-1 seams saw raw camera warps, where a wall's alignment error and a
     chair's parallax are indistinguishable (~2 px each at seam scale) — so
     seams cut straight through close objects. After the mesh aligns
     everything alignable, the recut sees pure parallax and routes around it:
     the reporting capture's split chair back is whole again, shutters and
     cabinet lines connect across seams. Cost ≈ +6 s on a 90 s, 240 MP stitch.
- **Bundle-adjuster failure no longer silently discards camera geometry**:
  repetitive texture (grids, tiles, windows) aliases ORB into spurious
  low-confidence matches between non-overlapping frames; at the default match
  confidence those contradictory constraints made BundleAdjusterRay's LM solve
  go singular (NaN) and OpenCV reported failure — so perfectly good estimator
  cameras (focal within 1% of truth) were thrown away and rotational captures
  fell back to a stretched planar mosaic. The bridge now retries the
  adjustment trusting only confident (≥ 1.0) edges when they still connect
  every frame, and keeps the estimator's unadjusted cameras as a last resort
  (homography model only — the affine estimator has no real focal).
  Regression test: `AdjusterRetryTests` (the 48px-grid synthetic that
  reproduced it — the failure was input-specific, not an iOS-slice quirk).
- **`PanoResult.projection` reports the projection that actually composed** —
  `.planar` when the projection path fell back — instead of echoing the
  request. The 360° viewer no longer wraps a planar-fallback mosaic onto a
  sphere, and `runtimeSpherical` now genuinely asserts the spherical warp ran
  (it used to "pass" on a 6499×3192 planar composite of 0.9 MP of input).
- **Device OOM on large foreground stitches** (field crash 2026-07-12: 14-frame
  281 MP stitch jetsam-killed mid-compose at 3.3 GB): the Metal compose path
  still built FULL-RES warp maps (~600–800 MB per frame at large footprints),
  so the 200 MB map cache couldn't hold even one and every tile column rebuilt
  them — with OpenCV's transient copy doubling each spike. Metal now uses the
  same 8× subsampled grids the CPU path adopted in `6aaee45` (both compose
  back-ends already upsample grids at slice time, ≤ 0.04 px), cutting resident
  map memory from ~616 MB to ~10 MB and eliminating the rebuild churn.
- **HDR fuse + BigTIFF encoder silently retained the whole canvas:**
  `FileHandle.readData` returns autoreleased NSData, and neither strip loop
  drained a pool — StreamingFuse held layers × canvas (~3 GB for a 3-layer
  100 MP HDR, a guaranteed device OOM) and StreamingTIFF held the full raw
  canvas (~790 MB at 100 MP) despite both being designed to stream. Per-strip
  autorelease pools restore true streaming (HDR memory test: Δ3054 → Δ197 MB).
- **Registration is deterministic again — same frames, same panorama:**
  OpenCV's ORB→FLANN-LSH matcher hashes from the process-global `rand()`
  stream and RANSAC draws from the per-thread `cv::theRNG()`, so the SECOND
  stitch in one app session saw different matches than a fresh launch — QA
  reproduced the same capture registering rotational on launch and then
  falling back to a degenerate 1.5-gigapixel planar composite on the next run.
  Both RNGs are now re-seeded at every matching entry point.
- **Memory-budget tests measure per-test deltas and can't contaminate each
  other:** the suite is serialized behind a process-wide stitch gate (shared
  with the heavy runtime tests), samples footprint as a baseline delta instead
  of the process-lifetime absolute, and carries separately calibrated
  simulator vs device budgets (sim `phys_footprint` barely counts Metal
  memory, so shared numbers misfired both ways).
- **Round 2 of the field-report fixes (2026-07-12):**
  - *Guide transient (shift + late snap-back):* the post-capture re-anchor is
    now a ~2 s settle window that nulls the motion-referenced error every
    frame — ARKit's late relocalization re-snaps are tracked continuously
    instead of corrected once and abandoned.
  - *Capture directions are hints, never requirements:* frames the
    direction-derived match mask leaves unplaced get a second, mask-free
    feature-matching pass — wrong directions can prune nothing that features
    can prove. Rescue attachment thresholds are tiered (healthy matches attach
    at relaxed confidence; sparse 8–11-inlier matches require strong
    consensus) so low-texture overlap no longer silently drops edge frames.
  - *Auto-inscribe corner transparency:* the valid-pixel mask now treats
    anything short of fully opaque as border-filler candidate (border
    connectivity still protects interior dark content), so the rectangle can
    no longer clip into semi-transparent downscale smear at the corners.
  - *Adjust → Done froze for seconds:* the full-resolution corrected render
    now runs off the main actor with a progress indicator.
- **Ghosting/doubling regression in deghosted stitches** (field report, follow-up
  to the build-138 black-hole fix): the interim 1e-4 floor on the steepened
  low-band weight flattened every region below ~32% feather weight into a
  near-even blend, double-exposing parallax-misaligned close objects (chairs,
  table edges). The blend now records the winning frame's own low band in a
  third accumulator: full unfloored pow(w,8) steepness where half-float
  precision holds (collapsed sum > 6.5e-5 ⇔ winner w ≳ 0.30), and the winner's
  single-source low below it — border bands can no longer double-expose at
  all. CPU/GPU branch selection is bit-identical (parity test pins it).
  Verified on the field capture set: ghost chairs eliminated.
- **Capture guide losing its anchor mid-session** (field report: grid shifted
  ~90° after a few captures and stayed wrong). The post-capture re-anchor could
  only correct relocalization jumps under 60° because the AR-only measurement
  couldn't separate tracker jump from real hand pan during the camera-handback
  blind window. CoreMotion — which never pauses — now measures the true pan;
  the remaining difference is purely the tracker's jump and is corrected at
  any size, with a runtime-calibrated sign convention and a conservative
  fallback while uncalibrated. Also keeps the recorded per-frame capture
  directions (used by the pose-placement fallback) consistent across resets.
- **Auto-inscribe crop froze the UI and applied a crop that didn't match the
  preview.** It rendered the full-resolution stitch (200+ MP) through the
  correction chain on the main actor just to measure the valid-pixel mask —
  seconds of freeze — and skipped rotate/reorient, measuring the rectangle in
  the wrong coordinate space whenever a reorientation was set. It now runs the
  exact apply chain (rotate → reorient → bend → geometry) at mask scale:
  instant, and the applied crop is precisely the previewed one.
- **Guided captures no longer lose whole regions to failed feature matching.**
  Frames aimed at low-texture surfaces (bare walls, ceilings) could not be
  feature-matched to the rest of the set, and OpenCV's biggest-component cut
  silently dropped them — including entire internally-well-matched clusters
  whose only link to the core was a weak edge (kitchen set: 8 of 14 frames
  survived). Three layers of repair:
  1. **Island rescue** (CVBridge): all pairwise edges are saved before the
     component cut; dropped frames re-attach iteratively via their best edge
     into the placed set (half-threshold confidence, 12-inlier floor, and a
     footprint-area guard so degenerate homographies can't explode the canvas).
  2. **Capture-pose fallback** (Stitcher): frames with no usable matches at
     all are placed from their AR capture directions — Kabsch-align the solved
     cameras' optical axes to the recorded directions, then synthesize a
     leveled camera per unplaced frame. Ground-truth tests pin recovery to
     <0.5° across an arbitrary direction-frame rotation.
  3. **Trust gate**: the fallback refuses direction data that can't reproduce
     the solved cameras (RMS residual ≥ 6°) — AR drift or mis-mapped
     directions cause a clean skip, never smeared misplacement.
  Photos-library imports (no capture directions) keep feature-only behavior.

## [2.1.2] — 2026-07-11 — (build 138)

Two field-report fixes: captures cancelled with "Moved too much" while the
phone was held perfectly still (build 137), and black holes/cuts through
deghosted stitches (build 138, review submission swapped to include both).

### Fixed
- **Black holes and angular cuts through deghosted stitches.** Two stacked
  bugs in the deghost (reduce-ghosting) blend path. (1) The resolve's
  confidence floor tested the pow(w,8)-collapsed low-band weight sum
  (`> 0.01`), which black-holed every region covered only at feather weight
  w < ~0.56 — i.e. the outer half of any frame without an overlapping
  neighbour — producing large warped-border-shaped black cuts. It now gates
  on the detail winner's RAW coverage weight (the halo ring the floor was
  added for lives in the sub-1% bilinear tail) and normalizes the low band
  at any magnitude. (2) The steepened low weight pow(w,8) itself underflows
  the GPU's rgba16Float accumulators below w ≈ 0.1; it's now floored at
  1e-4 so every covered pixel stays representable (CPU path matches
  exactly — backend parity test still pins them together). Verified on the
  real kitchen capture set: rendered canvas coverage 32.2% → 55.0% with the
  spike/notch artifacts gone; all 85 PanoKit tests pass.
- **Phantom "Moved too much" cancels on a still device.** The hold-still
  monitor double-integrated user acceleration for the whole capture window;
  the few milli-g of accelerometer bias that survive the 8-sample startup
  calibration grow quadratically, fabricating ~4 cm of translation over the
  ~5 s worst case (first capture: lens configure + AF/AE settle + 48 MP /
  ProRAW still + HDR brackets) — past the 3 cm cancel limit with the phone
  rock-still. The integrator (extracted to `DriftIntegrator`, unit-tested) now
  applies a zero-velocity update: while the acceleration envelope says the
  device is motionless, velocity is clamped, position frozen, and the bias
  estimate keeps converging; genuine translation integrates and cancels
  exactly as before. Verified: the old math accumulates 3.82 cm from a
  simulated still device in 5 s; the new math stays at ~0, while a real
  15 cm carry or a slow sway still trips the limit (4 regression tests).

## [2.1.1] — 2026-06-13 — SUBMITTED (build 136)

Stability and reliability maintenance release. No user-facing feature changes —
ships the already-committed warnings-as-errors code cleanup in a fresh binary.

### Changed
- **Warnings treated as errors, all warnings fixed** (commit `88e9ee1`) — four
  Swift sources (`ARCaptureController`, `ARCaptureView`, `CameraController`,
  `StitchView`) updated for closure-`Sendable` correctness and to swap
  iOS-26-deprecated APIs for their current replacements. The build now compiles
  clean with `SWIFT_TREAT_WARNINGS_AS_ERRORS` / `GCC_TREAT_WARNINGS_AS_ERRORS`
  on. No behaviour change.
- App Store "What's New": "Stability and reliability improvements."

## [2.1.0] — 2026-06-12 — RELEASED (build 135, READY_FOR_SALE)

The OS-26 wave: Shortcuts stitching, visionOS-ready 360 export metadata, and a
capture-mode App Store hero scene.

### Fixed (build 136 — test health, no resubmit)
- **HDR exposure-fusion export was upside-down and gamma-boosted** — the fuse
  path (`PanoExporter.export`, used only by `fuseExposures`) wrapped the canvas
  texture in a `CIImage` with no colour space, so Core Image treated the
  sRGB-encoded float samples as linear and re-encoded them to sRGB on write — a
  one-way gamma boost that pushed mid-grey 128 → ~200 and bled chroma. It also
  applied a stray vertical flip, turning the fused panorama upside-down. Tag the
  `CIImage` as sRGB (identity round-trip) and drop the flip. Caught by
  `FuseSanityTests`; verified 128-in → ~148-out, top-stays-top on device-sim.
- **`StitchRuntimeTests` colour & timing expectations corrected** — the
  channel-correctness check asserted an absolute 0.15 saturation margin that the
  pipeline never meets: spatial exposure-gain compensation, the smoothly-feathered
  low blend band, and HEIC chroma subsampling all attenuate absolute colour (a
  0.85 input lands ~0.55). The stitcher was confirmed correct (no BGRA swap, no
  rotate, gradient ordering intact), so the test now checks channel correctness
  STRUCTURALLY (red end redder than blue end, and vice-versa — what a swap can't
  survive). The 90 MP perf guard's 120 s bound sat right at the simulator's noise
  floor (~115–126 s) and flaked; loosened to 240 s (still catches a hot-loop
  regression, which runs to minutes).

### Added
- **Stitch App Intents (Shortcuts)**: `Stitch Panorama` takes image files,
  projection (spherical / cylindrical / planar), an export preset, Reduce
  Ghosting and Auto-Crop — runs the real PanoKit engine long-running with live
  pipeline progress and returns the finished panorama as a file. Plus
  `Get Export Presets` and curated `Get Setting` / `Set Setting` actions
  (stitch defaults only — no secrets). Static App Shortcut; **no**
  `updateAppShortcutParameters()` at launch (it races Spotlight indexing and
  the intents vanish). `Metadata.appintents` verified in the built app with
  all four actions extracted.
- **Curated stitch defaults** (`StitchDefaults`, UserDefaults-backed): default
  projection / deghost / auto-crop / export preset now seed the Stitch tab and
  are the only settings Shortcuts can read or write.
- **Capture-mode screenshot scene** (`-PanoOwlDemo capture`): a deterministic
  stub of the AR capture screen for App Store shots — the "camera feed" is a
  SceneKit rectilinear reprojection into the canonical demo 360, the purple
  alignment dots + snap ring come from the REAL `CapturePlan`/`CaptureGuidance`
  grid (50°×64° FOV, 360° sweep — the live controller's exact plan) projected
  with a matching pinhole model, and one captured frame hangs anchored at its
  sphere orientation (a CPU rectilinear crop of the panorama at that cell).
  Scenes reordered: 01-capture (hero) / 02-viewer / 03-library / 04-stitch.
- **Engine coverage gate** (`Scripts/coverage-check.sh`): PanoKit Sources line
  coverage ratchet (min 63%; measured 63.97%), Phase-B pattern.
- **GPano ImageIO fixture round-trips** (`MetadataFileTests`): HEIC + PNG files
  written, injected, and read back through `CGImageSource` metadata — plus a
  regression test that GPS-then-GPano (the export order) keeps both.

### Fixed (build 133)
- **Background-GPU entitlement restored** — build 132 shipped without
  `com.apple.developer.background-tasks.continued-processing.gpu` because
  enabling the BACKGROUND_GPU_ACCESS capability on the App ID invalidated the
  App Store provisioning profile and the local-ci ASC API key lacked
  cloud-signing permission to regenerate it; background Shortcuts invocations
  fell back to the build-131 foreground hop. Build 133 regenerates the
  profile (new "Pano Owl App Store" profile created via the ASC API), restores
  the entitlement key in `PanoOwl/Resources/PanoOwl.entitlements`, and flips
  `ContinuedStitchRunner.hasGPUEntitlement` back to `true`.

### Added (build 135)
- **CPU compute backend — background Shortcuts stitches now run to
  completion on iPhone** — full CPU port of the out-of-core compositor
  (`CPUCompute` mirrors every Metal composite kernel: homography + warp-map
  feather accumulate, normalize, two-band split/resolve, deghost
  winner-take-all, exposure gain/gain-map), selected per run via
  `StitchOptions.compute` (runtime-only — never persisted). The tile loop,
  LRU caches, IO, raw16/BigTIFF streaming, and encode are SHARED between
  backends, so features can't drift: same unbounded gigapixel canvas, same
  HDR layer fuse, same deghost, no caps. The continued-processing runner
  picks the backend from what the scheduler actually GRANTED: background-GPU
  resource (iPad M3+) → Metal; CPU-only task (every iPhone) → CPU compositor
  — slower, but iOS lets it keep running after the user leaves the app, with
  real progress in the system pill and the panorama delivered to
  Photos + Files + notification. Parity pinned by `CPUBackendTests` (planar,
  spherical warp-map, and deghost outputs match Metal within sampling
  tolerance; identical canvas). Engine "online" no longer requires a Metal
  device (registration is the only hard requirement). Legacy unused Phase-A/B
  compositor paths deleted. PanoKit coverage 72.77% — ratchet raised 63 → 70.

- **Small Shortcuts stitches run FULLY in the background — no app opening at
  all** — with the CPU backend in place, a background invocation of ≤ 6
  photos now stitches inline (CPU) right in the background-launched intent
  process and returns the file to Shortcuts: build 129 only ruled out
  *Metal* there, and CPU image work is exactly what iOS permits. "Open When
  Run" is now only needed for bigger sets (a background intent's runtime
  budget can't fit them — they hop + submit the continued task as before),
  and the refusal message says so.
- **Locking the phone no longer loses the stitch — resumable jobs** —
  device QA round 4 pinned it: memory steady (~450 MB, 3 GB free), pill
  ticking, then `continued task EXPIRED` the moment the device locked. iOS
  expires continued-processing tasks on lock and nothing in the API
  prevents it — so jobs are now persistent and resumable: the manifest
  (`job.json`) is written at materialization, the job directory (inputs +
  manifest) survives expiration/jetsam/app-kill, and the next time Pano
  Owl comes to the foreground an alert offers one-tap **Resume** (fresh
  continued-task submission — legal foregrounded — with pill + owl screen;
  in-app Metal run as fallback) or **Discard** (for deliberate pill
  cancels). The expiration notification now says "Stitch paused — open
  Pano Owl to resume." Also added a progress keepalive: dasd marks a task
  stalled after ~30 s without progress movement (DTS-confirmed), and long
  registration stages legitimately go quiet that long — one unit (of 1000)
  every 20 s keeps the task visibly alive.
- **Background CPU stitch survives past "Blending" — subsampled warp maps +
  per-tile progress** — device QA: the background continued-processing
  stitch died around "Blending 16%" while the same job ran farther
  foregrounded. Two background-specific killers fixed: (1) a full-res warp
  map is ~256 MB for a 32 MP footprint — bigger than the whole map cache, so
  EVERY tile rebuilt every overlapping source's map (a quarter-gigabyte
  allocation churn per tile, fatal under the backgrounded jetsam ceiling).
  CPU runs now build maps at scale/8 — grid point (i,j) is exactly full-res
  pixel (corner+i, corner+j)·8 (same pano angle), values are scale-
  independent source coordinates — ~4 MB per source, all resident, built
  once, bilinearly recovered at slice time (measured ≤ 0.04 px shift) with
  one grid-step of border extrapolation so footprint edges match the
  full-map path. (2) compose progress reported once per tile COLUMN —
  minutes of pill silence on CPU, and the scheduler force-expires tasks
  that look stalled. Progress now reports per tile and per source within a
  tile, and the pill runs on 1000 units so forward motion stays visible
  through a multi-minute blend. Plus: per-tile diag now logs live available
  memory (pins jetsam vs expiration), and the expiration handler logs when
  the system/user stops the task.
- **Shortcuts photos are copied BEFORE the foreground hop** — device QA
  showed intermittent "Could not create sandbox read extension … Operation
  not permitted" on the Shortcuts-staged photos (PhotoData/OutgoingTemp):
  the sandbox grants belong to the invoking execution context and don't
  reliably survive `continueInForeground`. The intent now materializes every
  frame into its job directory FIRST (fileURL copy with security scope,
  data-payload fallback, non-empty validation with a clear per-photo error),
  and every downstream path — continued task, post-hop inline, background
  inline — reuses that one copy instead of re-reading the IntentFiles.
  CPU stitch runs also cap the source/map caches at 150 MB (a backgrounded
  task's jetsam ceiling is far below the foreground number; QA saw a 1.26 GB
  footprint with ~500 MB of caches).
- **Owl progress screen for Shortcuts stitches** — when an intent-initiated
  stitch runs in the foregrounded app (the hop, or a shortcut run with the
  app open), Pano Owl now overlays the owl progress screen (`OwlProgressView`
  + live stage/fraction — the in-app twin of the system pill) over the tabs
  instead of sitting silently on the Library tab. Both intent paths publish
  to the shared `IntentStitchActivity` (continued-processing task + inline
  run); a Hide button tucks the overlay away without touching the stitch,
  and a floating "Stitching N%" chip (bottom-trailing, live percentage)
  brings it back any time.

### Fixed (build 134)
- **Shortcuts stitch works again on device — hop-first routing** — device QA
  on build 133 falsified the build-132 premise: the BGTaskScheduler daemon
  (`dasd`) only accepts a continued-processing submission from the
  FOREGROUNDED app ("Foregrounded apps (…) don't include expected
  identifier"), and sometimes rejects silently — `submit()` returns success
  but the launch handler never fires (Apple forums 807370/801126,
  FB21052216). A Shortcuts run foregrounds *Shortcuts*, so a
  background-launched intent process can never submit directly; on device
  this surfaced as the app hopping forward anyway and the big-job inline run
  dying to the Shortcuts `perform()` timeout, with no pill and no progress.
  Build 134: background invocations hop forward first
  (`continueInForeground`), then follow the foreground split — ≤ 6 photos
  stitch inline and return the file, bigger jobs submit the
  `BGContinuedProcessingTask` from the now-foregrounded app (system progress
  pill, prompt return, delivery to Photos + Files + notification). The
  runner registers on the main queue and arms a 2-second watchdog that
  converts silent daemon rejections into the bounded inline fallback
  (cancelling the zombie request; a late-firing handler retires without
  double-stitching). Submission requests the `.gpu` resource whenever
  `BGTaskScheduler.supportedResources` allows — note that in iOS 26 that is
  **iPad M3+ only** (DTS-confirmed; no iPhone reports background-GPU
  support), so on iPhone the task carries a CPU request and the stitch
  survives as long as the user stays in the app, with a notification if iOS
  expires it. New `IntentStitch` os_log category logs the route decision,
  `supportedResources`, every submission attempt, and watchdog outcomes for
  on-device diagnosis. `ContinuedStitchPolicy` entry routing reworked +
  re-pinned in tests (hop-always for background, watchdog policy).

### Fixed
- **Shortcuts `Stitch Panorama` runs TRULY in the background — no more
  foreground hop (QA build 132)** — build 131 still opened Pano Owl before
  submitting the continued-processing task, on the assumption the submission
  required the foregrounded app. The iOS 26 SDK headers say otherwise:
  `BGContinuedProcessingTaskRequest(identifier:title:subtitle:)` creates the
  request "on behalf of the currently foregrounded app" — the *invoking*
  context (the Shortcuts app the user is touching), not the submitting
  process — so the background-launched intent process may submit directly.
  Background invocations now submit the `BGContinuedProcessingTask`
  (`requiredResources = .gpu` + the
  `com.apple.developer.background-tasks.continued-processing.gpu`
  entitlement keeps Metal running) for EVERY job size — Metal can never run
  inline in a background-launched process (the build-129 failure) — and the
  shortcut finishes instantly without Pano Owl ever opening; the system pill
  tracks real pipeline progress and the panorama lands in Photos + Files +
  a notification. Foreground invocations (run from inside the app) keep the
  build-131 split: ≤ 6 frames inline returning the file, bigger continued.
  The `IntentForegroundGate` hop survives strictly as the fallback when the
  scheduler refuses every submission shape — and the routing/ladder are now
  GPU-aware: a background invocation submits ONLY when the background-GPU
  resource is actually available (device support + entitlement), and a
  background `.gpu` rejection is terminal (hop fallback) instead of
  degrading to a CPU-only task that would die exactly like build 129 inside
  the pill; foreground submissions still tolerate dropping the GPU ask. New
  `ContinuedStitchPolicy.entryRoute` / `fallbackAfterExhaustedSubmission` /
  mode-aware `nextAttempt(canRunWithoutGPU:)` own the decisions — 19
  hermetic policy tests (82 total, coverage 64.81% ≥ 63 gate).
- **Shortcuts `Stitch Panorama`: big jobs hand off to an iOS 26
  continued-processing task (QA build 131)** — build 130's foreground hop
  landed (the app came forward) but an 18 × 12 MP stitch still died with "an
  unknown error": Shortcuts won't wait out a multi-minute `perform()`, and
  the GPU is reclaimed again the moment the user leaves the app. Now, after
  the (unchanged) `IntentForegroundGate` hop, small jobs (≤ 6 frames) stitch
  inline and return the file exactly as before, while bigger jobs submit a
  `BGContinuedProcessingTask` — the system progress pill shows live pipeline
  stages, the new `com.apple.developer.background-tasks.continued-processing.gpu`
  entitlement keeps Metal running after backgrounding, and the intent returns
  *immediately* with a clear dialog instead of an error (output file is now
  optional: nil for handed-off jobs). The finished panorama is delivered to
  the Photos library (the Library tab) plus a durable copy in Files › On My
  iPhone › Pano Owl › Panoramas (`UIFileSharingEnabled`), announced by a
  local notification; expiration cancels cleanly — the job directory is the
  only home of partial output, so nothing corrupt can land in Photos/Files.
  All decisions live in `ContinuedStitchPolicy` (PanoCore, 12 hermetic
  tests): the inline/continued routing threshold, per-job task identifiers
  under the Info.plist wildcard `com.blainemiller.OwlPano.stitch.*`, the
  submission recovery ladder (GPU rejected → drop the GPU resource; busy
  under `.fail` → retry `.queue`; exhausted → bounded inline run, i.e.
  build 130 behavior), and the monotonic, garbage-clamped progress mapping
  (stalled pills get force-expired by the scheduler). `ContinuedStitchRunner`
  is the thin BackgroundTasks/Photos/UserNotifications glue.
- **PanoOwlMac compiles again** (dev-only target; PLATFORMS="ios" in CI, the
  Mac app has never shipped). Two project.yml fixes: macOS deployment target
  raised 14.0 → 15.0 — the App Intents `@Parameter(supportedContentTypes:)`
  init the Shortcuts intents use does not exist on macOS 14 — and the
  `UI/Capture/**` exclude narrowed to the individual capture-UI files so the
  Mac target keeps `PendingCaptureStore.swift` (plain Foundation, read by the
  shared `StitchView`). iOS target untouched.
- **Shortcuts `Stitch Panorama` is now a FOREGROUND intent (QA build 130)** —
  running the shortcut "died after a short while with an unknown error":
  app-target App Intents run in the app process, which Shortcuts launches in
  the *background*, and iOS reclaims GPU work there — the Metal warp/blend
  pipeline never survived a real panorama. Design call: stitching uses Metal
  and cannot run backgrounded, so the invocation must open Pano Owl and run
  the stitch in-app. Implemented with the iOS 26 successor to the deprecated
  `ForegroundContinuableIntent`: `supportedModes = [.background,
  .foreground(.dynamic)]` — parameter validation may start backgrounded, then
  *before any file materialization or engine work* the intent hops forward
  via `continueInForeground` (clear dialog; `needsToContinueInForegroundError`
  when no hop is possible). `perform()` resumes after the hop, so live
  pipeline progress keeps reporting and the finished panorama file is still
  returned on completion — no library-fallback needed. The policy lives in
  `IntentForegroundGate` (PanoCore) — the only sanctioned path from an intent
  into `PanoEngine` — with 5 hermetic `IntentForegroundGateTests`, including
  the background-invocation regression: an invocation without foreground
  capability refuses (requests continuation) and never touches Metal.
- **macOS (D4iPad): SIGSEGV on fast Library↔Stitch tab switching (QA
  build 129)** — a *second*, distinct tab-switch crash (two 06-12 .ips):
  `EXC_BAD_ACCESS` in `objc_release` ←
  `_dispatch_source_handler_dispose` ← `_dispatch_source_cancel_callout`,
  with the main thread blocked in `CMMotionManager` dealloc mid-SwiftUI
  body update. Build 128 gated *starting* CoreMotion, but the managers were
  still *created*: SwiftUI evaluates `@State` default values on every view
  init and discards them, so each tab switch built and released a throwaway
  `ARCaptureController` — and with it a `CMMotionManager`, whose Mac
  virtual-motion shim (`UINSVirtualMotionDevice`) owns dispatch sources
  torn down *asynchronously*; rapid create/release churn raced that
  teardown into a freed handler block. Two-part fix: (1) `MotionGate`
  (PanoCore) is now the only way to obtain a `CMMotionManager` and returns
  **nil on a Mac** — the shim is never instantiated anywhere (AR capture,
  legacy capture, 360 viewer); (2) `ARCaptureController.shared` — the
  capture controller is a process singleton, so view-init churn allocates
  nothing and capture lifecycle teardown can't re-enter. Reproduced the
  128 crash locally with an AX tab-switch driver (dies < 10 rounds, same
  frames); build 129 survives 100 rounds / 200 switches. 5 hermetic
  `MotionGateTests` pin the gate (churn-shaped denial on Mac, creation on
  device).
- **Gyro viewer: level horizon, always (QA build 127)** — panning the 360
  viewer in gyro mode rotated the horizon. The camera was fed CoreMotion's
  raw Euler angles (`pitch − 90°, yaw, roll`), so device roll — and the
  roll/yaw coupling Euler angles develop once the phone isn't perfectly
  upright — tilted the scene. New gravity-referenced, **roll-locked** math
  (`PanoViewer.GyroLook`): the attitude **quaternion** rotates the back-camera
  axis into the Z-vertical reference frame and yaw (pan) + pitch (tilt) are
  read off that vector; roll never enters and the camera's z-euler is pinned
  to 0, so the horizon only moves when the device tilts up/down. At the exact
  poles (look straight up/down) the previous heading is held instead of an
  unstable `atan2` — no gimbal snap at steep pitch. 9 hermetic fixtures
  (`GyroLookTests`): pan/tilt mapping, roll-lock under twist, Euler-formula
  equivalence at zero roll, 89.99° stability, pole fallback, FP clamping.
- **macOS (Designed-for-iPad) crash switching tabs (QA build 127)** — the
  Capture tab's controller started ARKit + CoreMotion on every switch into
  the tab even where world tracking is unsupported; on a Mac, UIKit's
  CoreMotion shim (`UINSVirtualMotionDevice`) over-resumes a dispatch object
  on teardown — `BUG IN CLIENT OF LIBDISPATCH` SIGTRAP (confirmed against the
  06-11 crash report). `ARCaptureController.start()`/`resumeSession()` now
  hard-gate on `ARWorldTrackingConfiguration.isSupported` (nothing starts:
  no session, no AVCapture, no CoreMotion), the 360 viewer never touches
  CoreMotion on Mac (gyro button hidden — there's no real gyro to read), and
  the Capture tab shows a graceful "Capture Isn't Available on Mac" state
  pointing to iPhone/iPad capture + Mac stitch/view/export.
- **visionOS-ready 360 exports** — three metadata bugs:
  - `injectGPano` now uses a lossless metadata-only rewrite
    (`CGImageDestinationCopyImageSource` + merge): no second HEIC encode
    (generation loss) and the export's existing EXIF/properties survive.
  - GPS injection ran AFTER the XMP pass and re-encoded the image, **stripping
    the just-written GPano packet** — geotagged exports lost their 360 tag.
    GPS now runs first (and merges the source properties instead of replacing
    them), GPano last.
  - `PosePitchDegrees` / `PoseRollDegrees` were serialized by the XMP string
    builder but never written by the ImageIO path; the full pose now lands.
- **HDR exposure fusion came out dark**: `normalize_accum`'s 0.01 confidence
  floor (a feather-blend ring fix from build 119) zeroed the fuse's tiny
  quality-product weights (~1e-3/pixel) to black. The fuse now resolves through
  a floorless `normalize_fuse` kernel; the blend path keeps its floor.
  `HDRTests.fuseBrackets` (mean luminance mid-range) passes again.

### Release
- Version 2.0.0 → 2.1.0, build 126 → 127 (both targets).
- Build 127 → 128 (both targets): gyro roll-lock + macOS tab-switch crash
  fixes from QA round 2026-06-os26-wave.

## [2.0.0] — 2026-06-10 — SUBMITTED FOR REVIEW (build 126)

Pano Owl 2.0, the complete Metal/SwiftUI rebuild, was submitted to App Store
review: metadata, Monkr-framed screenshots (no-PII demo mode), review notes,
and build 126 attached with export compliance + the new expanded age-rating
questionnaire declared.

## [2.6.1] — 2026-12-09 — 2.0.0 relaunch

The complete rebuild of Pano Owl on a modern SwiftUI + Metal stack. Shipped in
sequenced milestones; this section accumulates until the 2.0.0 App Store release.

### Step 1 — Foundation
- Migrated the project out of `Archived/` to a top-level repo, **preserving git
  history**, and quarantined the legacy OpenCV/UIKit app under `Legacy/`.
- New **XcodeGen** project (`project.yml`): iOS + iPadOS, Swift 6, strict
  concurrency. Bundle id `com.blainemiller.OwlPano` kept for App Store continuity.
- New platform-agnostic **`PanoKit`** Swift package: `PanoCore`, `PanoStitch`,
  `PanoMetal` (compiled shaders: warp, blend, blur scoring), `PanoVision`,
  `PanoMetadata` (working GPano/GSpherical XMP writer + parser), `PanoCapture`
  (capture-plan + frame-quality model), `PanoViewer`, and a narrow-C-API
  **`CVBridge`** over a lean OpenCV binary (stubbed; recipe in `CVPrebuilt/`).
- SwiftUI app shell with Library / Capture / Stitch / About tabs; the engine
  reports an honest online/offline state.
- **Refreshed app icon** keeping the original owl + panorama-bracket silhouette
  over a modern violet→blue gradient (generated via `Scripts/generate-icon.swift`).
- Local CI (`.local-ci.conf`) and Xcode Cloud (`ci_scripts/ci_post_clone.sh`)
  wired to the `_shared` pipeline. Engine unit tests (GPano round-trip, capture
  grid math, engine state) pass.

### Step 2 — Core stitch (engine online, validated)
- Real stitching pipeline online: **ingest → register → warp → feather-blend →
  compose → export**, with progress reporting per stage.
- **Registration** uses the OpenCV detail pipeline via `CVBridge` (ORB features →
  pairwise matching → biggest-component → per-image image→reference homography by
  chaining matches over a BFS spanning tree). This correctly handles the ~30%
  overlap of real panorama frames — where Apple's Vision image registration
  fails, since it assumes near-complete overlap (kept only as a capture-time
  pre-align helper). Lean `opencv2.xcframework` built reproducibly from
  `CVPrebuilt/` (space-free scratch + `python` shim for modern macOS).
- **Warp + blend in Metal**: homography warp + feathered 16-bit-float
  accumulation + normalize; auto inset-crop on export; 16-bit PNG / HEIF output.
- **Stitch UI**: PhotosPicker multi-select, projection + capture-type pickers,
  live progress, panorama preview, and Save to Photos.
- Engine reports honest online/offline state (online once the OpenCV binary links).
- **Validated end to end**: deterministic self-reconstruction test (split an image
  into two overlapping halves → stitch → recover the original width) passes on
  both the macOS host slice and **on the iOS simulator at runtime**. App builds and
  links for **iOS device (arm64)** — installable on a phone via Xcode.
- Launch arg `-PanoOwlTab <library|capture|stitch|about>` deep-links a tab (for
  screenshots / previews).

### Step 2.5 — Equatorial / equirectangular 360 support
- **True equirectangular projection**: "Spherical (360)" now warps each frame onto
  the sphere using the estimated camera focal + rotation (OpenCV warpers build the
  per-pixel source maps; Metal resamples + feather-blends them) — not the planar
  homography. New C bridge `pano_cv_build_warp_maps` + Metal `warp_maps_accumulate`.
- **Equatorial-band (horizontal 360)**: a horizontal sweep naturally yields a
  partial vertical band; exported with **GPano CroppedArea / FullPano** XMP so web
  viewers, Photos, and Vision Pro place it correctly on the equator instead of
  stretching it to a full sphere. Real XMP injection via ImageIO.
- **Horizon auto-leveling**: registration returns the wave-corrected absolute
  rotation, so the warper levels the horizon onto the equator. (Manual equator
  drag lands with the Step 6 correction UI.)
- Graceful fallback to the planar path when camera geometry can't be estimated.
- Validated end to end: synthetic **rotational-view → equirectangular band**
  reconstruction (+ GPano check) passes on host and on the iOS simulator GPU.

### Step 3 — Out-of-core tiled stitching + partial panoramas
- **Memory-bounded, arbitrarily-large output**: replaced the old "downscale to fit
  device memory" approach with a true out-of-core compositor. Registration runs at
  reduced resolution; each source is warped at **full resolution** one at a time
  into a premultiplied footprint temp file (chunked), then the output is composed
  **tile by tile** into a raw file and **stream-encoded** via a data provider.
  Peak RAM scales with tile/chunk size, NOT panorama resolution — so panoramas can
  exceed device memory. Tile/chunk sizes are tunable per device budget.
- Validated that 96-px tiles compose the **identical** panorama as a single 4096-px
  tile (dimensions + content), on host and on the iOS simulator GPU.
- **Partial panoramas**: a partial arc/band is the normal case — the canvas is just
  the union of what you captured, and equirectangular partials carry GPano
  CroppedArea so viewers place them correctly. Renamed "Spherical (360)" → "Spherical".

### Step 4 — Capture assistant
- **Motion-guided capture**: a live camera screen with a guidance overlay that
  walks you through the frames — a target reticle sized to the active lens' field
  of view, a directional nudge, and **auto-capture when you're on target** (plan
  built from the lens FOV with ~30% overlap, full 360 row).
- **Lens selection** (ultra-wide / wide / telephoto — whatever the device has) so
  you can shoot fine detail with the tele lens.
- **On-device blur rejection**: each frame is scored (variance of Laplacian) against
  a rolling scene baseline; blurry frames are skipped with a re-shoot prompt.
- **GPS + compass heading + altitude** captured for panorama metadata.
- Captured frames feed straight into the engine — capture → stitch → view in 360.
- Guidance + blur logic live in `PanoCapture` (unit-tested); the camera UI is thin.

### Step 6 — Correction, crop & video-to-panorama
- **Correction editor** over any stitched result: **straighten** (level the
  horizon), **drag-the-corners perspective** correction (Pano-Stitcher style), and
  an **adjustable inset crop** (per-edge). Live preview; full-res on apply. The
  geometry is a pure Core Image `PanoCorrection` value type (unit-tested).
- **Video → panorama**: pick a video and Pano Owl extracts clean, well-spaced
  keyframes (oversample → variance-of-Laplacian sharpness → keep the sharpest per
  window), then stitches them like any other frame set.

### Step 5 — In-app 360 viewer + Photos import + metadata
- **GPS + compass heading + altitude** embedded into exports (EXIF GPS dictionary +
  GPano `PoseHeadingDegrees`), plumbed from the capture assistant, so panoramas
  carry their capture location/orientation. Round-trip tested.
- **Immersive 360 viewer**: equirectangular panoramas mapped onto a sphere with
  the camera at the centre (SceneKit), drag or device-motion (gyro) look-around.
  Works for full 360 and partial bands.
- Wired into the **stitch result** ("View in 360") and a **Library → Open
  Panorama** Photos-import path (look around any panorama from your library).
- Launch arg `-PanoOwlDemo 360` opens the viewer on a synthetic equirectangular
  test image (previews / screenshots / no-device verification).

### Engine — HDR fusion + multi-panorama detection
- **HDR / exposure fusion**: merge exposure brackets of one scene into a single
  well-exposed image (Mertens quality measures — well-exposedness × local contrast
  × saturation — in Metal). "Fuse Exposures (HDR)" in Stitch.
- **Multiple panoramas from one set**: opt-in "Detect multiple panoramas" splits a
  mixed import into connected components of the feature-match graph (union-find) and
  stitches each separately, saving them all. (Validated: two disjoint scenes → 2 panos.)

### Step 7 — Ship polish (in progress)
- App Store Connect metadata in-repo (`appstore/en-US/`): name, subtitle, keywords,
  description, promo text, and 2.0 relaunch What's New.
- GitHub Pages landing page (`docs/index.html`).

### Engine — deghosting
- **Deghosting** (on by default): a seam-weight exponent makes each overlap pixel
  come predominantly from its most-central source instead of averaging the
  overlap, so moving objects don't double into ghosts. "Reduce ghosting" toggle.
  (Validated: it changes the overlap composite vs. smooth blending.)

### Native macOS app
- Added a **native macOS target** (multiplatform SwiftUI) reusing the same engine
  and UI — import/stitch/correct/view/save all work on the Mac (camera capture is
  iOS-only). Cross-platform image/representable/cover shims; builds and runs on
  macOS with no iOS regression.

### Step 7 — Screenshots & ship tooling
- **No-PII demo mode** screenshot capture: `.local-screenshots.conf` +
  `Tools/capture_screenshots.sh` drive the simulator with demo launch args
  (`-PanoOwlTab`, `-PanoOwlDemo 360`) and capture the key scenes — no real photos,
  accounts, or location. Starter set committed under `screenshots/`.

### Crash fix 2: sequence the handback (round 23c)
- Round 23b's restore was correct but RACED: it was queued on the capture
  queue while ARKit was resumed immediately on the main thread, so ARKit could
  reconfigure before the restore ran (same crash, build 124). AR now resumes
  only from the stop completion — restore, stop, then ARKit.

### Crash fix: restore ARKit's camera format on handback (round 23b)
- Round 23's per-resume format re-apply left the shared camera on OUR 48 MP
  photo format when ARKit took it back — and ARKit's own reconfigure throws an
  exception on that (crash log: `ARImageSensor → setMaxPhotoDimensions`,
  SIGABRT on the ARKit state queue). The handoff is now symmetric: snapshot
  ARKit's format when we acquire the camera, switch to the 48 MP photo format
  for the still, and RESTORE ARKit's format before handing the camera back.

### THE resolution bug: ARKit resets the shared camera between stills (round 23)
- **Found via the capture log**: the session's FIRST still was a true 8064×6048;
  every later one fell to 4224×2376. The physical camera is SHARED with ARKit,
  which sets its own ~10 MP 16:9 video format whenever it takes the camera back
  between stills — and `resume()` only restarted the session, inheriting ARKit's
  format. The 48 MP format (and ProRAW eligibility) is now re-applied on EVERY
  re-acquire. This was also the real cause of the black divides: 16:9 frames in
  portrait cover ~42° across the screen instead of the ~52° the 4:3 plan
  assumes, so the planned overlap never existed after frame one.
- **Grid re-anchor v3**: the yaw jump is now measured directly — camera forward
  at the instant the still began vs the first relocalized frame after resume
  (the hold-still veto guarantees the user barely moved). Applied immediately
  (one shot, 0.8°–60°), no settle window for a pan to contaminate.

### Real ProRAW (round 22b)
- **ProRAW captures are real 48 MP DNGs now.** The diagnostics log proved 48 MP
  HEIC was already fixed (8064×6048 delivered), but the RAW path produced a
  ~10 MP video-res JPEG misnamed .dng: Apple ProRAW must be requested **with a
  processed companion format** — a RAW-only request silently degrades. Requests
  now pair the ProRAW pixel format with HEVC; the photo delegate collects both
  deliveries and keeps the DNG (it previously completed on whichever photo
  arrived first). Saved extensions now follow the actual container, so a
  ProRAW-unsupported lens falls back to a correctly-named HEIC.

### Viewer height fix, capture diagnostics, decluttered result (round 22)
- **The 360 viewer no longer floats the panorama way overhead**: the GPano
  vertical offset still carried a flip from the retired CIImage export path —
  the out-of-core compositor writes rows top-down, so an aimed-down band was
  being pushed ABOVE the horizon ("tiny action figure in a tube"). The band now
  sits at its true capture elevation.
- **Capture diagnostics**: every saved frame logs its actual delivered
  dimensions + the camera configuration (format, still ceiling, ProRAW state,
  preferred size) to `Documents/capture-diag.log` — pullable off-device, so a
  "frames are 12 MP again" report comes with the exact evidence. The camera
  config is also re-asserted after the session starts (belt & braces).
- **Post-capture grid re-anchor only fires while you're HOLDING**: realigning
  during a pan rotated the grid along with the pan. It now waits for a steady
  hold (and gives up after ~6 s).
- Rotation buttons moved off the Stitch result screen (Adjust already has
  rotate left/right).

### Accurate auto-inscribe (round 21b)
- **Auto-crop finds the true largest black-free rectangle now.** The old mask
  treated every dark pixel as invalid, so shadows / night sky / dark furniture
  punched holes in the coverage and the rectangle dodged real content. Invalid
  is now defined as (transparent or near-black) **connected to the canvas
  border** (flood fill) — interior darkness stays valid. Mask resolution raised
  700→1600 px for tighter edges, with a one-cell conservative inset so no
  sub-pixel black fringe survives at full resolution. Still instant (linear
  flood + the exact stack-based maximal-rectangle solve).

### Partial-360 placement, border ring fix, one Save button (round 21)
- **Partial panoramas now occupy only their real slice of the 360 sphere** in
  the in-app viewer: the result's GPano CroppedArea metadata is read and the
  band is placed onto a black full-sphere canvas at the correct offsets instead
  of being stretched around the whole sphere. The streaming **BigTIFF now
  carries the GPano XMP too** (as a TIFF tag written during the stream — it
  can't be metadata-rewritten afterwards without realizing the whole canvas).
- **Fixed the stray 1-px ring floating ~30 px outside the stitch edge**: pixels
  where the blend's feather tail was nearly zero got amplified by the
  normalize division (rgb ÷ ~1e-6). All resolve shaders now apply a 1%
  confidence floor — fringe pixels become transparent instead of a bright ring.
- **One Save button for captured frames**: the share sheet already covers
  Files, Photos ("Save Images"), and AirDrop — the separate "Save to Photos"
  button is gone and "Save frames to Files…" is now just "Save".

### The real 48 MP/ProRAW fix + grid stability (round 20)
- **Frames were ~12 MP no matter the setting — root cause: deferred photo
  delivery.** The photo output's modern default delivers an immediate ~12 MP
  PROXY (the full-resolution render arrives later via a callback the app didn't
  use), so every "48 MP" frame saved proxy pixels. Deferred delivery is now
  disabled — the delivered photo IS the full-resolution one. (Stills are not
  captured from the AR view; ARKit pauses and the real camera takes the shot —
  the proxy was what made it look that way.)
- **ProRAW actually engages now**: it was being enabled before the 48 MP format
  was selected, when the output still reported it unsupported, so the DNG toggle
  silently produced HEIC. It's enabled after the format switch (and re-applied
  on lens changes), followed by the dimension assignment.
- **Grid no longer shifts after each capture**: resuming ARKit after the still
  could land with a small yaw jump, sliding the whole grid left/right (and
  leaving some targets unreachable). Since the hold-still veto guarantees the
  user is still aimed at the captured cell, the anchor frame now re-aligns its
  azimuth to close any 1.5–35° gap once tracking settles (~8 frames).
- **Dots project through the LIVE orientation**: projections used the
  orientation frozen at capture start, so rotating the phone mid-session offset
  every dot — the white ring could sit beside a target yet "never reach" it.
  The plan stays frozen; the screen mapping (and the level/drift bubble) now
  follow the current orientation.

### Landscape level + bubble axes (round 19b)
- **The roll level works in landscape now**: both landscape formulas had the
  gravity x-sign flipped, putting the "level" point at ±180° — the bar swung
  wildly instead of sitting flat. Level is level in all four orientations.
- The drift bubble's dot now maps the phone's motion through the CAPTURE
  orientation's screen axes (it was portrait-mapped, so landscape motion moved
  the dot 90° off).

### ProRAW capture (round 19)
- **ProRAW (DNG) capture toggle** in capture settings: frames save as true
  sensor-data DNGs (~75 MB per 48 MP frame, x3 with HDR) instead of HEIC, with
  full EXIF — kept with the session, exportable to Files/Photos, and stitchable
  (the pipeline decodes DNG via ImageIO). Falls back to HEIC silently on lenses
  without ProRAW. Works with the sequential HDR bracket (3 DNGs per cell).
- Blur gate now decodes a downsampled thumbnail instead of the full frame — a
  full 48 MP DNG develop would stall the capture pause for seconds (and HEIC
  checks get faster too).

### Full-res HDR shots, planar stays planar, free captures, spacing fix (round 18)
- **HDR frames were coming out 4224×2376 (10 MP, 16:9)** no matter the chosen
  resolution: `AVCapturePhotoBracketSettings` silently caps bracketed captures at
  the format's VIDEO resolution. HDR now takes **sequential full-resolution
  stills** (one per exposure, stepping `exposureTargetBias`, AE settle between
  shots) — true 24/48 MP 4:3 frames with full EXIF, dark→bright. The hold-still
  veto covers the whole sequence. With "Lock focus & exposure" on, HDR locks
  focus + white balance but keeps exposure AUTO (the bias is an AE offset).
- **A planar capture can no longer come back as a cylindrical render**: when the
  planar projection fails to register, the fallback now only retries the
  registration model (planar projection, rotational camera model) — never
  cylindrical/spherical.
- **Manual off-grid captures are no longer mis-filed onto a neighbouring purple
  target.** The shutter snaps to the aimed cell only when its ring is near the
  crosshair (<80 pt); otherwise the frame is recorded as a FREE capture at the
  phone's actual direction (synthetic cell id — the grid frontier is unaffected).
- **Planar grid spacing fixed**: spacing came from the long-axis (~67°) FOV, so a
  portrait capture (~50° across the screen) — and worse, the 16:9 HDR frames —
  barely overlapped and failed to stitch. Spacing now uses the SHORT-axis FOV,
  which fits the saved 4:3 stills in any orientation.
- Redoing a frame also deletes its bracket files.

### Drift bias calibration + start-frame recapture (round 17b)
- **Planar drift bubble no longer "shoots left."** Double-integrating even a
  constant few-milli-g accelerometer bias runs away quadratically — and the
  pitched-down planar pose put that bias on the x-axis. The first ~0.13 s of
  each capture window now calibrates the bias (inside the settle delay, before
  the still fires) and integration uses bias-subtracted acceleration with a
  firmer velocity decay.
- **A movement-discard of the START frame re-arms the shutter.** Cancelling the
  first frame left `started = true` with zero captures — an empty frontier the
  shutter had no target in, so only Reset recovered. It now reverts to the
  pre-start state: tap the shutter to re-anchor and begin again.

### HDR rework — stitch the raw brackets, fuse at the end (round 17)
- **HDR no longer pre-fuses each cell** (that produced over-exposed, upside-down,
  EXIF-stripped ~12 MP frames whose missing focal prior wrecked registration —
  the doubled hallway/ceiling and dropped frames). Instead the RAW bracket
  frames are kept per cell; the stitcher registers on the 0 EV layer, composes
  **every exposure layer with the same geometry**, then streaming-fuses the
  layer canvases (Mertens well-exposedness weights, strip-by-strip, peak ≈ a few
  strips) into a **16-bit** output — BigTIFF when it's too large to encode in
  RAM. Full bit depth and full EXIF preserved end-to-end.
- **Brackets now capture at the selected resolution** (24/48 MP): bracket
  settings get `maxPhotoDimensions` like single captures do (they defaulted to
  ~12 MP regardless of the picker).
- **Mode switch, again, for real**: the CoreMotion handler was writing `roll`
  at 60 Hz all the time (raised from 30 Hz for the drift bubble) — another
  always-on Observation churn re-rendering the Settings sheet. `roll` now only
  updates while the hold-still overlay is actually visible.
- Interrupted-capture recovery keeps HDR: bracket filenames persist in the
  manifest and the resume card stitches with the layers.

### Hold-still movement bubble + auto-discard (round 16)
- **The capture pause now shows movement through space, not just tilt.** ARKit is
  paused while the high-res still is taken, so the phone's translation is
  integrated live from CoreMotion user-acceleration and rendered as a drift dot
  inside a threshold ring (plus the tilt readout and the roll level) — you can
  see exactly how far you've moved.
- **Moving past the limit (≈3 cm or 5°) discards the frame** instead of saving a
  smeared capture: the app bounces straight back to AR, the cell stays on the
  frontier, and it recaptures when you re-aim (auto-capture or manual shutter).
  Haptic + status message on discard. The veto window runs shutter→photo-in-hand
  only, so moving during the HDR fuse stage is harmless.

### All-direction planar, planar Rig Guide, HDR brackets & 24 MP (round 15)
- **Planar mode anchors on surfaces in all 6 directions.** It relied on an ARKit
  plane raycast, which never detects ceilings and is unreliable on plain walls —
  effectively floor-only. Now it falls back to the LiDAR depth at the screen
  centre (plane ⟂ the view ray), then a fixed distance, so walls, floor, and
  ceiling all work.
- **Rig Guide gains a Planar style** (Pivot / Planar picker in its settings):
  slide the rig along a flat surface — artwork repro, façades — with cells spaced
  from the *external* lens FOV at the anchored distance and your configured
  overlap. Check-off flow unchanged (the phone still takes no photos).
- **HDR bracket capture** for Pivot / Planar: Off / 3-stop (±1.5 EV) / 5-stop
  (±2.5 EV). Each cell takes a 3-shot exposure bracket and fuses it on-device
  into one well-exposed frame before stitching; falls back to the 0 EV frame if
  the fuse fails.
- **24 MP is now offered on devices that support it** (e.g. iPhone 17 Pro Max):
  the resolution list unioned across ALL camera formats instead of only the
  48 MP format (which omits 5712×4284), and capture switches to a format that
  actually supports the chosen size.

### Canvas sanity, abort placement & responsive mode switch (round 14)
- **No more absurd over-sized canvases** (e.g. 2100 MP from 19×48 MP frames): a
  panorama can't hold more real detail than its inputs supplied, so the spherical/
  cylindrical canvas is now rescaled to ≈ the total input pixels (×1.25 bounding-box
  slack) when the bundle adjuster's focal drifts high. Genuine gigapixel captures
  (enough frames × resolution to earn it) are unaffected.
- **Abort moved to the top-trailing corner** of the stitching screen, and the owl /
  progress / caption now flow in a stack — nothing overlaps in landscape anymore.
- **Mode switch really fixed this time**: the AR frame handler was mutating
  observable state at 60 Hz (Observation notifies even on unchanged values), so the
  whole view tree — including the Settings sheet — re-rendered every frame and ate
  the Picker's taps. The handler now goes quiet while the sheet is open, and idle
  per-frame writes only happen on change.

### Gigapixel streaming, device-crash fix & capture UX (round 13)
- **Fixed the deterministic stitch crash on device** (`Index out of range` at the
  start of compositing): the projection warp indexed each frame's warp-map by the
  *footprint* rectangle (from `warpRoi`) instead of the map's own rectangle (from
  `buildMaps`) — they differ for spherical warps, so wide rows ran off the end of
  the array. Each map is now indexed by its own `(cornerX, cornerY, w, h)`.
- **No resolution cap on iOS — gigapixel stitches stream to disk.** A hand-written
  streaming **BigTIFF** encoder writes the canvas strip-by-strip straight from the
  raw 16-bit scratch file (peak ≈ one ~4 MB strip), so the final encode no longer
  has to realize the whole image in RAM. Verified in a Simulator memory harness:
  an 80 MP+ kitchen stitch peaks ~600 MB and the BigTIFF reads back in ImageIO.
- **Abort Stitch now takes effect promptly.** Cancellation is polled between every
  pipeline stage, per compositor tile, and per streamed BigTIFF strip; a user
  abort during the projection compose no longer gets swallowed and silently
  re-run as a planar mosaic.
- **Capture-mode switching (Pivot / Planar / Rig Guide) flips on the first tap.**
  The segmented Picker's heavy reset (disk I/O + plan teardown) was running inline
  in the binding setter and starving the selection commit; the mode now commits
  synchronously and the reset is deferred off the touch path.
- **Resolution label shows the marketed figure** — 48 MP, not 49 (8064×6048 =
  48.77 MP now floors to match how Apple labels the sensor; 12 / 24 MP likewise).

### Editor rotate + camera declutter (round 12)
- **Rotate the whole panorama** (90° left/right, 180°) right in Adjust — fixes an
  upside-down or sideways result. Plus **every edit mode now has its own Reset**
  (Straighten gained one).
- **Reorient is responsive**: it renders a tiny preview while you drag a slider and
  the full-res preview on release, so it no longer chugs.
- **Capture screen decluttered**: the viewfinder now shows only the essentials —
  Reset · Settings · big Shutter · Stitch (with count). Lens, auto-capture, exposure
  lock, and HDR moved into a **Settings sheet** (gear). Exposure/focus stay locked
  from the first frame.
- **Dropped the Level Row / Sphere requirement** — just capture and tap Stitch
  whenever you want; a full 360 is never required.

### Reorient flip, 360 viewer, video crash & freeze (round 11)
- **360 Reorient no longer flips the image upside down.** The resampled buffer was
  filled top-down but read back bottom-up (`CGContext.makeImage`), vertically
  mirroring it. Now built via a top-down `CGImage(provider:)` (regression-tested).
- **Reorient sliders are faster**: per-column longitude trig is precomputed and the
  live editor preview is smaller — less CPU per drag.
- **360 viewer fixed**: swipe was inverted in every direction (SceneKit's built-in
  orbit feels backwards from inside a sphere). Camera is now hand-driven with
  "grab-the-world" drag, and the gyro path is rebuilt — both work again.
- **Video-to-pano no longer freezes silently on pick**: the loader shows immediately
  while the system copies the file (which can take seconds).
- **Video stitch crash (memory jetsam) fixed**: the crash log showed the app killed
  as the largest process at ~1.5 GB — 24 video frames hold far more in-memory than a
  photo stitch. Now: fewer keyframes (24→16), bounded per-frame decode (2560 px), and
  the in-memory composite budget is capped by **live available memory**
  (`os_proc_available_memory`) so a big video can't over-commit and get killed.

### Fix the real Save-to-Photos crash + a proper level (round 10)
- **Save to Photos no longer crashes.** The crash report showed an `EXC_BREAKPOINT`
  Swift-concurrency trap: the `PHPhotoLibrary.performChanges` closure was main-actor
  isolated (created in a `@MainActor` model) but Photos runs it on a background queue
  → wrong-executor assertion. Moved the save into a **nonisolated** helper so the
  closure carries no actor. (This — not memory — was what kept killing the app on save.)
- **The capture "level" is now an actual level.** It was using raw device attitude,
  which spins in the pano-holding pose. Now it derives left/right tilt from **gravity**
  (gimbal-free) and shows an iOS-Camera-style indicator: a fixed bar + a true-horizon
  bar that merge and turn green when you're within ~1° of level, with a degrees readout.

### Make 100 MP stitches actually work (round 9)
- **A ~90 MP panorama now stitches on device** (proven by a new on-device test:
  12000×7500, ~47 s, no crash). The blocker was compositor memory, not OpenCV:
  - The in-memory composite budget is now **sized to the device's RAM** (~⅓ of
    physical memory, e.g. ~2.7 GB on an 8 GB iPhone) instead of a fixed 1.5 GB, so a
    100 MP canvas stays in RAM and never spills to disk (no disk-writes jetsam).
  - The final encode is now **zero-copy** — it wraps the existing pixel buffer
    instead of duplicating a multi-hundred-MB array at peak memory.
- Kept OpenCV for registration (Apple has no panorama-stitch API, and Vision's
  registration assumes near-identical frames — useless for 30%-overlap panoramas).

### HDR capture + AR-style review (round 8)
- **HDR bracket capture**: a toggle (when the device supports it) shoots a −2/0/+2 EV
  bracket per frame and fuses it with the engine's exposure-fusion into one well-
  exposed frame, so high-contrast scenes don't blow out.
- **AR-style spatial review + redo**: each captured frame now floats in the camera
  view at its real capture direction (placed by yaw/pitch as you pan, like it's pinned
  around you), each with a **redo** badge — tap it to discard that shot and free the
  spot to re-capture. Frames carry a thumbnail + capture direction; `CaptureGuidance`
  can un-mark a target (unit-tested).

### Capture reliability + 360 reorientation (round 7)
- **Locked exposure/focus capture**: AE, white balance, and focus are now locked at
  capture start (toggle in the capture UI) so every frame matches — the single
  biggest win for reliable stitching.
- **Re-shoot then accept**: a soft/blurry frame is retried a few times, then kept
  anyway so one stubborn spot never blocks you. Status shows "(soft — kept anyway)".
- **Level guidance for non-360 panos**: a spirit-level horizon line snaps green when
  you're within ~1.5° of level, helping you steer a clean horizontal pan. A **Level
  Row / Sphere** shape picker — a level row is a horizontal pano you can finish
  whenever (no full 360 required); Sphere stacks rows for full coverage.
- **360 reorientation editor (NEW, different from the flat tools)**: for
  equirectangular panoramas, an **Adjust → Reorient** tab rotates the *viewing
  sphere* — Spin (set north), Horizon (lift/drop), Level (fix a tilt) — resampling
  the 360 correctly so the seam/zenith/nadir move right. Pure `EquirectReorient`
  (unit-tested); only shown for spherical panos.

### Unlock large / gigapixel panoramas (round 6c)
- **Removed the artificial 8000-px output cap.** The absolute safety cap is now
  32000 px (≈ hundreds of megapixels → gigapixel), and per-frame detail cap raised
  to 12000 px (telephoto).
- **Re-enabled in-memory compositing** (it was wrongly blamed for the slowdown — the
  real cause was a 100 MP canvas hitting *both* paths). Stitches up to the budget
  (~1.5 GB, ≈180 MP) now composite entirely in RAM and write **only the final image**
  — no scratch files, so no disk-writes jetsam. Bigger panoramas fall back to the
  disk-streaming path.
- **Fixed the planar-fallback blow-up at the source**: when camera geometry isn't
  recovered, rotated views warped planarly could explode a tiny input into a 100 MP
  canvas. The planar canvas is now bounded to a generous multiple (24×) of the total
  source area — catching degenerate homographies without limiting real large stitches.
  Synthetic spherical runtime test: 52 s → 9.8 s on device.

### Fix the slow/huge stitch (round 6b)
- **A stitch could balloon to a ~100-megapixel canvas and take ~50 s** (and write
  gigabytes). Root cause: when registration doesn't recover camera geometry, the
  engine falls back to a planar warp, and rotated views warped planarly explode the
  canvas. Both the planar and projection paths now **cap the output canvas to 8000 px
  on the long side** (rebuilding the warp at a reduced scale), and the compositor uses
  larger 2048-px tiles to cut per-tile overhead. The synthetic spherical stitch went
  52 s → 15 s on device; an **on-device perf-guard test** fails if it regresses past 20 s.
- The earlier in-memory compositor path is kept (and equivalence-tested) but gated off
  by default — it was ~50× slower on-device; the canvas cap is what actually prevents
  the disk-writes jetsam.

### Fix disk-writes crash (round 6)
- **The stitch no longer gets killed for excessive disk writes** (iOS "diskWrites"
  jetsam — what looked like the algorithm crashing). The out-of-core compositor wrote
  a per-source footprint temp file *plus* a full raw16 canvas file — multiple GB of
  scratch for a multi-frame pano. It now **composites entirely in RAM and encodes the
  image straight from memory** when the job fits a budget, so only the final PNG/HEIC
  touches disk; it falls back to the disk-streaming path only for jobs too big for RAM.
- Bounded the working resolution (per-frame cap 6000 px; 360 circumference ≤ 8000 px)
  so typical stitches stay inside the in-memory budget.
- Verified the in-memory and disk paths produce identical panoramas (new unit test).

### Viewer + crop (round 5)
- **Zoomable panorama viewer**: results and opened panoramas now show in a viewer
  that aspect-fits the image, then supports **pinch-to-zoom (1–12×), drag-to-pan,
  and double-tap** to toggle — replacing the old scroll-only preview.
- **Auto-inscribe crop**: the Crop tab has an "Auto-inscribe largest area" button
  that finds the **largest solid rectangle of real image data** inside the stitched
  panorama (after straighten/distort/perspective) and sets the crop to it — trimming
  the transparent borders a warp leaves. Algorithm in `InscribedRect` (unit-tested).

### Capture & stitch robustness (round 4)
- **Lens switching now works (0.5× / Tele).** `addInput` checked `canAddInput`
  while the old lens was still attached — which always fails, so switching silently
  kept the wide camera. It now detaches first, then attaches (restoring on failure).
- **Manual shutter button** on the capture screen — always captures the current
  frame against the nearest target, so you're never stuck waiting on auto-capture.
- **Steady-aim auto-capture**: auto-capture now fires only when you're on target
  *and holding still*, with a short cooldown after each shot — stopping the
  rapid-fire that made the reticle jump around. Stronger aim smoothing too.
- **Screen stays awake** while capturing or stitching (no more sleeping mid-stitch).
- **Real owl loading animation**: the progress screen now plays the original Pano
  Owl animated owl (`owl-simple.gif`, bundled as a data set), not the procedural one.
- **Video/photo projection fallback**: a first stitch that can't register now
  automatically retries the other projections (cylindrical → planar → spherical)
  before failing — fixes the spurious "couldn't stitch" on planar pans.

### Capture aiming stability
- **The reticle no longer bounces when you get close to a target.** The aim is now
  wrap-aware low-pass filtered, so the ring tracks your intent instead of raw 30 Hz
  gyro noise, and target selection is hysteretic (`CaptureGuidance.stableTarget`) —
  it holds the current target until it's captured or another is clearly closer,
  instead of flipping between neighbours. Covered by new guidance unit tests.

### On-device automated tests (proof it works on hardware)
- Added an **on-device pixel-correctness test** (`PanoOwlTests`): it stitches a
  red-left/blue-right image on the real GPU, reads the **output pixels back**, and
  asserts the colours land on the right channels and the canvas isn't blank — the
  exact failure mode ("only the blue channel") that passed every host/sim test yet
  was wrong on hardware. Now part of the suite that runs on the iPhone.
- `Tools/run-device-tests.sh`: one command to build + run the device suite against
  a connected iPhone (handles signing + the iCloud-xattr codesign gotcha).
- Loosened the default match threshold (0.65 → 0.5) so handheld video/photo
  overlaps register more readily.
- Verified: all 4 device tests pass on iPhone 17 Pro Max (**TEST SUCCEEDED**).

### Library, Files & owl polish (round 3)
- **Library auto-pulls your panoramas**: with photo access it fetches panorama-
  shaped images (wide aspect or tagged 360) from your library into a grid; tap to
  open.
- **Open from Files**: import a single panorama, several, or a whole **folder** of
  panoramas from the Files app.
- **Edit anything**: panoramas opened from Photos or Files go into the same editor
  (straighten · distort · perspective · crop) and can be saved back to Photos or
  **Files**.
- **Owl-themed progress**: stitching now shows an animated owl whose eyes scan
  inside a sweeping 360° capture ring, instead of a bare bar.

### Correctness + flow (on-device testing, round 2)
- **Fixed the "only the blue channel shows" output**: source frames are now decoded
  into an explicit RGBA8 buffer (CGContext, `premultipliedLast`/`byteOrder32Big`)
  instead of trusting `MTKTextureLoader`'s format inference, which picked a
  swizzled BGRA layout on the iPhone GPU (but not the Mac) → a red/blue swap.
- **Fewer seams**: ghost-reduction is now **off by default** (its winner-take-all
  seam weighting made hard edges; enable it only for moving subjects), and the
  feather blend ramp widened proportional to frame size so exposure differences
  cross-fade instead of leaving a line.
- **Save no longer crashes**: requests add-only Photos authorization before
  writing, and the gigapixel preview fix (round 1) stops the out-of-memory kill.
- **Pick projection & options first, then media** — reordered the Stitch screen so
  settings precede the picker (video processes the moment it's chosen).
- **Change projection after stitching**: a projection switcher on the result
  re-renders the *same* frames (planar ↔ cylindrical ↔ spherical) with no re-import.
- **No 360 viewer for non-360 results**: the sphere viewer is offered only for an
  equirectangular (spherical) panorama, not planar/cylindrical.
- **Editor zoom/pan**: the Adjust preview now supports pinch-to-zoom and drag-to-pan
  (double-tap to reset), starting fit-to-screen.
- **Save to Files**: every result has a Share/Save-to-Files action alongside Photos.

### Device hardening (on-device testing)
- **Camera no longer crashes on init** (real devices): all `AVCaptureSession` work
  moved off the main actor into a dedicated non-isolated `CameraSession` so no
  main-actor code runs on the capture queue (a Swift 6 trap that only fired on
  hardware, never the simulator).
- **4K video → panorama OOM fixed**: the frame extractor now *streams* the timeline
  (≤2 frames in memory at once instead of all ~48 4K candidates), and the
  out-of-core compositor drains Metal textures per tile/chunk via `autoreleasepool`.
- **Blank/“nothing rendered” + crash on Save fixed**: a finished panorama can be
  gigapixel (a 360° pan is ~60 000 px wide). The preview now decodes a **bounded
  downsample** via ImageIO instead of loading the whole file into memory, and Save
  streams the full-resolution file. Genuinely empty results (frames that don’t
  overlap) now **fail with a clear message** instead of silently “succeeding.”
- **New Distort tab** in Adjust: **bend the horizon up or down along a smooth arch**
  with adjustable amplitude and re-centerable peak — for taming or adding the curve
  a wide pano puts on a level horizon.

### Remaining (needs your involvement)
- Monkr framing of the raw screenshots + **App Store Connect upload + submission**
  of the 2.0 build (requires ASC credentials and a signed archive on your account).
- Step 4 — Capture assistant (motion guidance, blur detection, lenses, GPS/heading)
- Step 5 — 360 viewer, Photos I/O, GPano/GSpherical/GPS metadata
- Step 6 — Correction & crop UI + video-to-panorama
- Step 7 — Screenshots/demo mode, docs site, App Store metadata, submission

## [1.2.2] — legacy
- Final release of the original OpenCV/UIKit Pano Owl (planar stitching, optional
  HDR, auto-crop). Preserved under `Legacy/`.
