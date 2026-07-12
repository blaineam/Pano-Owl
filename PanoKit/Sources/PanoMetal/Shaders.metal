//  Shaders.metal — GPU stages of the stitch pipeline.
//
//  All working textures are rgba16Float so RAW / high-bit-depth sources keep
//  their precision from ingest through blend and export. These kernels are the
//  real per-pixel workhorses; OpenCV only supplies geometry (camera params,
//  seams) — never touches pixels.

#include <metal_stdlib>
using namespace metal;

// MARK: - Projection warp

struct WarpParams {
    float3x3 K;          // intrinsics
    float3x3 R;          // rotation (camera -> pano reference)
    float    warpScale;  // pano canvas scale (median focal)
    int2     panoOrigin; // top-left of the destination tile in full-pano space
    int      projection; // 0 planar, 1 cylindrical, 2 spherical(equirect)
};

// Map a destination pano pixel to a source image direction, per projection.
static float3 panoRayForProjection(float2 panoXY, float warpScale, int projection) {
    if (projection == 2) {            // spherical / equirectangular
        float lon = panoXY.x / warpScale;
        float lat = panoXY.y / warpScale;
        return float3(sin(lon) * cos(lat), sin(lat), cos(lon) * cos(lat));
    } else if (projection == 1) {     // cylindrical
        float lon = panoXY.x / warpScale;
        float y   = panoXY.y / warpScale;
        return float3(sin(lon), y, cos(lon));
    }
    return float3(panoXY.x / warpScale, panoXY.y / warpScale, 1.0); // planar
}

