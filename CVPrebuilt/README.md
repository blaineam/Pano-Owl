# CVPrebuilt — lean OpenCV binary for PanoKit

`PanoKit/Sources/CVBridge` links a **lean** `opencv2.xcframework` for the one job
OpenCV is uniquely good at: robust N-image registration + bundle adjustment +
seam finding. Everything per-pixel (warp, blend, HDR, tone-map) runs in Metal, so
we strip OpenCV down to just the geometry modules.

## Build it

```bash
./build-opencv-xcframework.sh            # uses OPENCV_VERSION (default pinned)
```

This writes `opencv2.xcframework/` here (gitignored — it's large). The pinned
version + kept module list inside the script are the reproducible source of truth.

## Wiring (Step 2)

1. Run the build script to produce `opencv2.xcframework`.
2. In `PanoKit/Package.swift`:
   - add `.binaryTarget(name: "opencv2", path: "../CVPrebuilt/opencv2.xcframework")`
   - add `opencv2` to `CVBridge`'s dependencies
   - flip the `PANO_CV_STUB` define from `"1"` to `"0"`
3. Replace the stubbed bodies in `PanoCVBridge.cpp` with the real `cv::detail::`
   pipeline. No Swift changes — the C API is unchanged.

CI (`ci_scripts/ci_post_clone.sh`) runs the build script before the Xcode build so
Xcode Cloud has the binary.

> Note: do **not** apply `BUILD_LIBRARY_FOR_DISTRIBUTION` to consumers of this
> binary — it's a C++/Obj-C++ framework, and that flag has broken module
> verification on sibling projects (see the Ari MLX XCFramework notes).
