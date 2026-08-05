// PanoCVBridge.cpp
//
// Two implementations behind one narrow C header:
//   * PANO_CV_STUB == 1 → no OpenCV linked; register/find_seams report
//     NOT_IMPLEMENTED (the Step 1 foundation build).
//   * PANO_CV_STUB == 0 → the real lean-OpenCV registration: ORB features →
//     pairwise matching → biggest-component selection → per-image image→reference
//     homography by chaining matches over a BFS spanning tree (robust to the
//     ~30% overlap of real panorama frames, where Vision registration fails),
//     plus best-effort camera (focal/R) estimation for the spherical path.
//
// The pixel warp/blend happens in Metal (PanoMetal) — OpenCV only supplies
// geometry here.

#include "PanoCVBridge.h"
#include <cstdlib>
#include <cstring>
#include <cmath>

#if PANO_CV_STUB

extern "C" {

const char *pano_cv_backend(void) { return "stub (no OpenCV linked)"; }

pano_status_t pano_cv_register(const pano_image_t *images, int32_t image_count,
                               pano_camera_model_t model, float match_conf,
                               const uint8_t *match_mask, double focal_prior,
                               const float *directions,
                               pano_registration_t *out_result) {
    (void)images; (void)image_count; (void)model; (void)match_conf; (void)match_mask; (void)focal_prior;
    (void)directions;
    if (out_result) { memset(out_result, 0, sizeof(*out_result)); }
    return PANO_ERR_NOT_IMPLEMENTED;
}

pano_status_t pano_cv_register_ex(const pano_image_t *images, int32_t image_count,
                                  pano_camera_model_t model, float match_conf,
                                  const uint8_t *match_mask, double focal_prior,
                                  const float *directions,
                                  const pano_camera_prior_t *priors,
                                  const pano_register_opts_t *opts,
                                  pano_registration_t *out_result) {
    (void)priors; (void)opts;
    return pano_cv_register(images, image_count, model, match_conf, match_mask,
                            focal_prior, directions, out_result);
}

pano_status_t pano_cv_find_seams(const pano_image_t *images, int32_t count,
                                 const pano_camera_t *cameras,
                                 pano_projection_t projection, double scale,
                                 pano_seam_mask_t *out_masks) {
    (void)images; (void)cameras; (void)projection; (void)scale;
    if (out_masks && count > 0) memset(out_masks, 0, sizeof(pano_seam_mask_t) * (size_t)count);
    return PANO_ERR_NOT_IMPLEMENTED;
}

pano_status_t pano_cv_find_seams_ex(const pano_image_t *images, int32_t count,
                                    const pano_camera_t *cameras,
                                    pano_projection_t projection, double scale,
                                    const pano_seam_opts_t *opts,
                                    pano_seam_mask_t *out_masks,
                                    pano_seam_stats_t *out_stats) {
    (void)opts;
    if (out_stats) memset(out_stats, 0, sizeof(*out_stats));
    return pano_cv_find_seams(images, count, cameras, projection, scale, out_masks);
}

void pano_cv_free_seam_masks(pano_seam_mask_t *masks, int32_t count) {
    (void)masks; (void)count;
}

pano_status_t pano_cv_find_seams_remap(const pano_image_t *images, int32_t count,
                                       const pano_warp_map_t *maps,
                                       pano_seam_mask_t *out_masks) {
    (void)images; (void)maps;
    if (out_masks && count > 0) memset(out_masks, 0, sizeof(pano_seam_mask_t) * (size_t)count);
    return PANO_ERR_NOT_IMPLEMENTED;
}

pano_status_t pano_cv_find_seams_remap_ex(const pano_image_t *images, int32_t count,
                                          const pano_warp_map_t *maps,
                                          const pano_seam_opts_t *opts,
                                          pano_seam_mask_t *out_masks,
                                          pano_seam_stats_t *out_stats) {
    (void)opts;
    if (out_stats) memset(out_stats, 0, sizeof(*out_stats));
    return pano_cv_find_seams_remap(images, count, maps, out_masks);
}

pano_status_t pano_cv_exposure_gains(const pano_image_t *images, int32_t count,
                                     const pano_camera_t *cameras,
                                     pano_projection_t projection, double scale,
                                     pano_gain_t *out_gains) {
    (void)images; (void)cameras; (void)projection; (void)scale;
    for (int i = 0; i < count; ++i) if (out_gains) out_gains[i] = pano_gain_t{1.f, 1.f, 1.f, 0};
    return PANO_ERR_NOT_IMPLEMENTED;
}

pano_status_t pano_cv_exposure_gains_ex(const pano_image_t *images, int32_t count,
                                        const pano_camera_t *cameras,
                                        pano_projection_t projection, double scale,
                                        const pano_exposure_opts_t *opts,
                                        pano_gain_t *out_gains,
                                        pano_vignette_t *out_vignette) {
    (void)opts;
    if (out_vignette) memset(out_vignette, 0, sizeof(*out_vignette));
    return pano_cv_exposure_gains(images, count, cameras, projection, scale, out_gains);
}

pano_status_t pano_cv_exposure_gain_maps(const pano_image_t *images, int32_t count,
                                         const pano_camera_t *cameras,
                                         pano_projection_t projection, double scale,
                                         int32_t grid_w, int32_t grid_h, float *out_maps) {
    (void)images; (void)cameras; (void)projection; (void)scale;
    if (out_maps && count > 0 && grid_w > 0 && grid_h > 0)
        for (int i = 0; i < count * grid_w * grid_h * 3; ++i) out_maps[i] = 1.f;
    return PANO_ERR_NOT_IMPLEMENTED;
}

pano_status_t pano_cv_exposure_gain_maps_ex(const pano_image_t *images, int32_t count,
                                            const pano_camera_t *cameras,
                                            pano_projection_t projection, double scale,
                                            int32_t grid_w, int32_t grid_h,
                                            const pano_exposure_opts_t *opts,
                                            float *out_maps,
                                            pano_vignette_t *out_vignette) {
    (void)opts;
    if (out_vignette) memset(out_vignette, 0, sizeof(*out_vignette));
    return pano_cv_exposure_gain_maps(images, count, cameras, projection, scale,
                                      grid_w, grid_h, out_maps);
}

pano_status_t pano_cv_warp_points(const pano_camera_t *cameras, int32_t camera_count,
                                  pano_projection_t projection, double scale,
                                  const int32_t *frame_idx, float *pts,
                                  int32_t point_count) {
    (void)cameras; (void)camera_count; (void)projection; (void)scale;
    (void)frame_idx; (void)pts; (void)point_count;
    return PANO_ERR_NOT_IMPLEMENTED;
}

pano_status_t pano_cv_refine_points(const pano_image_t *img_a, const pano_image_t *img_b,
                                    const float *a_pts, const float *b_guess, int32_t count,
                                    int32_t half, int32_t search,
                                    float *out_b, float *out_score) {
    (void)img_a; (void)img_b; (void)a_pts; (void)b_guess; (void)half; (void)search;
    for (int k = 0; k < count; ++k) {
        if (out_b) { out_b[k * 2] = 0; out_b[k * 2 + 1] = 0; }
        if (out_score) out_score[k] = -1;
    }
    return PANO_ERR_NOT_IMPLEMENTED;
}

pano_status_t pano_cv_group(const pano_image_t *images, int32_t image_count,
                            pano_camera_model_t model, float match_conf,
                            int32_t *out_labels, int32_t *out_count) {
    (void)images; (void)model; (void)match_conf;
    if (out_labels) for (int i = 0; i < image_count; ++i) out_labels[i] = 0;
    if (out_count) *out_count = image_count > 0 ? 1 : 0;
    return PANO_ERR_NOT_IMPLEMENTED;
}

pano_status_t pano_cv_build_warp_maps(const pano_camera_t *cameras, const int32_t *img_w,
                                      const int32_t *img_h, int32_t count,
                                      pano_projection_t projection, double scale,
                                      pano_warp_map_t **out_maps) {
    (void)cameras; (void)img_w; (void)img_h; (void)count; (void)projection; (void)scale;
    if (out_maps) *out_maps = nullptr;
    return PANO_ERR_NOT_IMPLEMENTED;
}

void pano_cv_free_warp_maps(pano_warp_map_t *maps, int32_t count) {
    (void)maps; (void)count;
}

pano_status_t pano_cv_warp_roi(const pano_camera_t *cameras, const int32_t *img_w,
                               const int32_t *img_h, int32_t count,
                               pano_projection_t projection, double scale,
                               int32_t *out_x, int32_t *out_y,
                               int32_t *out_w, int32_t *out_h, uint8_t *out_valid) {
    (void)cameras; (void)img_w; (void)img_h; (void)projection; (void)scale;
    (void)out_x; (void)out_y; (void)out_w; (void)out_h;
    for (int i = 0; i < count; ++i) if (out_valid) out_valid[i] = 0;
    return PANO_ERR_NOT_IMPLEMENTED;
}

void pano_cv_free(void *ptr) { std::free(ptr); }

} // extern "C"

#else  // ───────────────────────── real OpenCV implementation ─────────────────────────

#include <opencv2/core.hpp>
#include <opencv2/imgproc.hpp>
#include <opencv2/calib3d.hpp>
#include <opencv2/features2d.hpp>
#include <opencv2/stitching/detail/matchers.hpp>
#include <opencv2/stitching/detail/motion_estimators.hpp>
#include <opencv2/stitching/detail/autocalib.hpp>
#include <opencv2/stitching/detail/camera.hpp>
#include <opencv2/stitching/detail/warpers.hpp>
#include <opencv2/stitching/detail/exposure_compensate.hpp>
#include <opencv2/stitching/detail/seam_finders.hpp>
#include <opencv2/core/ocl.hpp>
#include <opencv2/video/tracking.hpp>   // DISOpticalFlow — dense residual alignment
#include <cmath>
#include <cstdlib>
#include <vector>
#include <queue>
#include <algorithm>
#include <functional>
#include <limits>
#include <numeric>
#include <climits>
#include <mutex>
#include <unordered_map>

using namespace cv;

