#!/usr/bin/env bash
# What a test machine lacks: the OpenCV library, too large for the repository. Built from source once, then kept
# (.github/pipeline.json, "cache") until its build script changes.
set -euo pipefail
[ "$(uname)" = Darwin ] || exit 0
[ ! -d PanoKit/Vendor/opencv2.xcframework ] || exit 0
command -v cmake >/dev/null || brew install cmake
./CVPrebuilt/build-opencv-xcframework.sh
