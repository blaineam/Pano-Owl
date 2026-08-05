#!/usr/bin/env bash
#
# build-opencv-xcframework.sh — produce the LEAN opencv2.xcframework that backs
# PanoKit's CVBridge. The binary is .gitignored (large); this recipe + the pinned
# version below are the source of truth so CI and any dev can reproduce it byte-for-byte.
#
# We keep only the modules the stitching detail pipeline needs and drop the rest
# to shrink the binary and cut App Store / Xcode Cloud upload size:
#   keep: core imgproc features2d calib3d flann imgcodecs stitching video(***)
#   drop: dnn ml objdetect photo(*) gapi highgui videoio objc(**) js python java
# (*) photo carries some HDR helpers; we do HDR in Metal, so it's dropped.
# (***) video is kept ONLY for dense optical flow (DISOpticalFlow /
#      calcOpticalFlowFarneback), which is what gives a PER-PIXEL disparity field.
#      That is not a nicety: parallax makes the correct displacement field
#      discontinuous at every depth silhouette, and a coarse control grid cannot
#      represent that — labels on a 192 px grid put the boundary in the wrong place
#      and the error lands at seams. phaseCorrelate (imgproc) does not substitute:
#      it returns ONE vector per patch, not a field. Tracking/BG-subtraction from
#      this module are unused and get dead-stripped at link.
# (**) objc is the Obj-C/Swift binding wrapper. CVBridge is C++ and includes the
#      opencv2/*.hpp headers directly, so it was always dead weight — and dropping
#      it is also what unbreaks Xcode Cloud. See the long note at the build call.
#
# Lesson carried from the Ari MLX XCFramework pipeline: do NOT set
# BUILD_LIBRARY_FOR_DISTRIBUTION on the consuming side for this binary — it is a
# plain Obj-C++/C++ framework, not a Swift module, and the distribution flag has
# caused module-verification breakage on sibling projects.
set -euo pipefail

# A bare `python` is still shimmed onto PATH as defence in depth, but it is NOT
# what makes this build work — see the --without objc note below. Modern macOS
# ships only `python3`, and this shim only helps processes that inherit OUR PATH.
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

# SHA-256 of the GitHub source tarball for the pinned version. Two jobs: it turns a
# truncated or substituted download into a loud failure instead of a confusing
# compile error 15 minutes later, and it pins what we actually build against.
# Update deliberately when OPENCV_VERSION changes (shasum -a 256 opencv.tgz).
OPENCV_SHA256_4_11_0="9a7c11f924eff5f8d8070e297b322ee68b9227e003fd600d4b8122198091665f"
eval "EXPECT_SHA=\${OPENCV_SHA256_${OPENCV_VERSION//./_}:-}"

mkdir -p "${WORK}"
cd "${WORK}"
# The extracted tree is the "is it already downloaded?" marker, so it must only ever
# exist COMPLETE. Xcode Cloud died at exactly this step with
#   curl: (35) Recv failure: Connection reset by peer
# and a bare `curl | tar` turns that flake into three separate ways to stay broken:
# no retry, no integrity check, and a half-extracted directory that every later run
# then treats as a finished download. Fixed in that order.
if [ ! -d "opencv-${OPENCV_VERSION}" ]; then
  URL="https://github.com/opencv/opencv/archive/refs/tags/${OPENCV_VERSION}.tar.gz"
  echo "  fetching ${URL}"
  # -f so an HTML error page is a failure rather than a 4 KB "tarball";
  # --retry-all-errors so a reset connection (not an HTTP status) is retried too.
  for attempt in 1 2 3 4 5; do
    if curl -fL --retry 5 --retry-delay 5 --retry-all-errors \
            --connect-timeout 30 --max-time 1200 \
            "${URL}" -o opencv.tgz.part; then
      break
    fi
    echo "  download attempt ${attempt} failed; retrying in $((attempt * 10))s"
    rm -f opencv.tgz.part
    [ "${attempt}" -eq 5 ] && { echo "ERROR: could not fetch OpenCV source after 5 attempts"; exit 1; }
    sleep $((attempt * 10))
  done

  if [ -n "${EXPECT_SHA}" ]; then
    GOT_SHA="$(shasum -a 256 opencv.tgz.part | awk '{print $1}')"
    if [ "${GOT_SHA}" != "${EXPECT_SHA}" ]; then
      echo "ERROR: OpenCV ${OPENCV_VERSION} tarball checksum mismatch"
      echo "  expected ${EXPECT_SHA}"
      echo "  got      ${GOT_SHA}"
      rm -f opencv.tgz.part
      exit 1
    fi
    echo "  checksum ok"
  else
    echo "  NOTE: no pinned checksum for ${OPENCV_VERSION} — skipping verification"
  fi
  mv opencv.tgz.part opencv.tgz

  # Extract to a scratch name and rename only on success, so an interrupted
  # extraction never leaves behind a directory that looks complete.
  rm -rf "_extract"
  mkdir -p "_extract"
  tar xzf opencv.tgz -C "_extract"
  [ -d "_extract/opencv-${OPENCV_VERSION}" ] || {
    echo "ERROR: tarball did not contain opencv-${OPENCV_VERSION}"; exit 1; }
  mv "_extract/opencv-${OPENCV_VERSION}" "opencv-${OPENCV_VERSION}"
  rm -rf "_extract"