namespace {

// Build an 8-bit BGR Mat from a caller-provided interleaved buffer.
Mat toBGR(const pano_image_t &img) {
    int type8 = (img.components == 4) ? CV_8UC4 : CV_8UC3;
    if (img.bytes_per_component == 2) {
        int type16 = (img.components == 4) ? CV_16UC4 : CV_16UC3;
        Mat m16(img.height, img.width, type16, const_cast<uint8_t *>(img.data), img.row_stride);
        Mat m8; m16.convertTo(m8, type8, 1.0 / 257.0);
        Mat bgr; cvtColor(m8, bgr, img.components == 4 ? COLOR_RGBA2BGR : COLOR_RGB2BGR);
        return bgr;
    }
    Mat m(img.height, img.width, type8, const_cast<uint8_t *>(img.data), img.row_stride);
    Mat bgr; cvtColor(m, bgr, img.components == 4 ? COLOR_RGBA2BGR : COLOR_RGB2BGR);
    return bgr;
}

void writeRowMajor(const Mat &m3x3, double out[9]) {
    Mat d; m3x3.convertTo(d, CV_64F);
    for (int r = 0; r < 3; ++r)
        for (int c = 0; c < 3; ++c)
            out[r * 3 + c] = d.at<double>(r, c);
}

void identity9(double out[9]) {
    static const double I[9] = {1,0,0, 0,1,0, 0,0,1};
    memcpy(out, I, sizeof(I));
}

// Registration must be a pure function of its inputs. OpenCV's ORB→FLANN-LSH
// matcher builds its hash tables from the process-global rand() stream, and
// RANSAC draws from the per-thread cv::theRNG() — both are consumed by every
// stitch, so the SECOND stitch in one process saw different matches than a
// fresh launch (QA: identical frames registered rotational camGeo on first
// run, then fell back to a degenerate 1.5-gigapixel planar composite on the
// next). Re-seed both at every matching entry point.
void seedMatchingRNGs() {
    cv::setRNGSeed(0x5EED);
    srand(0x5EED);
}

// ...but seeding alone is not enough, because `rand()` is PROCESS-global. Two
// registrations running concurrently interleave their draws from the same stream
// while FLANN builds its hash tables, so each sees a sequence neither would see
// alone — the exact non-determinism seedMatchingRNGs() exists to kill, reachable
// again from any caller that registers two sets at once (a parallel test runner
// does it immediately). Registration is claimed to be a pure function of its
// inputs, so make that true: serialise the RNG-consuming entry points against
// each other. OpenCV's own internal parallel_for is unaffected — this only
// prevents two *calls* from overlapping, which no part of the pipeline needs.
std::mutex &matchingMutex() {
    static std::mutex m;
    return m;
}

// ─────────────────────────── lens distortion ────────────────────────────────
//
// WHERE DISTORTION LIVES — the one decision everything else follows from.
//
// BundleAdjusterRay is a pure-rotation PINHOLE model. Real barrel distortion
// (phone ultra-wides, GoPro, drones, fast wide primes) cannot be absorbed by any
// rotation, so it surfaces as residual that grows toward the frame edges and
// poisons both the focal estimate and the seam alignment. The solve therefore has
// to run on undistorted geometry.
//
// But the compositor samples the ORIGINAL frames, and re-encoding an undistorted
// copy of every full-resolution source would double the I/O and lose corner
// content. So the choice is:
//
//   * UNDISTORT PIXELS only for feature detection / geometry (registration-size
//     images, throwaway), and
//   * FOLD THE DISTORTION BACK INTO THE MAP everywhere a source coordinate leaves
//     this file.
//
// The invariant that falls out, and that every function below upholds:
//
//     cameras are ideal pinhole; every source-pixel coordinate crossing the C API
//     is in the ORIGINAL, still-distorted image.
//
// So `pano_cv_build_warp_maps` distorts its ideal map values on the way out,
// `pano_cv_warp_points` undistorts its inputs on the way in, exported matchPts are
// re-distorted, and the seam/exposure passes undistort the image before warping it
// with an ideal camera. Callers never see two versions of a frame.
//
// The corollary that bites: k1/k2 must travel WITH the camera. They are in
// normalised coordinates, so rescaling a camera to full resolution scales
// focal/ppx/ppy and copies k1/k2 verbatim. Drop them and the distortion silently
// returns at exactly the resolution where it is most visible.
struct Lens {
    double fx = 1, fy = 1, cx = 0, cy = 0, k1 = 0, k2 = 0;
    bool active = false;   // false → every conversion below is the identity
};

Lens makeLens(double focal, double aspect, double ppx, double ppy, double k1, double k2) {
    Lens L;
    L.fx = (focal > 0 && std::isfinite(focal)) ? focal : 1.0;
    L.fy = L.fx * ((aspect > 0 && std::isfinite(aspect)) ? aspect : 1.0);
    L.cx = ppx; L.cy = ppy;
    L.k1 = std::isfinite(k1) ? k1 : 0.0;
    L.k2 = std::isfinite(k2) ? k2 : 0.0;
    L.active = (L.k1 != 0.0 || L.k2 != 0.0) && L.fx > 0 && L.fy > 0;
    return L;
}

// Ideal (pinhole) pixel → observed (distorted) pixel. Forward Brown–Conrady.
inline void distortPx(const Lens &L, double u, double v, double *ou, double *ov) {
    if (!L.active) { *ou = u; *ov = v; return; }
    const double x = (u - L.cx) / L.fx, y = (v - L.cy) / L.fy;
    const double r2 = x * x + y * y;
    const double s = 1.0 + L.k1 * r2 + L.k2 * r2 * r2;
    *ou = L.fx * (x * s) + L.cx;
    *ov = L.fy * (y * s) + L.cy;
}

// Observed (distorted) pixel → ideal (pinhole) pixel. Fixed-point inversion, the
// same scheme cv::undistortPoints uses; 8 iterations is ample for |k1| < 0.5.
inline void undistortPx(const Lens &L, double u, double v, double *ou, double *ov) {
    if (!L.active) { *ou = u; *ov = v; return; }
    const double x0 = (u - L.cx) / L.fx, y0 = (v - L.cy) / L.fy;
    double x = x0, y = y0;
    for (int it = 0; it < 8; ++it) {
        const double r2 = x * x + y * y;
        const double s = 1.0 + L.k1 * r2 + L.k2 * r2 * r2;
        if (!(std::fabs(s) > 1e-9)) break;
        x = x0 / s; y = y0 / s;
    }
    *ou = L.fx * x + L.cx;
    *ov = L.fy * y + L.cy;
}

Mat distCoeffs(const Lens &L) {
    Mat d = Mat::zeros(1, 4, CV_64F);
    d.at<double>(0, 0) = L.k1; d.at<double>(0, 1) = L.k2;
    return d;
}

Mat lensK(const Lens &L) {
    Mat K = Mat::eye(3, 3, CV_64F);
    K.at<double>(0, 0) = L.fx; K.at<double>(1, 1) = L.fy;
    K.at<double>(0, 2) = L.cx; K.at<double>(1, 2) = L.cy;
    return K;
}

// Remove the lens from an image so features land in ideal-pinhole coordinates.
// Same size / same K, so the estimated principal point stays the frame centre.
Mat undistortImage(const Mat &src, const Lens &L) {
    if (!L.active || src.empty()) return src;
    Mat out;
    try { cv::undistort(src, out, lensK(L), distCoeffs(L)); }
    catch (const cv::Exception &) { return src; }
    return out.empty() ? src : out;
}

// ───────────────────────────── feature detectors ────────────────────────────
//
// Two-stage by design (see pano_detector_t in the header): ORB answers the O(n²)
// "do these two frames overlap at all" question cheaply, and only the surviving
// pairs pay for the strong detector. Binary descriptors at ~1200 px are weak on
// low texture, blur, illumination change and scale change — precisely the
// "works on some cameras, not others" failure — but they are perfectly adequate
// for topology, where a handful of inliers is all the signal needed.
Ptr<Feature2D> makeStrongDetector(int requested, int *out_used) {
    // SIFT has been patent-free and in mainline features2d since 4.4, and the
    // lean build keeps features2d — but this is a custom module set, so the
    // fallback chain is real, not decorative.
    if (requested == PANO_DETECTOR_ORB) { *out_used = PANO_DETECTOR_ORB; return Ptr<Feature2D>(); }
    if (requested == PANO_DETECTOR_AUTO || requested == PANO_DETECTOR_SIFT) {
        try {
            // contrastThreshold 0.02 rather than the 0.04 default. DoG rejects
            // low-contrast extrema, and on evenly-lit interior surfaces — the content
            // this whole two-stage scheme exists for — the default throws away so many
            // keypoints that SIFT lands BELOW ORB and the adoption gate correctly
            // refuses it (measured on the low-contrast fixture: connected component
            // 5→2, healthy edges 2→0). Halving the threshold puts it back ahead. The
            // Lowe ratio test still filters whatever noise this admits.
            Ptr<Feature2D> f = SIFT::create(4000, 3, 0.02, 10, 1.6);
            if (f) { *out_used = PANO_DETECTOR_SIFT; return f; }
        } catch (const cv::Exception &) { /* not linked → fall through */ }
        if (requested == PANO_DETECTOR_SIFT) { *out_used = PANO_DETECTOR_ORB; return Ptr<Feature2D>(); }
    }
    try {
        Ptr<Feature2D> f = AKAZE::create();
        if (f) { *out_used = PANO_DETECTOR_AKAZE; return f; }
    } catch (const cv::Exception &) { }
    *out_used = PANO_DETECTOR_ORB;
    return Ptr<Feature2D>();
}

// ───────────────────────────── rotation helpers ─────────────────────────────

Mat matFromRowMajor9(const double m[9]) {
    Mat r(3, 3, CV_64F);
    for (int i = 0; i < 9; ++i) r.at<double>(i / 3, i % 3) = m[i];
    return r;
}

// Nearest true rotation to an arbitrary 3x3 (polar decomposition via SVD).
Mat orthonormalize(const Mat &M) {
    Mat w, u, vt;
    cv::SVD::compute(M, w, u, vt, cv::SVD::FULL_UV);
    Mat R = u * vt;
    if (cv::determinant(R) < 0) {
        Mat uu = u.clone();
        uu.col(2) *= -1;
        R = uu * vt;
    }
    return R;
}

double rotationAngleDeg(const Mat &A, const Mat &B) {
    Mat D = A * B.t();
    double tr = D.at<double>(0, 0) + D.at<double>(1, 1) + D.at<double>(2, 2);
    tr = std::max(-1.0, std::min(3.0, tr));
    return std::acos(std::max(-1.0, std::min(1.0, (tr - 1.0) * 0.5))) * 180.0 / CV_PI;
}

// Minimal rotation carrying unit vector `from` onto unit vector `to` (rotation
// about their common perpendicular). Leaves everything about that axis alone,
// which is what levelling wants: fix roll/pitch, never spin the panorama's yaw.
Mat minimalRotation(const cv::Vec3d &from, const cv::Vec3d &to) {
    cv::Vec3d a = from, b = to;
    double na = cv::norm(a), nb = cv::norm(b);
    if (na < 1e-9 || nb < 1e-9) return Mat::eye(3, 3, CV_64F);
    a /= na; b /= nb;
    cv::Vec3d v = a.cross(b);
    const double c = a.dot(b);
    const double s = cv::norm(v);
    if (s < 1e-9) {
        if (c > 0) return Mat::eye(3, 3, CV_64F);
        // Antipodal: 180° about any perpendicular axis.
        cv::Vec3d perp = std::fabs(a[0]) < 0.9 ? cv::Vec3d(1, 0, 0) : cv::Vec3d(0, 1, 0);
        v = a.cross(perp); v /= cv::norm(v);
        Mat K = (Mat_<double>(3, 3) << 0, -v[2], v[1], v[2], 0, -v[0], -v[1], v[0], 0);
        return Mat::eye(3, 3, CV_64F) + 2.0 * K * K;
    }
    Mat K = (Mat_<double>(3, 3) << 0, -v[2], v[1], v[2], 0, -v[0], -v[1], v[0], 0);
    return Mat::eye(3, 3, CV_64F) + K + K * K * ((1 - c) / (s * s));
}

// ───────────────── exposure compensation, in LINEAR light ───────────────────
//
// WHY THIS IS NOT cv::detail::GainCompensator.
//
// The compositor blends in linear light: the warp kernels linearise immediately
// after sampling, `scale_rgb`/`scale_rgb_map` (and CPUCompute's twins) are
// linear-light MULTIPLIES, and sRGB is re-applied only at write time. A gain is
// therefore a radiance ratio. OpenCV's compensators cannot produce one: every one
// of them funnels through `GainCompensator::singleFeed`, which reads its pixels as
// `Vec<uchar,3>` — 8-bit, gamma-encoded, by construction. Feeding it warped sRGB
// bytes (what this file used to do) yields a gamma-space gain that is then applied
// as a radiance multiply, and the two halves disagree: a 2× radiance step is a
// 1.33× step in sRGB codes, so the applied correction overshoots badly.
//
// Requantising linear radiance back into 8 bits to keep using OpenCV would throw
// away precision exactly where linear encoding is coarsest (shadows: sRGB 0.2 is
// linear code 8 of 255). So the normal equations move here instead. They are
// *literally* GainCompensator's — Brown & Lowe's regularised least squares, α and
// β unchanged — only the arithmetic is float and the input is linear.
//
//   A(u,u) = Σ_v N(u,v)·(β + 2α·I(u,v)²)
//   A(u,v) = −2α·N(u,v)·I(u,v)·I(v,u)
//   b(u)   = β·Σ_v N(u,v)
//
// A "unit" u is a whole frame for the scalar path and one 32 px block of one frame
// for the spatial path, so both paths run the same solver and cannot drift apart.

struct Srgb8LinearLut {
    float v[256];
    Srgb8LinearLut() {
        for (int i = 0; i < 256; ++i) {
            const double c = i / 255.0;
            const double l = (c <= 0.04045) ? c / 12.92 : std::pow((c + 0.055) / 1.055, 2.4);
            v[i] = (float)(255.0 * l);   // linear radiance, kept on a 0..255 scale
        }
    }
};
const float *srgb8LinearLut() { static const Srgb8LinearLut t; return t.v; }

// One frame warped onto the exposure canvas, with everything the two solves need.
struct WarpedFrame {
    int       origIdx = -1;
    cv::Point corner;
    Mat       lin;              // CV_32FC3 BGR, LINEAR light on a 0..255 scale
    Mat       mask;             // CV_8U, 255 where this frame covers
    Mat       radius;           // CV_32F, normalised ideal-pinhole source radius
    Size      srcSize;
    Mat       K, R;
    Lens      lens;
    double    radiusNorm = 1;   // source px from principal point to the far corner
};

// Warp one frame for the exposure passes. buildMaps + remap rather than
// RotationWarper::warp (which is exactly that internally) so the SOURCE
// coordinate of every canvas pixel is available — that is what the radial term
// is a function of.
bool makeWarpedFrame(const pano_image_t &img, const pano_camera_t &c,
                     cv::detail::RotationWarper &warper, bool gammaSpace,
                     WarpedFrame &out) {
    Mat bgr = toBGR(img);
    if (bgr.empty()) return false;
    Mat K = Mat::eye(3, 3, CV_32F);
    K.at<float>(0, 0) = (float)c.focal;
    K.at<float>(1, 1) = (float)(c.focal * (c.aspect > 0 ? c.aspect : 1.0));
    K.at<float>(0, 2) = (float)c.ppx;
    K.at<float>(1, 2) = (float)c.ppy;
    Mat R(3, 3, CV_32F);
    for (int r = 0; r < 3; ++r)
        for (int col = 0; col < 3; ++col) R.at<float>(r, col) = (float)c.R[r * 3 + col];
    // The camera is ideal pinhole (see the pano_camera_t contract), so the lens has
    // to come off the pixels before an ideal warp is applied to them.
    const Lens L = makeLens(c.focal, c.aspect, c.ppx, c.ppy, c.k1, c.k2);
    bgr = undistortImage(bgr, L);

    Mat xmap, ymap;
    Rect roi;
    try { roi = warper.buildMaps(bgr.size(), K, R, xmap, ymap); }
    catch (const cv::Exception &) { return false; }
    if (roi.width <= 0 || roi.height <= 0 || xmap.empty() || ymap.empty()) return false;
    if (xmap.type() != CV_32F || ymap.type() != CV_32F) return false;

    Mat warped, wmask;
    remap(bgr, warped, xmap, ymap, INTER_LINEAR, BORDER_REFLECT);
    Mat full(bgr.size(), CV_8U, Scalar::all(255));
    remap(full, wmask, xmap, ymap, INTER_NEAREST, BORDER_CONSTANT, Scalar::all(0));
    if (warped.empty() || wmask.empty()) return false;

    Mat lin(warped.size(), CV_32FC3);
    const float *lut = srgb8LinearLut();
    for (int y = 0; y < warped.rows; ++y) {
        const uchar *sp = warped.ptr<uchar>(y);
        float *dp = lin.ptr<float>(y);
        const int n = warped.cols * 3;
        if (gammaSpace) { for (int x = 0; x < n; ++x) dp[x] = (float)sp[x]; }
        else            { for (int x = 0; x < n; ++x) dp[x] = lut[sp[x]]; }
    }

    // Normalised radius: 0 at the principal point, 1 at the farthest image corner.
    const double cx = c.ppx, cy = c.ppy, cw = bgr.cols, chh = bgr.rows;
    double rn = 0;
    const double cs[4][2] = { {0, 0}, {cw, 0}, {0, chh}, {cw, chh} };
    for (int i = 0; i < 4; ++i) rn = std::max(rn, std::hypot(cs[i][0] - cx, cs[i][1] - cy));
    if (!(rn > 1e-6) || !std::isfinite(rn)) rn = 1;

    Mat rad(warped.size(), CV_32F, Scalar::all(0));
    for (int y = 0; y < rad.rows; ++y) {
        const float *xr = xmap.ptr<float>(y), *yr = ymap.ptr<float>(y);
        const uchar *mp = wmask.ptr<uchar>(y);
        float *rp = rad.ptr<float>(y);
        for (int x = 0; x < rad.cols; ++x) {
            if (!mp[x]) continue;
            const double dx = xr[x] - cx, dy = yr[x] - cy;
            const double r = std::sqrt(dx * dx + dy * dy) / rn;
            rp[x] = std::isfinite(r) ? (float)r : 0.f;
        }
    }

    out.corner = roi.tl();
    out.lin = lin; out.mask = wmask; out.radius = rad;
    out.srcSize = bgr.size(); out.K = K; out.R = R; out.lens = L; out.radiusNorm = rn;
    return true;
}

// Shared radial falloff: log V(r) = a1·r² + a2·r⁴, V(0) = 1.
struct VignetteFit {
    double a1 = 0, a2 = 0;
    bool   valid = false;
    double rmsFlat = 0, rmsRadial = 0;
    int    samples = 0;
};

inline double vignetteLogGain(const VignetteFit &v, double r) {
    if (!v.valid) return 0.0;
    const double r2 = r * r;
    return v.a1 * r2 + v.a2 * r2 * r2;
}

// Devignetting multiplier 1/V(r) — what the compositor should multiply the source by.
inline float vignetteGain(const VignetteFit &v, double r) {
    if (!v.valid) return 1.f;
    const double g = std::exp(-vignetteLogGain(v, r));
    return std::isfinite(g) ? (float)std::max(0.2, std::min(6.0, g)) : 1.f;
}

// Fit ONE radial profile for the whole set from the overlaps.
//
// Per-frame lens vignette is what produces the periodic brightness scallop across a
// wide pan: every frame is darker at its own edges, so the pattern repeats once per
// frame. No per-block gain field removes that cleanly — the compensator is fitting a
// low-order field to something with strong radial structure, and it can only smear
// it. Modelling it explicitly and factoring it out first is the fix.
//
// In linear light, observed = E_frame · V(r) · scene, so
//
//     log L_i(p) − log L_j(p) = (e_i − e_j) + a1(r_i²−r_j²) + a2(r_i⁴−r_j⁴)
//
// for any pixel p the two frames share — linear in (e_0..e_{m−1}, a1, a2), with no
// knowledge of the scene needed. One closed-form least squares, no iteration.
//
// Fitted SHARED rather than per-frame: a set is shot through one lens, and a
// per-frame radial term is not identifiable from overlap alone (the same argument
// that makes the registration k1 a single shared coefficient).
VignetteFit fitSharedVignette(const std::vector<WarpedFrame> &fr, bool diag) {
    VignetteFit out;
    const int m = (int)fr.size();
    if (m < 2) return out;

    long long approxArea = 0;
    for (int i = 0; i < m; ++i)
        for (int j = i + 1; j < m; ++j) {
            Rect roi = Rect(fr[i].corner, fr[i].mask.size()) & Rect(fr[j].corner, fr[j].mask.size());
            if (roi.width > 0 && roi.height > 0) approxArea += (long long)roi.width * roi.height;
        }
    if (approxArea <= 0) return out;
    const int TARGET = 60000;
    const int stride = std::max(1, (int)std::lround(std::sqrt((double)approxArea / TARGET)));

    struct Sample { int i, j; double ri2, rj2, d; };
    std::vector<Sample> samples;
    samples.reserve(TARGET + 1024);
    // Rec.709 luma on LINEAR values (0..255 scale).
    auto luma = [](const float *p) { return 0.0722 * p[0] + 0.7152 * p[1] + 0.2126 * p[2]; };

    for (int i = 0; i < m; ++i) {
        for (int j = i + 1; j < m; ++j) {
            Rect roi = Rect(fr[i].corner, fr[i].mask.size()) & Rect(fr[j].corner, fr[j].mask.size());
            if (roi.width <= 0 || roi.height <= 0) continue;
            for (int y = 0; y < roi.height; y += stride) {
                const int yi = roi.y + y - fr[i].corner.y, yj = roi.y + y - fr[j].corner.y;
                const int oi = roi.x - fr[i].corner.x, oj = roi.x - fr[j].corner.x;
                const uchar *mi = fr[i].mask.ptr<uchar>(yi) + oi;
                const uchar *mj = fr[j].mask.ptr<uchar>(yj) + oj;
                const float *pi = fr[i].lin.ptr<float>(yi) + oi * 3;
                const float *pj = fr[j].lin.ptr<float>(yj) + oj * 3;
                const float *ri = fr[i].radius.ptr<float>(yi) + oi;
                const float *rj = fr[j].radius.ptr<float>(yj) + oj;
                for (int x = 0; x < roi.width; x += stride) {
                    if (!mi[x] || !mj[x]) continue;
                    const double li = luma(pi + x * 3), lj = luma(pj + x * 3);
                    // Reject near-black (log noise) and near-clipped (the sensor's own
                    // ceiling is not a gain the model can explain).
                    if (li < 6.0 || lj < 6.0 || li > 235.0 || lj > 235.0) continue;
                    Sample s;
                    s.i = i; s.j = j;
                    s.ri2 = (double)ri[x] * ri[x];
                    s.rj2 = (double)rj[x] * rj[x];
                    s.d = std::log(li) - std::log(lj);
                    if (!std::isfinite(s.d)) continue;
                    samples.push_back(s);
                }
            }
        }
    }
    out.samples = (int)samples.size();
    if (out.samples < 800) {
        if (diag) fprintf(stderr, "PANO_CV: vignette skipped (%d samples)\n", out.samples);
        return out;
    }

    const int U = m + 2;                    // e_0..e_{m-1}, a1, a2
    Mat A = Mat::zeros(U, U, CV_64F), b = Mat::zeros(U, 1, CV_64F);
    Mat A0 = Mat::zeros(m, m, CV_64F), b0 = Mat::zeros(m, 1, CV_64F);
    for (const Sample &s : samples) {
        const double c1 = s.ri2 - s.rj2;
        const double c2 = s.ri2 * s.ri2 - s.rj2 * s.rj2;
        const int idx[4] = { s.i, s.j, m, m + 1 };
        const double val[4] = { 1.0, -1.0, c1, c2 };
        for (int a = 0; a < 4; ++a) {
            b.at<double>(idx[a], 0) += val[a] * s.d;
            for (int c = 0; c < 4; ++c) A.at<double>(idx[a], idx[c]) += val[a] * val[c];
        }
        // Radial-free reference fit (per-frame exposure only) — the A/B the adoption
        // gate is measured against.
        const int idx0[2] = { s.i, s.j };
        const double val0[2] = { 1.0, -1.0 };
        for (int a = 0; a < 2; ++a) {
            b0.at<double>(idx0[a], 0) += val0[a] * s.d;
            for (int c = 0; c < 2; ++c) A0.at<double>(idx0[a], idx0[c]) += val0[a] * val0[c];
        }
    }
    // Gauge: only DIFFERENCES of e are observable, so pin Σe = 0. Plus a whisper of
    // ridge so a frame that ended up with no samples cannot make the system singular.
    const double W = (double)out.samples, RIDGE = 1e-6 * W;
    for (int a = 0; a < m; ++a) {
        for (int c = 0; c < m; ++c) { A.at<double>(a, c) += W; A0.at<double>(a, c) += W; }
    }
    for (int a = 0; a < U; ++a) A.at<double>(a, a) += RIDGE;
    for (int a = 0; a < m; ++a) A0.at<double>(a, a) += RIDGE;

    Mat z, z0;
    if (!cv::solve(A, b, z, DECOMP_SVD) || !cv::solve(A0, b0, z0, DECOMP_SVD)) return out;
    const double a1 = z.at<double>(m, 0), a2 = z.at<double>(m + 1, 0);
    if (!std::isfinite(a1) || !std::isfinite(a2)) return out;

    double sr = 0, sf = 0;
    for (const Sample &s : samples) {
        const double c1 = s.ri2 - s.rj2, c2 = s.ri2 * s.ri2 - s.rj2 * s.rj2;
        const double er = z.at<double>(s.i, 0) - z.at<double>(s.j, 0) + a1 * c1 + a2 * c2 - s.d;
        const double ef = z0.at<double>(s.i, 0) - z0.at<double>(s.j, 0) - s.d;
        sr += er * er; sf += ef * ef;
    }
    out.rmsRadial = std::sqrt(sr / out.samples);
    out.rmsFlat   = std::sqrt(sf / out.samples);

    // ADOPTION GATE — a wrong vignette is worse than none, so it has to pay for
    // itself and it has to look like a lens:
    //   • monotonically non-increasing on r ∈ (0,1]  ⟺  a1 ≤ 0 and a1 + 2a2 ≤ 0
    //   • a real but sane corner falloff (between ~0.02 and ~1.7 stops)
    //   • ≥ 5% off the overlap residual vs. the exposure-only fit (the same 5% bar
    //     the registration k1 search uses)
    const double corner = std::exp(a1 + a2);
    const bool monotone = (a1 <= 0.0) && (a1 + 2.0 * a2 <= 0.0);
    const bool sane = std::isfinite(corner) && corner >= 0.30 && corner <= 0.985;
    const bool pays = out.rmsRadial < out.rmsFlat * 0.95;
    out.valid = monotone && sane && pays;
    out.a1 = out.valid ? a1 : 0;
    out.a2 = out.valid ? a2 : 0;
    if (diag)
        fprintf(stderr, "PANO_CV: vignette n=%d a1=%.4f a2=%.4f V(1)=%.3f rms %.4f->%.4f %s%s%s\n",
                out.samples, a1, a2, corner, out.rmsFlat, out.rmsRadial,
                out.valid ? "ADOPTED" : "rejected",
                monotone ? "" : " (non-monotone)", sane ? "" : " (implausible)");
    return out;
}

// One overlapping pair of units and the mean intensity each contributes over it.
struct GainPair { int u, v; double n; double iu[3], iv[3]; };

// Brown–Lowe gain solve (see the block comment above), by Gauss–Seidel.
//
// The matrix is symmetric positive definite and strictly diagonally dominant by
// βΣN, so Gauss–Seidel converges — and it never materialises the dense
// units×units matrix a long pan's block count (thousands) would otherwise need.
//
// ITERATIONS. The β(1−g)² term anchors every gain to 1, so ONE solve systematically
// under-corrects: a long pan whose true gains span a wide range simply cannot reach
// them in a single regularised step. Each further iteration re-solves for a
// CORRECTION on top of the running gain, which is only penalised for moving further
// — so the product converges geometrically to the consistent solution. It re-solves
// on the SAME cached (n, mean, mean) statistics, so an iteration costs a solve, not
// another pass over the pixels.
void solveGainUnits(int unitCount, const std::vector<GainPair> &pairs, int iterations,
                    std::vector<cv::Vec3d> &gains, std::vector<double> *residPerIter) {
    const double ALPHA = 0.01, BETA = 100.0;
    gains.assign((size_t)std::max(unitCount, 0), cv::Vec3d(1, 1, 1));
    if (unitCount <= 0 || pairs.empty()) return;
    if (iterations < 1) iterations = 1;

    // Every unit index is dereferenced unguarded below (three channels × iterations ×
    // sweeps), so validate once here rather than in the inner loops.
    for (const auto &p : pairs)
        if (p.u < 0 || p.u >= unitCount || p.v < 0 || p.v >= unitCount || p.u == p.v) return;

    std::vector<std::vector<int>> adj((size_t)unitCount);
    for (size_t p = 0; p < pairs.size(); ++p) {
        adj[pairs[p].u].push_back((int)p);
        adj[pairs[p].v].push_back((int)p);
    }
    std::vector<double> diag((size_t)unitCount), rhs((size_t)unitCount), x((size_t)unitCount);
    for (int ch = 0; ch < 3; ++ch) {
        std::vector<double> G((size_t)unitCount, 1.0);
        for (int it = 0; it < iterations; ++it) {
            std::fill(diag.begin(), diag.end(), 0.0);
            std::fill(rhs.begin(), rhs.end(), 0.0);
            for (const auto &p : pairs) {
                const double Iu = G[p.u] * p.iu[ch], Iv = G[p.v] * p.iv[ch];
                diag[p.u] += p.n * (BETA + 2 * ALPHA * Iu * Iu);
                diag[p.v] += p.n * (BETA + 2 * ALPHA * Iv * Iv);
                rhs[p.u]  += BETA * p.n;
                rhs[p.v]  += BETA * p.n;
            }
            std::fill(x.begin(), x.end(), 1.0);
            for (int sweep = 0; sweep < 400; ++sweep) {
                double maxd = 0;
                for (int u = 0; u < unitCount; ++u) {
                    if (!(diag[u] > 0)) { x[u] = 1.0; continue; }
                    double s = rhs[u];
                    for (int pi : adj[u]) {
                        const GainPair &p = pairs[pi];
                        const bool self = (p.u == u);
                        const int other = self ? p.v : p.u;
                        const double Iu = G[u] * (self ? p.iu[ch] : p.iv[ch]);
                        const double Io = G[other] * (self ? p.iv[ch] : p.iu[ch]);
                        s -= (-2 * ALPHA * p.n * Iu * Io) * x[other];
                    }
                    double nx = s / diag[u];
                    if (!std::isfinite(nx)) nx = 1.0;
                    nx = std::max(0.05, std::min(20.0, nx));
                    maxd = std::max(maxd, std::fabs(nx - x[u]));
                    x[u] = nx;
                }
                if (maxd < 1e-9) break;
            }
            for (int u = 0; u < unitCount; ++u)
                G[u] = std::max(0.05, std::min(20.0, G[u] * x[u]));
            if (residPerIter && ch == 1) {
                double num = 0, den = 0;
                for (const auto &p : pairs) {
                    num += p.n * std::fabs(G[p.u] * p.iu[1] - G[p.v] * p.iv[1]);
                    den += p.n;
                }
                residPerIter->push_back(den > 0 ? num / den : 0.0);
            }
        }
        for (int u = 0; u < unitCount; ++u) gains[u][ch] = G[u];
    }
}

// Where each frame's blocks live in the flat unit index space.
struct UnitLayout { int base = 0, bw = 1, bh = 1; };

// Per-(block, block) overlap statistics between every pair of warped frames,
// optionally with the radial term already divided out (so the block gains fit the
// residual, not the vignette they were meant to be relieved of).
//
// Deterministic: accumulated through a hash map for speed, then emitted in sorted
// key order so the pair list — and therefore every Gauss–Seidel sweep — is
// bit-identical run to run.
void accumulatePairStats(const std::vector<WarpedFrame> &fr,
                         const std::vector<UnitLayout> &lay, int blockPx,
                         const VignetteFit &vig, std::vector<GainPair> &out) {
    struct Acc { double n; double su[3]; double sv[3]; };
    std::unordered_map<uint64_t, Acc> acc;
    const int m = (int)fr.size();
    for (int i = 0; i < m; ++i) {
        for (int j = i + 1; j < m; ++j) {
            Rect roi = Rect(fr[i].corner, fr[i].mask.size()) & Rect(fr[j].corner, fr[j].mask.size());
            if (roi.width <= 0 || roi.height <= 0) continue;
            for (int y = 0; y < roi.height; ++y) {
                const int yi = roi.y + y - fr[i].corner.y, yj = roi.y + y - fr[j].corner.y;
                const int oi = roi.x - fr[i].corner.x, oj = roi.x - fr[j].corner.x;
                const uchar *mi = fr[i].mask.ptr<uchar>(yi) + oi;
                const uchar *mj = fr[j].mask.ptr<uchar>(yj) + oj;
                const float *pi = fr[i].lin.ptr<float>(yi) + oi * 3;
                const float *pj = fr[j].lin.ptr<float>(yj) + oj * 3;
                const float *ri = fr[i].radius.ptr<float>(yi) + oi;
                const float *rj = fr[j].radius.ptr<float>(yj) + oj;
                const int byi = yi / blockPx, byj = yj / blockPx;
                uint64_t lastKey = ~0ull;
                Acc *lastAcc = nullptr;
                for (int x = 0; x < roi.width; ++x) {
                    if (!mi[x] || !mj[x]) continue;
                    const int xi = oi + x, xj = oj + x;
                    const int u = lay[i].base + byi * lay[i].bw + std::min(xi / blockPx, lay[i].bw - 1);
                    const int v = lay[j].base + byj * lay[j].bw + std::min(xj / blockPx, lay[j].bw - 1);
                    const uint64_t key = ((uint64_t)(uint32_t)u << 32) | (uint32_t)v;
                    if (key != lastKey || !lastAcc) {
                        lastAcc = &acc[key];
                        lastKey = key;
                    }
                    const float gi = vignetteGain(vig, ri[x]);
                    const float gj = vignetteGain(vig, rj[x]);
                    lastAcc->n += 1;
                    for (int c = 0; c < 3; ++c) {
                        lastAcc->su[c] += pi[x * 3 + c] * gi;
                        lastAcc->sv[c] += pj[x * 3 + c] * gj;
                    }
                }
            }
        }
    }
    std::vector<uint64_t> keys;
    keys.reserve(acc.size());
    for (const auto &kv : acc) keys.push_back(kv.first);
    std::sort(keys.begin(), keys.end());
    out.clear();
    out.reserve(keys.size());
    for (uint64_t k : keys) {
        const Acc &a = acc[k];
        if (!(a.n > 0)) continue;
        GainPair p;
        p.u = (int)(uint32_t)(k >> 32);
        p.v = (int)(uint32_t)(k & 0xFFFFFFFFull);
        p.n = a.n;
        for (int c = 0; c < 3; ++c) { p.iu[c] = a.su[c] / a.n; p.iv[c] = a.sv[c] / a.n; }
        out.push_back(p);
    }
    // Renormalise so the mean sampled intensity sits where GainCompensator's α/β were
    // tuned (mid-grey ≈ 128). A single common scale cancels exactly inside the data
    // term g_u·I_uv − g_v·I_vu; all it fixes is the data-vs-regulariser balance, which
    // would otherwise shift the moment the values became linear (mid-grey sRGB 128 is
    // linear 55) and quietly change how hard the solve pulls.
    double mean[3] = {0, 0, 0}, den = 0;
    for (const auto &p : out) {
        den += p.n;
        for (int c = 0; c < 3; ++c) mean[c] += p.n * 0.5 * (p.iu[c] + p.iv[c]);
    }
    if (den > 0) {
        for (int c = 0; c < 3; ++c) {
            const double s = 128.0 / std::max(mean[c] / den, 1e-3);
            for (auto &p : out) { p.iu[c] *= s; p.iv[c] *= s; }
        }
    }
}

// ───────────── moving-object region ownership (post seam finding) ────────────
//
// A seam finder routes a LINE around disagreement; a person walking through an
// overlap needs REGION ownership. A cut that snakes around half a person still
// yields half a person, which is the artefact users ask for refunds over.
//
// So: find connected components of inter-frame disagreement inside each overlap
// and force each whole component to ONE frame. Every threshold below is set to
// DECLINE rather than act when the evidence is ambiguous — mangling static
// content is far worse than leaving a seam where the DP put it.
struct RegionOwnershipParams {
    double diffFloor      = 24.0;  // absolute 0..255 disagreement floor
    double diffMedianMult = 5.0;   // ...and this multiple of the overlap's median
    double minAreaFrac    = 0.002; // component must be this much of the overlap
    int    minAreaPx      = 40;    // ...and at least this many px
    double maxAreaFrac    = 0.35;  // bigger than this = global disagreement, decline
    double bisectFrac     = 0.20;  // both frames must own ≥ this much to be "bisected"
    int    maxComponents  = 8;     // more than this = disagreeing everywhere, decline
    double maxTotalFrac   = 0.35;  // total reassigned area cap per overlap
    int    containDilate  = 4;     // px of margin a frame must cover to be a candidate
};

// `warped` are the seam finder's own CV_32FC3 canvas tiles, `valid` the coverage
// masks BEFORE find() mutated them, `own` the ownership masks find() produced.
void enforceRegionOwnership(const std::vector<Mat> &warped,
                            const std::vector<Point> &corners,
                            const std::vector<Mat> &valid,
                            std::vector<Mat> &own,
                            const RegionOwnershipParams &P,
                            pano_seam_stats_t *stats, bool diag) {
    const int m = (int)warped.size();
    for (int i = 0; i < m; ++i) {
        for (int j = i + 1; j < m; ++j) {
            Rect roi = Rect(corners[i], valid[i].size()) & Rect(corners[j], valid[j].size());
            if (roi.width < 8 || roi.height < 8) continue;
            const Rect ri(roi.x - corners[i].x, roi.y - corners[i].y, roi.width, roi.height);
            const Rect rj(roi.x - corners[j].x, roi.y - corners[j].y, roi.width, roi.height);

            Mat vi = valid[i](ri), vj = valid[j](rj);
            Mat both; cv::bitwise_and(vi, vj, both);
            const int overlapArea = cv::countNonZero(both);
            if (overlapArea < 400) continue;

            // Mean absolute channel difference, 0..255.
            Mat d(roi.height, roi.width, CV_32F, Scalar::all(0));
            const Mat wi = warped[i](ri), wj = warped[j](rj);
            for (int y = 0; y < roi.height; ++y) {
                const float *a = wi.ptr<float>(y), *b = wj.ptr<float>(y);
                const uchar *mb = both.ptr<uchar>(y);
                float *dp = d.ptr<float>(y);
                for (int x = 0; x < roi.width; ++x) {
                    if (!mb[x]) continue;
                    const float s = std::fabs(a[x * 3] - b[x * 3]) +
                                    std::fabs(a[x * 3 + 1] - b[x * 3 + 1]) +
                                    std::fabs(a[x * 3 + 2] - b[x * 3 + 2]);
                    dp[x] = s / 3.f;
                }
            }
            // Threshold off the overlap's OWN median, so a pair that disagrees
            // everywhere (residual misalignment, an uncompensated exposure step)
            // raises its own bar instead of lighting up.
            std::vector<int> hist(256, 0);
            for (int y = 0; y < roi.height; ++y) {
                const float *dp = d.ptr<float>(y);
                const uchar *mb = both.ptr<uchar>(y);
                for (int x = 0; x < roi.width; ++x)
                    if (mb[x]) ++hist[std::min(255, std::max(0, (int)dp[x]))];
            }
            int acc2 = 0, med = 0;
            for (int k2 = 0; k2 < 256; ++k2) { acc2 += hist[k2]; if (acc2 * 2 >= overlapArea) { med = k2; break; } }
            const double T = std::max(P.diffFloor, P.diffMedianMult * med);

            Mat bin(roi.height, roi.width, CV_8U, Scalar::all(0));
            for (int y = 0; y < roi.height; ++y) {
                const float *dp = d.ptr<float>(y);
                const uchar *mb = both.ptr<uchar>(y);
                uchar *bp = bin.ptr<uchar>(y);
                for (int x = 0; x < roi.width; ++x) if (mb[x] && dp[x] > T) bp[x] = 255;
            }
            if (cv::countNonZero(bin) == 0) continue;
            Mat k3 = cv::getStructuringElement(cv::MORPH_ELLIPSE, Size(3, 3));
            Mat k7 = cv::getStructuringElement(cv::MORPH_ELLIPSE, Size(7, 7));
            cv::morphologyEx(bin, bin, cv::MORPH_OPEN, k3);
            cv::morphologyEx(bin, bin, cv::MORPH_CLOSE, k7);

            Mat labels, cstats, centroids;
            const int nlab = cv::connectedComponentsWithStats(bin, labels, cstats, centroids, 8, CV_32S);
            if (nlab <= 1) continue;

            const int minArea = std::max(P.minAreaPx, (int)std::lround(P.minAreaFrac * overlapArea));
            std::vector<int> cand;
            for (int c = 1; c < nlab; ++c)
                if (cstats.at<int>(c, cv::CC_STAT_AREA) >= minArea) cand.push_back(c);
            if (cand.empty()) continue;
            if (stats) stats->components_considered += (int)cand.size();
            if ((int)cand.size() > P.maxComponents) {
                if (stats) ++stats->pairs_declined;
                if (diag) fprintf(stderr, "PANO_CV: seam-region pair %d-%d declined (%zu components)\n",
                                  i, j, cand.size());
                continue;
            }

            Mat oi = own[i](ri), oj = own[j](rj);
            Mat oiSave = oi.clone(), ojSave = oj.clone();
            long long reassigned = 0;
            bool declined = false;
            int applied = 0;
            for (int c : cand) {
                const int area = cstats.at<int>(c, cv::CC_STAT_AREA);
                if (area > P.maxAreaFrac * overlapArea) { declined = true; break; }
                Rect cb(cstats.at<int>(c, cv::CC_STAT_LEFT), cstats.at<int>(c, cv::CC_STAT_TOP),
                        cstats.at<int>(c, cv::CC_STAT_WIDTH), cstats.at<int>(c, cv::CC_STAT_HEIGHT));
                // Work in a box padded BEYOND the overlap. The containment test below has
                // to be able to look at what lies just outside the shared area — that is
                // precisely where a frame's coverage ends — so the box is deliberately not
                // clipped to the overlap. Component pixels only exist inside it; anything
                // outside is simply not part of the component.
                const int pad = P.containDilate + 2;
                const Rect cbx(cb.x - pad, cb.y - pad, cb.width + 2 * pad, cb.height + 2 * pad);
                const Rect inRoi = cbx & Rect(0, 0, roi.width, roi.height);
                Mat comp = Mat::zeros(cbx.size(), CV_8U);
                for (int y = 0; y < inRoi.height; ++y) {
                    const int *lp = labels.ptr<int>(inRoi.y + y) + inRoi.x;
                    uchar *cp = comp.ptr<uchar>(inRoi.y - cbx.y + y) + (inRoi.x - cbx.x);
                    for (int x = 0; x < inRoi.width; ++x) if (lp[x] == c) cp[x] = 255;
                }
                Mat grown;
                cv::dilate(comp, grown, cv::getStructuringElement(
                    cv::MORPH_ELLIPSE, Size(2 * P.containDilate + 1, 2 * P.containDilate + 1)));

                // How much of the component each frame currently owns.
                int ownI = 0;
                for (int y = 0; y < inRoi.height; ++y) {
                    const uchar *cp = comp.ptr<uchar>(inRoi.y - cbx.y + y) + (inRoi.x - cbx.x);
                    const uchar *op = oi.ptr<uchar>(inRoi.y + y) + inRoi.x;
                    for (int x = 0; x < inRoi.width; ++x) if (cp[x] && op[x]) ++ownI;
                }
                const double fracI = (double)ownI / std::max(area, 1);
                if (diag)
                    fprintf(stderr, "PANO_CV: seam-region comp %d-%d area=%d/%d fracI=%.3f\n",
                            i, j, area, overlapArea, fracI);
                if (fracI < P.bisectFrac || fracI > 1.0 - P.bisectFrac) continue;  // already whole

                // Candidacy: a frame can only supply the WHOLE object if its coverage
                // extends past the component's edge. A component that runs up against the
                // edge of frame f's valid area means the object continues outside f, and
                // taking it all from f would cut it just as badly. Judged against f's FULL
                // coverage mask (off the canvas counts as uncovered), not against the
                // shared area — inside the overlap both frames cover everything by
                // definition, so testing there would always say yes.
                auto contains = [&](const Mat &vfull, const Point &off) {
                    for (int y = 0; y < cbx.height; ++y) {
                        const uchar *gp = grown.ptr<uchar>(y);
                        const int vy = cbx.y + y + off.y;
                        for (int x = 0; x < cbx.width; ++x) {
                            if (!gp[x]) continue;
                            const int vx = cbx.x + x + off.x;
                            if (vy < 0 || vx < 0 || vy >= vfull.rows || vx >= vfull.cols) return false;
                            if (!vfull.at<uchar>(vy, vx)) return false;
                        }
                    }
                    return true;
                };
                const bool canI = contains(valid[i], Point(ri.x, ri.y));
                const bool canJ = contains(valid[j], Point(rj.x, rj.y));
                if (diag)
                    fprintf(stderr, "PANO_CV: seam-region cand %d-%d canI=%d canJ=%d\n",
                            i, j, canI ? 1 : 0, canJ ? 1 : 0);
                if (!canI && !canJ) continue;                    // neither can hold it — decline
                // Among the frames that CAN hold it, take the one the seam finder already
                // preferred for most of the region: the smallest departure from the DP's
                // globally-optimal cut that still yields one whole object.
                const bool ownerIsI = canI && (!canJ || fracI >= 0.5);

                for (int y = 0; y < inRoi.height; ++y) {
                    const uchar *cp = comp.ptr<uchar>(inRoi.y - cbx.y + y) + (inRoi.x - cbx.x);
                    uchar *pi2 = oi.ptr<uchar>(inRoi.y + y) + inRoi.x;
                    uchar *pj2 = oj.ptr<uchar>(inRoi.y + y) + inRoi.x;
                    for (int x = 0; x < inRoi.width; ++x) {
                        if (!cp[x]) continue;
                        pi2[x] = ownerIsI ? 255 : 0;
                        pj2[x] = ownerIsI ? 0 : 255;
                    }
                }
                reassigned += area;
                ++applied;
                if (reassigned > (long long)(P.maxTotalFrac * overlapArea)) { declined = true; break; }
            }
            if (declined) {
                oiSave.copyTo(oi); ojSave.copyTo(oj);
                if (stats) ++stats->pairs_declined;
                if (diag) fprintf(stderr, "PANO_CV: seam-region pair %d-%d declined (area guard)\n", i, j);
                continue;
            }
            if (stats) stats->components_owned += applied;
            if (diag && applied)
                fprintf(stderr, "PANO_CV: seam-region pair %d-%d: %d component(s) forced whole (T=%.1f med=%d)\n",
                        i, j, applied, T, med);
        }
    }
}

} // namespace

