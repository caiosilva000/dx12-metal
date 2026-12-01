// MetalFX Frame Generation (MTL4FXFrameInterpolator): async/queued interpolation & pacing.
// Extracted from present.mm so all Frame Gen logic lives in one dedicated module.
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>
#include "present_internal.hpp"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <mutex>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

namespace d3d12mtl::backend {

// Waits (bounded) until the frame generation queue has finished everything committed to it (and
// the worker thread has run every job it was given).
void fg_queue_idle(SwapChain *S) {
  if (S->fg_worker) dispatch_sync(S->fg_worker, ^{});
  if (S->fg_ev && S->fg_ev.signaledValue < S->fg_ev_val &&
      ![S->fg_ev waitUntilSignaledValue:S->fg_ev_val timeoutMS:2000])
    BERR("MetalFX frame generation: its queue did not finish in 2 s (%llu of %llu)", (unsigned long long)S->fg_ev.signaledValue,
         (unsigned long long)S->fg_ev_val);
}

// ---- MetalFX frame generation state (one game at a time) ----
namespace {
struct FgFrame {
  id<MTLTexture> depth, motion;
  d3dmtl_cmd_metalfx_fg_prepare p;
  uint64_t seq = 0;
};
std::mutex &fg_lock = *new std::mutex; // never destroyed: presents can race the process exit
FgFrame fg_latest;
uint64_t fg_taken = 0;
}

void fg_record_impl(const d3dmtl_cmd_metalfx_fg_prepare *c, id<MTLTexture> depth, id<MTLTexture> motion) {
  std::lock_guard<std::mutex> g(fg_lock);
  fg_latest.depth = depth;
  fg_latest.motion = motion;
  fg_latest.p = *c;
  fg_latest.seq++;
}

static bool fg_take(FgFrame *out) {
  std::lock_guard<std::mutex> g(fg_lock);
  if (!fg_latest.seq || fg_latest.seq == fg_taken) return false;
  fg_taken = fg_latest.seq;
  *out = fg_latest;
  return true;
}

// Frame generation present: interpolate between the previous and this back buffer with MetalFX,
// show the generated frame now and the real one half a frame later. Returns false when it cannot
// (first frame, failure): the caller presents normally.
// D3D12MTL_FG_PREV_COPY=1: copy every real frame for the interpolator's previous colour (as before
// 2026-11-29) instead of using the previous back buffer.
static bool no_prev_reuse() {
  static const bool on = getenv("D3D12MTL_FG_PREV_COPY") && getenv("D3D12MTL_FG_PREV_COPY")[0] == '1';
  return on;
}

static bool fg_present_queued(SwapChain *S, Queue *q, id<MTLTexture> src, const FgFrame &f);
static void fg_count_and_log(SwapChain *S);

static bool fg_present(SwapChain *S, Queue *q, id<MTLTexture> src, const FgFrame &f) {
  Device *d = S->device;
  id<MTLTexture> depth = f.depth, motion = f.motion;
  const bool reshape = !S->fg || S->fg_key_color != src.pixelFormat || S->fg_key_depth != depth.pixelFormat ||
                       S->fg_key_motion != motion.pixelFormat || S->fg_key_in_w != depth.width || S->fg_key_in_h != depth.height ||
                       S->fg_key_out_w != src.width || S->fg_key_out_h != src.height;
  if (reshape) {
    fg_queue_idle(S); // its textures go away
    for (int i = 0; i < 3; i++) {
      for (id<MTLTexture> __strong *t : {&S->fg_ring_c[i], &S->fg_ring_d[i], &S->fg_ring_m[i]})
        if (*t) { d->remove(*t); *t = nil; }
      S->fg_ring_free_at[i] = 0;
    }
    S->fg_ring_prev = -1;
    // Reuse recent MTL4FXFrameInterpolator instances across resolution/FG toggles (capped at 4
    // to keep memory small) so switching presets does not recompile MetalFX pipelines each time.
    struct FgKey {
      const void *dev;
      MTLPixelFormat cf, df, mf;
      NSUInteger iw, ih, ow, oh;
      bool operator==(const FgKey &o) const {
        return dev == o.dev && cf == o.cf && df == o.df && mf == o.mf && iw == o.iw && ih == o.ih && ow == o.ow && oh == o.oh;
      }
    };
    const FgKey key{(__bridge const void *)d->mtl, src.pixelFormat, depth.pixelFormat, motion.pixelFormat,
                    depth.width, depth.height, src.width, src.height};
    static std::mutex &fg_cache_lock = *new std::mutex;
    static auto &fg_cache = *new std::vector<std::pair<FgKey, id<MTL4FXFrameInterpolator>>>;
    id<MTL4FXFrameInterpolator> cached = nil;
    {
      std::lock_guard<std::mutex> g(fg_cache_lock);
      for (size_t i = 0; i < fg_cache.size(); i++) {
        if (fg_cache[i].first == key) {
          cached = fg_cache[i].second;
          // Move to back (MRU).
          auto item = fg_cache[i];
          fg_cache.erase(fg_cache.begin() + (long)i);
          fg_cache.push_back(item);
          break;
        }
      }
    }
    if (cached) {
      S->fg = cached;
      BLOG("MetalFX frame generation: reused cached interpolator %lux%lu -> %lux%lu",
           (unsigned long)depth.width, (unsigned long)depth.height, (unsigned long)src.width, (unsigned long)src.height);
    } else {
      MTLFXFrameInterpolatorDescriptor *fd = [MTLFXFrameInterpolatorDescriptor new];
      fd.colorTextureFormat = src.pixelFormat;
      fd.outputTextureFormat = src.pixelFormat;
      fd.depthTextureFormat = depth.pixelFormat;
      fd.motionTextureFormat = motion.pixelFormat;
      fd.inputWidth = depth.width;
      fd.inputHeight = depth.height;
      fd.outputWidth = src.width;
      fd.outputHeight = src.height;
      S->fg = [fd newFrameInterpolatorWithDevice:d->mtl compiler:d->compiler];
      BERR("MetalFX frame generation: interpolator %lux%lu (depth %lu, motion %lu) -> %lux%lu (colour %lu): %s",
           (unsigned long)depth.width, (unsigned long)depth.height, (unsigned long)depth.pixelFormat, (unsigned long)motion.pixelFormat,
           (unsigned long)src.width, (unsigned long)src.height, (unsigned long)src.pixelFormat, S->fg ? "ok" : "FAILED");
      if (S->fg) {
        std::lock_guard<std::mutex> g(fg_cache_lock);
        if (fg_cache.size() >= 4) fg_cache.erase(fg_cache.begin());
        fg_cache.push_back({key, S->fg});
      }
    }
    S->fg_key_color = src.pixelFormat;
    S->fg_key_depth = depth.pixelFormat;
    S->fg_key_motion = motion.pixelFormat;
    S->fg_key_in_w = depth.width;
    S->fg_key_in_h = depth.height;
    S->fg_key_out_w = src.width;
    S->fg_key_out_h = src.height;
    if (S->fg_prev) d->remove(S->fg_prev);
    if (S->fg_out) d->remove(S->fg_out);
    S->fg_prev = S->fg_out = nil;
    S->fg_prev_src = nil;
    S->fg_have_prev = false;
    if (!S->fg) return false;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat width:src.width
                                                                                height:src.height mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget | S->fg.colorTextureUsage |
               S->fg.outputTextureUsage;
    S->fg_prev = [d->mtl newTextureWithDescriptor:td];
    S->fg_out = [d->mtl newTextureWithDescriptor:td];
    if (!S->fg_prev || !S->fg_out) { S->fg = nil; return false; }
    d->add(S->fg_prev);
    d->add(S->fg_out);
    if (!S->fg_fence) S->fg_fence = [d->mtl newFence];
    auto missing = [](id<MTLTexture> t, MTLTextureUsage want) { return (t.usage & want) != want; };
    if (missing(src, S->fg.colorTextureUsage) || missing(depth, S->fg.depthTextureUsage) || missing(motion, S->fg.motionTextureUsage))
      BERR("MetalFX frame generation: texture usage missing (colour %#lx/%#lx depth %#lx/%#lx motion %#lx/%#lx)",
           (unsigned long)src.usage, (unsigned long)S->fg.colorTextureUsage, (unsigned long)depth.usage,
           (unsigned long)S->fg.depthTextureUsage, (unsigned long)motion.usage, (unsigned long)S->fg.motionTextureUsage);
  }
  if (!S->fg) return false;
  d->commit_residency();

  const double now = CACurrentMediaTime();
  if (S->fg_last > 0) {
    const double dt = now - S->fg_last;
    S->fg_period = S->fg_period > 0 ? S->fg_period * 0.8 + dt * 0.2 : dt;
  }
  S->fg_last = now;

  // D3D12MTL_FG_MIN_FPS=<n> (off by default): below n real frames a second (smoothed), present the real
  // frame alone: interpolation then costs GPU time the game needs and adds latency. Generation resumes
  // above n * 1.15 (no flapping at the threshold).
  static const double min_fps = getenv("D3D12MTL_FG_MIN_FPS") ? atof(getenv("D3D12MTL_FG_MIN_FPS")) : 0;
  if (min_fps > 0 && S->fg_period > 0) {
    const double fps = 1.0 / S->fg_period;
    if (!S->fg_paused && fps < min_fps) {
      S->fg_paused = true;
      BLOG("MetalFX frame generation paused: %.1f real frames a second, below %.1f (D3D12MTL_FG_MIN_FPS)", fps, min_fps);
    } else if (S->fg_paused && fps > min_fps * 1.15) {
      S->fg_paused = false;
      BLOG("MetalFX frame generation resumed: %.1f real frames a second", fps);
    }
    if (S->fg_paused) {
      S->fg_ring_prev = -1;  // (own queue) starts again from the first frame
      S->fg_prev_src = src; // keeps the previous colour current for when it resumes
      return false;         // the caller presents the real frame
    }
  }

  // Off by default: measured in Expedition 33 (2026-11-30), no gain on M1 Pro (the interpolation took
  // 8 ms on its own queue, 14-15 ms with the worker thread, as it then overlaps the game's work).
  static const bool own_queue = getenv("D3D12MTL_FG_QUEUE") && atoi(getenv("D3D12MTL_FG_QUEUE")) != 0;
  if (own_queue) return fg_present_queued(S, q, src, f);

  std::lock_guard<std::mutex> g(q->lock);
  auto copy_to_prev = [&](id<MTL4CommandBuffer> cb) {
    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
    [ce copyFromTexture:src toTexture:S->fg_prev];
    [ce endEncoding];
  };
  auto submit = [&](id<MTL4CommandBuffer> cb, id<MTL4CommandAllocator> alloc, id<CAMetalDrawable> drawable, double after) {
    [cb endCommandBuffer];
    if (drawable) [q->mtl waitForDrawable:drawable];
    id<MTL4CommandBuffer> cbs[] = {cb};
    [q->mtl commit:cbs count:1 options:commit_options(q)];
    if (drawable) {
      [q->mtl signalDrawable:drawable];
      if (after > 0) [drawable presentAfterMinimumDuration:after];
      else [drawable present];
    }
    q->submits++;
    [q->mtl signalEvent:q->timeline value:q->submits];
    q->allocators.push_back({alloc, q->submits});
  };

  if (!S->fg_have_prev) { // first frame: nothing to interpolate from yet
    id<MTL4CommandAllocator> alloc = q->acquire_allocator();
    id<MTL4CommandBuffer> cb = [d->mtl newCommandBuffer];
    [cb beginCommandBufferWithAllocator:alloc];
    copy_to_prev(cb);
    submit(cb, alloc, nil, 0);
    S->fg_prev_src = src;
    S->fg_have_prev = true;
    return false; // and present this frame normally
  }

  const double t_gen0 = CACurrentMediaTime();
  id<CAMetalDrawable> gen = [S->layer nextDrawable];
  S->fg_wait_drawable += CACurrentMediaTime() - t_gen0;
  if (!gen) return false;
  // 1) the generated frame
  id<MTL4CommandAllocator> alloc1 = q->acquire_allocator();
  id<MTL4CommandBuffer> cb1 = [d->mtl newCommandBuffer];
  [cb1 beginCommandBufferWithAllocator:alloc1];
  if (id<MTLResidencySet> rs = S->layer.residencySet) [cb1 useResidencySet:rs];
  {
    id<MTL4ComputeCommandEncoder> before = [cb1 computeCommandEncoder];
    [before barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch | MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
    [before updateFence:S->fg_fence afterEncoderStages:MTLStageDispatch | MTLStageBlit]; // the stages a compute encoder has
    [before endEncoding];
  }
  const d3dmtl_cmd_metalfx_fg_prepare &p = f.p;
  S->fg.colorTexture = src;
  const bool zero_copy = S->fg_prev_src && S->fg_prev_src != src && S->fg_prev_src.pixelFormat == src.pixelFormat &&
                         S->fg_prev_src.width == src.width && S->fg_prev_src.height == src.height && !no_prev_reuse();
  S->fg.prevColorTexture = zero_copy ? S->fg_prev_src : S->fg_prev;
  S->fg.depthTexture = depth;
  S->fg.motionTexture = motion;
  S->fg.outputTexture = S->fg_out;
  S->fg.motionVectorScaleX = p.mv_scale_x;
  S->fg.motionVectorScaleY = p.mv_scale_y;
  S->fg.jitterOffsetX = p.jitter_x;
  S->fg.jitterOffsetY = p.jitter_y;
  S->fg.deltaTime = p.frame_time_ms > 0 ? p.frame_time_ms / 1000.0f : (float)S->fg_period;
  S->fg.nearPlane = p.near_plane;
  S->fg.farPlane = p.far_plane;
  S->fg.fieldOfView = p.fov_y * 57.29578f;
  S->fg.aspectRatio = (float)src.width / (float)src.height;
  S->fg.shouldResetHistory = (p.flags & D3DMTL_MFX_RESET) != 0;
  if (p.render_w && p.render_w <= depth.width) S->fg.contentWidth = p.render_w;
  if (p.render_h && p.render_h <= depth.height) S->fg.contentHeight = p.render_h;
  S->fg.fence = S->fg_fence;
  [S->fg encodeToCommandBuffer:cb1];
  blit_to_drawable(S, cb1, S->fg_out, gen);
  submit(cb1, alloc1, gen, 0);
  S->fg_generated++;

  // 2) the real frame, half a frame later; then it becomes the previous colour
  const double t_real0 = CACurrentMediaTime();
  id<CAMetalDrawable> real = [S->layer nextDrawable];
  S->fg_wait_drawable += CACurrentMediaTime() - t_real0;
  id<MTL4CommandAllocator> alloc2 = q->acquire_allocator();
  id<MTL4CommandBuffer> cb2 = [d->mtl newCommandBuffer];
  [cb2 beginCommandBufferWithAllocator:alloc2];
  if (id<MTLResidencySet> rs = S->layer.residencySet) [cb2 useResidencySet:rs];
  if (real) blit_to_drawable(S, cb2, src, real);
  if (!zero_copy) copy_to_prev(cb2); // (the next frame decides again; the copy keeps fg_prev valid)
  S->fg_prev_src = src;
  submit(cb2, alloc2, real, std::min(S->fg_period * 0.5, 0.05));
  S->presents++;
  // Screenshots as in the normal path (D3D12MTL_SCREENSHOT_DIR): the real frame, and the generated
  // one as frameN_gen*.ppm.
  if (const char *dir = getenv("D3D12MTL_SCREENSHOT_DIR")) {
    std::string trig = std::string(dir) + "/shot";
    bool full = access(trig.c_str(), F_OK) == 0;
    if (full) unlink(trig.c_str());
    if (full || S->presents % 300 == 299) {
      uint32_t bpr = (uint32_t)(src.width * bytes_per_pixel(src.pixelFormat));
      if (bpr) {
        id<MTLBuffer> b_real = [d->mtl newBufferWithLength:(NSUInteger)bpr * src.height options:MTLResourceStorageModeShared];
        id<MTLBuffer> b_gen = [d->mtl newBufferWithLength:(NSUInteger)bpr * src.height options:MTLResourceStorageModeShared];
        d->add(b_real);
        d->add(b_gen);
        d->commit_residency();
        id<MTL4CommandAllocator> alloc3 = q->acquire_allocator();
        id<MTL4CommandBuffer> cb3 = [d->mtl newCommandBuffer];
        [cb3 beginCommandBufferWithAllocator:alloc3];
        id<MTL4ComputeCommandEncoder> ce = [cb3 computeCommandEncoder];
        [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        for (int k = 0; k < 2; k++)
          [ce copyFromTexture:k ? S->fg_out : src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(src.width, src.height, 1) toBuffer:k ? b_gen : b_real destinationOffset:0
          destinationBytesPerRow:bpr destinationBytesPerImage:(NSUInteger)bpr * src.height];
        [ce endEncoding];
        submit(cb3, alloc3, nil, 0);
        [q->timeline waitUntilSignaledValue:q->submits timeoutMS:5000];
        std::string gdir = std::string(dir) + "/gen";
        mkdir(gdir.c_str(), 0755);
        write_screenshot(gdir.c_str(), S->presents, b_gen, src.pixelFormat, (uint32_t)src.width, (uint32_t)src.height, bpr, full ? 1 : 4);
        write_screenshot(dir, S->presents, b_real, src.pixelFormat, (uint32_t)src.width, (uint32_t)src.height, bpr, full ? 1 : 4);
        d->remove(b_real);
        d->remove(b_gen);
      }
    }
  }
  fg_count_and_log(S);
  return true;
}

static std::atomic<uint64_t> g_fgq_us{0}; // GPU time on the frame generation queue (profile)

static void fg_count_and_log(SwapChain *S) {
  S->fps_n += 2; // displayed frames
  const double t = CACurrentMediaTime();
  if (S->fps_t0 == 0) S->fps_t0 = t;
  if (t - S->fps_t0 < 5.0) return;
  const double real_frames = std::max(1.0, S->fps_n / 2.0);
  BLOG("fps: %.1f%s displayed with MetalFX frame generation (%.1f rendered; %llu generated so far); CPU waiting for drawables "
       "%.1f ms, game waiting for the frame generation thread %.1f ms, frame generation queue %.1f ms of GPU per real frame",
       S->fps_n / (t - S->fps_t0), live_tag().c_str(), S->fps_n / 2.0 / (t - S->fps_t0), (unsigned long long)S->fg_generated,
       S->fg_wait_drawable * 1000 / real_frames, S->fg_wait_backlog * 1000 / real_frames, g_fgq_us.exchange(0) / 1000.0 / real_frames);
  S->fg_wait_drawable = 0;
  S->fg_wait_backlog = 0;
  uint64_t gu, gc, gn;
  gpu_gap_stats(&gu, &gc, &gn);
  BLOG("gpu idle (game queue): %.1f ms over %.1f s in %llu gaps (%.1f ms per real frame); %.1f ms of it waiting for work the CPU "
       "committed late",
       gu / 1000.0, t - S->fps_t0, (unsigned long long)gn, gu / 1000.0 / real_frames, gc / 1000.0);
  S->fps_t0 = t;
  S->fps_n = 0;
}

// Frame generation on its own queue (see SwapChain::fg_q). Called with the interpolator ready.
static bool fg_present_queued(SwapChain *S, Queue *q, id<MTLTexture> src, const FgFrame &f) {
  Device *d = S->device;
  id<MTLTexture> depth = f.depth, motion = f.motion;
  if (!S->fg_q) {
    S->fg_q = [d->mtl newMTL4CommandQueue];
    [S->fg_q addResidencySet:d->residency];
    S->fg_ev = [d->mtl newSharedEvent];
    BLOG("MetalFX frame generation: on its own queue (D3D12MTL_FG_QUEUE=1)");
  }
  static const bool async = !getenv("D3D12MTL_FG_ASYNC") || atoi(getenv("D3D12MTL_FG_ASYNC")) != 0;
  if (async && !S->fg_worker) {
    S->fg_worker = dispatch_queue_create("d3d12mtl.framegen", DISPATCH_QUEUE_SERIAL);
    S->fg_backlog = dispatch_semaphore_create(2);
  }
  // At most two frames outstanding on the worker: after this wait, the job of two frames ago is done.
  if (async) {
    const double t_wait0 = CACurrentMediaTime();
    dispatch_semaphore_wait(S->fg_backlog, DISPATCH_TIME_FOREVER);
    S->fg_wait_backlog += CACurrentMediaTime() - t_wait0;
  }
  auto give_back = [&] { if (async) dispatch_semaphore_signal(S->fg_backlog); };
  // 1) game queue: copy this frame's inputs into a ring slot that the frame generation queue is done with
  const int s = S->fg_ring_slot;
  if (S->fg_ev.signaledValue < S->fg_ring_free_at[s] && ![S->fg_ev waitUntilSignaledValue:S->fg_ring_free_at[s] timeoutMS:1000]) {
    BERR("MetalFX frame generation: ring slot %d still in use after 1 s; presenting the real frame", s);
    give_back();
    return false;
  }
  auto ring_tex = [&](id<MTLTexture> __strong &t, id<MTLTexture> like, MTLTextureUsage usage) {
    if (t && t.pixelFormat == like.pixelFormat && t.width == like.width && t.height == like.height) return;
    if (t) d->remove(t);
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:like.pixelFormat width:like.width
                                                                                height:like.height mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = usage | MTLTextureUsageShaderRead;
    t = [d->mtl newTextureWithDescriptor:td];
    if (t) d->add(t);
  };
  ring_tex(S->fg_ring_c[s], src, S->fg.colorTextureUsage);
  ring_tex(S->fg_ring_d[s], depth, S->fg.depthTextureUsage);
  ring_tex(S->fg_ring_m[s], motion, S->fg.motionTextureUsage);
  if (!S->fg_ring_c[s] || !S->fg_ring_d[s] || !S->fg_ring_m[s]) { give_back(); return false; }
  d->commit_residency();
  uint64_t copied;
  {
    std::lock_guard<std::mutex> g(q->lock);
    id<MTL4CommandAllocator> alloc = q->acquire_allocator();
    id<MTL4CommandBuffer> cb = [d->mtl newCommandBuffer];
    [cb beginCommandBufferWithAllocator:alloc];
    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
    [ce copyFromTexture:src toTexture:S->fg_ring_c[s]];
    [ce copyFromTexture:depth toTexture:S->fg_ring_d[s]];
    [ce copyFromTexture:motion toTexture:S->fg_ring_m[s]];
    [ce endEncoding];
    [cb endCommandBuffer];
    id<MTL4CommandBuffer> cbs[] = {cb};
    [q->mtl commit:cbs count:1 options:commit_options(q)];
    q->submits++;
    [q->mtl signalEvent:q->timeline value:q->submits];
    q->allocators.push_back({alloc, q->submits});
    copied = q->submits;
  }
  S->fg_ring_slot = (s + 1) % 3;
  const int prev = S->fg_ring_prev;
  S->fg_ring_prev = s;
  if (prev < 0) { // first frame: nothing to interpolate from yet
    S->fg_ring_free_at[s] = 0;
    S->fg_have_prev = true;
    give_back();
    return false; // the caller presents it normally (on the game queue)
  }

  // 2) frame generation queue: on the worker thread (D3D12MTL_FG_ASYNC, default 1), so that waiting
  // for drawables (about 11 ms per real frame in Expedition 33) does not hold up the game's present.
  // At most two frames are outstanding; the ring slot written at frame N + 3 was last read by frame
  // N + 1, whose job is then finished.
  id<MTLSharedEvent> timeline = q->timeline;
  auto job = [=]() {
    auto fg_alloc = [&]() -> id<MTL4CommandAllocator> {
      const uint64_t done = S->fg_ev.signaledValue;
      for (auto &a : S->fg_allocs)
        if (a.second <= done) { [a.first reset]; a.second = UINT64_MAX; return a.first; }
      id<MTL4CommandAllocator> a = [d->mtl newCommandAllocator];
      S->fg_allocs.push_back({a, UINT64_MAX});
      return a;
    };
    auto fg_submit = [&](id<MTL4CommandBuffer> cb, id<MTL4CommandAllocator> alloc, id<CAMetalDrawable> drawable, double after) {
      [cb endCommandBuffer];
      if (drawable) [S->fg_q waitForDrawable:drawable];
      MTL4CommitOptions *opt = [MTL4CommitOptions new];
      [opt addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
        if (fb.GPUEndTime > fb.GPUStartTime) g_fgq_us += (uint64_t)((fb.GPUEndTime - fb.GPUStartTime) * 1e6);
      }];
      id<MTL4CommandBuffer> cbs[] = {cb};
      [S->fg_q commit:cbs count:1 options:opt];
      if (drawable) {
        [S->fg_q signalDrawable:drawable];
        if (after > 0) [drawable presentAfterMinimumDuration:after];
        else [drawable present];
      }
      [S->fg_q signalEvent:S->fg_ev value:++S->fg_ev_val];
      for (auto &a : S->fg_allocs)
        if (a.first == alloc) a.second = S->fg_ev_val;
    };
    [S->fg_q waitForEvent:timeline value:copied];

    const double t_gen0 = CACurrentMediaTime();
    id<CAMetalDrawable> gen = [S->layer nextDrawable];
    S->fg_wait_drawable += CACurrentMediaTime() - t_gen0;
    if (!gen) { S->fg_ring_free_at[s] = S->fg_ev_val; S->fg_jobs_done++; return; }
    id<MTL4CommandAllocator> alloc1 = fg_alloc();
    id<MTL4CommandBuffer> cb1 = [d->mtl newCommandBuffer];
    [cb1 beginCommandBufferWithAllocator:alloc1];
    if (id<MTLResidencySet> rs = S->layer.residencySet) [cb1 useResidencySet:rs];
    {
      id<MTL4ComputeCommandEncoder> before = [cb1 computeCommandEncoder];
      [before barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch | MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
      [before updateFence:S->fg_fence afterEncoderStages:MTLStageDispatch | MTLStageBlit];
      [before endEncoding];
    }
    const d3dmtl_cmd_metalfx_fg_prepare &p = f.p;
    S->fg.colorTexture = S->fg_ring_c[s];
    S->fg.prevColorTexture = S->fg_ring_c[prev];
    S->fg.depthTexture = S->fg_ring_d[s];
    S->fg.motionTexture = S->fg_ring_m[s];
    S->fg.outputTexture = S->fg_out;
    S->fg.motionVectorScaleX = p.mv_scale_x;
    S->fg.motionVectorScaleY = p.mv_scale_y;
    S->fg.jitterOffsetX = p.jitter_x;
    S->fg.jitterOffsetY = p.jitter_y;
    S->fg.deltaTime = p.frame_time_ms > 0 ? p.frame_time_ms / 1000.0f : (float)S->fg_period;
    S->fg.nearPlane = p.near_plane;
    S->fg.farPlane = p.far_plane;
    S->fg.fieldOfView = p.fov_y * 57.29578f;
    S->fg.aspectRatio = (float)src.width / (float)src.height;
    S->fg.shouldResetHistory = (p.flags & D3DMTL_MFX_RESET) != 0;
    if (p.render_w && p.render_w <= depth.width) S->fg.contentWidth = p.render_w;
    if (p.render_h && p.render_h <= depth.height) S->fg.contentHeight = p.render_h;
    S->fg.fence = S->fg_fence;
    [S->fg encodeToCommandBuffer:cb1];
    blit_to_drawable(S, cb1, S->fg_out, gen);
    fg_submit(cb1, alloc1, gen, 0);
    S->fg_generated++;

    // the real frame, half a frame later
    const double t_real0 = CACurrentMediaTime();
    id<CAMetalDrawable> real = [S->layer nextDrawable];
    S->fg_wait_drawable += CACurrentMediaTime() - t_real0;
    id<MTL4CommandAllocator> alloc2 = fg_alloc();
    id<MTL4CommandBuffer> cb2 = [d->mtl newCommandBuffer];
    [cb2 beginCommandBufferWithAllocator:alloc2];
    if (id<MTLResidencySet> rs = S->layer.residencySet) [cb2 useResidencySet:rs];
    if (real) blit_to_drawable(S, cb2, S->fg_ring_c[s], real);
    fg_submit(cb2, alloc2, real, std::min(S->fg_period * 0.5, 0.05));
    S->presents++;
    // Screenshots (D3D12MTL_SCREENSHOT_DIR): the real frame, and the generated one as gen/frameN*.ppm.
    if (const char *dir = getenv("D3D12MTL_SCREENSHOT_DIR")) {
      std::string trig = std::string(dir) + "/shot";
      bool full = access(trig.c_str(), F_OK) == 0;
      if (full) unlink(trig.c_str());
      uint32_t bpr = (uint32_t)(src.width * bytes_per_pixel(src.pixelFormat));
      if ((full || S->presents % 300 == 299) && bpr) {
        id<MTLBuffer> b_real = [d->mtl newBufferWithLength:(NSUInteger)bpr * src.height options:MTLResourceStorageModeShared];
        id<MTLBuffer> b_gen = [d->mtl newBufferWithLength:(NSUInteger)bpr * src.height options:MTLResourceStorageModeShared];
        d->add(b_real);
        d->add(b_gen);
        d->commit_residency();
        id<MTL4CommandAllocator> alloc3 = fg_alloc();
        id<MTL4CommandBuffer> cb3 = [d->mtl newCommandBuffer];
        [cb3 beginCommandBufferWithAllocator:alloc3];
        id<MTL4ComputeCommandEncoder> ce = [cb3 computeCommandEncoder];
        [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        for (int k = 0; k < 2; k++)
          [ce copyFromTexture:k ? S->fg_out : S->fg_ring_c[s] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(src.width, src.height, 1) toBuffer:k ? b_gen : b_real destinationOffset:0
          destinationBytesPerRow:bpr destinationBytesPerImage:(NSUInteger)bpr * src.height];
        [ce endEncoding];
        fg_submit(cb3, alloc3, nil, 0);
        [S->fg_ev waitUntilSignaledValue:S->fg_ev_val timeoutMS:5000]; // (not fg_queue_idle: this runs on the worker)
        std::string gdir = std::string(dir) + "/gen";
        mkdir(gdir.c_str(), 0755);
        write_screenshot(gdir.c_str(), S->presents, b_gen, src.pixelFormat, (uint32_t)src.width, (uint32_t)src.height, bpr, full ? 1 : 4);
        write_screenshot(dir, S->presents, b_real, src.pixelFormat, (uint32_t)src.width, (uint32_t)src.height, bpr, full ? 1 : 4);
        d->remove(b_real);
        d->remove(b_gen);
      }
    }
    // slot s (this frame) and prev stay in use until here; prev is read by the next frame too, so it is
    // released with this frame's work
    S->fg_ring_free_at[s] = S->fg_ev_val;
    S->fg_ring_free_at[prev] = std::max(S->fg_ring_free_at[prev].load(), S->fg_ev_val);
    S->fg_jobs_done++;
    fg_count_and_log(S);
  };
  if (!async) { job(); return true; }
  auto *heap_job = new std::function<void()>(job);
  dispatch_semaphore_t backlog = S->fg_backlog;
  dispatch_async(S->fg_worker, ^{
    (*heap_job)();
    delete heap_job;
    dispatch_semaphore_signal(backlog);
  });
  return true;
}

bool fg_try_present(SwapChain *S, Queue *q, id<MTLTexture> src) {
  FgFrame fgf;
  const bool taken = fg_take(&fgf);
  const bool fg_on = taken && (fgf.p.flags & D3DMTL_MFX_FG_ENABLED) && fgf.depth && fgf.motion && src;
  if (fg_on) S->layer.displaySyncEnabled = YES; // pacing generated and real frames needs the display clock
  if (fg_on && fg_present(S, q, src, fgf)) return true;
  if (!fg_on) { S->fg_have_prev = false; S->fg_ring_prev = -1; }
  return false;
}

void fg_record(const d3dmtl_cmd_metalfx_fg_prepare *c, id<MTLTexture> depth, id<MTLTexture> motion) {
  fg_record_impl(c, depth, motion);
}

} // namespace d3d12mtl::backend
