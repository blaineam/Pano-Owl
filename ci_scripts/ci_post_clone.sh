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

# OpenCV's Obj-C binding generator runs a bare `python` from inside an Xcode Run
# Script phase. Those phases get a sanitized PATH that does NOT include the build
# script's mktemp shim dir, so `python` resolves to /usr/bin/python — the
# xcode-select stub — and dies ("Failed to locate 'python'"). Homebrew's bin IS
# on the default PATH, so drop a durable python→python3 symlink there. Guarded so
# it only acts when a real `python` is absent (e.g. Xcode Cloud, not a dev Mac).
if ! command -v python >/dev/null 2>&1; then
  BREW_BIN="$(brew --prefix)/bin"
  ln -sf "$(command -v python3)" "${BREW_BIN}/python"
  echo "Shimmed python → $(command -v python3) at ${BREW_BIN}/python"
fi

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
