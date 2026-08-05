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
///
/// ── COORDINATE CONTRACT (read before touching k1/k2) ─────────────────────────
/// `focal`/`ppx`/`ppy`/`R` describe an IDEAL PINHOLE camera: they are estimated
/// after lens distortion has been removed, because `BundleAdjusterRay` is a
/// pure-rotation pinhole model and cannot absorb real barrel distortion (it just
/// shows up as residual growing toward the frame edges).
///
/// Every SOURCE-PIXEL coordinate that crosses this API — the values inside
/// `pano_warp_map_t`, `pano_match_pt_t`, the in/out points of
/// `pano_cv_warp_points`, and the pixels of `pano_image_t` — is nevertheless in
/// the ORIGINAL, STILL-DISTORTED image's coordinate system. Undistortion is an
/// internal detail of the solve; the bridge FOLDS THE DISTORTION BACK INTO THE
/// MAP (and back into exported points) so callers never have to undistort
/// anything themselves and never hold two versions of a frame.
///
/// Concretely, `pano_cv_build_warp_maps` computes the ideal-pinhole source
/// coordinate for each canvas pixel and then applies the forward Brown–Conrady
/// model below, so the map indexes straight into the untouched source texture.
/// The consequence: k1/k2 MUST travel with the camera. If a caller rescales a
/// camera to full resolution it must scale focal/ppx/ppy and COPY k1/k2 across
/// verbatim (they are in normalised coordinates and are therefore
/// resolution-independent). Dropping them silently reintroduces the distortion.
typedef struct {
    double focal;        // focal length in pixels
    double aspect;       // pixel aspect ratio
    double ppx, ppy;     // principal point
    double R[9];         // 3x3 rotation (relative to the reference), row-major
    double H[9];         // image -> reference-plane homography, row-major.
                         // Directly usable for PLANAR warping (the Metal homography
                         // path). For affine capture this is the affine-as-3x3.
                         // LIMITATION: a 3x3 cannot express radial distortion, so when
                         // k1/k2 below are non-zero this H is only exact for UNDISTORTED
                         // pixels — the planar fallback will show the residual barrel a
                         // projection warp would have removed. The projection paths
                         // (pano_cv_build_warp_maps / pano_cv_warp_points) fold the
                         // distortion back in properly and are unaffected.
    int32_t valid;       // 1 if this image was successfully registered
    int32_t pano_group;  // which output panorama this image belongs to (>=0)
    double k1, k2;       // Brown–Conrady radial distortion of THIS frame's lens, in
                         // normalised coordinates (resolution independent). 0 =
                         // pinhole. Forward model (ideal -> observed):
                         //   x' = x·(1 + k1·r² + k2·r⁴), r² = x² + y²,
                         //   x = (u − ppx)/focal, y = (v − ppy)/(focal·aspect)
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
    // ── Diagnostics: what the solve actually chose. Purely informational; the
    //    geometry above is complete without them. Tests and PANO_CV_DIAG read these.
    int32_t          detector_used;      // pano_detector_t used for the geometry pass
    int32_t          wave_mode_used;     // pano_wave_mode_t actually applied
    double           estimated_k1;       // shared radial k1 adopted (0 = stayed pinhole)
    double           residual_px;        // MEDIAN held-out pairwise symmetric reprojection
                                         // error under the final lens model, in
                                         // registration-image px (median + held-out so a
                                         // single bad pair or an overfitted homography
                                         // cannot flatter the number)
    double           residual_px_pinhole;// same measured at k1 = 0 (the A/B for distortion)
} pano_registration_t;

/// Feature detector used for the SECOND (geometry-quality) matching stage.
/// Registration is two-stage on purpose: the O(n²) "which pairs overlap at all"
/// topology pass stays on cheap binary ORB descriptors, and only the pairs that
/// survived it are re-detected and re-matched with the stronger, slower detector
/// whose correspondences then drive the geometry solve and the exported matchPts.
typedef enum {
    PANO_DETECTOR_AUTO  = 0, // SIFT if linked, else AKAZE, else ORB-only
    PANO_DETECTOR_ORB   = 1, // single-stage ORB (the legacy behaviour)
    PANO_DETECTOR_SIFT  = 2,
    PANO_DETECTOR_AKAZE = 3,
} pano_detector_t;

