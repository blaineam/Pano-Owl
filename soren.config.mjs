// soren.config.mjs — QA suites for Pano Owl.
//
// Run locally:   node ../_shared/soren/soren.mjs run "Pano Owl"
//                node ../_shared/soren/soren.mjs run "Pano Owl" core
//                node ../_shared/soren/soren.mjs doctor "Pano Owl"
//
// Soren (🦉, the QA counterpart to Rocket) lives in _shared/soren and is pluggable
// per project via this file. See _shared/soren/docs/config.md for every field.
//
// SHAPE OF THIS REPO (verified, not assumed):
//   • PanoOwl.xcodeproj targets: PanoOwl (iOS app), PanoOwlMac (macOS app),
//     PanoOwlTests (bundle.unit-test, iOS, hosted by PanoOwl) and PanoOwlMacTests
//     (bundle.unit-test, macOS, hosted by PanoOwlMac — the same platform-agnostic
//     test files). Schemes: PanoKit, PanoOwl, PanoOwlMac; each app scheme's test
//     action carries its platform's bundle.
//   • PanoKit/ is the local SPM engine package (PanoTypes, PanoMetal, PanoVision,
//     PanoMetadata, PanoCapture, PanoViewer, PanoStitch, PanoCore + the CVBridge
//     C++ shim over a vendored lean OpenCV xcframework), with PanoKitTests —
//     226 tests, all green (PanoKit package) as of this sweep.
export default {
  name: 'Pano Owl',
  // GitHub's Macs run the same suites (.github/pipeline.json); `soren pull` brings the results to the QA page.
  github: { repo: 'blaineam/Pano-Owl', workflow: 'pipeline.yml' },
  suites: {
    // Store screenshots through Hank (iPhone, English): Hank boots/queues the simulator, pins the status bar, and rejects
    // leaked status bars, unsettled frames and blank frames. Any failed frame fails the suite.
    screenshots: { type: 'cmd', cmd: 'Tools/capture_screenshots_hank.sh', env: { CAP_DEVICES: 'iphone-6.9', CAP_LOCALES: '', HANK_SHOTS_OUT: 'soren-artifacts/hank-shots', KERN_SHOTS_OUT: 'soren-artifacts/hank-shots', SHOTS_DIR: 'soren-artifacts/hank-shots' }, description: 'Hank-driven iPhone store screenshots with capture guards', tags: ['screenshots'] },
    'screenshots-duo': { type: 'cmd', cmd: 'Tools/capture_duo_hank.sh', env: { CAP_LOCALES: '', HANK_SHOTS_OUT: 'soren-artifacts/hank-shots-duo', KERN_SHOTS_OUT: 'soren-artifacts/hank-shots-duo', HANK_DUO_OUT: 'soren-artifacts/hank-shots-duo' }, description: 'iPhone Duo cover + inner panels; Hank folds and unfolds the simulator', tags: ['duo'] },
    // ── The stitching engine. Registration, bundle adjustment, CPU-vs-Metal
    //    backend equivalence, out-of-core tiling, deghosting, GPano metadata.
    //    These DO exercise Metal on the Mac's own GPU under `swift test`.
    //
    //    Raw `cmd` because Soren has no SPM runner type. Requires
    //    PanoKit/Vendor/opencv2.xcframework — it is gitignored and rebuilt by
    //    CVPrebuilt/build-opencv-xcframework.sh; if this suite fails to link,
    //    run that script first rather than assuming a code regression.
    //
    //    Expect noisy `Can't save OpenCL binary into cache` warnings from OpenCV
    //    on macOS; they are benign (a /tmp cache write), not failures.
    //    --no-parallel is REQUIRED, not a preference. A dozen suites here measure
    //    `phys_footprint` (per-tile residency, auto-crop, streaming fuse, the
    //    out-of-core edit), and that counter is per-PROCESS while Swift Testing runs
    //    suites concurrently — so a neighbour composing a multi-megapixel canvas
    //    lands inside another test's measurement window. In parallel these failed
    //    roughly one run in three, at 2.0004 B/px against a 2.0 bound or 37.9 MB
    //    against 28.8, i.e. on somebody else's allocation. `withMemoryGate`
    //    serialises the memory suites against EACH OTHER but cannot restrain the
    //    ungated ones.
    //
    //    Tuning each estimator around the noise was tried and is a trap: switching
    //    per-tile transient to a median silently disabled the control in
    //    TileResidencyTests, because the O(hits) defect lives in the tail. Serial
    //    execution fixes the cause. Cost is ~343s vs ~190s, which is the right trade
    //    for a regression suite that must be believed.
    core: {
      type: 'cmd',
      cmd: 'swift',
      args: ['test', '--package-path', 'PanoKit', '--no-parallel'],
      description: 'PanoKit engine tests (registration, CPU/Metal parity, tiling, deghost, metadata, memory budgets)',
      tags: ['regression'],
    },

    // ── iOS app + PanoOwlTests. This is a REAL test action: PanoOwlTests is a
    //    unit-test bundle hosted by the PanoOwl app target (DriftIntegrator,
    //    FuseSanity, MemoryBudget, StitchRuntime). It is deliberately in the APP
    //    target and not the package: the GPU/runtime tests need the app host on a
    //    simulator, and running them per-function with `-only-testing` has
    //    previously produced vacuously green runs — always run the whole bundle.
    //
    //    Also carries the app-level coverage: PendingCaptureStore crash recovery
    //    (incl. pre-2.3 manifest decode), Shortcuts job durability
    //    (ContinuedStitchRunner, iOS-only), App Intents + StitchDefaults, the
    //    StitchModel workflow, 360° placement, the edit model, capture settings.
    //
    //    Destination pins the OS: two runtimes (26.5 and 27.0) are installed, and a
    //    bare name matched both — ambiguous, and liable to boot a second simulator.
    //
    //    The PanoOwl scheme's test action also carries PanoOwlUITests (below), so this
    //    suite pins the unit bundle. A BUNDLE-level `-only-testing` is safe — it is the
    //    per-FUNCTION form that silently runs nothing under Swift Testing.
    ios: {
      buildGroup: 'ios',   // one compile shared by ios, ui, ui-ipad, all-iphone (same scheme, platform, signing)
      type: 'xcodebuild-test',
      project: 'PanoOwl.xcodeproj',
      scheme: 'PanoOwl',
      xcodegen: true,
      destination: 'platform=iOS Simulator,name=iPhone 17 Pro,OS=27.0',
      extraArgs: ['-only-testing:PanoOwlTests'],
      // Measured 55.3% (unit bundle alone: the AR capture views and Stitch/Library SwiftUI
      // screens are reached only by the XCUITest suites). The macOS app-hosted bundle
      // below measures the same shared logic without those iOS-only files.
      coverageFloor: 55,
      description: 'iOS simulator tests (PanoOwl scheme → PanoOwlTests)',
      tags: ['regression'],
    },

    // ── UI tests (XCUITest), iPhone and iPad: PanoOwlUITests, same bundle on both idioms.
    //    The app runs with the DEBUG-only `-UITestMode` launch argument
    //    (PanoOwl/Sources/App/UITestMode.swift): scratch storage per launch, volatile
    //    defaults, a generated fake photo library, Photos writes recorded instead of made,
    //    and "From Files" fed generated overlapping frames that the REAL engine stitches
    //    (so the result/re-project/deghost/adjust/revert tests are end-to-end). Scenarios
    //    seed the quality gate, the interrupted-capture and Shortcuts-job recoveries, the
    //    Shortcuts overlay, and the Capture tab's live overlay + settings on a simulator
    //    that has no ARKit (`capture-controls`; the AR session itself never starts).
    //
    //    Serial (`-parallel-testing-enabled NO`): one simulator, one app at a time.
    //    DEDICATED simulators, booted by the suite and shut down after: on the shared
    //    "iPhone 17 Pro" other projects' UI suites launch their apps mid-run and steal the
    //    foreground. Create them once with
    //      xcrun simctl create "Pano Owl UI iPhone 17 Pro" "iPhone 17 Pro" com.apple.CoreSimulator.SimRuntime.iOS-27-0
    //      xcrun simctl create "Pano Owl UI iPad Pro 13-inch (M5)" "iPad Pro 13-inch (M5)" com.apple.CoreSimulator.SimRuntime.iOS-27-0
    ui: {
      buildGroup: 'ios',   // one compile shared by ios, ui, ui-ipad, all-iphone (same scheme, platform, signing)
      type: 'xcodebuild-test',
      project: 'PanoOwl.xcodeproj',
      scheme: 'PanoOwl',
      xcodegen: true,
      destination: 'platform=iOS Simulator,name=Pano Owl UI iPhone 17 Pro,OS=27.0',
      shutdownSimulator: true,
      extraArgs: ['-only-testing:PanoOwlUITests', '-parallel-testing-enabled', 'NO'],
      description: 'iPhone UI tests (XCUITest, -UITestMode): every tab, the workbench, Adjust, 360 viewer, real stitches, quality gate, capture overlay + settings',
      tags: ['regression', 'ui'],
    },
    'ui-ipad': {
      buildGroup: 'ios',   // one compile shared by ios, ui, ui-ipad, all-iphone (same scheme, platform, signing)
      type: 'xcodebuild-test',
      project: 'PanoOwl.xcodeproj',
      scheme: 'PanoOwl',
      xcodegen: true,
      destination: 'platform=iOS Simulator,name=Pano Owl UI iPad Pro 13-inch (M5),OS=27.0',
      shutdownSimulator: true,
      extraArgs: ['-only-testing:PanoOwlUITests', '-parallel-testing-enabled', 'NO'],
      description: 'iPad UI tests (the same XCUITest bundle on iPadOS)',
      tags: ['regression', 'ui'],
    },

    // ── Merged coverage: unit + UI bundles in ONE xcresult, so the lines figure is the
    //    app's real reach (the UI suites cover the views and flows the unit bundle can't,
    //    and the unit bundle covers the logic the UI can't reach). Slow — the sum of `ios`
    //    and `ui` — so it is a measurement, not a release gate.
    'all-iphone': {
      buildGroup: 'ios',   // one compile shared by ios, ui, ui-ipad, all-iphone (same scheme, platform, signing)
      type: 'xcodebuild-test',
      project: 'PanoOwl.xcodeproj',
      scheme: 'PanoOwl',
      xcodegen: true,
      destination: 'platform=iOS Simulator,name=Pano Owl UI iPhone 17 Pro,OS=27.0',
      shutdownSimulator: true,
      extraArgs: ['-parallel-testing-enabled', 'NO'],
      description: 'Coverage: PanoOwlTests + PanoOwlUITests together on iPhone (merged lines figure)',
      // 'manual' keeps it out of Hopps' automatic QA: ios + ui already run there and Hopps unions their per-line
      // coverage by file, so this repeats ~15 min of work for the same figure. Run it by hand.
      tags: ['coverage', 'manual'],
    },

    // ── macOS build. PanoOwlMac shares PanoOwl/Sources minus the iOS-only
    //    capture files; this is the cheap compile gate that catches a shared-source
    //    file that forgot its `#if os(iOS)` guard or an App Intents API missing on
    //    macOS 15. `macos-unit` below runs the tests (and so builds too); this stays
    //    for a fast build-only signal.
    macos: {
      type: 'xcodebuild-test',
      action: 'build',
      platform: 'macos',
      project: 'PanoOwl.xcodeproj',
      xcodegen: true,
      scheme: 'PanoOwlMac',
      destination: 'platform=macOS',
      description: 'macOS build (PanoOwlMac scheme)',
    },

    // ── macOS app tests: PanoOwlMacTests, hosted by the native Mac app. The same
    //    platform-agnostic files as PanoOwlTests (capture recovery store, App
    //    Intents + defaults incl. the macOS inline Stitch Panorama guard, the
    //    StitchModel workflow on the Mac's Metal GPU, 360° placement, the edit
    //    model, Files folder expansion, the quality gate). Excludes the iOS-only
    //    capture/drift sources and the Simulator memory-budget suites.
    'macos-unit': {
      type: 'xcodebuild-test',
      vm: true, // macOS tests run in the QA VM (see _shared/qa-vm), not on this Mac
      platform: 'macos',
      project: 'PanoOwl.xcodeproj',
      scheme: 'PanoOwlMac',
      xcodegen: true,
      destination: 'platform=macOS',
      // Measured 65.7% lines (app + PanoKit). StitchBackendVariantTests, CorrectionRenderHostTests and
      // the capture/geometry host tests run the engine's CPU backend, deghost, 16-bit/TIFF,
      // HDR layers, GPS tagging and the edit renderer through the app host.
      coverageFloor: 65,
      description: 'macOS app tests (PanoOwlMac scheme → PanoOwlMacTests)',
      tags: ['regression'],
    },

    // ── macOS UI tests: PanoOwlMacUITests against PanoOwlMacUITestHost — the Mac app's
    //    sources under their OWN bundle id (com.blainemiller.OwlPano.uitesthost), so a test
    //    launch gets its own sandbox container and can never touch the installed Pano Owl's
    //    data (the shipping Debug app shares the App Store bundle id). The XCUITest runner
    //    must be signed to launch (ad-hoc is enough) and drives the real mouse/keyboard, so
    //    don't use the Mac while it runs.
    //
    //    NOT in release.requireGreen yet: it needs an UNLOCKED console session (with the
    //    screen locked every launch fails "Failed to activate application … Running
    //    Background"), and it has not yet had a green run on an unlocked Mac. Run it once
    //    at the desk, fix whatever it finds, then add it to requireGreen.
    'ui-macos': {
      type: 'xcodebuild-test',
      platform: 'macos',
      project: 'PanoOwl.xcodeproj',
      scheme: 'PanoOwlMacUITests',
      xcodegen: true,
      destination: 'platform=macOS',
      extraArgs: ['CODE_SIGNING_ALLOWED=YES', 'CODE_SIGN_IDENTITY=-', '-parallel-testing-enabled', 'NO'],
      vm: true, // in the QA VM: on this Mac the test app cannot come to the front while the screen is locked or in use. If every control reads Disabled, a leftover system permission dialog (e.g. Photos, from another app's suite) is covering the guest: `ssh admin@<guest> 'killall UserNotificationCenter; tccutil reset Photos'`
      description: 'macOS UI tests (XCUITest, -UITestMode, isolated bundle id, in the QA VM)',
      tags: ['regression', 'ui'],
    },

    // ── String catalogs: every key translated in all nine languages, format
    //    arguments matching the source by position AND type, Siri phrases keeping
    //    ${applicationName}. Pure Node, ~50 ms.
    l10n: {
      type: 'cmd',
      cmd: 'node',
      args: ['--test', 'Scripts/l10n-check.test.mjs'],
      description: 'xcstrings completeness + format-specifier consistency (Localizable, InfoPlist, AppShortcuts)',
      tags: ['regression'],
    },

    // ── Stitch-quality regression corpus. Stitches every case under $PANO_CORPUS,
    //    scores it with StitchQuality, and fails on a regression versus the frozen
    //    corpus-baseline.json (plus per-case `expect` blocks). See docs/corpus.md.
    //
    //    Self-skipping when PANO_CORPUS is unset: the corpus is gigabytes of camera
    //    originals versioned OUTSIDE this repo, so a machine that does not have it
    //    must not go red. That also means a green here proves nothing on a machine
    //    without the corpus — which is why it is NOT in release.requireGreen yet.
    //
    //    Note DEVELOPER_DIR: xcode-select points at Xcode-beta, whose Metal
    //    toolchain is not installed, so a plain `swift build` fails at the shader
    //    compile step.
    corpus: {
      type: 'cmd',
      cmd: 'sh',
      args: ['-c',
        'if [ -z "$PANO_CORPUS" ]; then echo "PANO_CORPUS unset — skipping corpus suite (docs/corpus.md)"; exit 0; fi; ' +
        'DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release --package-path Tools/panocheck && ' +
        'Tools/panocheck/.build/release/panocheck --baseline corpus-baseline.json --out build/panocheck'],
      description: 'Stitch-quality corpus (panocheck): per-case expect blocks + regression vs frozen baseline',
      tags: ['regression', 'quality'],
    },

    // ── The panocheck harness's own tests. Unlike `corpus` these need no images,
    //    so they always run — and they are what stops the corpus silently passing
    //    everything (expect-expression evaluation, unknown-key rejection, the
    //    baseline regression gate).
    panocheck: {
      type: 'cmd',
      cmd: 'swift',
      args: ['test', '--package-path', 'Tools/panocheck'],
      description: 'panocheck manifest parser, expect evaluator and baseline gate (42 tests, no corpus needed)',
      tags: ['regression'],
    },
  },

  // `core` carries the engine regressions (backend parity, planar/spherical
  // composition, adjuster retry); `ios` carries the on-disk formats a new build
  // must still read — the pre-2.3 PendingCaptureStore manifest and the Shortcuts
  // job.json.
  migration: ['core', 'ios'],

  // `corpus` is deliberately absent: it self-skips without $PANO_CORPUS, so
  // requiring it green would be requiring a no-op. Add it once the corpus exists
  // on the release machine and a baseline has been frozen from output someone
  // actually looked at.
  release: { requireGreen: ['core', 'ios', 'macos', 'macos-unit', 'ui', 'ui-ipad', 'panocheck', 'l10n'] },
};
