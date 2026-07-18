// Knox 🦊 audit config for Pano Owl — an on-device panorama stitcher. A Swift
// engine package (PanoKit) wraps a lean OpenCV build through a hand-written C++
// bridge, drives Metal compute shaders for warp/blend/HDR/tonemap, and reads and
// writes GPano/XMP + EXIF/GPS metadata. There is no network service and no
// account.
//
// Resolved by `knox audit "Pano Owl"`. This file lives WITH the repo so the
// audit surface travels with the code.
//
// The risk here is NOT confidentiality of secrets — there are none. It is memory
// safety and resource discipline while processing untrusted image files, across
// a C++ boundary, on the GPU, in a background task that Apple will jetsam.

export default {
  project: 'Pano Owl',
  root: '.',

  scope: [
    'PanoKit/Sources/CVBridge',      // the C++ shim over OpenCV — the single most dangerous file in the repo
    'PanoKit/Sources/PanoStitch',    // registration/warp/blend orchestration + tile manager (the CVBridge caller)
    'PanoKit/Sources/PanoMetal',     // Metal buffer/texture allocation, shader dispatch, .metal sources
    'PanoKit/Sources/PanoVision',    // Vision / Core Image fast path incl. RAW decode of untrusted files
    'PanoKit/Sources/PanoMetadata',  // GPano/XMP + EXIF/GPS parse AND write (untrusted in, user-private out)
    'PanoKit/Sources/PanoCore',      // project model, job queue, pipeline graph, on-disk project store
    'PanoKit/Sources/PanoCapture',   // CoreMotion capture guidance + frame scoring
    'PanoOwl/Sources/UI/Stitch',     // background/continued-processing stitch runner + import paths
    'PanoOwl/Sources/UI/Capture',    // camera capture (iOS)
    'PanoOwl/Sources/App/Intents',   // App Intents / Shortcuts — external, headless entry points
    'PanoOwl/Resources/Info.plist',
    'PanoOwl/Resources/PanoOwl.entitlements',
    'PanoOwl/Resources/PanoOwl-macOS.entitlements',
  ],

  focusAreas: [
    'memory-safety',      // #1: C++ interop, raw pointers, Metal buffers, image dimension arithmetic
    'input-validation',   // untrusted JPEG/HEIC/RAW/XMP from Photos, Files, AirDrop, Shortcuts
    'resource-exhaustion',// gigapixel canvases, tile counts, integer overflow in w*h*bpp, jetsam
    'business-logic',     // pipeline/job-queue state, partial-result handling
    'privacy',            // GPS/EXIF carried from source frames into the exported panorama
    'platform',           // background-GPU entitlement, sandbox, file access
  ],

  threatModel: `
    Deployment reality: Pano Owl is a local, offline image processor. No server,
    no account, no credentials, no network protocol of its own. The attacker's
    only channel is A FILE — and that channel reaches C++ and the GPU.

    Attacker capabilities:
      - Supplies arbitrary image files: a crafted JPEG/HEIC/RAW/TIFF or a hostile
        XMP/EXIF block, delivered through the photo library, Files, AirDrop, a
        share sheet, or an App Intent. It fully controls dimensions, channel
        counts, EXIF orientation, colour profiles, and metadata lengths.
      - Supplies a mismatched or adversarial SET of frames (thousands of images,
        wildly different sizes, degenerate overlaps, grid-aliased scenes) to push
        the stitcher into pathological allocation and iteration.
      - Can invoke stitching headlessly via Shortcuts / App Intents, including
        the background continued-processing GPU task, where nobody is watching
        and the OS is quicker to kill the process.

    Trust boundaries:
      - Swift ⇄ C++ at CVBridge. The bridge deliberately exposes only a narrow C
        API so no OpenCV type crosses into Swift — but every buffer, length and
        dimension handed across it is untrusted. Audit the CALLERS as hard as the
        bridge: a correct C API called with an unvalidated size is still a heap
        overflow.
      - CPU ⇄ GPU in PanoMetal: buffer lengths, threadgroup sizing, and texture
        descriptors derived from image dimensions. An out-of-bounds shader index
        or an undersized MTLBuffer is a memory-safety bug, not a rendering bug.
      - The file/metadata boundary in PanoMetadata (parsing untrusted XMP, and
        writing metadata the user may not intend to publish).

    Crown jewels:
      - Memory safety of the whole image path. A crafted file must not produce an
        out-of-bounds read/write, a use-after-free of a CVPixelBuffer or MTLBuffer,
        or an integer overflow in width*height*bytesPerPixel that under-allocates.
      - Availability: the app must fail cleanly, not OOM-kill or hang, on hostile
        or merely enormous inputs. Unbounded allocation driven by attacker-chosen
        dimensions IS a finding here, especially on the background-GPU path.
      - The user's location privacy: source frames carry GPS. Whether it is
        propagated into the exported panorama must be a deliberate, documented
        choice — silent leakage into a shared file is a real finding.
      - Correct scoping of the background-GPU entitlement — it must not be
        reachable in a way the user did not initiate.
  `,

  acceptedRisks: [
    { id: 'accepted.no-network-no-secrets', note: 'Pano Owl has no backend, no account, no API key, and no analytics. Findings premised on auth, session management, transport security, or server-side authz do not apply.' },
    { id: 'accepted.vendored-opencv', note: 'OpenCV is vendored as a prebuilt lean xcframework (CVPrebuilt/build-opencv-xcframework.sh) and is NOT Pano Owl source. Do not file generic "OpenCV has CVEs" findings. DO audit CVBridge and its callers: unvalidated dimensions/strides, missing null and error checks, mismatched buffer lifetimes, and anything that lets an image header drive an allocation size unchecked.' },
    { id: 'accepted.cxx-interop-by-design', note: 'A C++ bridge is a deliberate architectural choice (the stitching algorithms only exist in OpenCV). "Uses unsafe C++ interop" is not itself a finding — a specific unchecked pointer, length, or lifetime at that boundary is.' },
    { id: 'accepted.background-gpu-entitlement', note: 'com.apple.developer.background-tasks.continued-processing.gpu is required for the Shortcuts background stitch and is granted on the App ID. Its presence is expected; flag only unsafe or user-uninitiated use of it.' },
    { id: 'accepted.gpu-nondeterminism', note: 'Floating-point differences between the CPU and Metal backends are expected and are covered by parity tests with tolerances; numeric drift is a correctness/QA matter, not a security finding.' },
  ],

  contextDocs: [
    'README.md',
    'CHANGELOG.md',
  ],
};
