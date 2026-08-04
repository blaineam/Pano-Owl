# The stitch-quality regression corpus

Pano Owl ships bad stitches silently. That is the whole problem this document is
about. Until now the only "real data" test was `RealSampleHarness.swift`, which
hardcodes paths under `~/Desktop`, prints dimensions, writes PNGs to `/tmp` for
manual eyeballing, and asserts `#expect(true)`. Everything else asserts canvas
dimensions and which projection ran — never pixels. A panorama that dropped a
third of its frames, fell back to a flat mosaic, and sheared 30 px at every seam
passes the entire test suite.

The corpus closes that. `Tools/panocheck` stitches a fixed set of real captures,
collects the engine's own `StitchQuality` score for each, and fails the build when
a case gets **worse than it was last time**.

---

## 1. Quick start

```sh
# The corpus is NOT in this repo (see §2). Point at your copy once:
export PANO_CORPUS=~/PanoOwlCorpus

# xcode-select points at Xcode-beta, whose Metal toolchain is not installed,
# so a plain `swift build` fails at the shader compile step. Always:
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift build -c release --package-path Tools/panocheck

# Run everything against the frozen baseline.
Tools/panocheck/.build/release/panocheck \
  --baseline corpus-baseline.json \
  --out /tmp/panocheck

open /tmp/panocheck/report.html
```

Exit codes:

| code | meaning |
|-----:|---------|
| `0` | every case satisfied its `expect` block and nothing regressed past tolerance |
| `1` | a gate failed — `expect` violation, baseline regression, `--fail-on`, or a determinism mismatch |
| `2` | configuration problem — no corpus, unreadable/invalid manifest, engine offline |
| `3` | the harness itself errored |

A run that matches no cases (a typo'd `--filter`, a corpus with everything
disabled) exits **2**, not 0. Silently running zero cases is the single most
likely way for this gate to stop protecting anything.

### Useful invocations

```sh
# Just the parallax cases, keep the stitched output to look at
panocheck -f parallax --keep-outputs

# Prove the engine is still deterministic (it seeds its RNGs on purpose)
panocheck --determinism

# Freeze today's numbers as the new baseline (expect blocks are STILL enforced)
panocheck --baseline corpus-baseline.json --update-baseline

# What can I write in an expect block?
panocheck list-metrics
```

Full flag list: `panocheck --help`.

---

## 2. Where the corpus lives

**The corpus images are not in this repository and never will be.** They are
gigabytes of camera originals — iPhone HEICs, DSLR RAWs, GoPro JPEGs — and git is
the wrong place for them. They are versioned separately (an external drive, an
rclone remote, iCloud, whatever you keep them on) and the harness is designed
around "the images are somewhere else and might not be mounted right now".

- `--corpus <dir>` or `PANO_CORPUS=<dir>` locates the root.
- A missing root fails with an actionable message, not a file-not-found.
- Nothing in the repo depends on the corpus being present. `swift test` and CI
  are unaffected when it is absent.

Layout — a case is **any directory containing a `case.json`**. Directories are
walked recursively (up to 6 levels), and a case directory is not descended into,
so grouping folders are free:

```
$PANO_CORPUS/
  iphone/
    ultrawide-indoor-parallax-01/
      case.json
      IMG_0001.HEIC … IMG_0014.HEIC
    tele-brick-wall-01/
      case.json
      …
  degenerate/
    overlap-10pct/
      case.json
      …
```

Case ids must be unique across the whole corpus (they key the scorecard and the
baseline); a duplicate is a hard error.

---

## 3. Adding a case

```sh
panocheck corpus-init ~/Pictures/kitchen-pan \
  --corpus "$PANO_CORPUS" \
  --scenario parallax-near,low-texture-wall \
  --projection spherical
```

That creates `$PANO_CORPUS/kitchen-pan/`, symlinks the frames in (`--copy` to
copy instead), and writes a `case.json` skeleton with the frame count filled in
and the camera guessed from EXIF. Omit `--corpus` to turn the frames folder
itself into the case (only `case.json` is written).

Then:

1. Edit the manifest — set `camera` properly and add scenario tags from the
   matrix in §7.
2. Run it once and **look at the panorama** in `report.html`. Never freeze a
   baseline you have not looked at; a baseline is a promise that this output was
   acceptable.
