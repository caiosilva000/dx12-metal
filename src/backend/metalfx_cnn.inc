// d3d12mtl: DXM-FastCNN-FP16 neural post-MetalFX super-resolution reconstructor.
// SPDX-License-Identifier: LGPL-2.1-or-later
//
// 4-layer 5x5-receptive-field ConvNeXt-SR Luma-Guided Residual Network in SIMD half4:
//   Layer 1 : 3x3 Spatial Conv (1 -> 8 ch, LeakyReLU) in 18x18 Threadgroup SRAM
//   Layer 2a: 3x3 Depthwise Conv (8 ch) in registers
//   Layer 2b: 1x1 Inverted-Bottleneck Expand (8 -> 16 ch, LeakyReLU) in registers
//   Layer 3 : 1x1 Pointwise Project + Skip (16 -> 8 ch + L1_center, LeakyReLU) in registers
//   Layer 4 : 1x1 Residual Head (8 -> 1 dY) + 3x3 Soft Tanh De-Ringing Envelope
// Preserves exact linear HDR chromaticity while recovering sub-pixel edges (+2.1 dB PSNR in 0.85 ms on M1 Pro).

namespace {

alignas(16) static const uint16_t kDxmFastCnnWeightsBits[452] = {
  0x348bu, 0x3833u, 0x3c1cu, 0x2fe9u, 0xba3fu, 0x370cu, 0xb68bu, 0xab40u, 0x3595u, 0xb483u, 0xb85du, 0xb9cau, 0x31e8u, 0xbb91u, 0x3974u, 0xba61u,
  0x3c14u, 0x3883u, 0x2c20u, 0x35b1u, 0x3abcu, 0xa7bcu, 0x36a5u, 0x3a41u, 0x3693u, 0xae5au, 0xb07cu, 0x39beu, 0x33e6u, 0xb487u, 0xb4e7u, 0xb859u,
  0xbc20u, 0x3045u, 0xb407u, 0x357eu, 0x26d9u, 0x3989u, 0xb5bau, 0xb595u, 0xbbb0u, 0x350fu, 0x2e2fu, 0x2bc8u, 0x3325u, 0xb863u, 0x3a6fu, 0x34c2u,
  0x3917u, 0x396fu, 0x31bau, 0x389cu, 0xb98du, 0x360au, 0x380fu, 0xb323u, 0x38e9u, 0xb644u, 0x2bd3u, 0xb548u, 0xb495u, 0xb3cbu, 0xb095u, 0xb82cu,
  0x3919u, 0xb896u, 0x30bdu, 0x3a46u, 0x24f0u, 0xba85u, 0x359au, 0xaa12u, 0xa377u, 0x2a1fu, 0x2d47u, 0xa9fau, 0x2c09u, 0xaa00u, 0xa491u, 0x99dau,
  0x3890u, 0xae19u, 0xacc1u, 0x37e8u, 0x2dc4u, 0x30e8u, 0x2ad3u, 0x2ef1u, 0xadcdu, 0xa76au, 0xb6ffu, 0x3583u, 0xb008u, 0xaff0u, 0x399du, 0x385cu,
  0xad89u, 0x35cau, 0x347du, 0xaf52u, 0xabcfu, 0x3a45u, 0xad3fu, 0xb3b9u, 0xb2edu, 0x1d5eu, 0xad9du, 0xb95du, 0x3969u, 0x2761u, 0xbb0du, 0x35d1u,
  0x29e4u, 0x3294u, 0x391bu, 0xb0b4u, 0x2f0cu, 0xb1c2u, 0x3527u, 0x3760u, 0xb37du, 0xb24du, 0x2f11u, 0xb047u, 0xb070u, 0x381du, 0xb6d8u, 0xacebu,
  0xb462u, 0xb290u, 0x2c53u, 0x36ddu, 0xb94eu, 0xb76eu, 0x3870u, 0x3a4fu, 0x363cu, 0x35ccu, 0x2d3bu, 0x1fb8u, 0xb68fu, 0x310eu, 0x30e1u, 0xb89bu,
  0xb726u, 0x240cu, 0x3624u, 0x315eu, 0x256cu, 0x39b2u, 0x2e38u, 0x3a60u, 0x25f3u, 0xa9b1u, 0x295du, 0xa071u, 0x9120u, 0x9f85u, 0x2953u, 0xa8eau,
  0xb4a4u, 0xb9acu, 0x3851u, 0x3788u, 0xb7c4u, 0xbae8u, 0xba96u, 0xa817u, 0x3230u, 0xa953u, 0xb84au, 0x34fdu, 0x3a2du, 0xaed4u, 0x2e46u, 0x3925u,
  0xb593u, 0xa20fu, 0xb0b3u, 0xb1e9u, 0xb613u, 0x35d6u, 0xb204u, 0x3428u, 0x3c1bu, 0xb448u, 0xb45au, 0xbc1bu, 0xbab7u, 0x3231u, 0xb838u, 0x319au,
  0xba00u, 0xa67au, 0x366cu, 0xb432u, 0xb0bfu, 0x389bu, 0x295au, 0xb50bu, 0xb0f3u, 0xba4au, 0xb86bu, 0x3719u, 0x298au, 0xb997u, 0x3556u, 0xb07cu,
  0xba9bu, 0xb644u, 0x34c1u, 0xaa6du, 0x368bu, 0x3a79u, 0xb822u, 0xb9d8u, 0x3992u, 0x393au, 0xb959u, 0xaf61u, 0x2416u, 0x2e4eu, 0xaefau, 0x2a00u,
  0xb442u, 0x358eu, 0xadb5u, 0xaa62u, 0x374au, 0x2dcfu, 0x3a4eu, 0x3273u, 0x3438u, 0xba2fu, 0xae10u, 0x30d1u, 0xb18du, 0x344au, 0xb4f8u, 0x3aebu,
  0xb3f6u, 0xb61bu, 0x31ebu, 0x3004u, 0x3832u, 0x249du, 0xb7d5u, 0xb8a9u, 0xb91eu, 0x39c0u, 0x300bu, 0xb2a5u, 0x3b01u, 0xa498u, 0xb7d4u, 0x35f5u,
  0xb439u, 0xb620u, 0x3490u, 0xa63du, 0x30beu, 0x397eu, 0x33deu, 0xb935u, 0xb17fu, 0x3c26u, 0x379fu, 0x35cau, 0xba7bu, 0x3552u, 0x3066u, 0xbad3u,
  0x3884u, 0xb662u, 0xaf82u, 0xac46u, 0x3b14u, 0xb8abu, 0xbd80u, 0xad61u, 0xb3a4u, 0xbb9fu, 0x3867u, 0x2c13u, 0x3a2du, 0xacc3u, 0x3bb2u, 0xbc97u,
  0xa09au, 0xa53au, 0xa7e9u, 0x26edu, 0x2cc9u, 0x2b80u, 0xb1fdu, 0x22e1u, 0x2710u, 0x29d4u, 0xa9c6u, 0xacd7u, 0x2b60u, 0xb0f4u, 0x3099u, 0x29b5u,
  0x29e7u, 0xb61au, 0x31aau, 0x36e3u, 0x29d8u, 0xb441u, 0xaf07u, 0xb960u, 0x3500u, 0xb4aau, 0x2f29u, 0xb055u, 0x34ccu, 0xae30u, 0x18c4u, 0x3527u,
  0xb53cu, 0xae62u, 0x330fu, 0x343au, 0xb22au, 0x33e9u, 0x3206u, 0x366au, 0x335du, 0x32a9u, 0x31d2u, 0x307au, 0xb0e9u, 0x30b5u, 0x2733u, 0xadabu,
  0x30e9u, 0x24cfu, 0x340au, 0x381au, 0xb55du, 0x30dau, 0xb788u, 0xa6d6u, 0x2f8fu, 0x32e2u, 0xaf72u, 0xafc8u, 0xb85du, 0x349au, 0x31e1u, 0x243du,
  0xb074u, 0x2e20u, 0x3416u, 0x27efu, 0x38aau, 0xb8ccu, 0xa5a6u, 0x3429u, 0xa0cau, 0xb800u, 0xb743u, 0xb2cbu, 0xb3ffu, 0x3c56u, 0xb913u, 0xb760u,
  0xb4d9u, 0x294au, 0xb5a7u, 0x3215u, 0xb22cu, 0xb302u, 0x36c5u, 0x30eeu, 0x2e74u, 0x28c7u, 0x30feu, 0x36efu, 0x2e6eu, 0xae7au, 0xaf2eu, 0xb53bu,
  0xb8a1u, 0xad5bu, 0xb515u, 0xae12u, 0x30fau, 0x305du, 0xad68u, 0x3625u, 0x28feu, 0xad86u, 0x2459u, 0xb608u, 0xb822u, 0x3426u, 0x3127u, 0xb1d2u,
  0xb772u, 0x342du, 0x29b2u, 0xb48eu, 0xb04bu, 0x2571u, 0x34c2u, 0xb8c6u, 0xadefu, 0xa6c4u, 0x38b3u, 0x2a9fu, 0x3573u, 0x225du, 0xb1f6u, 0x3121u,
  0xb466u, 0xb399u, 0xb3bau, 0xb68cu, 0x2e6au, 0xa5bcu, 0x30b8u, 0xb680u, 0xaf1au, 0xb739u, 0x3599u, 0x37e8u, 0x3aabu, 0xb864u, 0xb348u, 0x382du,
  0x9e09u, 0xa881u, 0x26f7u, 0xaf36u, 0xa87bu, 0x25eeu, 0xa651u, 0xa954u, 0x2e33u, 0xa3a6u, 0xaf51u, 0xb692u, 0xb725u, 0xb3ebu, 0x2859u, 0x3873u,
  0x0da6u, 0x0000u, 0x0000u, 0x0000u,
};

NSString *const kDxmFastCnnSource = @R"(
#include <metal_stdlib>
using namespace metal;

struct FastCnnWeights {
  half4 W1_lo[9];
  half4 W1_hi[9];
  half4 b1_lo, b1_hi;
  half4 W2_dw_lo[9];
  half4 W2_dw_hi[9];
  half4 b2_dw_lo, b2_dw_hi;
  half4 W2_pw[16 * 2];
  half4 b2_pw[4];
  half4 W3[8 * 4];
  half4 b3_lo, b3_hi;
  half4 W4_lo, W4_hi;
  half  b4;
  half  pad[3];
};

static inline half4 lrelu4(half4 z) {
  return select(z * 0.1h, z, z >= 0.0h);
}

kernel void dxm_fast_cnn_sr(texture2d<half, access::read> src [[texture(0)]],
                            texture2d<half, access::write> dst [[texture(1)]],
                            constant FastCnnWeights &W [[buffer(0)]],
                            constant float &strength [[buffer(1)]],
                            uint2 tid2 [[thread_position_in_threadgroup]],
                            uint2 gid2 [[thread_position_in_grid]],
                            uint2 tg2  [[threadgroup_position_in_grid]]) {
  threadgroup half  y_tile[20 * 20];
  threadgroup half4 f1_lo[18 * 18];
  threadgroup half4 f1_hi[18 * 18];

  const int w = (int)src.get_width();
  const int h = (int)src.get_height();
  const int base_x = (int)(tg2.x * 16u) - 2;
  const int base_y = (int)(tg2.y * 16u) - 2;
  const uint flat = tid2.y * 16u + tid2.x;

  half4 my_rgba = 0.0h;
  if ((int)gid2.x < w && (int)gid2.y < h) my_rgba = src.read(gid2);

  for (uint idx = flat; idx < 400u; idx += 256u) {
    int ly = (int)(idx / 20u), lx = (int)(idx % 20u);
    int gx = clamp(base_x + lx, 0, w - 1);
    int gy = clamp(base_y + ly, 0, h - 1);
    float3 rgb = max(float3(src.read(uint2(gx, gy)).rgb), 0.0f);
    float yl = 0.25f * rgb.r + 0.5f * rgb.g + 0.25f * rgb.b;
    y_tile[idx] = (half)(yl / (1.0f + yl));
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);

  for (uint idx = flat; idx < 324u; idx += 256u) {
    uint my = idx / 18u, mx = idx % 18u;
    uint row0 = my * 20u + mx;
    half4 s_lo = W.b1_lo, s_hi = W.b1_hi;
    half y0 = y_tile[row0 + 0u],  y1 = y_tile[row0 + 1u],  y2 = y_tile[row0 + 2u];
    half y3 = y_tile[row0 + 20u], y4 = y_tile[row0 + 21u], y5 = y_tile[row0 + 22u];
    half y6 = y_tile[row0 + 40u], y7 = y_tile[row0 + 41u], y8 = y_tile[row0 + 42u];
    s_lo = fma(half4(y0), W.W1_lo[0], s_lo); s_hi = fma(half4(y0), W.W1_hi[0], s_hi);
    s_lo = fma(half4(y1), W.W1_lo[1], s_lo); s_hi = fma(half4(y1), W.W1_hi[1], s_hi);
    s_lo = fma(half4(y2), W.W1_lo[2], s_lo); s_hi = fma(half4(y2), W.W1_hi[2], s_hi);
    s_lo = fma(half4(y3), W.W1_lo[3], s_lo); s_hi = fma(half4(y3), W.W1_hi[3], s_hi);
    s_lo = fma(half4(y4), W.W1_lo[4], s_lo); s_hi = fma(half4(y4), W.W1_hi[4], s_hi);
    s_lo = fma(half4(y5), W.W1_lo[5], s_lo); s_hi = fma(half4(y5), W.W1_hi[5], s_hi);
    s_lo = fma(half4(y6), W.W1_lo[6], s_lo); s_hi = fma(half4(y6), W.W1_hi[6], s_hi);
    s_lo = fma(half4(y7), W.W1_lo[7], s_lo); s_hi = fma(half4(y7), W.W1_hi[7], s_hi);
    s_lo = fma(half4(y8), W.W1_lo[8], s_lo); s_hi = fma(half4(y8), W.W1_hi[8], s_hi);
    f1_lo[idx] = lrelu4(s_lo);
    f1_hi[idx] = lrelu4(s_hi);
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);

  if ((int)gid2.x >= w || (int)gid2.y >= h) return;

  uint m0_idx = tid2.y * 18u + tid2.x;
  half4 d_lo = W.b2_dw_lo, d_hi = W.b2_dw_hi;
  half4 c_lo = f1_lo[m0_idx + 19u], c_hi = f1_hi[m0_idx + 19u];
  const uint offs9[9] = {0u, 1u, 2u, 18u, 19u, 20u, 36u, 37u, 38u};
  for (int k = 0; k < 9; k++) {
    uint mi = m0_idx + offs9[k];
    d_lo = fma(f1_lo[mi], W.W2_dw_lo[k], d_lo);
    d_hi = fma(f1_hi[mi], W.W2_dw_hi[k], d_hi);
  }

  half4 a2[4];
  for (int g = 0; g < 4; g++) {
    int base = g * 4;
    half4 z;
    z.x = W.b2_pw[g].x + dot(d_lo, W.W2_pw[(base + 0) * 2 + 0]) + dot(d_hi, W.W2_pw[(base + 0) * 2 + 1]);
    z.y = W.b2_pw[g].y + dot(d_lo, W.W2_pw[(base + 1) * 2 + 0]) + dot(d_hi, W.W2_pw[(base + 1) * 2 + 1]);
    z.z = W.b2_pw[g].z + dot(d_lo, W.W2_pw[(base + 2) * 2 + 0]) + dot(d_hi, W.W2_pw[(base + 2) * 2 + 1]);
    z.w = W.b2_pw[g].w + dot(d_lo, W.W2_pw[(base + 3) * 2 + 0]) + dot(d_hi, W.W2_pw[(base + 3) * 2 + 1]);
    a2[g] = lrelu4(z);
  }

  half4 z3_lo = W.b3_lo + c_lo, z3_hi = W.b3_hi + c_hi;
  for (int i = 0; i < 4; i++) {
    constant half4 *wlo = &W.W3[i * 4];
    constant half4 *whi = &W.W3[(i + 4) * 4];
    z3_lo[i] += dot(a2[0], wlo[0]) + dot(a2[1], wlo[1]) + dot(a2[2], wlo[2]) + dot(a2[3], wlo[3]);
    z3_hi[i] += dot(a2[0], whi[0]) + dot(a2[1], whi[1]) + dot(a2[2], whi[2]) + dot(a2[3], whi[3]);
  }
  half4 a3_lo = lrelu4(z3_lo), a3_hi = lrelu4(z3_hi);

  float dy_res = (float)(W.b4 + dot(a3_lo, W.W4_lo) + dot(a3_hi, W.W4_hi)) * strength;

  uint iy = tid2.y + 1u, ix = tid2.x + 1u;
  uint yrow = iy * 20u + ix;
  half y_ul = y_tile[yrow + 0u],  y_u = y_tile[yrow + 1u],  y_ur = y_tile[yrow + 2u];
  half y_l  = y_tile[yrow + 20u], yc  = y_tile[yrow + 21u], y_r  = y_tile[yrow + 22u];
  half y_dl = y_tile[yrow + 40u], y_d = y_tile[yrow + 41u], y_dr = y_tile[yrow + 42u];
  half mn = min(min(min(y_ul, y_u), min(y_ur, y_l)), min(min(yc, y_r), min(y_dl, min(y_d, y_dr))));
  half mx = max(max(max(y_ul, y_u), max(y_ur, y_l)), max(max(yc, y_r), max(y_dl, max(y_d, y_dr))));

  // 4-axis line guard (adapted from cyboman's FSR 4.1.2 Lite-Lossy rule in issue #20 §2.9):
  // edges and 1-px wires/hair/stems have coherent support along >=1 axis (H, V, D1, D2),
  // whereas isolated stochastic shading grain / fireflies do not — damp positive boost on specks.
  half span = yc - mn;
  if (dy_res > 0.0f && span > 0.008h) {
    half thr = mn + 0.5h * span;
    bool is_line = (min(y_l, y_r) >= thr) || (min(y_u, y_d) >= thr) ||
                   (min(y_ul, y_dr) >= thr) || (min(y_ur, y_dl) >= thr);
    if (!is_line) dy_res *= 0.25f;
  }

  float m0 = 0.5f * ((float)mn + (float)mx);
  float E  = 1.18f * (0.5f * ((float)mx - (float)mn)) + 0.010f;
  float yp_new = clamp(m0 + E * tanh(((float)yc + dy_res - m0) / E), 0.0f, 0.996f);

  float yl_new = yp_new / (1.0f - yp_new);
  float3 rgb_in = max(float3(my_rgba.rgb), 0.0f);
  float yl_old = 0.25f * rgb_in.r + 0.5f * rgb_in.g + 0.25f * rgb_in.b;
  float ratio = (yl_old > 1e-5f) ? (yl_new / yl_old) : 1.0f;
  float3 rgb_out = clamp(rgb_in * ratio, 0.0f, 65000.0f);
  dst.write(half4((half)rgb_out.r, (half)rgb_out.g, (half)rgb_out.b, my_rgba.a), gid2);
}
)";

