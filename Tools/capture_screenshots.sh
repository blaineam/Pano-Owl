#!/usr/bin/env bash
#
# capture_screenshots.sh — capture raw App Store scenes from the iOS simulator
# using Pano Owl's NO-PII demo mode (no real photos / accounts / location).
#
# Usage:
#   ./Tools/capture_screenshots.sh                  # capture iPhone + iPad
#   ./Tools/capture_screenshots.sh <udid> <subdir>  # one device into <subdir>
#
# Writes PNGs to screenshots/<subdir>/. Framing (Monkr) + ASC upload are handled
# by Rocket / ../_shared/update-screenshots.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Shared capture helpers (cap_locales / cap_locale_args for localized heroes).
source "${ROOT}/../_shared/screenshots/capture-lib.sh"

SCHEME="PanoOwl"
BUNDLE="com.blainemiller.OwlPano"
DD="${ROOT}/build/.ss-dd"
APP=""

pick() {  # <name-regex> — first device whose line matches; returns its udid
  xcrun simctl list devices available | grep -E "$1" | grep -oE '[0-9A-F-]{36}' | head -1 || true
}

build_for() {  # <sim-udid> — build the iphonesimulator .app once (arm64)
  echo "▶ Generating Xcode project + building for the simulator…"
  ( cd "${ROOT}" && xcodegen generate >/dev/null )
  xcrun simctl boot "$1" 2>/dev/null || true
  xcrun simctl bootstatus "$1" -b >/dev/null 2>&1 || true
  # arm64 only — the lean opencv2.xcframework simulator slice is arm64-only.
  xcodebuild -project "${ROOT}/PanoOwl.xcodeproj" -scheme "${SCHEME}" \
    -destination "id=$1" -derivedDataPath "${DD}" \
    CODE_SIGNING_ALLOWED=NO ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build >/dev/null
  APP="$(find "${DD}/Build/Products" -name "${SCHEME}.app" -maxdepth 3 | head -1)"
  [ -n "${APP}" ] || { echo "build produced no .app"; exit 1; }
}

capture_device() {  # <udid> <subdir>
  local sim="$1" out="${ROOT}/screenshots/$2"
  mkdir -p "${out}"
  # Fresh boot: clears the "◀ <Other App>" back-breadcrumb a previous session can
  # leave in the status bar (it survives terminate/relaunch and the time override).
  xcrun simctl shutdown "${sim}" 2>/dev/null || true
  xcrun simctl boot "${sim}" 2>/dev/null || true
  xcrun simctl bootstatus "${sim}" -b >/dev/null 2>&1 || true
  xcrun simctl install "${sim}" "${APP}"
  # Pre-grant Photos access — Library/Stitch request it on load, and the system
  # permission sheet otherwise covers the entire screenshot.
  xcrun simctl privacy "${sim}" grant photos "${BUNDLE}" >/dev/null 2>&1 || true
  xcrun simctl privacy "${sim}" grant media-library "${BUNDLE}" >/dev/null 2>&1 || true
  shoot() {  # <name> <launch args…>
    xcrun simctl terminate "${sim}" "${BUNDLE}" >/dev/null 2>&1 || true
    local name="$1"; shift
    xcrun simctl launch "${sim}" "${BUNDLE}" "$@" >/dev/null
    sleep 3
    # simctl's screenshot service can't write ~/Documents (no TCC grant) —
    # capture to TMPDIR and mv from this shell, failing loudly.
    local stmp="${TMPDIR:-/tmp}/.panoowl-shot-$$.png"
    xcrun simctl io "${sim}" screenshot "${stmp}" \
      || { echo "  ✗ ${name}.png — simctl screenshot failed" >&2; return 1; }
    mkdir -p "$(dirname "${out}/${name}.png")"
    mv -f "${stmp}" "${out}/${name}.png"
    echo "  ✓ ${name}.png"
  }
  # ASC shows scenes in filename order — the mid-capture HERO SHOT goes first.
  shoot 01-capture -PanoOwlTab capture -PanoOwlDemo capture
  shoot 02-viewer  -PanoOwlDemo 360
  shoot 03-library -PanoOwlTab library

  # Localized hero captures (CAP_LOCALES=big8) → <subdir>/<locale>/
  if [ -n "$(cap_locales)" ]; then
    for LOCALE in $(cap_locales); do
      echo "  — locale $LOCALE"
      # shellcheck disable=SC2046
      shoot "$LOCALE/01-capture" -PanoOwlTab capture -PanoOwlDemo capture $(cap_locale_args "$LOCALE")
      # shellcheck disable=SC2046
      shoot "$LOCALE/02-viewer" -PanoOwlDemo 360 $(cap_locale_args "$LOCALE")
      # shellcheck disable=SC2046
      shoot "$LOCALE/03-library" -PanoOwlTab library $(cap_locale_args "$LOCALE")
    done
  fi
  shoot 04-stitch  -PanoOwlTab stitch
  # (no About scene: "-PanoOwlTab about" has no tab — SwiftUI fell back to the
  # first tab and silently duplicated the Library shot. The Capture scene uses
  # the deterministic demo stub — live ARKit can't run in the simulator.)
  echo "✔ ${out}"
}

if [ "$#" -ge 1 ] && [ "${1}" != "booted" ]; then
  build_for "$1"
  capture_device "$1" "${2:-iphone-6.9}"
else
  IPHONE="$(pick 'iPhone 1[67] Pro Max')"; [ -n "${IPHONE}" ] || IPHONE="$(pick 'iPhone 17')"
  IPAD="$(pick 'iPad (Pro|Air) 13-inch')"; [ -n "${IPAD}" ] || IPAD="$(pick 'iPad ')"
  [ -n "${IPHONE}" ] || { echo "no iPhone simulator available"; exit 1; }
  build_for "${IPHONE}"
  capture_device "${IPHONE}" "iphone-6.9"
  [ -n "${IPAD}" ] && capture_device "${IPAD}" "ipad-13" || echo "(no iPad sim — skipping iPad)"
fi
