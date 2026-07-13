// PanoCVBridge.h — narrow C API over the lean OpenCV stitching detail pipeline.
//
// This is the ONLY surface OpenCV exposes to the rest of PanoKit. No cv:: types,
// no C++ types — plain C structs and functions so Swift imports it cleanly and the
// Apple-only fast path (PanoVision) can replace it case-by-case later.
//
// Memory model: the caller owns all input buffers for the duration of a call.
// Any buffer returned via an out-pointer is heap-allocated here and must be freed
// with pano_cv_free().

#ifndef PANO_CV_BRIDGE_H
#define PANO_CV_BRIDGE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Camera model used during bundle adjustment.
typedef enum {
    PANO_CAMERA_HOMOGRAPHY = 0, // rotational / nodal capture (perspective)
    PANO_CAMERA_AFFINE     = 1, // planar / scanner capture (6-DOF affine)
} pano_camera_model_t;

/// Output surface / projection the camera params are warped onto.
typedef enum {
    PANO_PROJECTION_PLANAR      = 0,
    PANO_PROJECTION_CYLINDRICAL = 1,
    PANO_PROJECTION_SPHERICAL   = 2, // equirectangular
} pano_projection_t;

/// Status codes mirror the user-facing errors the legacy app surfaced.
typedef enum {
    PANO_OK                       = 0,
    PANO_ERR_NEED_MORE_IMAGES     = 1, // insufficient overlap between frames
    PANO_ERR_HOMOGRAPHY_FAIL      = 2, // subject too close / not pure rotation
    PANO_ERR_CAMERA_PARAMS_FAIL   = 3, // mismatched focal / exposure between shots
    PANO_ERR_INVALID_INPUT        = 4,
    PANO_ERR_NOT_IMPLEMENTED      = 5, // stub build (no OpenCV linked yet)
    PANO_ERR_OUT_OF_MEMORY        = 6,
} pano_status_t;

/// A single source image described to the bridge. Pixels are interleaved,
/// row-major. `bytes_per_component` is 1 (8-bit) or 2 (16-bit) — bit depth is
/// preserved end to end.
typedef struct {
    const uint8_t *data;
    int32_t        width;
    int32_t        height;
    int32_t        components;          // 3 (RGB) or 4 (RGBA)
    int32_t        bytes_per_component; // 1 or 2
    size_t         row_stride;          // bytes per row
} pano_image_t;

/// Estimated camera parameters for one input image, in the panorama's reference
/// frame. PanoMetal consumes these to do the actual warp/resample on the GPU —
/// OpenCV does the math, Metal does the pixels.
typedef struct {
    double focal;        // focal length in pixels
    double aspect;       // pixel aspect ratio
    double ppx, ppy;     // principal point
    double R[9];         // 3x3 rotation (relative to the reference), row-major
    double H[9];         // image -> reference-plane homography, row-major.
                         // Directly usable for PLANAR warping (the Metal homography
                         // path). For affine capture this is the affine-as-3x3.
    int32_t valid;       // 1 if this image was successfully registered
    int32_t pano_group;  // which output panorama this image belongs to (>=0)
} pano_camera_t;

/// One inlier feature correspondence between two registered frames, at the
/// registration image resolution. Exported so local mesh warping can measure
/// residual misalignment after the global solve.
typedef struct {
    int32_t i, j;          // frame indices
    float   xi, yi;        // point in frame i (source px)
    float   xj, yj;        // matching point in frame j (source px)
} pano_match_pt_t;

/// Result of a registration pass. `cameras` has `image_count` entries and must be
/// freed with pano_cv_free(). `pano_count` is how many distinct panoramas the
/// connected-component matcher found. `matches` (nullable; free with
/// pano_cv_free()) holds up to ~300 inlier correspondences per confident pair.
typedef struct {
    pano_camera_t   *cameras;
    int32_t          image_count;
    int32_t          pano_count;
    double           warped_image_scale; // median focal — canvas scale hint
    pano_match_pt_t *matches;
    int32_t          match_count;
} pano_registration_t;

/// Library identity / capability probe. Returns a static string like
/// "stub" or "opencv-4.x (features2d,calib3d,stitching)".
const char *pano_cv_backend(void);