kernel void warp_project(texture2d<float, access::sample> src   [[texture(0)]],
                         texture2d<float, access::write>  dst   [[texture(1)]],
                         constant WarpParams              &p     [[buffer(0)]],
                         uint2                             gid   [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;

    float2 panoXY = float2(int2(gid) + p.panoOrigin);
    float3 ray = panoRayForProjection(panoXY, p.warpScale, p.projection);

    // Rotate pano ray into the source camera frame, then project with intrinsics.
    float3 cam = transpose(p.R) * ray;
    if (cam.z <= 0.0) { dst.write(float4(0.0), gid); return; }
    float3 img = p.K * (cam / cam.z);

    constexpr sampler s(coord::pixel, address::clamp_to_zero, filter::linear);
    float2 uv = img.xy;
    if (uv.x < 0.0 || uv.y < 0.0 ||
        uv.x >= float(src.get_width()) || uv.y >= float(src.get_height())) {
        dst.write(float4(0.0), gid);
        return;
    }
    dst.write(src.sample(s, uv), gid);
}

// Zero a texture (private accumulators have undefined initial contents).
kernel void clear_rgba(texture2d<float, access::write> dst [[texture(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    dst.write(float4(0.0), gid);
}

// MARK: - Homography warp + feather accumulate (Apple-native planar stitch)

struct WarpHomoParams {
    float3x3 Hinv;        // reference(canvas) coord -> source coord
    int2     canvasOrigin; // canvas (0,0) expressed in reference coords
    int      srcW;
    int      srcH;
    float    featherMargin;   // px ramp from image edge for smooth overlap blend
    float    weightExponent;  // 1 = smooth blend; >1 = seam-like (deghosting)
};

// Warp one source image into the shared accumulator, premultiplied by a feather
// weight, and add. Dispatched once per source image (sequential → the running
// sum across overlapping images is correct without atomics). `accum` holds
// (sum(rgb*w), sum(w)); normalize_accum divides it out afterwards.
kernel void warp_accumulate_homography(texture2d<float, access::sample>     src   [[texture(0)]],
                                       texture2d<float, access::read_write> accum [[texture(1)]],
                                       constant WarpHomoParams              &p     [[buffer(0)]],
                                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= accum.get_width() || gid.y >= accum.get_height()) return;

    float3 ref = float3(float(gid.x) + float(p.canvasOrigin.x),
                        float(gid.y) + float(p.canvasOrigin.y), 1.0);
    float3 s = p.Hinv * ref;
    if (s.z == 0.0) return;
    float2 uv = s.xy / s.z;

    if (uv.x < 0.0 || uv.y < 0.0 ||
        uv.x > float(p.srcW - 1) || uv.y > float(p.srcH - 1)) return;

    // Feather: ramp 0→1 over featherMargin px in from the nearest source edge.
    float dEdge = min(min(uv.x, float(p.srcW - 1) - uv.x),
                      min(uv.y, float(p.srcH - 1) - uv.y));
    float w = clamp(dEdge / max(p.featherMargin, 1.0), 0.0, 1.0);
    w = pow(w, max(p.weightExponent, 1.0));   // >1 → seam-like (deghosting)
    if (w <= 0.0) return;

    constexpr sampler smp(coord::pixel, address::clamp_to_edge, filter::linear);
    float4 c = src.sample(smp, uv);

    float4 a = accum.read(gid);
    accum.write(a + float4(c.rgb * w, w), gid);
}

// Resolve the weighted accumulator to a straight-alpha image. Alpha marks valid
// (covered) canvas pixels so the exporter can auto-crop to them.
kernel void normalize_accum(texture2d<float, access::read>  accum [[texture(0)]],
                            texture2d<float, access::write> dst   [[texture(1)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float4 a = accum.read(gid);
    // Confidence floor: pixels whose total weight is the feather's last ~1% are noise —
    // dividing them out amplified a stray 1-px ring just outside the real content edge.
    if (a.a > 0.01) {
        dst.write(float4(a.rgb / a.a, 1.0), gid);
    } else {
        dst.write(float4(0.0, 0.0, 0.0, 0.0), gid);
    }
}

// Resolve a weighted accumulator whose weights are legitimately tiny. The HDR
// fuse weights are quality PRODUCTS (well-exposedness × contrast × saturation,
// each ≪ 1) — interior pixels sum to ~1e-3, far below normalize_accum's 0.01
// feather-noise floor, which zeroed them to black (the "fused image comes out
// dark" bug). The weighted average is scale-invariant, so no floor is needed
// here; any positive total weight is a real, fully-covered pixel.
kernel void normalize_fuse(texture2d<float, access::read>  accum [[texture(0)]],
                           texture2d<float, access::write> dst   [[texture(1)]],
                           uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float4 a = accum.read(gid);
    if (a.a > 0.0) {
        dst.write(float4(a.rgb / a.a, 1.0), gid);
    } else {
        dst.write(float4(0.0, 0.0, 0.0, 0.0), gid);
    }
}

// MARK: - HDR exposure fusion (Mertens-style, single scale)

struct FuseParams { int2 offset; };   // per-image alignment shift (pixels)

// Accumulate one exposure into the fusion result, weighted by well-exposedness ×
// local contrast × saturation (the Mertens quality measures). Dispatched once per
// bracket; normalize_fuse resolves the weighted sum afterwards (floorless — the
// quality-product weights are far smaller than blend feather weights).
kernel void exposure_fuse_accumulate(texture2d<float, access::read>       src   [[texture(0)]],
                                     texture2d<float, access::read_write> accum [[texture(1)]],
                                     constant FuseParams                  &p     [[buffer(0)]],
                                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= accum.get_width() || gid.y >= accum.get_height()) return;
    int sx = int(gid.x) + p.offset.x, sy = int(gid.y) + p.offset.y;
    if (sx < 0 || sy < 0 || sx >= int(src.get_width()) || sy >= int(src.get_height())) return;
    uint2 s = uint2(uint(sx), uint(sy));

    float3 c = src.read(s).rgb;
    float luma = dot(c, float3(0.299, 0.587, 0.114));

    // well-exposedness: gaussian around mid-grey
    float we = exp(-((luma - 0.5) * (luma - 0.5)) / (2.0 * 0.04));
    // local contrast: |laplacian| of luma
    float lc = 0.0;
    if (sx > 0 && sy > 0 && sx < int(src.get_width()) - 1 && sy < int(src.get_height()) - 1) {
        float l =
            dot(src.read(uint2(s.x - 1, s.y)).rgb, float3(0.299, 0.587, 0.114)) +
            dot(src.read(uint2(s.x + 1, s.y)).rgb, float3(0.299, 0.587, 0.114)) +
            dot(src.read(uint2(s.x, s.y - 1)).rgb, float3(0.299, 0.587, 0.114)) +
            dot(src.read(uint2(s.x, s.y + 1)).rgb, float3(0.299, 0.587, 0.114)) - 4.0 * luma;
        lc = abs(l);
    }
    // saturation: stddev of channels
    float mean = (c.r + c.g + c.b) / 3.0;
    float sat = sqrt(((c.r - mean) * (c.r - mean) + (c.g - mean) * (c.g - mean) + (c.b - mean) * (c.b - mean)) / 3.0);

    float w = (we) * (lc + 0.02) * (sat + 0.1);
    float4 a = accum.read(gid);
    accum.write(a + float4(c * w, w), gid);
}

// MARK: - Out-of-core tiled compositing

// Add a premultiplied footprint crop (rgb*w, w) into a tile accumulator at the
// given offset. Used to compose per-source warped footprints into one output
// tile without ever holding the whole canvas in memory.
kernel void add_premult_crop(texture2d<float, access::read>       crop  [[texture(0)]],
                             texture2d<float, access::read_write> accum [[texture(1)]],
                             constant int2                        &dstOrigin [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= crop.get_width() || gid.y >= crop.get_height()) return;
    int dx = dstOrigin.x + int(gid.x);
    int dy = dstOrigin.y + int(gid.y);
    if (dx < 0 || dy < 0 || dx >= int(accum.get_width()) || dy >= int(accum.get_height())) return;
    uint2 d = uint2(uint(dx), uint(dy));
    accum.write(accum.read(d) + crop.read(gid), d);
}

// MARK: - Projection warp via precomputed maps (equirectangular / cylindrical)

struct WarpMapParams {
    int2  tileOrigin;    // tile top-left in canvas coords
    int   tileW, tileH;
    int   srcW, srcH;
    float featherMargin;
    float weightExponent;   // 1 = smooth blend; >1 = seam-like (deghosting)
};

// Resample one source image into the canvas using OpenCV-computed source-coord
// maps (xmap/ymap give, per pano pixel, where to sample the source). Feathered
// premultiplied accumulate — identical blend math to the homography path, but
// the geometry comes from a true projection warper. Dispatched per image over
// the tile grid (tileW × tileH).
kernel void warp_maps_accumulate(texture2d<float, access::sample>     src   [[texture(0)]],
                                 texture2d<float, access::read>       xmap  [[texture(1)]],
                                 texture2d<float, access::read>       ymap  [[texture(2)]],
                                 texture2d<float, access::read_write> accum [[texture(3)]],
                                 constant WarpMapParams               &p     [[buffer(0)]],
                                 uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= uint(p.tileW) || gid.y >= uint(p.tileH)) return;
    int cx = p.tileOrigin.x + int(gid.x);
    int cy = p.tileOrigin.y + int(gid.y);
    if (cx < 0 || cy < 0 || cx >= int(accum.get_width()) || cy >= int(accum.get_height())) return;

    float sx = xmap.read(gid).r;
    float sy = ymap.read(gid).r;
    if (sx < 0.0 || sy < 0.0 || sx > float(p.srcW - 1) || sy > float(p.srcH - 1)) return;

    float dEdge = min(min(sx, float(p.srcW - 1) - sx), min(sy, float(p.srcH - 1) - sy));
    float w = clamp(dEdge / max(p.featherMargin, 1.0), 0.0, 1.0);
    w = pow(w, max(p.weightExponent, 1.0));   // >1 → seam-like (deghosting)
    if (w <= 0.0) return;

    constexpr sampler smp(coord::pixel, address::clamp_to_edge, filter::linear);
    float4 c = src.sample(smp, float2(sx, sy));

    uint2 acc = uint2(uint(cx), uint(cy));
    float4 a = accum.read(acc);
    accum.write(a + float4(c.rgb * w, w), acc);
}

// MARK: - Two-band (multi-band-style) blending

// Warp a source into a per-source TILE buffer as straight (rgb, featherWeight) —
// not premultiplied, not accumulated — so its low/high frequency bands can be split.
kernel void warp_color_homography(texture2d<float, access::sample> src [[texture(0)]],
                                  texture2d<float, access::write>  dst [[texture(1)]],
                                  constant WarpHomoParams          &p   [[buffer(0)]],
                                  uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float3 ref = float3(float(gid.x) + float(p.canvasOrigin.x), float(gid.y) + float(p.canvasOrigin.y), 1.0);
    float3 s = p.Hinv * ref;
    float2 uv = s.xy / s.z;
    if (s.z == 0.0 || uv.x < 0.0 || uv.y < 0.0 || uv.x > float(p.srcW - 1) || uv.y > float(p.srcH - 1)) { dst.write(float4(0), gid); return; }
    float dEdge = min(min(uv.x, float(p.srcW - 1) - uv.x), min(uv.y, float(p.srcH - 1) - uv.y));
    // Centrality ramp (0 at the frame edge → 1 at the centre), NOT a saturating edge
    // feather. A saturating feather sits at 1.0 across the whole overlap interior, so
    // deghost's winner-take-all ties everywhere and the low band blends 50/50 → ghost.
    // A monotone centrality weight gives every overlap pixel a clear winner (clean seam).
    float w = clamp(dEdge / max(0.5 * float(min(p.srcW, p.srcH)), 1.0), 0.0, 1.0);
    constexpr sampler smp(coord::pixel, address::clamp_to_edge, filter::linear);
    dst.write(float4(src.sample(smp, uv).rgb, w), gid);
}

kernel void warp_color_maps(texture2d<float, access::sample> src  [[texture(0)]],
                            texture2d<float, access::read>   xmap [[texture(1)]],
                            texture2d<float, access::read>   ymap [[texture(2)]],
                            texture2d<float, access::write>  dst  [[texture(3)]],
                            constant WarpMapParams           &p    [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float sx = xmap.read(gid).r, sy = ymap.read(gid).r;
    if (sx < 0.0 || sy < 0.0 || sx > float(p.srcW - 1) || sy > float(p.srcH - 1)) { dst.write(float4(0), gid); return; }
    float dEdge = min(min(sx, float(p.srcW - 1) - sx), min(sy, float(p.srcH - 1) - sy));
    // Centrality ramp (0 at edge → 1 at centre), not a saturating feather — see
    // warp_color_homography: a flat-1.0 interior makes deghost's winner-take-all tie.
    float w = clamp(dEdge / max(0.5 * float(min(p.srcW, p.srcH)), 1.0), 0.0, 1.0);
    constexpr sampler smp(coord::pixel, address::clamp_to_edge, filter::linear);
    dst.write(float4(src.sample(smp, float2(sx, sy)).rgb, w), gid);
}

// Content-aware seam ownership parameters for band_accumulate_deghost. `seam` is a
// frame's pre-blurred ownership mask at seam-canvas scale; region pixel → mask px via
// px·ratio + offset (all canvases of the same cameras differ by a pure scale ratio).
// ratio <= 0 ⇒ no seam data for this frame (ownership treated as 1 everywhere).
struct SeamParams {
    float2 offset;
    float  ratio;
    float  _pad;
};

// Multiply a source texture's RGB in place by a per-channel exposure/white-balance gain
// (from OpenCV's ChannelsCompensator) so frames match across seams before warping.
kernel void scale_rgb(texture2d<float, access::read_write> tex [[texture(0)]],
                      constant float3                       &gain [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= tex.get_width() || gid.y >= tex.get_height()) return;
    float4 c = tex.read(gid);
    tex.write(float4(clamp(c.rgb * gain, 0.0, 1.0), c.a), gid);
}

// Like scale_rgb but the gain varies spatially: sample a small per-source gain map
// (BlocksChannelsCompensator, source space) bilinearly. Matches local tone/vignette so a
// single-source blend shows no seam.
kernel void scale_rgb_map(texture2d<float, access::read_write> tex     [[texture(0)]],
                          texture2d<float, access::sample>     gainMap [[texture(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= tex.get_width() || gid.y >= tex.get_height()) return;
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5) / float2(tex.get_width(), tex.get_height());
    float3 gain = gainMap.sample(smp, uv).rgb;
    float4 c = tex.read(gid);
    tex.write(float4(clamp(c.rgb * gain, 0.0, 1.0), c.a), gid);
}

struct BandParams { int factor; float exponent; };

// Box-downsample the color (rgb in .rgb) by `factor` → the low-frequency band.
kernel void downsample_box(texture2d<float, access::read>  src [[texture(0)]],
                           texture2d<float, access::write> dst [[texture(1)]],
                           constant BandParams             &p   [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    int f = max(p.factor, 1);
    float3 sum = 0; float n = 0;
    for (int dy = 0; dy < f; ++dy) for (int dx = 0; dx < f; ++dx) {
        uint sx = gid.x * uint(f) + uint(dx), sy = gid.y * uint(f) + uint(dy);
        if (sx < src.get_width() && sy < src.get_height()) { sum += src.read(uint2(sx, sy)).rgb; n += 1; }
    }
    dst.write(float4(n > 0 ? sum / n : float3(0), 1), gid);
}

// Split each source into low (smooth, wide feather) + high (sharp, narrow feather)
// bands and accumulate. low = bilinear-upsampled `lowSmall`; high = color − low.
kernel void band_accumulate(texture2d<float, access::read>       color    [[texture(0)]],
                            texture2d<float, access::sample>     lowSmall [[texture(1)]],
                            texture2d<float, access::read_write> lowAcc   [[texture(2)]],
                            texture2d<float, access::read_write> highAcc  [[texture(3)]],
                            constant BandParams                  &p        [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= color.get_width() || gid.y >= color.get_height()) return;
    float4 c = color.read(gid);
    float w = c.a;
    if (w <= 0.0) return;
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5) / float2(color.get_width(), color.get_height());
    float3 low = lowSmall.sample(smp, uv).rgb;
    float3 high = c.rgb - low;
    float wHigh = pow(w, max(p.exponent, 1.0));   // sharp band ⇒ little cross-blur
    lowAcc.write(lowAcc.read(gid) + float4(low * w, w), gid);
    highAcc.write(highAcc.read(gid) + float4(high * wHigh, wHigh), gid);
}

// Deghosting accumulate: the low band still blends smoothly (exposure/color), but the
// high-frequency band is WINNER-TAKE-ALL — only the single frame with the greatest
// coverage weight at this pixel contributes detail. A moving object (grass, person)
// that sits in a minority of frames is therefore never duplicated. `highBest` stores
// (winning high-detail rgb, winning weight in .a).
kernel void band_accumulate_deghost(texture2d<float, access::read>       color    [[texture(0)]],
                                    texture2d<float, access::sample>     lowSmall [[texture(1)]],
                                    texture2d<float, access::read_write> lowAcc   [[texture(2)]],
                                    texture2d<float, access::read_write> highBest [[texture(3)]],
                                    texture2d<float, access::read_write> lowBest  [[texture(4)]],
                                    texture2d<float, access::sample>     seam     [[texture(5)]],
                                    constant BandParams                  &p        [[buffer(0)]],
                                    constant SeamParams                  &sp       [[buffer(1)]],
                                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= color.get_width() || gid.y >= color.get_height()) return;
    float4 c = color.read(gid);
    float w = c.a;
    if (w <= 0.0) return;
    // Seam ownership splits by band: the DETAIL winner switches crisply at the
    // ownership crossing (single-source content, no doubling), while the LOW
    // band uses a soft square-root curve over the wide pre-blurred gradient so
    // exposure/colour cross-fade broadly across the seam — a narrow shared
    // treatment left visible tone steps along seam paths.
    float own = 1.0;
    if (sp.ratio > 0.0) {
        constexpr sampler ssmp(coord::pixel, address::clamp_to_edge, filter::linear);
        own = seam.sample(ssmp, float2(gid) * sp.ratio + sp.offset).r;
    }
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5) / float2(color.get_width(), color.get_height());
    float3 low = lowSmall.sample(smp, uv).rgb;
    float3 high = c.rgb - low;
    // HIGH (detail) band: single winner → sharp edges never doubled (no detail ghost).
    // LOW (smooth colour) band: blended with a STEEP centrality weight, so it's single-
    // source across the interior but feathers over a thin band right at the seam. Spatial
    // gain already matches tone, so that thin feather only has to smooth a small residual
    // step into an invisible gradient — too narrow to make near-object parallax ghost.
    // UNfloored steep weight. (A max(…, 1e-4) floor here once fixed rgba16Float
    // underflow but flattened every w<0.32 region to an even blend — misaligned
    // near-content then rendered as double exposure. Instead the winner's own
    // low band is recorded below, and the resolve falls back to it wherever the
    // collapsed sum drops out of half-float's trustworthy range.)
    // Low band: own² concentrates the cross-fade to a tight band around the seam.
    // A wide soft fade (tried: sqrt over a 4x blur) blends hugely-misaligned close
    // content at partial opacity — a translucent chair floating over the table.
    // Tone continuity across the narrow fade is the gain compensator's job.
    float ownSq = max(own * own, 1e-3);
    float wl = pow(w, 8.0) * ownSq;
    float wSel = w * own;                                     // detail: crisp seam switch
    lowAcc.write(lowAcc.read(gid) + float4(low * wl, wl), gid);
    float4 best = highBest.read(gid);
    if (wSel > best.a) {                                     // single winner: detail + its low
        highBest.write(float4(high, wSel), gid);
        lowBest.write(float4(low, 1.0), gid);
    }
}

// Resolve for the deghost path: low is the normalized blend, high is the winner's
// detail used directly (already single-source, not a weighted sum).
kernel void band_resolve_deghost(texture2d<float, access::read>  lowAcc   [[texture(0)]],
                                 texture2d<float, access::read>  highBest [[texture(1)]],
                                 texture2d<float, access::write> dst      [[texture(2)]],
                                 texture2d<float, access::read>  lowBest  [[texture(3)]],
                                 uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float4 lo = lowAcc.read(gid), hi = highBest.read(gid);
    // Gate on the winner's RAW coverage weight (highBest.a): the border halo ring
    // lives in the sub-1% bilinear tail, while genuine content margins carry real
    // weight. (Gating on the pow(w,8)-collapsed low sum black-holed every area
    // covered only below w≈0.56 — huge warped-border-shaped cuts.)
    if (hi.a > 0.01) {
        float3 lowWin = lowBest.read(gid).rgb;
        float3 low = lowWin;
        if (lo.a > 6.5e-5) {   // collapsed sum trustworthy (winner w ≳ 0.30)
            // Content-adaptive low band: the gap between the blended low and the
            // winner's own low IS the local disagreement. Where frames agree
            // (walls — only gain residual, 1–3%), blend for seamless tone; where
            // they diverge (misaligned close objects), take the winner outright —
            // a translucent ghost at ANY mix ratio is worse than a tone step.
            float3 lowBlend = lo.rgb / lo.a;
            float t = smoothstep(0.02, 0.10, length(lowBlend - lowWin));
            low = mix(lowBlend, lowWin, t);
        }
        dst.write(float4(low + hi.rgb, 1.0), gid);
    } else {
        dst.write(float4(0), gid);
    }
}

// Recombine the two normalized bands into a straight-alpha output.
kernel void band_resolve(texture2d<float, access::read>  lowAcc  [[texture(0)]],
                         texture2d<float, access::read>  highAcc [[texture(1)]],
                         texture2d<float, access::write> dst     [[texture(2)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float4 lo = lowAcc.read(gid), hi = highAcc.read(gid);
    // Same confidence floor as normalize_accum (kills the amplified border ring).
    if (lo.a > 0.01) {
        float3 low = lo.rgb / lo.a;
        float3 high = hi.a > 0.01 ? hi.rgb / hi.a : float3(0);
        dst.write(float4(low + high, 1.0), gid);
    } else {
        dst.write(float4(0), gid);
    }
}

// MARK: - Multi-band blend helpers (Laplacian pyramid)

kernel void gaussian_blur_h(texture2d<float, access::sample> src [[texture(0)]],
                            texture2d<float, access::write>  dst [[texture(1)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);
    const float w[5] = {0.0625, 0.25, 0.375, 0.25, 0.0625};
    float4 acc = 0.0;
    for (int i = -2; i <= 2; ++i) {
        acc += w[i + 2] * src.sample(s, float2(gid) + float2(float(i), 0.0));
    }
    dst.write(acc, gid);
}

kernel void gaussian_blur_v(texture2d<float, access::sample> src [[texture(0)]],
                            texture2d<float, access::write>  dst [[texture(1)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);
    const float w[5] = {0.0625, 0.25, 0.375, 0.25, 0.0625};
    float4 acc = 0.0;
    for (int i = -2; i <= 2; ++i) {
        acc += w[i + 2] * src.sample(s, float2(gid) + float2(0.0, float(i)));
    }
    dst.write(acc, gid);
}

// Weighted accumulate of a band into the output canvas using a seam/feather mask.
kernel void blend_accumulate(texture2d<float, access::read>       band  [[texture(0)]],
                             texture2d<float, access::read>       mask  [[texture(1)]],
                             texture2d<float, access::read_write>  accum [[texture(2)]],
                             uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= accum.get_width() || gid.y >= accum.get_height()) return;
    float  w = mask.read(gid).r;
    float4 c = band.read(gid);
    float4 a = accum.read(gid);
    accum.write(a + float4(c.rgb * w, w), gid);
}

// MARK: - Blur / sharpness scoring (variance of Laplacian)

kernel void laplacian_response(texture2d<float, access::read> src [[texture(0)]],
                               device atomic_float           *sumSq [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
    uint w = src.get_width(), h = src.get_height();
    if (gid.x == 0 || gid.y == 0 || gid.x >= w - 1 || gid.y >= h - 1) return;
    float c = dot(src.read(gid).rgb, float3(0.299, 0.587, 0.114));
    float l =
        dot(src.read(uint2(gid.x - 1, gid.y)).rgb, float3(0.299, 0.587, 0.114)) +
        dot(src.read(uint2(gid.x + 1, gid.y)).rgb, float3(0.299, 0.587, 0.114)) +
        dot(src.read(uint2(gid.x, gid.y - 1)).rgb, float3(0.299, 0.587, 0.114)) +
        dot(src.read(uint2(gid.x, gid.y + 1)).rgb, float3(0.299, 0.587, 0.114)) -
        4.0 * c;
    atomic_fetch_add_explicit(sumSq, l * l, memory_order_relaxed);
}