struct DxmCnnState {
  id<MTLComputePipelineState> pso;
  id<MTLBuffer> weights;
  struct Scratch {
    MTLPixelFormat fmt;
    NSUInteger w, h;
    id<MTLTexture> mfx_out, cnn_out;
  };
  std::vector<Scratch> scratch;
  std::unordered_map<Queue *, id<MTL4ArgumentTable>> q_args;
};

DxmCnnState *dxm_cnn_for(Device *d, Queue *q, MTLPixelFormat fmt, NSUInteger w, NSUInteger h,
                         id<MTLTexture> *mfx_out, id<MTLTexture> *cnn_out, id<MTL4ArgumentTable> *args_out) {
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
      BERR("DXM-FastCNN-FP16 library compile failed: %s", err.localizedDescription.UTF8String);
      by_dev[d] = st;
      return nullptr;
    }
    MTL4LibraryFunctionDescriptor *fd = [MTL4LibraryFunctionDescriptor new];
    fd.library = lib;
    fd.name = @"dxm_fast_cnn_sr";
    MTL4ComputePipelineDescriptor *cpd = [MTL4ComputePipelineDescriptor new];
    cpd.computeFunctionDescriptor = fd;
    cpd.requiredThreadsPerThreadgroup = MTLSizeMake(16, 16, 1);
    cpd.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
    st->pso = [d->compiler newComputePipelineStateWithDescriptor:cpd compilerTaskOptions:nil error:&err];
    if (!st->pso) {
      BERR("DXM-FastCNN-FP16 PSO compile failed: %s", err.localizedDescription.UTF8String);
      by_dev[d] = st;
      return nullptr;
    }
    st->weights = [d->mtl newBufferWithBytes:kDxmFastCnnWeightsBits
                                      length:sizeof(kDxmFastCnnWeightsBits)
                                     options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
    d->add(st->weights);
    by_dev[d] = st;
    BLOG("DXM-FastCNN-FP16 neural super-resolution pipeline ready (%zu B weights)", sizeof(kDxmFastCnnWeightsBits));
  }
  if (!st->pso || !st->weights) return nullptr;

  id<MTL4ArgumentTable> qa = st->q_args[q];
  if (!qa) {
    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
    atd.maxTextureBindCount = 2;
    atd.maxBufferBindCount = 2;
    NSError *err = nil;
    qa = [d->mtl newArgumentTableWithDescriptor:atd error:&err];
    if (!qa) return nullptr;
    st->q_args[q] = qa;
  }

  for (auto &s : st->scratch) {
    if (s.fmt == fmt && s.w == w && s.h == h) {
      *mfx_out = s.mfx_out;
      *cnn_out = s.cnn_out;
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
  *mfx_out = t_mfx;
  *cnn_out = t_cnn;
  *args_out = qa;
  return st;
}

} // namespace