fi

SRC="${WORK}/opencv-${OPENCV_VERSION}"

# OpenCV 4.11's platforms/ios/build_framework.py still defaults
# IPHONEOS_DEPLOYMENT_TARGET to 9.0, and platforms/osx/build_framework.py
# defaults MACOSX_DEPLOYMENT_TARGET to 10.12. Xcode 26+ REJECTS both outright —
#
#   error: The iOS deployment target 'IPHONEOS_DEPLOYMENT_TARGET' is set to 9.0,
#          but the range of supported deployment target versions is 15.0 to 27.0.x
#
# — for every CMake target, so the slice fails before a single file compiles.
# This is what broke Xcode Cloud (runs #16-#20 all died here, on BOTH the iOS and
# macOS archives, with only "ci_post_clone.sh exited 1" surfacing in the UI).
#
# The environment is the ONLY way to set these: build_xcframework.py has no
# --*_deployment_target flag of its own, and an unrecognised flag is passed
# through to BOTH the ios and osx scripts — so --iphoneos_deployment_target would
# be handed to the macOS script, which rejects it. Both scripts read these env
# vars as their argparse default, so exporting them works for every slice.
#
# Values sit below PanoKit's own floors (iOS 17 / macOS 14), so nothing the
# engine targets is affected; they only have to clear Xcode's minimum.
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-15.0}"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-12.0}"
echo "  deployment targets: iOS ${IPHONEOS_DEPLOYMENT_TARGET}, macOS ${MACOSX_DEPLOYMENT_TARGET}"

# ── Force a genuinely OPTIMISED build ─────────────────────────────────────────
# Without this the "Release" slices compile at -O0. Not a typo: -O0, in a folder
# called Release-iphoneos, with libc++ debug hardening on top —
#
#   '-D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_DEBUG' -fpascal-strings -O0
#
# and OpenCV's own configure summary admits it in a line that is easy to read
# straight past, because it looks like a formatting quirk rather than a defect:
#
#   --     C++ flags (Release):         -fsigned-char
#
# No -O3, no -DNDEBUG. The mechanism: CMake's **Xcode generator** does not put
# optimisation on the compiler command line, it PARSES -O out of the CMake flags
# and renders it as the GCC_OPTIMIZATION_LEVEL build setting. OpenCV overwrites
# CMAKE_CXX_FLAGS_RELEASE with its own string and leaves no -O in it, so there is
# nothing to parse and the setting defaults to 0. `-DCMAKE_BUILD_TYPE=Release`
# cannot save it — that variable is ignored by multi-config generators.
#
# Reproduced in a three-line CMake project rather than inferred, because the
# claim is surprising (Release / GCC_OPTIMIZATION_LEVEL):
#   plain project                             → 0
#   + CMAKE_CXX_FLAGS_RELEASE=-fsigned-char   → 0     (OpenCV's situation)
#   + CXXFLAGS=-O3                            → 3     (the fix)
#
# This is why the previously vendored binary was ~2.5x SMALLER than a fresh one:
# it was built by an older toolchain that still emitted -O3, and every rebuild
# since has been quietly shipping unoptimised OpenCV. That matters here more than
# it would elsewhere — registration, matching and bundle adjustment are the CPU
# stages, and they run entirely inside this library.
export CFLAGS="${CFLAGS:-} -O3 -DNDEBUG"
export CXXFLAGS="${CXXFLAGS:-} -O3 -DNDEBUG"

# CMake seeds CMAKE_<LANG>_FLAGS from CFLAGS/CXXFLAGS **only on the first
# configure of a build tree** — a warm tree reuses its cache and silently ignores
# the exports above. Discard the build tree (NOT the downloaded source) so the
# flags always take effect; otherwise this fix would appear to work on a cold CI
# machine and do nothing on a dev Mac that had built before.
rm -rf "${WORK}/_build"