/// Register N images: feature detect → pairwise match → bundle adjust → wave
/// correct → group into panoramas. Pixel warping is NOT done here.
///
/// `match_mask` is an optional image_count×image_count row-major uint8 array: a non-zero
/// (i,j) means "consider matching this pair". Pass NULL to match all pairs. Supplying a
/// sparse mask (only angularly-close pairs from a guided capture grid) makes large sets
/// register in O(n·k) instead of O(n²).
///
/// `focal_prior` is the camera focal length in PIXELS (at the supplied image resolution),
/// typically derived from EXIF (FocalLengthIn35mmFilm). When > 0 it seeds every camera's
/// focal before bundle adjustment, which keeps the solve from diverging when repetitive
/// texture yields a few bad homographies (otherwise the estimated focal can explode into a
/// multi-gigapixel canvas). Pass 0 to estimate focal purely from the homographies.
/// `directions` (nullable): 3 floats per image — the capture-time look direction of
/// each frame (any consistent world frame). NEVER used to place a frame on its own;
/// it only REINFORCES sparse feature matches during rescue: a weak edge whose implied
/// relative angle agrees with the AR relative angle attaches at a relaxed threshold,
/// and one that contradicts it strongly is rejected.
pano_status_t pano_cv_register(const pano_image_t *images,
                               int32_t image_count,
                               pano_camera_model_t model,
                               float match_conf,
                               const uint8_t *match_mask,
                               double focal_prior,
                               const float *directions,
                               pano_registration_t *out_result);

/// Group images into separate panoramas via connected components of the feature
/// match graph (so one mixed import can yield multiple panoramas). `out_labels`
/// (caller-allocated, length image_count) receives each image's group id;
/// `out_count` receives the number of groups.
pano_status_t pano_cv_group(const pano_image_t *images, int32_t image_count,
                            pano_camera_model_t model, float match_conf,
                            int32_t *out_labels, int32_t *out_count);


/// Per-image projection warp map: for every pixel of the image's warped tile
/// (in pano space) it gives the source coordinate to sample. OpenCV's projection
/// warpers compute these (correct spherical/cylindrical/planar math); Metal does
/// the resampling + blending. `xmap`/`ymap` are map_w*map_h floats (row-major);
/// a negative value marks "no source" (outside the image).
typedef struct {
    int32_t corner_x, corner_y; // tile top-left in pano coordinates
    int32_t map_w, map_h;
    float  *xmap;               // source x per pano pixel
    float  *ymap;               // source y per pano pixel
    int32_t valid;
} pano_warp_map_t;

/// Build per-image warp maps for the chosen projection using the estimated
/// cameras (focal/principal point in K, rotation in R). `scale` is the pano
/// canvas scale (median focal from registration). `out_maps` receives a
/// `count`-length array; free it with pano_cv_free_warp_maps().
pano_status_t pano_cv_build_warp_maps(const pano_camera_t *cameras,
                                      const int32_t *img_w, const int32_t *img_h,
                                      int32_t count,
                                      pano_projection_t projection,
                                      double scale,
                                      pano_warp_map_t **out_maps);

void pano_cv_free_warp_maps(pano_warp_map_t *maps, int32_t count);

/// Cheap per-image warped bounding box ONLY (corner + size), allocating no map. Used to
/// size the canvas before committing to the (potentially huge) per-source map allocations —
/// so a diverged registration with a runaway focal can't OOM the app in the sizing pass.
/// All out arrays are caller-allocated, length `count`; `out_valid[i]` is 0 for skipped.
pano_status_t pano_cv_warp_roi(const pano_camera_t *cameras, const int32_t *img_w,
                               const int32_t *img_h, int32_t count,
                               pano_projection_t projection, double scale,
                               int32_t *out_x, int32_t *out_y,
                               int32_t *out_w, int32_t *out_h, uint8_t *out_valid);

/// Per-image per-channel exposure/white-balance gain (multiply the source RGB by
/// this to match neighbours in the overlap regions). `valid` is 0 when not computed.
typedef struct {
    float r, g, b;
    int32_t valid;
} pano_gain_t;

/// Compute per-image per-channel gains (OpenCV ChannelsCompensator) that equalize
/// brightness AND colour across the overlapping warped frames — removes the
/// white-balance/exposure seam lines from auto-WB capture. Warps the (registration-
/// resolution) `images` with the estimated `cameras` for the given projection/scale,
/// then solves for gains. `out_gains` is a caller-allocated `count`-length array.
pano_status_t pano_cv_exposure_gains(const pano_image_t *images, int32_t count,
                                     const pano_camera_t *cameras,
                                     pano_projection_t projection, double scale,
                                     pano_gain_t *out_gains);

