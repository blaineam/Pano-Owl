# Security Audit

- **Last audit:** 2026-12-09 (AI-assisted, Claude, iterative loop)
- **Audited commit:** 87664b8 (main at start); fixes on branch sec-audit-2026-12
- **Result:** clean after 2 passes, then an independent second audit (3 passes, 7 further findings, final pass clean). Static review; the new parser tests were run in an isolated SwiftPM harness, nothing else built.
- **Method:** see AUDIT-PROMPT.md template (checklist + fix-until-clean loop)

## Findings fixed
| # | Severity | Area | Summary | Fix commit |
|---|----------|------|---------|------------|
| 1 | Low | Untrusted file parsing | TIFF header values (width, height, strip offsets/counts, rowsPerStrip) fed unchecked Int arithmetic in `CorrectionSource.tiffLayout`; a crafted TIFF could trap (crash). Now bounded, oversize files fall to the ImageIO path. | security commit on branch |
| 2 | Low | Untrusted file parsing | PNG metadata insert read an `eXIf` chunk by untrusted length (up-front allocation). Now seeks. | same |
| 3 | Info | Path handling | Resumable job manifest frame names are restricted to plain filenames. | same |
| 4 | Low | Untrusted file parsing | BigTIFF IFD entry count / tag value count were converted with `Int(UInt64)` before range checks: a count >= 2^63 trapped (crash). Now compared as UInt64 first. (Incomplete in the first fix.) | second-pass commit |
| 5 | Low | Untrusted file parsing | A BigTIFF file shorter than its 16-byte header was read past the end of the buffer (`head.count >= 8` was the only check). | same |
| 6 | Low | Untrusted file parsing | TIFF header could claim more rows than its strips describe; the layout trusted the header. Strip count must now equal ceil(height / rowsPerStrip). | same |
| 7 | Low | Untrusted file parsing | `CorrectionSource.dimensions` returned ImageIO's header-declared size unbounded (a forged PNG claims ~2^31 per side in a few bytes), so `w * h * bytes` in the edit planner / scratch sizing overflowed and trapped. Sides are now capped at 2^24 (the cap `tiffLayout` already used). | same |
| 8 | Low | Untrusted metadata | GPano XMP read from an opened panorama fed unchecked Int/Double arithmetic and canvas allocation in `PanoramaPlacement` (overflow trap, or a canvas of arbitrary height). Parser now rejects out-of-range pixel fields and non-finite angles; the viewer caps the composed canvas; the XMP serializer no longer traps on non-finite angles. | same |
| 9 | Info | Path handling | The pending-capture manifest (`PendingCaptureStore`) used manifest filenames as paths with no check, the same pattern fixed for job manifests in #3. Now plain filenames only (job manifests also refuse empty names). | same |
| 10 | Info | Hardening | EXIF `FocalLengthIn35mmFilm` (untrusted) seeded registration unbounded; geotags with non-finite/out-of-range values could trap the EXIF/XMP serializers. Both are now bounded. | same |

Note on the first pass: it shipped no regression tests. `PanoKit/Tests/PanoKitTests/UntrustedInputTests.swift` (hand-built classic/BigTIFF fixtures, forged PNG header, GPano XMP, geotag), plus manifest tests in `PanoOwlTests/`, now cover findings 1 and 3-10; each refusal is paired with an accepted control.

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
| 2026-12-09 | sec-audit-2026-12 (independent rescan) | 3 | 7 further low/info findings fixed, with regression tests; final pass clean |
