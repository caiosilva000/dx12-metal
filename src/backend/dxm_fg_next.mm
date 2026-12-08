// SPDX-License-Identifier: LGPL-2.1-or-later
// DXM-FG Next v3.2 — Built-in Apple Silicon Metal 4 Neural Frame Generation Runtime.
#include "dxm_fg_next.hpp"

#include <algorithm>
#include <cstring>
#include <initializer_list>
#include <utility>
#include <vector>

namespace d3d12mtl::backend {
namespace {

#include "dxm_fg_next_weights.inc"

static_assert(sizeof(kDxmFgNextWeights) == 2008u * sizeof(uint16_t), "DXM-FG Next weight table size");

NSString *const kDxmFgNextShaderSource = @R"(
#include <metal_stdlib>
using namespace metal;

#define DXM_FG_OFF_Q1_DW   0u
#define DXM_FG_OFF_Q1_PW   144u
#define DXM_FG_OFF_Q1_B    400u
#define DXM_FG_OFF_Q2_DW   416u
#define DXM_FG_OFF_Q2_PW   560u
#define DXM_FG_OFF_Q2_B    816u
#define DXM_FG_OFF_Q3_DW   832u
#define DXM_FG_OFF_Q3_PW   976u
#define DXM_FG_OFF_Q3_B    1232u
#define DXM_FG_OFF_QH_W    1248u
#define DXM_FG_OFF_QH_B    1376u
#define DXM_FG_OFF_H1_DW   1384u
#define DXM_FG_OFF_H1_PW   1492u
#define DXM_FG_OFF_H1_B    1684u
#define DXM_FG_OFF_HH_W    1700u
#define DXM_FG_OFF_HH_B    1828u
#define DXM_FG_OFF_S1_W    1836u
#define DXM_FG_OFF_S1_B    1964u
#define DXM_FG_OFF_SH_W    1972u
#define DXM_FG_OFF_SH_B    2004u

struct DxmFgParams {
    uint  width;
    uint  height;
    uint  hw;
    uint  hh;
    uint  qw;
    uint  qh;
    uint  depth_rev;
    uint  flags;
    float alpha;
    float mv_scale_x;
    float mv_scale_y;
    float hud_thresh;
};

constant sampler kLinClamp(coord::pixel, filter::linear, address::clamp_to_edge);

inline float norm_log_depth(float z, uint rev) {
    float zc = isfinite(z) ? clamp(z, 0.0f, 1.0f) : (rev ? 0.0f : 1.0f);
    float near_z = rev ? zc : (1.0f - zc);
    return 1.0f - log2(1.0f + 1023.0f * near_z) * 0.1f;
}

inline float luma3(float3 c) {
    return dot(c, float3(0.299f, 0.587f, 0.114f));
}

inline half4 lrelu4(half4 x) {
    return select(x * half(0.1h), x, x >= half4(0.0h));
}

inline float sigmoid_f(float x) {
    return 1.0f / (1.0f + exp(-clamp(x, -16.0f, 16.0f)));
}

inline float safe_tanh(float x) {
    return tanh(clamp(x, -10.0f, 10.0f));
}

inline float2 safe_tanh2(float2 x) {
    return tanh(clamp(x, float2(-10.0f), float2(10.0f)));
}

inline half3 safe_tanh_h3(half3 x) {
    return half3(tanh(clamp(float3(x), float3(-10.0f), float3(10.0f))));
}

inline float4 sample_px(texture2d<float, access::sample> t, float2 px) {
    float2 hi = float2(float(t.get_width() - 1), float(t.get_height() - 1));
    return t.sample(kLinClamp, clamp(px, float2(0.0f), hi) + 0.5f);
}

// Stage 1a: Half-res color + foreground-depth-dilated backward flow mv10
kernel void fg_prepare_half(
    texture2d<float, access::sample> color0  [[texture(0)]],
    texture2d<float, access::sample> color1  [[texture(1)]],
    texture2d<float, access::read>   depth0  [[texture(2)]],
    texture2d<float, access::read>   depth1  [[texture(3)]],
    texture2d<float, access::read>   motion1 [[texture(4)]],
    texture2d<half,  access::write>  h_img0  [[texture(5)]],
    texture2d<half,  access::write>  h_img1  [[texture(6)]],
    texture2d<half,  access::write>  h_mv10  [[texture(7)]],
    constant DxmFgParams &p                  [[buffer(0)]],
    uint2 gid                                [[thread_position_in_grid]])
{
    if (gid.x >= p.hw || gid.y >= p.hh) return;

    float2 fc = float2(gid) * 2.0f + 0.5f;
    float3 c0 = clamp(sample_px(color0, fc).rgb, 0.0f, 1.0f);
    float3 c1 = clamp(sample_px(color1, fc).rgb, 0.0f, 1.0f);

    uint2 hi = uint2(p.width - 1u, p.height - 1u);
    uint2 b = gid * 2u;
    uint2 p00 = min(b, hi), p10 = min(b + uint2(1u, 0u), hi);
    uint2 p01 = min(b + uint2(0u, 1u), hi), p11 = min(b + uint2(1u, 1u), hi);

    float ld0 = min(min(norm_log_depth(depth0.read(p00).x, p.depth_rev),
                        norm_log_depth(depth0.read(p10).x, p.depth_rev)),
                    min(norm_log_depth(depth0.read(p01).x, p.depth_rev),
                        norm_log_depth(depth0.read(p11).x, p.depth_rev)));

    float d00 = norm_log_depth(depth1.read(p00).x, p.depth_rev);
    float d10 = norm_log_depth(depth1.read(p10).x, p.depth_rev);
    float d01 = norm_log_depth(depth1.read(p01).x, p.depth_rev);
    float d11 = norm_log_depth(depth1.read(p11).x, p.depth_rev);

    float best_ld1 = d00;
    uint2 best_c = p00;
    if (d10 < best_ld1) { best_ld1 = d10; best_c = p10; }
    if (d01 < best_ld1) { best_ld1 = d01; best_c = p01; }
    if (d11 < best_ld1) { best_ld1 = d11; best_c = p11; }

    float2 mv = motion1.read(best_c).xy;
    mv = select(mv, float2(0.0f), !isfinite(mv)) * float2(p.mv_scale_x, p.mv_scale_y);

    h_img0.write(half4(half3(c0), half(ld0)), gid);
    h_img1.write(half4(half3(c1), half(best_ld1)), gid);
    h_mv10.write(half4(half2(mv * 0.5f), half(0.0h), half(0.0h)), gid);
}

// Stage 1b: Atomic-free geometric forward flow mv01 + 4-ch physics/occlusion cues
kernel void fg_init_cues_half(
    texture2d<float, access::sample> h_img0  [[texture(0)]],
    texture2d<float, access::sample> h_img1  [[texture(1)]],
    texture2d<float, access::sample> h_mv10  [[texture(2)]],
    texture2d<half,  access::write>  h_mv    [[texture(3)]],
    texture2d<half,  access::write>  h_cue   [[texture(4)]],
    constant DxmFgParams &p                  [[buffer(0)]],
    uint2 gid                                [[thread_position_in_grid]])
{
    if (gid.x >= p.hw || gid.y >= p.hh) return;

    float2 pos = float2(gid);
    float4 i0 = h_img0.read(gid);
    float4 i1 = h_img1.read(gid);
    float2 mv10 = h_mv10.read(gid).xy;

    float4 w0 = sample_px(h_img0, pos + mv10);
    float3 d_b = abs(i1.rgb - w0.rgb);
    float err_b = clamp((d_b.x + d_b.y + d_b.z) * (4.0f / 3.0f), 0.0f, 1.0f);
    float doccl = safe_tanh(6.0f * (i1.w - w0.w));

    float2 cands[4];
    cands[0] = -mv10;
    cands[1] = -sample_px(h_mv10, pos - mv10).xy;
    cands[2] = -sample_px(h_mv10, pos - 0.5f * mv10).xy;
    cands[3] = float2(0.0f);

    float best_e = 1e9f;
    float best_rgb = 1e9f;
    float2 mv01 = cands[0];
    for (int k = 0; k < 4; ++k) {
        float4 s1 = sample_px(h_img1, pos + cands[k]);
        float3 diff = abs(i0.rgb - s1.rgb);
        float rgb_e = (diff.x + diff.y + diff.z) * (1.0f / 3.0f);
        float e = rgb_e + 2.0f * abs(i0.w - s1.w);
        if (e < best_e) {
            best_e = e;
            best_rgb = rgb_e;
            mv01 = cands[k];
        }
    }
    float err_f = clamp(best_rgb * 4.0f, 0.0f, 1.0f);

    float2 mv10_at_1 = sample_px(h_mv10, pos + mv01).xy;
    float fb_err = safe_tanh(0.35f * length(mv01 + mv10_at_1));

    h_mv.write(half4(half2(mv10), half2(mv01)), gid);
    h_cue.write(half4(half(err_b), half(err_f), half(fb_err), half(doccl)), gid);
}

// Stage 1c: Downsample half -> quarter + guarded visual MV repair + 16-ch pack
inline float2 q_to_h(int qx, int qy, uint qw, uint qh) {
    return float2(float(clamp(qx, 0, int(qw) - 1)), float(clamp(qy, 0, int(qh) - 1))) * 2.0f + 0.5f;
}

kernel void fg_down_quarter(
    texture2d<float, access::sample> h_img0  [[texture(0)]],
    texture2d<float, access::sample> h_img1  [[texture(1)]],
    texture2d<float, access::sample> h_mv    [[texture(2)]],
    texture2d<float, access::sample> h_cue   [[texture(3)]],
    texture2d<half,  access::write>  q_mv_in [[texture(4)]],
    device half4                    *q_in    [[buffer(0)]],
    constant DxmFgParams &p                  [[buffer(1)]],
    uint2 gid                                [[thread_position_in_grid]])
{
    if (gid.x >= p.qw || gid.y >= p.qh) return;

    int qx = int(gid.x), qy = int(gid.y);
    float2 hc = float2(gid) * 2.0f + 0.5f;
    float4 i0 = sample_px(h_img0, hc);
    float4 i1 = sample_px(h_img1, hc);
    float4 mv_h = sample_px(h_mv, hc);
    float4 cue = sample_px(h_cue, hc);

    float2 raw10_q = mv_h.xy * 0.5f;
    float2 raw01_q = mv_h.zw * 0.5f;
    float2 mv10_q = raw10_q;
    float2 mv01_q = raw01_q;

    float2 wpos = hc + mv_h.xy;
    bool in_b = (wpos.x >= 2.0f && wpos.x <= float(p.hw) - 3.0f && wpos.y >= 2.0f && wpos.y <= float(p.hh) - 3.0f);
    if (in_b && cue.x > 0.16f && abs(cue.w) < 0.15f && length(mv_h.xy) < 8.0f) {
        const int ox[5] = {0, -1, 1, 0, 0};
        const int oy[5] = {0, 0, 0, -1, 1};
        float3 t1[5];
        float orig_cost = 0.0f;
        for (int k = 0; k < 5; ++k) {
            float2 hp = q_to_h(qx + ox[k], qy + oy[k], p.qw, p.qh);
            t1[k] = sample_px(h_img1, hp).rgb;
            float3 s0 = sample_px(h_img0, hp + mv_h.xy).rgb;
            float3 d = abs(t1[k] - s0);
            orig_cost += (d.x + d.y + d.z);
        }
        orig_cost *= (1.0f / 15.0f);

        float best_c = 1e9f;
        int best_dx = 0, best_dy = 0;
        for (int dy = -4; dy <= 4; dy += 2) {
            for (int dx = -4; dx <= 4; dx += 2) {
                float c = 0.0f;
                for (int k = 0; k < 5; ++k) {
                    float3 s0 = sample_px(h_img0, q_to_h(qx + ox[k] + dx, qy + oy[k] + dy, p.qw, p.qh)).rgb;
                    float3 d = abs(t1[k] - s0);
                    c += (d.x + d.y + d.z);
                }
                c = c * (1.0f / 15.0f) + 0.002f * float(abs(dx) + abs(dy));
                if (c < best_c) { best_c = c; best_dx = dx; best_dy = dy; }
            }
        }
        float fine_c = 1e9f;
        int fine_dx = best_dx, fine_dy = best_dy;
        for (int dy1 = -1; dy1 <= 1; ++dy1) {
            for (int dx1 = -1; dx1 <= 1; ++dx1) {
                int cx = best_dx + dx1, cy = best_dy + dy1;
                float c = 0.0f;
                for (int k = 0; k < 5; ++k) {
                    float3 s0 = sample_px(h_img0, q_to_h(qx + ox[k] + cx, qy + oy[k] + cy, p.qw, p.qh)).rgb;
                    float3 d = abs(t1[k] - s0);
                    c += (d.x + d.y + d.z);
                }
                c = c * (1.0f / 15.0f) + 0.002f * float(abs(cx) + abs(cy));
                if (c < fine_c) { fine_c = c; fine_dx = cx; fine_dy = cy; }
            }
        }
        if (fine_c < orig_cost * 0.50f - 0.025f) {
            mv10_q = float2(float(fine_dx), float(fine_dy));
            if (cue.y > 0.16f) mv01_q = -mv10_q;
        }
    }

    float3 w0_q = sample_px(h_img0, hc + mv10_q * 2.0f).rgb;
    float3 r_w = i1.rgb - w0_q;
    float3 r_t = i1.rgb - i0.rgb;
    float2 nm10 = safe_tanh2(mv10_q * 0.125f);
    float2 nm01 = safe_tanh2(mv01_q * 0.125f);

    q_mv_in.write(half4(half2(mv10_q - raw10_q), half2(mv01_q - raw01_q)), gid);

    uint base = (gid.y * p.qw + gid.x) * 4u;
    q_in[base + 0u] = half4(half(r_w.x), half(r_w.y), half(r_w.z), half(r_t.x));
    q_in[base + 1u] = half4(half(r_t.y), half(r_t.z), half(nm10.x), half(nm10.y));
    q_in[base + 2u] = half4(half(nm01.x), half(nm01.y), half(cue.x), half(cue.y));
    q_in[base + 3u] = half4(half(cue.z), half(cue.w), half(luma3(i0.rgb)), half(luma3(i1.rgb)));
}

inline void pw16_16(half4 in0, half4 in1, half4 in2, half4 in3,
                    constant half4 *pw, constant half4 *b,
                    thread half4 &o0, thread half4 &o1, thread half4 &o2, thread half4 &o3) {
    half a[16];
    for (uint oc = 0; oc < 16; ++oc) {
        uint wo = oc * 4u;
        a[oc] = dot(in0, pw[wo + 0u]) + dot(in1, pw[wo + 1u])
              + dot(in2, pw[wo + 2u]) + dot(in3, pw[wo + 3u]);
    }
    o0 = lrelu4(half4(a[0],  a[1],  a[2],  a[3])  + b[0]);
    o1 = lrelu4(half4(a[4],  a[5],  a[6],  a[7])  + b[1]);
    o2 = lrelu4(half4(a[8],  a[9],  a[10], a[11]) + b[2]);
    o3 = lrelu4(half4(a[12], a[13], a[14], a[15]) + b[3]);
}

// Stage 2a: Quarter-Res DW 3x3 (dil=1) + PW 16->16
kernel void fg_q_conv1(
    const device half4 *q_in [[buffer(0)]],
    device half4       *q_f1 [[buffer(1)]],
    constant half      *W    [[buffer(2)]],
    constant DxmFgParams &p  [[buffer(3)]],
    uint2 gid                [[thread_position_in_grid]])
{
    if (gid.x >= p.qw || gid.y >= p.qh) return;
    constant half4 *dw = (constant half4 *)(W + DXM_FG_OFF_Q1_DW);
    constant half4 *pw = (constant half4 *)(W + DXM_FG_OFF_Q1_PW);
    constant half4 *b  = (constant half4 *)(W + DXM_FG_OFF_Q1_B);

    int x = int(gid.x), y = int(gid.y);
    int wmax = int(p.qw) - 1, hmax = int(p.qh) - 1;
    half4 d0 = half4(0.0h), d1 = half4(0.0h), d2 = half4(0.0h), d3 = half4(0.0h);

    for (int ky = -1; ky <= 1; ++ky) {
        int yy = clamp(y + ky, 0, hmax);
        for (int kx = -1; kx <= 1; ++kx) {
            int xx = clamp(x + kx, 0, wmax);
            uint k = uint((ky + 1) * 3 + (kx + 1)) * 4u;
            uint idx = (uint(yy) * p.qw + uint(xx)) * 4u;
            d0 = fma(q_in[idx + 0u], dw[k + 0u], d0);
            d1 = fma(q_in[idx + 1u], dw[k + 1u], d1);
            d2 = fma(q_in[idx + 2u], dw[k + 2u], d2);
            d3 = fma(q_in[idx + 3u], dw[k + 3u], d3);
        }
    }

    half4 o0, o1, o2, o3;
    pw16_16(d0, d1, d2, d3, pw, b, o0, o1, o2, o3);
    uint ob = (gid.y * p.qw + gid.x) * 4u;
    q_f1[ob + 0u] = o0; q_f1[ob + 1u] = o1; q_f1[ob + 2u] = o2; q_f1[ob + 3u] = o3;
}

// Stage 2b: Quarter-Res Multi-Scale DW (dil=1,2) + PW 16->16 + residual
kernel void fg_q_conv2(
    const device half4 *q_f1 [[buffer(0)]],
    device half4       *q_f2 [[buffer(1)]],
    constant half      *W    [[buffer(2)]],
    constant DxmFgParams &p  [[buffer(3)]],
    uint2 gid                [[thread_position_in_grid]])
{
    if (gid.x >= p.qw || gid.y >= p.qh) return;
    constant half4 *dw = (constant half4 *)(W + DXM_FG_OFF_Q2_DW);
    constant half4 *pw = (constant half4 *)(W + DXM_FG_OFF_Q2_PW);
    constant half4 *b  = (constant half4 *)(W + DXM_FG_OFF_Q2_B);

    int x = int(gid.x), y = int(gid.y);
    int wmax = int(p.qw) - 1, hmax = int(p.qh) - 1;
    half4 d0 = half4(0.0h), d1 = half4(0.0h), d2 = half4(0.0h), d3 = half4(0.0h);

    for (int ky = -1; ky <= 1; ++ky) {
        int y1 = clamp(y + ky, 0, hmax);
        int y2 = clamp(y + ky * 2, 0, hmax);
        for (int kx = -1; kx <= 1; ++kx) {
            int x1 = clamp(x + kx, 0, wmax);
            int x2 = clamp(x + kx * 2, 0, wmax);
            uint k = uint((ky + 1) * 3 + (kx + 1)) * 4u;
            uint i1 = (uint(y1) * p.qw + uint(x1)) * 4u;
            uint i2 = (uint(y2) * p.qw + uint(x2)) * 4u;
            d0 = fma(q_f1[i1 + 0u], dw[k + 0u], d0);
            d1 = fma(q_f1[i1 + 1u], dw[k + 1u], d1);
            d2 = fma(q_f1[i2 + 2u], dw[k + 2u], d2);
            d3 = fma(q_f1[i2 + 3u], dw[k + 3u], d3);
        }
    }

    half4 o0, o1, o2, o3;
    pw16_16(d0, d1, d2, d3, pw, b, o0, o1, o2, o3);
    uint ob = (gid.y * p.qw + gid.x) * 4u;
    q_f2[ob + 0u] = o0 + q_f1[ob + 0u];
    q_f2[ob + 1u] = o1 + q_f1[ob + 1u];
    q_f2[ob + 2u] = o2 + q_f1[ob + 2u];
    q_f2[ob + 3u] = o3 + q_f1[ob + 3u];
}

// Stage 2c: Quarter-Res Multi-Scale DW (dil=1,4) + PW 16->16 + res -> 1x1 Head (16->8)
kernel void fg_q_conv3_head(
    const device half4 *q_f2                 [[buffer(0)]],
    constant half      *W                    [[buffer(1)]],
    constant DxmFgParams &p                  [[buffer(2)]],
    texture2d<float, access::read>  q_mv_in  [[texture(0)]],
    texture2d<half,  access::write> q_mv_ref [[texture(1)]],
    texture2d<half,  access::write> q_occ_ctx[[texture(2)]],
    uint2 gid                                [[thread_position_in_grid]])
{
    if (gid.x >= p.qw || gid.y >= p.qh) return;
    constant half4 *dw = (constant half4 *)(W + DXM_FG_OFF_Q3_DW);
    constant half4 *pw = (constant half4 *)(W + DXM_FG_OFF_Q3_PW);
    constant half4 *b  = (constant half4 *)(W + DXM_FG_OFF_Q3_B);
    constant half4 *wh = (constant half4 *)(W + DXM_FG_OFF_QH_W);
    constant half  *bh = W + DXM_FG_OFF_QH_B;

    int x = int(gid.x), y = int(gid.y);
    int wmax = int(p.qw) - 1, hmax = int(p.qh) - 1;
    half4 d0 = half4(0.0h), d1 = half4(0.0h), d2 = half4(0.0h), d3 = half4(0.0h);

    for (int ky = -1; ky <= 1; ++ky) {
        int y1 = clamp(y + ky, 0, hmax);
        int y4 = clamp(y + ky * 4, 0, hmax);
        for (int kx = -1; kx <= 1; ++kx) {
            int x1 = clamp(x + kx, 0, wmax);
            int x4 = clamp(x + kx * 4, 0, wmax);
            uint k = uint((ky + 1) * 3 + (kx + 1)) * 4u;
            uint i1 = (uint(y1) * p.qw + uint(x1)) * 4u;
            uint i4 = (uint(y4) * p.qw + uint(x4)) * 4u;
            d0 = fma(q_f2[i1 + 0u], dw[k + 0u], d0);
            d1 = fma(q_f2[i1 + 1u], dw[k + 1u], d1);
            d2 = fma(q_f2[i4 + 2u], dw[k + 2u], d2);
            d3 = fma(q_f2[i4 + 3u], dw[k + 3u], d3);
        }
    }

    half4 o0, o1, o2, o3;
    pw16_16(d0, d1, d2, d3, pw, b, o0, o1, o2, o3);
    uint ob = (gid.y * p.qw + gid.x) * 4u;
    o0 += q_f2[ob + 0u]; o1 += q_f2[ob + 1u]; o2 += q_f2[ob + 2u]; o3 += q_f2[ob + 3u];

    float head[8];
    for (uint oc = 0; oc < 8; ++oc) {
        uint wo = oc * 4u;
        head[oc] = float(bh[oc] + dot(o0, wh[wo + 0u]) + dot(o1, wh[wo + 1u])
                                + dot(o2, wh[wo + 2u]) + dot(o3, wh[wo + 3u]));
    }

    float4 mv_in = q_mv_in.read(gid);
    float2 mv10_ref = mv_in.xy + 8.0f * safe_tanh2(float2(head[0], head[1]));
    float2 mv01_ref = mv_in.zw + 8.0f * safe_tanh2(float2(head[2], head[3]));
    q_mv_ref.write(half4(half2(mv10_ref), half2(mv01_ref)), gid);
    q_occ_ctx.write(half4(half(sigmoid_f(head[4])), half(sigmoid_f(head[5])),
                          half(safe_tanh(head[6])), half(safe_tanh(head[7]))), gid);
}

// Stage 3: Half-Res Edge-Sharp Refiner (SRAM-fused DW 3x3 + PW 12->16->8 + depth-edge/photometric mv_gate)
kernel void fg_refine_half(
    texture2d<float, access::sample> h_img0    [[texture(0)]],
    texture2d<float, access::sample> h_img1    [[texture(1)]],
    texture2d<float, access::sample> h_mv_init [[texture(2)]],
    texture2d<float, access::sample> q_mv_ref  [[texture(3)]],
    texture2d<float, access::sample> q_occ_ctx [[texture(4)]],
    texture2d<half,  access::write>  h_mv_out  [[texture(5)]],
    texture2d<half,  access::write>  h_occ_out [[texture(6)]],
    constant half *W                           [[buffer(0)]],
    constant DxmFgParams &p                    [[buffer(1)]],
    uint2 gid                                  [[thread_position_in_grid]],
    uint2 tid                                  [[thread_position_in_threadgroup]],
    uint2 tgid                                 [[threadgroup_position_in_grid]])
{
    threadgroup half4 tile[18 * 18 * 3];

    int2 origin = int2(tgid * 16u) - 1;
    int2 hmax = int2(int(p.hw) - 1, int(p.hh) - 1);
    uint lin = tid.y * 16u + tid.x;

    for (uint idx = lin; idx < 324u; idx += 256u) {
        int ty = int(idx / 18u);
        int tx = int(idx % 18u);
        int2 hp = clamp(origin + int2(tx, ty), int2(0), hmax);
        float2 fhp = float2(hp);
        float2 qp = fhp * 0.5f - 0.25f;

        float4 i0 = h_img0.read(uint2(hp));
        float4 i1 = h_img1.read(uint2(hp));
        float4 mv_i = h_mv_init.read(uint2(hp));
        float4 qmv_delta = sample_px(q_mv_ref, qp) * 2.0f;
        float4 qmv = mv_i + qmv_delta;
        float4 qoc = sample_px(q_occ_ctx, qp);

        float3 w0 = sample_px(h_img0, fhp + qmv.xy).rgb;
        float3 w1 = sample_px(h_img1, fhp + qmv.zw).rgb;
        float3 r0 = i1.rgb - w0;
        float3 r1 = i0.rgb - w1;
        float2 dmv = safe_tanh2(qmv_delta.xy * 0.25f);

        uint tb = idx * 3u;
        tile[tb + 0u] = half4(half(r0.x), half(r0.y), half(r0.z), half(r1.x));
        tile[tb + 1u] = half4(half(r1.y), half(r1.z), half(dmv.x), half(dmv.y));
        tile[tb + 2u] = half4(qoc);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (gid.x >= p.hw || gid.y >= p.hh) return;

    constant half4 *dw = (constant half4 *)(W + DXM_FG_OFF_H1_DW);
    constant half4 *pw = (constant half4 *)(W + DXM_FG_OFF_H1_PW);
    constant half4 *b  = (constant half4 *)(W + DXM_FG_OFF_H1_B);
    constant half4 *wh = (constant half4 *)(W + DXM_FG_OFF_HH_W);
    constant half  *bh = W + DXM_FG_OFF_HH_B;

    half4 d0 = half4(0.0h), d1 = half4(0.0h), d2 = half4(0.0h);
    int cx = int(tid.x) + 1;
    int cy = int(tid.y) + 1;
    for (int ky = -1; ky <= 1; ++ky) {
        for (int kx = -1; kx <= 1; ++kx) {
            uint k = uint((ky + 1) * 3 + (kx + 1)) * 3u;
            uint tb = uint((cy + ky) * 18 + (cx + kx)) * 3u;
            d0 = fma(tile[tb + 0u], dw[k + 0u], d0);
            d1 = fma(tile[tb + 1u], dw[k + 1u], d1);
            d2 = fma(tile[tb + 2u], dw[k + 2u], d2);
        }
    }

    half a[16];
    for (uint oc = 0; oc < 16; ++oc) {
        uint wo = oc * 3u;
        a[oc] = dot(d0, pw[wo + 0u]) + dot(d1, pw[wo + 1u]) + dot(d2, pw[wo + 2u]);
    }
    half4 f0 = lrelu4(half4(a[0],  a[1],  a[2],  a[3])  + b[0]);
    half4 f1 = lrelu4(half4(a[4],  a[5],  a[6],  a[7])  + b[1]);
    half4 f2 = lrelu4(half4(a[8],  a[9],  a[10], a[11]) + b[2]);
    half4 f3 = lrelu4(half4(a[12], a[13], a[14], a[15]) + b[3]);

    float head[8];
    for (uint oc = 0; oc < 8; ++oc) {
        uint wo = oc * 4u;
        head[oc] = float(bh[oc] + dot(f0, wh[wo + 0u]) + dot(f1, wh[wo + 1u])
                                + dot(f2, wh[wo + 2u]) + dot(f3, wh[wo + 3u]));
    }

    float2 qp = float2(gid) * 0.5f - 0.25f;
    float2 fhp = float2(gid);
    float4 mv_i = h_mv_init.read(gid);
    float4 qmv_delta = sample_px(q_mv_ref, qp) * 2.0f;
    float4 qmv = mv_i + qmv_delta;
    float4 qoc = sample_px(q_occ_ctx, qp);

    float2 wp0 = fhp + mv_i.xy;
    bool oob_i = (wp0.x < 1.0f || wp0.x > float(p.hw) - 2.0f || wp0.y < 1.0f || wp0.y > float(p.hh) - 2.0f);
    float4 i1_here = h_img1.read(gid);
    float d_c = i1_here.w;
    float4 w0_i = sample_px(h_img0, wp0);
    uint xl = gid.x > 0u ? gid.x - 1u : 0u;
    uint xr = min(gid.x + 1u, p.hw - 1u);
    uint yu = gid.y > 0u ? gid.y - 1u : 0u;
    uint yd = min(gid.y + 1u, p.hh - 1u);
    float d_l = h_img1.read(uint2(xl, gid.y)).w;
    float d_r = h_img1.read(uint2(xr, gid.y)).w;
    float d_u = h_img1.read(uint2(gid.x, yu)).w;
    float d_d = h_img1.read(uint2(gid.x, yd)).w;
    bool d_edge = max(max(abs(d_c - d_l), abs(d_c - d_r)), max(abs(d_c - d_u), abs(d_c - d_d))) > 0.08f;
    bool has_mv = (abs(mv_i.x) + abs(mv_i.y)) > 0.25f;
    bool keep_mv10 = oob_i || (abs(d_c - w0_i.w) > 0.08f) || (d_edge && has_mv);
    float3 d_i = abs(i1_here.rgb - w0_i.rgb);
    float err_b_i = (d_i.x + d_i.y + d_i.z) * (1.0f / 3.0f);
    float large_mv_fade = 1.0f - smoothstep(12.0f, 24.0f, length(mv_i.xy));
    float mv_gate = keep_mv10 ? 0.0f : smoothstep(0.025f, 0.08f, err_b_i) * large_mv_fade;

    float2 mv10_full = (mv_i.xy + mv_gate * (qmv_delta.xy + 2.5f * safe_tanh2(float2(head[0], head[1])))) * 2.0f;
    float2 mv01_full = (qmv.zw + 2.5f * safe_tanh2(float2(head[2], head[3]))) * 2.0f;
    float occ0 = sigmoid_f(head[4] + (qoc.x - 0.5f) * 4.0f);
    float occ1 = sigmoid_f(head[5] + (qoc.y - 0.5f) * 4.0f);
    float ctx0 = safe_tanh(head[6] + qoc.z);
    float ctx1 = safe_tanh(head[7] + qoc.w);

    h_mv_out.write(half4(half2(mv10_full), half2(mv01_full)), gid);
    h_occ_out.write(half4(half(occ0), half(occ1), half(ctx0), half(ctx1)), gid);
}

// Stage 3b: Half-Res Z-Buffered Time-alpha Index Splatting (31-bit deterministic atomic_min, unclamped MV range)
inline uint pack_splat_idx(int prio, uint sx, uint sy) {
    uint pr = uint(clamp(prio, 0, 126));
    return (pr << 24) | ((sy & 4095u) << 12) | (sx & 4095u);
}

kernel void fg_splat_clear(
    device uint         *splat_buf [[buffer(0)]],
    constant DxmFgParams &p        [[buffer(1)]],
    uint gid                       [[thread_position_in_grid]])
{
    uint n = p.hw * p.hh;
    if (gid < n) splat_buf[gid] = 0x7FFFFFFFu;
}

kernel void fg_splat_phase(
    texture2d<float, access::read> h_img0    [[texture(0)]],
    texture2d<float, access::read> h_img1    [[texture(1)]],
    texture2d<float, access::read> h_mv_out  [[texture(2)]],
    texture2d<float, access::read> h_occ_out [[texture(3)]],
    device atomic_uint            *splat_buf [[buffer(0)]],
    constant DxmFgParams          &p         [[buffer(1)]],
    uint2 gid                                [[thread_position_in_grid]])
{
    if (gid.x >= p.hw || gid.y >= p.hh) return;

    float d1 = h_img1.read(gid).w;
    float4 mv = h_mv_out.read(gid);

    int dst1_x = int(floor(float(gid.x) + (1.0f - p.alpha) * (mv.x * 0.5f) + 0.5f));
    int dst1_y = int(floor(float(gid.y) + (1.0f - p.alpha) * (mv.y * 0.5f) + 0.5f));
    if (dst1_x >= 0 && dst1_x < int(p.hw) && dst1_y >= 0 && dst1_y < int(p.hh)) {
        int prio1 = clamp(int(floor(d1 * 124.0f + 0.5f)), 0, 126);
        uint pk1 = pack_splat_idx(prio1, gid.x, gid.y);
        atomic_fetch_min_explicit(&splat_buf[uint(dst1_y) * p.hw + uint(dst1_x)], pk1, memory_order_relaxed);
    }
}

kernel void fg_splat_resolve(
    const device uint             *splat_buf [[buffer(0)]],
    constant DxmFgParams          &p         [[buffer(1)]],
    texture2d<float, access::read> h_mv_out  [[texture(0)]],
    texture2d<float, access::read> h_img1    [[texture(1)]],
    texture2d<half,  access::write> h_mv_t   [[texture(2)]],
    uint2 gid                                [[thread_position_in_grid]])
{
    if (gid.x >= p.hw || gid.y >= p.hh) return;

    uint v = splat_buf[gid.y * p.hw + gid.x];
    bool was_hole = (v == 0x7FFFFFFFu);
    if (was_hole) {
        int x = int(gid.x), y = int(gid.y);
        int wmax = int(p.hw) - 1, hmax = int(p.hh) - 1;
        const int strides[5] = {1, 3, 7, 15, 31};
        int best_d = -10;
        for (int si = 0; si < 5; ++si) {
            int st = strides[si];
            uint rmax = 0u;
            bool found = false;
            for (int ky = -1; ky <= 1; ++ky) {
                int yy = clamp(y + ky * st, 0, hmax);
                for (int kx = -1; kx <= 1; ++kx) {
                    int xx = clamp(x + kx * st, 0, wmax);
                    uint nb = splat_buf[uint(yy) * p.hw + uint(xx)];
                    if (nb != 0x7FFFFFFFu && (!found || nb > rmax)) {
                        rmax = nb;
                        found = true;
                    }
                }
            }
            if (found) {
                int rd = int(rmax >> 24);
                if (v == 0x7FFFFFFFu || rd > best_d + 1) {
                    v = rmax;
                    best_d = rd;
                }
            }
        }
    }

    float2 mv10_t;
    float d_t, valid;
    if (v == 0x7FFFFFFFu) {
        mv10_t = h_mv_out.read(gid).xy;
        d_t = h_img1.read(gid).w;
        valid = 0.0f;
    } else {
        uint2 src = uint2(min(v & 4095u, p.hw - 1u), min((v >> 12) & 4095u, p.hh - 1u));
        mv10_t = h_mv_out.read(src).xy;
        d_t = h_img1.read(src).w;
        valid = 1.0f;
        if (was_hole) {
            float d_here = h_img1.read(gid).w;
            if (d_t < d_here - 0.05f) {
                mv10_t = h_mv_out.read(gid).xy;
                d_t = d_here;
                valid = 0.0f;
            }
        }
    }
    h_mv_t.write(half4(half2(mv10_t), half(d_t), half(valid)), gid);
}

// Stage 4: Full-Res 1px-Silhouette-Snapped Warped-Depth Neural Phase Synthesis
inline half4 sample_px_h(texture2d<half, access::sample> t, float2 px) {
    float2 hi = float2(float(t.get_width() - 1), float(t.get_height() - 1));
    return t.sample(kLinClamp, clamp(px, float2(0.0f), hi) + 0.5f);
}

inline float read_log_depth_near(texture2d<float, access::read> dtex, float2 px, uint w, uint h, uint rev) {
    uint ix = uint(clamp(int(floor(px.x + 0.5f)), 0, int(w) - 1));
    uint iy = uint(clamp(int(floor(px.y + 0.5f)), 0, int(h) - 1));
    return norm_log_depth(dtex.read(uint2(ix, iy)).x, rev);
}

kernel void fg_synth_phase(
    texture2d<half,  access::sample> color0    [[texture(0)]],
    texture2d<half,  access::sample> color1    [[texture(1)]],
    texture2d<half,  access::sample> h_mv      [[texture(2)]],
    texture2d<half,  access::sample> h_occ     [[texture(3)]],
    texture2d<float, access::read>   depth0    [[texture(4)]],
    texture2d<float, access::read>   depth1    [[texture(5)]],
    texture2d<half,  access::sample> h_mv_t    [[texture(6)]],
    texture2d<half,  access::write>  out_tex   [[texture(7)]],
    constant half *W                           [[buffer(0)]],
    constant DxmFgParams &p                    [[buffer(1)]],
    uint2 gid                                  [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;

    float2 ffp = float2(gid);
    float2 hp_f = ffp * 0.5f - 0.25f;
    float alpha = p.alpha;
    float one_m = 1.0f - alpha;

    float2 hcl = clamp(hp_f, float2(0.0f), float2(float(p.hw - 1u), float(p.hh - 1u)));
    uint hx0 = uint(floor(hcl.x));
    uint hy0 = uint(floor(hcl.y));
    uint hx1 = min(hx0 + 1u, p.hw - 1u);
    uint hy1 = min(hy0 + 1u, p.hh - 1u);

    float4 t00 = float4(h_mv_t.read(uint2(hx0, hy0)));
    float4 t10 = float4(h_mv_t.read(uint2(hx1, hy0)));
    float4 t01 = float4(h_mv_t.read(uint2(hx0, hy1)));
    float4 t11 = float4(h_mv_t.read(uint2(hx1, hy1)));

    float2 mv_near = t00.xy, mv_far = t00.xy;
    float d_near = t00.z, d_far = t00.z;
    if (t10.z < d_near) { d_near = t10.z; mv_near = t10.xy; }
    if (t01.z < d_near) { d_near = t01.z; mv_near = t01.xy; }
    if (t11.z < d_near) { d_near = t11.z; mv_near = t11.xy; }
    if (t10.z > d_far)  { d_far  = t10.z; mv_far  = t10.xy; }
    if (t01.z > d_far)  { d_far  = t01.z; mv_far  = t01.xy; }
    if (t11.z > d_far)  { d_far  = t11.z; mv_far  = t11.xy; }

    float2 mv10_t;
    if (d_far - d_near > 0.04f) {
        float dn0 = read_log_depth_near(depth0, ffp + alpha * mv_near, p.width, p.height, p.depth_rev);
        float dn1 = read_log_depth_near(depth1, ffp - one_m * mv_near, p.width, p.height, p.depth_rev);
        mv10_t = (max(dn0, dn1) < d_near + 0.08f) ? mv_near : mv_far;
    } else {
        mv10_t = float2(sample_px_h(h_mv_t, hp_f).xy);
    }

    float2 p0 = ffp + alpha * mv10_t;
    float2 p1 = ffp - one_m * mv10_t;

    half3 w0 = clamp(sample_px_h(color0, p0).rgb, half3(0.0h), half3(1.0h));
    half3 w1 = clamp(sample_px_h(color1, p1).rgb, half3(0.0h), half3(1.0h));
    half3 adiff = abs(w1 - w0);

    float d0_w = read_log_depth_near(depth0, p0, p.width, p.height, p.depth_rev);
    float d1_w = read_log_depth_near(depth1, p1, p.width, p.height, p.depth_rev);
    float depth_diff = safe_tanh(10.0f * (d1_w - d0_w));

    float oob0 = (p0.x < 0.0f || p0.x > float(p.width - 1u) || p0.y < 0.0f || p0.y > float(p.height - 1u)) ? 1.0f : 0.0f;
    float oob1 = (p1.x < 0.0f || p1.x > float(p.width - 1u) || p1.y < 0.0f || p1.y > float(p.height - 1u)) ? 1.0f : 0.0f;

    float2 hp0 = p0 * 0.5f - 0.25f;
    float2 hp1 = p1 * 0.5f - 0.25f;
    half4 oc_p0 = sample_px_h(h_occ, hp0);
    half4 oc_p1 = sample_px_h(h_occ, hp1);
    half occ0_w = oc_p1.x;
    half occ1_w = oc_p0.y;
    half ctx_mix = mix(oc_p1.z, oc_p0.w, half(alpha));

    float2 m01_at_p0 = float2(sample_px_h(h_mv, hp0).zw);
    float2 m10_at_p1 = float2(sample_px_h(h_mv, hp1).xy);
    float err0 = safe_tanh(0.25f * length(mv10_t + m01_at_p0));
    float err1 = safe_tanh(0.25f * length(mv10_t - m10_at_p1));

    half4 x0 = half4(w0, occ0_w);
    half4 x1 = half4(w1, occ1_w);
    half4 x2 = half4(half(depth_diff), half(err0), half(err1), half(alpha - 0.5f));
    half4 x3 = half4(adiff, ctx_mix);

    constant half4 *s1w = (constant half4 *)(W + DXM_FG_OFF_S1_W);
    constant half4 *s1b = (constant half4 *)(W + DXM_FG_OFF_S1_B);
    constant half4 *shw = (constant half4 *)(W + DXM_FG_OFF_SH_W);
    constant half  *shb = W + DXM_FG_OFF_SH_B;

    half a[8];
    for (uint oc = 0; oc < 8; ++oc) {
        uint wo = oc * 4u;
        a[oc] = dot(x0, s1w[wo + 0u]) + dot(x1, s1w[wo + 1u])
              + dot(x2, s1w[wo + 2u]) + dot(x3, s1w[wo + 3u]);
    }
    half4 h0 = lrelu4(half4(a[0], a[1], a[2], a[3]) + s1b[0]);
    half4 h1 = lrelu4(half4(a[4], a[5], a[6], a[7]) + s1b[1]);

    half head0 = shb[0] + dot(h0, shw[0]) + dot(h1, shw[1]);
    half head1 = shb[1] + dot(h0, shw[2]) + dot(h1, shw[3]);
    half head2 = shb[2] + dot(h0, shw[4]) + dot(h1, shw[5]);
    half head3 = shb[3] + dot(h0, shw[6]) + dot(h1, shw[7]);

    float prior = log((alpha + 0.05f) / (1.05f - alpha))
                + 2.0f * float(occ1_w - occ0_w)
                + 8.0f * depth_diff
                + 8.0f * (oob0 - oob1);
    half w_blend = half(sigmoid_f(float(head0) + prior));
    half3 base = mix(w0, w1, w_blend);
    half3 delta = half(0.25h) * safe_tanh_h3(half3(head1, head2, head3));
    half3 lo = clamp(min(w0, w1) - half3(0.06h), half3(0.0h), half3(1.0h));
    half3 hi = clamp(max(w0, w1) + half3(0.06h), half3(0.0h), half3(1.0h));
    half3 rgb = clamp(base + delta, lo, hi);

    if ((p.flags & 1u) != 0u) {
        half3 d0c = color0.read(gid).rgb;
        half3 d1c = color1.read(gid).rgb;
        half3 dd = abs(d1c - d0c);
        half max_d = max(dd.x, max(dd.y, dd.z));
        float z0h = norm_log_depth(depth0.read(gid).x, p.depth_rev);
        float z1h = norm_log_depth(depth1.read(gid).x, p.depth_rev);
        half th = max(half(p.hud_thresh), half(1e-4h));
        half static_w = (abs(z1h - z0h) < 0.005f)
            ? (half(1.0h) - smoothstep(half(0.25h) * th, th, max_d))
            : half(0.0h);
        rgb = mix(rgb, clamp(d1c, half3(0.0h), half3(1.0h)), static_w);
    }

    out_tex.write(half4(rgb, half(1.0h)), gid);
}
)";

static MTLSize grid2d(uint32_t w, uint32_t h, uint32_t tx = 16, uint32_t ty = 16) {
  return MTLSizeMake((w + tx - 1) / tx, (h + ty - 1) / ty, 1);
}

} // namespace

struct DxmFgRuntime::Impl {
  id<MTLComputePipelineState> p_prep = nil, p_cues = nil, p_down = nil;
  id<MTLComputePipelineState> p_q1 = nil, p_q2 = nil, p_q3 = nil;
  id<MTLComputePipelineState> p_ref = nil, p_sclear = nil, p_splat = nil, p_sres = nil, p_syn = nil;