# `--without objc` is LOAD-BEARING, not just a size trim. It is what fixes
# Xcode Cloud, and the failure it removes is worth spelling out because the
# symptom points somewhere else entirely:
#
#   python: error: Failed to locate 'python'.
#   xcode-select: Failed to locate 'python', requesting installation of
#                 command line developer tools.
#   ** BUILD FAILED **  PhaseScriptExecution Generate .../gen_opencv_objc_source_ios
#
# The Obj-C *binding generator* — and nothing else in this build — runs a Python
# script from inside an Xcode Run Script phase. OpenCV picks the interpreter for
# that phase at CONFIGURE time in cmake/OpenCVDetectPython.cmake, and when
# detection fails it falls back to the bare literal string "python"
# (PYTHON_DEFAULT_EXECUTABLE). The configure log tells you this a thousand lines
# before the error, in one word:
#
#   --   Python (for build):            NO
#
# On a dev Mac cmake finds Homebrew's python3 and bakes in an ABSOLUTE path, so
# the shim above is never consulted and this never reproduces locally. On the
# Xcode Cloud image cmake finds nothing, the phase execs bare "python", and a
# Run Script phase gets a sanitized PATH in which /usr/bin precedes anything we
# prepended — so it hits /usr/bin/python, the xcode-select stub for the Python 2
# that macOS no longer ships. Chasing that with a better-placed symlink is
# whack-a-mole against a PATH we do not control (that was the previous attempt,
# a python→python3 link in Homebrew's bin; it did not survive into the phase).
#
# There is no --cmake_flags escape hatch on build_framework.py, so we cannot
# simply hand it -DPYTHON_DEFAULT_EXECUTABLE. But we do not want the Obj-C
# wrapper AT ALL: CVBridge is C++ and includes opencv2/*.hpp directly, so the
# generated Obj-C classes are dead weight we then strip. Excluding the module
# deletes the only Python-dependent build step outright — this build no longer
# needs a `python` on PATH, on any machine.
#
# Verified safe against build_framework.py 4.11.0 rather than assumed:
#   • --without objc → build_objc_wrapper=False (l.65) → -DBUILD_opencv_objc=OFF (l.222)
#   • `cmake_install.cmake` runs UNCONDITIONALLY (l.321), so the install/include
#     tree that cv_headers is copied from below is unaffected.
#   • mergeLibs (l.338) folds the objc framework binary in only when the wrapper
#     was built; without it that list is simply empty and every module we keep is
#     still merged into the static lib.
python3 "${SRC}/platforms/apple/build_xcframework.py" \
  --out "${WORK}/_build" \
  --iphoneos_archs arm64 \
  --iphonesimulator_archs arm64 \
  --macos_archs arm64 \
  --build_only_specified_archs \
  --without objc \
  --without dnn --without ml --without objdetect \
  --without photo --without gapi --without highgui --without videoio \
  --disable PROTOBUF --disable-bitcode

# ── Repackage as a STATIC-LIBRARY xcframework ──────────────────────────────────
# build_xcframework.py emits .framework slices whose binary is a static ar
# archive. Consumed as a *framework* binaryTarget, Xcode EMBEDS that static
# framework into the app's Frameworks/ folder, which makes App Store upload demand
# a dSYM for it ("archive did not include a dSYM for opencv2.framework"). Shipping
# the same static binary as a *library* xcframework links it straight into the app
# binary (never embedded) — no dSYM warning. We pull the static .a out of each
# framework slice and rebuild as a -library xcframework.
SRC_XC="${WORK}/_build/opencv2.xcframework"
STAGE="${WORK}/_static"; rm -rf "${STAGE}"; mkdir -p "${STAGE}"
extract_lib() {   # <slice>
  local slice="$1" bin
  bin="$(find "${SRC_XC}/${slice}/opencv2.framework" -name opencv2 -type f | head -1)"
  mkdir -p "${STAGE}/${slice}"
  cp "${bin}" "${STAGE}/${slice}/libopencv2.a"
}
extract_lib ios-arm64
extract_lib ios-arm64-simulator
extract_lib macos-arm64

rm -rf "${OUT}"
xcodebuild -create-xcframework \
  -library "${STAGE}/ios-arm64/libopencv2.a" \
  -library "${STAGE}/ios-arm64-simulator/libopencv2.a" \
  -library "${STAGE}/macos-arm64/libopencv2.a" \
  -output "${OUT}"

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
