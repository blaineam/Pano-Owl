#!/usr/bin/env bash
#
# capture_screenshots.sh — capture raw App Store scenes from the iOS simulator
# using Pano Owl's NO-PII demo mode (no real photos / accounts / location).
#
# Usage: ./Tools/capture_screenshots.sh [<simulator-udid>] [<out-subdir>]
# Writes PNGs to screenshots/<out-subdir>/. Framing (Monkr) + ASC upload are
# handled by ../_shared/update-screenshots.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SIM="${1:-booted}"
OUT="${ROOT}/screenshots/${2:-iphone-6.9}"
SCHEME="PanoOwl"
BUNDLE="com.blainemiller.OwlPano"
mkdir -p "${OUT}"

echo "▶ Generating Xcode project + building for the simulator…"
( cd "${ROOT}" && xcodegen generate >/dev/null )
DD="${ROOT}/build/.ss-dd"
xcodebuild -project "${ROOT}/PanoOwl.xcodeproj" -scheme "${SCHEME}" \
  -destination "id=${SIM}" -derivedDataPath "${DD}" \
  CODE_SIGNING_ALLOWED=NO ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build >/dev/null
APP="$(find "${DD}/Build/Products" -name "${SCHEME}.app" -maxdepth 3 | head -1)"

xcrun simctl bootstatus "${SIM}" -b >/dev/null 2>&1 || true
xcrun simctl install "${SIM}" "${APP}"

shoot() {  # <name> <launch args…>
  local name="$1"; shift
  xcrun simctl terminate "${SIM}" "${BUNDLE}" >/dev/null 2>&1 || true
  xcrun simctl launch "${SIM}" "${BUNDLE}" "$@" >/dev/null
  sleep 3
  xcrun simctl io "${SIM}" screenshot "${OUT}/${name}.png"
  echo "  ✓ ${name}.png"
}

shoot 01-library -PanoOwlTab library
shoot 02-stitch  -PanoOwlTab stitch
shoot 03-viewer  -PanoOwlDemo 360
shoot 04-about   -PanoOwlTab about
echo "✔ Raw scenes in ${OUT}"