  id<MTLTexture> hist_color[2] = {};
  id<MTLTexture> hist_depth[2] = {};
  id<MTLTexture> h_img0 = nil, h_img1 = nil, h_mv10 = nil, h_mv_init = nil, h_cue = nil;
  id<MTLTexture> q_mv_in = nil, q_mv_ref = nil, q_occ_ctx = nil;
  id<MTLTexture> h_mv_out = nil, h_occ_out = nil, h_mv_t = nil;

  id<MTLBuffer> q_in = nil, q_f1 = nil, q_f2 = nil, splat_buf = nil;
  id<MTLBuffer> wbuf = nil, pbuf = nil;
  id<MTL4ArgumentTable> argTables[4][20] = {};

  std::vector<id<MTLAllocation>> owned;
  std::function<void(id<MTLAllocation>)> onRemove;

  uint32_t W = 0, H = 0, HW = 0, HH = 0, QW = 0, QH = 0;
  MTLPixelFormat colorFmt = MTLPixelFormatInvalid;
  unsigned frameSlot = 0;
  unsigned histCur = 0;
  bool ready = false;
};

DxmFgRuntime::DxmFgRuntime() : impl(std::make_unique<Impl>()) {}
DxmFgRuntime::~DxmFgRuntime() { release(); }

bool DxmFgRuntime::initialize(id<MTLDevice> dev, id<MTL4Compiler> compiler, uint32_t w, uint32_t h,
                              MTLPixelFormat colorFmt,
                              std::function<void(id<MTLAllocation>)> onAdd,
                              std::function<void(id<MTLAllocation>)> onRemove,
                              std::string &error) {
  release();
  if (!dev || w < 16 || h < 16) {
    error = "invalid device or dimensions";
    return false;
  }

  auto &I = *impl;
  I.onRemove = std::move(onRemove);
  I.W = w;
  I.H = h;
  I.HW = (w + 1) / 2;
  I.HH = (h + 1) / 2;
  I.QW = (I.HW + 1) / 2;
  I.QH = (I.HH + 1) / 2;
  I.colorFmt = colorFmt;
  I.frameSlot = 0;
  I.histCur = 0;

  NSError *err = nil;
  id<MTLLibrary> lib = nil;
  MTLCompileOptions *opts = [MTLCompileOptions new];
  opts.languageVersion = MTLLanguageVersion3_2;
  opts.mathMode = MTLMathModeFast;
  if (compiler) {
    MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
    ld.source = kDxmFgNextShaderSource;
    ld.options = opts;
    lib = [compiler newLibraryWithDescriptor:ld error:&err];
  } else {
    lib = [dev newLibraryWithSource:kDxmFgNextShaderSource options:opts error:&err];
  }
  if (!lib) {
    error = std::string("DXM-FG Next Metal compile failed: ") + (err ? err.localizedDescription.UTF8String : "unknown");
    return false;
  }

  auto mkPso = [&](NSString *name) -> id<MTLComputePipelineState> {
    NSError *pe = nil;
    if (compiler) {
      MTL4LibraryFunctionDescriptor *fd = [MTL4LibraryFunctionDescriptor new];
      fd.library = lib;
      fd.name = name;
      MTL4ComputePipelineDescriptor *cpd = [MTL4ComputePipelineDescriptor new];
      cpd.computeFunctionDescriptor = fd;
      cpd.maxTotalThreadsPerThreadgroup = 256;
      cpd.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
      id<MTLComputePipelineState> pso = [compiler newComputePipelineStateWithDescriptor:cpd compilerTaskOptions:nil error:&pe];
      if (!pso) error = std::string("PSO ") + name.UTF8String + ": " + (pe ? pe.localizedDescription.UTF8String : "failed");
      return pso;
    }
    id<MTLFunction> fn = [lib newFunctionWithName:name];
    if (!fn) { error = std::string("missing kernel: ") + name.UTF8String; return nil; }
    id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&pe];
    if (!pso) error = std::string("PSO ") + name.UTF8String + ": " + (pe ? pe.localizedDescription.UTF8String : "failed");
    return pso;
  };

