#!/usr/bin/env bash
#
# Pano Owl engine-logic coverage gate (ratchet).
#
# Runs the hermetic PanoKit unit suite (`swift test --enable-code-coverage` —
# all of Pano Owl's stitching/guidance/metadata logic lives in the PanoKit SPM
# package; the app target is SwiftUI shell + ARKit/AVFoundation glue with a
# separate device-calibrated suite) and FAILS (exit 1) if Sources line coverage
# drops below MIN_COVERAGE. Raise MIN_COVERAGE as coverage grows; never lower it.
#
# ENGINE-LOGIC coverage = covered/executable lines over PanoKit/Sources only.
# Exclusions are explicit by design — never silent:
#   - Tests/ sources and the SwiftPM-generated test runner (everything not
#     under Sources/ in the llvm-cov export)
#   - the app target (PanoOwl/): SwiftUI view bodies + ARKit/AVCapture camera
#     code — exercised by PanoOwlTests ON DEVICE (Tools/run-device-tests.sh),
#     not unit-testable on the host
#   - the vendored OpenCV binary + CVBridge C++ (no Swift coverage data)
# Note: the suite runs on the macOS host toolchain, so iOS-only-gated source
# lines are invisible here; the device suite covers those paths.
#
# Env:
#   MIN_COVERAGE   gate threshold, integer percent (default: ratchet below)

set -euo pipefail

# ── The ratchet. Only raise, never lower. ──
# Measured 63.97% Sources coverage on 2026-06-11 (after the GPano ImageIO
# round-trip fixtures + normalize_fuse HDR fix landed for 2.1.0).
MIN_COVERAGE="${MIN_COVERAGE:-63}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG="$ROOT/PanoKit"

echo "=== Pano Owl (PanoKit) coverage gate (min ${MIN_COVERAGE}%) ==="

cd "$PKG"
LOG="/tmp/panokit-coverage-$$.log"
if ! swift test --enable-code-coverage > "$LOG" 2>&1; then
    echo "  UNIT TESTS FAILED — log: $LOG"
    tail -30 "$LOG"
    exit 1
fi
echo "  unit suite passed."

COV_JSON="$(swift test --show-codecov-path 2>/dev/null)"
if [ ! -f "$COV_JSON" ]; then
    echo "  coverage JSON not found at: $COV_JSON"
    exit 1
fi

python3 - "$MIN_COVERAGE" "$COV_JSON" << 'PYEOF'
import json, sys
min_cov = float(sys.argv[1])
d = json.load(open(sys.argv[2]))
files = [f for f in d["data"][0]["files"] if "/Sources/" in f["filename"]]
cov = sum(f["summary"]["lines"]["covered"] for f in files)
ex = sum(f["summary"]["lines"]["count"] for f in files)
pct = 100.0 * cov / ex if ex else 0.0
print(f"  Sources line coverage: {pct:.2f}% ({cov}/{ex} lines, {len(files)} files)")
if pct < min_cov:
    print(f"  FAIL: below MIN_COVERAGE={min_cov:.0f}%")
    worst = sorted(files, key=lambda f: f["summary"]["lines"]["percent"])[:8]
    for f in worst:
        print(f"    {f['summary']['lines']['percent']:5.1f}%  {f['filename'].rsplit('/',1)[-1]}")
    sys.exit(1)
print(f"  OK: >= MIN_COVERAGE={min_cov:.0f}%")
PYEOF

rm -f "$LOG"
echo "=== coverage gate passed ==="
