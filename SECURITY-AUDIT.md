# Security Audit

- **Last audit:** 2026-12-09 (AI-assisted, Claude, iterative loop)
- **Audited commit:** 87664b8 (main at start); fixes on branch sec-audit-2026-12
- **Result:** clean after 2 passes (static review only; nothing built or run)
- **Method:** see AUDIT-PROMPT.md template (checklist + fix-until-clean loop)

## Findings fixed
| # | Severity | Area | Summary | Fix commit |
|---|----------|------|---------|------------|
| 1 | Low | Untrusted file parsing | TIFF header values (width, height, strip offsets/counts, rowsPerStrip) fed unchecked Int arithmetic in `CorrectionSource.tiffLayout`; a crafted TIFF could trap (crash). Now bounded, oversize files fall to the ImageIO path. | security commit on branch |
| 2 | Low | Untrusted file parsing | PNG metadata insert read an `eXIf` chunk by untrusted length (up-front allocation). Now seeks. | same |
| 3 | Info | Path handling | Resumable job manifest frame names are restricted to plain filenames. | same |

## Accepted risks (do not re-raise)
- `UIFileSharingEnabled` / open-in-place: intentional, finished panoramas are user-visible in Files.
- `stitch-diag.log` / `capture-diag.log` in Documents: stage and timing traces, no secrets or PII; used for OOM diagnosis.
- `Legacy/` (CocoaPods SwiftyGif, old OpenCV demo) is not part of any shipped target.

## Verified clean
- Secrets: none in tree or in git history (key, token and private-key patterns).
- No networking code, no ATS exceptions, no URL schemes, no WebViews, no Keychain use.
- Entitlements minimal (iOS: GPU background task only; macOS: sandbox + user-selected files + Pictures).
- ARWorldMap unarchived with secure `unarchivedObject(ofClass:)`.
- OpenCV source tarball is SHA-256 pinned in `CVPrebuilt/build-opencv-xcframework.sh`; the xcframework is built from source, not vendored.
- CVBridge takes decoded pixel buffers only; image decoding is delegated to ImageIO.

## Owner action required
- `ci_scripts/ci_post_clone.sh` installs xcodegen/cmake/ninja via unpinned `brew install`. Accepting this is a supply-chain tradeoff; pin versions if you want it tightened.
- MillerKit is resolved with `from: "1.1.0"` (own repo); consider committing Package.resolved if reproducible builds matter (currently gitignored).

## History
| Date | Commit | Passes | Result |
|------|--------|--------|--------|
| 2026-12-09 | sec-audit-2026-12 | 2 | clean, local only, not built |