  I.p_prep   = mkPso(@"fg_prepare_half");
  I.p_cues   = mkPso(@"fg_init_cues_half");
  I.p_down   = mkPso(@"fg_down_quarter");
  I.p_q1     = mkPso(@"fg_q_conv1");
  I.p_q2     = mkPso(@"fg_q_conv2");
  I.p_q3     = mkPso(@"fg_q_conv3_head");
  I.p_ref    = mkPso(@"fg_refine_half");
  I.p_sclear = mkPso(@"fg_splat_clear");
  I.p_splat  = mkPso(@"fg_splat_phase");
  I.p_sres   = mkPso(@"fg_splat_resolve");
  I.p_syn    = mkPso(@"fg_synth_phase");
  if (!I.p_prep || !I.p_cues || !I.p_down || !I.p_q1 || !I.p_q2 || !I.p_q3 ||
      !I.p_ref || !I.p_sclear || !I.p_splat || !I.p_sres || !I.p_syn) {
    release();
    return false;
  }

  auto track = [&](id<MTLAllocation> a) {
    if (a) {
      I.owned.push_back(a);
      if (onAdd) onAdd(a);
    }
  };
  auto mkTex = [&](MTLPixelFormat fmt, uint32_t tw, uint32_t th) -> id<MTLTexture> {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:tw height:th mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> t = [dev newTextureWithDescriptor:d];
    track(t);
    return t;
  };
  auto mkBuf = [&](size_t bytes, MTLResourceOptions opt) -> id<MTLBuffer> {
    id<MTLBuffer> b = [dev newBufferWithLength:bytes options:opt];
    track(b);
    return b;
  };