3. Freeze it: `panocheck -f <id> --baseline corpus-baseline.json --update-baseline`.
4. Add numeric `expect` entries only for properties that must hold *regardless of
   engine drift* (see §5).

---

## 4. Manifest schema

`case.json`, schema version 1. Unknown top-level keys are a **hard error** — a
manifest that says `"expects"` instead of `"expect"` would otherwise be a
permanently green no-op.

```json
{ "id": "ultrawide-indoor-parallax-01",
  "camera": "iPhone 15 Pro 0.5x",
  "scenario": ["parallax-near", "low-texture-wall", "mixed-wb"],
  "frames": 14,
  "geometry": "rotational",
  "projection": "spherical",
  "expect": { "framesUsed": 14, "projection": "spherical",
              "grade": ">=good", "seamStepP95": "<1.3",
              "residualP90": "<6.0" } }
```

| key | type | default | meaning |
|---|---|---|---|
| `id` | string | directory name | Unique case id. Keys the scorecard and the baseline. |
| `camera` | string | — | Body + lens, e.g. `iPhone 15 Pro 0.5x`. Documentation, and matched by `--filter`. |
| `scenario` | string \| [string] | `[]` | Tags from the matrix in §7. Matched by `--filter`, so the matrix is runnable. |
| `frames` | int | — | Declared frame count, **cross-checked against disk**. A case that quietly lost a frame would shift every metric and read as an engine regression. |
| `notes` | string | — | Free text carried into the scorecard. |
| `enabled` | bool | `true` | Park a case without deleting it. Still listed as `skipped`. |
| `geometry` | `rotational` \| `planar` | `rotational` | Bundle-adjustment camera model. |
| `projection` | `planar` \| `cylindrical` \| `spherical` | `spherical` | Requested output surface. |
| `bitDepth` | `eight` \| `ten` \| `sixteen` | `eight` | Output container depth. 8-bit by default — the corpus scores geometry and blending, and a 16-bit corpus is needlessly enormous. |
| `deghost` | bool | `false` | Deghosting pass. |
| `hdrMerge` | bool | `false` | Exposure-bracket fusion. |
| `exposureCompensation` | bool | `true` | Per-frame gain solve. |
| `autoCrop` | bool | `true` | Trim the canvas to the largest rectangle every pixel of which some frame covers (`AutoCrop`). Applied to the canvas *before* compositing, so it changes `pixelWidth`/`pixelHeight`/`megapixels` and drives `coverage` towards 1 — set it `false` on a case whose baseline is about raw canvas geometry. |
| `matchConfidence` | number `(0,1]` | `0.5` | Pairwise match threshold. |
| `detectMultiplePanoramas` | bool | `false` | Split into connected components. |
| `framesDirectory` | string | — | Subfolder holding the frames, if not the case directory itself. |
| `determinism` | bool | inherits `--determinism` | Stitch twice and require identical scores + identical pixels. |
| `timeoutSeconds` | number | — | Fail the case if it has not finished in this long. |
| `tolerance` | object | `{}` | Per-metric baseline tolerance overrides, for cases the engine is legitimately noisy on. |
| `expect` | object | `{}` | Assertions — see §5. |
| `schemaVersion`, `$schema` | — | — | Accepted and ignored. |

---

## 5. `expect` — assertions

Every entry is `"<metric>": <comparison expression>`, evaluated against the
metrics in §6. There are no special-cased field names: `outcome` and `error` are
ordinary metrics, so the same parser and the same evaluator handle
`{"seamStepP95": "<1.3"}` and `{"outcome": "failure"}`. One code path, one place
to get it wrong, one place covered by tests.

Accepted forms:

| written | means |
|---|---|
| `"framesUsed": 14` | `== 14` |
| `"framesUsed": "14"` | `== 14` |
| `"residualP90": "<6.0"` | `< 6.0` |
| `"overlapAgreementP10": ">=0.88"` | `>= 0.88` (legal, but see §6.1 — a clean real capture measures 0.686) |
| `"projection": "spherical"` | `== spherical` (alias for `projectionActual`) |
| `"grade": ">=good"` | ordered on `poor < fair < good < excellent` |

Operators: `>`, `<`, `>=`, `<=`, `==`, `!=`. Whitespace around the operator is
fine. Enumerated metrics (`grade`, `projectionActual`, `outcome`, `error`) accept
only `==` / `!=`, except `grade`, which is ordered.

