#!/usr/bin/env bash
#
# build-opencv-xcframework.sh — produce the LEAN opencv2.xcframework that backs
# PanoKit's CVBridge. The binary is .gitignored (large); this recipe + the pinned
# version below are the source of truth so CI and any dev can reproduce it byte-for-byte.
#
# We keep only the modules the stitching detail pipeline needs and drop the rest
# to shrink the binary and cut App Store / Xcode Cloud upload size:
#   keep: core imgproc features2d calib3d flann imgcodecs stitching
#   drop: video dnn ml objdetect photo(*) gapi highgui videoio js python java
# (*) photo carries some HDR helpers; we do HDR in Metal, so it's dropped.
#
# Lesson carried from the Ari MLX XCFramework pipeline: do NOT set
# BUILD_LIBRARY_FOR_DISTRIBUTION on the consuming side for this binary — it is a
# plain Obj-C++/C++ framework, not a Swift module, and the distribution flag has
# caused module-verification breakage on sibling projects.
set -euo pipefail

# OpenCV's Obj-C/Python source generators invoke a bare `python`; modern macOS
# ships only `python3`. Shim it onto PATH for the duration of the build.
PYSHIM="$(mktemp -d)"
ln -sf "$(command -v python3)" "${PYSHIM}/python"
export PATH="${PYSHIM}:${PATH}"

OPENCV_VERSION="${OPENCV_VERSION:-4.11.0}"
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="${HERE}/opencv2.xcframework"

# IMPORTANT: OpenCV's iOS/macOS build_framework.py scripts mishandle paths that
# contain spaces (xcodebuild can't find the generated project). The repo path is
# ".../Pano Owl/..." — so we build entirely inside a SPACE-FREE scratch dir and
# copy the finished xcframework back here.
WORK="${PANO_OPENCV_WORK:-/tmp/pano-owl-opencv}"

KEEP_MODULES="core,imgproc,features2d,calib3d,flann,imgcodecs,stitching"

echo "▶ Building lean OpenCV ${OPENCV_VERSION} xcframework (modules: ${KEEP_MODULES})"
echo "  scratch (space-free): ${WORK}"

mkdir -p "${WORK}"
cd "${WORK}"
if [ ! -d "opencv-${OPENCV_VERSION}" ]; then
  curl -L "https://github.com/opencv/opencv/archive/refs/tags/${OPENCV_VERSION}.tar.gz" -o opencv.tgz
  tar xzf opencv.tgz
fi

SRC="${WORK}/opencv-${OPENCV_VERSION}"

# OpenCV 4.x ships platforms/apple/build_xcframework.py which assembles iOS +
# iOS-simulator (and optionally macOS/visionOS) slices into one xcframework.
python3 "${SRC}/platforms/apple/build_xcframework.py" \
  --out "${WORK}/_build" \
  --iphoneos_archs arm64 \
  --iphonesimulator_archs arm64 \
  --macos_archs arm64 \
  --build_only_specified_archs \
  --without video --without dnn --without ml --without objdetect \
  --without photo --without gapi --without highgui --without videoio \
  --disable PROTOBUF --disable-bitcode

rm -rf "${OUT}"
cp -R "${WORK}/_build/opencv2.xcframework" "${OUT}"

# ── Post-process for iOS consumption ───────────────────────────────────────────
# build_xcframework.py emits DEEP framework bundles (Versions/Current/…) for every
# slice. macOS is fine deep, but iOS/iOS-sim require SHALLOW bundles with a root
# Info.plist that carries CFBundleExecutable + the platform. Flatten + patch them.
flatten_ios_slice() {
  local fw="${OUT}/$1/opencv2.framework"
  local platform="$2"
  [ -d "${fw}/Versions" ] || return 0
  ( cd "${fw}"
    rm -f opencv2 Headers Modules Resources
    mv Versions/A/opencv2 ./opencv2
    mv Versions/A/Headers ./Headers
    mv Versions/A/Modules ./Modules
    mv Versions/A/Resources/Info.plist ./Info.plist
    mv Versions/A/Resources/PrivacyInfo.xcprivacy ./PrivacyInfo.xcprivacy 2>/dev/null || true
    rm -rf Versions )
  local pl="${fw}/Info.plist"
  /usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string opencv2" "${pl}" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Set :CFBundleExecutable opencv2" "${pl}"
  /usr/libexec/PlistBuddy -c "Add :MinimumOSVersion string 12.0" "${pl}" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :CFBundleSupportedPlatforms array" "${pl}" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :CFBundleSupportedPlatforms:0 string ${platform}" "${pl}" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Set :CFBundleSupportedPlatforms:0 ${platform}" "${pl}"
}
flatten_ios_slice ios-arm64 iPhoneOS
flatten_ios_slice ios-arm64-simulator iPhoneSimulator

# Vendor into the PanoKit package (SwiftPM requires binary-target + header-search
# paths to live inside the package). Both are gitignored — rebuilt by this script.
PKG="$(cd "${HERE}/../PanoKit" && pwd)"
rm -rf "${PKG}/Vendor/opencv2.xcframework"
mkdir -p "${PKG}/Vendor"
cp -R "${OUT}" "${PKG}/Vendor/opencv2.xcframework"

rm -rf "${PKG}/Sources/CVBridge/cv_headers"
mkdir -p "${PKG}/Sources/CVBridge/cv_headers"
cp -R "${WORK}/_build/macos/build/build-arm64-macosx/install/include/opencv2" \
      "${PKG}/Sources/CVBridge/cv_headers/opencv2"

echo "✔ Wrote ${OUT}"
echo "✔ Vendored into ${PKG}/Vendor/opencv2.xcframework + cv_headers"
echo "  Pin: OPENCV_VERSION=${OPENCV_VERSION}  modules=${KEEP_MODULES}"
echo "  CVBridge links it via PANO_CV_STUB=0 (already set in Package.swift)."
