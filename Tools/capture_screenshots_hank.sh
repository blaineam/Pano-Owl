#!/usr/bin/env bash
#
# The same captures as capture_screenshots.sh, driven by Hank (see _shared/screenshots/hank-capture.sh):
# four scenes, settled frames, Dynamic-Island wait, per-locale system language: Tools/panoowl.shots.json.
# Usage: ./Tools/capture_screenshots_hank.sh [iphone|ipad]      CAP_LOCALES="ja de-DE" for a subset
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT_ROOT="$ROOT"
cd "$ROOT"
# shellcheck disable=SC1091
source "$ROOT/../_shared/screenshots/hank-capture.sh"

BUNDLE_ID="com.blainemiller.OwlPano"
SCHEME="PanoOwl"
PROJECT="PanoOwl.xcodeproj"
DEVICES=(
    "PanoOwl Shots iPhone 18 Pro Max|iPhone 18 Pro Max:iphone-6.9"
    "PanoOwl Shots iPad Pro 13|iPad Pro 13-inch (M5):ipad-13"
)
SCENES_FILE="Tools/panoowl.shots.json"
XCODEGEN=1
UNINSTALL_FIRST=1
DD="${PANOOWL_SHOTS_DD:-/private/tmp/panoowl-shots-dd}"   # outside iCloud
PRODUCT="Pano Owl.app"
case "${1:-all}" in iphone) export CAP_DEVICES="iphone-6.9";; ipad) export CAP_DEVICES="ipad-13";; esac
# every listing locale by default, as the shell script does
[ -z "${CAP_LOCALES+x}" ] && export CAP_LOCALES=big8   # unset = every listing locale; set to "" for English only

# arm64 only: the lean opencv2.xcframework simulator slice is arm64-only, so this app builds once and installs on each device.
HANK_BUILT=0
hank_build_install() {
    if [ "$HANK_BUILT" = 0 ]; then
        xcodebuild -project "$ROOT/PanoOwl.xcodeproj" -scheme "$SCHEME" -destination 'generic/platform=iOS Simulator' \
            -derivedDataPath "$DD" CODE_SIGNING_ALLOWED=NO ARCHS=arm64 ONLY_ACTIVE_ARCH=NO build >"$DD.log" 2>&1 \
            || { echo "✗ build failed — see $DD.log" >&2; return 1; }
        HANK_BUILT=1
    fi
    local app="$DD/Build/Products/Debug-iphonesimulator/$PRODUCT"
    [ -d "$app" ] || { echo "✗ build produced no $PRODUCT" >&2; return 1; }
    xcrun simctl bootstatus "$1" -b >/dev/null 2>&1 || true
    xcrun simctl install "$1" "$app"
}
hank_capture
