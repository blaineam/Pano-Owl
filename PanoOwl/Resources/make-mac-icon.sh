#!/usr/bin/env bash
#
# Regenerate PanoOwl/Resources/AppIcon.icns from the single 1024 source icon.
#
# The icon the Mac, iPhone and iPad draw is PanoOwl.icon (Icon Composer). This .icns stays only as the
# full-size fallback that App Store validation asks for.
#
# WHY THIS IS A SCRIPT AND NOT AN ASSET CATALOG. Xcode 26's actool emits a
# deliberately minimal legacy .icns for macOS — measured on this project, only
# 16, 16@2x, 128 and 128@2x, because the icon the OS actually draws now comes
# from Assets.car. App Store validation did not get the memo and still requires
# 512pt@2x inside the .icns, which is what rejected build 33:
#
#   ITMS-90236: Missing required icon — the application bundle does not have an
#               icon in ICNS format containing a 512pt x 512pt @2x image
#
# That was verified to be actool's behaviour rather than a bad manifest, by
# compiling a mac-ONLY appiconset with a distinct file per slot in isolation and
# getting the same four sizes back. So the .icns is built here, by iconutil, and
# shipped as a plain resource with CFBundleIconFile pointing at it.
#
# THE ARTWORK ALSO DIFFERS FROM iOS, on purpose. The iOS icon is full-bleed to
# the square, which is correct there because the system masks it. macOS does not
# mask: a full-bleed square would sit in the Dock as a hard-edged tile next to
# every other app's rounded rectangle. So the source is inset to 824/1024 and
# given the platform's ~22% corner radius, which is Apple's macOS icon grid.
#
# Run after changing icon_1024.png, then commit the regenerated AppIcon.icns.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="${HERE}/icon/icon_1024.png"
OUT="${HERE}/AppIcon.icns"
WORK="$(mktemp -d)/AppIcon.iconset"
trap 'rm -rf "$(dirname "${WORK}")"' EXIT

command -v magick >/dev/null || { echo "ERROR: ImageMagick (magick) is required"; exit 1; }
[ -f "${SRC}" ] || { echo "ERROR: missing ${SRC}"; exit 1; }

mkdir -p "${WORK}"

# macOS icon grid: body is 824 of 1024 (100 px margin), corner radius ~22.5% of
# the body. The remaining margin is what the Dock expects to see.
magick -size 824x824 xc:none -draw "roundrectangle 0,0,823,823,185,185" "${WORK}/../mask.png"
magick "${SRC}" -resize 824x824 "${WORK}/../body.png"
magick "${WORK}/../body.png" "${WORK}/../mask.png" -alpha set -compose DstIn -composite "${WORK}/../rounded.png"
magick -size 1024x1024 xc:none "${WORK}/../rounded.png" -gravity center -compose over -composite "${WORK}/../base.png"

emit() { magick "${WORK}/../base.png" -resize "${2}x${2}" "${WORK}/icon_${1}.png"; }
emit 16x16        16;   emit "16x16@2x"     32
emit 32x32        32;   emit "32x32@2x"     64
emit 128x128     128;   emit "128x128@2x"  256
emit 256x256     256;   emit "256x256@2x"  512
emit 512x512     512;   emit "512x512@2x" 1024

iconutil -c icns "${WORK}" -o "${OUT}"
echo "✔ wrote ${OUT}"

# Fail loudly if the required 512pt@2x (ic10) is absent — the whole point.
python3 - "$OUT" <<'PY'
import struct, sys
d = open(sys.argv[1], 'rb').read()
assert d[:4] == b'icns', "not an icns"
off, kinds = 8, []
while off < len(d) - 8:
    t = d[off:off+4].decode('latin1')
    n = struct.unpack('>I', d[off+4:off+8])[0]
    kinds.append(t)
    if n < 8: break
    off += n
missing = [k for k in ('ic04','ic11','ic05','ic12','ic07','ic13','ic08','ic14','ic09','ic10')
           if k not in kinds]
if missing:
    print(f"ERROR: icns is missing {missing} (ic10 is the 512pt@2x App Store requires)")
    sys.exit(1)
print("  contains every size including ic10 (512pt@2x)")
PY
