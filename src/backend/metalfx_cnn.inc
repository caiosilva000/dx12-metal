// d3d12mtl: DXM-CleanSR-v3 neural post-MetalFX super-resolution & anti-aliasing reconstructor
// with FSR 4.1.2-style jitter.x < 0 2-frame motion-compensated temporal reuse.
// SPDX-License-Identifier: LGPL-2.1-or-later
//
// Band-limited D8-symmetric 7x7-receptive-field Mu-Law CNN + Full-RGB Wide-Tangent Anti-Aliasing:
//   - Working Space : Mu-Law perceptual log2 luma v = log2(150 * Y + 1) * 0.0813755
//   - Stage 0       : Binomial [1,2,1]x[1,2,1]/16 tent prefilter in SRAM -> exact 0.000 response at Nyquist
//                     (prevents amplifying 1-px UE5 SSGI dither, scanlines, or staircase teeth)
//   - Layer 1       : 3x3 Spatial Conv on y_tent (= 5x5 RF on raw, 1 -> 8 ch, LeakyReLU) in 18x18 SRAM
//   - Layer 2a/2b   : 3x3 Depthwise (= 7x7 RF on raw) + 1x1 Expand (8 -> 16 ch, LeakyReLU) in registers
//   - Layer 3/4     : 1x1 Project + Skip (16 -> 8 ch) + 1x1 Residual Head (8 -> 1) in registers
//   - Temporal Reuse: On jitter.x < 0 frames (never 2x in a row, never on reset/exposure jump), reprojects
//                     cached R16F neural residual via motion vectors with 2x2 motion-divergence disocclusion gating
//   - Edge-AA & Cap : 7x7 Wide-Span Full-RGB Sub-Pixel Tangent AA along coherent silhouettes + 4-Axis Line Guard

