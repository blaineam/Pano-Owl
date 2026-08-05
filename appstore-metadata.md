# Pano Owl — App Store metadata

<!-- Pulled from App Store Connect. Edit, then: rocket meta Pano Owl -->

## name
Pano Owl

## subtitle
Stitch any panorama, in 360

## description
Pano Owl is the one-stop shop for panoramas — capture, stitch, correct, and view in immersive 360°. Rebuilt from the ground up on a modern Metal pipeline, it reliably combines any number of photos into a single seamless panorama while preserving the quality of your originals.

PRO-GRADE CAPTURE
• AR-guided capture anchors a target grid in space around you — pan to each dot and the frame fires automatically when you're locked on.
• Shoot at the full 48 MP of your camera, or pick 24 / 12 MP. Apple ProRAW (DNG) capture keeps true sensor data for every frame.
• HDR bracketing captures 3 exposures per frame; the stitcher blends every exposure layer into one 16-bit panorama.
• A live hold-still meter shows your movement during each shot — and discards the frame if you drift, so soft frames never sneak in.
• Pivot in place for spherical panoramas, or slide along a wall, floor, or ceiling for flat planar mosaics — all six directions.
• Rig Guide mode for camera rigs: the phone rides your DSLR or mirrorless and draws a grid sized to YOUR lens and sensor while you fire the real camera.
• Choose any lens — including telephoto — to capture super-fine detail. On-device blur detection re-shoots soft frames on the spot.

RELIABLE STITCHING
• Planar, cylindrical, and true 360° spherical (equirectangular) projections.
• Partial panoramas and full 360 — stitch whatever arc you shoot.
• Gigapixel-class results: the streaming engine composes and exports panoramas far larger than device memory, with no resolution cap.
• HDR exposure fusion, deghosting for moving subjects, and per-frame exposure matching for seamless blends.
• Detect and stitch multiple separate panoramas from one mixed set of photos.

VIEW & SHARE
• Immersive in-app 360 viewer — look around by dragging or moving your device. Partial panoramas occupy exactly their slice of the sphere.
• Open any panorama from your photo library to view in 360.
• visionOS-ready exports: the complete 360 metadata set (GPano projection, dimensions, and pose) is embedded losslessly with EXIF and GPS intact — Photos, web viewers, and Apple Vision Pro panorama environments recognize every export as a 360.

AUTOMATE WITH SHORTCUTS
• Stitch panoramas straight from the Shortcuts app: photos in, finished panorama file out — with projection, export preset, ghost reduction, and auto-crop options, and live progress while it runs.
• Script your defaults with Get/Set Setting and discover output options with Get Export Presets.

PERFECT IT
• One-tap auto-crop finds the largest clean rectangle — no black edges, ever.
• Straighten the horizon, drag the corners to correct distortion, and fine-tune the crop.
• Turn a video into a panorama — Pano Owl extracts the cleanest frames for you.

Whether you're capturing a sweeping landscape, a full 360 of a room, or a gigapixel cityscape, Pano Owl makes it effortless.

## keywords
panorama,360,stitch,equirectangular,photo sphere,hdr,gigapixel,proraw,pano,landscape,virtual tour

## promotional_text
Rebuilt on Metal: AR-guided capture at 48 MP or ProRAW, HDR layer stitching, gigapixel output with no resolution cap, true 360° panoramas, immersive viewer.

## whats_new
Faster, cooler, and far more reliable on big panoramas:

• Large stitches finish. The blend used to grow with the number of overlapping frames and could be shut down by the system partway through a big capture. Memory per tile is now bounded, so multi-hundred-megapixel panoramas run to completion.

• Much faster and noticeably cooler. A 16-frame panorama was decoding the same photos over a thousand times; now each is read once. The image engine was also being built unoptimised — that's fixed, which speeds up every stitch on every device.

• "Auto-crop edges" actually crops now. The switch had no effect on the final panorama.

• Adjust edits at full resolution. Corrections used to quietly work on a smaller copy of very large panoramas; now the whole thing is edited at full size, in one resampling pass instead of four, so it also comes out a touch sharper. 16-bit panoramas stay 16-bit.

• Capture tells you how steady to be for the scene you're in. How much a small step matters depends entirely on how close the nearest subject is — a few centimetres is nothing across a valley and a lot in front of a fence. The guide now measures the closest thing in view and shows the drift that scene can tolerate, before it costs you the shot.

Thanks for flying with Pano Owl.

## marketing_url
https://wemiller.com/apps/pano-owl/

## support_url
https://wemiller.com

## privacy_policy_url
https://wemiller.com/privacy/

## review_notes
No account, sign-in, or purchase is required. Everything runs on-device; no server component.

Quick test path (no tripod needed):
1) Stitch tab → "Choose Photos" → select 3+ overlapping photos (any panorama-style sweep of a room or landscape works; ~30% overlap between neighbors). The stitch runs on-device and shows progress, then presents the result with projection options (Planar / Cylindrical / Spherical), Adjust (auto-crop, straighten), Save, and "View in 360".
2) Capture tab → grant camera access → tap the shutter once to anchor the grid, then pan slowly between the purple dots; frames fire automatically when locked on. Tap "Stitch N Frames" when done.
3) Capture settings (gear icon) expose resolution (12/24/48 MP), Apple ProRAW, and HDR options.

Camera and (optional) location permissions are requested with purpose strings. Location is only embedded in exported panoramas as standard EXIF/GPano metadata if granted; denying it changes nothing else.

## review_first_name
Blaine

## review_last_name
Miller

## review_phone
+16616177188

## review_email
blaine@wemiller.com
