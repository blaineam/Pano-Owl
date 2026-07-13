#!/bin/bash
set -euo pipefail

# Xcode Cloud post-clone script for Pano Owl.
# 1. Installs XcodeGen and regenerates the project (project.yml is the source of truth).
# 2. Builds the lean opencv2.xcframework that CVBridge links (once Step 2 enables it).

echo "=== Pano Owl: Xcode Cloud Post-Clone ==="

# XcodeGen (project.yml → .xcodeproj). cmake + ninja are needed by OpenCV's
# platforms/apple/build_xcframework.py (Xcode Cloud images ship neither) — the
# post-clone failed at "FileNotFoundError: 'cmake'" without them. Only install
# what's missing so warm runs stay fast.
echo "Installing build tools (xcodegen, cmake, ninja)..."
for tool in xcodegen cmake ninja; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    brew install "$tool"
  fi
done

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
