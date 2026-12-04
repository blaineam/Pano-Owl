#!/usr/bin/env bash
#
# capture_screenshots.sh — capture raw App Store scenes from the iOS simulator
# using Pano Owl's NO-PII demo mode (no real photos / accounts / location; the
# Capture scene is a stubbed camera preview over bundled demo imagery, so no
# camera is ever needed).
#
# Usage:
#   ./Tools/capture_screenshots.sh              # iPhone + iPad, en-US + Big 8
#   ./Tools/capture_screenshots.sh iphone       # one device leg
#   ./Tools/capture_screenshots.sh ipad
#   CAP_LOCALES="ja de-DE" ./Tools/capture_screenshots.sh   # subset of locales
#
# Writes PNGs to screenshots/<rawKey>/ (en-US) and screenshots/<rawKey>/<locale>/.
# A locale directory uploads as that locale's COMPLETE set (the uploader deletes
# first), so every locale gets every scene. Framing (Monkr) + ASC upload are
# handled by Rocket / ../_shared/update-screenshots.sh.
#
# The rig uses its OWN simulators (created on first use, never shared with other
# apps' rigs) and shuts them down when it exits, pass or fail.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "${ROOT}/../_shared/screenshots/capture-lib.sh"

SCHEME="PanoOwl"
BUNDLE="com.blainemiller.OwlPano"
PRODUCT="Pano Owl.app"            # PRODUCT_NAME since 2.5.2
DD="${PANOOWL_SHOTS_DD:-/private/tmp/panoowl-shots-dd}"   # outside iCloud
IPHONE_NAME="PanoOwl Shots iPhone 18 Pro Max"
IPHONE_TYPE="iPhone 18 Pro Max"
IPAD_NAME="PanoOwl Shots iPad Pro 13"
IPAD_TYPE="iPad Pro 13-inch (M5)"
export CAP_APP_NAME="Pano Owl"
# 24-hour locales draw the pinned clock as "09:41".
export CAP_STATUSBAR_ALLOW="${CAP_STATUSBAR_ALLOW:-09:41}"
LOCALES="en-US ${CAP_LOCALES:-zh-Hans ja ko de-DE fr-FR es-ES pt-BR it}"
[ "${CAP_LOCALES:-}" = "big8" ] && LOCALES="en-US $CAP_BIG8_LOCALES"
APP=""
BOOTED=()
ISLAND_CHECK=0

on_exit() {
  local rc=$?
  for u in "${BOOTED[@]:-}"; do
    [ -n "$u" ] && xcrun simctl shutdown "$u" >/dev/null 2>&1 || true
  done
  exit "$rc"
}
trap on_exit EXIT

# Dedicated simulator by NAME (created from the device type if missing).
own_sim() {  # <name> <device type name>
  local name="$1" dtype="$2" udid
  udid=$(xcrun simctl list devices -j | python3 -c "
import json, sys
for devs in json.load(sys.stdin)['devices'].values():
    for d in devs:
        if d['name'] == '$name' and d.get('isAvailable', True): print(d['udid']); sys.exit(0)
")
  if [ -z "$udid" ]; then
    local tid
    tid=$(xcrun simctl list devicetypes -j | python3 -c "
import json, sys
for t in json.load(sys.stdin)['devicetypes']:
    if t['name'] == '$dtype': print(t['identifier']); sys.exit(0)
sys.exit('no device type $dtype')
")
    udid=$(xcrun simctl create "$name" "$tid" com.apple.CoreSimulator.SimRuntime.iOS-27-0)
  fi
  echo "$udid"
}

build_app() {
  echo "▶ Generating Xcode project + building for the simulator…"
  ( cd "${ROOT}" && xcodegen generate >/dev/null )
  # arm64 only — the lean opencv2.xcframework simulator slice is arm64-only.
  xcodebuild -project "${ROOT}/PanoOwl.xcodeproj" -scheme "${SCHEME}" \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "${DD}" \
    CODE_SIGNING_ALLOWED=NO ARCHS=arm64 ONLY_ACTIVE_ARCH=NO build >"${DD}.log" 2>&1 \
    || { echo "✗ build failed — see ${DD}.log" >&2; exit 1; }
  APP="${DD}/Build/Products/Debug-iphonesimulator/${PRODUCT}"
  [ -d "${APP}" ] || { echo "✗ build produced no ${PRODUCT}" >&2; exit 1; }
}

# System language + region for the whole simulator, then reboot so SpringBoard
# and system chrome pick it up. A reboot can drop appearance and status-bar
# overrides, so both are reapplied here. Pano Owl is dark by design; the
# system appearance is pinned light so every locale renders identically.
set_system_language() {  # <udid> <asc locale>
  local udid="$1" loc="$2" lang region
  case "$loc" in
    en-US)   lang="en";      region="en_US" ;;
    zh-Hans) lang="zh-Hans"; region="zh_CN" ;;
    pt-BR)   lang="pt-BR";   region="pt_BR" ;;
    it)      lang="it";      region="it_IT" ;;
    ja)      lang="ja";      region="ja_JP" ;;
    ko)      lang="ko";      region="ko_KR" ;;
    *)       lang="${loc%%-*}"; region="${loc//-/_}" ;;
  esac
  xcrun simctl boot "$udid" >/dev/null 2>&1 || true   # defaults needs a live device
  xcrun simctl bootstatus "$udid" >/dev/null
  xcrun simctl spawn "$udid" defaults write -g AppleLanguages -array "$lang"
  xcrun simctl spawn "$udid" defaults write -g AppleLocale -string "$region"
  xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
  xcrun simctl boot "$udid"
  xcrun simctl bootstatus "$udid" >/dev/null
  xcrun simctl ui "$udid" appearance light
  cap_clean_statusbar "$udid" "$BUNDLE"
}

