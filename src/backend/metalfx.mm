// d3d12mtl Metal 4 backend — MetalFX upscaling, DXM-SR CNN/Next, temporal denoiser, and FXAA.
// SPDX-License-Identifier: LGPL-2.1-or-later
#include "backend.hpp"
#import <MetalFX/MetalFX.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cstring>
#include <mutex>
#include <unordered_map>
#include <utility>
#include <vector>

using namespace d3d12mtl::backend;
#include "metalfx_cnn.inc"

namespace d3d12mtl::backend {

bool dxm_sr_encode(Device *d, Queue *q, id<MTL4CommandBuffer> cb, id<MTLTexture> in, id<MTLTexture> out, uint32_t color_enc) {
  if (live_value("D3D12MTL_MFX_SR", 1.0) <= 0.0) return false;
  id<MTL4ArgumentTable> args = nil;
  DxmCnnState *cnn = dxm_cnn_for(d, q, out.pixelFormat, 0, 0, nullptr, &args);
  if (!cnn || !args) return false;
  const float nn = (float)live_value("D3D12MTL_MFX_NN", 1.0);
  const int sr_next = (int)live_value("D3D12MTL_MFX_NEXT", 3.0);
  const bool use_ms2l = nn > 0.0f && sr_next >= 1 && cnn->pso_ms2l && cnn->weights_ms2l;
  const bool v5 = !use_ms2l && nn > 0.0f && cnn->pso_v5 && cnn->weights_v5;
  // parameters: a ring of slots in one shared buffer (presents in flight stay far below its size)
  static std::mutex &lock = *new std::mutex;
  static id<MTLBuffer> buf;
  static uint32_t slot = 0;
  uint64_t va;
  {
    std::lock_guard<std::mutex> g(lock);
    if (!buf) {
      buf = [d->mtl newBufferWithLength:64 * sizeof(DxmCnnParams) options:MTLResourceStorageModeShared];
      if (!buf) return false;
      d->add(buf);
      d->commit_residency();
    }
    DxmCnnParams *pp = (DxmCnnParams *)buf.contents + slot;
    pp->strength = nn;
    pp->crisp = (float)live_value("D3D12MTL_MFX_CRISP", 0.5);
    pp->pad[0] = color_enc;
    pp->pad[1] = 0;
    va = buf.gpuAddress + slot * sizeof(DxmCnnParams);
    slot = (slot + 1) % 64;
  }
  id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
  [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch | MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
  const bool spatial_enc = color_enc != 0u;
  id<MTLComputePipelineState> pso = use_ms2l ? (spatial_enc && cnn->pso_ms2l_spatial ? cnn->pso_ms2l_spatial : cnn->pso_ms2l)
                                  : v5       ? (spatial_enc && cnn->pso_v5_spatial ? cnn->pso_v5_spatial : cnn->pso_v5)
                                             : (spatial_enc && cnn->pso_v4_spatial ? cnn->pso_v4_spatial : cnn->pso_v4);
  [ce setComputePipelineState:pso];
  [args setTexture:in.gpuResourceID atIndex:0];
  [args setTexture:out.gpuResourceID atIndex:1];
  if (use_ms2l) [args setAddress:cnn->weights_ms2l.gpuAddress atIndex:0];
  else if (v5) [args setAddress:cnn->weights_v5.gpuAddress atIndex:0];
  [args setAddress:va atIndex:1];
  [ce setArgumentTable:args];
  [ce dispatchThreadgroups:MTLSizeMake((out.width + 15) / 16, (out.height + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
  [ce endEncoding];
  return true;
}

// -dxm-aa (D3D12MTL_AA, live): FXAA on the game's image (in -> out, same size and format), before MetalFX's spatial scaler.
bool dxm_aa_encode(Device *d, Queue *q, id<MTL4CommandBuffer> cb, id<MTLTexture> in, id<MTLTexture> out) {
  const double amount = live_value("D3D12MTL_AA", 0.0);
  if (amount <= 0.0) return false;
  id<MTL4ArgumentTable> args = nil;
  DxmCnnState *cnn = dxm_cnn_for(d, q, in.pixelFormat, 0, 0, nullptr, &args);
  if (!cnn || !args || !cnn->pso_aa) return false;
  static std::mutex &lock = *new std::mutex;
  static id<MTLBuffer> buf;
  static uint32_t slot = 0;
  uint64_t va;
  {
    std::lock_guard<std::mutex> g(lock);
    if (!buf) {
      buf = [d->mtl newBufferWithLength:64 * sizeof(DxmCnnParams) options:MTLResourceStorageModeShared];
      if (!buf) return false;
      d->add(buf);
      d->commit_residency();
    }
    DxmCnnParams *pp = (DxmCnnParams *)buf.contents + slot;
    pp->strength = (float)std::min(amount, 1.0); // sub-pixel amount (1 = FXAA's 0.75 x 1.33 quality default)
    pp->crisp = 0;
    pp->pad[0] = in.pixelFormat == MTLPixelFormatRGBA16Float ? 1u : 0u;
    pp->pad[1] = 0;
    va = buf.gpuAddress + slot * sizeof(DxmCnnParams);
    slot = (slot + 1) % 64;
  }
  id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
  [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch | MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
  [ce setComputePipelineState:cnn->pso_aa];
  [args setTexture:in.gpuResourceID atIndex:0];
  [args setTexture:out.gpuResourceID atIndex:1];
  [args setAddress:va atIndex:1];
  [ce setArgumentTable:args];
  [ce dispatchThreadgroups:MTLSizeMake((in.width + 15) / 16, (in.height + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
  [ce endEncoding];
  return true;
}

// MetalFX temporal upscale (used by our NGX/DLSS replacement, src/ngx_metalfx). MetalFX encodes its
// own encoders; a fence orders them after everything before and the queue barrier of the next encoder orders what follows.
MetalfxReplayResult metalfx_encode_upscale(
    Device *d, Queue *q, id<MTL4CommandBuffer> cb, const d3dmtl_cmd_metalfx_upscale *c,
    uint64_t (^alloc_upload)(uint64_t bytes, uint64_t align, void **cpu_out),
    void (^signal_fence)(id<MTLFence> fence),
    void (^mark_ts)(const char *label)) {
  MetalfxReplayResult res = {};
  id<MTLTexture> color = borrow<id<MTLTexture>>(c->color), depth = borrow<id<MTLTexture>>(c->depth),
                 motion = borrow<id<MTLTexture>>(c->motion), output = borrow<id<MTLTexture>>(c->output);
  id<MTLTexture> exposure = c->exposure ? borrow<id<MTLTexture>>(c->exposure) : nil;
  id<MTLTexture> reactive = c->reactive ? borrow<id<MTLTexture>>(c->reactive) : nil;
  if (!color || !depth || !motion || !output) return res;
  if (reactive && (reactive.textureType != MTLTextureType2D || reactive.width != color.width ||
                   reactive.height != color.height || !(reactive.usage & MTLTextureUsageShaderRead)))
    reactive = nil;
  const bool exposure_ok = exposure && exposure.pixelFormat == MTLPixelFormatR16Float;
  if (!exposure_ok) exposure = nil;
  // MetalFX auto exposure (D3D12MTL_MFX_AE=1, live) blacks out whole frames now and then: E33's paused parry
  // tutorial, ~1 frame in 3. Off by default: exposure 1 without a texture.
  const bool auto_exposure = live_value("D3D12MTL_MFX_AE", 0.0) > 0.0 &&
                             ((c->flags & D3DMTL_MFX_AUTO_EXPOSURE) || !exposure_ok);
  // Scalers are kept per configuration (formats, sizes).
  struct Key {
    MTLPixelFormat cf, df, mf, rf, of;
    NSUInteger iw, ih, ow, oh;
    bool ae, dmv, jmv;
    bool operator==(const Key &o) const { return !memcmp(this, &o, sizeof(*this)); }
  } key;
  memset(&key, 0, sizeof(key));
  // Clamp scaler dimensions to the active viewport and texture bounds:
  // - Lies of P may pass c->out_h=1120 for a 1728x1117 output texture (output.height wins).
  // - Stellar Blade passes c->out_h=1117 and a 1728x1117 dilated motion texture with a 1728x1120
  //   pooled output texture; sizing the scaler to 1120 violates MetalFX's outputResolutionMotionVectors
  //   contract (motion.height < outputHeight) and stretches Y.
  const bool disp_mv = (c->flags & D3DMTL_MFX_DISPLAY_RES_MV) != 0;
  NSUInteger out_w = (c->out_w && c->out_w < output.width) ? c->out_w : output.width;
  NSUInteger out_h = (c->out_h && c->out_h < output.height) ? c->out_h : output.height;
  if (disp_mv) {
    out_w = std::min<NSUInteger>(out_w, motion.width);
    out_h = std::min<NSUInteger>(out_h, motion.height);
  }
  const NSUInteger max_in_w = std::min<NSUInteger>({color.width, depth.width, out_w, disp_mv ? color.width : motion.width});
  const NSUInteger max_in_h = std::min<NSUInteger>({color.height, depth.height, out_h, disp_mv ? color.height : motion.height});
  if (!max_in_w || !max_in_h || !out_w || !out_h) return {};
  key = {color.pixelFormat, depth.pixelFormat, motion.pixelFormat,
         reactive ? reactive.pixelFormat : MTLPixelFormatInvalid, output.pixelFormat,
         max_in_w, max_in_h, out_w, out_h, auto_exposure,
         disp_mv, (c->flags & D3DMTL_MFX_JITTERED_MV) != 0};
  // Never destroyed: game threads may still present while the process exits.
  static std::mutex &lock = *new std::mutex;
  static auto &scalers = *new std::vector<std::pair<Key, id<MTL4FXTemporalScaler>>>;
  // Ring of 4 fences so 3+ in-flight frames never clobber an active MetalFX fence on the GPU.
  static id<MTLFence> fences[4];
  static uint32_t fence_slot = 0;
  id<MTL4FXTemporalScaler> sc = nil;
  id<MTLFence> cur_fence = nil;
  {
    std::lock_guard<std::mutex> g(lock);
    for (auto &e : scalers)
      if (e.first == key) sc = e.second;
    if (!sc) {
      MTLFXTemporalScalerDescriptor *td = [MTLFXTemporalScalerDescriptor new];
      td.colorTextureFormat = key.cf;
      td.depthTextureFormat = key.df;
      td.motionTextureFormat = key.mf;
      td.outputTextureFormat = key.of;
      td.inputWidth = key.iw;
      td.inputHeight = key.ih;
      td.outputWidth = key.ow;
      td.outputHeight = key.oh;
      td.autoExposureEnabled = key.ae;
      td.inputContentPropertiesEnabled = YES;
      td.inputContentMinScale = [MTLFXTemporalScalerDescriptor supportedInputContentMinScaleForDevice:d->mtl];
      td.inputContentMaxScale = [MTLFXTemporalScalerDescriptor supportedInputContentMaxScaleForDevice:d->mtl];
      if (key.rf != MTLPixelFormatInvalid) {
        td.reactiveMaskTextureEnabled = YES;
        td.reactiveMaskTextureFormat = key.rf;
      }
      if (@available(macOS 27.0, *)) {
        td.outputResolutionMotionVectorsEnabled = key.dmv;   // DLSS from Unreal: dilated, output-size vectors
        td.jitteredMotionVectorsEnabled = key.jmv;
      }
      sc = [td newTemporalScalerWithDevice:d->mtl compiler:d->compiler];
      if (!sc && key.rf != MTLPixelFormatInvalid) {
        td.reactiveMaskTextureEnabled = NO;
        reactive = nil;
        key.rf = MTLPixelFormatInvalid;
        sc = [td newTemporalScalerWithDevice:d->mtl compiler:d->compiler];
      }
      BERR("MetalFX: temporal scaler %lux%lu -> %lux%lu, formats colour %lu depth %lu motion %lu reactive %lu output %lu, auto exposure %d, "
           "motion texture %lux%lu, output-size motion %d, jittered motion %d: %s",
           (unsigned long)key.iw, (unsigned long)key.ih, (unsigned long)key.ow, (unsigned long)key.oh, (unsigned long)key.cf,
           (unsigned long)key.df, (unsigned long)key.mf, (unsigned long)key.rf, (unsigned long)key.of, key.ae, (unsigned long)motion.width,
           (unsigned long)motion.height, key.dmv, key.jmv, sc ? "ok" : "FAILED");
      if (!sc) return res;
      auto missing = [](id<MTLTexture> t, MTLTextureUsage want) { return (t.usage & want) != want; };
      if (missing(color, sc.colorTextureUsage) || missing(depth, sc.depthTextureUsage) || missing(motion, sc.motionTextureUsage) ||
          missing(output, sc.outputTextureUsage))
        BERR("MetalFX: texture usage missing (colour %#lx/%#lx depth %#lx/%#lx motion %#lx/%#lx output %#lx/%#lx)",
             (unsigned long)color.usage, (unsigned long)sc.colorTextureUsage, (unsigned long)depth.usage,
             (unsigned long)sc.depthTextureUsage, (unsigned long)motion.usage, (unsigned long)sc.motionTextureUsage,
             (unsigned long)output.usage, (unsigned long)sc.outputTextureUsage);
      // Window size changes (alt-tab, fullscreen, DLSS preset switch) make new scalers; keep only 2.
      if (scalers.size() >= 2) scalers.erase(scalers.begin());
      scalers.push_back({key, sc});
    }
    for (int fi = 0; fi < 4; fi++)
      if (!fences[fi]) fences[fi] = [d->mtl newFence];
    cur_fence = fences[fence_slot++ & 3u];
  }
  const NSUInteger in_w = std::min<NSUInteger>(c->render_w ? c->render_w : max_in_w, max_in_w);
  const NSUInteger in_h = std::min<NSUInteger>(c->render_h ? c->render_h : max_in_h, max_in_h);
  const float scale_ratio = (float)out_w / (float)std::max<NSUInteger>(1, in_w);

  // DXM-SR after MetalFX. D3D12MTL_MFX_SR (live, default 1; 0 off). D3D12MTL_MFX_NN (live, default 1; 0 = v4).
  // At 1:1 native DLAA (in == out), MetalFX Temporal AA already renders at native resolution; skip the
  // redundant neural super-resolution pass (~1.4 ms GPU + ~90 MB VRAM) unless D3D12MTL_MFX_DLAA_SR=1.
  const bool is_native_dlaa = (in_w == out_w && in_h == out_h);
  const bool sr_on = live_value("D3D12MTL_MFX_SR", 1.0) > 0.0 &&
                     (!is_native_dlaa || live_value("D3D12MTL_MFX_DLAA_SR", 0.0) > 0.0);
  float sr_crisp = (float)live_value("D3D12MTL_MFX_CRISP", 0.5);
  float sr_nn = (float)live_value("D3D12MTL_MFX_NN", 1.0);
  if (scale_ratio < 1.45f) { // smooth ramp from 0.35 on 1.0x DLAA up to 1.0 at >= 1.45x Quality
    const float gain = 0.35f + 0.65f * std::clamp((scale_ratio - 1.0f) / 0.45f, 0.0f, 1.0f);
    sr_crisp *= gain;
    sr_nn *= gain;
  }
  DxmCnnState::Scratch *cnn_sc = nullptr;
  id<MTL4ArgumentTable> cnn_args = nil;
  DxmCnnState *cnn = sr_on
                         ? dxm_cnn_for(d, q, output.pixelFormat, out_w, out_h, &cnn_sc, &cnn_args)
                         : nullptr;

  id<MTLTexture> cur_mfx = (cnn && cnn_sc) ? cnn_sc->mfx_out[cnn_sc->mfx_slot % 3u] : nil;

  sc.colorTexture = color;
  sc.depthTexture = depth;
  sc.motionTexture = motion;
  sc.outputTexture = cur_mfx ? cur_mfx : output;
  sc.exposureTexture = auto_exposure ? nil : exposure;
  if (key.rf != MTLPixelFormatInvalid) sc.reactiveMaskTexture = reactive;
  sc.inputContentWidth = in_w;
  sc.inputContentHeight = in_h;
  sc.jitterOffsetX = c->jitter_x;
  sc.jitterOffsetY = c->jitter_y;
  sc.motionVectorScaleX = c->mv_scale_x;
  sc.motionVectorScaleY = c->mv_scale_y;
  sc.preExposure = c->pre_exposure > 0 ? c->pre_exposure : 1.0f;
  sc.reset = (c->flags & D3DMTL_MFX_RESET) != 0;
  sc.depthReversed = (c->flags & D3DMTL_MFX_DEPTH_REVERSED) != 0;
  sc.fence = cur_fence;
  signal_fence(cur_fence);
  [sc encodeToCommandBuffer:cb];
  if (fg_capture_enabled())
    fg_capture_record_upscale(d, q, cb, c, depth, motion, in_w, in_h, out_w, out_h);
  if (mark_ts) mark_ts("MetalFX upscale");
  res.encoded = true;
  res.extra_encoders = 1;
  if (cnn && cnn_sc && cur_mfx) {
    // D3D12MTL_MFX_NEXT (live, default 3):
    //   3 = V4 TNR DeepReuse 1:2 (~1.16 ms, ScalarFiLM + motion-adaptive V.hb.zw)
    //   2 = V4 TNR Exact every-frame (~1.21 ms)
    //   1 = MS2L-C8 single-pass (~0.65 ms, ~2x faster than v5)
    //   0 = legacy v5 (or v4 when D3D12MTL_MFX_NN=0)
    const int sr_next = (int)live_value("D3D12MTL_MFX_NEXT", 3.0);
    const bool use_v2 = sr_nn > 0.0f && sr_next >= 2 && cnn->pso_v2_ctx && cnn->pso_v2_tnr &&
                        cnn->weights_v2_ctx && cnn->weights_v2_tnr && cnn_sc->v2_ctx &&
                        cnn_sc->v2_hist[0] && cnn_sc->v2_hist[1];
    const bool use_ms2l = !use_v2 && sr_nn > 0.0f && sr_next == 1 && cnn->pso_ms2l && cnn->weights_ms2l;
    const bool use_v5 = !use_v2 && !use_ms2l && sr_nn > 0.0f && cnn->pso_v5 && cnn->weights_v5;

    id<MTL4ComputeCommandEncoder> after = [cb computeCommandEncoder];
    [after barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch | MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
    [after waitForFence:cur_fence beforeEncoderStages:MTLStageDispatch];

    if (use_v2) {
      const bool reset = (c->flags & D3DMTL_MFX_RESET) != 0;
      if (reset) {
        cnn_sc->v2_has_hist = false;
        cnn_sc->v2_has_ctx = false;
      }
      const bool run_ctx = (sr_next == 2) || !cnn_sc->v2_has_ctx || ((cnn_sc->v2_frame_idx & 1u) == 0u);
      const uint32_t cur_h = cnn_sc->v2_hist_idx & 1u;
      const uint32_t prv_h = cur_h ^ 1u;
      id<MTLTexture> hist_dst = cnn_sc->v2_hist[cur_h];
      id<MTLTexture> hist_prv = cnn_sc->v2_has_hist ? cnn_sc->v2_hist[prv_h] : cur_mfx;

      const NSUInteger mv_w = disp_mv ? out_w : std::max<NSUInteger>(1, in_w);
      const NSUInteger mv_h = disp_mv ? out_h : std::max<NSUInteger>(1, in_h);

      DxmSrV2Params *vp = nullptr;
      uint64_t vp_va = alloc_upload(sizeof(DxmSrV2Params), 16, (void **)&vp);
      const float temp_gain = scale_ratio < 1.45f
                                  ? (0.45f + 0.55f * std::clamp((scale_ratio - 1.0f) / 0.45f, 0.0f, 1.0f))
                                  : 1.0f;
      vp->strength = sr_nn;
      vp->temporal_weight = (float)live_value("D3D12MTL_MFX_TEMPORAL", 0.65) * temp_gain;
      vp->denoise_weight = 1.0f;
      vp->chroma_weight = 0.85f;
      vp->mv_scale_x = c->mv_scale_x / (float)mv_w;
      vp->mv_scale_y = c->mv_scale_y / (float)mv_h;
      vp->scale_norm = std::clamp((scale_ratio - 1.0f) * 0.5f, 0.0f, 1.0f);
      vp->mv_dim = (motion && (mv_w < motion.width || mv_h < motion.height))
                       ? (uint32_t)((mv_w & 0xFFFFu) | ((mv_h & 0xFFFFu) << 16u))
                       : 0u;
      vp->color_enc = 0u;
      const bool has_reactive = reactive != nil && (reactive.usage & MTLTextureUsageShaderRead) != 0;
      vp->flags = (cnn_sc->v2_has_hist ? kDxmSrV2FlagHistoryValid : 0u) |
                  (motion ? kDxmSrV2FlagHasMotion : 0u) |
                  (sr_next >= 3 ? kDxmSrV2FlagDeepReuse : 0u) |
                  kDxmSrV2FlagSpecGuard |
                  (has_reactive ? kDxmSrV2FlagHasReactive : 0u) |
                  (!run_ctx ? kDxmSrV2FlagCtxReused : 0u);
      vp->pad0 = 0u;
      vp->pad1 = 0u;

      if (run_ctx) {
        [after setComputePipelineState:cnn->pso_v2_ctx];
        [cnn_args setTexture:cur_mfx.gpuResourceID atIndex:0];
        [cnn_args setTexture:cnn_sc->v2_ctx.gpuResourceID atIndex:1];
        [cnn_args setAddress:cnn->weights_v2_ctx.gpuAddress atIndex:0];
        [cnn_args setAddress:vp_va atIndex:1];
        [after setArgumentTable:cnn_args];
        [after dispatchThreadgroups:MTLSizeMake((cnn_sc->v2_ctx.width + 15) / 16, (cnn_sc->v2_ctx.height + 15) / 16, 1)
              threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [after barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        cnn_sc->v2_has_ctx = true;
      }

      const bool direct_write = (output.usage & MTLTextureUsageShaderWrite) != 0;
      id<MTLTexture> dst_tex = direct_write ? output : cnn_sc->cnn_out;

      [after setComputePipelineState:cnn->pso_v2_tnr];
      [cnn_args setTexture:cur_mfx.gpuResourceID atIndex:0];
      [cnn_args setTexture:hist_prv.gpuResourceID atIndex:1];
      [cnn_args setTexture:(motion ? motion : cur_mfx).gpuResourceID atIndex:2];
      [cnn_args setTexture:cnn_sc->v2_ctx.gpuResourceID atIndex:3];
      [cnn_args setTexture:dst_tex.gpuResourceID atIndex:4];
      [cnn_args setTexture:hist_dst.gpuResourceID atIndex:5];
      [cnn_args setTexture:(has_reactive ? reactive : cur_mfx).gpuResourceID atIndex:6];
      [cnn_args setAddress:cnn->weights_v2_tnr.gpuAddress atIndex:0];
      [cnn_args setAddress:vp_va atIndex:1];
      [after setArgumentTable:cnn_args];
      [after dispatchThreadgroups:MTLSizeMake((out_w + 15) / 16, (out_h + 15) / 16, 1)
            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
      if (!direct_write) {
        [after barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        [after copyFromTexture:cnn_sc->cnn_out sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                    sourceSize:MTLSizeMake(out_w, out_h, 1)
                     toTexture:output destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
      }
      [after barrierAfterStages:MTLStageDispatch | MTLStageBlit beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
      [after endEncoding];

      cnn_sc->v2_hist_idx ^= 1u;
      cnn_sc->v2_has_hist = true;
      cnn_sc->v2_frame_idx++;
      cnn_sc->mfx_slot++;
      if (mark_ts) mark_ts(sr_next >= 3 ? "DXM-SR-v2-DeepReuse" : "DXM-SR-v2-Exact");
    } else {
      // Invalidate V2 temporal history if user switches live between modes.
      cnn_sc->v2_has_hist = false;
      cnn_sc->v2_has_ctx = false;

      DxmCnnParams *pp = nullptr;
      uint64_t p_va = alloc_upload(sizeof(DxmCnnParams), 16, (void **)&pp);
      pp->strength = sr_nn;
      pp->crisp = sr_crisp;
      pp->pad[0] = 0u; // linear pre-tonemap HDR scene colour
      pp->pad[1] = scale_ratio >= 1.95f ? 1u : 0u; // extra shadow-stipple suppression at Performance / UltraPerf

      const bool direct_write = (output.usage & MTLTextureUsageShaderWrite) != 0;
      id<MTLTexture> dst_tex = direct_write ? output : cnn_sc->cnn_out;

      id<MTLComputePipelineState> pso = use_ms2l ? cnn->pso_ms2l : (use_v5 ? cnn->pso_v5 : cnn->pso_v4);
      [after setComputePipelineState:pso];
      [cnn_args setTexture:cur_mfx.gpuResourceID atIndex:0];
      [cnn_args setTexture:dst_tex.gpuResourceID atIndex:1];
      if (use_ms2l) [cnn_args setAddress:cnn->weights_ms2l.gpuAddress atIndex:0];
      else if (use_v5) [cnn_args setAddress:cnn->weights_v5.gpuAddress atIndex:0];
      [cnn_args setAddress:p_va atIndex:1];
      [after setArgumentTable:cnn_args];
      [after dispatchThreadgroups:MTLSizeMake((out_w + 15) / 16, (out_h + 15) / 16, 1)
            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
      if (!direct_write) {
        [after barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        [after copyFromTexture:cnn_sc->cnn_out sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                    sourceSize:MTLSizeMake(out_w, out_h, 1)
                     toTexture:output destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
      }
      [after barrierAfterStages:MTLStageDispatch | MTLStageBlit beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
      [after endEncoding];
      cnn_sc->mfx_slot++;
      if (mark_ts) mark_ts(use_ms2l ? "DXM-SR-MS2L-C8" : (use_v5 ? "DXM-SR-v5" : "DXM-SR-v4"));
    }
    res.extra_encoders++;
  }
  hud_note_upscale((uint32_t)in_w, (uint32_t)in_h, (uint32_t)out_w, (uint32_t)out_h,
                   cnn != nullptr && cnn_sc != nullptr);
  return res;
}

// DLSS ray reconstruction: MetalFX's temporal denoised scaler.
bool metalfx_encode_denoise(
    Device *d, Queue *q, id<MTL4CommandBuffer> cb, const d3dmtl_cmd_metalfx_denoise *c,
    void (^signal_fence)(id<MTLFence> fence)) {
  (void)q;
  if (@available(macOS 26.0, *)) {
    if (![MTLFXTemporalDenoisedScalerDescriptor supportsMetal4FX:d->mtl]) return false;
    auto tex = [](d3dmtl_handle h) -> id<MTLTexture> { return h ? borrow<id<MTLTexture>>(h) : nil; };
    id<MTLTexture> color = tex(c->color), depth = tex(c->depth), motion = tex(c->motion), diffuse = tex(c->diffuse_albedo),
                   specular = tex(c->specular_albedo), normal = tex(c->normal), rough = tex(c->roughness),
                   output = tex(c->output), exposure = tex(c->exposure), reactive = tex(c->reactive),
                   spec_hit = tex(c->specular_hit_distance), strength_mask = tex(c->denoise_strength_mask),
                   trans_overlay = tex(c->transparency_overlay);
    if (!color || !depth || !motion || !diffuse || !specular || !normal || !rough || !output) return false;
    // MUL-08: validate depth/motion bounds match color dimensions before creating MetalFX denoiser.
    if (depth.width < color.width || depth.height < color.height ||
        motion.width < color.width || motion.height < color.height ||
        diffuse.width < color.width || diffuse.height < color.height ||
        specular.width < color.width || specular.height < color.height ||
        normal.width < color.width || normal.height < color.height ||
        rough.width < color.width || rough.height < color.height) {
      static std::atomic<int> logged_mismatch{0};
      if (logged_mismatch++ < 5)
        BERR("MetalFX denoiser: input texture size mismatch (color=%lux%lu depth=%lux%lu motion=%lux%lu)",
             (unsigned long)color.width, (unsigned long)color.height,
             (unsigned long)depth.width, (unsigned long)depth.height,
             (unsigned long)motion.width, (unsigned long)motion.height);
      return false;
    }
    if (exposure && exposure.pixelFormat != MTLPixelFormatR16Float) exposure = nil;
    auto valid_opt = [&](id<MTLTexture> t) -> id<MTLTexture> {
      return (t && t.textureType == MTLTextureType2D && t.width == color.width && t.height == color.height &&
              (t.usage & MTLTextureUsageShaderRead))
                 ? t
                 : nil;
    };
    reactive = valid_opt(reactive);
    spec_hit = valid_opt(spec_hit);
    strength_mask = valid_opt(strength_mask);
    trans_overlay = valid_opt(trans_overlay);
    const bool ae = (c->flags & D3DMTL_MFX_AUTO_EXPOSURE) || !exposure;
    std::array<uint64_t, 15> key = {color.pixelFormat, depth.pixelFormat, motion.pixelFormat, diffuse.pixelFormat,
                                    specular.pixelFormat, normal.pixelFormat, rough.pixelFormat,
                                    reactive ? reactive.pixelFormat : 0, output.pixelFormat,
                                    color.width << 32 | color.height, output.width << 32 | output.height, ae ? 1u : 0u,
                                    spec_hit ? spec_hit.pixelFormat : 0, strength_mask ? strength_mask.pixelFormat : 0,
                                    trans_overlay ? trans_overlay.pixelFormat : 0};
    id<MTL4FXTemporalDenoisedScaler> sc = nil;
    {
      std::lock_guard<std::mutex> g(d->denoise_lock);
      for (auto &e : d->denoisers)
        if (e.first == key) sc = e.second;
      if (!sc) {
        MTLFXTemporalDenoisedScalerDescriptor *td = [MTLFXTemporalDenoisedScalerDescriptor new];
        td.colorTextureFormat = color.pixelFormat;
        td.depthTextureFormat = depth.pixelFormat;
        td.motionTextureFormat = motion.pixelFormat;
        td.diffuseAlbedoTextureFormat = diffuse.pixelFormat;
        td.specularAlbedoTextureFormat = specular.pixelFormat;
        td.normalTextureFormat = normal.pixelFormat;
        td.roughnessTextureFormat = rough.pixelFormat;
        td.outputTextureFormat = output.pixelFormat;
        td.inputWidth = color.width;
        td.inputHeight = color.height;
        td.outputWidth = output.width;
        td.outputHeight = output.height;
        td.autoExposureEnabled = ae;
        if (reactive) {
          td.reactiveMaskTextureEnabled = YES;
          td.reactiveMaskTextureFormat = reactive.pixelFormat;
        }
        if (spec_hit) {
          td.specularHitDistanceTextureEnabled = YES;
          td.specularHitDistanceTextureFormat = spec_hit.pixelFormat;
        }
        if (strength_mask) {
          td.denoiseStrengthMaskTextureEnabled = YES;
          td.denoiseStrengthMaskTextureFormat = strength_mask.pixelFormat;
        }
        if (trans_overlay) {
          td.transparencyOverlayTextureEnabled = YES;
          td.transparencyOverlayTextureFormat = trans_overlay.pixelFormat;
        }
        sc = [td newTemporalDenoisedScalerWithDevice:d->mtl compiler:d->compiler];
        if (!sc && (reactive || spec_hit || strength_mask || trans_overlay)) {
          td.reactiveMaskTextureEnabled = NO;
          td.specularHitDistanceTextureEnabled = NO;
          td.denoiseStrengthMaskTextureEnabled = NO;
          td.transparencyOverlayTextureEnabled = NO;
          reactive = spec_hit = strength_mask = trans_overlay = nil;
          key[7] = key[12] = key[13] = key[14] = 0;
          sc = [td newTemporalDenoisedScalerWithDevice:d->mtl compiler:d->compiler];
        }
        BERR("MetalFX: temporal denoised scaler %lux%lu -> %lux%lu: %s", (unsigned long)color.width, (unsigned long)color.height,
             (unsigned long)output.width, (unsigned long)output.height, sc ? "ok" : "FAILED");
        if (!sc) return false;
        if (d->denoisers.size() >= 2) d->denoisers.erase(d->denoisers.begin());
        d->denoisers.push_back({key, sc});
      }
    }
    // GAP-D-05 / G8: 4-fence ring for DLSS Ray Reconstruction so back-to-back in-flight frames never alias one MTLFence.
    id<MTLFence> fence = nil;
    {
      std::lock_guard<std::mutex> g(d->denoise_lock);
      uint32_t fi = d->denoise_fence_idx++ & 3u;
      if (!d->denoise_fences[fi]) d->denoise_fences[fi] = [d->mtl newFence];
      fence = d->denoise_fences[fi];
    }
    sc.colorTexture = color;
    sc.depthTexture = depth;
    sc.motionTexture = motion;
    sc.diffuseAlbedoTexture = diffuse;
    sc.specularAlbedoTexture = specular;
    sc.normalTexture = normal;
    sc.roughnessTexture = rough;
    sc.outputTexture = output;
    sc.exposureTexture = ae ? nil : exposure;
    sc.reactiveMaskTexture = reactive;
    sc.specularHitDistanceTexture = spec_hit;
    sc.denoiseStrengthMaskTexture = strength_mask;
    sc.transparencyOverlayTexture = trans_overlay;
    sc.jitterOffsetX = c->jitter_x;
    sc.jitterOffsetY = c->jitter_y;
    sc.motionVectorScaleX = c->mv_scale_x;
    sc.motionVectorScaleY = c->mv_scale_y;
    sc.preExposure = c->pre_exposure > 0 ? c->pre_exposure : 1.0f;
    sc.shouldResetHistory = (c->flags & D3DMTL_MFX_RESET) != 0;
    sc.depthReversed = (c->flags & D3DMTL_MFX_DEPTH_REVERSED) != 0;
    simd_float4x4 w2v, v2c;
    memcpy(&w2v, c->world_to_view, sizeof(w2v));
    memcpy(&v2c, c->view_to_clip, sizeof(v2c));
    sc.worldToViewMatrix = w2v;
    sc.viewToClipMatrix = v2c;
    sc.fence = fence;
    signal_fence(fence);
    [sc encodeToCommandBuffer:cb];
    return true;
  }
  return false;
}

} // namespace d3d12mtl::backend