/// Horizon-levelling strategy.
typedef enum {
    PANO_WAVE_AUTO    = 0, // measured gravity if supplied, else pick none/horiz/vert
                           // by canvas plausibility; skip on a degenerate (single
                           // vertical column) capture
    PANO_WAVE_NONE    = 1,
    PANO_WAVE_HORIZ   = 2,
    PANO_WAVE_VERT    = 3,
    PANO_WAVE_GRAVITY = 4, // reported only — levelled from a measured gravity vector
} pano_wave_mode_t;

/// Capture-time camera state for ONE frame, as measured by the device rather than
/// inferred from pixels (ARKit transform + AVFoundation intrinsics). All pixel
/// values are in the REGISTRATION image's pixel space — the caller rescales from
/// whatever resolution the device reported. k1/k2 are normalised and so need no
/// rescaling.
///
/// This NEVER places a frame. Registration's design principle is that features are
/// the only positional evidence; measured state initialises the solve, corroborates
/// weak feature edges, and supplies the lens profile. A frame with no usable
/// feature support stays out rather than risk an AR-drift misplacement smearing
/// good content across the canvas.
typedef struct {
    int32_t has_rotation;   // 1 if R below is meaningful
    double  R[9];           // camera->world rotation, row-major, OpenCV convention
                            // (+X right, +Y down, +Z along the optical axis)
    double  focal;          // fx in px; <= 0 = unknown
    double  aspect;         // fy/fx; <= 0 = unknown (treated as 1)
    double  ppx, ppy;       // principal point; < 0 = unknown (image centre)
    int32_t has_distortion; // 1 if k1/k2 below are measured
    double  k1, k2;         // Brown–Conrady radial, normalised coordinates
    int32_t has_gravity;    // 1 if gravity below is meaningful
    double  gravity[3];     // unit "down" in the SAME world frame as R
} pano_camera_prior_t;

/// Knobs for pano_cv_register_ex. Zero-initialising this struct selects the
/// defaults: AUTO detector, AUTO wave correction, no distortion estimation.
typedef struct {
    int32_t detector;            // pano_detector_t
    int32_t wave_mode;           // pano_wave_mode_t
    int32_t estimate_distortion; // 1 = 1-D search for a single shared k1 when no
                                 // frame supplied a measured one. Adopted only if it
                                 // measurably beats k1 = 0 on pairwise residual.
    int32_t reserved;
} pano_register_opts_t;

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