  for (int i = 0; i < 2; ++i) {
    I.hist_color[i] = mkTex(colorFmt, w, h);
    I.hist_depth[i] = mkTex(MTLPixelFormatR32Float, w, h);
  }
  I.h_img0    = mkTex(MTLPixelFormatRGBA16Float, I.HW, I.HH);
  I.h_img1    = mkTex(MTLPixelFormatRGBA16Float, I.HW, I.HH);
  I.h_mv10    = mkTex(MTLPixelFormatRG16Float,   I.HW, I.HH);
  I.h_mv_init = mkTex(MTLPixelFormatRGBA16Float, I.HW, I.HH);
  I.h_cue     = mkTex(MTLPixelFormatRGBA16Float, I.HW, I.HH);
  I.q_mv_in   = mkTex(MTLPixelFormatRGBA16Float, I.QW, I.QH);
  I.q_mv_ref  = mkTex(MTLPixelFormatRGBA16Float, I.QW, I.QH);
  I.q_occ_ctx = mkTex(MTLPixelFormatRGBA16Float, I.QW, I.QH);
  I.h_mv_out  = mkTex(MTLPixelFormatRGBA16Float, I.HW, I.HH);
  I.h_occ_out = mkTex(MTLPixelFormatRGBA16Float, I.HW, I.HH);
  I.h_mv_t    = mkTex(MTLPixelFormatRGBA16Float, I.HW, I.HH);

