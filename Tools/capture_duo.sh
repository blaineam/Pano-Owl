#!/usr/bin/env bash
#
# Captures Pano Owl on the iPhone Duo: the COVER panel (1398x2034) and the INNER panel
# (2853x2007 landscape when unfolded) — App Store slot APP_IPHONE_DUO.
#
# Mirrors the iPhone leg of Tools/capture_screenshots.sh: same NO-PII demo-mode launch
# arguments (-PanoOwlTab / -PanoOwlDemo), same scenes, same light system appearance. Each
# scene is shot ONCE, on the panel DUO_PLAN in .local-screenshots.conf assigns it
# (opened = inner, folded = cover).
#
# PRECONDITION: two booted iPhone Duo simulators, one folded (cover live) and one unfolded
# (inner live). A fresh boot always comes up folded and the fold cannot be scripted, so unfold
# one in Xcode's device hub once; this script never boots, reboots or shuts a Duo sim down
# (that would drop the posture). See _shared/screenshots/capture-lib.sh (cap_duo_*).
#
# Differences from the iPhone rig: no system-language reboot (locales use -AppleLanguages /
# -AppleLocale launch arguments only); the Dynamic Island / frames_settled checks are not used
# (the Duo has no island) — each scene just gets a generous settle before the shot.
#
# Output: screenshots/iphone-duo-cover/ and screenshots/iphone-duo-inner/
#         (+ <locale>/ subdirs when CAP_LOCALES is set — launch arguments only).
# Env:    CAP_SKIP_CLEAN=1   keep existing frames (e.g. to add one locale without wiping others)
# Usage:  ./Tools/capture_duo.sh
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT"

# Walk up to the Apps root (the fixed depth breaks inside a git worktree).
_d="$PROJECT_ROOT"
while [ "$_d" != "/" ]; do
    [ -d "$_d/_shared/screenshots" ] && break
    _d="$(dirname "$_d")"
done
# shellcheck disable=SC1091
source "$_d/_shared/screenshots/capture-lib.sh"

SCHEME="PanoOwl"
BUNDLE_ID="com.blainemiller.OwlPano"
export CAP_APP_NAME="Pano Owl"
# 24-hour locales draw the pinned clock as "09:41".
export CAP_STATUSBAR_ALLOW="${CAP_STATUSBAR_ALLOW:-09:41}"
export CAP_STATUSBAR_STRIP=0.032   # wide panels: keep the OCR leak band shallow
OUT_DIR="$PROJECT_ROOT/screenshots"

# The plan (DUO_PLAN=(01:cover 02:inner ...)) lives in .local-screenshots.conf.
# shellcheck disable=SC1091
source "$PROJECT_ROOT/.local-screenshots.conf"
plan_posture() { local e; for e in "${DUO_PLAN[@]}"; do [ "${e%%:*}" = "$1" ] && { echo "${e##*:}"; return; }; done; }

# nn|file|launch args — identical to the shoot calls in capture_screenshots.sh
SCENES=(
  "01|01-capture|-PanoOwlTab capture -PanoOwlDemo capture"
  "02|02-viewer|-PanoOwlDemo 360"
  "03|03-library|-PanoOwlTab library"
  "04|04-stitch|-PanoOwlTab stitch"
)

( cd "$PROJECT_ROOT" && xcodegen generate >/dev/null )
# cap_duo_prepare builds for a concrete Duo sim destination (active arch = arm64 on this Mac),
# which satisfies the arm64-only opencv2 simulator slice without the iPhone rig's ARCHS override.
cap_duo_prepare "PanoOwl.xcodeproj" "$SCHEME" "$BUNDLE_ID" \
    "$HOME/Library/Developer/Xcode/DerivedData/panoowl-shots-duo"

if [ -z "${CAP_SKIP_CLEAN:-}" ]; then
    for POSTURE in cover inner; do rm -rf "${OUT_DIR:?}/iphone-duo-$POSTURE"; done
fi
for POSTURE in cover inner; do mkdir -p "$OUT_DIR/iphone-duo-$POSTURE"; done

capture_locale() {  # capture_locale <locale or "" for the English base>
    local locale="$1" entry nn rest file args posture udid dir
    local largs=( -AppleLanguages "(en)" -AppleLocale en_US )
    # shellcheck disable=SC2207
    [ -n "$locale" ] && largs=($(cap_locale_args "$locale"))
    echo "  — ${locale:-en-US}"
    for entry in "${SCENES[@]}"; do
        nn="${entry%%|*}"; rest="${entry#*|}"; file="${rest%%|*}"; args="${rest#*|}"
        posture="$(plan_posture "$nn")"
        [ -n "$posture" ] || { echo "  ✗ scene $nn is not in DUO_PLAN" >&2; return 1; }
        udid="$(cap_duo_udid "$posture")"
        dir="$OUT_DIR/iphone-duo-$posture"; [ -n "$locale" ] && dir="$dir/$locale"; mkdir -p "$dir"
        cap_terminate_foreign "$udid" "$BUNDLE_ID"
        xcrun simctl terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
        # shellcheck disable=SC2086
        xcrun simctl launch "$udid" "$BUNDLE_ID" $args "${largs[@]}" >/dev/null
        sleep 8   # Metal scenes / demo panorama / stitch preview settle (the Mac is often loaded)
        cap_duo_shot "$posture" "$dir/$file.png" 3
        echo "  iphone-duo-$posture/${locale:+$locale/}$file.png"
    done
}

capture_locale ""
# Localized sets (CAP_LOCALES=big8 or a space list): launch arguments only — a system-language
# change needs a reboot, which would drop the unfolded posture.
for LOCALE in $(cap_locales); do capture_locale "$LOCALE"; done

for POSTURE in cover inner; do
    xcrun simctl terminate "$(cap_duo_udid "$POSTURE")" "$BUNDLE_ID" >/dev/null 2>&1 || true
done
echo "✓ Duo captures: $OUT_DIR/iphone-duo-{cover,inner}"