/// pano_cv_register plus per-frame capture-time priors and solver options.
/// `pano_cv_register` is exactly this call with `priors = NULL, opts = NULL`.
///
/// `priors` (nullable): `image_count` entries, index-parallel to `images`; an entry
/// with every `has_*` flag clear means "nothing measured for this frame". Measured
/// rotations SEED the estimator/bundle adjuster instead of the chained pairwise
/// homographies, a measured per-frame focal takes precedence over the single
/// EXIF-derived `focal_prior` (which is a set-wide median and is therefore wrong
/// for a set where the user switched lenses mid-pan — it is now applied only to
/// frames with no prior of their own), a measured k1/k2 undistorts the frame before
/// feature detection, and a measured gravity vector levels the horizon in place of
/// waveCorrect's heuristic over rotation matrices.
///
/// `opts` (nullable): see pano_register_opts_t; NULL = all defaults.
pano_status_t pano_cv_register_ex(const pano_image_t *images,
                                  int32_t image_count,
                                  pano_camera_model_t model,
                                  float match_conf,
                                  const uint8_t *match_mask,
                                  double focal_prior,
                                  const float *directions,
                                  const pano_camera_prior_t *priors,
                                  const pano_register_opts_t *opts,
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
///
/// LENS DISTORTION: the maps are built in ideal-pinhole space and then pushed
/// through each camera's forward k1/k2 model, so the returned source coordinates
/// index the ORIGINAL (distorted) frame — see the pano_camera_t coordinate
/// contract. A caller that rescales cameras to full resolution MUST carry k1/k2
/// over unchanged or the distortion silently comes back.
pano_status_t pano_cv_build_warp_maps(const pano_camera_t *cameras,
                                      const int32_t *img_w, const int32_t *img_h,
                                      int32_t count,
                                      pano_projection_t projection,
                                      double scale,
                                      pano_warp_map_t **out_maps);

void pano_cv_free_warp_maps(pano_warp_map_t *maps, int32_t count);

/// A per-frame DENSE displacement field over that frame's source pixels, stored
/// at reduced resolution (`divisor` source px per field cell) and in SOURCE px.
///
/// This is the dense counterpart to the coarse control grid in MeshWarp. The
/// distinction is not precision, it is REPRESENTABILITY: parallax disparity goes
/// as 1/depth, so the correct displacement field is DISCONTINUOUS at every depth
/// silhouette. A 192 px control grid cannot put an edge anywhere except on its own
/// lattice, so near a silhouette it assigns the wrong displacement and the damage
/// lands where it is most visible — measured, a layered coarse grid drove the
/// on-seam residual p90 from 14 px to 34 px even while dense agreement improved.
/// A field at `divisor` px resolves the silhouette to `divisor` px instead.
///
/// `dx`/`dy` are field_w*field_h floats (row-major), 0 where no overlap gave
/// evidence (the frame is then unchanged there, matching the mesh's rigid
/// default). `weight` is the accumulated evidence per cell — callers use it to
/// tell "measured as zero" from "never measured".
typedef struct {
    int32_t field_w, field_h;
    int32_t divisor;            // source px per field cell
    float  *dx, *dy;            // displacement in SOURCE px
    float  *weight;             // accumulated evidence per cell (0 = none)
    int32_t valid;
} pano_flow_field_t;

/// Measure residual misalignment DENSELY, by optical flow between overlapping
/// frames warped through the current cameras, and return it as a per-frame
/// source-space displacement field.
///
/// Each frame takes HALF of each pairwise disagreement, the same symmetric
/// convention the sparse mesh uses, so the two are interchangeable at the point
/// where they are baked into the warp maps.
///
/// Canvas displacement is converted to source displacement EXACTLY rather than
/// through a Jacobian: the warp maps already give canvas -> source, so the source
/// step is M(c + f/2) - M(c) by construction, which stays correct where the
/// projection is strongly non-linear (near the poles of a spherical warp).
///
/// `scale` is the canvas scale to measure at — this runs at a REDUCED scale on
/// purpose: flow is O(pixels), the correction is smooth relative to the canvas,
/// and full resolution would cost minutes for no extra accuracy.
pano_status_t pano_cv_dense_align(const pano_image_t *images, int32_t count,
                                  const pano_camera_t *cameras,
                                  pano_projection_t projection,
                                  double scale,
                                  int32_t divisor,
                                  pano_flow_field_t **out_fields);

void pano_cv_free_flow_fields(pano_flow_field_t *fields, int32_t count);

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

/// ── EXPOSURE COMPENSATION: THE LIGHT THE GAINS LIVE IN ───────────────────────
///
/// The compositor blends in LINEAR light: the warp kernels convert sRGB→linear
/// immediately after sampling, `scale_rgb`/`scale_rgb_map` (and their CPU twins
/// `CPUCompute.applyGain`/`applyGainMap`) are linear-light MULTIPLIES, and the
/// result is re-encoded to sRGB only at write time. A gain is therefore a
/// RADIANCE RATIO, and it has to be SOLVED in linear light too — a gain fitted to
/// gamma-encoded values is simply a different number (a 2× radiance step is a
/// 1.33× step in sRGB code values) and applying it as a radiance multiply
/// over-corrects every time.
///
/// OpenCV's own compensators cannot do this: `GainCompensator::singleFeed` reads
/// pixels as `Vec<uchar,3>`, so they are hard-wired to 8-bit gamma-encoded input,
/// and requantising linear radiance into 8 bits would crush exactly the shadow
/// precision linear encoding is worst at. The bridge therefore solves the same
/// Brown–Lowe normal equations (`BL07`, the formulation `GainCompensator` uses,
/// with its α/β tuning preserved) in float, over linear-light block statistics.
/// See `pano_exposure_opts_t::gamma_space` for the A/B switch that proves it.

/// Shared radial (vignette) falloff for the set, evaluated about EACH frame's own
/// principal point:
///
///     V(r) = exp(a1·r² + a2·r⁴),  r = 0 at the principal point,
///                                 r = 1 at the ideal-pinhole image corner
///
/// V is the LENS FALLOFF (V ≤ 1, observed = true·V); the gain maps returned
/// alongside already carry its inverse, so callers apply nothing extra. One
/// profile is fitted for the whole set rather than one per frame — a set is shot
/// through one lens, and a per-frame radial term is not identifiable from overlap
/// alone (the same reasoning that makes the registration k1 a single shared
/// coefficient). `r` is measured in IDEAL-PINHOLE coordinates, so a frame with a
/// modelled k1/k2 is undistorted before its radius is taken — the source-pixel
/// contract in `pano_camera_t` is upheld.
typedef struct {
    double  a1, a2;
    int32_t valid;      // 0 = not estimated or rejected by the adoption gate → V ≡ 1
    int32_t reserved;
} pano_vignette_t;

/// Knobs for the `_ex` exposure entry points. Zero-initialising selects the
/// defaults: linear-light gains, the radial term estimated, and the default
/// iteration count.
typedef struct {
    int32_t iterations;   // outer gain-solve iterations; <= 0 selects the default (4).
                          // One iteration under-corrects a long pan: the Brown–Lowe
                          // regulariser anchors every gain to 1, so a set whose true
                          // gains span a wide range never reaches them in one solve.
                          // Each iteration re-solves on the SAME cached block means
                          // with the running gain folded in, so it costs a re-solve,
                          // not a re-scan of the pixels.
    int32_t no_vignette;  // 1 → skip the radial term entirely (block gains only)
    int32_t gamma_space;  // 1 → LEGACY: solve on gamma-encoded sRGB values. Wrong for
                          // the linear-light compositor; exists so tests can A/B the
                          // two and so a regression can be bisected.
    int32_t reserved;
} pano_exposure_opts_t;

/// Compute per-image per-channel gains that equalize brightness AND colour across
/// the overlapping warped frames — removes the white-balance/exposure seam lines
/// from auto-WB capture. Warps the (registration-resolution) `images` with the
/// estimated `cameras` for the given projection/scale, then solves for gains in
/// LINEAR light. `out_gains` is a caller-allocated `count`-length array.
///
/// This is the scalar fallback used when spatial gains are off. A single scalar
/// per frame cannot represent a radial field, so the vignette term is NOT
/// estimated here (see pano_cv_exposure_gain_maps, which can carry it).
pano_status_t pano_cv_exposure_gains(const pano_image_t *images, int32_t count,
                                     const pano_camera_t *cameras,
                                     pano_projection_t projection, double scale,
                                     pano_gain_t *out_gains);

/// pano_cv_exposure_gains plus solver options. `opts = NULL` is exactly the call
/// above. `out_vignette` (nullable) always reports valid = 0 on this path.
pano_status_t pano_cv_exposure_gains_ex(const pano_image_t *images, int32_t count,
                                        const pano_camera_t *cameras,
                                        pano_projection_t projection, double scale,
                                        const pano_exposure_opts_t *opts,
                                        pano_gain_t *out_gains,
                                        pano_vignette_t *out_vignette);

/// Like pano_cv_exposure_gains, but computes a SPATIALLY-VARYING gain — a
/// `grid_w`×`grid_h` RGB gain map per image, resampled from warped space back to
/// SOURCE space. This matches local tone differences, not just one gain per frame,
/// so a single-source (winner-take-all) blend leaves no seam.
///
/// The returned map is the PRODUCT of two terms:
///   • the shared radial devignetting gain 1/V(r) (see pano_vignette_t), and
///   • per-block gains solved on the devignetted overlaps.
/// Factoring the radial term out first is what removes the periodic brightness
/// SCALLOP across a wide pan: every frame is darker at its own edges, so the
/// pattern repeats once per frame, and a low-order per-block field fitted to a
/// strong radial structure can only smear it. Both terms are solved in linear
/// light; see the block comment above.
///
/// `out_maps` is caller-allocated and holds count*grid_w*grid_h*3 floats (per
/// image: row-major cells, RGB each); cells default to 1.0 where not estimated.
pano_status_t pano_cv_exposure_gain_maps(const pano_image_t *images, int32_t count,
                                         const pano_camera_t *cameras,
                                         pano_projection_t projection, double scale,
                                         int32_t grid_w, int32_t grid_h, float *out_maps);

/// pano_cv_exposure_gain_maps plus solver options and the fitted radial term.
/// `opts = NULL` is exactly the call above. `out_vignette` (nullable) receives the
/// shared profile that was folded into `out_maps`.
pano_status_t pano_cv_exposure_gain_maps_ex(const pano_image_t *images, int32_t count,
                                            const pano_camera_t *cameras,
                                            pano_projection_t projection, double scale,
                                            int32_t grid_w, int32_t grid_h,
                                            const pano_exposure_opts_t *opts,
                                            float *out_maps,
                                            pano_vignette_t *out_vignette);

/// One frame's seam-ownership mask on the seam-scale canvas: 255 = this frame
/// owns the pixel, 0 = another frame does. Pre-blurred so upsampling yields a
/// feathered transition. `mask` is NULL for frames with no valid camera.
typedef struct {
    uint8_t *mask;          /* width*height bytes; free via pano_cv_free_seam_masks */
    int32_t x, y;           /* top-left on the seam-scale canvas (warper coords)   */
    int32_t width, height;
} pano_seam_mask_t;

/// ── MOVING-OBJECT REGION OWNERSHIP ───────────────────────────────────────────
///
/// A seam finder routes a LINE around disagreement. A person walking through an
/// overlap needs REGION ownership: a seam that snakes around half a person still
/// yields half a person, which is the single most refund-worthy artefact a
/// panorama can produce. After the seam is cut, the bridge finds connected
/// components of inter-frame disagreement inside each overlap and forces each
/// whole component to ONE source frame.
///
/// Only meaningful once the content is ALIGNED — before the local mesh warp,
/// 40 px of misalignment on a wall looks exactly like a person. So it defaults ON
/// for pano_cv_find_seams_remap (whose caller-supplied maps have the mesh baked
/// in, leaving only true parallax and motion) and OFF for pano_cv_find_seams
/// (raw camera warps, pass 1).
///
/// The rule is deliberately conservative — declining is cheap, mangling static
/// content is not. A component is reassigned only when it is big enough to be an
/// object and small enough not to be a global disagreement, the seam actually
/// BISECTS it, and some frame's valid area fully contains it (a component touching
/// the edge of a frame's coverage means that frame cannot supply the whole object,
/// so it is not a candidate; if neither frame can, nothing happens). Too many
/// components, or too much total area, means "this overlap disagrees everywhere" —
/// misalignment or exposure, not motion — and the whole pair is left alone.
typedef struct {
    int32_t no_object_ownership; // 1 → skip the region pass; 2 → force it ON
                                 // (0 = the per-entry-point default described above)
    int32_t reserved[3];
} pano_seam_opts_t;

/// Diagnostics for the region pass. Purely informational.
typedef struct {
    int32_t components_considered; // components that passed the size floor
    int32_t components_owned;      // whole-component reassignments applied
    int32_t pairs_declined;        // overlaps the conservatism guard refused outright
    int32_t reserved;
} pano_seam_stats_t;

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

/// pano_cv_find_seams plus region-ownership options. `opts = NULL` is exactly the
/// call above (region pass OFF — these are raw camera warps). `out_stats` nullable.
pano_status_t pano_cv_find_seams_ex(const pano_image_t *images, int32_t count,
                                    const pano_camera_t *cameras,
                                    pano_projection_t projection, double scale,
                                    const pano_seam_opts_t *opts,
                                    pano_seam_mask_t *out_masks,
                                    pano_seam_stats_t *out_stats);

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
///
/// The moving-object region pass (see pano_seam_opts_t) defaults ON here.
pano_status_t pano_cv_find_seams_remap(const pano_image_t *images, int32_t count,
                                       const pano_warp_map_t *maps,
                                       pano_seam_mask_t *out_masks);

/// pano_cv_find_seams_remap plus region-ownership options. `opts = NULL` is
/// exactly the call above (region pass ON). `out_stats` nullable.
pano_status_t pano_cv_find_seams_remap_ex(const pano_image_t *images, int32_t count,
                                          const pano_warp_map_t *maps,
                                          const pano_seam_opts_t *opts,
                                          pano_seam_mask_t *out_masks,
                                          pano_seam_stats_t *out_stats);

/// Forward-project source points onto the canvas at `scale` via OpenCV's
/// warpPoint — the EXACT convention the warp maps use, so mesh-warp residuals
/// measured here line up with the compositor's sampling. `pts` is in/out
/// (2 floats per point: source x,y in → canvas u,v out); `frame_idx` selects
/// the camera per point. Input points are ORIGINAL (distorted) source pixels;
/// the camera's k1/k2 are removed internally before projection.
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