  I.q_in      = mkBuf((size_t)I.QW * I.QH * 16 * 2, MTLResourceStorageModePrivate);
  I.q_f1      = mkBuf((size_t)I.QW * I.QH * 16 * 2, MTLResourceStorageModePrivate);
  I.q_f2      = mkBuf((size_t)I.QW * I.QH * 16 * 2, MTLResourceStorageModePrivate);
  I.splat_buf = mkBuf((size_t)I.HW * I.HH * 4,      MTLResourceStorageModePrivate);
  I.wbuf = [dev newBufferWithBytes:kDxmFgNextWeights length:sizeof(kDxmFgNextWeights) options:MTLResourceStorageModeShared];
  track(I.wbuf);
  // 4 frame slots x 4 param slots (0=pair, 1..3=phases) x 256B = 4 KB
  I.pbuf = mkBuf(4u * 4u * 256u, MTLResourceStorageModeShared);

  MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
  atd.maxBufferBindCount = 4;
  atd.maxTextureBindCount = 8;
  for (int s = 0; s < 4; ++s) {
    for (int k = 0; k < 20; ++k) {
      I.argTables[s][k] = [dev newArgumentTableWithDescriptor:atd error:&err];
      if (!I.argTables[s][k]) {
        error = "DXM-FG Next argument table allocation failed";
        release();
        return false;
      }
    }
  }