namespace {

struct DxmCnnParams {
  float strength;
  float mv_to_out_x;
  float mv_to_out_y;
  uint32_t mv_w;
  uint32_t mv_h;
  float out_to_mv_x;
  float out_to_mv_y;
  float crisp;    // gated detail gain on mid-contrast texture (D3D12MTL_MFX_CRISP, default 0.5)
  float edge_aa;  // tangent AA along silhouettes (D3D12MTL_MFX_EDGE_AA, default 0: offline it cost PSNR)
  float clean;    // checker (Nyquist) removal strength after the CNN (D3D12MTL_MFX_CLEAN)
  uint32_t pad[2];
};
static_assert(sizeof(DxmCnnParams) == 48, "DxmCnnParams ABI");

alignas(16) static const uint16_t kDxmCleanV3WeightsBits[452] = {
  0x2ea3u, 0x3942u, 0x3387u, 0xbaa3u, 0xa85cu, 0xb716u, 0x34e6u, 0x3435u, 0xacdeu, 0xb54eu, 0xb508u, 0xaffeu, 0xad1du, 0x3733u, 0x36c9u, 0xb476u,
  0x3092u, 0xbaa2u, 0x2870u, 0x3c4bu, 0x274bu, 0xb16du, 0x3593u, 0x3b68u, 0xbcb5u, 0x381eu, 0x38f8u, 0x38f8u, 0x2d68u, 0x2b76u, 0xb2e9u, 0xb93du,
  0xb939u, 0xb771u, 0xb024u, 0xba5cu, 0x35d9u, 0x2bacu, 0x35b9u, 0xb577u, 0x2f2eu, 0x35ffu, 0x3433u, 0xb550u, 0x36d9u, 0xbcb0u, 0x3655u, 0xbbe6u,
  0x37e7u, 0xb528u, 0xbaadu, 0x33f8u, 0xb8c3u, 0xb231u, 0x3ca4u, 0xbaaeu, 0x3585u, 0x34d5u, 0xa4c1u, 0xb75au, 0xb22bu, 0xb8afu, 0xb93eu, 0xb0efu,
  0x3404u, 0xa952u, 0xb6feu, 0xb7beu, 0xb79fu, 0xb4ffu, 0x3011u, 0xb6eau, 0xa223u, 0x2897u, 0xae2du, 0xa656u, 0xa569u, 0xa9b8u, 0x2a9fu, 0x2865u,
  0xb13cu, 0x3544u, 0x3a43u, 0xb7e2u, 0x37ddu, 0x3259u, 0xb11cu, 0xb5aau, 0xb98au, 0x3097u, 0xab32u, 0x31dcu, 0xb0b2u, 0x35aeu, 0x3824u, 0x35dau,
  0xa8a9u, 0xb6b6u, 0xb155u, 0x3959u, 0xb80fu, 0x35a0u, 0x2ccdu, 0xb58fu, 0x2f0bu, 0xb438u, 0x31e3u, 0x3489u, 0xa9d6u, 0x343au, 0x2e37u, 0xa82du,
  0xb255u, 0x375eu, 0xb3a8u, 0xb644u, 0x3413u, 0x3866u, 0x3987u, 0xb0f7u, 0x30c6u, 0xb8d5u, 0xb6ddu, 0xae3du, 0x38b9u, 0x266bu, 0x23c5u, 0xb4e6u,
  0x3485u, 0xaee5u, 0xb7adu, 0xb4deu, 0x2fe1u, 0xb1ffu, 0xb966u, 0x2d3du, 0xa9d1u, 0xb2cdu, 0x36bcu, 0xb72du, 0xb32eu, 0xb054u, 0xb8c9u, 0xb1fdu,
  0xb372u, 0xb1c7u, 0x26d3u, 0xafb7u, 0x3064u, 0x2f1eu, 0x3213u, 0xb5bbu, 0xa321u, 0x9c79u, 0x2058u, 0x9917u, 0x187fu, 0x25e8u, 0x2a6du, 0x2408u,
  0xacb9u, 0x3519u, 0x19f6u, 0xc0a2u, 0x3a4au, 0x342eu, 0x38edu, 0x3718u, 0xb82du, 0x30e6u, 0x383eu, 0x3f68u, 0x29ffu, 0xb64fu, 0x3a76u, 0x3421u,
  0xaad4u, 0x3c67u, 0x38fbu, 0xac5du, 0xb54au, 0xb3bau, 0x390bu, 0x39c2u, 0x1c37u, 0xb71eu, 0xb49fu, 0x2b6cu, 0x35bbu, 0xb513u, 0x3ff4u, 0xb666u,
  0xb8a5u, 0xada3u, 0x2e06u, 0x3fc6u, 0x393au, 0xb1f9u, 0xb898u, 0x2c3eu, 0x36f7u, 0xb41bu, 0xb6fbu, 0x3afdu, 0xad20u, 0xbc42u, 0x37efu, 0xbb1fu,
  0x31d3u, 0xb721u, 0x357cu, 0xbcbbu, 0x3a7du, 0xb9a4u, 0x3c2du, 0x391bu, 0xbc6du, 0xb45cu, 0x39b8u, 0xbbb7u, 0x372fu, 0x38ebu, 0xb7acu, 0xb810u,
  0x3976u, 0x3c09u, 0xb934u, 0x3b80u, 0x358eu, 0xb859u, 0xbd89u, 0xbca8u, 0x2589u, 0xaa2fu, 0x2c26u, 0x38aeu, 0x1a90u, 0xb6a7u, 0xbcaau, 0x350au,
  0x3804u, 0xad14u, 0x0c6du, 0x3dfbu, 0xabb0u, 0xb79au, 0xb98au, 0xac37u, 0xa595u, 0xba46u, 0xb6a2u, 0xc1abu, 0x358bu, 0x2f66u, 0x34edu, 0x33f8u,
  0xb9c8u, 0xb714u, 0x324cu, 0xbc45u, 0xb00du, 0x1aa1u, 0x38f2u, 0xb998u, 0xad44u, 0xb8c8u, 0xb527u, 0xb585u, 0xb477u, 0xb909u, 0xb534u, 0x3997u,
  0x3a79u, 0xb95fu, 0x9c05u, 0xb5b8u, 0xb489u, 0xb6b2u, 0x3c46u, 0x39f9u, 0xb9edu, 0xbaadu, 0x3080u, 0xbab4u, 0xa736u, 0xac9fu, 0xbaa6u, 0xb6a8u,
  0x2c07u, 0x258cu, 0xa8aau, 0xad3du, 0x278bu, 0xb05au, 0xa690u, 0x1259u, 0xab61u, 0xaba5u, 0x2f42u, 0xadf4u, 0xb1fau, 0x1b06u, 0x3053u, 0x289bu,
  0x355cu, 0xb5dau, 0xb0e6u, 0x2cb6u, 0xb74cu, 0xa701u, 0x37d4u, 0x32f6u, 0xa50bu, 0xb26bu, 0xb6a6u, 0x3d77u, 0x376du, 0xa87du, 0x306fu, 0x37c6u,
  0x2c2cu, 0x3292u, 0x30a3u, 0x2d7fu, 0x2da2u, 0xaec8u, 0xae20u, 0x356cu, 0xa478u, 0xb63au, 0xb5d5u, 0x3e5bu, 0x380eu, 0x347du, 0x92a7u, 0x395du,
  0xb183u, 0xaeadu, 0x3404u, 0xb5d5u, 0x3563u, 0x3384u, 0xb502u, 0xb444u, 0x363au, 0x3477u, 0x3988u, 0x2d9eu, 0x35b8u, 0x3243u, 0xb33du, 0xb8c3u,
  0x344du, 0xae26u, 0xb4deu, 0x3160u, 0xb16fu, 0xb0e4u, 0x2579u, 0x202au, 0x36c0u, 0x30fau, 0x2b3eu, 0x3dacu, 0x317cu, 0x3655u, 0xa824u, 0x3568u,
  0xb1f7u, 0x2b77u, 0x9cf4u, 0x3688u, 0x30d3u, 0xac6bu, 0x364bu, 0xb56eu, 0x28f2u, 0x34c5u, 0xb80bu, 0xb394u, 0x3443u, 0xaf70u, 0xb47du, 0xb8fbu,
  0xb9f8u, 0x380bu, 0xb161u, 0x1aaeu, 0x3719u, 0x34dbu, 0x29b8u, 0x2f50u, 0x30b0u, 0x3869u, 0x38efu, 0xbd6du, 0x25f2u, 0x35feu, 0xb3dcu, 0xb84cu,
  0x2f1fu, 0x32a9u, 0xb4a9u, 0xb029u, 0x2b65u, 0xb92eu, 0xb667u, 0x2959u, 0x30b3u, 0xaa46u, 0x34d3u, 0xbb25u, 0xac5bu, 0xb720u, 0x320du, 0xb682u,
  0x38beu, 0xaeb3u, 0xb05cu, 0xace7u, 0x31a1u, 0xb7e2u, 0x3153u, 0xa3bbu, 0xac91u, 0xb536u, 0xaf93u, 0x3851u, 0xb024u, 0xae46u, 0x361du, 0x3c90u,
  0xaba5u, 0xa8e7u, 0xaeb2u, 0xa447u, 0xad65u, 0x9cf8u, 0x2cc3u, 0x2a06u, 0xb11fu, 0xb2fdu, 0x2006u, 0xa8d9u, 0x248bu, 0x3411u, 0x2e34u, 0xace6u,
  0xa010u, 0x0000u, 0x0000u, 0x0000u,
};

// DXM-SR v5 luma CNN (sep8: 3x3 1->8, 2x [dw3x3 + pw 8x8], 1x1 8->1), DxmV5W layout, fp16 bits.
// Trained with MLX on E33 MetalFX-vs-native pairs (testkit/sr/train5.py); regenerate with tools/sr/gen_v5_weights.py.
#include "metalfx_v5_weights.inc"
#include "metalfx_v5n_weights.inc"
// DXM-SR v6 (sep8m: v5 + a motion-magnitude input), DxmV6W2 layout; tools/sr/gen_v5_weights.py --v6.
#include "metalfx_v6_weights.inc"

NSString *const kDxmFastCnnSource = @R"(
#include <metal_stdlib>
using namespace metal;

struct CleanV3Weights {
  half4 W1_lo[9], W1_hi[9];
  half4 b1_lo, b1_hi;
  half4 W2_dw_lo[9], W2_dw_hi[9];
  half4 b2_dw_lo, b2_dw_hi;
  half4 W2_pw[16 * 2];
  half4 b2_pw[4];
  half4 W3[8 * 4];
  half4 b3_lo, b3_hi;
  half4 W4_lo, W4_hi;
  half  b4;
  half  pad[3];
};

struct DxmCnnParams {
  float strength;
  float mv_to_out_x;
  float mv_to_out_y;
  uint mv_w;
  uint mv_h;
  float out_to_mv_x;
  float out_to_mv_y;
  float crisp;
  float edge_aa;
  float clean;
  uint pad[2];
};

static constexpr constant float kLogScale = 0.0813755f;
static constexpr constant float kInvLogScale = 12.288711f;

static inline half4 lrelu4(half4 z) {
  return select(z * 0.125h, z, z >= 0.0h);
}

static inline float rgb_to_mulaw_f(float3 rgb) {
  rgb = max(rgb, 0.0f);
  float yl = 0.25f * rgb.r + 0.5f * rgb.g + 0.25f * rgb.b;
  return fast::log2(150.0f * yl + 1.0f) * kLogScale;
}

// The checkerboard (Nyquist) component of the MetalFX luma at the pixel: the [1 -2 1]x[1 -2 1] / 16 filter, which
// answers a 1-px checker of amplitude a with a and smooth ramps and straight edges with ~0. At a 2x upscale the
// game's per-pixel grit (dithering, specular aliasing) reaches MetalFX's output as a faint checker, and the detail
// gain and CNN amplified it into the gritty foliage seen against FSR 4 (D3D12MTL_MFX_CLEAN removes k x it).
static inline float dxm_checker(threadgroup const half *y_tile, uint2 tid2) {
  uint r = (tid2.y + 2u) * 22u + (tid2.x + 2u);
  float a = (float)y_tile[r], b = (float)y_tile[r + 1u], c = (float)y_tile[r + 2u];
  float d = (float)y_tile[r + 22u], e = (float)y_tile[r + 23u], f = (float)y_tile[r + 24u];
  float g = (float)y_tile[r + 44u], h = (float)y_tile[r + 45u], i = (float)y_tile[r + 46u];
  return (4.0f * e - 2.0f * (b + d + f + h) + (a + c + g + i)) * 0.0625f;
}

static inline half4 apply_clean_v3_landing(texture2d<half, access::sample> src,
                                           threadgroup const half *y_tile,
                                           threadgroup const half *y_tent,
                                           uint2 tid2,
                                           uint2 gid2,
                                           float dy_res,
                                           constant DxmCnnParams &P) {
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
  float shadow_zone = 1.0f - smoothstep(0.24f, 0.46f, yt);
  float incoh = (1.0f - smoothstep(0.16f, 0.44f, coh)) * (is_line ? 0.0f : 1.0f);
  float is_outlier = ((yc > mx_nb || yc < mn_nb) && !is_line) ? 1.0f : 0.0f;
  float stipple = clamp(shadow_zone * incoh * smoothstep(0.008f, 0.050f, hf_dev) + 0.65f * is_outlier * incoh, 0.0f, 1.0f);

  // Restrict tangent AA strictly to high-contrast geometric silhouettes so dense grass is never smeared
  float edge_aa  = smoothstep(0.15f, 0.32f, rng) * smoothstep(0.68f, 0.90f, coh) * (is_line ? 0.20f : 1.0f) * P.edge_aa;
  float sil_damp = smoothstep(0.14f, 0.30f, rng) * smoothstep(0.60f, 0.86f, coh);

  float foliage_crisp = (1.0f - stipple) * (1.0f - sil_damp) *
                        smoothstep(0.012f, 0.060f, rng) * (1.0f - smoothstep(0.22f, 0.36f, rng));
  dy_res = dy_res * (1.0f - 0.90f * sil_damp) * (1.0f - 0.92f * stipple) * (is_line ? 1.05f : 0.94f)
         + P.crisp * foliage_crisp * ((float)yc - yt);

  half4 rgba = src.read(gid2);
  float3 rgb_base = max(float3(rgba.rgb), 0.0f);
  float yc_clean = is_outlier > 0.5f ? mix((float)yc, clamp((float)yc, (float)mn_nb, (float)mx_nb), 0.75f * incoh) : (float)yc;
  float v_base = mix(yc_clean, yt, 0.78f * stipple);

  if (stipple > 0.08f && g2 <= 1e-3f) {
    constexpr sampler tent_s(coord::pixel, address::clamp_to_edge, filter::linear);
    float2 p0 = float2(gid2) + 0.5f;
    float3 c_box = 0.25f * (max(float3(src.sample(tent_s, p0 + float2( 0.5f,  0.5f)).rgb), 0.0f) +
                            max(float3(src.sample(tent_s, p0 + float2(-0.5f,  0.5f)).rgb), 0.0f) +
                            max(float3(src.sample(tent_s, p0 + float2( 0.5f, -0.5f)).rgb), 0.0f) +
                            max(float3(src.sample(tent_s, p0 + float2(-0.5f, -0.5f)).rgb), 0.0f));
    rgb_base = mix(rgb_base, c_box, 0.65f * stipple);
  }

  if (edge_aa > 0.02f && g2 > 1e-7f) {
    constexpr sampler lin_s(coord::pixel, address::clamp_to_edge, filter::linear);
    float inv_g = rsqrt(g2);
    float2 T = float2(-gy_w * inv_g, gx_w * inv_g);
    float2 p0 = float2(gid2) + 0.5f;
    float3 c1p = max(float3(src.sample(lin_s, p0 + 0.80f * T).rgb), 0.0f);
    float3 c1n = max(float3(src.sample(lin_s, p0 - 0.80f * T).rgb), 0.0f);
    float3 c2p = max(float3(src.sample(lin_s, p0 + 1.55f * T).rgb), 0.0f);
    float3 c2n = max(float3(src.sample(lin_s, p0 - 1.55f * T).rgb), 0.0f);
    float v1p = rgb_to_mulaw_f(c1p), v1n = rgb_to_mulaw_f(c1n);
    float v2p = rgb_to_mulaw_f(c2p), v2n = rgb_to_mulaw_f(c2n);
    float inv_thr = 1.0f / (0.30f * rng + 1e-4f);
    float w1p = 0.75f * clamp(1.0f - abs(v1p - (float)yc) * inv_thr, 0.0f, 1.0f);
    float w1n = 0.75f * clamp(1.0f - abs(v1n - (float)yc) * inv_thr, 0.0f, 1.0f);
    float w2p = 0.35f * clamp(1.0f - abs(v2p - (float)yc) * inv_thr, 0.0f, 1.0f);
    float w2n = 0.35f * clamp(1.0f - abs(v2n - (float)yc) * inv_thr, 0.0f, 1.0f);
    float wsum = 1.0f + w1p + w1n + w2p + w2n;
    float3 rgb_tan = (rgb_base + w1p * c1p + w1n * c1n + w2p * c2p + w2n * c2n) / wsum;
    rgb_base = mix(rgb_base, rgb_tan, 0.48f * edge_aa);
    v_base = rgb_to_mulaw_f(rgb_base);
  }

  // Hard halo limit at half the local range past the 3x3 min/max. The old tanh soft clamp towards
  // the range midpoint flattened texture (offline: -0.9 dB vs MetalFX alone; this landing: +2.9 dB).
  float v_new = max(0.0f, clamp(v_base + dy_res, (float)mn - 0.5f * rng, (float)mx + 0.5f * rng));
  float yl_new = (fast::exp2(v_new * kInvLogScale) - 1.0f) * (1.0f / 150.0f);

  float yl_old = 0.25f * rgb_base.r + 0.5f * rgb_base.g + 0.25f * rgb_base.b;
  float ratio = (yl_old > 1e-5f) ? (yl_new / yl_old) : 1.0f;
  float3 rgb_out = clamp(rgb_base * ratio, 0.0f, 65000.0f);
  return half4((half)rgb_out.r, (half)rgb_out.g, (half)rgb_out.b, rgba.a);
}

kernel void dxm_clean_sr_v3(texture2d<half, access::sample> src       [[texture(0)]],
                            texture2d<half, access::write>  dst       [[texture(1)]],
                            texture2d<half, access::write>  delta_out [[texture(2)]],
                            constant CleanV3Weights &W                [[buffer(0)]],
                            constant DxmCnnParams &P                  [[buffer(1)]],
                            uint2 tid2 [[thread_position_in_threadgroup]],
                            uint2 gid2 [[thread_position_in_grid]],
                            uint2 tg2  [[threadgroup_position_in_grid]]) {
  threadgroup half  y_tile[22 * 22];
  threadgroup half  y_tent[20 * 20];
  threadgroup half4 f1_lo[18 * 18];
  threadgroup half4 f1_hi[18 * 18];

  const int w = (int)src.get_width();
  const int h = (int)src.get_height();
  const int base_x = (int)(tg2.x * 16u) - 3;
  const int base_y = (int)(tg2.y * 16u) - 3;
  const uint flat = tid2.y * 16u + tid2.x;

  for (uint idx = flat; idx < 484u; idx += 256u) {
    int ly = (int)(idx / 22u), lx = (int)(idx % 22u);
    int gx = clamp(base_x + lx, 0, w - 1);
    int gy = clamp(base_y + ly, 0, h - 1);
    y_tile[idx] = (half)rgb_to_mulaw_f(float3(src.read(uint2(gx, gy)).rgb));
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);

  // Stage 0: Binomial [1,2,1]x[1,2,1]/16 tent filter -> exact 0.000 response at Nyquist (wx=pi, wy=pi)
  for (uint idx = flat; idx < 400u; idx += 256u) {
    uint ty = idx / 20u, tx = idx % 20u;
    uint r = ty * 22u + tx;
    half r0 = y_tile[r + 0u]  + 2.0h * y_tile[r + 1u]  + y_tile[r + 2u];
    half r1 = y_tile[r + 22u] + 2.0h * y_tile[r + 23u] + y_tile[r + 24u];
    half r2 = y_tile[r + 44u] + 2.0h * y_tile[r + 45u] + y_tile[r + 46u];
    y_tent[idx] = (r0 + 2.0h * r1 + r2) * 0.0625h;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);

  for (uint idx = flat; idx < 324u; idx += 256u) {
    uint my = idx / 18u, mx = idx % 18u;
    uint row0 = my * 20u + mx;
    half4 s_lo = W.b1_lo, s_hi = W.b1_hi;
    half t0 = y_tent[row0 + 0u],  t1 = y_tent[row0 + 1u],  t2 = y_tent[row0 + 2u];
    half t3 = y_tent[row0 + 20u], t4 = y_tent[row0 + 21u], t5 = y_tent[row0 + 22u];
    half t6 = y_tent[row0 + 40u], t7 = y_tent[row0 + 41u], t8 = y_tent[row0 + 42u];
    s_lo = fma(half4(t0), W.W1_lo[0], s_lo); s_hi = fma(half4(t0), W.W1_hi[0], s_hi);
    s_lo = fma(half4(t1), W.W1_lo[1], s_lo); s_hi = fma(half4(t1), W.W1_hi[1], s_hi);
    s_lo = fma(half4(t2), W.W1_lo[2], s_lo); s_hi = fma(half4(t2), W.W1_hi[2], s_hi);
    s_lo = fma(half4(t3), W.W1_lo[3], s_lo); s_hi = fma(half4(t3), W.W1_hi[3], s_hi);
    s_lo = fma(half4(t4), W.W1_lo[4], s_lo); s_hi = fma(half4(t4), W.W1_hi[4], s_hi);
    s_lo = fma(half4(t5), W.W1_lo[5], s_lo); s_hi = fma(half4(t5), W.W1_hi[5], s_hi);
    s_lo = fma(half4(t6), W.W1_lo[6], s_lo); s_hi = fma(half4(t6), W.W1_hi[6], s_hi);
    s_lo = fma(half4(t7), W.W1_lo[7], s_lo); s_hi = fma(half4(t7), W.W1_hi[7], s_hi);
    s_lo = fma(half4(t8), W.W1_lo[8], s_lo); s_hi = fma(half4(t8), W.W1_hi[8], s_hi);
    f1_lo[idx] = lrelu4(s_lo);
    f1_hi[idx] = lrelu4(s_hi);
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);

  if ((int)gid2.x >= w || (int)gid2.y >= h) return;

  uint m0_idx = tid2.y * 18u + tid2.x;
  half4 c_lo = f1_lo[m0_idx + 19u], c_hi = f1_hi[m0_idx + 19u];
  half4 d_lo = W.b2_dw_lo, d_hi = W.b2_dw_hi;
  d_lo = fma(f1_lo[m0_idx + 0u],  W.W2_dw_lo[0], d_lo); d_hi = fma(f1_hi[m0_idx + 0u],  W.W2_dw_hi[0], d_hi);
  d_lo = fma(f1_lo[m0_idx + 1u],  W.W2_dw_lo[1], d_lo); d_hi = fma(f1_hi[m0_idx + 1u],  W.W2_dw_hi[1], d_hi);
  d_lo = fma(f1_lo[m0_idx + 2u],  W.W2_dw_lo[2], d_lo); d_hi = fma(f1_hi[m0_idx + 2u],  W.W2_dw_hi[2], d_hi);
  d_lo = fma(f1_lo[m0_idx + 18u], W.W2_dw_lo[3], d_lo); d_hi = fma(f1_hi[m0_idx + 18u], W.W2_dw_hi[3], d_hi);
  d_lo = fma(f1_lo[m0_idx + 19u], W.W2_dw_lo[4], d_lo); d_hi = fma(f1_hi[m0_idx + 19u], W.W2_dw_hi[4], d_hi);
  d_lo = fma(f1_lo[m0_idx + 20u], W.W2_dw_lo[5], d_lo); d_hi = fma(f1_hi[m0_idx + 20u], W.W2_dw_hi[5], d_hi);
  d_lo = fma(f1_lo[m0_idx + 36u], W.W2_dw_lo[6], d_lo); d_hi = fma(f1_hi[m0_idx + 36u], W.W2_dw_hi[6], d_hi);
  d_lo = fma(f1_lo[m0_idx + 37u], W.W2_dw_lo[7], d_lo); d_hi = fma(f1_hi[m0_idx + 37u], W.W2_dw_hi[7], d_hi);
  d_lo = fma(f1_lo[m0_idx + 38u], W.W2_dw_lo[8], d_lo); d_hi = fma(f1_hi[m0_idx + 38u], W.W2_dw_hi[8], d_hi);

  half4 a2_0 = lrelu4(W.b2_pw[0] + half4(dot(d_lo, W.W2_pw[0])  + dot(d_hi, W.W2_pw[1]),
                                         dot(d_lo, W.W2_pw[2])  + dot(d_hi, W.W2_pw[3]),
                                         dot(d_lo, W.W2_pw[4])  + dot(d_hi, W.W2_pw[5]),
                                         dot(d_lo, W.W2_pw[6])  + dot(d_hi, W.W2_pw[7])));
  half4 a2_1 = lrelu4(W.b2_pw[1] + half4(dot(d_lo, W.W2_pw[8])  + dot(d_hi, W.W2_pw[9]),
                                         dot(d_lo, W.W2_pw[10]) + dot(d_hi, W.W2_pw[11]),
                                         dot(d_lo, W.W2_pw[12]) + dot(d_hi, W.W2_pw[13]),
                                         dot(d_lo, W.W2_pw[14]) + dot(d_hi, W.W2_pw[15])));
  half4 a2_2 = lrelu4(W.b2_pw[2] + half4(dot(d_lo, W.W2_pw[16]) + dot(d_hi, W.W2_pw[17]),
                                         dot(d_lo, W.W2_pw[18]) + dot(d_hi, W.W2_pw[19]),
                                         dot(d_lo, W.W2_pw[20]) + dot(d_hi, W.W2_pw[21]),
                                         dot(d_lo, W.W2_pw[22]) + dot(d_hi, W.W2_pw[23])));
  half4 a2_3 = lrelu4(W.b2_pw[3] + half4(dot(d_lo, W.W2_pw[24]) + dot(d_hi, W.W2_pw[25]),
                                         dot(d_lo, W.W2_pw[26]) + dot(d_hi, W.W2_pw[27]),
                                         dot(d_lo, W.W2_pw[28]) + dot(d_hi, W.W2_pw[29]),
                                         dot(d_lo, W.W2_pw[30]) + dot(d_hi, W.W2_pw[31])));

  half4 a3_lo = lrelu4(W.b3_lo + c_lo + half4(
    dot(a2_0, W.W3[0])  + dot(a2_1, W.W3[1])  + dot(a2_2, W.W3[2])  + dot(a2_3, W.W3[3]),
    dot(a2_0, W.W3[4])  + dot(a2_1, W.W3[5])  + dot(a2_2, W.W3[6])  + dot(a2_3, W.W3[7]),
    dot(a2_0, W.W3[8])  + dot(a2_1, W.W3[9])  + dot(a2_2, W.W3[10]) + dot(a2_3, W.W3[11]),
    dot(a2_0, W.W3[12]) + dot(a2_1, W.W3[13]) + dot(a2_2, W.W3[14]) + dot(a2_3, W.W3[15])));
  half4 a3_hi = lrelu4(W.b3_hi + c_hi + half4(
    dot(a2_0, W.W3[16]) + dot(a2_1, W.W3[17]) + dot(a2_2, W.W3[18]) + dot(a2_3, W.W3[19]),
    dot(a2_0, W.W3[20]) + dot(a2_1, W.W3[21]) + dot(a2_2, W.W3[22]) + dot(a2_3, W.W3[23]),
    dot(a2_0, W.W3[24]) + dot(a2_1, W.W3[25]) + dot(a2_2, W.W3[26]) + dot(a2_3, W.W3[27]),
    dot(a2_0, W.W3[28]) + dot(a2_1, W.W3[29]) + dot(a2_2, W.W3[30]) + dot(a2_3, W.W3[31])));

  float dy_res = (float)(W.b4 + dot(a3_lo, W.W4_lo) + dot(a3_hi, W.W4_hi)) * P.strength;
  delta_out.write(half4((half)clamp(dy_res, -2.0f, 2.0f), 0.0h, 0.0h, 0.0h), gid2);
  dst.write(apply_clean_v3_landing(src, y_tile, y_tent, tid2, gid2, dy_res, P), gid2);
}

// DXM-CleanSR-v4 (default): the landing alone, no CNN residual. Offline on 41 point-sampled
// MetalFX frames vs native (testkit/sr/cleansr_eval): +2.94 dB, where v3 at 0.8 was -0.86 dB.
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
    y_tile[idx] = (half)rgb_to_mulaw_f(float3(src.read(uint2(gx, gy)).rgb));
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
  dst.write(apply_clean_v3_landing(src, y_tile, y_tent, tid2, gid2, 0.0f, P), gid2);
}

