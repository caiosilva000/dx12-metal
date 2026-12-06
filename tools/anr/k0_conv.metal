// d3d12mtl: drop-in for ANR FG-V.B20's conv_mf.slang:conv_packed_m1 (k0): same bindings, groups
// (ceil(Wout/32), ceil(Hout/8), Z), threads 32x8 (program json patched; the original uses 64x2).
// The original runs the 3x3 conv as scalar half2 FMAs; this one uses Apple's simdgroup matrices: each
// simdgroup computes one output row of 32 pixels x 16 output channels as 4x2 8x8 float accumulators,
// A = 8 pixels x 8 input channels from the threadgroup input tile, B = 8 input x 8 output channels of
// the weights. Epilogue as the original: bias, flags 1 input LeakyReLU, 2 LeakyReLU, 4 residual (36:
// before the activation), 8 GELU-tanh, 16 clamp +-6, half output.
#include <metal_stdlib>
using namespace metal;

struct Params {
  float pad0;
  uint hin, win, hout, wout, cin, cout, k, stride, pady, padx, flags, zgroups, unused13;
  float slope;
  uint unused15;
  float unused16;
};

struct spvDescriptorSetBuffer0 {
  constant Params *p [[id(0)]];
  const device half *in [[id(1)]];    // NHWC, cin channels
  const device half *wt [[id(2)]];    // [tap][cin][cout]
  const device float *bias [[id(3)]]; // [cout]
  const device half *res [[id(4)]];   // NHWC, cout channels
  device half *out [[id(5)]];         // NHWC, cout channels
};

constant uint TW = 34, TH = 10; // input tile for 32x8 outputs and a 3x3 kernel

kernel void k0(constant spvDescriptorSetBuffer0 &D [[buffer(0)]], uint3 wg [[threadgroup_position_in_grid]],
               uint3 lid [[thread_position_in_threadgroup]], uint sg [[simdgroup_index_in_threadgroup]],
               uint tidx [[thread_index_in_threadgroup]]) {
  constant Params &P = *D.p;
  // one 16 KB block: the input tile [row][col][16 channels] and weights [tap][ci][16 co] while accumulating,
  // then the accumulators [row][px][co] for the epilogue
  threadgroup float4 mem[1024];
  threadgroup half *tile = (threadgroup half *)mem;
  threadgroup half *wts = tile + TH * TW * 16u;
  threadgroup float *stage = (threadgroup float *)mem;

  const uint b = wg.z / P.zgroups;
  const uint cog = (wg.z % P.zgroups) * 16u;
  const int y0 = int(wg.y * 8u) - int(P.pady), x0 = int(wg.x * 32u) - int(P.padx);
  const uint K = P.k, KK = K * K;
  const bool in_lrelu = (P.flags & 1u) != 0u;
  const half slope_h = half(P.slope);

  simdgroup_float8x8 acc[4][2];
  for (uint s = 0; s < 4; s++) { acc[s][0] = simdgroup_float8x8(0.f); acc[s][1] = simdgroup_float8x8(0.f); }

  for (uint c0 = 0; c0 < P.cin; c0 += 16u) {
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint i = tidx; i < TH * TW * 2u; i += 256u) { // 8 channels per item
      const uint pix = i / 2u, half8 = i % 2u;
      const int iy = y0 + int(pix / TW), ix = x0 + int(pix % TW);
      half4 a = half4(0.h), c = half4(0.h);
      if (iy >= 0 && iy < int(P.hin) && ix >= 0 && ix < int(P.win)) {
        const device half4 *src = (const device half4 *)(D.in + ((b * P.hin + uint(iy)) * P.win + uint(ix)) * P.cin + c0 + half8 * 8u);
        a = src[0]; c = src[1];
      }
      if (in_lrelu) { a = select(a, a * slope_h, a < half4(0.h)); c = select(c, c * slope_h, c < half4(0.h)); }
      threadgroup half4 *dst = (threadgroup half4 *)(tile + pix * 16u + half8 * 8u);
      dst[0] = a; dst[1] = c;
    }
    for (uint i = tidx; i < KK * 16u * 4u; i += 256u) { // 4 output channels per item
      const uint tap = i / 64u, ci = (i / 4u) % 16u, q = i % 4u;
      const uint co = cog + q * 4u;
      half4 w = half4(0.h);
      if (co < P.cout) w = *(const device half4 *)(D.wt + (tap * P.cin + c0 + ci) * P.cout + co);
      *(threadgroup half4 *)(wts + (tap * 16u + ci) * 16u + q * 4u) = w;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const uint row = sg; // output row of this simdgroup
    for (uint tap = 0; tap < KK; tap++) {
      const uint ky = tap / K, kx = tap % K;
      for (uint ch = 0; ch < 2u; ch++) {
        simdgroup_half8x8 b0, b1;
        simdgroup_load(b0, wts + (tap * 16u + ch * 8u) * 16u, 16);
        simdgroup_load(b1, wts + (tap * 16u + ch * 8u) * 16u + 8u, 16);
        for (uint s = 0; s < 4u; s++) {
          simdgroup_half8x8 a;
          simdgroup_load(a, tile + ((row + ky) * TW + s * 8u + kx) * 16u + ch * 8u, 16);
          simdgroup_multiply_accumulate(acc[s][0], a, b0, acc[s][0]);
          simdgroup_multiply_accumulate(acc[s][1], a, b1, acc[s][1]);
        }
      }
    }
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  for (uint s = 0; s < 4u; s++) {
    simdgroup_store(acc[s][0], stage + (sg * 32u + s * 8u) * 16u, 16);
    simdgroup_store(acc[s][1], stage + (sg * 32u + s * 8u) * 16u + 8u, 16);
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);

  const bool has_res = (P.flags & 4u) != 0u;
  const bool res_pre = (P.flags & 36u) == 36u;
  for (uint i = tidx; i < 8u * 32u * 8u; i += 256u) { // pairs of output channels
    const uint r = i / 256u, px = (i / 8u) % 32u, cp = i % 8u;
    const uint oy = wg.y * 8u + r, ox = wg.x * 32u + px, co = cog + cp * 2u;
    if (oy >= P.hout || ox >= P.wout || co >= P.cout) continue;
    const uint idx = ((b * P.hout + oy) * P.wout + ox) * P.cout + co;
    const half2 rv = has_res ? *(const device half2 *)(D.res + idx) : half2(0.h);
    half2 o;
    for (uint j = 0; j < 2u; j++) {
      float x = stage[(r * 32u + px) * 16u + cp * 2u + j] + D.bias[co + j];
      if (res_pre) x = x + float(rv[j]);
      if ((P.flags & 2u) != 0u && x < 0.f) x = x * P.slope;
      if ((P.flags & 8u) != 0u)
        x = (0.5f * x) * (1.f + precise::tanh(fast::clamp(0.79788458347320556640625f * (x + (((0.0447149984538555145263671875f * x) * x) * x)), -15.f, 15.f)));
      if ((P.flags & 16u) != 0u) x = fast::clamp(x, -6.f, 6.f);
      if (has_res && !res_pre) x = x + float(rv[j]);
      o[j] = half(x);
    }
    *(device half2 *)(D.out + idx) = o;
  }
}