  if (!I.hist_color[0] || !I.hist_color[1] || !I.hist_depth[0] || !I.hist_depth[1] ||
      !I.h_img0 || !I.h_img1 || !I.h_mv10 || !I.h_mv_init || !I.h_cue ||
      !I.q_mv_in || !I.q_mv_ref || !I.q_occ_ctx || !I.h_mv_out || !I.h_occ_out || !I.h_mv_t ||
      !I.q_in || !I.q_f1 || !I.q_f2 || !I.splat_buf || !I.wbuf || !I.pbuf) {
    error = "DXM-FG Next GPU texture/buffer allocation failed";
    release();
    return false;
  }

  I.ready = true;
  return true;
}

void DxmFgRuntime::release() {
  auto &I = *impl;
  if (I.onRemove) {
    for (id<MTLAllocation> a : I.owned) {
      if (a) I.onRemove(a);
    }
  }
  I.owned.clear();
  I.onRemove = nullptr;
  for (int i = 0; i < 2; ++i) {
    I.hist_color[i] = nil;
    I.hist_depth[i] = nil;
  }
  I.h_img0 = I.h_img1 = I.h_mv10 = I.h_mv_init = I.h_cue = nil;
  I.q_mv_in = I.q_mv_ref = I.q_occ_ctx = I.h_mv_out = I.h_occ_out = I.h_mv_t = nil;
  I.q_in = I.q_f1 = I.q_f2 = I.splat_buf = I.wbuf = I.pbuf = nil;
  for (int s = 0; s < 4; ++s)
    for (int k = 0; k < 20; ++k) I.argTables[s][k] = nil;
  I.p_prep = I.p_cues = I.p_down = I.p_q1 = I.p_q2 = I.p_q3 = nil;
  I.p_ref = I.p_sclear = I.p_splat = I.p_sres = I.p_syn = nil;
  I.ready = false;
}

uint32_t DxmFgRuntime::width() const { return impl->W; }
uint32_t DxmFgRuntime::height() const { return impl->H; }
MTLPixelFormat DxmFgRuntime::color_format() const { return impl->colorFmt; }

void DxmFgRuntime::set_frame_slot(unsigned slot) { impl->frameSlot = slot & 3u; }
void DxmFgRuntime::reset_history() { impl->histCur = 0; }
void DxmFgRuntime::swap_history() { impl->histCur ^= 1u; }

id<MTLTexture> DxmFgRuntime::current_color() const { return impl->hist_color[impl->histCur]; }
id<MTLTexture> DxmFgRuntime::current_depth() const { return impl->hist_depth[impl->histCur]; }

bool DxmFgRuntime::encode_frame(id<MTL4CommandBuffer> cb, id<MTLTexture> motion,
                                float mvScaleX, float mvScaleY, bool depthRev,
                                bool hudLock, float hudThresh,
                                const double *phases, id<MTLTexture> const *outputs, unsigned phaseCount,
                                std::string &error, const anr::FrameExtras &extras) {
  auto &I = *impl;
  if (!I.ready || !cb) {
    error = "DXM-FG Next not initialized";
    return false;
  }
  if (phaseCount > 3u) {
    error = "DXM-FG Next supports up to 3 phases (4x)";
    return false;
  }
  if (phaseCount > 0 && (!motion || !phases || !outputs)) {
    error = "DXM-FG Next missing motion or outputs";
    return false;
  }

  id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
  if (!ce) {
    error = "DXM-FG Next compute encoder creation failed";
    return false;
  }
  [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch | MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];

  MTLStages prevStages = 0;
  if (extras.import) {
    extras.import(ce);
    prevStages = MTLStageDispatch | MTLStageBlit;
  }

  if (phaseCount > 0) {
    const unsigned slot = I.frameSlot;
    const size_t slotBase = (size_t)slot * 4u * 256u;

    DxmFgParams base{};
    base.width = I.W;
    base.height = I.H;
    base.hw = I.HW;
    base.hh = I.HH;
    base.qw = I.QW;
    base.qh = I.QH;
    base.depth_rev = depthRev ? 1u : 0u;
    base.flags = hudLock ? 1u : 0u;
    base.alpha = (float)phases[0];
    base.mv_scale_x = mvScaleX;
    base.mv_scale_y = mvScaleY;
    base.hud_thresh = hudThresh;
    memcpy((uint8_t *)I.pbuf.contents + slotBase, &base, sizeof(base));
    for (unsigned k = 0; k < phaseCount; ++k) {
      DxmFgParams pp = base;
      pp.alpha = (float)phases[k];
      memcpy((uint8_t *)I.pbuf.contents + slotBase + (size_t)(k + 1u) * 256u, &pp, sizeof(pp));
    }

    uint32_t atIdx = 0;
    auto stepBarrier = [&]() {
      if (prevStages != 0) {
        [ce barrierAfterEncoderStages:prevStages beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
      }
      prevStages = MTLStageDispatch;
    };
    auto bindRun = [&](id<MTLComputePipelineState> pso,
                       std::initializer_list<id<MTLTexture>> texs,
                       std::initializer_list<std::pair<id<MTLBuffer>, size_t>> bufs,
                       uint32_t gw, uint32_t gh) {
      stepBarrier();
      id<MTL4ArgumentTable> at = I.argTables[slot][atIdx++];
      uint32_t ti = 0;
      for (id<MTLTexture> t : texs) [at setTexture:t.gpuResourceID atIndex:ti++];
      uint32_t bi = 0;
      for (auto &kv : bufs) [at setAddress:kv.first.gpuAddress + kv.second atIndex:bi++];
      [ce setComputePipelineState:pso];
      [ce setArgumentTable:at];
      [ce dispatchThreadgroups:grid2d(gw, gh) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    };
    auto bindRun1D = [&](id<MTLComputePipelineState> pso,
                         std::initializer_list<std::pair<id<MTLBuffer>, size_t>> bufs,
                         uint32_t count) {
      stepBarrier();
      id<MTL4ArgumentTable> at = I.argTables[slot][atIdx++];
      uint32_t bi = 0;
      for (auto &kv : bufs) [at setAddress:kv.first.gpuAddress + kv.second atIndex:bi++];
      [ce setComputePipelineState:pso];
      [ce setArgumentTable:at];
      [ce dispatchThreadgroups:MTLSizeMake((count + 255u) / 256u, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
    };

    id<MTLTexture> c0 = I.hist_color[I.histCur ^ 1u];
    id<MTLTexture> c1 = I.hist_color[I.histCur];
    id<MTLTexture> d0 = I.hist_depth[I.histCur ^ 1u];
    id<MTLTexture> d1 = I.hist_depth[I.histCur];

    // Pair passes (run once per real frame)
    bindRun(I.p_prep, {c0, c1, d0, d1, motion, I.h_img0, I.h_img1, I.h_mv10}, {{I.pbuf, slotBase}}, I.HW, I.HH);
    bindRun(I.p_cues, {I.h_img0, I.h_img1, I.h_mv10, I.h_mv_init, I.h_cue}, {{I.pbuf, slotBase}}, I.HW, I.HH);
    bindRun(I.p_down, {I.h_img0, I.h_img1, I.h_mv_init, I.h_cue, I.q_mv_in}, {{I.q_in, 0}, {I.pbuf, slotBase}}, I.QW, I.QH);
    bindRun(I.p_q1,   {}, {{I.q_in, 0}, {I.q_f1, 0}, {I.wbuf, 0}, {I.pbuf, slotBase}}, I.QW, I.QH);
    bindRun(I.p_q2,   {}, {{I.q_f1, 0}, {I.q_f2, 0}, {I.wbuf, 0}, {I.pbuf, slotBase}}, I.QW, I.QH);
    bindRun(I.p_q3,   {I.q_mv_in, I.q_mv_ref, I.q_occ_ctx}, {{I.q_f2, 0}, {I.wbuf, 0}, {I.pbuf, slotBase}}, I.QW, I.QH);
    bindRun(I.p_ref,  {I.h_img0, I.h_img1, I.h_mv_init, I.q_mv_ref, I.q_occ_ctx, I.h_mv_out, I.h_occ_out}, {{I.wbuf, 0}, {I.pbuf, slotBase}}, I.HW, I.HH);

    // Phase passes (1 for 2x, 2 for 3x, 3 for 4x)
    for (unsigned k = 0; k < phaseCount; ++k) {
      const size_t poff = slotBase + (size_t)(k + 1u) * 256u;
      bindRun1D(I.p_sclear, {{I.splat_buf, 0}, {I.pbuf, poff}}, I.HW * I.HH);
      bindRun(I.p_splat, {I.h_img0, I.h_img1, I.h_mv_out, I.h_occ_out}, {{I.splat_buf, 0}, {I.pbuf, poff}}, I.HW, I.HH);
      bindRun(I.p_sres,  {I.h_mv_out, I.h_img1, I.h_mv_t}, {{I.splat_buf, 0}, {I.pbuf, poff}}, I.HW, I.HH);
      bindRun(I.p_syn,   {c0, c1, I.h_mv_out, I.h_occ_out, d0, d1, I.h_mv_t, outputs[k]}, {{I.wbuf, 0}, {I.pbuf, poff}}, I.W, I.H);
      if (extras.exportPhase) {
        stepBarrier();
        extras.exportPhase(ce, k);
      }
    }
  }

  if (extras.retire) {
    if (prevStages != 0) {
      [ce barrierAfterEncoderStages:prevStages beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
    }
    extras.retire(ce);
  }
  [ce endEncoding];
  return true;
}

} // namespace d3d12mtl::backend
