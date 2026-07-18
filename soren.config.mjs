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
//     PanoOwlTests (bundle.unit-test, iOS, depends on PanoOwl).
//     Schemes: PanoKit, PanoOwl, PanoOwlMac. PanoOwlTests has no scheme of its
//     own — it rides the PanoOwl scheme's test action.
//   • PanoKit/ is the local SPM engine package (PanoTypes, PanoMetal, PanoVision,
//     PanoMetadata, PanoCapture, PanoViewer, PanoStitch, PanoCore + the CVBridge
//     C++ shim over a vendored lean OpenCV xcframework), with PanoKitTests —
//     93 tests, all green as of wiring.
export default {
  name: 'Pano Owl',
  suites: {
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
    core: {
      type: 'cmd',
      cmd: 'swift',
      args: ['test', '--package-path', 'PanoKit'],
      description: 'PanoKit engine tests (registration, CPU/Metal parity, tiling, deghost, metadata)',
      tags: ['regression'],
    },

    // ── iOS app + PanoOwlTests. This is a REAL test action: PanoOwlTests is a
    //    unit-test bundle hosted by the PanoOwl app target (DriftIntegrator,
    //    FuseSanity, MemoryBudget, StitchRuntime). It is deliberately in the APP
    //    target and not the package: the GPU/runtime tests need the app host on a
    //    simulator, and running them per-function with `-only-testing` has
    //    previously produced vacuously green runs — always run the whole bundle.
    ios: {
      type: 'xcodebuild-test',
      project: 'PanoOwl.xcodeproj',
      scheme: 'PanoOwl',
      destination: 'platform=iOS Simulator,name=iPhone 17 Pro Max',
      description: 'iOS simulator tests (PanoOwl scheme → PanoOwlTests)',
    },

    // ── macOS. PanoOwlMac shares PanoOwl/Sources minus the iOS-only capture
    //    files and has NO XCTest target of its own (its logic is covered by
    //    `core` + `ios`), so the meaningful gate is that it compiles cleanly on
    //    the macOS destination — that is what catches a shared-source file that
    //    forgot its `#if os(iOS)` guard or an App Intents API missing on macOS 15.
    macos: {
      type: 'xcodebuild-test',
      action: 'build',
      platform: 'macos',
      project: 'PanoOwl.xcodeproj',
      scheme: 'PanoOwlMac',
      destination: 'platform=macOS',
      description: 'macOS build (PanoOwlMac scheme) — no XCTest target exists',
    },
  },

  // No dedicated migration harness; `core` carries the engine regressions
  // (backend parity, planar/spherical composition, adjuster retry).
  migration: ['core'],

  release: { requireGreen: ['core', 'ios', 'macos'] },
};
