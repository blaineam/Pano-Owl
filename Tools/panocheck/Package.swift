// swift-tools-version: 6.0
import PackageDescription

// `panocheck` — the Pano Owl stitch-quality regression corpus runner.
//
// Deliberately a SEPARATE SwiftPM package from PanoKit rather than an extra
// target inside it:
//   • PanoKit/Package.swift ships in the app; a dev-only harness has no business
//     being in the app's dependency graph.
//   • It keeps the corpus tool free to depend on macOS-only frameworks
//     (ImageIO/CryptoKit) and to add tools-only dependencies later without
//     touching the shipping package manifest.
//
// It depends on PanoKit by relative path, so `swift build --package-path
// Tools/panocheck` builds the engine as it sits in the working tree — the tool
// always scores the code you are editing, never a pinned copy.
//
// NOTE: `xcode-select` on this machine points at Xcode-beta, whose Metal
// toolchain is not installed, so PanoMetal's shader compile fails. Always build
// with an explicit toolchain:
//
//     DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
//         swift build --package-path Tools/panocheck
let package = Package(
    name: "panocheck",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "panocheck", targets: ["panocheck"]),
        // Exposed as a library so the manifest parser / expectation evaluator /
        // baseline gate are unit-testable without spawning the executable. A
        // corpus that always reports green is worse than no corpus, so that
        // logic must be covered by tests rather than by "it ran and exited 0".
        .library(name: "PanoCheckKit", targets: ["PanoCheckKit"]),
    ],
    dependencies: [
        .package(path: "../../PanoKit"),
    ],
    targets: [
        .target(
            name: "PanoCheckKit",
            dependencies: [.product(name: "PanoKit", package: "PanoKit")],
            path: "Sources/PanoCheckKit"
        ),
        .executableTarget(
            name: "panocheck",
            dependencies: [
                "PanoCheckKit",
                .product(name: "PanoKit", package: "PanoKit"),
            ],
            path: "Sources/panocheck"
        ),
        .testTarget(
            name: "PanoCheckKitTests",
            dependencies: [
                "PanoCheckKit",
                .product(name: "PanoKit", package: "PanoKit"),
            ],
            path: "Tests/PanoCheckKitTests"
        ),
    ]
)