extern "C" {

const char *pano_cv_backend(void) {
    return "opencv (features2d,calib3d,stitching)";
}

pano_status_t pano_cv_register(const pano_image_t *images, int32_t image_count,
                               pano_camera_model_t model, float match_conf,
                               const uint8_t *match_mask, double focal_prior,
                               const float *directions,
                               pano_registration_t *out_result) {
    return pano_cv_register_ex(images, image_count, model, match_conf, match_mask,
                               focal_prior, directions, nullptr, nullptr, out_result);
}

pano_status_t pano_cv_register_ex(const pano_image_t *images, int32_t image_count,
                                  pano_camera_model_t model, float match_conf,
                                  const uint8_t *match_mask, double focal_prior,
                                  const float *directions,
                                  const pano_camera_prior_t *priors,
                                  const pano_register_opts_t *opts,
                                  pano_registration_t *out_result) {
    using namespace cv::detail;
    if (!out_result || !images || image_count <= 0) return PANO_ERR_INVALID_INPUT;
    memset(out_result, 0, sizeof(*out_result));

    const int n = image_count;
    const bool affine = (model == PANO_CAMERA_AFFINE);
    const float conf = (match_conf > 0.f && match_conf <= 1.f) ? match_conf : 0.65f;
    const int wantDetector = opts ? opts->detector : PANO_DETECTOR_AUTO;
    const int wantWave     = opts ? opts->wave_mode : PANO_WAVE_AUTO;
    const bool wantK1      = opts && opts->estimate_distortion != 0;
    const bool camDiag     = getenv("PANO_CV_DIAG") != nullptr;

    std::lock_guard<std::mutex> rngLock(matchingMutex());
    seedMatchingRNGs();

    // Allocate the full-size output up front; unmatched images stay valid=0.
    pano_camera_t *cams = (pano_camera_t *)calloc((size_t)n, sizeof(pano_camera_t));
    if (!cams) return PANO_ERR_OUT_OF_MEMORY;
    for (int i = 0; i < n; ++i) { identity9(cams[i].H); identity9(cams[i].R); cams[i].pano_group = -1; }

    int detectorUsed = PANO_DETECTOR_ORB;
    int waveUsed = PANO_WAVE_NONE;
    double adoptedK1 = 0;
    double residualFinal = 0, residualPinhole = 0;

    try {
        // 0) Per-frame lens model. When the caller MEASURED the lens we remove it from
        //    the pixels before any feature runs, so everything downstream — matching,
        //    the estimator, BundleAdjusterRay — sees an ideal pinhole camera. See the
        //    Lens comment block above for why the distortion then has to be folded
        //    back into the exported maps/points rather than left in the geometry.
        std::vector<Lens> lens((size_t)n);
        bool anyMeasuredDistortion = false;
        for (int i = 0; i < n; ++i) {
            const double w = images[i].width, h = images[i].height;
            if (!priors || !priors[i].has_distortion) continue;
            const double k1 = priors[i].k1, k2 = priors[i].k2;
            if (!std::isfinite(k1) || !std::isfinite(k2) || (k1 == 0 && k2 == 0)) continue;
            const double f = (priors[i].focal > 0) ? priors[i].focal
                                                   : (focal_prior > 0 ? focal_prior : 1.2 * std::max(w, h));
            const double a = priors[i].aspect > 0 ? priors[i].aspect : 1.0;
            const double cx = priors[i].ppx >= 0 ? priors[i].ppx : w * 0.5;
            const double cy = priors[i].ppy >= 0 ? priors[i].ppy : h * 0.5;
            lens[i] = makeLens(f, a, cx, cy, k1, k2);
            if (lens[i].active) anyMeasuredDistortion = true;
        }
        auto prepped = [&](int i) {
            Mat bgr = toBGR(images[i]);
            return lens[i].active ? undistortImage(bgr, lens[i]) : bgr;
        };

        // 1) STAGE A — topology. Cheap ORB, only ever asked "do these two frames
        //    overlap at all". This is the O(n²) pass and must stay cheap.
        Ptr<Feature2D> orb = ORB::create(2500);
        std::vector<ImageFeatures> features(n);
        for (int i = 0; i < n; ++i) {
            Mat bgr = prepped(i);
            computeImageFeatures(orb, bgr, features[i]);
            features[i].img_idx = i;
        }

        // 2) Pairwise matching. With a caller-supplied mask, only angularly-close pairs
        //    are matched (O(n·k) instead of O(n²) for big guided-capture sets).
        Mat maskA;
        if (match_mask) maskA = Mat(n, n, CV_8U, const_cast<uint8_t *>(match_mask)).clone();
        // NOTE ON THE LOWE RATIO: OpenCV turns the matcher's `match_conf` argument into
        // a ratio as (1 − match_conf), so the app's default 0.5 means ratio 0.5. That is
        // stricter than SIFT's conventional 0.7–0.8, and loosening it was tried and
        // REVERTED: on repetitive texture the extra matches are exactly the aliased ones
        // (on the 48 px-grid fixture, ratio 0.75 resurrected the spurious 60°- and
        // 80°-apart edges and pushed pairwise residual from 0.63 px to 9.24 px).
        // Ambiguity rejection is the whole job of the ratio test and repetitive content
        // is genuinely ambiguous, so both stages keep the caller's value.
        auto runMatcher = [&](std::vector<ImageFeatures> &fs, std::vector<MatchesInfo> &out,
                              const Mat *mask) {
            // Every matching entry point re-seeds: OpenCV's FLANN tables come from the
            // process-global rand() and RANSAC from cv::theRNG(), so a second matching
            // pass in the same process would otherwise see a different RNG stream than
            // a fresh launch. Registration must stay a pure function of its inputs.
            seedMatchingRNGs();
            // The matcher does a k=2 knnMatch, and FLANN ASSERTS (rather than returning
            // empty) when an index holds fewer points than k. A frame that yielded 0 or 1
            // descriptors — a blown-out sky, a lens cap, a frame the strong detector found
            // nothing in — therefore aborts the whole registration with
            // "(size_t)knn <= index_->size()". Such a frame can never match anything
            // anyway, so mask it out of every pair rather than letting it take the set
            // down with it.
            Mat eff = mask ? mask->clone() : Mat::ones(n, n, CV_8U);
            for (int i = 0; i < n; ++i) {
                eff.at<uint8_t>(i, i) = 0;
                if ((int)fs[i].descriptors.rows >= 2) continue;
                for (int j = 0; j < n; ++j) { eff.at<uint8_t>(i, j) = 0; eff.at<uint8_t>(j, i) = 0; }
            }
            UMat effU; eff.copyTo(effU);
            if (affine) {
                AffineBestOf2NearestMatcher m2(false, false, conf);
                m2(fs, out, effU);
                m2.collectGarbage();
            } else {
                BestOf2NearestMatcher m2(false, conf);
                m2(fs, out, effU);
                m2.collectGarbage();
            }
        };
        std::vector<MatchesInfo> pairwise;
        runMatcher(features, pairwise, match_mask ? &maskA : nullptr);

        // The yardstick for "did the strong detector do at least as well?": how many
        // frames it connects, and how many of its edges carry enough inliers to fix a
        // homography on their own (12 — the same "healthy edge" bar the island rescue
        // uses). Total inlier MASS is recorded for diagnostics but is deliberately not
        // a criterion; see the adoption gate below.
        struct GraphScore { int largest; int healthyEdges; long long inliers; };
        auto graphScore = [&](const std::vector<MatchesInfo> &pw) {
            std::vector<int> parent(n);
            std::iota(parent.begin(), parent.end(), 0);
            std::function<int(int)> find = [&](int x) {
                while (parent[x] != x) { parent[x] = parent[parent[x]]; x = parent[x]; }
                return x;
            };
            GraphScore g{ 0, 0, 0 };
            for (const auto &m : pw) {
                if (m.src_img_idx < 0 || m.dst_img_idx < 0 || m.H.empty() || m.num_inliers <= 0) continue;
                if (m.src_img_idx < m.dst_img_idx) {
                    g.inliers += m.num_inliers;
                    if (m.num_inliers >= 12) ++g.healthyEdges;
                }
                if (m.confidence > conf) parent[find(m.src_img_idx)] = find(m.dst_img_idx);
            }
            std::vector<int> size(n, 0);
            for (int i = 0; i < n; ++i) g.largest = std::max(g.largest, ++size[find(i)]);
            return g;
        };
        const auto scoreA = graphScore(pairwise);

        // 3) STAGE B — geometry. Re-detect with the strong detector and re-match ONLY
        //    the pairs stage A found plausible, then hand those correspondences to the
        //    solve. ORB's binary descriptors at registration resolution are weak on low
        //    texture, blur, illumination change and scale change; almost every retry
        //    path further down (the adjuster NaN retry, the strict-confidence re-solve,
        //    the island rescue) exists to survive ORB's false matches. Better
        //    correspondences are the cheaper fix, and confining the strong detector to
        //    surviving pairs keeps the O(n²) cost on ORB where it belongs.
        {
            int strongKind = PANO_DETECTOR_ORB;
            Ptr<Feature2D> strong = makeStrongDetector(wantDetector, &strongKind);
            Mat maskB = Mat::zeros(n, n, CV_8U);
            std::vector<char> touched(n, 0);
            int survivingPairs = 0;
            for (const auto &m : pairwise) {
                if (m.src_img_idx < 0 || m.dst_img_idx < 0 || m.H.empty() || m.num_inliers <= 0) continue;
                maskB.at<uint8_t>(m.src_img_idx, m.dst_img_idx) = 1;
                maskB.at<uint8_t>(m.dst_img_idx, m.src_img_idx) = 1;
                touched[m.src_img_idx] = touched[m.dst_img_idx] = 1;
                if (m.src_img_idx < m.dst_img_idx) ++survivingPairs;
            }
            // When ORB failed to connect the whole set, "the pairs that survived" is the
            // wrong question — the missing pairs are the failure. Hand the strong pass
            // the full topology problem instead (still honouring a caller-supplied
            // angular mask). This is the low-texture case that produces refunds: an
            // evenly-lit interior can yield ZERO ORB pairs and register perfectly on
            // SIFT. It costs an O(n²) strong match, but only on a set that was
            // otherwise going to fail outright.
            //
            // Bounded, though: an unmasked strong match over a 200-frame set is minutes
            // of work, and a slow hang is worse than a fast failure. A caller-supplied
            // angular mask already bounds it to O(n·k) at any size; without one, only
            // small sets get the second chance.
            const bool orbUnderConnected = scoreA.largest < n &&
                                           (match_mask != nullptr || n <= 30);
            if (orbUnderConnected) {
                for (int i = 0; i < n; ++i)
                    for (int j = 0; j < n; ++j)
                        if (i != j && (!match_mask || match_mask[i * n + j]))
                            maskB.at<uint8_t>(i, j) = 1;
                for (int i = 0; i < n; ++i) touched[i] = 1;
                survivingPairs = std::max(survivingPairs, 1);
            }
            int touchedCount = 0;
            for (int i = 0; i < n; ++i) touchedCount += touched[i] ? 1 : 0;
            if (strong && survivingPairs > 0 && touchedCount >= 2) {
                // Detect on EVERY frame, not just the touched ones. OpenCV's CpuMatcher
                // asserts that two frames' descriptors share a type, so a set that mixed
                // ORB (CV_8U) and SIFT (CV_32F) frames would abort the moment the island
                // rescue below re-matched an untouched frame against a touched one.
                // Detection is per-frame anyway; the O(n²) saving lives in the MATCHING,
                // which stays confined to the surviving pairs.
                std::vector<ImageFeatures> featB(n);
                int descType = -1, descCols = 0;
                for (int i = 0; i < n; ++i) {
                    Mat bgr = prepped(i);
                    ImageFeatures f;
                    if (!bgr.empty()) computeImageFeatures(strong, bgr, f);
                    f.img_idx = i;
                    f.img_size = features[i].img_size;
                    if (!f.descriptors.empty() && descType < 0) {
                        descType = f.descriptors.type();
                        descCols = f.descriptors.cols;
                    }
                    featB[i] = f;
                }
                // A frame that yielded nothing has an empty (CV_8U by default) descriptor
                // Mat — retype it so it can never trip that same assert.
                if (descType >= 0)
                    for (int i = 0; i < n; ++i)
                        if (featB[i].descriptors.empty())
                            featB[i].descriptors = UMat(0, std::max(descCols, 1), descType);
                std::vector<MatchesInfo> pairB;
                runMatcher(featB, pairB, &maskB);
                const auto scoreB = graphScore(pairB);
                // The gate is a SAFETY NET, not a beauty contest. A more discriminative
                // descriptor is better by construction, so adopt unless the strong pass
                // visibly failed: it must connect at least as many frames, and carry a
                // spanning tree's worth of individually healthy edges.
                //
                // Raw inlier COUNT is deliberately NOT a criterion. Under the same Lowe
                // ratio SIFT returns roughly a quarter of ORB's inliers (measured across
                // these fixtures: 579→133, 668→256, 297→127) because it rejects the
                // ambiguous ones — on the grid fixture that quarter is the real matches
                // and the rest were aliased grid crossings. Requiring parity would
                // reject the better correspondence set every single time.
                const bool adopt = scoreB.largest >= scoreA.largest &&
                                   scoreB.healthyEdges >= std::max(1, scoreB.largest - 1);
                if (camDiag)
                    fprintf(stderr, "PANO_CV: stage-B detector=%d pairs=%d%s comp %d->%d healthy %d->%d inliers %lld->%lld %s\n",
                            strongKind, survivingPairs, orbUnderConnected ? " (full mask: ORB under-connected)" : "",
                            scoreA.largest, scoreB.largest, scoreA.healthyEdges, scoreB.healthyEdges,
                            scoreA.inliers, scoreB.inliers, adopt ? "ADOPTED" : "rejected");
                if (adopt) {
                    features = std::move(featB);
                    pairwise = std::move(pairB);
                    detectorUsed = strongKind;
                }
            } else if (camDiag) {
                fprintf(stderr, "PANO_CV: stage-B skipped (detector=%d pairs=%d touched=%d)\n",
                        strongKind, survivingPairs, touchedCount);
            }
        }

        // 4) Lens distortion when the caller measured NONE. A single shared k1 for the
        //    set, found by 1-D search minimising the total pairwise reprojection
        //    residual over the inlier correspondences, adopted only if it measurably
        //    beats k1 = 0. One coefficient for the whole set is the right model: it is
        //    what a single lens actually contributes, and a per-frame k1 on top of a
        //    rotation-only solve is unidentifiable from overlap alone.
        //
        //    Applied by undistorting the KEYPOINT COORDINATES and refitting each pair's
        //    homography from its existing inlier set — not by re-detecting. A few px of
        //    radial shift does not change a descriptor computed over a local patch, so
        //    re-detection would burn a second SIFT pass to reproduce the same matches.
        {
            struct PairPts { int a, b; std::vector<Point2f> pa, pb; };
            std::vector<PairPts> pairPts;
            for (const auto &m : pairwise) {
                if (m.src_img_idx < 0 || m.dst_img_idx < 0 || m.src_img_idx >= m.dst_img_idx) continue;
                if (m.H.empty() || m.num_inliers < 12 || m.confidence < 0.4) continue;
                const auto &fs = features[m.src_img_idx].keypoints;
                const auto &fd = features[m.dst_img_idx].keypoints;
                PairPts pp; pp.a = m.src_img_idx; pp.b = m.dst_img_idx;
                for (size_t t = 0; t < m.matches.size() && pp.pa.size() < 200; ++t) {
                    if (t < m.inliers_mask.size() && !m.inliers_mask[(int)t]) continue;
                    const cv::DMatch &dm = m.matches[t];
                    if (dm.queryIdx < 0 || dm.trainIdx < 0 ||
                        dm.queryIdx >= (int)fs.size() || dm.trainIdx >= (int)fd.size()) continue;
                    pp.pa.push_back(fs[dm.queryIdx].pt);
                    pp.pb.push_back(fd[dm.trainIdx].pt);
                }
                if (pp.pa.size() >= 12) pairPts.push_back(std::move(pp));
            }

            // A working focal for the normalised coordinates. Measured > EXIF > autocalib
            // from the homographies > a plausible ~55° default.
            double f0 = 0;
            if (priors) {
                std::vector<double> pf;
                for (int i = 0; i < n; ++i) if (priors[i].focal > 0) pf.push_back(priors[i].focal);
                if (!pf.empty()) { std::sort(pf.begin(), pf.end()); f0 = pf[pf.size() / 2]; }
            }
            if (f0 <= 0 && focal_prior > 0) f0 = focal_prior;
            if (f0 <= 0) {
                try {
                    std::vector<double> focals;
                    estimateFocal(features, pairwise, focals);
                    std::vector<double> ok;
                    for (double f : focals) if (std::isfinite(f) && f > 0) ok.push_back(f);
                    if (!ok.empty()) { std::sort(ok.begin(), ok.end()); f0 = ok[ok.size() / 2]; }
                } catch (const cv::Exception &) { }
            }
            if (!(f0 > 0) || !std::isfinite(f0))
                f0 = 1.2 * std::max(images[0].width, images[0].height);

            // Total residual (mean symmetric transfer error, px) for a candidate k1.
            //
            // Measured on HELD-OUT correspondences: each pair's homography is fitted on
            // the even-indexed points and scored on the odd ones, then the halves swap.
            // Scoring on the same points the homography was fitted to is optimistically
            // biased by construction, and biased in the direction that matters here —
            // it let a spurious k1 ≈ −0.075 "improve" a set rendered through an exactly
            // pinhole camera, because bending the points slightly gives the 8-DOF fit
            // more to work with. Held out, a wrong k1 can only make things worse.
            //
            // findHomography with method 0 is plain DLT over the supplied points — no
            // RANSAC, so this consumes no RNG and stays deterministic.
            //
            // Scored as the MEDIAN per-point error, not the mean. A pan can easily
            // include a pair at the edge of overlap that matched a handful of features
            // it should not have; averaging, one such pair with a ~150 px residual
            // swamps eight good ones (measured: an exactly pinhole set scored 18.9 px
            // mean, which is meaningless, and the search then "improved" it by bending
            // k1 to −0.36). The median ignores a minority of bad pairs and leaves the
            // 1-D search reading the geometry the good pairs agree on.
            auto residualForK1 = [&](double k1) -> double {
                std::vector<double> errs;
                for (const auto &pp : pairPts) {
                    const Lens La = makeLens(f0, 1.0, images[pp.a].width * 0.5,
                                             images[pp.a].height * 0.5, k1, 0);
                    const Lens Lb = makeLens(f0, 1.0, images[pp.b].width * 0.5,
                                             images[pp.b].height * 0.5, k1, 0);
                    std::vector<Point2f> ua(pp.pa.size()), ub(pp.pb.size());
                    for (size_t t = 0; t < pp.pa.size(); ++t) {
                        double x, y;
                        undistortPx(La, pp.pa[t].x, pp.pa[t].y, &x, &y); ua[t] = Point2f((float)x, (float)y);
                        undistortPx(Lb, pp.pb[t].x, pp.pb[t].y, &x, &y); ub[t] = Point2f((float)x, (float)y);
                    }
                    for (int half = 0; half < 2; ++half) {
                        std::vector<Point2f> fa, fb, ha, hb;   // fit set / held-out set
                        for (size_t t = 0; t < ua.size(); ++t) {
                            if ((int)(t % 2) == half) { fa.push_back(ua[t]); fb.push_back(ub[t]); }
                            else                      { ha.push_back(ua[t]); hb.push_back(ub[t]); }
                        }
                        if (fa.size() < 6 || ha.empty()) continue;
                        Mat H;
                        try { H = cv::findHomography(fa, fb, 0); } catch (const cv::Exception &) { continue; }
                        if (H.empty()) continue;
                        Mat Hi;
                        try { Hi = H.inv(); } catch (const cv::Exception &) { continue; }
                        std::vector<Point2f> fwd, bwd;
                        cv::perspectiveTransform(ha, fwd, H);
                        cv::perspectiveTransform(hb, bwd, Hi);
                        for (size_t t = 0; t < ha.size(); ++t) {
                            const double e1 = cv::norm(fwd[t] - hb[t]);
                            const double e2 = cv::norm(bwd[t] - ha[t]);
                            if (!std::isfinite(e1) || !std::isfinite(e2)) continue;
                            errs.push_back(0.5 * (e1 + e2));
                        }
                    }
                }
                if (errs.empty()) return std::numeric_limits<double>::quiet_NaN();
                const size_t mid = errs.size() / 2;
                std::nth_element(errs.begin(), errs.begin() + mid, errs.end());
                return errs[mid];
            };

            const double basePinhole = pairPts.empty()
                ? std::numeric_limits<double>::quiet_NaN() : residualForK1(0.0);
            residualPinhole = std::isfinite(basePinhole) ? basePinhole : 0;
            residualFinal = residualPinhole;

            if (wantK1 && !anyMeasuredDistortion && !affine && std::isfinite(basePinhole) &&
                pairPts.size() >= 1) {
                // Physically plausible bound: barrel is k1 < 0 in this convention, and
                // even a 12 mm-equivalent phone ultra-wide sits around −0.3. Pincushion
                // (long primes) is mildly positive. Coarse sweep, then a local refine.
                const double LO = -0.45, HI = 0.20;
                double best = 0, bestErr = basePinhole;
                for (int s = 0; s <= 26; ++s) {
                    const double k1 = LO + (HI - LO) * s / 26.0;
                    const double e = residualForK1(k1);
                    if (std::isfinite(e) && e < bestErr) { bestErr = e; best = k1; }
                }
                if (best != 0) {
                    const double step = (HI - LO) / 26.0;
                    for (int s = -10; s <= 10; ++s) {
                        const double k1 = best + step * s / 10.0;
                        if (k1 < LO || k1 > HI) continue;
                        const double e = residualForK1(k1);
                        if (std::isfinite(e) && e < bestErr) { bestErr = e; best = k1; }
                    }
                }
                // Only adopt a model that measurably pays for itself. A 5% residual cut
                // is well above the noise of refitting the same inliers; below that,
                // staying pinhole is the honest answer.
                if (best != 0 && bestErr < basePinhole * 0.95) {
                    adoptedK1 = best;
                    residualFinal = bestErr;
                    for (int i = 0; i < n; ++i)
                        lens[i] = makeLens(f0, 1.0, images[i].width * 0.5, images[i].height * 0.5,
                                           adoptedK1, 0.0);
                    // Move every keypoint into ideal-pinhole space and refit each pair's
                    // homography from its own inliers, so the estimator and the bundle
                    // adjuster below both operate on undistorted geometry.
                    for (int i = 0; i < n; ++i) {
                        if (!lens[i].active) continue;
                        for (auto &kp : features[i].keypoints) {
                            double x, y;
                            undistortPx(lens[i], kp.pt.x, kp.pt.y, &x, &y);
                            kp.pt = Point2f((float)x, (float)y);
                        }
                    }
                    for (auto &m : pairwise) {
                        if (m.src_img_idx < 0 || m.dst_img_idx < 0 || m.H.empty() || m.num_inliers < 4) continue;
                        const auto &fs = features[m.src_img_idx].keypoints;
                        const auto &fd = features[m.dst_img_idx].keypoints;
                        std::vector<Point2f> pa, pb;
                        for (size_t t = 0; t < m.matches.size(); ++t) {
                            if (t < m.inliers_mask.size() && !m.inliers_mask[(int)t]) continue;
                            const cv::DMatch &dm = m.matches[t];
                            if (dm.queryIdx < 0 || dm.trainIdx < 0 ||
                                dm.queryIdx >= (int)fs.size() || dm.trainIdx >= (int)fd.size()) continue;
                            pa.push_back(fs[dm.queryIdx].pt);
                            pb.push_back(fd[dm.trainIdx].pt);
                        }
                        if (pa.size() < 4) continue;
                        Mat H;
                        try { H = cv::findHomography(pa, pb, 0); } catch (const cv::Exception &) { continue; }
                        if (!H.empty()) H.convertTo(m.H, m.H.type());
                    }
                }
                if (camDiag)
                    fprintf(stderr, "PANO_CV: k1 search base=%.4fpx best=%.4fpx k1=%.4f %s\n",
                            basePinhole, bestErr, best,
                            adoptedK1 != 0 ? "ADOPTED" : "rejected (pinhole)");
            } else if (anyMeasuredDistortion) {
                // Measured lens: the pixels were already undistorted before detection,
                // so the residual we just measured IS the post-undistortion residual.
                double sum = 0; int cnt = 0;
                for (int i = 0; i < n; ++i) if (lens[i].active) { sum += lens[i].k1; ++cnt; }
                adoptedK1 = cnt ? sum / cnt : 0;
            }
        }

        // 5) Keep the largest connected set of matched images = one panorama.
        // leaveBiggestComponent REINDEXES features/pairwise to the kept subset and
        // discards every edge touching a dropped frame — so first save ALL usable
        // edges for the island-rescue pass below (step 6.5). Dropped frames are
        // often whole ISLANDS: clusters matched confidently to each other but
        // linked to the main component only by a weak edge (low-texture room
        // surfaces), and the component cut discarded the entire cluster.
        struct SavedEdge { int a; int b; float conf; int inliers; cv::Mat H; };  // H maps a→b
        std::vector<SavedEdge> savedEdges;
        // Inlier correspondences for local mesh warping: harvested NOW (pairwise
        // still carries per-match keypoints + inlier masks in original indexing;
        // leaveBiggestComponent destroys both). ~300/pair keeps the export small.
        std::vector<pano_match_pt_t> matchPts;
        for (const auto &m : pairwise) {
            if (m.src_img_idx < 0 || m.dst_img_idx < 0 || m.H.empty() || m.num_inliers <= 0) continue;
            savedEdges.push_back({ m.src_img_idx, m.dst_img_idx, (float)m.confidence,
                                   m.num_inliers, m.H.clone() });
            if (m.confidence < 0.4) continue;
            const auto &fs = features[m.src_img_idx].keypoints;
            const auto &fd = features[m.dst_img_idx].keypoints;
            int taken = 0;
            for (size_t t = 0; t < m.matches.size() && taken < 300; ++t) {
                if (t < m.inliers_mask.size() && !m.inliers_mask[(int)t]) continue;
                const cv::DMatch &dm = m.matches[t];
                if (dm.queryIdx < 0 || dm.trainIdx < 0 ||
                    dm.queryIdx >= (int)fs.size() || dm.trainIdx >= (int)fd.size()) continue;
                const cv::Point2f &ps = fs[dm.queryIdx].pt, &pd = fd[dm.trainIdx].pt;
                // Keypoints live in ideal-pinhole space whenever a lens was removed;
                // push them back through the forward model so EXPORTED correspondences
                // are in the original frame's pixels, per the pano_camera_t contract.
                double sx, sy, dx, dy;
                distortPx(lens[m.src_img_idx], ps.x, ps.y, &sx, &sy);
                distortPx(lens[m.dst_img_idx], pd.x, pd.y, &dx, &dy);
                matchPts.push_back({ m.src_img_idx, m.dst_img_idx,
                                     (float)sx, (float)sy, (float)dx, (float)dy });
                ++taken;
            }
        }
        // Keep the ORIGINAL features (leaveBiggestComponent reindexes the vector):
        // the unmasked re-match rescue in step 6.5 needs the dropped frames'
        // features again. UMat copies are shallow — this is cheap.
        std::vector<ImageFeatures> featuresAll = features;
        std::vector<int> kept = leaveBiggestComponent(features, pairwise, conf);
        const int k = (int)features.size();
        if (k < 1) { free(cams); return PANO_ERR_NEED_MORE_IMAGES; }
        if (k == 1) {
            // Single usable image — trivial pass-through.
            cams[kept[0]].valid = 1; cams[kept[0]].pano_group = 0;
            identity9(cams[kept[0]].H); identity9(cams[kept[0]].R);
            out_result->cameras = cams; out_result->image_count = n;
            out_result->pano_count = 1; out_result->warped_image_scale = 0;
            out_result->detector_used = detectorUsed;
            out_result->wave_mode_used = PANO_WAVE_NONE;
            out_result->estimated_k1 = adoptedK1;
            out_result->residual_px = residualFinal;
            out_result->residual_px_pinhole = residualPinhole;
            return PANO_OK;
        }

        // 6) Chain pairwise homographies over a BFS tree rooted at subset 0 to get
        //    each image → reference (subset 0) homography. Robust for partial overlap.
        auto matchH = [&](int a, int b, Mat &Hout) -> bool {
            const MatchesInfo &m = pairwise[a * k + b];
            if (m.H.empty() || m.num_inliers <= 0) return false;
            m.H.convertTo(Hout, CV_64F);
            return true;
        };

        std::vector<Mat> Href(k);              // image i (subset) → reference
        std::vector<char> have(k, 0);
        Href[0] = Mat::eye(3, 3, CV_64F); have[0] = 1;
        std::queue<int> q; q.push(0);
        while (!q.empty()) {
            int p = q.front(); q.pop();
            for (int c = 0; c < k; ++c) {
                if (have[c] || c == p) continue;
                Mat Hcp; // child → parent
                Mat tmp;
                if (matchH(c, p, tmp)) {           // c→p directly
                    Hcp = tmp;
                } else if (matchH(p, c, tmp)) {     // invert p→c
                    Hcp = tmp.inv();
                } else {
                    continue;
                }
                Href[c] = Href[p] * Hcp;            // c→ref = p→ref ∘ c→p
                have[c] = 1; q.push(c);
            }
        }

        // 7) Best-effort camera params (focal/R) for the spherical/cylindrical path.
        if (camDiag) {
            for (const auto &m : pairwise) {
                if (m.src_img_idx < 0 || m.dst_img_idx < 0 || m.src_img_idx >= m.dst_img_idx) continue;
                fprintf(stderr, "PANO_CV: edge %d-%d conf=%.3f inliers=%d matches=%zu\n",
                        m.src_img_idx, m.dst_img_idx, m.confidence, m.num_inliers, m.matches.size());
            }
        }
        std::vector<CameraParams> cameras;
        bool haveCameras = false;
        try {
            Ptr<Estimator> estimator = affine
                ? Ptr<Estimator>(makePtr<AffineBasedEstimator>())
                : Ptr<Estimator>(makePtr<HomographyBasedEstimator>());
            if ((*estimator)(features, pairwise, cameras)) {
                if (camDiag) {
                    for (size_t i = 0; i < cameras.size(); ++i)
                        fprintf(stderr, "PANO_CV: estimator cam %zu focal=%.3f ppx=%.1f ppy=%.1f\n",
                                i, cameras[i].focal, cameras[i].ppx, cameras[i].ppy);
                }
                for (auto &cam : cameras) { Mat R; cam.R.convertTo(R, CV_32F); cam.R = R; }
                // Seed the intrinsics. A MEASURED per-frame focal wins; `focal_prior` (a
                // single set-wide EXIF median) fills in only for frames that have none.
                // The old code overwrote EVERY camera with the median and forced
                // aspect = 1, which is simply wrong for a set where the user switched
                // lenses mid-pan — the ultra-wide frames got the tele's focal. The
                // bundle adjuster still refines from here.
                auto priorOf = [&](int subsetIdx) -> const pano_camera_prior_t * {
                    if (!priors) return nullptr;
                    const int orig = kept[subsetIdx];
                    return (orig >= 0 && orig < n) ? &priors[orig] : nullptr;
                };
                if (!affine) {
                    for (size_t i = 0; i < cameras.size(); ++i) {
                        const double w = features[i].img_size.width, h = features[i].img_size.height;
                        const pano_camera_prior_t *p = priorOf((int)i);
                        if (p && p->focal > 0 && std::isfinite(p->focal)) {
                            cameras[i].focal  = p->focal;
                            cameras[i].aspect = (p->aspect > 0 && std::isfinite(p->aspect)) ? p->aspect : 1.0;
                            cameras[i].ppx    = p->ppx >= 0 ? p->ppx : w * 0.5;
                            cameras[i].ppy    = p->ppy >= 0 ? p->ppy : h * 0.5;
                        } else if (focal_prior > 0) {
                            cameras[i].focal  = focal_prior;
                            cameras[i].aspect = 1.0;
                            cameras[i].ppx    = w * 0.5;
                            cameras[i].ppy    = h * 0.5;
                        }
                    }
                }
                auto camsUsable = [](const std::vector<CameraParams> &cs) {
                    for (const auto &c : cs) {
                        if (!std::isfinite(c.focal) || c.focal <= 0) return false;
                        Mat R64; c.R.convertTo(R64, CV_64F);
                        for (int e = 0; e < 9; ++e)
                            if (!std::isfinite(R64.at<double>(e / 3, e % 3))) return false;
                    }
                    return true;
                };
                Ptr<BundleAdjusterBase> adj = affine
                    ? Ptr<BundleAdjusterBase>(makePtr<BundleAdjusterAffinePartial>())
                    : Ptr<BundleAdjusterBase>(makePtr<BundleAdjusterRay>());
                // BOUND THE FAILING SOLVE. OpenCV's default term criteria are
                // (EPS|COUNT, 1000, DBL_EPSILON): an epsilon so small that only the
                // ITERATION CAP ever stops the Levenberg–Marquardt loop, and a cap of
                // 1000. That is fine while the solve converges — a healthy set finishes
                // in a small fraction of it — but the moment the normal equations go
                // singular every LM comparison against a NaN is false, so nothing
                // terminates early and the adjuster grinds out the full 1000 iterations
                // before finally reporting the failure the retry below already handles.
                //
                // Measured on a 9-frame 160° synthetic pan whose first solve goes
                // singular: registration took 1986–2505 ms with the default cap versus
                // 258 ms for the same set when the first solve converged — i.e. ~2 s of
                // pure waste, on every capture whose first attempt is singular (which is
                // exactly the repetitive-texture / aliased-match case the strict-
                // confidence retry exists for). On macOS it also emits ~3000 LAPACK
                // "On entry to DLASCL, parameter number 4 had an illegal value" lines on
                // STDOUT, which bury the diagnostics above; iOS never sees those (the
                // vendored xcframework has HAVE_LAPACK undefined for both iOS slices)
                // but pays the same seconds.
                //
                // 300 is chosen to be unreachable by a converging solve and ~3× tighter
                // on a diverging one. It is a COUNT cap only — the epsilon stays at
                // OpenCV's value, so nothing about how a healthy solve converges changes.
                adj->setTermCriteria(TermCriteria(TermCriteria::EPS | TermCriteria::COUNT,
                                                  300, DBL_EPSILON));
                // The adjuster mutates its cameras in place and reports failure when the
                // LM solve went singular (NaN params) — adjust a COPY so a failed attempt
                // can't corrupt the estimator's (usable) cameras.
                auto tryAdjust = [&](float thresh) {
                    adj->setConfThresh(thresh);
                    std::vector<CameraParams> attempt = cameras;
                    if (!(*adj)(features, pairwise, attempt) || !camsUsable(attempt)) return false;
                    cameras = std::move(attempt);
                    return true;
                };

                // Mean reprojection residual (px) of a GLOBAL solution: for a rotational
                // camera the induced pair homography is H(i→j) = K_j·R_jᵀ·R_i·K_i⁻¹, so
                // this scores how well one set of cameras explains every inlier
                // correspondence at once. Used to choose between the prior-seeded and
                // the pairwise-chained solves.
                auto solveResidual = [&](const std::vector<CameraParams> &cs) -> double {
                    if (cs.size() != (size_t)k) return std::numeric_limits<double>::infinity();
                    double tot = 0, cnt = 0;
                    for (const auto &m : pairwise) {
                        if (m.src_img_idx < 0 || m.dst_img_idx < 0 || m.src_img_idx >= m.dst_img_idx) continue;
                        if (m.num_inliers < 4 || m.confidence < 0.4) continue;
                        const int a = m.src_img_idx, b = m.dst_img_idx;
                        Mat Ka, Kb, Ra, Rb;
                        cs[a].K().convertTo(Ka, CV_64F); cs[b].K().convertTo(Kb, CV_64F);
                        cs[a].R.convertTo(Ra, CV_64F);   cs[b].R.convertTo(Rb, CV_64F);
                        Mat H;
                        try { H = Kb * Rb.t() * Ra * Ka.inv(); } catch (const cv::Exception &) { continue; }
                        if (H.empty() || !std::isfinite(H.at<double>(2, 2))) continue;
                        const auto &fs = features[a].keypoints;
                        const auto &fd = features[b].keypoints;
                        std::vector<Point2f> pa, pb;
                        for (size_t t = 0; t < m.matches.size() && pa.size() < 200; ++t) {
                            if (t < m.inliers_mask.size() && !m.inliers_mask[(int)t]) continue;
                            const cv::DMatch &dm = m.matches[t];
                            if (dm.queryIdx < 0 || dm.trainIdx < 0 ||
                                dm.queryIdx >= (int)fs.size() || dm.trainIdx >= (int)fd.size()) continue;
                            pa.push_back(fs[dm.queryIdx].pt);
                            pb.push_back(fd[dm.trainIdx].pt);
                        }
                        if (pa.empty()) continue;
                        std::vector<Point2f> fwd;
                        cv::perspectiveTransform(pa, fwd, H);
                        for (size_t t = 0; t < pa.size(); ++t) {
                            const double e = cv::norm(fwd[t] - pb[t]);
                            if (std::isfinite(e)) { tot += e; cnt += 1; }
                        }
                    }
                    return cnt > 0 ? tot / cnt : std::numeric_limits<double>::infinity();
                };

                // ── Capture-time rotation priors ────────────────────────────────────
                // Measured rotations SEED the solve; they never place a frame. Every
                // camera touched here is already in the feature-connected component, so
                // features have done the placing (mirroring the directionVerdict rule in
                // the island rescue below: capture data corroborates and initialises,
                // feature evidence decides). The measured world frame is unrelated to the
                // estimator's gauge, so first recover the rigid rotation between them by
                // consensus — one AR glitch must not drag the whole set.
                std::vector<CameraParams> seeded;
                bool haveSeed = false;
                if (priors && !affine) {
                    std::vector<int> withPrior;
                    for (int s = 0; s < k; ++s) {
                        const pano_camera_prior_t *p = priorOf(s);
                        if (p && p->has_rotation) withPrior.push_back(s);
                    }
                    if (withPrior.size() >= 2) {
                        std::vector<Mat> Rest(k), Rmeas(k);
                        for (int s : withPrior) {
                            cameras[s].R.convertTo(Rest[s], CV_64F);
                            Rmeas[s] = matFromRowMajor9(priorOf(s)->R);
                        }
                        // Consensus on the measured-world → estimator-gauge rotation.
                        Mat bestA; int bestVotes = 0;
                        for (int c : withPrior) {
                            Mat A = orthonormalize(Rest[c] * Rmeas[c].t());
                            int votes = 0;
                            for (int s : withPrior)
                                if (rotationAngleDeg(A * Rmeas[s], Rest[s]) < 15.0) ++votes;
                            if (votes > bestVotes) { bestVotes = votes; bestA = A; }
                        }
                        if (!bestA.empty() && bestVotes >= 2) {
                            // Refine on the inliers (mean rotation via polar decomposition).
                            Mat M = Mat::zeros(3, 3, CV_64F);
                            for (int s : withPrior)
                                if (rotationAngleDeg(bestA * Rmeas[s], Rest[s]) < 15.0)
                                    M += Rest[s] * Rmeas[s].t();
                            Mat A = orthonormalize(M);
                            seeded = cameras;
                            for (int s : withPrior) {
                                Mat Rs = A * Rmeas[s];
                                Mat R32; Rs.convertTo(R32, CV_32F);
                                seeded[s].R = R32;
                            }
                            haveSeed = true;
                            if (camDiag)
                                fprintf(stderr, "PANO_CV: rotation priors seeded %zu/%d cams (consensus %d)\n",
                                        withPrior.size(), k, bestVotes);
                        } else if (camDiag) {
                            fprintf(stderr, "PANO_CV: rotation priors rejected (no consensus)\n");
                        }
                    }
                }

                bool adjusted = false;
                if (haveSeed) {
                    // Solve from BOTH starts and keep whichever explains the features
                    // better. Priors are an initialisation, not an authority: if the
                    // measured rotations are stale or drifted, the pairwise-chained start
                    // wins on residual and nothing is lost.
                    std::vector<CameraParams> plainStart = cameras;
                    cameras = seeded;
                    const bool okSeed = tryAdjust(conf);
                    std::vector<CameraParams> seedResult = cameras;
                    const double seedRes = okSeed ? solveResidual(seedResult)
                                                  : std::numeric_limits<double>::infinity();
                    cameras = plainStart;
                    const bool okPlain = tryAdjust(conf);
                    const double plainRes = okPlain ? solveResidual(cameras)
                                                    : std::numeric_limits<double>::infinity();
                    if (okSeed && seedRes <= plainRes) { cameras = seedResult; adjusted = true; }
                    else if (okPlain) { adjusted = true; }
                    else if (okSeed) { cameras = seedResult; adjusted = true; }
                    else { cameras = seeded; }   // both LM solves failed → keep the measured start
                    if (camDiag)
                        fprintf(stderr, "PANO_CV: BA seeded=%s(%.3fpx) plain=%s(%.3fpx) -> %s\n",
                                okSeed ? "ok" : "FAIL", seedRes, okPlain ? "ok" : "FAIL", plainRes,
                                (okSeed && seedRes <= plainRes) ? "seeded" : "plain");
                } else {
                    adjusted = tryAdjust(conf);
                }
                if (!adjusted && !affine) {
                    // Repetitive texture (grids, tiles, windows) aliases matches into
                    // spurious low-confidence edges between NON-overlapping frames; those
                    // contradictory constraints make the ray solve singular (NaN) and the
                    // whole adjustment reports failure even though the adjacent-frame edges
                    // are excellent. Retry trusting only the strongest edges — but the
                    // solve must stay connected, else it is under-constrained (gauge
                    // freedom per component) and could place islands arbitrarily.
                    //
                    // The threshold is the graph's BOTTLENECK, not a constant. It used to
                    // be hardcoded at OpenCV's ≥1.0 "same panorama" value, which is
                    // calibrated for ORB's match volume: confidence is
                    // inliers/(8 + 0.3·matches), so a detector that returns fewer but
                    // cleaner matches lands its genuine edges just under 1.0 and the retry
                    // was skipped as "disconnected" (SIFT on the grid fixture: the four
                    // true adjacent edges scored 1.36/0.99/0.95/1.36). Taking the
                    // maximum-bottleneck spanning tree instead asks the right question —
                    // "what is the weakest edge I am forced to keep?" — and is
                    // detector-agnostic.
                    std::vector<std::pair<float, std::pair<int, int>>> edges;
                    for (const auto &m : pairwise) {
                        if (m.src_img_idx < 0 || m.dst_img_idx < 0) continue;
                        if (m.src_img_idx >= m.dst_img_idx) continue;
                        if (m.H.empty() || m.num_inliers <= 0) continue;
                        edges.push_back({ (float)m.confidence, { m.src_img_idx, m.dst_img_idx } });
                    }
                    std::sort(edges.begin(), edges.end(),
                              [](const auto &a, const auto &b) { return a.first > b.first; });
                    std::vector<int> parent(k);
                    for (int i = 0; i < k; ++i) parent[i] = i;
                    std::function<int(int)> find = [&](int x) {
                        while (parent[x] != x) { parent[x] = parent[parent[x]]; x = parent[x]; }
                        return x;
                    };
                    int joined = 1;
                    float bottleneck = std::numeric_limits<float>::infinity();
                    for (const auto &e : edges) {
                        const int a = find(e.second.first), b = find(e.second.second);
                        if (a == b) continue;
                        parent[a] = b;
                        bottleneck = e.first;
                        if (++joined == k) break;
                    }
                    const bool connected = (joined == k);
                    // Just below the bottleneck so that edge itself survives the `>` test,
                    // and never below the caller's own confidence floor.
                    const float strict = connected
                        ? std::max(conf, bottleneck * 0.999f - 1e-4f)
                        : std::max(1.0f, conf);
                    if (connected) adjusted = tryAdjust(strict);
                    if (camDiag) fprintf(stderr, "PANO_CV: adjuster retry at conf %.3f (bottleneck %.3f) %s\n",
                                         strict, bottleneck, !connected ? "skipped (disconnected)"
                                                            : (adjusted ? "ok" : "FAILED"));
                }
                if (camDiag) {
                    fprintf(stderr, "PANO_CV: bundle adjuster %s\n", adjusted ? "ok" : "FAILED");
                    for (size_t i = 0; i < cameras.size(); ++i)
                        fprintf(stderr, "PANO_CV: cam %zu focal=%.3f\n", i, cameras[i].focal);
                }
                // Adjusted or not, the homography estimator's cameras are usable
                // best-effort geometry (focals from autocalib, rotations chained from
                // the pairwise homographies): for a rotational capture even an
                // unadjusted spherical warp beats the planar fallback, which composes
                // the same geometry onto a plane and stretches wildly. The AFFINE
                // estimator sets no real focal (defaults to 1), so it still requires a
                // successful adjustment.
                haveCameras = (adjusted || !affine)
                           && (cameras.size() == (size_t)k) && camsUsable(cameras);
                if (haveCameras) {
                    // Guard a diverged solve: pull any non-finite / wildly-off focal back
                    // to THAT FRAME'S prior (measured first, EXIF median as fallback) so
                    // one bad camera can't explode the median focal → canvas — without
                    // flattening a genuinely mixed-lens set onto one focal.
                    for (int s = 0; s < k && s < (int)cameras.size(); ++s) {
                        const pano_camera_prior_t *p = priorOf(s);
                        const double ref = (p && p->focal > 0 && std::isfinite(p->focal))
                                         ? p->focal : focal_prior;
                        if (!(ref > 0)) continue;
                        if (!std::isfinite(cameras[s].focal) ||
                            cameras[s].focal < ref * 0.25 || cameras[s].focal > ref * 4.0)
                            cameras[s].focal = ref;
                    }

                    // ── Horizon levelling ───────────────────────────────────────────
                    // waveCorrect(HORIZ) used to run unconditionally. It works out the
                    // vertical from the SPREAD of the cameras' image-right vectors, which
                    // is well posed for a wide horizontal pan and ill posed for anything
                    // else: on a vertical column every right vector is the same, the
                    // moment matrix is rank-1, and the "smallest eigenvector" it picks as
                    // up is arbitrary — a visibly rolled horizon. It also throws outright
                    // on degenerate input.
                    //
                    // Order of preference: a MEASURED gravity vector (a measurement beats
                    // a heuristic over rotation matrices), then the best of
                    // none/horiz/vert by canvas plausibility, and no correction at all
                    // when the capture is a single column and the question is unanswerable.
                    if (!affine && !cameras.empty()) {
                        std::vector<Size> sizes(cameras.size());
                        for (size_t i = 0; i < cameras.size(); ++i) sizes[i] = features[i].img_size;
                        std::vector<double> fs;
                        for (const auto &c : cameras) if (c.focal > 0 && std::isfinite(c.focal)) fs.push_back(c.focal);
                        std::sort(fs.begin(), fs.end());
                        const double metricScale = fs.empty() ? 0 : fs[fs.size() / 2];

                        // ROLL: mean squared world-down component of the cameras' image-
                        // right vectors. A level panorama has every frame's x-axis lying
                        // in the horizontal plane, so this goes to zero exactly when the
                        // horizon is level — and it is blind to PITCH, which is correct:
                        // a pan shot looking 30° down legitimately produces a pitched
                        // panorama, and only roll tilts the horizon.
                        //
                        // Canvas area was tried as the sole criterion and is too weak:
                        // on an 18°-rolled pan the corrected and uncorrected canvases
                        // differ by 2.4%, which is inside the noise. It survives as a
                        // sanity FILTER below, where it does discriminate — a mode that
                        // levels the roll by dragging content over a pole blows the
                        // equirectangular canvas up several-fold.
                        auto rollScore = [&](const std::vector<CameraParams> &cs) -> double {
                            double acc = 0; int cnt = 0;
                            for (const auto &c : cs) {
                                Mat R; c.R.convertTo(R, CV_64F);
                                const double d = R.at<double>(1, 0);   // world-Y of image +X
                                if (!std::isfinite(d)) return std::numeric_limits<double>::infinity();
                                acc += d * d; ++cnt;
                            }
                            return cnt ? acc / cnt : std::numeric_limits<double>::infinity();
                        };

                        // Union canvas area of the spherical warp.
                        auto canvasArea = [&](const std::vector<CameraParams> &cs) -> double {
                            if (!(metricScale > 0) || !std::isfinite(metricScale))
                                return std::numeric_limits<double>::infinity();
                            try {
                                SphericalWarper warper((float)metricScale);
                                int minx = INT_MAX, miny = INT_MAX, maxx = INT_MIN, maxy = INT_MIN;
                                bool any = false;
                                for (size_t i = 0; i < cs.size(); ++i) {
                                    Mat K, R;
                                    cs[i].K().convertTo(K, CV_32F);
                                    cs[i].R.convertTo(R, CV_32F);
                                    Rect r = warper.warpRoi(sizes[i], K, R);
                                    if (r.width <= 0 || r.height <= 0) continue;
                                    minx = std::min(minx, r.x); miny = std::min(miny, r.y);
                                    maxx = std::max(maxx, r.x + r.width);
                                    maxy = std::max(maxy, r.y + r.height);
                                    any = true;
                                }
                                if (!any) return std::numeric_limits<double>::infinity();
                                return (double)(maxx - minx) * (double)(maxy - miny);
                            } catch (const cv::Exception &) {
                                return std::numeric_limits<double>::infinity();
                            } catch (...) {
                                return std::numeric_limits<double>::infinity();
                            }
                        };
                        auto applyGlobal = [&](const Mat &Rfix) {
                            Mat R32; Rfix.convertTo(R32, CV_32F);
                            std::vector<CameraParams> out = cameras;
                            for (auto &c : out) c.R = R32 * c.R;
                            return out;
                        };

                        // 1) Measured gravity, if any frame carries one alongside its
                        //    rotation. Express "down" in the estimator's gauge through each
                        //    frame's own solved rotation (g_est = R_est · R_measᵀ · g), average,
                        //    then apply the MINIMAL rotation taking it onto the pano's +Y.
                        //    Minimal so levelling fixes roll/pitch and never spins yaw.
                        bool levelled = false;
                        if (priors) {
                            cv::Vec3d acc(0, 0, 0); int gcount = 0;
                            for (int s = 0; s < k && s < (int)cameras.size(); ++s) {
                                const pano_camera_prior_t *p = priorOf(s);
                                if (!p || !p->has_gravity || !p->has_rotation) continue;
                                cv::Vec3d g(p->gravity[0], p->gravity[1], p->gravity[2]);
                                if (!(cv::norm(g) > 1e-6)) continue;
                                g /= cv::norm(g);
                                Mat Rm = matFromRowMajor9(p->R);
                                Mat Re; cameras[s].R.convertTo(Re, CV_64F);
                                Mat gc = Rm.t() * Mat(g);        // gravity in camera frame
                                Mat ge = Re * gc;                       // ...and in the pano gauge
                                cv::Vec3d v(ge.at<double>(0), ge.at<double>(1), ge.at<double>(2));
                                if (!std::isfinite(v[0]) || !std::isfinite(v[1]) || !std::isfinite(v[2])) continue;
                                acc += v; ++gcount;
                            }
                            if (gcount >= 1 && cv::norm(acc) > 1e-6) {
                                Mat Rfix = minimalRotation(acc / cv::norm(acc), cv::Vec3d(0, 1, 0));
                                std::vector<CameraParams> out = applyGlobal(Rfix);
                                bool ok = true;
                                for (const auto &c : out) {
                                    Mat R64; c.R.convertTo(R64, CV_64F);
                                    for (int e = 0; e < 9 && ok; ++e)
                                        ok = std::isfinite(R64.at<double>(e / 3, e % 3));
                                }
                                if (ok) {
                                    cameras = std::move(out);
                                    waveUsed = PANO_WAVE_GRAVITY;
                                    levelled = true;
                                    if (camDiag) fprintf(stderr, "PANO_CV: levelled from measured gravity (%d frames)\n", gcount);
                                }
                            }
                        }

                        if (!levelled && wantWave != PANO_WAVE_NONE) {
                            // Degeneracy test: moment of the image-right vectors. Two
                            // comparable eigenvalues means the right vectors genuinely
                            // sweep a plane and the third axis IS the vertical. One
                            // dominant eigenvalue means a single vertical column (or a
                            // near-still capture) — the vertical is unrecoverable from
                            // rotations alone, so leave the gauge as the estimator set it
                            // (aligned with the reference frame) rather than invent a roll.
                            Mat moment = Mat::zeros(3, 3, CV_64F);
                            for (const auto &c : cameras) {
                                Mat col; c.R.col(0).convertTo(col, CV_64F);
                                moment += col * col.t();
                            }
                            double l0 = 0, l1 = 0;
                            try {
                                Mat evals, evecs;
                                cv::eigen(moment, evals, evecs);
                                l0 = evals.at<double>(0); l1 = evals.at<double>(1);
                            } catch (const cv::Exception &) { }
                            const bool degenerate = !(l0 > 1e-9) || (l1 / l0) < 0.02;

                            auto tryWave = [&](int kind, std::vector<CameraParams> &out) -> bool {
                                try {
                                    std::vector<Mat> rmats;
                                    for (const auto &c : cameras) rmats.push_back(c.R.clone());
                                    waveCorrect(rmats, kind == PANO_WAVE_VERT ? WAVE_CORRECT_VERT
                                                                              : WAVE_CORRECT_HORIZ);
                                    out = cameras;
                                    for (size_t i = 0; i < out.size(); ++i) {
                                        Mat R64; rmats[i].convertTo(R64, CV_64F);
                                        for (int e = 0; e < 9; ++e)
                                            if (!std::isfinite(R64.at<double>(e / 3, e % 3))) return false;
                                        out[i].R = rmats[i];
                                    }
                                    return true;
                                } catch (const cv::Exception &) { return false; }
                                  catch (...) { return false; }
                            };

                            if (degenerate) {
                                waveUsed = PANO_WAVE_NONE;
                                if (camDiag)
                                    fprintf(stderr, "PANO_CV: wave correction SKIPPED (degenerate, l1/l0=%.4f — single column?)\n",
                                            l0 > 0 ? l1 / l0 : 0.0);
                            } else if (wantWave == PANO_WAVE_HORIZ || wantWave == PANO_WAVE_VERT) {
                                std::vector<CameraParams> out;
                                if (tryWave(wantWave, out)) { cameras = std::move(out); waveUsed = wantWave; }
                                else waveUsed = PANO_WAVE_NONE;
                            } else {
                                std::vector<CameraParams> hz, vt;
                                const bool okH = tryWave(PANO_WAVE_HORIZ, hz);
                                const bool okV = tryWave(PANO_WAVE_VERT, vt);
                                struct Cand { int mode; double roll; double area; bool ok; };
                                const double INF = std::numeric_limits<double>::infinity();
                                Cand cands[3] = {
                                    { PANO_WAVE_HORIZ, okH ? rollScore(hz)      : INF, okH ? canvasArea(hz)      : INF, okH },
                                    { PANO_WAVE_NONE,  rollScore(cameras),            canvasArea(cameras),            true },
                                    { PANO_WAVE_VERT,  okV ? rollScore(vt)      : INF, okV ? canvasArea(vt)      : INF, okV },
                                };
                                double minArea = INF;
                                for (const auto &c : cands) if (c.ok && c.area < minArea) minArea = c.area;
                                // Reject any mode that levels the roll by dragging content
                                // over a pole — the equirectangular canvas balloons there.
                                int bestMode = PANO_WAVE_NONE; double bestRoll = INF;
                                for (const auto &c : cands) {
                                    if (!c.ok || !std::isfinite(c.roll)) continue;
                                    if (std::isfinite(minArea) && c.area > minArea * 1.5) continue;
                                    // Order (HORIZ, NONE, VERT) plus a strict `<` makes
                                    // HORIZ win ties: it is the right answer for the
                                    // overwhelmingly common single-row pan, and float
                                    // noise must not be allowed to flip the axis.
                                    if (c.roll < bestRoll - 1e-9) { bestRoll = c.roll; bestMode = c.mode; }
                                }
                                if (bestMode == PANO_WAVE_HORIZ) cameras = std::move(hz);
                                else if (bestMode == PANO_WAVE_VERT) cameras = std::move(vt);
                                waveUsed = bestMode;
                                if (camDiag)
                                    fprintf(stderr, "PANO_CV: wave roll h=%.5f n=%.5f v=%.5f | area h=%.0f n=%.0f v=%.0f -> mode %d\n",
                                            cands[0].roll, cands[1].roll, cands[2].roll,
                                            cands[0].area, cands[1].area, cands[2].area, bestMode);
                            }
                        } else if (!levelled) {
                            waveUsed = PANO_WAVE_NONE;
                        }
                    }
                }
            } else if (camDiag) {
                fprintf(stderr, "PANO_CV: estimator FAILED\n");
            }
        } catch (const cv::Exception &e) {
            if (camDiag) fprintf(stderr, "PANO_CV: camera estimation threw: %s\n", e.what());
            haveCameras = false;
        } catch (...) {
            if (camDiag) fprintf(stderr, "PANO_CV: camera estimation threw (non-cv)\n");
            haveCameras = false;
        }

        // Median focal → canvas scale hint for the spherical warper.
        double medianFocal = 0;
        if (haveCameras) {
            std::vector<double> f;
            for (auto &cam : cameras) f.push_back(cam.focal);
            std::sort(f.begin(), f.end());
            medianFocal = f.empty() ? 0 : f[f.size() / 2];
        }

        // 8) Emit results mapped back to original indices. R is the ABSOLUTE
        //    wave-corrected rotation (so the projection warper levels the horizon
        //    onto the equator); H is the image→reference homography (planar path).
        //
        //    k1/k2 ride along so the warp maps can fold the distortion back in (see
        //    the Lens comment block). They are normalised against the camera's OWN
        //    focal, but the undistortion ran against the lens's working focal — and
        //    the bundle adjuster refines focal — so rescale: r scales as (f_lens/f_cam),
        //    hence k1 ∝ (f_cam/f_lens)² and k2 ∝ (f_cam/f_lens)⁴.
        auto emitDistortion = [&](int orig, double camFocal) {
            const Lens &L = lens[orig];
            if (!L.active || !(camFocal > 0) || !std::isfinite(camFocal) || !(L.fx > 0)) {
                cams[orig].k1 = 0; cams[orig].k2 = 0; return;
            }
            const double q = camFocal / L.fx, q2 = q * q;
            cams[orig].k1 = L.k1 * q2;
            cams[orig].k2 = L.k2 * q2 * q2;
        };
        for (int s = 0; s < k; ++s) {
            int orig = kept[s];
            cams[orig].valid = have[s] ? 1 : 0;
            cams[orig].pano_group = 0;
            if (have[s]) writeRowMajor(Href[s], cams[orig].H); else identity9(cams[orig].H);
            if (haveCameras) {
                Mat Rabs; cameras[s].R.convertTo(Rabs, CV_64F);
                writeRowMajor(Rabs, cams[orig].R);
                cams[orig].focal = cameras[s].focal;
                cams[orig].aspect = cameras[s].aspect;
                cams[orig].ppx = cameras[s].ppx;
                cams[orig].ppy = cameras[s].ppy;
                emitDistortion(orig, cameras[s].focal);
            } else {
                identity9(cams[orig].R);
            }
        }

        // 6.5) Island rescue: iteratively re-attach frames leaveBiggestComponent
        // dropped. The component threshold protects the core solve from bad
        // matches, but it discards entire well-matched CLUSTERS whose only link
        // to the main component is a below-threshold edge (kitchen set: islands
        // {5,6} and {10,11,12} matched internally at 0.7–1.9 yet all dropped).
        // Each pass attaches any unplaced frame whose best edge lands on an
        // already-placed frame; one bridge edge therefore pulls in its whole
        // island, chained frame by frame. Rotation composed exactly as OpenCV's
        // CalcRotation: R_d = R_anchor · K_anchor⁻¹ · H(d→anchor) · K_d.
        if (n > k) {
            const bool diag = getenv("PANO_CV_DIAG") != nullptr;
            const float rescueConf = std::max(0.20f, conf * 0.5f);
            auto matFromRowMajor = [](const double m[9]) {
                Mat r(3, 3, CV_64F);
                for (int i = 0; i < 9; ++i) r.at<double>(i / 3, i % 3) = m[i];
                return r;
            };
            // Capture-direction corroboration for a candidate edge: compare the
            // feature-implied relative angle between the two optical axes with the
            // AR-recorded relative angle. Relative angles need no global alignment,
            // so a drifted AR world frame can't fake agreement. Directions NEVER
            // place a frame on their own — they only reinforce or veto sparse
            // feature evidence (per design: AR is a guide, features are the proof).
            enum class DirVerdict { unavailable, agrees, contradicts, neutral };
            auto directionVerdict = [&](int d, int p, const Mat &Rd) -> DirVerdict {
                if (!directions || !haveCameras) return DirVerdict::unavailable;
                const float *ad = directions + 3 * d, *ap = directions + 3 * p;
                double la = std::sqrt((double)ad[0]*ad[0] + ad[1]*ad[1] + ad[2]*ad[2]);
                double lp = std::sqrt((double)ap[0]*ap[0] + ap[1]*ap[1] + ap[2]*ap[2]);
                if (la < 1e-6 || lp < 1e-6) return DirVerdict::unavailable;
                double cosAR = ((double)ad[0]*ap[0] + ad[1]*ap[1] + ad[2]*ap[2]) / (la * lp);
                double angAR = std::acos(std::max(-1.0, std::min(1.0, cosAR)));
                // Feature-implied: optical axes are the R matrices' third columns.
                double zd[3] = { Rd.at<double>(0,2), Rd.at<double>(1,2), Rd.at<double>(2,2) };
                const double *Rp = cams[p].R;
                double zp[3] = { Rp[2], Rp[5], Rp[8] };
                double cosF = zd[0]*zp[0] + zd[1]*zp[1] + zd[2]*zp[2];
                double angF = std::acos(std::max(-1.0, std::min(1.0, cosF)));
                double diffDeg = std::abs(angF - angAR) * 180.0 / CV_PI;
                if (diffDeg < 8.0)  return DirVerdict::agrees;
                if (diffDeg > 25.0) return DirVerdict::contradicts;
                return DirVerdict::neutral;
            };
            // Edge quality tiers: a healthy match (≥12 inliers) attaches at the relaxed
            // rescue confidence. A sparse match (8–11 inliers — typical when a frame
            // overlaps mostly blank wall) needs STRONG consensus on its own, or the
            // relaxed threshold when the capture directions corroborate it; direction
            // contradiction vetoes sparse edges outright (verdict computed later,
            // once the candidate rotation exists — see the attach loop).
            auto qualifies = [&](const SavedEdge &e) {
                if (e.inliers >= 12) return e.conf >= rescueConf;
                return e.inliers >= 8 && e.conf >= (directions ? rescueConf : std::max(0.5f, conf));
            };
            auto attachFromSavedEdges = [&]() {
                bool attachedAny = true;
                while (attachedAny) {
                    attachedAny = false;
                    for (int d = 0; d < n; ++d) {
                        if (cams[d].valid) continue;
                        // Best qualifying edge from d into the currently-placed set.
                        const SavedEdge *best = nullptr; bool bestSrcIsSelf = false;
                        for (const auto &e : savedEdges) {
                            int other = (e.a == d) ? e.b : (e.b == d ? e.a : -1);
                            if (other < 0 || !cams[other].valid) continue;
                            if (!qualifies(e)) continue;
                            if (!best || e.conf > best->conf) { best = &e; bestSrcIsSelf = (e.a == d); }
                        }
                        if (!best) continue;
                        const int p = bestSrcIsSelf ? best->b : best->a;
                        Mat Hd2p; best->H.convertTo(Hd2p, CV_64F);
                        if (!bestSrcIsSelf) Hd2p = Hd2p.inv();
                        // Footprint sanity: the frame's area, mapped into its anchor, must
                        // stay within an order of magnitude — rejects the degenerate
                        // homographies that explode the canvas when weak matches are trusted.
                        const double w = (double)images[d].width, h = (double)images[d].height;
                        std::vector<cv::Point2f> corners = { {0,0}, {(float)w,0}, {(float)w,(float)h}, {0,(float)h} }, t;
                        Mat Hf; Hd2p.convertTo(Hf, CV_32F);
                        cv::perspectiveTransform(corners, t, Hf);
                        const double area = std::abs(cv::contourArea(t));
                        if (!std::isfinite(area) || area < w * h * 0.1 || area > w * h * 10.0) {
                            if (diag) fprintf(stderr, "PANO_CV: rescue %d via %d rejected (area ratio %.2f)\n",
                                              d, p, area / (w * h));
                            continue;
                        }
                        Mat Rd;   // candidate rotation, needed for the direction verdict
                        double fd = 0;
                        if (haveCameras) {
                            Mat K_p = Mat::eye(3, 3, CV_64F), K_d = Mat::eye(3, 3, CV_64F);
                            K_p.at<double>(0,0) = cams[p].focal; K_p.at<double>(1,1) = cams[p].focal * cams[p].aspect;
                            K_p.at<double>(0,2) = cams[p].ppx;   K_p.at<double>(1,2) = cams[p].ppy;
                            fd = focal_prior > 0 ? focal_prior : cams[p].focal;
                            K_d.at<double>(0,0) = fd; K_d.at<double>(1,1) = fd;
                            K_d.at<double>(0,2) = w * 0.5; K_d.at<double>(1,2) = h * 0.5;
                            Rd = matFromRowMajor(cams[p].R) * K_p.inv() * Hd2p * K_d;
                        }
                        // Sparse edges (8–11 inliers) attach on corroboration terms:
                        // AR agreement → attach; contradiction → veto; no direction
                        // data / neutral → only with strong standalone consensus.
                        if (best->inliers < 12) {
                            DirVerdict v = haveCameras ? directionVerdict(d, p, Rd) : DirVerdict::unavailable;
                            const bool strongAlone = best->conf >= std::max(0.5f, conf);
                            const bool ok = (v == DirVerdict::agrees) ||
                                            (v != DirVerdict::contradicts && strongAlone);
                            if (!ok) {
                                if (diag) fprintf(stderr, "PANO_CV: rescue %d via %d rejected (sparse %d inliers, conf %.3f, dir verdict %d)\n",
                                                  d, p, best->inliers, best->conf, (int)v);
                                continue;
                            }
                        }
                        cams[d].valid = 1; cams[d].pano_group = 0;
                        writeRowMajor(matFromRowMajor(cams[p].H) * Hd2p, cams[d].H);
                        if (haveCameras) {
                            writeRowMajor(Rd, cams[d].R);
                            cams[d].focal = fd; cams[d].aspect = 1.0;
                            cams[d].ppx = w * 0.5; cams[d].ppy = h * 0.5;
                            emitDistortion(d, fd);
                        }
                        attachedAny = true;
                        if (diag) fprintf(stderr, "PANO_CV: rescued %d via %d (conf %.3f, %d inliers)\n",
                                          d, p, best->conf, best->inliers);
                    }
                }
            };
            attachFromSavedEdges();

            // Unmasked, feature-dense re-match: capture directions are a GUIDE, never
            // a requirement — when the angular mask (or sparse default features) left
            // frames unplaced, give them a second chance on pure feature evidence:
            // re-detect densely (low-texture walls usually HAVE features, just too few
            // for the default budget) and match mask-free against the whole set.
            // Features get the final say.
            {
                std::vector<int> unplaced;
                for (int d = 0; d < n; ++d) if (!cams[d].valid) unplaced.push_back(d);
                if (!unplaced.empty()) {
                    // Re-detect with WHATEVER detector the surviving features use — the
                    // matcher asserts descriptor types agree across a pair, so this must
                    // track `detectorUsed`, not the request. When the strong pass was
                    // adopted that means the strong detector here too, which is the right
                    // answer anyway: an unplaced frame is by definition one ORB could not
                    // support, exactly the case binary descriptors are worst at.
                    Ptr<Feature2D> dense;
                    if (detectorUsed != PANO_DETECTOR_ORB) {
                        int denseKind = PANO_DETECTOR_ORB;
                        dense = makeStrongDetector(detectorUsed, &denseKind);
                        if (denseKind != detectorUsed) dense.release();
                    }
                    if (!dense) dense = ORB::create(10000);
                    for (int d : unplaced) {
                        Mat bgr = prepped(d);
                        if (bgr.empty()) continue;
                        ImageFeatures f;
                        computeImageFeatures(dense, bgr, f);
                        if (f.keypoints.empty()) continue;   // keep the existing (typed) entry
                        f.img_idx = d;
                        featuresAll[d] = f;
                    }
                    Mat mask2 = Mat::zeros(n, n, CV_8U);
                    for (int d : unplaced)
                        for (int j = 0; j < n; ++j)
                            if (j != d) { mask2.at<uint8_t>(d, j) = 1; mask2.at<uint8_t>(j, d) = 1; }
                    std::vector<MatchesInfo> pairwise2;
                    // New matching entry point → re-seed (see seedMatchingRNGs).
                    runMatcher(featuresAll, pairwise2, &mask2);
                    size_t before = savedEdges.size();
                    for (const auto &m : pairwise2) {
                        if (m.src_img_idx < 0 || m.dst_img_idx < 0 || m.H.empty() || m.num_inliers <= 0) continue;
                        savedEdges.push_back({ m.src_img_idx, m.dst_img_idx, (float)m.confidence,
                                               m.num_inliers, m.H.clone() });
                    }
                    if (diag) fprintf(stderr, "PANO_CV: unmasked re-match for %zu unplaced frames -> %zu new edges\n",
                                      unplaced.size(), savedEdges.size() - before);
                    attachFromSavedEdges();
                }
            }
            if (diag) {
                for (int d = 0; d < n; ++d) {
                    if (cams[d].valid) continue;
                    float bc = 0; int bi = 0, bo = -1;
                    for (const auto &e : savedEdges) {
                        int other = (e.a == d) ? e.b : (e.b == d ? e.a : -1);
                        if (other < 0) continue;
                        if (e.conf > bc) { bc = e.conf; bi = e.inliers; bo = other; }
                    }
                    fprintf(stderr, "PANO_CV: frame %d unplaced (best edge -> %d conf %.3f inliers %d)\n",
                            d, bo, bc, bi);
                }
            }
        }

        out_result->cameras = cams;
        out_result->image_count = n;
        out_result->pano_count = 1;
        out_result->warped_image_scale = medianFocal;
        out_result->detector_used = detectorUsed;
        out_result->wave_mode_used = waveUsed;
        out_result->estimated_k1 = adoptedK1;
        out_result->residual_px = residualFinal;
        out_result->residual_px_pinhole = residualPinhole;
        if (camDiag)
            fprintf(stderr, "PANO_CV: RESULT detector=%d wave=%d k1=%.4f residual=%.4fpx (pinhole %.4fpx)\n",
                    detectorUsed, waveUsed, adoptedK1, residualFinal, residualPinhole);
        if (!matchPts.empty()) {
            auto *mp = (pano_match_pt_t *)malloc(sizeof(pano_match_pt_t) * matchPts.size());
            if (mp) {
                memcpy(mp, matchPts.data(), sizeof(pano_match_pt_t) * matchPts.size());
                out_result->matches = mp;
                out_result->match_count = (int32_t)matchPts.size();
            }
        }
        return PANO_OK;
    } catch (const cv::Exception &e) {
        if (camDiag) fprintf(stderr, "PANO_CV: register threw: %s\n", e.what());
        free(cams);
        return PANO_ERR_HOMOGRAPHY_FAIL;
    } catch (...) {
        if (camDiag) fprintf(stderr, "PANO_CV: register threw (non-cv)\n");
        free(cams);
        return PANO_ERR_CAMERA_PARAMS_FAIL;
    }
}


pano_status_t pano_cv_build_warp_maps(const pano_camera_t *cameras, const int32_t *img_w,
                                      const int32_t *img_h, int32_t count,
                                      pano_projection_t projection, double scale,
                                      pano_warp_map_t **out_maps) {
    using namespace cv::detail;
    if (!cameras || !img_w || !img_h || !out_maps || count <= 0 || scale <= 0) {
        return PANO_ERR_INVALID_INPUT;
    }
    pano_warp_map_t *maps = (pano_warp_map_t *)calloc((size_t)count, sizeof(pano_warp_map_t));
    if (!maps) return PANO_ERR_OUT_OF_MEMORY;

    try {
        const float s = (float)scale;
        Ptr<RotationWarper> warper;
        switch (projection) {
            case PANO_PROJECTION_CYLINDRICAL: warper = makePtr<CylindricalWarper>(s); break;
            case PANO_PROJECTION_PLANAR:      warper = makePtr<PlaneWarper>(s);       break;
            case PANO_PROJECTION_SPHERICAL:
            default:                          warper = makePtr<SphericalWarper>(s);   break;
        }

        for (int i = 0; i < count; ++i) {
            const pano_camera_t &c = cameras[i];
            if (!c.valid) { maps[i].valid = 0; continue; }

            Mat K = Mat::eye(3, 3, CV_32F);
            K.at<float>(0, 0) = (float)c.focal;
            K.at<float>(1, 1) = (float)(c.focal * (c.aspect > 0 ? c.aspect : 1.0));
            K.at<float>(0, 2) = (float)c.ppx;
            K.at<float>(1, 2) = (float)c.ppy;

            Mat R(3, 3, CV_32F);
            for (int r = 0; r < 3; ++r)
                for (int col = 0; col < 3; ++col)
                    R.at<float>(r, col) = (float)c.R[r * 3 + col];

            Mat xmap, ymap;
            Rect roi = warper->buildMaps(Size(img_w[i], img_h[i]), K, R, xmap, ymap);
            const int w = roi.width, h = roi.height;
            if (w <= 0 || h <= 0) { maps[i].valid = 0; continue; }

            maps[i].corner_x = roi.x;
            maps[i].corner_y = roi.y;
            maps[i].map_w = w;
            maps[i].map_h = h;
            maps[i].xmap = (float *)malloc((size_t)w * h * sizeof(float));
            maps[i].ymap = (float *)malloc((size_t)w * h * sizeof(float));
            if (!maps[i].xmap || !maps[i].ymap) {
                free(maps[i].xmap); free(maps[i].ymap);
                maps[i].valid = 0; continue;
            }
            // buildMaps returns IDEAL-PINHOLE source coordinates. Push them through the
            // camera's forward distortion so the map indexes the ORIGINAL frame — the
            // whole point of the pano_camera_t coordinate contract: the compositor
            // samples untouched source pixels and never has to know a lens was modelled.
            const Lens L = makeLens(c.focal, c.aspect, c.ppx, c.ppy, c.k1, c.k2);
            const double srcW = img_w[i], srcH = img_h[i];
            for (int y = 0; y < h; ++y) {
                const float *xr = xmap.ptr<float>(y), *yr = ymap.ptr<float>(y);
                float *xo = maps[i].xmap + (size_t)y * w, *yo = maps[i].ymap + (size_t)y * w;
                if (!L.active) {
                    memcpy(xo, xr, (size_t)w * sizeof(float));
                    memcpy(yo, yr, (size_t)w * sizeof(float));
                    continue;
                }
                for (int x = 0; x < w; ++x) {
                    const double u = xr[x], v = yr[x];
                    // Barrel distortion folds far-out coordinates back toward the frame,
                    // so a pixel that had NO source could otherwise acquire a phantom one.
                    // Decide "outside" on the ideal coordinate, before distorting.
                    if (!(u > -1.0 && v > -1.0 && u < srcW && v < srcH)) {
                        xo[x] = -1.0e6f; yo[x] = -1.0e6f;
                        continue;
                    }
                    double du, dv;
                    distortPx(L, u, v, &du, &dv);
                    xo[x] = (float)du; yo[x] = (float)dv;
                }
            }
            maps[i].valid = 1;
        }
        *out_maps = maps;
        return PANO_OK;
    } catch (...) {
        for (int i = 0; i < count; ++i) { free(maps[i].xmap); free(maps[i].ymap); }
        free(maps);
        *out_maps = nullptr;
        return PANO_ERR_CAMERA_PARAMS_FAIL;
    }
}

void pano_cv_free_warp_maps(pano_warp_map_t *maps, int32_t count) {
    if (!maps) return;
    for (int i = 0; i < count; ++i) { free(maps[i].xmap); free(maps[i].ymap); }
    free(maps);
}

// ── Dense residual alignment ──────────────────────────────────────────────────
// Measures what is left misaligned AFTER the cameras, densely, and returns it as a
// per-frame source-space displacement field.
//
// Why dense rather than the existing sparse control grid: parallax disparity goes
// as 1/depth, so the correct displacement field is DISCONTINUOUS at every depth
// silhouette. A control grid can only put an edge on its own lattice — measured on
// a real capture, layering a 192 px grid moved dense agreement the right way but
// drove the ON-SEAM residual p90 from 14 px to 34 px, because the label boundary
// sat where the grid was, not where the fence was. Flow gives an edge per pixel.
pano_status_t pano_cv_dense_align(const pano_image_t *images, int32_t count,
                                  const pano_camera_t *cameras,
                                  pano_projection_t projection, double scale,
                                  int32_t divisor, pano_flow_field_t **out_fields) {
    using namespace cv::detail;
    if (!images || !cameras || !out_fields || count <= 1 || scale <= 0) {
        return PANO_ERR_INVALID_INPUT;
    }
    if (divisor < 2) divisor = 16;
    const bool diag = getenv("PANO_CV_DIAG") != nullptr;

    pano_flow_field_t *fields =
        (pano_flow_field_t *)calloc((size_t)count, sizeof(pano_flow_field_t));
    if (!fields) return PANO_ERR_OUT_OF_MEMORY;

    try {
        const float s = (float)scale;
        Ptr<RotationWarper> warper;
        switch (projection) {
            case PANO_PROJECTION_CYLINDRICAL: warper = makePtr<CylindricalWarper>(s); break;
            case PANO_PROJECTION_PLANAR:      warper = makePtr<PlaneWarper>(s);       break;
            case PANO_PROJECTION_SPHERICAL:
            default:                          warper = makePtr<SphericalWarper>(s);   break;
        }

        // Warp every frame ONCE. The maps are built in ideal-pinhole space and then
        // pushed through the forward lens model, exactly as pano_cv_build_warp_maps
        // does, so the source coordinates they carry index the ORIGINAL frame. That
        // matters: the field produced here is added to those same maps downstream, so
        // both sides must speak the same coordinate contract.
        struct Warped { Mat gray, mask, mx, my; Point corner; bool ok = false; };
        std::vector<Warped> W((size_t)count);

        for (int i = 0; i < count; ++i) {
            const pano_camera_t &c = cameras[i];
            if (!c.valid) continue;
            Mat bgr = toBGR(images[i]);
            if (bgr.empty()) continue;

            Mat K = Mat::eye(3, 3, CV_32F);
            K.at<float>(0, 0) = (float)c.focal;
            K.at<float>(1, 1) = (float)(c.focal * (c.aspect > 0 ? c.aspect : 1.0));
            K.at<float>(0, 2) = (float)c.ppx;
            K.at<float>(1, 2) = (float)c.ppy;
            Mat R(3, 3, CV_32F);
            for (int r = 0; r < 3; ++r)
                for (int col = 0; col < 3; ++col) R.at<float>(r, col) = (float)c.R[r * 3 + col];

            Mat ix, iy;
            Rect roi;
            try { roi = warper->buildMaps(bgr.size(), K, R, ix, iy); }
            catch (const cv::Exception &) { continue; }
            if (roi.width <= 0 || roi.height <= 0 || ix.empty()) continue;

            const Lens L = makeLens(c.focal, c.aspect, c.ppx, c.ppy, c.k1, c.k2);
            Mat mx(roi.height, roi.width, CV_32F), my(roi.height, roi.width, CV_32F);
            const double srcW = bgr.cols, srcH = bgr.rows;
            for (int y = 0; y < roi.height; ++y) {
                const float *xr = ix.ptr<float>(y), *yr = iy.ptr<float>(y);
                float *xo = mx.ptr<float>(y), *yo = my.ptr<float>(y);
                for (int x = 0; x < roi.width; ++x) {
                    const double u = xr[x], v = yr[x];
                    if (!(u > -1.0 && v > -1.0 && u < srcW && v < srcH)) {
                        xo[x] = -1.0e6f; yo[x] = -1.0e6f; continue;
                    }
                    if (!L.active) { xo[x] = (float)u; yo[x] = (float)v; continue; }
                    double du, dv; distortPx(L, u, v, &du, &dv);
                    xo[x] = (float)du; yo[x] = (float)dv;
                }
            }

            Mat gray; cvtColor(bgr, gray, cv::COLOR_BGR2GRAY);
            Mat wg, wm, full(gray.size(), CV_8U, Scalar::all(255));
            remap(gray, wg, mx, my, INTER_LINEAR, BORDER_CONSTANT, Scalar::all(0));
            remap(full, wm, mx, my, INTER_NEAREST, BORDER_CONSTANT, Scalar::all(0));
            if (wg.empty() || wm.empty()) continue;
            W[i].gray = wg; W[i].mask = wm; W[i].mx = mx; W[i].my = my;
            W[i].corner = roi.tl(); W[i].ok = true;
        }

        for (int i = 0; i < count; ++i) {
            if (!W[i].ok) continue;
            const int fw = std::max(1, (images[i].width  + divisor - 1) / divisor);
            const int fh = std::max(1, (images[i].height + divisor - 1) / divisor);
            fields[i].field_w = fw; fields[i].field_h = fh; fields[i].divisor = divisor;
            fields[i].dx     = (float *)calloc((size_t)fw * fh, sizeof(float));
            fields[i].dy     = (float *)calloc((size_t)fw * fh, sizeof(float));
            fields[i].weight = (float *)calloc((size_t)fw * fh, sizeof(float));
            if (!fields[i].dx || !fields[i].dy || !fields[i].weight) {
                free(fields[i].dx); free(fields[i].dy); free(fields[i].weight);
                fields[i].dx = fields[i].dy = fields[i].weight = nullptr;
                continue;
            }
            fields[i].valid = 1;
        }

        Ptr<DISOpticalFlow> dis = DISOpticalFlow::create(DISOpticalFlow::PRESET_MEDIUM);

        // Bilinear read of a canvas->source map, refusing to interpolate across the
        // "no source" sentinel: blending -1e6 with a real coordinate would fabricate a
        // plausible-looking source position just outside the frame, and the splat below
        // would then move real pixels toward it.
        auto sampleMap = [](const Mat &mx, const Mat &my, float cx, float cy,
                            double *ox, double *oy) -> bool {
            if (!(cx >= 0 && cy >= 0 && cx <= mx.cols - 1.001f && cy <= mx.rows - 1.001f))
                return false;
            const int x0 = (int)cx, y0 = (int)cy;
            const int x1 = std::min(x0 + 1, mx.cols - 1), y1 = std::min(y0 + 1, mx.rows - 1);
            const float tx = cx - x0, ty = cy - y0;
            const float a = mx.at<float>(y0, x0), b = mx.at<float>(y0, x1),
                        c2 = mx.at<float>(y1, x0), d = mx.at<float>(y1, x1);
            if (a < -1e5f || b < -1e5f || c2 < -1e5f || d < -1e5f) return false;
            const float e = my.at<float>(y0, x0), f = my.at<float>(y0, x1),
                        g = my.at<float>(y1, x0), h = my.at<float>(y1, x1);
            *ox = (a * (1 - tx) + b * tx) * (1 - ty) + (c2 * (1 - tx) + d * tx) * ty;
            *oy = (e * (1 - tx) + f * tx) * (1 - ty) + (g * (1 - tx) + h * tx) * ty;
            return true;
        };

        int pairsUsed = 0, rejSmall = 0, rejShared = 0, rejFlow = 0, considered = 0;
        for (int i = 0; i < count; ++i) {
            for (int j = i + 1; j < count; ++j) {
                if (!W[i].ok || !W[j].ok || !fields[i].valid || !fields[j].valid) continue;
                ++considered;
                const Rect ri(W[i].corner, W[i].gray.size());
                const Rect rj(W[j].corner, W[j].gray.size());
                const Rect ov = ri & rj;
                if (ov.width < 48 || ov.height < 48) { ++rejSmall; continue; }

                const Rect li(ov.x - W[i].corner.x, ov.y - W[i].corner.y, ov.width, ov.height);
                const Rect lj(ov.x - W[j].corner.x, ov.y - W[j].corner.y, ov.width, ov.height);
                // CLONED, not a view. A Mat ROI is non-contiguous, and DISOpticalFlow
                // requires continuous input — passing the view made every overlapping
                // pair throw (96 of 153 on the first real run) while the frames warped
                // perfectly, which reads like "no overlap" rather than "wrong memory
                // layout".
                Mat gi = W[i].gray(li).clone(), gj = W[j].gray(lj).clone();
                Mat both; bitwise_and(W[i].mask(li), W[j].mask(lj), both);
                const int shared = countNonZero(both);
                if (shared < ov.width * ov.height / 20) { ++rejShared; continue; }

                // FORWARD-BACKWARD CONSISTENCY. Dense flow always returns an answer,
                // including over the sky, over the lawn, and across a 2-stop exposure
                // step — and a confident wrong vector is worse than no vector, because
                // it gets baked into the geometry. So compute both directions and keep
                // only pixels where following the flow out and back lands where it
                // started. This is the difference between "measured the parallax" and
                // "measured something"; without it the correctly-scaled field made
                // every metric worse than no dense correction at all.
                Mat flow, back;
                try {
                    dis->calc(gi, gj, flow);
                    dis->calc(gj, gi, back);
                } catch (const cv::Exception &) { ++rejFlow; continue; }
                if (flow.empty() || flow.type() != CV_32FC2 ||
                    back.empty() || back.type() != CV_32FC2) { ++rejFlow; continue; }
                for (int y = 0; y < flow.rows; ++y) {
                    Vec2f *fp = flow.ptr<Vec2f>(y);
                    for (int x = 0; x < flow.cols; ++x) {
                        const Vec2f f = fp[x];
                        const float bxf = x + f[0], byf = y + f[1];
                        if (!(bxf >= 0 && byf >= 0 && bxf <= back.cols - 1.001f
                              && byf <= back.rows - 1.001f)) { fp[x] = Vec2f(NAN, NAN); continue; }
                        const int bx0 = (int)bxf, by0 = (int)byf;
                        const Vec2f b = back.at<Vec2f>(by0, bx0);
                        const float ex = f[0] + b[0], ey = f[1] + b[1];
                        const float err = std::sqrt(ex * ex + ey * ey);
                        const float mag = std::sqrt(f[0] * f[0] + f[1] * f[1]);
                        // Tolerance grows with the displacement: a 100 px vector is not
                        // expected to round-trip as tightly as a 2 px one.
                        if (err > 1.5f + 0.10f * mag) fp[x] = Vec2f(NAN, NAN);
                    }
                }
                ++pairsUsed;

                for (int y = 0; y < ov.height; ++y) {
                    const uchar *bp = both.ptr<uchar>(y);
                    const Vec2f *fp = flow.ptr<Vec2f>(y);
                    for (int x = 0; x < ov.width; ++x) {
                        if (!bp[x]) continue;
                        const Vec2f f = fp[x];
                        if (!std::isfinite(f[0]) || !std::isfinite(f[1])) continue;
                        const float hx = f[0] * 0.5f, hy = f[1] * 0.5f;
                        // Each frame takes HALF, the same symmetric split the sparse
                        // mesh uses — so no frame drifts and the two representations
                        // remain interchangeable downstream.
                        struct { int idx; const Warped *w; float sx, sy; } side[2] = {
                            { i, &W[i], (float)(li.x + x) + hx, (float)(li.y + y) + hy },
                            { j, &W[j], (float)(lj.x + x) - hx, (float)(lj.y + y) - hy },
                        };
                        const float basex[2] = { (float)(li.x + x), (float)(lj.x + x) };
                        const float basey[2] = { (float)(li.y + y), (float)(lj.y + y) };
                        for (int t = 0; t < 2; ++t) {
                            double s0x, s0y, s1x, s1y;
                            if (!sampleMap(side[t].w->mx, side[t].w->my,
                                           basex[t], basey[t], &s0x, &s0y)) continue;
                            if (!sampleMap(side[t].w->mx, side[t].w->my,
                                           side[t].sx, side[t].sy, &s1x, &s1y)) continue;
                            const double ddx = s1x - s0x, ddy = s1y - s0y;
                            if (!std::isfinite(ddx) || !std::isfinite(ddy)) continue;
                            pano_flow_field_t &F = fields[side[t].idx];
                            const int cxi = (int)(s0x / F.divisor), cyi = (int)(s0y / F.divisor);
                            if (cxi < 0 || cyi < 0 || cxi >= F.field_w || cyi >= F.field_h) continue;
                            const size_t o = (size_t)cyi * F.field_w + cxi;
                            F.dx[o] += (float)ddx; F.dy[o] += (float)ddy; F.weight[o] += 1.f;
                        }
                    }
                }
            }
        }

        for (int i = 0; i < count; ++i) {
            if (!fields[i].valid) continue;
            const size_t n = (size_t)fields[i].field_w * fields[i].field_h;
            for (size_t k = 0; k < n; ++k) {
                const float w = fields[i].weight[k];
                if (w > 0) { fields[i].dx[k] /= w; fields[i].dy[k] /= w; }
            }
        }
        if (diag) {
            int okFrames = 0, validFields = 0;
            for (int i = 0; i < count; ++i) { if (W[i].ok) ++okFrames; if (fields[i].valid) ++validFields; }
            fprintf(stderr, "PANO_CV: dense_align %d pairs of %d considered (%d too small, %d too little shared, %d flow failed), %d/%d warped, %d fields, divisor %d\n",
                    pairsUsed, considered, rejSmall, rejShared, rejFlow, okFrames, count, validFields, divisor);
        }

        *out_fields = fields;
        return PANO_OK;
    } catch (...) {
        for (int i = 0; i < count; ++i) {
            free(fields[i].dx); free(fields[i].dy); free(fields[i].weight);
        }
        free(fields);
        *out_fields = nullptr;
        return PANO_ERR_CAMERA_PARAMS_FAIL;
    }
}

void pano_cv_free_flow_fields(pano_flow_field_t *fields, int32_t count) {
    if (!fields) return;
    for (int i = 0; i < count; ++i) {
        free(fields[i].dx); free(fields[i].dy); free(fields[i].weight);
    }
    free(fields);
}

pano_status_t pano_cv_warp_roi(const pano_camera_t *cameras, const int32_t *img_w,
                               const int32_t *img_h, int32_t count,
                               pano_projection_t projection, double scale,
                               int32_t *out_x, int32_t *out_y,
                               int32_t *out_w, int32_t *out_h, uint8_t *out_valid) {
    using namespace cv::detail;
    if (!cameras || !img_w || !img_h || !out_x || !out_y || !out_w || !out_h || !out_valid
        || count <= 0 || scale <= 0) return PANO_ERR_INVALID_INPUT;
    cv::ocl::setUseOpenCL(false);
    try {
        const float s = (float)scale;
        Ptr<RotationWarper> warper;
        switch (projection) {
            case PANO_PROJECTION_CYLINDRICAL: warper = makePtr<CylindricalWarper>(s); break;
            case PANO_PROJECTION_PLANAR:      warper = makePtr<PlaneWarper>(s);       break;
            case PANO_PROJECTION_SPHERICAL:
            default:                          warper = makePtr<SphericalWarper>(s);   break;
        }
        for (int i = 0; i < count; ++i) {
            out_valid[i] = 0; out_x[i] = out_y[i] = out_w[i] = out_h[i] = 0;
            const pano_camera_t &c = cameras[i];
            if (!c.valid) continue;
            Mat K = Mat::eye(3, 3, CV_32F);
            K.at<float>(0, 0) = (float)c.focal;
            K.at<float>(1, 1) = (float)(c.focal * (c.aspect > 0 ? c.aspect : 1.0));
            K.at<float>(0, 2) = (float)c.ppx;
            K.at<float>(1, 2) = (float)c.ppy;
            Mat R(3, 3, CV_32F);
            for (int r = 0; r < 3; ++r)
                for (int col = 0; col < 3; ++col) R.at<float>(r, col) = (float)c.R[r * 3 + col];
            // warpRoi only PROJECTS the image extent → bounding box; it allocates NO map, so a
            // diverged (huge-focal) camera yields a huge Rect harmlessly instead of OOMing.
            // No distortion fold-back here on purpose: build_warp_maps distorts the map
            // VALUES, not the tile it covers, so the ROI is identical either way.
            Rect roi = warper->warpRoi(Size(img_w[i], img_h[i]), K, R);
            if (roi.width <= 0 || roi.height <= 0) continue;
            out_x[i] = roi.x; out_y[i] = roi.y; out_w[i] = roi.width; out_h[i] = roi.height;
            out_valid[i] = 1;
        }
        return PANO_OK;
    } catch (...) { return PANO_ERR_CAMERA_PARAMS_FAIL; }
}

pano_status_t pano_cv_group(const pano_image_t *images, int32_t image_count,
                            pano_camera_model_t model, float match_conf,
                            int32_t *out_labels, int32_t *out_count) {
    using namespace cv::detail;
    if (!images || !out_labels || !out_count || image_count <= 0) return PANO_ERR_INVALID_INPUT;
    const int n = image_count;
    const bool affine = (model == PANO_CAMERA_AFFINE);
    const float conf = (match_conf > 0.f && match_conf <= 1.f) ? match_conf : 0.65f;
    std::lock_guard<std::mutex> rngLock(matchingMutex());
    seedMatchingRNGs();
    try {
        // Grouping stays single-stage ORB deliberately. It only has to answer "are these
        // two frames in the same panorama at all", which is the cheap topology question
        // the strong detector is not needed for — and this pass is unconditionally O(n²)
        // over the whole import, which is exactly where the cost would hurt most.
        Ptr<Feature2D> finder = ORB::create(2500);
        std::vector<ImageFeatures> features(n);
        for (int i = 0; i < n; ++i) { Mat bgr = toBGR(images[i]); computeImageFeatures(finder, bgr, features[i]); }

        std::vector<MatchesInfo> pairwise;
        if (affine) { AffineBestOf2NearestMatcher m(false, false, conf); m(features, pairwise); m.collectGarbage(); }
        else { BestOf2NearestMatcher m(false, conf); m(features, pairwise); m.collectGarbage(); }

        // Union-find over confident edges (confidence > 1.0 = same panorama,
        // OpenCV's standard component threshold).
        std::vector<int> parent(n);
        for (int i = 0; i < n; ++i) parent[i] = i;
        std::function<int(int)> find = [&](int x) { while (parent[x] != x) { parent[x] = parent[parent[x]]; x = parent[x]; } return x; };
        for (const auto &m : pairwise) {
            if (m.src_img_idx < 0 || m.dst_img_idx < 0) continue;
            if (m.confidence > 1.0) parent[find(m.src_img_idx)] = find(m.dst_img_idx);
        }
        // Relabel roots to 0..k-1.
        std::vector<int> label(n, -1);
        int next = 0;
        for (int i = 0; i < n; ++i) { int r = find(i); if (label[r] < 0) label[r] = next++; out_labels[i] = label[r]; }
        *out_count = next;
        return PANO_OK;
    } catch (...) {
        for (int i = 0; i < n; ++i) out_labels[i] = 0;
        *out_count = 1;
        return PANO_ERR_CAMERA_PARAMS_FAIL;
    }
}

// Shared front half of both exposure entry points: warp every valid frame onto the
// exposure canvas in the requested light. Returns false if fewer than two frames
// survived (nothing to match).
static bool prepareExposureFrames(const pano_image_t *images, int32_t count,
                           const pano_camera_t *cameras,
                           pano_projection_t projection, double scale,
                           bool gammaSpace, std::vector<WarpedFrame> &out) {
    using namespace cv::detail;
    const float s = (float)scale;
    Ptr<RotationWarper> warper;
    switch (projection) {
        case PANO_PROJECTION_CYLINDRICAL: warper = makePtr<CylindricalWarper>(s); break;
        case PANO_PROJECTION_PLANAR:      warper = makePtr<PlaneWarper>(s);       break;
        case PANO_PROJECTION_SPHERICAL:
        default:                          warper = makePtr<SphericalWarper>(s);   break;
    }
    out.clear();
    for (int i = 0; i < count; ++i) {
        if (!cameras[i].valid) continue;
        WarpedFrame f;
        if (!makeWarpedFrame(images[i], cameras[i], *warper, gammaSpace, f)) continue;
        f.origIdx = i;
        out.push_back(std::move(f));
    }
    return out.size() >= 2;
}

static int exposureIterations(const pano_exposure_opts_t *opts) {
    // FOUR by default, chosen on measurement rather than on the folklore number.
    //
    // Measured on an 11-frame synthetic pan carrying a 1.79× (0.84-stop) exposure ramp
    // — `ExposureSeamTests.iterationConvergence`. Two numbers per iteration count:
    // the solver's own mean overlap disagreement (0..255 linear units), and the
    // ground-truth spread max/min of gain·exposure across the pan, where 1.000 is a
    // perfectly equalised set:
    //
    //   iters:      1      2      3      4      5      6      7      8
    //   residual: 6.79   4.31   2.80   1.82   1.19   0.78   0.51   0.33
    //   spread:   1.395  1.234  1.145  1.092  1.060  1.039  1.026  1.017
    //
    // A clean geometric decay — each iteration removes ~35% of what is left — so there
    // is no knee to find and the choice is cost against residual. ONE is plainly not
    // enough: it leaves 39.5% of the rendered ramp uncorrected, which is the
    // regulariser anchoring every gain to 1 exactly as predicted. Four leaves 9.2% and
    // costs ~+21 ms per iteration at exposure scale (measured: the block path runs
    // 90/136/175/280 ms at 1/3/5/10 iterations on a 9-frame set, i.e. ~70 ms of fixed
    // warp-and-scan plus ~21 ms per solve). Five buys only another 3 points.
    //
    // The reason iterations are affordable at all: each one re-solves on the SAME
    // cached per-block-pair means with the running gain folded in. The pixel pass that
    // dominates the stage happens once regardless.
    const int it = opts ? opts->iterations : 0;
    return it > 0 ? std::min(it, 32) : 4;
}

pano_status_t pano_cv_exposure_gains(const pano_image_t *images, int32_t count,
                                     const pano_camera_t *cameras,
                                     pano_projection_t projection, double scale,
                                     pano_gain_t *out_gains) {
    return pano_cv_exposure_gains_ex(images, count, cameras, projection, scale,
                                     nullptr, out_gains, nullptr);
}

pano_status_t pano_cv_exposure_gains_ex(const pano_image_t *images, int32_t count,
                                        const pano_camera_t *cameras,
                                        pano_projection_t projection, double scale,
                                        const pano_exposure_opts_t *opts,
                                        pano_gain_t *out_gains,
                                        pano_vignette_t *out_vignette) {
    if (!images || !cameras || !out_gains || count <= 0 || scale <= 0) return PANO_ERR_INVALID_INPUT;
    for (int i = 0; i < count; ++i) out_gains[i] = pano_gain_t{1.f, 1.f, 1.f, 0};
    if (out_vignette) { out_vignette->a1 = 0; out_vignette->a2 = 0; out_vignette->valid = 0; out_vignette->reserved = 0; }
    cv::ocl::setUseOpenCL(false);   // CPU-only — avoids the OpenCL cache path (no OpenCL on iOS)
    const bool camDiag = getenv("PANO_CV_DIAG") != nullptr;
    try {
        std::vector<WarpedFrame> fr;
        if (!prepareExposureFrames(images, count, cameras, projection, scale,
                                   opts && opts->gamma_space, fr))
            return PANO_OK;   // nothing to match → leave gains at 1

        // One unit per frame — the scalar path is the block path with one block, so
        // the two can never disagree about what a gain means.
        std::vector<UnitLayout> lay(fr.size());
        for (size_t k = 0; k < fr.size(); ++k) { lay[k].base = (int)k; lay[k].bw = 1; lay[k].bh = 1; }
        // A single scalar cannot carry a radial field, so this path never fits one.
        std::vector<GainPair> pairs;
        accumulatePairStats(fr, lay, INT_MAX / 4, VignetteFit(), pairs);
        if (pairs.empty()) return PANO_OK;

        std::vector<cv::Vec3d> gains;
        std::vector<double> resid;
        solveGainUnits((int)fr.size(), pairs, exposureIterations(opts), gains,
                       camDiag ? &resid : nullptr);
        if (camDiag) {
            fprintf(stderr, "PANO_CV: exposure scalar (%s) frames=%zu resid",
                    (opts && opts->gamma_space) ? "GAMMA legacy" : "linear", fr.size());
            for (double r : resid) fprintf(stderr, " %.3f", r);
            fprintf(stderr, "\n");
        }
        for (size_t k = 0; k < fr.size(); ++k) {
            const cv::Vec3d &g = gains[k];   // BGR order, matching the Mat channels
            if (!std::isfinite(g[0]) || !std::isfinite(g[1]) || !std::isfinite(g[2])) continue;
            out_gains[fr[k].origIdx] = pano_gain_t{(float)g[2], (float)g[1], (float)g[0], 1};
        }
        return PANO_OK;
    } catch (const cv::Exception &) {
        return PANO_ERR_CAMERA_PARAMS_FAIL;
    } catch (...) {
        return PANO_ERR_CAMERA_PARAMS_FAIL;
    }
}

// Shared tail of both seam entry points: cut, optionally force whole-region
// ownership of moving objects, pre-blur, and copy out.
static pano_status_t finishSeams(std::vector<Mat> &warpedF, std::vector<Point> &corners,
                          std::vector<Mat> &masks, const std::vector<int> &origIdx,
                          bool regionOwnership, int32_t count,
                          pano_seam_mask_t *out_masks, pano_seam_stats_t *out_stats) {
    using namespace cv::detail;
    // Coverage BEFORE find() rewrites these in place as ownership — the region pass
    // needs to know which frame can actually supply a pixel, not who won it.
    std::vector<Mat> valid;
    valid.reserve(masks.size());
    for (const Mat &m : masks) valid.push_back(m.clone());

    std::vector<UMat> uimgs, umasks;
    uimgs.reserve(warpedF.size()); umasks.reserve(masks.size());
    for (auto &m : warpedF) uimgs.push_back(m.getUMat(ACCESS_READ));
    for (auto &m : masks)   umasks.push_back(m.getUMat(ACCESS_RW));

    // DpSeamFinder COLOR_GRAD: routes seams around content disagreement in
    // seconds. (GraphCut COST_COLOR_GRAD was tried and cut marginally better
    // paths, but cost ~45 MINUTES on a 9-frame 1k-px seam canvas — and now
    // that local mesh warping aligns the content itself, a DP cut through
    // texture is invisible: there is nothing misaligned left to reveal it.)
    Ptr<SeamFinder> finder = makePtr<DpSeamFinder>(DpSeamFinder::COLOR_GRAD);
    finder->find(uimgs, corners, umasks);
    for (size_t k = 0; k < masks.size(); ++k) masks[k] = umasks[k].getMat(ACCESS_READ).clone();

    if (regionOwnership) {
        const bool diag = getenv("PANO_CV_DIAG") != nullptr;
        enforceRegionOwnership(warpedF, corners, valid, masks,
                               RegionOwnershipParams(), out_stats, diag);
    }

    for (size_t k = 0; k < origIdx.size(); ++k) {
        Mat m = masks[k];
        if (m.empty()) continue;
        // Pre-blur WIDE: the compositor derives two weights from this one mask —
        // the detail band's winner switch stays crisp at the own≈0.5 crossing
        // regardless of blur width, while the low (exposure/colour) band uses a
        // softened curve over the full gradient so tone cross-fades broadly
        // across the seam instead of stepping (the field-reported "diagonal
        // tone lines" came from a narrow blur seam-localizing the low band too).
        int kk = std::max(5, ((std::max(m.cols, m.rows) / 64) | 1));
        cv::blur(m, m, cv::Size(kk, kk));
        pano_seam_mask_t &out = out_masks[origIdx[k]];
        out.width = m.cols; out.height = m.rows;
        out.x = corners[k].x; out.y = corners[k].y;
        out.mask = (uint8_t *)malloc((size_t)m.cols * m.rows);
        if (!out.mask) { pano_cv_free_seam_masks(out_masks, count); return PANO_ERR_OUT_OF_MEMORY; }
        for (int r = 0; r < m.rows; ++r)
            memcpy(out.mask + (size_t)r * m.cols, m.ptr<uint8_t>(r), (size_t)m.cols);
    }
    return PANO_OK;
}

// `no_object_ownership`: 0 = the entry point's own default, 1 = off, 2 = force on.
static bool regionOwnershipEnabled(const pano_seam_opts_t *opts, bool defaultOn) {
    if (!opts || opts->no_object_ownership == 0) return defaultOn;
    return opts->no_object_ownership == 2;
}

pano_status_t pano_cv_find_seams(const pano_image_t *images, int32_t count,
                                 const pano_camera_t *cameras,
                                 pano_projection_t projection, double scale,
                                 pano_seam_mask_t *out_masks) {
    return pano_cv_find_seams_ex(images, count, cameras, projection, scale,
                                 nullptr, out_masks, nullptr);
}

pano_status_t pano_cv_find_seams_ex(const pano_image_t *images, int32_t count,
                                    const pano_camera_t *cameras,
                                    pano_projection_t projection, double scale,
                                    const pano_seam_opts_t *opts,
                                    pano_seam_mask_t *out_masks,
                                    pano_seam_stats_t *out_stats) {
    using namespace cv::detail;
    if (!images || !cameras || !out_masks || count <= 0 || scale <= 0)
        return PANO_ERR_INVALID_INPUT;
    memset(out_masks, 0, sizeof(pano_seam_mask_t) * (size_t)count);
    if (out_stats) memset(out_stats, 0, sizeof(*out_stats));
    cv::ocl::setUseOpenCL(false);
    try {
        const float s = (float)scale;
        Ptr<RotationWarper> warper;
        switch (projection) {
            case PANO_PROJECTION_CYLINDRICAL: warper = makePtr<CylindricalWarper>(s); break;
            case PANO_PROJECTION_PLANAR:      warper = makePtr<PlaneWarper>(s);       break;
            case PANO_PROJECTION_SPHERICAL:
            default:                          warper = makePtr<SphericalWarper>(s);   break;
        }
        std::vector<Point> corners;
        std::vector<Mat> warpedF;                // CV_32FC3 for the seam finder
        std::vector<Mat> masks;                  // CV_8U coverage → ownership
        std::vector<int> origIdx;
        for (int i = 0; i < count; ++i) {
            const pano_camera_t &c = cameras[i];
            if (!c.valid) continue;
            Mat bgr = toBGR(images[i]);
            if (bgr.empty()) continue;
            Mat K = Mat::eye(3, 3, CV_32F);
            K.at<float>(0, 0) = (float)c.focal;
            K.at<float>(1, 1) = (float)(c.focal * (c.aspect > 0 ? c.aspect : 1.0));
            K.at<float>(0, 2) = (float)c.ppx;
            K.at<float>(1, 2) = (float)c.ppy;
            Mat R(3, 3, CV_32F);
            for (int r = 0; r < 3; ++r)
                for (int col = 0; col < 3; ++col) R.at<float>(r, col) = (float)c.R[r * 3 + col];
            // The camera is ideal pinhole (see the pano_camera_t contract), so the
            // lens has to come off the pixels before an ideal warp is applied to them.
            bgr = undistortImage(bgr, makeLens(c.focal, c.aspect, c.ppx, c.ppy, c.k1, c.k2));
            Mat warped, warpedMask;
            Mat full(bgr.size(), CV_8U, Scalar::all(255));
            Point corner = warper->warp(bgr, K, R, INTER_LINEAR, BORDER_REFLECT, warped);
            warper->warp(full, K, R, INTER_NEAREST, BORDER_CONSTANT, warpedMask);
            if (warped.empty() || warpedMask.empty()) continue;
            Mat f; warped.convertTo(f, CV_32F);
            corners.push_back(corner);
            warpedF.push_back(f);
            masks.push_back(warpedMask);
            origIdx.push_back(i);
        }
        if (origIdx.size() < 2) return PANO_OK;   // nothing to seam

        // Region ownership defaults OFF here: these are RAW camera warps, where 40 px
        // of alignment error on a wall is indistinguishable from a person walking
        // through. It belongs on the mesh-corrected recut (find_seams_remap).
        return finishSeams(warpedF, corners, masks, origIdx,
                           regionOwnershipEnabled(opts, false), count, out_masks, out_stats);
    } catch (...) {
        pano_cv_free_seam_masks(out_masks, count);
        return PANO_ERR_CAMERA_PARAMS_FAIL;
    }
}

pano_status_t pano_cv_find_seams_remap(const pano_image_t *images, int32_t count,
                                       const pano_warp_map_t *maps,
                                       pano_seam_mask_t *out_masks) {
    return pano_cv_find_seams_remap_ex(images, count, maps, nullptr, out_masks, nullptr);
}

pano_status_t pano_cv_find_seams_remap_ex(const pano_image_t *images, int32_t count,
                                          const pano_warp_map_t *maps,
                                          const pano_seam_opts_t *opts,
                                          pano_seam_mask_t *out_masks,
                                          pano_seam_stats_t *out_stats) {
    using namespace cv::detail;
    if (!images || !maps || !out_masks || count <= 0) return PANO_ERR_INVALID_INPUT;
    memset(out_masks, 0, sizeof(pano_seam_mask_t) * (size_t)count);
    if (out_stats) memset(out_stats, 0, sizeof(*out_stats));
    cv::ocl::setUseOpenCL(false);
    try {
        std::vector<Point> corners;
        std::vector<Mat> warpedF;                // CV_32FC3 for the seam finder
        std::vector<Mat> masks;                  // CV_8U coverage → ownership
        std::vector<int> origIdx;
        for (int i = 0; i < count; ++i) {
            const pano_warp_map_t &mp = maps[i];
            if (!mp.valid || !mp.xmap || !mp.ymap || mp.map_w <= 0 || mp.map_h <= 0) continue;
            Mat bgr = toBGR(images[i]);
            if (bgr.empty()) continue;
            // The provided canvas→source maps ARE cv::remap's coordinate maps; negative
            // (no-source) entries fall outside the image and land on the 0 border.
            Mat mapx(mp.map_h, mp.map_w, CV_32F, const_cast<float *>(mp.xmap));
            Mat mapy(mp.map_h, mp.map_w, CV_32F, const_cast<float *>(mp.ymap));
            Mat warped, wmask;
            remap(bgr, warped, mapx, mapy, INTER_LINEAR, BORDER_CONSTANT, Scalar::all(0));
            Mat white(bgr.size(), CV_8U, Scalar::all(255));
            remap(white, wmask, mapx, mapy, INTER_NEAREST, BORDER_CONSTANT, Scalar::all(0));
            if (warped.empty() || wmask.empty()) continue;
            Mat f; warped.convertTo(f, CV_32F);
            corners.push_back(Point(mp.corner_x, mp.corner_y));
            warpedF.push_back(f);
            masks.push_back(wmask);
            origIdx.push_back(i);
        }
        if (origIdx.size() < 2) return PANO_OK;   // nothing to seam

        // Region ownership defaults ON here: the caller's maps have the local mesh
        // baked in, so everything alignable IS aligned and a residual disagreement
        // region is parallax or motion — the case whole-region ownership is for.
        return finishSeams(warpedF, corners, masks, origIdx,
                           regionOwnershipEnabled(opts, true), count, out_masks, out_stats);
    } catch (...) {
        pano_cv_free_seam_masks(out_masks, count);
        return PANO_ERR_CAMERA_PARAMS_FAIL;
    }
}

void pano_cv_free_seam_masks(pano_seam_mask_t *masks, int32_t count) {
    if (!masks) return;
    for (int i = 0; i < count; ++i) {
        free(masks[i].mask);
        masks[i].mask = nullptr;
    }
}

pano_status_t pano_cv_warp_points(const pano_camera_t *cameras, int32_t camera_count,
                                  pano_projection_t projection, double scale,
                                  const int32_t *frame_idx, float *pts,
                                  int32_t point_count) {
    using namespace cv::detail;
    if (!cameras || !frame_idx || !pts || camera_count <= 0 || point_count <= 0 || scale <= 0)
        return PANO_ERR_INVALID_INPUT;
    try {
        const float s = (float)scale;
        Ptr<RotationWarper> warper;
        switch (projection) {
            case PANO_PROJECTION_CYLINDRICAL: warper = makePtr<CylindricalWarper>(s); break;
            case PANO_PROJECTION_PLANAR:      warper = makePtr<PlaneWarper>(s);       break;
            case PANO_PROJECTION_SPHERICAL:
            default:                          warper = makePtr<SphericalWarper>(s);   break;
        }
        std::vector<Mat> Ks(camera_count), Rs(camera_count);
        std::vector<Lens> Ls(camera_count);
        for (int i = 0; i < camera_count; ++i) {
            const pano_camera_t &c = cameras[i];
            Mat K = Mat::eye(3, 3, CV_32F);
            K.at<float>(0, 0) = (float)c.focal;
            K.at<float>(1, 1) = (float)(c.focal * (c.aspect > 0 ? c.aspect : 1.0));
            K.at<float>(0, 2) = (float)c.ppx;
            K.at<float>(1, 2) = (float)c.ppy;
            Mat R(3, 3, CV_32F);
            for (int r = 0; r < 3; ++r)
                for (int col = 0; col < 3; ++col) R.at<float>(r, col) = (float)c.R[r * 3 + col];
            Ks[i] = K; Rs[i] = R;
            Ls[i] = makeLens(c.focal, c.aspect, c.ppx, c.ppy, c.k1, c.k2);
        }
        for (int k = 0; k < point_count; ++k) {
            int f = frame_idx[k];
            if (f < 0 || f >= camera_count) return PANO_ERR_INVALID_INPUT;
            // Inputs are ORIGINAL (distorted) source pixels; the camera is ideal
            // pinhole, so remove the lens before projecting. Keeps mesh-warp residuals
            // measured through here consistent with the warp maps above.
            double iu, iv;
            undistortPx(Ls[f], pts[k * 2], pts[k * 2 + 1], &iu, &iv);
            cv::Point2f out = warper->warpPoint(cv::Point2f((float)iu, (float)iv), Ks[f], Rs[f]);
            pts[k * 2] = out.x; pts[k * 2 + 1] = out.y;
        }
        return PANO_OK;
    } catch (...) {
        return PANO_ERR_CAMERA_PARAMS_FAIL;
    }
}

pano_status_t pano_cv_refine_points(const pano_image_t *img_a, const pano_image_t *img_b,
                                    const float *a_pts, const float *b_guess, int32_t count,
                                    int32_t half, int32_t search,
                                    float *out_b, float *out_score) {
    if (!img_a || !img_b || !a_pts || !b_guess || !out_b || !out_score ||
        count <= 0 || half < 2 || search < 1)
        return PANO_ERR_INVALID_INPUT;
    for (int k = 0; k < count; ++k) {
        out_b[k * 2] = b_guess[k * 2]; out_b[k * 2 + 1] = b_guess[k * 2 + 1];
        out_score[k] = -1;
    }
    try {
        Mat grayA, grayB;
        cvtColor(toBGR(*img_a), grayA, COLOR_BGR2GRAY);
        cvtColor(toBGR(*img_b), grayB, COLOR_BGR2GRAY);
        const int tpl = 2 * half + 1;
        const int win = tpl + 2 * search;
        for (int k = 0; k < count; ++k) {
            const int ax = (int)std::lround(a_pts[k * 2]), ay = (int)std::lround(a_pts[k * 2 + 1]);
            const int bx = (int)std::lround(b_guess[k * 2]), by = (int)std::lround(b_guess[k * 2 + 1]);
            if (ax - half < 0 || ay - half < 0 || ax + half >= grayA.cols || ay + half >= grayA.rows)
                continue;
            if (bx - half - search < 0 || by - half - search < 0 ||
                bx + half + search >= grayB.cols || by + half + search >= grayB.rows)
                continue;
            Mat tplROI = grayA(cv::Rect(ax - half, ay - half, tpl, tpl));
            Mat winROI = grayB(cv::Rect(bx - half - search, by - half - search, win, win));
            Mat resp;
            matchTemplate(winROI, tplROI, resp, TM_CCOEFF_NORMED);   // (2·search+1)² response
            double minV, maxV; cv::Point minL, maxL;
            minMaxLoc(resp, &minV, &maxV, &minL, &maxL);
            if (!std::isfinite(maxV)) continue;
            // Distinctness: a periodic texture (floor planks, shutter louvers) produces
            // a comb of near-equal peaks and NCC happily locks one period off — which
            // is worse than no constraint. Suppress a radius around the winner and
            // require the runner-up to be clearly weaker.
            {
                Mat resp2 = resp.clone();
                const int rad = 3;
                cv::Rect blank(std::max(0, maxL.x - rad), std::max(0, maxL.y - rad),
                               std::min(resp.cols - std::max(0, maxL.x - rad), 2 * rad + 1),
                               std::min(resp.rows - std::max(0, maxL.y - rad), 2 * rad + 1));
                resp2(blank).setTo(-1);
                double second; minMaxLoc(resp2, nullptr, &second, nullptr, nullptr);
                if (second > 0.9 * maxV) continue;   // ambiguous — leave score at -1
            }
            // Sub-pixel: 1-D parabola through the peak's neighbours in x and y.
            float dx = 0, dy = 0;
            if (maxL.x > 0 && maxL.x < resp.cols - 1) {
                float l = resp.at<float>(maxL.y, maxL.x - 1), c = resp.at<float>(maxL.y, maxL.x),
                      r = resp.at<float>(maxL.y, maxL.x + 1);
                float den = l - 2 * c + r;
                if (std::fabs(den) > 1e-6f) dx = std::max(-0.5f, std::min(0.5f, 0.5f * (l - r) / den));
            }
            if (maxL.y > 0 && maxL.y < resp.rows - 1) {
                float t = resp.at<float>(maxL.y - 1, maxL.x), c = resp.at<float>(maxL.y, maxL.x),
                      b = resp.at<float>(maxL.y + 1, maxL.x);
                float den = t - 2 * c + b;
                if (std::fabs(den) > 1e-6f) dy = std::max(-0.5f, std::min(0.5f, 0.5f * (t - b) / den));
            }
            out_b[k * 2]     = (float)(bx - search + maxL.x) + dx;
            out_b[k * 2 + 1] = (float)(by - search + maxL.y) + dy;
            out_score[k] = (float)maxV;
        }
        return PANO_OK;
    } catch (...) {
        return PANO_ERR_CAMERA_PARAMS_FAIL;
    }
}

pano_status_t pano_cv_exposure_gain_maps(const pano_image_t *images, int32_t count,
                                         const pano_camera_t *cameras,
                                         pano_projection_t projection, double scale,
                                         int32_t grid_w, int32_t grid_h, float *out_maps) {
    return pano_cv_exposure_gain_maps_ex(images, count, cameras, projection, scale,
                                         grid_w, grid_h, nullptr, out_maps, nullptr);
}

pano_status_t pano_cv_exposure_gain_maps_ex(const pano_image_t *images, int32_t count,
                                            const pano_camera_t *cameras,
                                            pano_projection_t projection, double scale,
                                            int32_t grid_w, int32_t grid_h,
                                            const pano_exposure_opts_t *opts,
                                            float *out_maps,
                                            pano_vignette_t *out_vignette) {
    using namespace cv::detail;
    if (!images || !cameras || !out_maps || count <= 0 || scale <= 0 || grid_w < 2 || grid_h < 2)
        return PANO_ERR_INVALID_INPUT;
    const int GW = grid_w, GH = grid_h, cells = GW * GH;
    for (int i = 0; i < count * cells * 3; ++i) out_maps[i] = 1.f;   // identity by default
    if (out_vignette) { out_vignette->a1 = 0; out_vignette->a2 = 0; out_vignette->valid = 0; out_vignette->reserved = 0; }
    cv::ocl::setUseOpenCL(false);
    const bool camDiag = getenv("PANO_CV_DIAG") != nullptr;
    try {
        const float s = (float)scale;
        Ptr<RotationWarper> warper;
        switch (projection) {
            case PANO_PROJECTION_CYLINDRICAL: warper = makePtr<CylindricalWarper>(s); break;
            case PANO_PROJECTION_PLANAR:      warper = makePtr<PlaneWarper>(s);       break;
            case PANO_PROJECTION_SPHERICAL:
            default:                          warper = makePtr<SphericalWarper>(s);   break;
        }
        std::vector<WarpedFrame> fr;
        if (!prepareExposureFrames(images, count, cameras, projection, scale,
                                   opts && opts->gamma_space, fr))
            return PANO_OK;

        // 1) The shared radial term FIRST, so the block gains fit the residual rather
        //    than the vignette. Fitting the block field to a strong radial structure is
        //    exactly what leaves the once-per-frame brightness scallop across a pan.
        VignetteFit vig;
        if (!(opts && opts->no_vignette)) vig = fitSharedVignette(fr, camDiag);
        if (out_vignette && vig.valid) {
            out_vignette->a1 = vig.a1; out_vignette->a2 = vig.a2; out_vignette->valid = 1;
        }

        // 2) Per-BLOCK gains on the DEVIGNETTED overlaps. One 32 px block of one frame
        //    is one unit of the same Brown–Lowe solve the scalar path runs.
        const int BLOCK = 32;
        std::vector<UnitLayout> lay(fr.size());
        int unitCount = 0;
        for (size_t k = 0; k < fr.size(); ++k) {
            lay[k].base = unitCount;
            lay[k].bw = std::max(1, (fr[k].mask.cols + BLOCK - 1) / BLOCK);
            lay[k].bh = std::max(1, (fr[k].mask.rows + BLOCK - 1) / BLOCK);
            unitCount += lay[k].bw * lay[k].bh;
        }
        std::vector<GainPair> pairs;
        accumulatePairStats(fr, lay, BLOCK, vig, pairs);
        std::vector<cv::Vec3d> gains;
        std::vector<double> resid;
        solveGainUnits(unitCount, pairs, exposureIterations(opts), gains,
                       camDiag ? &resid : nullptr);
        if (camDiag) {
            fprintf(stderr, "PANO_CV: exposure blocks (%s) frames=%zu units=%d pairs=%zu resid",
                    (opts && opts->gamma_space) ? "GAMMA legacy" : "linear",
                    fr.size(), unitCount, pairs.size());
            for (double r : resid) fprintf(stderr, " %.3f", r);
            fprintf(stderr, "\n");
        }

        // 3) Resample block gains from WARPED space back to a SOURCE-space grid and
        //    fold the devignetting term in, so the caller applies one map and nothing
        //    else. Grid cell (gx, gy) is sampled by the compositor with normalised
        //    coordinates and a linear filter, so its centre is source pixel
        //    (gx + 0.5)/GW·w − 0.5 — matching `scale_rgb_map` / `applyGainMap` exactly
        //    rather than the corner-anchored spacing this used to assume (a half-cell
        //    slip, which matters now that a strong radial field rides on the map).
        for (size_t k = 0; k < fr.size(); ++k) {
            const WarpedFrame &f = fr[k];
            const Size ssz = f.srcSize;
            if (ssz.width < 2 || ssz.height < 2) continue;
            float *base = out_maps + (size_t)f.origIdx * cells * 3;
            for (int gy = 0; gy < GH; ++gy) {
                for (int gx = 0; gx < GW; ++gx) {
                    // Grid points are ORIGINAL (still-distorted) source pixels — the map
                    // is applied to the untouched source texture — so remove the lens
                    // before doing anything in ideal-pinhole space.
                    const double ox = ((double)gx + 0.5) / GW * ssz.width  - 0.5;
                    const double oy = ((double)gy + 0.5) / GH * ssz.height - 0.5;
                    double sx = ox, sy = oy;
                    undistortPx(f.lens, ox, oy, &sx, &sy);
                    const double r = std::hypot(sx - f.K.at<float>(0, 2), sy - f.K.at<float>(1, 2))
                                   / f.radiusNorm;
                    const float vg = vignetteGain(vig, r);

                    float gR = 1, gG = 1, gB = 1;
                    Point2f wp = warper->warpPoint(Point2f((float)sx, (float)sy), f.K, f.R);
                    // warpPoint can return NaN/inf (spherical wrap/poles) — leave the
                    // block term at identity there rather than indexing on garbage.
                    if (std::isfinite(wp.x) && std::isfinite(wp.y)) {
                        const double bx = (wp.x - f.corner.x) / BLOCK - 0.5;
                        const double by = (wp.y - f.corner.y) / BLOCK - 0.5;
                        // Bilinear over the block grid (clamped), so the applied field is
                        // smooth rather than blocky.
                        const int bw = lay[k].bw, bh = lay[k].bh;
                        const double cxq = std::min(std::max(bx, 0.0), (double)bw - 1);
                        const double cyq = std::min(std::max(by, 0.0), (double)bh - 1);
                        const int x0 = (int)cxq, y0 = (int)cyq;
                        const int x1 = std::min(x0 + 1, bw - 1), y1 = std::min(y0 + 1, bh - 1);
                        const double fx = cxq - x0, fy = cyq - y0;
                        auto at = [&](int bxi, int byi) {
                            return gains[(size_t)(lay[k].base + byi * bw + bxi)];
                        };
                        const cv::Vec3d g = at(x0, y0) * ((1 - fx) * (1 - fy))
                                          + at(x1, y0) * (fx * (1 - fy))
                                          + at(x0, y1) * ((1 - fx) * fy)
                                          + at(x1, y1) * (fx * fy);
                        if (std::isfinite(g[0]) && std::isfinite(g[1]) && std::isfinite(g[2])) {
                            gB = (float)g[0]; gG = (float)g[1]; gR = (float)g[2];   // Mat is BGR
                        }
                    }
                    float *cell = base + ((size_t)gy * GW + gx) * 3;
                    cell[0] = gR * vg;
                    cell[1] = gG * vg;
                    cell[2] = gB * vg;
                }
            }
        }
        return PANO_OK;
    } catch (const cv::Exception &) {
        return PANO_ERR_CAMERA_PARAMS_FAIL;   // identity maps already written → scalar fallback
    } catch (...) {
        return PANO_ERR_CAMERA_PARAMS_FAIL;
    }
}

void pano_cv_free(void *ptr) { std::free(ptr); }

} // extern "C"

#endif // PANO_CV_STUB