/// Like pano_cv_exposure_gains, but computes a SPATIALLY-VARYING gain (OpenCV
/// BlocksChannelsCompensator) — a `grid_w`×`grid_h` RGB gain map per image — and resamples
/// it from warped space back to SOURCE space. This matches local tone/vignette differences,
/// not just one gain per frame, so a single-source (winner-take-all) blend leaves no seam.
/// `out_maps` is caller-allocated and holds count*grid_w*grid_h*3 floats (per image: row-
/// major cells, RGB each); cells default to 1.0 where not estimated.
pano_status_t pano_cv_exposure_gain_maps(const pano_image_t *images, int32_t count,
                                         const pano_camera_t *cameras,
                                         pano_projection_t projection, double scale,
                                         int32_t grid_w, int32_t grid_h, float *out_maps);

/// One frame's seam-ownership mask on the seam-scale canvas: 255 = this frame
/// owns the pixel, 0 = another frame does. Pre-blurred so upsampling yields a
/// feathered transition. `mask` is NULL for frames with no valid camera.
typedef struct {
    uint8_t *mask;          /* width*height bytes; free via pano_cv_free_seam_masks */
    int32_t x, y;           /* top-left on the seam-scale canvas (warper coords)   */
    int32_t width, height;
} pano_seam_mask_t;

/// Content-aware seam estimation (OpenCV DpSeamFinder COLOR_GRAD): warps each
/// valid frame onto the canvas at `scale` (pass a SMALL scale — e.g. sized so
/// the canvas long side ≈ 1k px; seam-canvas coords relate to any other canvas
/// scale of the same cameras by a pure ratio), finds seams that route around
/// content disagreement (parallax), and returns one pre-blurred ownership mask
/// per frame. `out_masks` is a caller-allocated array of `count` entries.
pano_status_t pano_cv_find_seams(const pano_image_t *images, int32_t count,
                                 const pano_camera_t *cameras,
                                 pano_projection_t projection, double scale,
                                 pano_seam_mask_t *out_masks);

/// Free the mask buffers filled by pano_cv_find_seams.
void pano_cv_free_seam_masks(pano_seam_mask_t *masks, int32_t count);

/// Content-aware seam estimation over CALLER-WARPED geometry: each frame is
/// warped onto the seam canvas via its provided canvas→source map (the same
/// pano_warp_map_t layout pano_cv_build_warp_maps returns — pass maps with the
/// local alignment mesh already baked in), then seams are found exactly as in
/// pano_cv_find_seams. With mesh-corrected maps the only remaining content
/// disagreement is UNFIXABLE parallax, so the seam routes around close
/// objects instead of cutting through them. Entries with valid == 0 are
/// skipped. `out_masks` is a caller-allocated array of `count` entries.
pano_status_t pano_cv_find_seams_remap(const pano_image_t *images, int32_t count,
                                       const pano_warp_map_t *maps,
                                       pano_seam_mask_t *out_masks);

/// Forward-project source points onto the canvas at `scale` via OpenCV's
/// warpPoint — the EXACT convention the warp maps use, so mesh-warp residuals
/// measured here line up with the compositor's sampling. `pts` is in/out
/// (2 floats per point: source x,y in → canvas u,v out); `frame_idx` selects
/// the camera per point.
pano_status_t pano_cv_warp_points(const pano_camera_t *cameras, int32_t camera_count,
                                  pano_projection_t projection, double scale,
                                  const int32_t *frame_idx, float *pts,
                                  int32_t point_count);

/// Refine sparse correspondences by normalized cross-correlation template
/// matching (TM_CCOEFF_NORMED): for each point k, a (2·half+1)² patch around
/// `a_pts[k]` in image A is searched within ±`search` px of `b_guess[k]` in
/// image B; the sub-pixel peak is written to `out_b[k]` and its NCC score to
/// `out_score[k]` (−1 when the patch/window falls outside either image).
/// Coordinates are 2 floats (x,y) per point in each image's own pixel space.
pano_status_t pano_cv_refine_points(const pano_image_t *img_a, const pano_image_t *img_b,
                                    const float *a_pts, const float *b_guess, int32_t count,
                                    int32_t half, int32_t search,
                                    float *out_b, float *out_score);

/// Free any buffer returned by the bridge.
void pano_cv_free(void *ptr);

#ifdef __cplusplus
}
#endif

#endif /* PANO_CV_BRIDGE_H */
