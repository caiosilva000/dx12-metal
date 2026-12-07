// d3d12mtl: DXM-SR, the pass after MetalFX's temporal upscale.
// SPDX-License-Identifier: LGPL-2.1-or-later
//
// v4 (dxm_clean_sr_v4): gated detail gain on mid-contrast texture + VSM stipple denoise + hard halo clamp, in mu-law
// luma v = log2(150 * Y + 1) * 0.0813755. v5 (dxm_clean_sr_v5, default): v4 plus a learned sep8 luma CNN residual.

namespace {

struct DxmCnnParams {
  float strength; // v5 residual strength (D3D12MTL_MFX_NN, default 1)
  float crisp;    // gated detail gain on mid-contrast texture (D3D12MTL_MFX_CRISP, default 0.5)
  uint32_t pad[2]; // pad[0]: colour encoding (0 linear, 1 sRGB, 2 ST.2084 PQ); pad[1]: 1 = high-upscale (>=2x) stipple boost
};
static_assert(sizeof(DxmCnnParams) == 16, "DxmCnnParams ABI");

struct DxmReactiveParams {
  float scale;
  float cutoff;
  float binary_val;
  uint32_t flags;
};
static_assert(sizeof(DxmReactiveParams) == 16, "DxmReactiveParams ABI");

// DXM-SR v5 luma CNN (sep8: 3x3 1->8, 2x [dw3x3 + pw 8x8], 1x1 8->1), DxmV5W layout, fp16 bits.
// Trained with MLX on E33 MetalFX-vs-native pairs with render noise (tools/sr/train5.py); regenerate with
// tools/sr/gen_v5_weights.py.
#include "metalfx_v5_weights.inc"

NSString *const kDxmFastCnnSource = @R"(
#include <metal_stdlib>
using namespace metal;

struct DxmCnnParams {
  float strength;
  float crisp;
  uint pad[2];
};

static constexpr constant float kLogScale = 0.0813755f;
static constexpr constant float kInvLogScale = 12.288711f;

static inline half4 lrelu4(half4 z) {
  return select(z * 0.125h, z, z >= 0.0h);
}

// RG11B10Float max finite is 65024 (R/G) and 64512 (10-bit B); bright SSR/specular peaks above that arrive as +Inf.
// Map NaN/-Inf/<0 -> 0 while clamping +Inf -> 64000 so highlights stay bright instead of 0*Inf = NaN -> black rings.
static inline float3 sanitize_hdr3(float3 c) {
  return select(float3(0.0f), min(c, float3(64000.0f)), c >= float3(0.0f));
}

static inline float3 decode_color_f(float3 rgb, uint enc) {
  rgb = sanitize_hdr3(rgb);
  if (enc == 1u) {
    rgb = clamp(rgb, 0.0f, 1.0f);
    return select(pow((rgb + 0.055f) * (1.0f / 1.055f), float3(2.4f)), rgb * (1.0f / 12.92f), rgb <= 0.04045f);
  }
  if (enc == 2u) {
    float3 p = pow(clamp(rgb, 0.0f, 1.0f), float3(32.0f / 2523.0f));
    return pow(max(p - 3424.0f / 4096.0f, 0.0f) / max(2413.0f / 128.0f - (2392.0f / 128.0f) * p, 1e-7f),
               float3(16384.0f / 2610.0f)) * (10000.0f / 203.0f);
  }
  return rgb;
}

static inline float3 encode_color_f(float3 rgb, uint enc) {
  rgb = sanitize_hdr3(rgb);
  if (enc == 1u) {
    rgb = clamp(rgb, 0.0f, 1.0f);
    return select(1.055f * pow(rgb, float3(1.0f / 2.4f)) - 0.055f, 12.92f * rgb, rgb <= 0.0031308f);
  }
  if (enc == 2u) {
    float3 y = clamp(rgb * (203.0f / 10000.0f), 0.0f, 1.0f);
    float3 p = pow(y, float3(2610.0f / 16384.0f));
    return pow((3424.0f / 4096.0f + (2413.0f / 128.0f) * p) / (1.0f + (2392.0f / 128.0f) * p), float3(2523.0f / 32.0f));
  }
  return rgb;
}

static inline float rgb_to_mulaw_lin(float3 rgb) {
  rgb = sanitize_hdr3(rgb);
  float yl = 0.25f * rgb.r + 0.5f * rgb.g + 0.25f * rgb.b;
  return fast::log2(150.0f * yl + 1.0f) * kLogScale;
}

static inline float rgb_to_mulaw_enc(float3 rgb, uint enc) {
  rgb = decode_color_f(rgb, enc);
  float yl = 0.25f * rgb.r + 0.5f * rgb.g + 0.25f * rgb.b;
  return fast::log2(150.0f * yl + 1.0f) * kLogScale;
}

// How far past the local 3x3 min/max (mu-law luma) a sharpened value may go. Half the range at low contrast,
// a smaller share at high contrast where overshoot shows as a bright or dark halo (idea from MAKO's scaler).
static inline float halo_env(float rng) {
  return min(0.5f * rng, 0.02f + 0.25f * rng);
}

template <bool SpatialEnc>
static inline half4 apply_clean_landing_t(texture2d<half, access::sample> src,
                                          threadgroup const half *y_tile,
                                          threadgroup const half *y_tent,
                                          uint2 tid2,
                                          uint2 gid2,
                                          float dv_cnn,
                                          constant DxmCnnParams &P) {
  const uint enc = SpatialEnc ? P.pad[0] : 0u;
  const bool hi_scale = P.pad[1] != 0u;
  uint iy = tid2.y + 3u, ix = tid2.x + 3u;
  uint ty = tid2.y + 2u, tx = tid2.x + 2u;
  uint row = (iy - 1u) * 22u + (ix - 1u);
  half y_ul = y_tile[row + 0u],  y_u = y_tile[row + 1u],  y_ur = y_tile[row + 2u];
  half y_l  = y_tile[row + 22u], yc  = y_tile[row + 23u], y_r  = y_tile[row + 24u];
  half y_dl = y_tile[row + 44u], y_d = y_tile[row + 45u], y_dr = y_tile[row + 46u];
  half mn_nb = min(min(min(y_ul, y_u), min(y_ur, y_l)), min(min(y_r, y_dl), min(y_d, y_dr)));
  half mx_nb = max(max(max(y_ul, y_u), max(y_ur, y_l)), max(max(y_r, y_dl), max(y_d, y_dr)));
  half mn = min(mn_nb, yc);
  half mx = max(mx_nb, yc);
  float rng = (float)mx - (float)mn;

  // 1) 4-Axis Coherent Line / Grass-Blade Guard
  half span = max(yc - mn, mx - yc);
  bool is_line = false;
  if (span > 0.006h) {
    half thr_hi = mn + 0.45h * (yc - mn);
    half thr_lo = mx - 0.45h * (mx - yc);
    bool bright_l = ((yc - mn) > (mx - yc)) &&
                    ((min(y_l, y_r) >= thr_hi) || (min(y_u, y_d) >= thr_hi) ||
                     (min(y_ul, y_dr) >= thr_hi) || (min(y_ur, y_dl) >= thr_hi));
    bool dark_l   = ((mx - yc) >= (yc - mn)) &&
                    ((max(y_l, y_r) <= thr_lo) || (max(y_u, y_d) <= thr_lo) ||
                     (max(y_ul, y_dr) <= thr_lo) || (max(y_ur, y_dl) <= thr_lo));
    is_line = bright_l || dark_l;
  }

  // 2) Directional Gradient Coherence
  uint tc = ty * 20u + tx;
  float yt = (float)y_tent[tc];
  float gx_1 = (float)y_tent[tc + 1u]  - (float)y_tent[tc - 1u];
  float gy_1 = (float)y_tent[tc + 20u] - (float)y_tent[tc - 20u];
  float gx_2 = 0.5f * ((float)y_tent[tc + 2u]  - (float)y_tent[tc - 2u]);
  float gy_2 = 0.5f * ((float)y_tent[tc + 40u] - (float)y_tent[tc - 40u]);
  float gx_w = 0.55f * gx_1 + 0.45f * gx_2;
  float gy_w = 0.55f * gy_1 + 0.45f * gy_2;
  float g2 = gx_w * gx_w + gy_w * gy_w;
  float gmag = fast::sqrt(g2);

  float coh = clamp(gmag / (0.40f * rng + 1e-4f), 0.0f, 1.0f);

  // 3) Targeted Stochastic Shadow Stipple Denoiser vs Crisp Foliage Preservation:
  // Dissolve incoherent VSM shadow stipple & isolated 1-px salt-and-pepper noise without
  // blurring coherent sunlit grass, foliage, hair, or fine surface textures.
  float hf_dev = abs((float)yc - yt);
  float shadow_hi = hi_scale ? 0.52f : 0.46f;
  float shadow_zone = 1.0f - smoothstep(0.24f, shadow_hi, yt);
  float outlier_zone = 1.0f - smoothstep(0.55f, 0.75f, yt); // never treat bright HDR specular peaks as shadow stipple
  float incoh = (1.0f - smoothstep(0.16f, 0.44f, coh)) * (is_line ? 0.0f : 1.0f);
  float is_outlier = (((yc > mx_nb || yc < mn_nb) && !is_line) ? 1.0f : 0.0f) * outlier_zone;
  float stipple = clamp(shadow_zone * incoh * smoothstep(0.008f, hi_scale ? 0.042f : 0.050f, hf_dev) + 0.65f * is_outlier * incoh, 0.0f, 1.0f);

  float sil_damp = smoothstep(0.14f, 0.30f, rng) * smoothstep(0.60f, 0.86f, coh);

  float foliage_crisp = (1.0f - stipple) * (1.0f - sil_damp) *
                        smoothstep(0.012f, 0.060f, rng) * (1.0f - smoothstep(0.22f, 0.36f, rng));
  float dy_v4 = P.crisp * foliage_crisp * ((float)yc - yt);

  half4 rgba = src.read(gid2);
  float3 rgb_base = SpatialEnc ? decode_color_f(float3(rgba.rgb), enc) : sanitize_hdr3(float3(rgba.rgb));
  float yc_clean = is_outlier > 0.5f ? mix((float)yc, clamp((float)yc, (float)mn_nb, (float)mx_nb), 0.75f * incoh * is_outlier) : (float)yc;
  float v_base = mix(yc_clean, yt, 0.78f * stipple);

  if (stipple > 0.08f && g2 <= 1e-3f) {
    // Integer 3x3 tent average in linear RGB instead of hardware filter::linear (hardware bilinear on an +Inf
    // RG11B10Float neighbour produces 0*Inf = NaN inside the texture unit before shader clamping).
    const int w = (int)src.get_width(), h = (int)src.get_height();
    float3 c_acc = float3(0.0f);
    for (int dy = -1; dy <= 1; dy++) {
      int sy = clamp((int)gid2.y + dy, 0, h - 1);
      float wy = (dy == 0) ? 0.5f : 0.25f;
      for (int dx = -1; dx <= 1; dx++) {
        int sx = clamp((int)gid2.x + dx, 0, w - 1);
        float wxy = wy * ((dx == 0) ? 0.5f : 0.25f);
        float3 sc = float3(src.read(uint2(sx, sy)).rgb);
        c_acc += wxy * (SpatialEnc ? decode_color_f(sc, enc) : sanitize_hdr3(sc));
      }
    }
    rgb_base = mix(rgb_base, c_acc, 0.65f * stipple);
  }

  // Single-pass fused v4 + v5 halo clamp & exp2 reconstruction (eliminates duplicate log2/3x3/exp2).
  float e = halo_env(rng);
  float lo = (float)mn - e, hi = (float)mx + e;
  float v_new = max(0.0f, clamp(v_base + dy_v4, lo, hi));
  if (dv_cnn != 0.0f) v_new = max(0.0f, clamp(v_new + dv_cnn, lo, hi));
  float yl_new = (fast::exp2(v_new * kInvLogScale) - 1.0f) * (1.0f / 150.0f);

  float yl_old = 0.25f * rgb_base.r + 0.5f * rgb_base.g + 0.25f * rgb_base.b;
  float ratio = (yl_old > 1e-5f) ? (yl_new / yl_old) : 1.0f;
  float3 rgb_out = SpatialEnc ? encode_color_f(rgb_base * ratio, enc) : clamp(rgb_base * ratio, 0.0f, 64000.0f);
  return half4((half)rgb_out.r, (half)rgb_out.g, (half)rgb_out.b, rgba.a);
}
// DXM-SR v4: the landing alone, no CNN residual (D3D12MTL_MFX_NN=0).
kernel void dxm_clean_sr_v4(texture2d<half, access::sample> src [[texture(0)]],
                            texture2d<half, access::write>  dst [[texture(1)]],
                            constant DxmCnnParams &P            [[buffer(1)]],
                            uint2 tid2 [[thread_position_in_threadgroup]],
                            uint2 gid2 [[thread_position_in_grid]],
                            uint2 tg2  [[threadgroup_position_in_grid]]) {
  threadgroup half y_tile[22 * 22];
  threadgroup half y_tent[20 * 20];

  const int w = (int)src.get_width();
  const int h = (int)src.get_height();
  const int base_x = (int)(tg2.x * 16u) - 3;
  const int base_y = (int)(tg2.y * 16u) - 3;
  const uint flat = tid2.y * 16u + tid2.x;

  for (uint idx = flat; idx < 484u; idx += 256u) {
    int ly = (int)(idx / 22u), lx = (int)(idx % 22u);
    int gx = clamp(base_x + lx, 0, w - 1);
    int gy = clamp(base_y + ly, 0, h - 1);
    y_tile[idx] = (half)rgb_to_mulaw_lin(float3(src.read(uint2(gx, gy)).rgb));
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);

  for (uint idx = flat; idx < 400u; idx += 256u) {
    uint ty = idx / 20u, tx = idx % 20u;
    uint r = ty * 22u + tx;
    half r0 = y_tile[r + 0u]  + 2.0h * y_tile[r + 1u]  + y_tile[r + 2u];
    half r1 = y_tile[r + 22u] + 2.0h * y_tile[r + 23u] + y_tile[r + 24u];
    half r2 = y_tile[r + 44u] + 2.0h * y_tile[r + 45u] + y_tile[r + 46u];
    y_tent[idx] = (r0 + 2.0h * r1 + r2) * 0.0625h;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);

  if ((int)gid2.x >= w || (int)gid2.y >= h) return;
  dst.write(apply_clean_landing_t<false>(src, y_tile, y_tent, tid2, gid2, 0.0f, P), gid2);
}

kernel void dxm_clean_sr_v4_spatial(texture2d<half, access::sample> src [[texture(0)]],
                                    texture2d<half, access::write>  dst [[texture(1)]],
                                    constant DxmCnnParams &P            [[buffer(1)]],
                                    uint2 tid2 [[thread_position_in_threadgroup]],
                                    uint2 gid2 [[thread_position_in_grid]],
                                    uint2 tg2  [[threadgroup_position_in_grid]]) {
  threadgroup half y_tile[22 * 22];
  threadgroup half y_tent[20 * 20];
  const int w = (int)src.get_width(), h = (int)src.get_height();
  const int base_x = (int)(tg2.x * 16u) - 3, base_y = (int)(tg2.y * 16u) - 3;
  const uint flat = tid2.y * 16u + tid2.x;
  for (uint idx = flat; idx < 484u; idx += 256u) {
    int ly = (int)(idx / 22u), lx = (int)(idx % 22u);
    y_tile[idx] = (half)rgb_to_mulaw_enc(float3(src.read(uint2(clamp(base_x + lx, 0, w - 1), clamp(base_y + ly, 0, h - 1))).rgb), P.pad[0]);
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  for (uint idx = flat; idx < 400u; idx += 256u) {
    uint ty = idx / 20u, tx = idx % 20u, r = ty * 22u + tx;
    half r0 = y_tile[r + 0u]  + 2.0h * y_tile[r + 1u]  + y_tile[r + 2u];
    half r1 = y_tile[r + 22u] + 2.0h * y_tile[r + 23u] + y_tile[r + 24u];
    half r2 = y_tile[r + 44u] + 2.0h * y_tile[r + 45u] + y_tile[r + 46u];
    y_tent[idx] = (r0 + 2.0h * r1 + r2) * 0.0625h;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if ((int)gid2.x >= w || (int)gid2.y >= h) return;
  dst.write(apply_clean_landing_t<true>(src, y_tile, y_tent, tid2, gid2, 0.0f, P), gid2);
}
// DXM-SR v5: v4 landing + a learned sep8 luma CNN residual (trained on MetalFX vs native frames).
struct DxmV5W {
  half4 c1[9][2]; half4 c1b[2];
  half4 d2[9][2]; half4 d2b[2];
  half4 p2[8][2]; half4 p2b[2];
  half4 d3[9][2]; half4 d3b[2];
  half4 p3[8][2]; half4 p3b[2];
  half4 hw[2];    half  hb; half pad[3];
};

static inline void v5_pw(half4 xl, half4 xh, constant half4 (*p)[2], constant half4 *b, thread half4 &ol, thread half4 &oh) {
  ol = lrelu4(b[0] + half4(dot(xl, p[0][0]) + dot(xh, p[0][1]), dot(xl, p[1][0]) + dot(xh, p[1][1]),
                           dot(xl, p[2][0]) + dot(xh, p[2][1]), dot(xl, p[3][0]) + dot(xh, p[3][1])));
  oh = lrelu4(b[1] + half4(dot(xl, p[4][0]) + dot(xh, p[4][1]), dot(xl, p[5][0]) + dot(xh, p[5][1]),
                           dot(xl, p[6][0]) + dot(xh, p[6][1]), dot(xl, p[7][0]) + dot(xh, p[7][1])));
}

kernel void dxm_clean_sr_v5(texture2d<half, access::sample> src [[texture(0)]],
                            texture2d<half, access::write>  dst [[texture(1)]],
                            constant DxmV5W &V                  [[buffer(0)]],
                            constant DxmCnnParams &P            [[buffer(1)]],
                            uint2 tid2 [[thread_position_in_threadgroup]],
                            uint2 gid2 [[thread_position_in_grid]],
                            uint2 tg2  [[threadgroup_position_in_grid]]) {
  threadgroup half y_tile[22 * 22];
  threadgroup half y_tent[20 * 20];
  threadgroup half4 f1_lo[20 * 20], f1_hi[20 * 20];
  threadgroup half4 f2_lo[18 * 18], f2_hi[18 * 18];

  const int w = (int)src.get_width();
  const int h = (int)src.get_height();
  const int base_x = (int)(tg2.x * 16u) - 3;
  const int base_y = (int)(tg2.y * 16u) - 3;
  const uint flat = tid2.y * 16u + tid2.x;

  for (uint idx = flat; idx < 484u; idx += 256u) {
    int ly = (int)(idx / 22u), lx = (int)(idx % 22u);
    int gx = clamp(base_x + lx, 0, w - 1);
    int gy = clamp(base_y + ly, 0, h - 1);
    y_tile[idx] = (half)rgb_to_mulaw_lin(float3(src.read(uint2(gx, gy)).rgb));
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);

  // Layer 1 (3x3, 1 -> 8) on 20x20, and the v4 landing's tent on the same grid
  for (uint idx = flat; idx < 400u; idx += 256u) {
    uint ty = idx / 20u, tx = idx % 20u;
    uint r = ty * 22u + tx;
    half t[9] = {y_tile[r], y_tile[r + 1u], y_tile[r + 2u], y_tile[r + 22u], y_tile[r + 23u], y_tile[r + 24u],
                 y_tile[r + 44u], y_tile[r + 45u], y_tile[r + 46u]};
    y_tent[idx] = ((t[0] + 2.0h * t[1] + t[2]) + 2.0h * (t[3] + 2.0h * t[4] + t[5]) + (t[6] + 2.0h * t[7] + t[8])) * 0.0625h;
    half4 sl = V.c1b[0], sh = V.c1b[1];
    for (uint k = 0; k < 9u; k++) { sl = fma(half4(t[k]), V.c1[k][0], sl); sh = fma(half4(t[k]), V.c1[k][1], sh); }
    f1_lo[idx] = lrelu4(sl); f1_hi[idx] = lrelu4(sh);
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);

  // Layer 2 (depthwise 3x3 + pointwise 8x8) on 18x18
  for (uint idx = flat; idx < 324u; idx += 256u) {
    uint my = idx / 18u, mx = idx % 18u;
    uint r = my * 20u + mx;
    half4 dl = V.d2b[0], dh = V.d2b[1];
    for (uint ky = 0; ky < 3u; ky++) for (uint kx = 0; kx < 3u; kx++) {
      uint q = r + ky * 20u + kx, k = ky * 3u + kx;
      dl = fma(f1_lo[q], V.d2[k][0], dl); dh = fma(f1_hi[q], V.d2[k][1], dh);
    }
    half4 ol, oh; v5_pw(dl, dh, V.p2, V.p2b, ol, oh);
    f2_lo[idx] = ol; f2_hi[idx] = oh;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);

  if ((int)gid2.x >= w || (int)gid2.y >= h) return;

  // Layer 3 (depthwise 3x3 + pointwise 8x8) + head (8 -> 1) in registers
  uint r = tid2.y * 18u + tid2.x;
  half4 dl = V.d3b[0], dh = V.d3b[1];
  for (uint ky = 0; ky < 3u; ky++) for (uint kx = 0; kx < 3u; kx++) {
    uint q = r + ky * 18u + kx, k = ky * 3u + kx;
    dl = fma(f2_lo[q], V.d3[k][0], dl); dh = fma(f2_hi[q], V.d3[k][1], dh);
  }
  half4 ol, oh; v5_pw(dl, dh, V.p3, V.p3b, ol, oh);
  float dv = clamp((float)(V.hb + dot(ol, V.hw[0]) + dot(oh, V.hw[1])) * P.strength, -0.25f, 0.25f);
  dst.write(apply_clean_landing_t<false>(src, y_tile, y_tent, tid2, gid2, dv, P), gid2);
}

kernel void dxm_clean_sr_v5_spatial(texture2d<half, access::sample> src [[texture(0)]],
                                    texture2d<half, access::write>  dst [[texture(1)]],
                                    constant DxmV5W &V                  [[buffer(0)]],
                                    constant DxmCnnParams &P            [[buffer(1)]],
                                    uint2 tid2 [[thread_position_in_threadgroup]],
                                    uint2 gid2 [[thread_position_in_grid]],
                                    uint2 tg2  [[threadgroup_position_in_grid]]) {
  threadgroup half y_tile[22 * 22];
  threadgroup half y_tent[20 * 20];
  threadgroup half4 f1_lo[20 * 20], f1_hi[20 * 20];
  threadgroup half4 f2_lo[18 * 18], f2_hi[18 * 18];
  const int w = (int)src.get_width(), h = (int)src.get_height();
  const int base_x = (int)(tg2.x * 16u) - 3, base_y = (int)(tg2.y * 16u) - 3;
  const uint flat = tid2.y * 16u + tid2.x;
  for (uint idx = flat; idx < 484u; idx += 256u) {
    int ly = (int)(idx / 22u), lx = (int)(idx % 22u);
    y_tile[idx] = (half)rgb_to_mulaw_enc(float3(src.read(uint2(clamp(base_x + lx, 0, w - 1), clamp(base_y + ly, 0, h - 1))).rgb), P.pad[0]);
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  for (uint idx = flat; idx < 400u; idx += 256u) {
    uint ty = idx / 20u, tx = idx % 20u, r = ty * 22u + tx;
    half t[9] = {y_tile[r], y_tile[r + 1u], y_tile[r + 2u], y_tile[r + 22u], y_tile[r + 23u], y_tile[r + 24u],
                 y_tile[r + 44u], y_tile[r + 45u], y_tile[r + 46u]};
    y_tent[idx] = ((t[0] + 2.0h * t[1] + t[2]) + 2.0h * (t[3] + 2.0h * t[4] + t[5]) + (t[6] + 2.0h * t[7] + t[8])) * 0.0625h;
    half4 sl = V.c1b[0], sh = V.c1b[1];
    for (uint k = 0; k < 9u; k++) { sl = fma(half4(t[k]), V.c1[k][0], sl); sh = fma(half4(t[k]), V.c1[k][1], sh); }
    f1_lo[idx] = lrelu4(sl); f1_hi[idx] = lrelu4(sh);
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  for (uint idx = flat; idx < 324u; idx += 256u) {
    uint my = idx / 18u, mx = idx % 18u, r = my * 20u + mx;
    half4 dl = V.d2b[0], dh = V.d2b[1];
    for (uint ky = 0; ky < 3u; ky++) for (uint kx = 0; kx < 3u; kx++) {
      uint q = r + ky * 20u + kx, k = ky * 3u + kx;
      dl = fma(f1_lo[q], V.d2[k][0], dl); dh = fma(f1_hi[q], V.d2[k][1], dh);
    }
    half4 ol, oh; v5_pw(dl, dh, V.p2, V.p2b, ol, oh);
    f2_lo[idx] = ol; f2_hi[idx] = oh;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if ((int)gid2.x >= w || (int)gid2.y >= h) return;
  uint r = tid2.y * 18u + tid2.x;
  half4 dl = V.d3b[0], dh = V.d3b[1];
  for (uint ky = 0; ky < 3u; ky++) for (uint kx = 0; kx < 3u; kx++) {
    uint q = r + ky * 18u + kx, k = ky * 3u + kx;
    dl = fma(f2_lo[q], V.d3[k][0], dl); dh = fma(f2_hi[q], V.d3[k][1], dh);
  }
  half4 ol, oh; v5_pw(dl, dh, V.p3, V.p3b, ol, oh);
  float dv = clamp((float)(V.hb + dot(ol, V.hw[0]) + dot(oh, V.hw[1])) * P.strength, -0.25f, 0.25f);
  dst.write(apply_clean_landing_t<true>(src, y_tile, y_tent, tid2, gid2, dv, P), gid2);
}

// dxm_fxaa: FXAA 3.11 (quality 12 search) on the game's image before MetalFX's spatial scaler (-dxm-aa, for games whose
// own anti-aliasing is off or weak). P.strength = sub-pixel amount, P.pad[0] = 1 for HDR (luma compressed y / (1 + y)).
static inline float aa_luma(float3 c, bool hdr) {
  float y = dot(sanitize_hdr3(c), float3(0.299f, 0.587f, 0.114f));
  return hdr ? y / (1.0f + y) : y;
}

kernel void dxm_fxaa(texture2d<float, access::sample> src [[texture(0)]],
                     texture2d<float, access::write> dst [[texture(1)]],
                     constant DxmCnnParams &P [[buffer(1)]],
                     uint2 gid [[thread_position_in_grid]]) {
  const int W = (int)dst.get_width(), H = (int)dst.get_height();
  if ((int)gid.x >= W || (int)gid.y >= H) return;
  constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
  const bool hdr = P.pad[0] != 0u;
  const float2 px = 1.0f / float2(W, H);
  const float2 uv = (float2(gid) + 0.5f) * px;
  auto rd = [&](int dx, int dy) {
    return sanitize_hdr3(src.read(uint2(clamp((int)gid.x + dx, 0, W - 1), clamp((int)gid.y + dy, 0, H - 1))).rgb);
  };
  const float3 cM = rd(0, 0);
  const float lM = aa_luma(cM, hdr), lN = aa_luma(rd(0, -1), hdr), lS = aa_luma(rd(0, 1), hdr);
  const float lW = aa_luma(rd(-1, 0), hdr), lE = aa_luma(rd(1, 0), hdr);
  const float rmax = max(lM, max(max(lN, lS), max(lW, lE)));
  const float rmin = min(lM, min(min(lN, lS), min(lW, lE)));
  const float range = rmax - rmin;
  if (range < max(0.0312f, rmax * 0.125f)) { dst.write(float4(cM, 1.0f), gid); return; }
  const float lNW = aa_luma(rd(-1, -1), hdr), lNE = aa_luma(rd(1, -1), hdr);
  const float lSW = aa_luma(rd(-1, 1), hdr), lSE = aa_luma(rd(1, 1), hdr);
  const float lNS = lN + lS, lWE = lW + lE;
  const float edgeH1 = -2.0f * lM + lNS, edgeV1 = -2.0f * lM + lWE;
  const float lNESE = lNE + lSE, lNWNE = lNW + lNE, lNWSW = lNW + lSW, lSWSE = lSW + lSE;
  const float edgeH2 = -2.0f * lE + lNESE, edgeV2 = -2.0f * lN + lNWNE;
  const float edgeH3 = -2.0f * lW + lNWSW, edgeV3 = -2.0f * lS + lSWSE;
  const float edgeH = fabs(edgeH3) + fabs(edgeH1) * 2.0f + fabs(edgeH2);
  const float edgeV = fabs(edgeV3) + fabs(edgeV1) * 2.0f + fabs(edgeV2);
  const bool horz = edgeH >= edgeV;
  float lengthSign = horz ? px.y : px.x;
  float lA = horz ? lN : lW, lB = horz ? lS : lE;
  const float subpixA = (lNS + lWE) * 2.0f + (lNWSW + lNESE);
  const float subpixB = subpixA * (1.0f / 12.0f) - lM;
  const float gradA = lA - lM, gradB = lB - lM;
  float lAA = lA + lM, lBB = lB + lM;
  const bool pairA = fabs(gradA) >= fabs(gradB);
  const float gradient = max(fabs(gradA), fabs(gradB));
  if (pairA) lengthSign = -lengthSign;
  const float subpixC = saturate(fabs(subpixB) / range);
  float2 posB = uv;
  const float2 offNP = horz ? float2(px.x, 0.0f) : float2(0.0f, px.y);
  if (horz) posB.y += lengthSign * 0.5f; else posB.x += lengthSign * 0.5f;
  float2 posN = posB - offNP, posP = posB + offNP;
  const float subpixF = (-2.0f * subpixC + 3.0f) * subpixC * subpixC;
  float endN = aa_luma(src.sample(smp, posN, level(0)).rgb, hdr);
  float endP = aa_luma(src.sample(smp, posP, level(0)).rgb, hdr);
  if (!pairA) lAA = lBB;
  const float gradScaled = gradient * 0.25f;
  const float lMM = lM - lAA * 0.5f;
  const bool lMMneg = lMM < 0.0f;
  endN -= lAA * 0.5f; endP -= lAA * 0.5f;
  bool doneN = fabs(endN) >= gradScaled, doneP = fabs(endP) >= gradScaled;
  if (!doneN) posN -= offNP;
  if (!doneP) posP += offNP;
  const float steps[10] = {1.0f, 1.0f, 1.0f, 1.0f, 1.5f, 2.0f, 2.0f, 2.0f, 4.0f, 8.0f};
  for (int i = 0; i < 10 && (!doneN || !doneP); i++) {
    if (!doneN) endN = aa_luma(src.sample(smp, posN, level(0)).rgb, hdr);
    if (!doneP) endP = aa_luma(src.sample(smp, posP, level(0)).rgb, hdr);
    if (!doneN) endN -= lAA * 0.5f;
    if (!doneP) endP -= lAA * 0.5f;
    doneN = fabs(endN) >= gradScaled;
    doneP = fabs(endP) >= gradScaled;
    if (!doneN) posN -= offNP * steps[i];
    if (!doneP) posP += offNP * steps[i];
  }
  float dstN = horz ? uv.x - posN.x : uv.y - posN.y;
  float dstP = horz ? posP.x - uv.x : posP.y - uv.y;
  const bool dirN = dstN < dstP;
  const float endSel = dirN ? endN : endP;
  const float spanLen = dstP + dstN;
  const float dstMin = dirN ? dstN : dstP;
  const bool goodSpan = (endSel < 0.0f) != lMMneg;
  const float pixelOffset = dstMin * (-1.0f / spanLen) + 0.5f;
  const float offGood = goodSpan ? pixelOffset : 0.0f;
  const float offSub = max(offGood, subpixF * subpixF * P.strength);
  float2 posM = uv;
  if (horz) posM.y += offSub * lengthSign; else posM.x += offSub * lengthSign;
  dst.write(float4(sanitize_hdr3(src.sample(smp, posM, level(0)).rgb), 1.0f), gid);
}

struct DxmReactiveParams {
  float scale;
  float cutoff;
  float binary_val;
  uint flags;
};

kernel void dxm_gen_reactive(texture2d<float, access::read> opaque      [[texture(0)]],
                             texture2d<float, access::read> pre_upscale [[texture(1)]],
                             texture2d<float, access::write> out_mask   [[texture(2)]],
                             constant DxmReactiveParams &R              [[buffer(1)]],
                             uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= out_mask.get_width() || gid.y >= out_mask.get_height()) return;
  uint2 ic0 = min(gid, uint2(opaque.get_width() - 1u, opaque.get_height() - 1u));
  uint2 ic1 = min(gid, uint2(pre_upscale.get_width() - 1u, pre_upscale.get_height() - 1u));
  float3 c0 = sanitize_hdr3(opaque.read(ic0).rgb);
  float3 c1 = sanitize_hdr3(pre_upscale.read(ic1).rgb);
  if ((R.flags & 1u) != 0u) { c0 = c0 / (1.0f + c0); c1 = c1 / (1.0f + c1); }
  if ((R.flags & 2u) != 0u) { c0 = c0 / max(1.0f - c0, 1e-4f); c1 = c1 / max(1.0f - c1, 1e-4f); }
  float3 d = abs(c1 - c0);
  float v = ((R.flags & 8u) != 0u) ? max(d.x, max(d.y, d.z)) : fast::length(d);
  v = ((R.flags & 4u) != 0u) ? ((v < R.cutoff) ? 0.0f : R.binary_val) : clamp(v * R.scale, 0.0f, 1.0f);
  out_mask.write(float4(v, 0.0f, 0.0f, 0.0f), gid);
}
)";
struct DxmCnnState {
  id<MTLComputePipelineState> pso_v4;
  id<MTLComputePipelineState> pso_v5;
  id<MTLComputePipelineState> pso_v4_spatial;
  id<MTLComputePipelineState> pso_v5_spatial;
  id<MTLComputePipelineState> pso_aa;
  id<MTLComputePipelineState> pso_reactive;
  id<MTLBuffer> weights_v5;
  struct Scratch {
    MTLPixelFormat fmt;
    NSUInteger w, h;
    id<MTLTexture> mfx_out, cnn_out;
  };
  std::vector<Scratch> scratch;
  std::unordered_map<Queue *, id<MTL4ArgumentTable>> q_args;
};

DxmCnnState *dxm_cnn_for(Device *d, Queue *q, MTLPixelFormat fmt, NSUInteger w, NSUInteger h,
                         DxmCnnState::Scratch **scratch_out, id<MTL4ArgumentTable> *args_out) {
  static std::mutex &lock = *new std::mutex;
  static auto &by_dev = *new std::unordered_map<Device *, DxmCnnState *>;
  std::lock_guard<std::mutex> g(lock);
  DxmCnnState *st = by_dev[d];
  if (!st) {
    st = new DxmCnnState{};
    NSError *err = nil;
    MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
    ld.source = kDxmFastCnnSource;
    id<MTLLibrary> lib = [d->compiler newLibraryWithDescriptor:ld error:&err];
    if (!lib) {
      BERR("DXM-SR library compile failed: %s", err.localizedDescription.UTF8String);
      by_dev[d] = st;
      return nullptr;
    }
    auto make_pso = [&](NSString *fn_name) -> id<MTLComputePipelineState> {
      MTL4LibraryFunctionDescriptor *fd = [MTL4LibraryFunctionDescriptor new];
      fd.library = lib;
      fd.name = fn_name;
      MTL4ComputePipelineDescriptor *cpd = [MTL4ComputePipelineDescriptor new];
      cpd.computeFunctionDescriptor = fd;
      cpd.requiredThreadsPerThreadgroup = MTLSizeMake(16, 16, 1);
      cpd.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
      return [d->compiler newComputePipelineStateWithDescriptor:cpd compilerTaskOptions:nil error:&err];
    };
    st->pso_v4 = make_pso(@"dxm_clean_sr_v4");
    st->pso_v5 = make_pso(@"dxm_clean_sr_v5");
    st->pso_v4_spatial = make_pso(@"dxm_clean_sr_v4_spatial");
    st->pso_v5_spatial = make_pso(@"dxm_clean_sr_v5_spatial");
    st->pso_aa = make_pso(@"dxm_fxaa");
    st->pso_reactive = make_pso(@"dxm_gen_reactive");
    if (!st->pso_v4) {
      BERR("DXM-SR PSO compile failed: %s", err.localizedDescription.UTF8String);
      by_dev[d] = st;
      return nullptr;
    }
    st->weights_v5 = [d->mtl newBufferWithBytes:kDxmV5WeightsBits
                                         length:sizeof(kDxmV5WeightsBits)
                                        options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
    d->add(st->weights_v5);
    by_dev[d] = st;
    BLOG("DXM-SR pipelines ready (v5 %s)", st->pso_v5 ? "ok" : "FAILED");
  }
  if (!st->pso_v4) return nullptr;

  id<MTL4ArgumentTable> qa = st->q_args[q];
  if (!qa) {
    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
    atd.maxTextureBindCount = 3;
    atd.maxBufferBindCount = 2;
    NSError *err = nil;
    qa = [d->mtl newArgumentTableWithDescriptor:atd error:&err];
    if (!qa) return nullptr;
    st->q_args[q] = qa;
  }

  if (!scratch_out) {
    *args_out = qa;
    return st;
  }

  for (auto &s : st->scratch) {
    if (s.fmt == fmt && s.w == w && s.h == h) {
      *scratch_out = &s;
      *args_out = qa;
      return st;
    }
  }
  MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
  td.storageMode = MTLStorageModePrivate;
  td.hazardTrackingMode = MTLHazardTrackingModeUntracked;
  td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
  id<MTLTexture> t_mfx = [d->mtl newTextureWithDescriptor:td];
  id<MTLTexture> t_cnn = [d->mtl newTextureWithDescriptor:td];
  if (!t_mfx || !t_cnn) return nullptr;
  d->add(t_mfx);
  d->add(t_cnn);
  if (st->scratch.size() >= 4) st->scratch.erase(st->scratch.begin());
  st->scratch.push_back({fmt, w, h, t_mfx, t_cnn});
  *scratch_out = &st->scratch.back();
  *args_out = qa;
  return st;
}

} // namespace