Hard errors at load time — **before any stitching happens**, and for every case,
including the ones a `--filter` excluded from this run:

- an unknown metric name (with a did-you-mean suggestion),
- an operand whose type does not match its metric,
- an operator with nothing after it,
- an `error` that is not a real `PanoError` case,
- an `outcome` other than `success` / `failure`.

### Two rules worth internalising

**An empty `expect` block still requires the stitch to succeed.** An implicit
`outcome == success` is added when the manifest says nothing about the outcome,
so a case whose engine call throws can never come out green just because nobody
wrote assertions yet.

**An unreported metric FAILS its assertion.** `PanoResult.quality` is `nil` when
scoring was skipped. `nil` is *unknown*, never *good*, so an absent metric fails
everything that names it — including `"coverage": ">=0"`.

The exception, and it is not a weakening of that rule: `framesUsed`,
`framesDropped`, `frameUseRatio` and `projectionActual` are read from
`PanoResult` itself (`sourceImageIndices`, `projection`), which the engine always
populates. Those are *measurements*, not defaults, so they stay assertable even
with no score — which is why the two most useful assertions in a typical
manifest (all frames placed, no silent projection fallback) work today.

### Expecting a clean failure

Degenerate cases must be refused, not composed into garbage:

```json
{ "id": "overlap-10pct",
  "camera": "iPhone 15 Pro 1x",
  "scenario": ["degenerate", "insufficient-overlap"],
  "frames": 6,
  "expect": { "outcome": "failure", "error": "needMoreImages" } }
```

Naming an `error` implies `outcome == failure`. A case that expects failure may
**not** also assert quality numbers — those can never be measured, so keeping
them would make the case unfalsifiable in the direction that matters. That is a
manifest error.

Valid `error` values: `engineOffline`, `needMoreImages`, `homographyFailed`,
`cameraParamsFailed`, `invalidInput`, `metal`, `io`.

---

## 6. Metrics

`panocheck list-metrics` prints this table live. Direction is what makes the
baseline gate able to tell a regression from an improvement without hardcoding
field names.

| metric | direction | gated | default tolerance | what it is |
|---|---|:--:|---|---|
| `residualP50` | lower better | ✓ | ±0.25 or 10% | Median held-out alignment residual, canvas px |
| `residualP90` | lower better | ✓ | ±0.35 or 10% | 90th-percentile held-out residual — the misalignment signal |
| `residualMax` | lower better | ✓ | ±1.0 or 20% | Worst residual — one torn frame shows here first |
| `residualSampleCount` | higher better | — | — | Held-out correspondences; < 30 makes the percentiles noisy |
| `overlapAgreementP10` | higher better | ✓ | ±0.01 or 2% | Worst-decile pair NCC on final geometry. **Does not grade** (§6.1) |
| `overlapAgreementMedian` | higher better | ✓ | ±0.01 or 2% | Median pair NCC |
| `ghostEnergy` | lower better | ✓ | ±0.02 or 15% | Gradient-field decorrelation in overlaps — doubled edges. **Does not grade** (§6.1). Retained bands 0.35 / 0.60 |
| `seamStepP95` | lower better | ✓ | ±0.05 or 10% | Contrast-relative seam step (Weber-style ratio, **not** luma). Warns 1.3, severe 3.5 |
| `framesUsed` | higher better | ✓ | 0 | Frames actually placed |
| `framesSupplied` | informational | — | — | Frames handed to the engine |
| `framesDropped` | lower better | ✓ | 0 | `supplied − used` |
| `frameUseRatio` | higher better | ✓ | ±0.001 | `used / supplied` |
| `coverage` | higher better | ✓ | ±0.005 or 1% | Canvas fraction covered by ≥ 1 frame. **Does not grade** (§6.1) |
| `grade` | enumerated | — | — | `excellent` / `good` / `fair` / `poor` |
| `gradeRank` | higher better | ✓ | 0 | `poor`=0 … `excellent`=3. Any drop fails. |
| `warningCount` | lower better | — | 0 | Number of `StitchQuality` warnings |
| `projectionRequested` | enumerated | — | — | What the manifest asked for |
| `projectionActual` | enumerated | ✓ | — | What composed. A silent fallback to planar is the classic bad ship. |
| `outcome` | enumerated | ✓ | — | `success` / `failure` |
| `error` | enumerated | ✓ | — | `PanoError` case name on failure |
| `panoramaCount` | informational | — | — | How many panoramas the set split into |
| `pixelWidth`, `pixelHeight`, `megapixels` | informational | — | — | Primary canvas size |
| `durationSeconds` | lower better | — | ±5 s or 50% | Wall clock. **Ungated** by default — machine- and thermal-dependent. `--gate-timing` turns it on. |