// FSR 4.1.2-style temporal reuse pass on jitter.x < 0 frames:
// Skips the 4-layer CNN evaluation (~10 KB SRAM instead of ~12 KB + 0 CNN MACs), reprojects the
// previous frame's neural residual via motion vectors with 2x2 motion-divergence disocclusion gating,
// and runs the full current-frame 4-axis line guard + 7x7 Full-RGB Wide-Tangent AA + [mn, mx] clamp.
kernel void dxm_clean_sr_v3_reuse(texture2d<half,  access::sample> src        [[texture(0)]],
                                  texture2d<half,  access::write>  dst        [[texture(1)]],
                                  texture2d<half,  access::sample> delta_prev [[texture(2)]],
                                  texture2d<float, access::read>   motion     [[texture(3)]],
                                  constant DxmCnnParams &P                    [[buffer(1)]],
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
    y_tile[idx] = (half)rgb_to_mulaw_f(float3(src.read(uint2(gx, gy)).rgb));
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

  float dy_res = 0.0f;
  if (P.mv_w > 0u && P.mv_h > 0u) {
    uint2 mv_max = uint2(P.mv_w - 1u, P.mv_h - 1u);
    uint2 mv_c = min(uint2((float2(gid2) + 0.5f) * float2(P.out_to_mv_x, P.out_to_mv_y)), mv_max);
    float2 mv0 = motion.read(mv_c).xy;
    float2 mvr = motion.read(min(mv_c + uint2(1u, 0u), mv_max)).xy;
    float2 mvd = motion.read(min(mv_c + uint2(0u, 1u), mv_max)).xy;
    float2 scale = float2(P.mv_to_out_x, P.mv_to_out_y);
    float2 disp0 = mv0 * scale;
    if (all(isfinite(disp0))) {
      float2 prev_p = float2(gid2) + 0.5f + disp0;
      if (prev_p.x >= 0.5f && prev_p.y >= 0.5f && prev_p.x <= (float)w - 0.5f && prev_p.y <= (float)h - 0.5f) {
        float div = max(length((mvr - mv0) * scale), length((mvd - mv0) * scale));
        float trust = isfinite(div) ? clamp(1.0f - (div - 0.75f) * 0.8f, 0.0f, 1.0f) : 0.0f;
        constexpr sampler lin_s(coord::pixel, address::clamp_to_edge, filter::linear);
        float cached = (float)delta_prev.sample(lin_s, prev_p).r;
        if (isfinite(cached)) dy_res = cached * trust;
      }
    }
  }
  dst.write(apply_clean_v3_landing(src, y_tile, y_tent, tid2, gid2, dy_res, P), gid2);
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
    y_tile[idx] = (half)rgb_to_mulaw_f(float3(src.read(uint2(gx, gy)).rgb));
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
  float dv = (float)(V.hb + dot(ol, V.hw[0]) + dot(oh, V.hw[1])) * P.strength;

  half4 base = apply_clean_v3_landing(src, y_tile, y_tent, tid2, gid2, 0.0f, P);
  float3 rgb = max(float3(base.rgb), 0.0f);
  float y4 = 0.25f * rgb.r + 0.5f * rgb.g + 0.25f * rgb.b;
  float vn = fast::log2(150.0f * y4 + 1.0f) * kLogScale + clamp(dv, -0.25f, 0.25f) - dxm_checker(y_tile, tid2) * P.clean;
  float yn = (fast::exp2(max(vn, 0.0f) * kInvLogScale) - 1.0f) * (1.0f / 150.0f);
  float3 o = clamp(rgb * ((y4 > 1e-5f) ? yn / y4 : 1.0f), 0.0f, 65000.0f);
  dst.write(half4((half)o.r, (half)o.g, (half)o.b, base.a), gid2);
}