# Keep a frame only once two captures agree: a tab/cover transition or a
# still-loading grid never ships.
settled_shot() {  # <udid> <out.png>
  local udid="$1" out="$2" tries=0
  local a="${TMPDIR:-/tmp}/.panoowl-a-$$.png" b="${TMPDIR:-/tmp}/.panoowl-b-$$.png"
  sleep 3
  xcrun simctl io "$udid" screenshot "$a" >/dev/null 2>&1
  while :; do
    sleep 1.5
    xcrun simctl io "$udid" screenshot "$b" >/dev/null 2>&1
    if python3 "${ROOT}/Tools/frames_settled.py" "$a" "$b" >/dev/null; then break; fi
    mv -f "$b" "$a"
    tries=$((tries + 1))
    [ "$tries" -ge 12 ] && { echo "  ✗ $(basename "$out") never settled" >&2; return 1; }
  done
  rm -f "$a" "$b"
  cap_screenshot "$udid" "$out" 0
  # The Dynamic Island is normally absent from simulator screenshots; when a
  # system activity is live it is drawn as a solid black pill. Wait it out.
  local n=0
  while [ "$ISLAND_CHECK" = 1 ] && python3 "${ROOT}/Tools/frames_settled.py" --island "$out" >/dev/null; do
    n=$((n + 1))
    [ "$n" -ge 8 ] && { echo "  ✗ $(basename "$out") Dynamic Island never cleared" >&2; return 1; }
    sleep 4
    cap_screenshot "$udid" "$out" 0
  done
}

capture_device() {  # <udid> <rawKey>
  local sim="$1" key="$2" first=1
  BOOTED+=("$sim")
  ISLAND_CHECK=0
  if [ "$key" = "ipad-13" ]; then
    # iPadOS draws the tab bar in the top strip ("Library", "Stitch"…), which
    # the OCR status-bar guard reads as a leak on every frame. Frames from this
    # leg are checked by eye on the contact sheet instead.
    export CAP_STATUSBAR_GUARD=0
  else
    export CAP_STATUSBAR_GUARD=1
    ISLAND_CHECK=1
  fi
  for LOC in ${LOCALES}; do
    local out="${SHOTS_OUT:-${ROOT}/screenshots}/${key}"
    [ "$LOC" != "en-US" ] && out="${out}/${LOC}"
    mkdir -p "${out}"
    echo "  — ${key} ${LOC}"
    set_system_language "$sim" "$LOC"
    if [ "$first" = 1 ]; then
      xcrun simctl uninstall "$sim" "$BUNDLE" >/dev/null 2>&1 || true
      xcrun simctl install "$sim" "$APP"
      first=0
    fi
    # shellcheck disable=SC2046
    local largs=( $(cap_locale_args "$LOC") )
    [ "$LOC" = "en-US" ] && largs=( -AppleLanguages "(en)" -AppleLocale en_US )
    shoot() {  # <name> <launch args…>
      local name="$1"; shift
      xcrun simctl terminate "$sim" "$BUNDLE" >/dev/null 2>&1 || true
      xcrun simctl launch "$sim" "$BUNDLE" "$@" "${largs[@]}" >/dev/null
      settled_shot "$sim" "${out}/${name}.png"
    }
    # ASC shows scenes in filename order — the mid-capture HERO SHOT goes first.
    # (No About scene: it is support links, not a feature.)
    shoot 01-capture -PanoOwlTab capture -PanoOwlDemo capture
    shoot 02-viewer  -PanoOwlDemo 360
    shoot 03-library -PanoOwlTab library
    shoot 04-stitch  -PanoOwlTab stitch
    xcrun simctl terminate "$sim" "$BUNDLE" >/dev/null 2>&1 || true
  done
  cap_clear_statusbar "$sim"
  xcrun simctl shutdown "$sim" >/dev/null 2>&1 || true
  echo "✔ ${key}"
}

LEG="${1:-all}"
[ "${SKIP_BUILD:-0}" = 1 ] && APP="${DD}/Build/Products/Debug-iphonesimulator/${PRODUCT}" || build_app
if [ "$LEG" = "all" ] || [ "$LEG" = "iphone" ]; then
  capture_device "$(own_sim "$IPHONE_NAME" "$IPHONE_TYPE")" "iphone-6.9"
fi
if [ "$LEG" = "all" ] || [ "$LEG" = "ipad" ]; then
  capture_device "$(own_sim "$IPAD_NAME" "$IPAD_TYPE")" "ipad-13"
fi