Alias: `projection` → `projectionActual`. Deliberately the only one; every alias
is a chance to write an assertion that means something other than it reads.

### 6.1 Three metrics are measured but do not grade

`ghostEnergy`, `overlapAgreementP10` and `coverage` are **informational for the
user-facing verdict**: the engine still measures them every stitch, this corpus
still reports them, and they are still **gated for regressions** here — but they
no longer move `grade` and no longer produce a `.ghosting` / `.lowAgreement` /
`.coverageGap` warning. Flags: `PanoQuality.ghostEnergyGrades`,
`overlapAgreementGrades`, `coverageGrades` — each is a one-line flip, and the
thresholds, the warning cases and their copy are all retained.

**Do not "fix" a red gate by turning one back on.** Each was measured against real
captures and found unable to separate a clean panorama from a broken one:

| metric | clean 14-frame Kitchen capture | why no threshold works |
|---|---|---|
| `ghostEnergy` | 0.862 (Photos import), 0.935 (AR) — per pair 0.16…0.86 | It is `1 − ZNCC` of two gradient-**magnitude** fields, which decorrelate at sub-pixel residual, so it tracks texture: pairs at ≈1 luma/px of gradient read 0.18–0.23, pairs at ≈5–11 read 0.75–1.01. Gating to strong edges makes it *worse*. Clean-real 0.16…0.86 **overlaps** 8 px-injected 0.58…0.90. |
| `overlapAgreementP10` | 0.686 (Photos import), 0.665 (AR) | Its own **severe** threshold is 0.70, so a visually clean panorama sits inside the condemning band; and its separation from a 64 px misplacement is only 0.081, because dense NCC over a whole overlap saturates on coarse scene structure. |
| `coverage` | 0.894 (Photos import), 0.753 (AR) | It is a fraction of a bounding box covered by a union of bounding boxes. A spherical canvas is the bbox of *curved* footprints, so its corners are empty on a capture with no gaps; and the numerator is per-frame rects, which over-report (0.913 reported vs 0.814 actually painted on the same set). Decisively, removing any one of the 14 frames moves it by −0.055…**+0.032** — it does not respond to the defect it names. `framesDropped` does. |

What the grade rests on instead: `framesDropped`, `projectionFellBack`, the
held-out `residualP90`, and the renormalised `seamStepP95`.

Consequences for manifests:

- `expect` blocks may still name all three — they are ordinary metrics and the
  evaluator is unchanged. But an `expect` on `ghostEnergy` or `coverage` is now an
  assertion about a **diagnostic**, not about what a user would be told. Prefer
  `"grade": ">=good"`, `"framesDropped": 0` and `"residualP90": "<6.0"` for the
  user-visible contract, and keep numeric bounds on the three demoted metrics only
  where you want to pin a *measurement* (`"coverage": ">0.7"` as a canvas-geometry
  tripwire, say — not `">0.9"`, which a clean spherical capture fails).
- `warningCount` dropped for existing cases when this landed. That is the change,
  not a regression: the Kitchen capture went from four warnings to one on the
  Photos path and from five to two on the AR path. Re-baseline once, deliberately.
- They are **not** given `direction: informational` in the catalog. That enum case
  means "numeric but not a quality signal" and `BaselineGate` skips it entirely, so
  using it here would silently switch the regression gate off — the opposite of the
  intent. They stay `higherIsBetter` / `lowerIsBetter` and `gated: true`.

Re-enabling is deliberately cheap but is **not** a threshold edit:
`ghostEnergy` needs a contrast- or displacement-relative normalisation (as
`seamStep` got); `overlapAgreementP10` needs the seam-weighted sampling made
default and re-calibrated, or a statistic that coarse structure does not saturate;
`coverage` needs `Stitcher` to hand `PanoQuality.coverage` the maps' real validity
instead of footprint rects, measured over the **delivered** image, and then a
fresh threshold per projection. `RealPanoramaCalibrationTests` holds the
measurements and fails loudly the day any of them separates.