// DXM-SR v6: v5's sep8 luma CNN plus a motion-magnitude input channel
// (log2(1 + |motion| in output px) / 4), trained on static and moving-camera MetalFX pairs
// (testkit/sr/mfxpairs2 + train5.py sep8m). The body is templated on the block count L (3 blocks were
// measured too: not worth it).
struct DxmV6Block { half4 dw[9][2]; half4 dwb[2]; half4 pw[8][2]; half4 pwb[2]; };
struct DxmV6Head { half4 hw[2]; half hb; half pad[3]; };
struct DxmV6W2 { half4 c1[9][2]; half4 c1m[9][2]; half4 c1b[2]; DxmV6Block b[2]; DxmV6Head hd; };

template <uint L, typename W>
static inline void dxm_v6_body(texture2d<half, access::sample> src, texture2d<half, access::write> dst,
                               texture2d<float, access::read> motion, constant W &V, constant DxmCnnParams &P,
                               uint2 tid2, uint2 gid2, uint2 tg2,
                               threadgroup half *y_cnn, threadgroup half *m_cnn, threadgroup half *y_tile, threadgroup half *y_tent,
                               threadgroup half4 *fa_lo, threadgroup half4 *fa_hi, threadgroup half4 *fb_lo, threadgroup half4 *fb_hi) {
  constexpr uint R = L + 1u;          // halo
  constexpr uint T = 16u + 2u * R;    // CNN input tile
  const int w = (int)src.get_width(), h = (int)src.get_height();
  const int base_x = (int)(tg2.x * 16u) - (int)R, base_y = (int)(tg2.y * 16u) - (int)R;
  const uint flat = tid2.y * 16u + tid2.x;
  const bool use_m = P.mv_w > 0u;
  for (uint idx = flat; idx < T * T; idx += 256u) {
    int ly = (int)(idx / T), lx = (int)(idx % T);
    int gx = clamp(base_x + lx, 0, w - 1), gy = clamp(base_y + ly, 0, h - 1);
    y_cnn[idx] = (half)rgb_to_mulaw_f(float3(src.read(uint2(gx, gy)).rgb));
  }
  // motion magnitude once per 2x2 output pixels (the motion field is render resolution anyway)
  constexpr uint TH = T / 2u;
  for (uint idx = flat; idx < TH * TH; idx += 256u) {
    int ly = (int)(idx / TH) * 2, lx = (int)(idx % TH) * 2;
    half m = 0.0h;
    if (use_m) {
      int gx = clamp(base_x + lx, 0, w - 1), gy = clamp(base_y + ly, 0, h - 1);
      uint2 mp = uint2(min((uint)((float)gx * P.out_to_mv_x), P.mv_w - 1u), min((uint)((float)gy * P.out_to_mv_y), P.mv_h - 1u));
      float2 mv = motion.read(mp).xy * float2(P.mv_to_out_x, P.mv_to_out_y);
      m = (half)min(fast::log2(1.0f + length(mv)) * 0.25f, 2.0f);
    }
    uint q = (uint)ly * T + (uint)lx;
    m_cnn[q] = m; m_cnn[q + 1u] = m; m_cnn[q + T] = m; m_cnn[q + T + 1u] = m;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  // the v4 landing's 22x22 luma tile (halo 3) and 20x20 tent
  for (uint idx = flat; idx < 484u; idx += 256u) {
    uint ly = idx / 22u, lx = idx % 22u; y_tile[idx] = y_cnn[(ly + R - 3u) * T + lx + R - 3u];
  }
  // layer 1 (3x3, 2 -> 8) on (T-2)^2
  constexpr uint T1 = T - 2u;
  for (uint idx = flat; idx < T1 * T1; idx += 256u) {
    uint r = (idx / T1) * T + idx % T1;
    half4 sl = V.c1b[0], sh = V.c1b[1];
    for (uint k = 0; k < 9u; k++) {
      uint q = r + (k / 3u) * T + k % 3u;
      sl = fma(half4(y_cnn[q]), V.c1[k][0], sl); sh = fma(half4(y_cnn[q]), V.c1[k][1], sh);
      sl = fma(half4(m_cnn[q]), V.c1m[k][0], sl); sh = fma(half4(m_cnn[q]), V.c1m[k][1], sh);
    }
    fa_lo[idx] = lrelu4(sl); fa_hi[idx] = lrelu4(sh);
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  for (uint idx = flat; idx < 400u; idx += 256u) {
    uint r = (idx / 20u) * 22u + idx % 20u;
    half t[9] = {y_tile[r], y_tile[r + 1u], y_tile[r + 2u], y_tile[r + 22u], y_tile[r + 23u], y_tile[r + 24u],
                 y_tile[r + 44u], y_tile[r + 45u], y_tile[r + 46u]};
    y_tent[idx] = ((t[0] + 2.0h * t[1] + t[2]) + 2.0h * (t[3] + 2.0h * t[4] + t[5]) + (t[6] + 2.0h * t[7] + t[8])) * 0.0625h;
  }
  // middle blocks in threadgroup memory, ping-pong a -> b -> a
  uint S = T1;
  threadgroup half4 *in_lo = fa_lo, *in_hi = fa_hi, *out_lo = fb_lo, *out_hi = fb_hi;
  for (uint b = 0; b + 1u < L; b++) {
    const uint S2 = S - 2u;
    for (uint idx = flat; idx < S2 * S2; idx += 256u) {
      uint r = (idx / S2) * S + idx % S2;
      half4 dl = V.b[b].dwb[0], dh = V.b[b].dwb[1];
      for (uint k = 0; k < 9u; k++) { uint q = r + (k / 3u) * S + k % 3u; dl = fma(in_lo[q], V.b[b].dw[k][0], dl); dh = fma(in_hi[q], V.b[b].dw[k][1], dh); }
      half4 ol, oh; v5_pw(dl, dh, V.b[b].pw, V.b[b].pwb, ol, oh);
      out_lo[idx] = ol; out_hi[idx] = oh;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    threadgroup half4 *t0 = in_lo, *t1 = in_hi; in_lo = out_lo; in_hi = out_hi; out_lo = t0; out_hi = t1; S = S2;
  }
  if ((int)gid2.x >= w || (int)gid2.y >= h) return;
  // last block + head in registers (S == 18)
  uint r = tid2.y * S + tid2.x;
  half4 dl = V.b[L - 1u].dwb[0], dh = V.b[L - 1u].dwb[1];
  for (uint k = 0; k < 9u; k++) { uint q = r + (k / 3u) * S + k % 3u; dl = fma(in_lo[q], V.b[L - 1u].dw[k][0], dl); dh = fma(in_hi[q], V.b[L - 1u].dw[k][1], dh); }
  half4 ol, oh; v5_pw(dl, dh, V.b[L - 1u].pw, V.b[L - 1u].pwb, ol, oh);
  float dv = (float)(V.hd.hb + dot(ol, V.hd.hw[0]) + dot(oh, V.hd.hw[1])) * P.strength;

  half4 base = apply_clean_v3_landing(src, y_tile, y_tent, tid2, gid2, 0.0f, P);
  float3 rgb = max(float3(base.rgb), 0.0f);
  float y4 = 0.25f * rgb.r + 0.5f * rgb.g + 0.25f * rgb.b;
  float vn = fast::log2(150.0f * y4 + 1.0f) * kLogScale + clamp(dv, -0.25f, 0.25f) - dxm_checker(y_tile, tid2) * P.clean;
  float yn = (fast::exp2(max(vn, 0.0f) * kInvLogScale) - 1.0f) * (1.0f / 150.0f);
  float3 o = clamp(rgb * ((y4 > 1e-5f) ? yn / y4 : 1.0f), 0.0f, 65000.0f);
  dst.write(half4((half)o.r, (half)o.g, (half)o.b, base.a), gid2);
}

kernel void dxm_clean_sr_v6(texture2d<half, access::sample> src [[texture(0)]], texture2d<half, access::write> dst [[texture(1)]],
                            texture2d<float, access::read> motion [[texture(3)]],
                            constant DxmV6W2 &V [[buffer(0)]], constant DxmCnnParams &P [[buffer(1)]],
                            uint2 tid2 [[thread_position_in_threadgroup]], uint2 gid2 [[thread_position_in_grid]], uint2 tg2 [[threadgroup_position_in_grid]]) {
  threadgroup half y_cnn[22 * 22], m_cnn[22 * 22], y_tile[22 * 22], y_tent[20 * 20];
  threadgroup half4 fa_lo[20 * 20], fa_hi[20 * 20], fb_lo[18 * 18], fb_hi[18 * 18];
  dxm_v6_body<2u>(src, dst, motion, V, P, tid2, gid2, tg2, y_cnn, m_cnn, y_tile, y_tent, fa_lo, fa_hi, fb_lo, fb_hi);
}
)";

struct DxmCnnState {
  id<MTLComputePipelineState> pso;
  id<MTLComputePipelineState> pso_reuse;
  id<MTLComputePipelineState> pso_v4;
  id<MTLComputePipelineState> pso_v5;
  id<MTLComputePipelineState> pso_v6;
  id<MTLBuffer> weights_v5;
  id<MTLBuffer> weights_v5n; // the same net trained with game-like render noise (default; D3D12MTL_MFX_NN_W=0 = clean-pair weights)
  id<MTLBuffer> weights_v6;
  id<MTLBuffer> weights;
  struct Scratch {
    MTLPixelFormat fmt;
    NSUInteger w, h;
    id<MTLTexture> mfx_out, cnn_out, cnn_delta;
    bool delta_valid = false;
    bool prev_reused = false;
    float prev_pre_exp = 1.0f;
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
      BERR("DXM-CleanSR-v3 library compile failed: %s", err.localizedDescription.UTF8String);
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
    st->pso = make_pso(@"dxm_clean_sr_v3");
    st->pso_reuse = make_pso(@"dxm_clean_sr_v3_reuse");
    st->pso_v4 = make_pso(@"dxm_clean_sr_v4");
    st->pso_v5 = make_pso(@"dxm_clean_sr_v5");
    st->pso_v6 = make_pso(@"dxm_clean_sr_v6");
    if (!st->pso || !st->pso_v4) {
      BERR("DXM-CleanSR-v3 PSO compile failed: %s", err.localizedDescription.UTF8String);
      by_dev[d] = st;
      return nullptr;
    }
    st->weights = [d->mtl newBufferWithBytes:kDxmCleanV3WeightsBits
                                      length:sizeof(kDxmCleanV3WeightsBits)
                                     options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
    d->add(st->weights);
    st->weights_v5 = [d->mtl newBufferWithBytes:kDxmV5WeightsBits
                                         length:sizeof(kDxmV5WeightsBits)
                                        options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
    d->add(st->weights_v5);
    st->weights_v5n = [d->mtl newBufferWithBytes:kDxmV5nWeightsBits
                                          length:sizeof(kDxmV5nWeightsBits)
                                         options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
    d->add(st->weights_v5n);
    st->weights_v6 = [d->mtl newBufferWithBytes:kDxmV6WeightsBits
                                         length:sizeof(kDxmV6WeightsBits)
                                        options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
    d->add(st->weights_v6);
    by_dev[d] = st;
    BLOG("DXM-SR pipelines ready (v3 %zu B weights; v5 %s, v6 %s)", sizeof(kDxmCleanV3WeightsBits),
         st->pso_v5 ? "ok" : "FAILED", st->pso_v6 ? "ok" : "FAILED");
  }
  if (!st->pso || !st->weights) return nullptr;

  id<MTL4ArgumentTable> qa = st->q_args[q];
  if (!qa) {
    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
    atd.maxTextureBindCount = 4;
    atd.maxBufferBindCount = 2;
    NSError *err = nil;
    qa = [d->mtl newArgumentTableWithDescriptor:atd error:&err];
    if (!qa) return nullptr;
    st->q_args[q] = qa;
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

  MTLTextureDescriptor *dd =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float width:w height:h mipmapped:NO];
  dd.storageMode = MTLStorageModePrivate;
  dd.hazardTrackingMode = MTLHazardTrackingModeUntracked;
  dd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
  id<MTLTexture> t_delta = [d->mtl newTextureWithDescriptor:dd];
  if (!t_mfx || !t_cnn || !t_delta) return nullptr;
  d->add(t_mfx);
  d->add(t_cnn);
  d->add(t_delta);
  if (st->scratch.size() >= 4) st->scratch.erase(st->scratch.begin());
  st->scratch.push_back({fmt, w, h, t_mfx, t_cnn, t_delta});
  *scratch_out = &st->scratch.back();
  *args_out = qa;
  return st;
}

} // namespace
