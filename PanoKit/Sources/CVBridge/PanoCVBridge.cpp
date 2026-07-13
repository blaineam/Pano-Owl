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

pano_status_t pano_cv_find_seams(const pano_image_t *images, int32_t count,
                                 const pano_camera_t *cameras,
                                 pano_projection_t projection, double scale,
                                 pano_seam_mask_t *out_masks) {
    (void)images; (void)cameras; (void)projection; (void)scale;
    if (out_masks && count > 0) memset(out_masks, 0, sizeof(pano_seam_mask_t) * (size_t)count);
    return PANO_ERR_NOT_IMPLEMENTED;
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
#include <opencv2/features2d.hpp>
#include <opencv2/stitching/detail/matchers.hpp>
#include <opencv2/stitching/detail/motion_estimators.hpp>
#include <opencv2/stitching/detail/autocalib.hpp>
#include <opencv2/stitching/detail/camera.hpp>
#include <opencv2/stitching/detail/warpers.hpp>
#include <opencv2/stitching/detail/exposure_compensate.hpp>
#include <opencv2/stitching/detail/seam_finders.hpp>
#include <opencv2/core/ocl.hpp>
#include <cmath>
#include <cstdlib>
#include <vector>
#include <queue>
#include <algorithm>
#include <functional>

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
    using namespace cv::detail;
    if (!out_result || !images || image_count <= 0) return PANO_ERR_INVALID_INPUT;
    memset(out_result, 0, sizeof(*out_result));

    const int n = image_count;
    const bool affine = (model == PANO_CAMERA_AFFINE);
    const float conf = (match_conf > 0.f && match_conf <= 1.f) ? match_conf : 0.65f;

    seedMatchingRNGs();

    // Allocate the full-size output up front; unmatched images stay valid=0.
    pano_camera_t *cams = (pano_camera_t *)calloc((size_t)n, sizeof(pano_camera_t));
    if (!cams) return PANO_ERR_OUT_OF_MEMORY;
    for (int i = 0; i < n; ++i) { identity9(cams[i].H); identity9(cams[i].R); cams[i].pano_group = -1; }

    try {
        // 1) Features.
        Ptr<Feature2D> finder = ORB::create(2500);
        std::vector<ImageFeatures> features(n);
        for (int i = 0; i < n; ++i) {
            Mat bgr = toBGR(images[i]);
            computeImageFeatures(finder, bgr, features[i]);
            features[i].img_idx = i;
        }

        // 2) Pairwise matching. With a caller-supplied mask, only angularly-close pairs
        //    are matched (O(n·k) instead of O(n²) for big guided-capture sets).
        std::vector<MatchesInfo> pairwise;
        UMat maskU;
        if (match_mask) {
            Mat m(n, n, CV_8U, const_cast<uint8_t *>(match_mask));
            m.copyTo(maskU);
        }
        if (affine) {
            AffineBestOf2NearestMatcher matcher(false, false, conf);
            if (match_mask) matcher(features, pairwise, maskU); else matcher(features, pairwise);
            matcher.collectGarbage();
        } else {
            BestOf2NearestMatcher matcher(false, conf);
            if (match_mask) matcher(features, pairwise, maskU); else matcher(features, pairwise);
            matcher.collectGarbage();
        }

        // 3) Keep the largest connected set of matched images = one panorama.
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
                matchPts.push_back({ m.src_img_idx, m.dst_img_idx, ps.x, ps.y, pd.x, pd.y });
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
            return PANO_OK;
        }

        // 4) Chain pairwise homographies over a BFS tree rooted at subset 0 to get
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

        // 5) Best-effort camera params (focal/R) for the spherical/cylindrical path.
        const bool camDiag = getenv("PANO_CV_DIAG") != nullptr;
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
                // Seed focal from the EXIF prior (pixels) so a handful of bad homographies
                // from repetitive texture can't send the focal estimate — and the canvas
                // scale — diverging. The bundle adjuster still refines it from here.
                if (focal_prior > 0 && !affine) {
                    for (size_t i = 0; i < cameras.size(); ++i) {
                        cameras[i].focal  = focal_prior;
                        cameras[i].aspect = 1.0;
                        cameras[i].ppx    = features[i].img_size.width  * 0.5;
                        cameras[i].ppy    = features[i].img_size.height * 0.5;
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
                bool adjusted = tryAdjust(conf);
                if (!adjusted && !affine) {
                    // Repetitive texture (grids, tiles, windows) aliases ORB matches into
                    // spurious low-confidence edges between NON-overlapping frames; those
                    // contradictory constraints make the ray solve singular (NaN) and the
                    // whole adjustment reports failure even though the adjacent-frame edges
                    // are excellent. Retry trusting only confident edges (OpenCV's ≥1.0
                    // same-panorama threshold) — but only if those edges still connect
                    // every kept frame, else the solve is under-constrained (gauge freedom
                    // per component) and could place islands arbitrarily.
                    const float strict = std::max(1.0f, conf);
                    std::vector<int> parent(k);
                    for (int i = 0; i < k; ++i) parent[i] = i;
                    std::function<int(int)> find = [&](int x) {
                        while (parent[x] != x) { parent[x] = parent[parent[x]]; x = parent[x]; }
                        return x;
                    };
                    for (const auto &m : pairwise) {
                        if (m.src_img_idx < 0 || m.dst_img_idx < 0) continue;
                        if (m.confidence > strict)
                            parent[find(m.src_img_idx)] = find(m.dst_img_idx);
                    }
                    bool connected = true;
                    for (int i = 1; i < k && connected; ++i) connected = (find(i) == find(0));
                    if (connected) adjusted = tryAdjust(strict);
                    if (camDiag) fprintf(stderr, "PANO_CV: adjuster retry at conf %.2f %s\n",
                                         strict, !connected ? "skipped (disconnected)"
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
                    // Guard a diverged solve: pull any non-finite / wildly-off focal back to
                    // the prior so one bad camera can't explode the median focal → canvas.
                    if (focal_prior > 0) {
                        for (auto &cam : cameras) {
                            if (!std::isfinite(cam.focal) ||
                                cam.focal < focal_prior * 0.25 || cam.focal > focal_prior * 4.0)
                                cam.focal = focal_prior;
                        }
                    }
                    if (!affine) {
                        std::vector<Mat> rmats;
                        for (auto &cam : cameras) rmats.push_back(cam.R.clone());
                        waveCorrect(rmats, WAVE_CORRECT_HORIZ);
                        for (size_t i = 0; i < cameras.size(); ++i) cameras[i].R = rmats[i];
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

        // 6) Emit results mapped back to original indices. R is the ABSOLUTE
        //    wave-corrected rotation (so the projection warper levels the horizon
        //    onto the equator); H is the image→reference homography (planar path).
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
            // re-detect at 4× ORB density (low-texture walls usually HAVE features,
            // just too few for the default budget) and match mask-free against the
            // whole set. Features get the final say.
            {
                std::vector<int> unplaced;
                for (int d = 0; d < n; ++d) if (!cams[d].valid) unplaced.push_back(d);
                if (!unplaced.empty()) {
                    Ptr<Feature2D> dense = ORB::create(10000);
                    for (int d : unplaced) {
                        Mat bgr = toBGR(images[d]);
                        if (bgr.empty()) continue;
                        ImageFeatures f;
                        computeImageFeatures(dense, bgr, f);
                        f.img_idx = d;
                        featuresAll[d] = f;
                    }
                    Mat mask2 = Mat::zeros(n, n, CV_8U);
                    for (int d : unplaced)
                        for (int j = 0; j < n; ++j)
                            if (j != d) { mask2.at<uint8_t>(d, j) = 1; mask2.at<uint8_t>(j, d) = 1; }
                    UMat mask2U; mask2.copyTo(mask2U);
                    std::vector<MatchesInfo> pairwise2;
                    if (affine) {
                        AffineBestOf2NearestMatcher m2(false, false, conf);
                        m2(featuresAll, pairwise2, mask2U); m2.collectGarbage();
                    } else {
                        BestOf2NearestMatcher m2(false, conf);
                        m2(featuresAll, pairwise2, mask2U); m2.collectGarbage();
                    }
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
        if (!matchPts.empty()) {
            auto *mp = (pano_match_pt_t *)malloc(sizeof(pano_match_pt_t) * matchPts.size());
            if (mp) {
                memcpy(mp, matchPts.data(), sizeof(pano_match_pt_t) * matchPts.size());
                out_result->matches = mp;
                out_result->match_count = (int32_t)matchPts.size();
            }
        }
        return PANO_OK;
    } catch (const cv::Exception &) {
        free(cams);
        return PANO_ERR_HOMOGRAPHY_FAIL;
    } catch (...) {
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
            for (int y = 0; y < h; ++y) {
                memcpy(maps[i].xmap + (size_t)y * w, xmap.ptr<float>(y), (size_t)w * sizeof(float));
                memcpy(maps[i].ymap + (size_t)y * w, ymap.ptr<float>(y), (size_t)w * sizeof(float));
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
    seedMatchingRNGs();
    try {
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

pano_status_t pano_cv_exposure_gains(const pano_image_t *images, int32_t count,
                                     const pano_camera_t *cameras,
                                     pano_projection_t projection, double scale,
                                     pano_gain_t *out_gains) {
    using namespace cv::detail;
    if (!images || !cameras || !out_gains || count <= 0 || scale <= 0) return PANO_ERR_INVALID_INPUT;
    for (int i = 0; i < count; ++i) out_gains[i] = pano_gain_t{1.f, 1.f, 1.f, 0};
    cv::ocl::setUseOpenCL(false);   // CPU-only — avoids the OpenCL cache path (no OpenCL on iOS)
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
        std::vector<UMat> warpedImgs;
        std::vector<std::pair<UMat, uchar>> warpedMasks;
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
            Mat warped, warpedMask;
            Mat full(bgr.size(), CV_8U, Scalar::all(255));
            Point corner = warper->warp(bgr, K, R, INTER_LINEAR, BORDER_REFLECT, warped);
            warper->warp(full, K, R, INTER_NEAREST, BORDER_CONSTANT, warpedMask);
            if (warped.empty()) continue;
            corners.push_back(corner);
            warpedImgs.push_back(warped.getUMat(ACCESS_READ));
            warpedMasks.push_back(std::make_pair(warpedMask.getUMat(ACCESS_READ), (uchar)255));
            origIdx.push_back(i);
        }
        if (warpedImgs.size() < 2) return PANO_OK;   // nothing to match → leave gains at 1

        Ptr<ChannelsCompensator> comp = makePtr<ChannelsCompensator>();
        comp->feed(corners, warpedImgs, warpedMasks);
        std::vector<Scalar> gains = comp->gains();
        for (size_t k = 0; k < origIdx.size() && k < gains.size(); ++k) {
            const Scalar &g = gains[k];   // BGR order
            float r = (float)g[2], gg = (float)g[1], b = (float)g[0];
            if (!std::isfinite(r) || !std::isfinite(gg) || !std::isfinite(b)) continue;
            out_gains[origIdx[k]] = pano_gain_t{r, gg, b, 1};
        }
        return PANO_OK;
    } catch (const cv::Exception &) {
        return PANO_ERR_CAMERA_PARAMS_FAIL;
    }
}

pano_status_t pano_cv_find_seams(const pano_image_t *images, int32_t count,
                                 const pano_camera_t *cameras,
                                 pano_projection_t projection, double scale,
                                 pano_seam_mask_t *out_masks) {
    using namespace cv::detail;
    if (!images || !cameras || !out_masks || count <= 0 || scale <= 0)
        return PANO_ERR_INVALID_INPUT;
    memset(out_masks, 0, sizeof(pano_seam_mask_t) * (size_t)count);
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
        std::vector<UMat> warpedF;               // CV_32FC3 for the seam finder
        std::vector<UMat> masks;                 // CV_8U, mutated in place by find()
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
            Mat warped, warpedMask;
            Mat full(bgr.size(), CV_8U, Scalar::all(255));
            Point corner = warper->warp(bgr, K, R, INTER_LINEAR, BORDER_REFLECT, warped);
            warper->warp(full, K, R, INTER_NEAREST, BORDER_CONSTANT, warpedMask);
            if (warped.empty() || warpedMask.empty()) continue;
            Mat f; warped.convertTo(f, CV_32F);
            corners.push_back(corner);
            warpedF.push_back(f.getUMat(ACCESS_READ));
            masks.push_back(warpedMask.getUMat(ACCESS_RW));
            origIdx.push_back(i);
        }
        if (origIdx.size() < 2) return PANO_OK;   // nothing to seam

        // DpSeamFinder COLOR_GRAD: routes seams around content disagreement in
        // seconds. (GraphCut COST_COLOR_GRAD was tried and cut marginally better
        // paths, but cost ~45 MINUTES on a 9-frame 1k-px seam canvas — and now
        // that local mesh warping aligns the content itself, a DP cut through
        // texture is invisible: there is nothing misaligned left to reveal it.)
        Ptr<SeamFinder> finder = makePtr<DpSeamFinder>(DpSeamFinder::COLOR_GRAD);
        finder->find(warpedF, corners, masks);

        for (size_t k = 0; k < origIdx.size(); ++k) {
            Mat m = masks[k].getMat(ACCESS_READ).clone();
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
    } catch (...) {
        pano_cv_free_seam_masks(out_masks, count);
        return PANO_ERR_CAMERA_PARAMS_FAIL;
    }
}

pano_status_t pano_cv_find_seams_remap(const pano_image_t *images, int32_t count,
                                       const pano_warp_map_t *maps,
                                       pano_seam_mask_t *out_masks) {
    using namespace cv::detail;
    if (!images || !maps || !out_masks || count <= 0) return PANO_ERR_INVALID_INPUT;
    memset(out_masks, 0, sizeof(pano_seam_mask_t) * (size_t)count);
    cv::ocl::setUseOpenCL(false);
    try {
        std::vector<Point> corners;
        std::vector<UMat> warpedF;               // CV_32FC3 for the seam finder
        std::vector<UMat> masks;                 // CV_8U, mutated in place by find()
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
            warpedF.push_back(f.getUMat(ACCESS_READ));
            masks.push_back(wmask.getUMat(ACCESS_RW));
            origIdx.push_back(i);
        }
        if (origIdx.size() < 2) return PANO_OK;   // nothing to seam

        Ptr<SeamFinder> finder = makePtr<DpSeamFinder>(DpSeamFinder::COLOR_GRAD);
        finder->find(warpedF, corners, masks);

        for (size_t k = 0; k < origIdx.size(); ++k) {
            Mat m = masks[k].getMat(ACCESS_READ).clone();
            if (m.empty()) continue;
            // Same wide pre-blur as pano_cv_find_seams (see that function's comment).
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
        }
        for (int k = 0; k < point_count; ++k) {
            int f = frame_idx[k];
            if (f < 0 || f >= camera_count) return PANO_ERR_INVALID_INPUT;
            cv::Point2f out = warper->warpPoint(cv::Point2f(pts[k * 2], pts[k * 2 + 1]), Ks[f], Rs[f]);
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
    using namespace cv::detail;
    if (!images || !cameras || !out_maps || count <= 0 || scale <= 0 || grid_w < 2 || grid_h < 2)
        return PANO_ERR_INVALID_INPUT;
    const int GW = grid_w, GH = grid_h, cells = GW * GH;
    for (int i = 0; i < count * cells * 3; ++i) out_maps[i] = 1.f;   // identity by default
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
        std::vector<UMat> warpedImgs;
        std::vector<std::pair<UMat, uchar>> warpedMasks;
        std::vector<int> origIdx;
        std::vector<Size> srcSizes;
        std::vector<Mat> Ks, Rs;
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
            Mat warped, warpedMask;
            Mat full(bgr.size(), CV_8U, Scalar::all(255));
            Point corner = warper->warp(bgr, K, R, INTER_LINEAR, BORDER_REFLECT, warped);
            warper->warp(full, K, R, INTER_NEAREST, BORDER_CONSTANT, warpedMask);
            if (warped.empty()) continue;
            corners.push_back(corner);
            warpedImgs.push_back(warped.getUMat(ACCESS_READ));
            warpedMasks.push_back(std::make_pair(warpedMask.getUMat(ACCESS_READ), (uchar)255));
            origIdx.push_back(i);
            srcSizes.push_back(bgr.size());
            Ks.push_back(K); Rs.push_back(R);
        }
        if (warpedImgs.size() < 2) return PANO_OK;

        // Per-BLOCK gains (spatially varying) → matches local tone/vignette, not just a
        // global per-frame gain. getMatGains returns one small 3-channel map per image, in
        // WARPED space; we resample it back to a SOURCE-space grid so it can be applied to
        // the source texture before warping (where the compositor already scales gains).
        Ptr<BlocksChannelsCompensator> comp = makePtr<BlocksChannelsCompensator>(32, 32, 1);
        comp->feed(corners, warpedImgs, warpedMasks);
        std::vector<Mat> gmaps;
        comp->getMatGains(gmaps);
        if (gmaps.size() != origIdx.size()) return PANO_OK;

        for (size_t k = 0; k < origIdx.size(); ++k) {
            Mat gmap = gmaps[k];                       // expected CV_32FC3 (BGR), block grid
            if (gmap.empty() || gmap.channels() != 3 || gmap.cols < 1 || gmap.rows < 1) continue;
            if (gmap.depth() != CV_32F) gmap.convertTo(gmap, CV_32F);   // .at<Vec3f> needs 32F
            const Size wsz = warpedImgs[k].size();
            const Point cn = corners[k];
            const Size ssz = srcSizes[k];
            if (wsz.width < 1 || wsz.height < 1 || ssz.width < 2 || ssz.height < 2) continue;
            float *base = out_maps + (size_t)origIdx[k] * cells * 3;
            for (int gy = 0; gy < GH; ++gy) {
                for (int gx = 0; gx < GW; ++gx) {
                    // Source grid point → warped point → block-grid coord → bilinear gain.
                    float sx = (float)gx / (GW - 1) * (ssz.width  - 1);
                    float sy = (float)gy / (GH - 1) * (ssz.height - 1);
                    Point2f wp = warper->warpPoint(Point2f(sx, sy), Ks[k], Rs[k]);
                    // warpPoint can return NaN/inf (spherical wrap/poles). Casting that to int
                    // is UB and would index out of bounds → leave this cell at identity (1.0).
                    if (!std::isfinite(wp.x) || !std::isfinite(wp.y)) continue;
                    float u = (wsz.width  > 1) ? (wp.x - cn.x) / (float)(wsz.width  - 1) * (gmap.cols - 1) : 0;
                    float v = (wsz.height > 1) ? (wp.y - cn.y) / (float)(wsz.height - 1) * (gmap.rows - 1) : 0;
                    if (!std::isfinite(u) || !std::isfinite(v)) continue;
                    u = std::min(std::max(u, 0.f), (float)(gmap.cols - 1));
                    v = std::min(std::max(v, 0.f), (float)(gmap.rows - 1));
                    int x0 = (int)u, y0 = (int)v;
                    if (x0 < 0 || y0 < 0 || x0 >= gmap.cols || y0 >= gmap.rows) continue;   // belt-and-braces
                    int x1 = std::min(x0 + 1, gmap.cols - 1), y1 = std::min(y0 + 1, gmap.rows - 1);
                    float fx = u - x0, fy = v - y0;
                    Vec3f g00 = gmap.at<Vec3f>(y0, x0), g10 = gmap.at<Vec3f>(y0, x1);
                    Vec3f g01 = gmap.at<Vec3f>(y1, x0), g11 = gmap.at<Vec3f>(y1, x1);
                    Vec3f g = g00 * ((1 - fx) * (1 - fy)) + g10 * (fx * (1 - fy))
                            + g01 * ((1 - fx) * fy)       + g11 * (fx * fy);
                    float *cell = base + ((size_t)gy * GW + gx) * 3;
                    cell[0] = std::isfinite(g[2]) ? g[2] : 1.f;   // R (gmap is BGR)
                    cell[1] = std::isfinite(g[1]) ? g[1] : 1.f;   // G
                    cell[2] = std::isfinite(g[0]) ? g[0] : 1.f;   // B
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