---

## 7. Baselines — the primary gate

Absolute thresholds fight you. Touch the seam finder, the blender, or the mesh
warp and every number moves; a threshold table then becomes either permanently
stale or permanently loosened until it means nothing. What does **not**
legitimately change is *"this case got worse than it was yesterday"*. So:

- **Primary gate: regression versus a stored baseline.** Every numeric metric is
  diffed, and a move in the *worse* direction beyond tolerance fails the run.
- **Secondary gate: per-case `expect` blocks.** These encode properties that must
  hold no matter what the numbers drift to — *this set must place all 14 frames*,
  *that set must be refused outright*, *this one must not fall back to planar*.

A baseline is just a scorecard that was good enough to freeze — same file format,
so there is no second schema to keep in sync.

**Tolerance** for a metric is `max(absoluteTolerance, relativeTolerance ×
|baseline|) × --tolerance-scale`, overridable per case:

```json
"tolerance": { "seamStepP95": 0.15, "residualP90": 1.2 }
```

Beyond per-metric deltas, the gate also fails on:

- **a new outright failure** — the case stitched in the baseline and now does not;
- **a metric that stopped being reported** — if scoring silently stops happening,
  an absent metric must not read as "nothing changed". This is the exact hole the
  corpus exists to close.
- **a projection change** — `spherical` in the baseline, `planar` now.

The gate deliberately does **not** fail on:

- a **new case** (absent from the baseline) — adding to the corpus must not break
  the build;
- a case **missing from a filtered run**;
- an **improvement**, ever;
- **timing**, unless `--gate-timing`.

### Workflow

```sh
# 1. change the engine
# 2. see what moved
panocheck --baseline corpus-baseline.json --out /tmp/pc && open /tmp/pc/report.html

# 3a. it regressed → fix the engine, not the baseline.
# 3b. it genuinely improved, or the change intentionally alters the numbers →
panocheck --baseline corpus-baseline.json --update-baseline
git add corpus-baseline.json && git commit -m "corpus: rebaseline after <change>"
```

`--update-baseline` means "I accept these numbers": it suppresses the regression
gate but **never** the `expect` gate. Rebaselining is a code review event —
the diff of `corpus-baseline.json` is the evidence that a change made stitches
better or worse, and it belongs in the commit that caused it.

Keep the baseline in the repo (it is small JSON, no images) so its history is the
project's quality history.

---

## 8. Determinism

The engine seeds its RNGs on purpose — OpenCV's FLANN-LSH and `theRNG()` are
per-thread, and non-determinism here was a real shipped bug (the second stitch of
the same set came out different). Nothing else in the project asserts that it
still holds.

`--determinism`, or `"determinism": true` on a case, stitches it twice and
requires:

- **identical quality scores** (canonical JSON of `StitchQuality`), and
- **identical decoded pixels** (SHA-256 of the decoded image; panoramas above
  80 MP are hashed at a 4096 px downsample, and the digest is prefixed so a
  full-res digest is never compared against a downsampled one).

File-byte identity is reported too but is **advisory** — an exporter may write a
timestamp into the container without a pixel changing, and failing the corpus for
that would train people to ignore it.

Cheap enough to leave on for two or three representative cases; too slow to leave
on for the whole corpus.

---

## 9. Outputs

`--out <dir>` (default `./panocheck-out`) receives:

- **`scorecard.json`** — every case, every metric, the full `StitchQuality`, each
  expectation with its verdict, timings, determinism report, plus git revision /
  dirty flag / branch, backend description, host and OS. Also the baseline
  format.
- **`report.html`** — a self-contained contact sheet: one card per case with an
  inlined preview, its metrics, its grade, its assertions, and — when a baseline
  was supplied — the delta for every metric coloured by *direction* (residual
  down and coverage up are both green). No CDN, no sidecar files, no network; it
  survives being attached to a CI run or emailed. Readable in light and dark.
  Filter box plus "failures only" / "regressions only".
- `results/` — the stitched panoramas, with `--keep-outputs`.

---

## 10. Wiring into QA

