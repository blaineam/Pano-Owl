#!/bin/bash
set -euo pipefail

# Stop at once when this version is already on sale (shared guard, pinned). Goes on if it can't be fetched.
if guard=$(curl -fsSL --max-time 20 https://raw.githubusercontent.com/blaineam/ark/269cfb610acf7041a0ebe5f9124fed78f88bf99e/ci/xcc-version-guard.sh); then
  bash -c "$guard" xcc-version-guard "${CI_PRIMARY_REPOSITORY_PATH:-.}" || exit 1
fi

# ---- docs-only guard ------------------------------------------------------
# Mirrors the workflow's Files-and-Folders start condition in App Store Connect
# (that filter is the real gate; this is belt-and-braces for what it misses).
# If EVERY file changed in this commit is docs / screenshots / store metadata,
# there is nothing to build.
#
# NOTE: exiting non-zero is the ONLY way to stop an Xcode Cloud run early. A run
# that ends with the banner below is a DELIBERATE SKIP, not a broken build.
__REPO="${CI_PRIMARY_REPOSITORY_PATH:-$(pwd)}"
if ( cd "$__REPO" && git rev-parse HEAD~1 >/dev/null 2>&1 ); then
    __CHANGED="$(cd "$__REPO" && git diff --name-only HEAD~1 HEAD || true)"
    __RELEVANT="$(printf '%s\n' "$__CHANGED" | grep -vE '(^|/)(docs|screenshots|appstore|AppStore|Documentation|\.claude)/|\.(md|monkr)$|(^|/)(\.local-ci\.conf|\.local-screenshots\.conf|knox\.config\.mjs|soren\.config\.mjs|changelog\.txt|build\.log)$' || true)"
    if [ -n "$__CHANGED" ] && [ -z "$__RELEVANT" ]; then
        echo "=============================================================="
        echo "  BUILD SKIPPED — this is NOT a failure."
        echo "  Every file in this commit is docs/screenshots/metadata:"
        printf '%s\n' "$__CHANGED" | sed 's/^/    /'
        echo "  Nothing here affects the app binary, so the run stops now"
        echo "  instead of burning compute minutes and uploading a build."
        echo "=============================================================="
        exit 1
    fi
fi
# ---- end docs-only guard --------------------------------------------------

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

# A durable python→python3 shim. This is now BELT-AND-BRACES ONLY: the OpenCV
# build no longer runs any Python (CVPrebuilt/build-opencv-xcframework.sh passes
# --without objc, which deletes the one Run Script phase that did). Keep it for
# any future tool that execs a bare `python`, but do not trust it to fix that
# class of failure on its own — the previous attempt put this symlink in
# Homebrew's bin on the theory that Homebrew is on the default PATH, and the
# build still resolved /usr/bin/python and died. An Xcode Run Script phase gets a
# PATH we do not control, and /usr/bin wins there.
#
# So: prefer /usr/local/bin, which /etc/paths lists AHEAD of /usr/bin, and fall
# back to Homebrew's bin if it isn't writable. Guarded so it only acts when a real
# `python` is absent (i.e. Xcode Cloud, not a dev Mac).
if ! command -v python >/dev/null 2>&1; then
  PY3="$(command -v python3)"
  if [ -w /usr/local/bin ] || mkdir -p /usr/local/bin 2>/dev/null; then
    SHIM_DIR=/usr/local/bin
  else
    SHIM_DIR="$(brew --prefix)/bin"
  fi
  if ln -sf "$PY3" "${SHIM_DIR}/python" 2>/dev/null; then
    echo "Shimmed python → ${PY3} at ${SHIM_DIR}/python"
  else
    echo "NOTE: could not write a python shim; harmless — the OpenCV build needs no python."
  fi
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

# ---- Miller Suite registry -------------------------------------------------
# Which apps the Miller Suite covers. The list is private and git-ignored; Xcode Cloud gets it
# from the secret environment variable MILLER_SUITE_REGISTRY_B64 (base64 of the file). Without it
# the build still works and Pano Owl's own plans do too, but a Suite plan unlocks nothing here, so
# don't submit such a build. Written before xcodegen, which picks the file up by folder.
SUITE_REGISTRY="PanoOwl/Resources/Suite/MillerSuiteRegistry.json"
if [ -n "${MILLER_SUITE_REGISTRY_B64:-}" ]; then
  printf '%s' "$MILLER_SUITE_REGISTRY_B64" | base64 -D > "$SUITE_REGISTRY"
  plutil -convert json -o /dev/null "$SUITE_REGISTRY" \
    || { echo "MILLER_SUITE_REGISTRY_B64 does not decode to JSON"; exit 1; }
  grep -q '"com.blainemiller.OwlPano"' "$SUITE_REGISTRY" \
    || echo "WARNING: the registry doesn't list Pano Owl, so a Suite plan won't unlock it."
elif [ ! -f "$SUITE_REGISTRY" ]; then
  echo "WARNING: MILLER_SUITE_REGISTRY_B64 is not set. Do NOT submit this build: Suite plans won't unlock it."
fi
# ---- end Miller Suite registry ---------------------------------------------

echo "Generating Xcode project..."
xcodegen generate

echo "=== Post-clone complete ==="
