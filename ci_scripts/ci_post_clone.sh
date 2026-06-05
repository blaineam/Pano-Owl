#!/bin/bash
set -euo pipefail

# Xcode Cloud post-clone script for Pano Owl.
# 1. Installs XcodeGen and regenerates the project (project.yml is the source of truth).
# 2. Builds the lean opencv2.xcframework that CVBridge links (once Step 2 enables it).

echo "=== Pano Owl: Xcode Cloud Post-Clone ==="

echo "Installing XcodeGen..."
brew install xcodegen

cd "$CI_PRIMARY_REPOSITORY_PATH"

# CVBridge links a lean opencv2.xcframework that is gitignored (~90 MB). When it
# isn't vendored yet, build it (also generates cv_headers). ~20 min cold.
if [ -x "CVPrebuilt/build-opencv-xcframework.sh" ] && [ ! -d "PanoKit/Vendor/opencv2.xcframework" ]; then
  if grep -q 'PANO_CV_STUB", to: "0"' PanoKit/Package.swift; then
    echo "Building + vendoring lean opencv2.xcframework..."
    ./CVPrebuilt/build-opencv-xcframework.sh
  else
    echo "CVBridge is in stub mode — skipping OpenCV build."
  fi
fi

echo "Generating Xcode project..."
xcodegen generate

echo "=== Post-clone complete ==="