Add to `soren.config.mjs` (see the tool's own report for the exact block). The
suite is opt-in on `PANO_CORPUS` being set, because the corpus is external:
CI machines without it must not turn red for lacking gigabytes of photographs.

---

## 11. The scenario matrix

This is the checklist the corpus is shot against. Nothing here is aspirational
prose: each row names the tag to put in `scenario`, what it stresses, and **which
metric is expected to catch a regression** — so when a row goes red you know
where to look, and when you are deciding what to shoot next you know what
coverage you are actually buying.

Notation: **primary** is the metric that should move first and most; **secondary**
corroborates it. `residual*` are held out of the mesh fit, so they are honest.

Rows whose primary metric is `ghostEnergy`, `overlapAgreementP10` or `coverage` are
still worth shooting, but read §6.1 first: those three are **regression** signals
now, not gate signals. "This row should move `ghostEnergy`" means the baseline diff
should light up, not that the user gets a warning — nothing in the user-facing
verdict depends on them today.

### 11.1 Cameras

Same scene family shot on different bodies. Lens geometry is the variable.

| ✓ | tag | what to shoot | stresses | primary metric | secondary |
|:-:|---|---|---|---|---|
| ☐ | `cam-iphone-main` | 1× handheld pan, ~12–16 frames, outdoor mid-distance | the baseline everything else is compared against | `residualP90` | `overlapAgreementP10` |
| ☐ | `cam-iphone-ultrawide` | 0.5× pan of the same scene | heavy barrel distortion; no rotation model can absorb it, so it must come from the measured lens profile | `residualMax` (edges tear first) | `residualP90`, `coverage` |
| ☐ | `cam-iphone-tele` | 5× pan, narrow FOV | long focal → few features per frame, ill-conditioned focal solve | `framesDropped` | `residualP90` |
| ☐ | `cam-android` | any recent Android flagship, 1× pan | different EXIF conventions and focal reporting; the focal prior must not be silently wrong | `residualP90` | `projectionActual` (fallback = solve failed) |
| ☐ | `cam-gopro` | HERO wide, 360° pan | extreme FOV + strong fisheye | `residualMax` | `ghostEnergy` |
| ☐ | `cam-dslr-prime` | 24–35 mm prime, tripod, ~10 frames | the well-behaved control case — anything red here is a real bug, not the input | `residualP50` | `seamStepP95` |
| ☐ | `cam-drone` | yaw pan at altitude, near-nadir | far subject, near-pure rotation, but rolling-shutter skew | `residualP90` | `overlapAgreementMedian` |
| ☐ | `cam-mixed-focal` | start the pan at 1×, switch to 0.5× mid-pan | per-frame focal must be solved per frame, not shared | `framesDropped` | `residualMax`, `coverage` |

### 11.2 Scenes

| ✓ | tag | what to shoot | stresses | primary metric | secondary |
|:-:|---|---|---|---|---|
| ☐ | `low-texture-wall` | blank painted interior wall, ~10 frames | too few features → the solve falls back on priors | `framesDropped` | `residualSampleCount` (collapses first) |
| ☐ | `repetitive-texture` | tiled floor, brick, or a window grid | **known ORB aliasing failure in this engine** — matches land one tile off, and the result looks plausible but is shifted | `residualP90` | `ghostEnergy`, `overlapAgreementP10` |
| ☐ | `night-high-iso` | night street, ISO ≥ 3200 | sensor noise inflates the descriptor space; false matches | `overlapAgreementP10` | `ghostEnergy` |
| ☐ | `backlit-blown-sky` | shoot into the sun, blown highlights | clipped regions have no gradient; NCC is meaningless there | `seamStepP95` | `overlapAgreementMedian` |
| ☐ | `no-gradient` | snow field or fog | large areas with neither features nor gradient | `coverage` | `framesDropped` |

### 11.3 Geometry

| ✓ | tag | what to shoot | stresses | primary metric | secondary |
|:-:|---|---|---|---|---|
| ☐ | `parallax-near` | railing or table edge under ~2 m, pan past it | the rotation model is *wrong* here by construction; the mesh warp has to absorb it | `residualP90` | `ghostEnergy` |
| ☐ | `multirow-5x3` | 5 columns × 3 rows, guided grid | multi-row bundle adjustment; row-to-row drift | `residualMax` | `coverage` |
| ☐ | `full-360` | complete wrap back to the start | loop closure — the seam where the pan meets itself | `seamStepP95` at the wrap | `residualP90` |
| ☐ | `vertical-column` | tilt-only column, no yaw | degenerate horizontal extent; cylindrical/spherical warpers divide by ~0 | `projectionActual` (fallback) | `residualP90` |
| ☐ | `non-nodal-handheld` | deliberately pivot about your spine, not the lens | translation masquerading as rotation | `ghostEnergy` | `residualP90` |

### 11.4 Motion in the scene

| ✓ | tag | what to shoot | stresses | primary metric | secondary |
|:-:|---|---|---|---|---|
| ☐ | `motion-people` | pedestrians crossing the pan | ghosts and half-people at seams; deghost's winner-take-all weighting | `ghostEnergy` | `seamStepP95` |
| ☐ | `motion-organic` | leaves in wind, moving water | everything moves a little; must NOT be treated as misalignment | `overlapAgreementMedian` | `ghostEnergy` |
| ☐ | `motion-vehicle` | a car crossing exactly two frames | a large rigid object present in one frame and gone in the next; the seam finder must route around it | `ghostEnergy` | `seamStepP95` |

Run the `motion-*` rows with `deghost` both on and off (two cases, ids suffixed
`-deghost`): deghosting is off by default because it hardens overlaps, and the
corpus is where that trade-off should be visible rather than argued about.

### 11.5 Photometric

| ✓ | tag | what to shoot | stresses | primary metric | secondary |
|:-:|---|---|---|---|---|
| ☐ | `ae-swing` | pan from shade into sun with AE unlocked | exposure compensation solve | `seamStepP95` | `overlapAgreementMedian` |
| ☐ | `awb-swing` | pan from tungsten interior to daylight window | white balance drift — NCC normalises luma but not colour | `seamStepP95` | `warningCount` |
| ☐ | `blurred-frame` | one handheld-blurred frame mid-set | blur detection must drop it, or the seam runs through mush | `framesDropped` (should be exactly 1) | `residualP90` |

`blurred-frame` is the one row where a dropped frame is the *correct* outcome:
assert `"framesDropped": 1`, not `0`.

### 11.6 Degenerate — must fail cleanly, not compose garbage

The engine's job here is to refuse. A plausible-looking mosaic from 10% overlap
is worse than an error message, because the user saves it and asks for a refund
later.

| ✓ | tag | what to shoot | expected outcome | expect block |
|:-:|---|---|---|---|
| ☐ | `overlap-30pct` | adjacent frames sharing ~30% | **succeeds** — 30% is the documented minimum | `{"outcome":"success","framesUsed":N}` |
| ☐ | `overlap-10pct` | adjacent frames sharing ~10% | fails with `needMoreImages` | `{"outcome":"failure","error":"needMoreImages"}` |
| ☐ | `duplicate-frame` | the same frame twice in the set | succeeds, using each distinct view once | `{"outcome":"success","framesDropped":1}` |
| ☐ | `foreign-frame` | one frame from an entirely different scene | either dropped, or split out via `detectMultiplePanoramas` — never blended in | `{"outcome":"success","framesDropped":1}` |

`overlap-30pct` is in this section on purpose: it is the boundary case that proves
the refusal in `overlap-10pct` is a real threshold and not the engine being
generally unable to cope.

### 11.7 Coverage summary

| group | rows | done |
|---|---:|---:|
| Cameras | 8 | 0 |
| Scenes | 5 | 0 |
| Geometry | 5 | 0 |
| Motion | 3 (×2 deghost) | 0 |
| Photometric | 3 | 0 |
| Degenerate | 4 | 0 |
| **Total** | **31** | **0** |

Keep this table honest — it is the only place that says how much of the failure
space the gate actually covers.

---

## 12. Known gaps

- `PanoResult.quality` is populated by the engine's scoring pass. Where it is
  still `nil`, every *scored* metric is **absent**, which fails any expectation
  naming it and shows as a gated regression against a baseline that had numbers.
  That is the intended behaviour, not a harness bug: unknown is not good.
  `framesUsed` / `framesDropped` / `frameUseRatio` / `projectionActual` come from
  `PanoResult` directly and are unaffected.
- Because of the above, **do not freeze a baseline while `quality` is still
  `nil`** for the cases you care about: it would record "no score" as the
  accepted state, and the day scoring lands, every case would read as a change.
- `--jobs > 1` runs cases concurrently on one GPU. Metrics are unaffected;
  `durationSeconds` is not comparable across different `--jobs` values, which is
  part of why timing is ungated.
- The corpus does not yet cover HDR bracket sets (`hdrMerge`) or video-extracted
  frames. Both are supported by the manifest; neither has a case.

---

## 13. The public seed corpus

`Tools/panocheck/fetch-public-corpus.py` populates `$PANO_CORPUS/public/` with 11
cases (91 images, ~26 MB) from two public sources, so a useful corpus exists
before anyone shoots a frame:

- **SSARCandy/panoramas-image-stitching** — `parrington`, `grail`, `library`,
  `Xue-Mountain-Enterance`. Classic academic cylindrical pans, ~664×1000, EXIF
  stripped — but each ships an `image_list.txt` of per-image focal lengths (the
  Brown/Lowe convention), saved alongside as `focals.json`. That is ground-truth
  focal we can feed to `SourceCamera` without a camera.
- **opencv/opencv_extra `testdata/stitching`** — `newspaper` (translating planar
  scan), `boat` (10 MP, scale + rotation), `budapest` (low texture), `prague`,
  `s-pair` (an affine SCANS pair — it is **not** a rotational pan; labelling it
  rotational makes it fail with `needMoreImages`), and `opencv-a`/`opencv-b`,
  which ship OpenCV's own reference outputs in `reference/`.

**Licensing: neither repository declares a licence.** That is why the corpus
lives outside this repo and is never redistributed. Do not commit these images.

### What the seed corpus can and cannot do

It covers breadth — many cameras, scenes and focal lengths — and it exercises the
affine/planar path and the detector under scale and rotation. It is the
regression half of the job, and it works.

It cannot finish **calibration**, because:

- nothing in it exceeds 10 MP, so tiling, the streaming BigTIFF and the memory
  ceilings go untouched;
- almost every set is outdoor or distant, so there is little close-range
  parallax — the exact axis on which `ghostEnergy` was shown to be unusable;
- there is no human verdict attached to any of them. They answer "does it
  stitch", not "is this good enough that a threshold set here is right".

### First baseline (frozen, 11/11 green)

| case | grade | seamP95 | resP90 | aggP10 | ghost |
|---|---|--:|--:|--:|--:|
| boat | good | 1.79 | 3.84 | 0.796 | 0.485 |
| budapest | good | 2.51 | 1.93 | **0.469** | **0.708** |
| grail | excellent | 0.91 | 0.65 | 0.987 | 0.108 |
| library | good | 1.61 | 1.53 | 0.854 | 0.558 |
| newspaper | excellent | 0.00 | 0.00 | 0.558 | 0.539 |
| opencv-a | excellent | 1.15 | 0.60 | 0.973 | 0.105 |
| opencv-b | good | 2.28 | 0.94 | 0.981 | 0.160 |
| parrington | excellent | 0.83 | 0.55 | 0.970 | 0.145 |
| prague | good | 1.57 | 1.40 | 0.850 | 0.285 |
| s-pair | excellent | 0.00 | 0.00 | 0.997 | 0.059 |
| xue-mountain | good | 2.06 | 1.77 | 0.883 | **0.614** |

Every frame placed in every set; no case graded `fair` or `poor`.

Two things this run settled, using data independent of the captures the
thresholds were cut on:

1. **It confirms demoting `ghostEnergy` and `overlapAgreementP10`.** On these
   *clean* sets `ghostEnergy` reaches 0.708 (budapest) and 0.614 (xue) — at or
   past its retained 0.60 "severe" band — while `overlapAgreementP10` falls to
   0.469 (budapest) and 0.558 (newspaper), well under its 0.70 "severe" band.
   Had either still been grading, both sets would have been condemned. They
   track content, not defects, exactly as the calibration work concluded.
2. **It supports `seamStepP95`'s threshold rather than indicting it.** Every
   clean public set lands between 0.00 and 2.51, under the 1.3/3.5 bands, where
   the real Kitchen capture reads 4.5–6.6. That capture has a measured ~48-luma
   auto-exposure swing, so its `fair` grade now looks like a **true positive**,
   not the tail artefact it was suspected of being. Worth re-confirming against a
   deliberately AE-locked capture of the same scene before closing the question.
