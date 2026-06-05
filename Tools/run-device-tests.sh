#!/usr/bin/env zsh
# Run Pano Owl's on-DEVICE test suite (PanoOwlTests) against a connected iPhone.
#
# Why on-device and not just `swift test`: the stitch pipeline runs on the GPU,
# and the GPU's pixel-format behavior differs between the Mac and an iPhone — the
# "only the blue channel" bug passed every host/sim test yet was wrong on hardware.
# These tests run the real engine on the real GPU and assert the OUTPUT PIXELS are
# correct (right colour channels, non-blank), which is the only thing that proves
# it'll actually work on a device.
#
# Usage:  Tools/run-device-tests.sh
# Env:    ASC_API_ISSUER_ID + ~/.appstoreconnect/private_keys/AuthKey_<key ID>.p8
#         (already exported from ~/.zshrc) for automatic signing on device.
set -euo pipefail
cd "$(dirname "$0")/.."

TEAM_ID="8ZVSPZYSVF"
KEY_ID="${ASC_API_KEY_ID:?set it to your App Store Connect key ID}"
DD="/tmp/panoowl-dd"            # build OUTSIDE iCloud-synced Documents (FinderInfo
                               # xattrs the file provider stamps break codesign).

echo "▸ Regenerating project + cleaning detritus…"
find . -name '.DS_Store' -not -path './build/*' -delete 2>/dev/null || true
xattr -cr PanoOwl PanoOwlTests 2>/dev/null || true
xcodegen generate >/dev/null

echo "▸ Locating a connected iOS device…"
DEST_ID=$(xcodebuild -showdestinations -project PanoOwl.xcodeproj -scheme PanoOwl 2>/dev/null \
  | grep -E 'platform:iOS, arch:arm64, id:[0-9A-Fa-f-]+' | grep -v Simulator | head -1 \
  | sed -E 's/.*id:([0-9A-Fa-f-]+).*/\1/')
if [[ -z "${DEST_ID:-}" ]]; then
  echo "✗ No connected iOS device found. Plug in + unlock your iPhone and retry." >&2
  exit 1
fi
echo "  device: $DEST_ID"

echo "▸ Building + running PanoOwlTests on device…"
set -x
xcodebuild test \
  -project PanoOwl.xcodeproj -scheme PanoOwl \
  -destination "platform=iOS,id=$DEST_ID" \
  -derivedDataPath "$DD" \
  -only-testing:PanoOwlTests \
  -allowProvisioningUpdates \
  -authenticationKeyPath "$HOME/.appstoreconnect/private_keys/AuthKey_${KEY_ID}.p8" \
  -authenticationKeyID "$KEY_ID" \
  -authenticationKeyIssuerID "$ASC_API_ISSUER_ID" \
  DEVELOPMENT_TEAM="$TEAM_ID" CODE_SIGN_STYLE=Automatic \
  | grep -aiE 'passed after|failed|Test (run|case|Suite)|TEST (SUCCEEDED|FAILED)|error:' || true
