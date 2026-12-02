// MetalFX Frame Generation (MTL4FXFrameInterpolator): async/queued interpolation & pacing.
// Extracted from present.mm so all Frame Gen logic lives in one dedicated module.
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>
#include "present_internal.hpp"
#include "anr_runtime.hpp"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

namespace d3d12mtl::backend {

struct AnrConvert {
  uint32_t width, height, rw, rh, encoding, reversed;
  float white_nits;
  uint32_t ui_mode;
  float ui_noise_floor;
  uint32_t anr_w, anr_h; // the network's size (D3D12MTL_ANR_SCALE); width/height are the output's
  float sharp;           // export: contrast-adaptive sharpening of the upscaled generated frame
};
static_assert(sizeof(AnrConvert) == 48, "AnrConvert ABI");

struct AnrState {
  std::unique_ptr<anr::Runtime> rt;
  id<MTLComputePipelineState> pso_import = nil, pso_import_dm = nil, pso_export = nil;
  id<MTLTexture> color = nil, depth = nil, motion = nil, generated = nil;
  id<MTLTexture> out[2][3] = {};
  id<MTLTexture> real_copy[2] = {};
  id<MTLBuffer> constants[4] = {};
  id<MTL4ArgumentTable> import_args[4] = {}, export_args[4][3] = {};
  id<MTL4ArgumentTable> present_args[2][4] = {};
  id<MTL4CommandQueue> pq = nil;
  id<MTLSharedEvent> pq_ev = nil;
  uint64_t pq_val = 0;
  std::atomic<uint64_t> set_free_at[2] = {};
  std::vector<std::pair<id<MTL4CommandAllocator>, uint64_t>> pq_allocs;
  dispatch_queue_t worker = nil;
  dispatch_semaphore_t sem = nil;
  unsigned next_set = 0;
  uint64_t slot_done[4] = {};
  unsigned next_slot = 0;
  uint32_t w = 0, h = 0;
  uint32_t aw = 0, ah = 0; // the network's size (D3D12MTL_ANR_SCALE)
  int color_enc = -1;
  MTLPixelFormat out_fmt = MTLPixelFormatInvalid;
  MTLPixelFormat src_fmt = MTLPixelFormatInvalid;
  std::atomic<bool> have_history{false};
  bool swap_pending = false;
  std::atomic<bool> shutting_down{false};
  double last_wall = 0;
  std::string fail_key;

  void wait_idle() {
    if (worker) dispatch_sync(worker, ^{});
    if (pq_ev && pq_ev.signaledValue < pq_val && ![pq_ev waitUntilSignaledValue:pq_val timeoutMS:500])
      BERR("ANR frame generation: present queue did not finish in 0.5 s");
  }

  void release_gpu(Device *d) {
    shutting_down.store(true, std::memory_order_release);
    wait_idle();
    shutting_down.store(false, std::memory_order_release);
    for (id<MTLTexture> __strong *t : {&color, &depth, &motion, &generated,
                                       &out[0][0], &out[0][1], &out[0][2],
                                       &out[1][0], &out[1][1], &out[1][2],
                                       &real_copy[0], &real_copy[1]}) {
      if (*t) { d->remove(*t); *t = nil; }
    }
    for (int i = 0; i < 4; i++) {
      if (constants[i]) { d->remove(constants[i]); constants[i] = nil; }
      import_args[i] = nil;
      export_args[i][0] = export_args[i][1] = export_args[i][2] = nil;
      slot_done[i] = 0;
    }
    for (int s = 0; s < 2; s++) {
      set_free_at[s] = 0;
      for (int k = 0; k < 4; k++) present_args[s][k] = nil;
    }
    rt.reset();
    have_history = false;
    swap_pending = false;
  }
};

// Waits (bounded) until the frame generation queue has finished everything committed to it (and
// the worker thread has run every job it was given).
void fg_queue_idle(SwapChain *S) {
  const bool was_shutting_down = S->fg_shutting_down.exchange(true, std::memory_order_acq_rel);
  if (S->anr) {
    S->anr->shutting_down.store(true, std::memory_order_release);
    S->anr->wait_idle();
    if (!was_shutting_down) S->anr->shutting_down.store(false, std::memory_order_release);
  }
  if (S->fg_worker) dispatch_sync(S->fg_worker, ^{});
  if (S->fg_ev && S->fg_ev.signaledValue < S->fg_ev_val &&
      ![S->fg_ev waitUntilSignaledValue:S->fg_ev_val timeoutMS:2000])
    BERR("MetalFX frame generation: its queue did not finish in 2 s (%llu of %llu)", (unsigned long long)S->fg_ev.signaledValue,
         (unsigned long long)S->fg_ev_val);
  if (!was_shutting_down) S->fg_shutting_down.store(false, std::memory_order_release);
}

void fg_invalidate_history(SwapChain *S) {
  if (!S) return;
  S->fg_have_prev = false;
  S->fg_ring_prev = -1;
  if (S->anr) S->anr->have_history.store(false, std::memory_order_release);
}

void fg_destroy(SwapChain *S) {
  if (S && S->anr) {
    S->anr->release_gpu(S->device);
    delete S->anr;
    S->anr = nullptr;
  }
}

// ---- MetalFX / ANR frame generation state (one game at a time) ----
namespace {
struct FgFrame {
  id<MTLTexture> depth, motion, hudless;
  d3dmtl_cmd_metalfx_fg_prepare p;
  uint64_t seq = 0;
};
std::mutex &fg_lock = *new std::mutex; // never destroyed: presents can race the process exit
FgFrame fg_latest;
uint64_t fg_taken = 0;

NSString *const kAnrHelpersSource = @R"(
#include <metal_stdlib>
using namespace metal;
struct AnrConvert {
  uint width, height, renderWidth, renderHeight;
  uint encoding, depthReversed;
  float whiteNits;
  uint uiMode;
  float uiNoiseFloor;
  uint anrWidth, anrHeight;
  float sharp;
};
inline bool scaled(constant AnrConvert &p) { return p.anrWidth != p.width || p.anrHeight != p.height; }
// Bilinear fetch from a read-only texture at a pixel-centre position `pos` (in that texture's pixels).
inline float4 bilinear(texture2d<float, access::read> t, float2 pos) {
  float2 q = pos - .5f;
  float2 f = fract(q);
  int2 i = int2(floor(q));
  int2 hi = int2(t.get_width() - 1, t.get_height() - 1);
  float4 a = t.read(uint2(clamp(i, int2(0), hi)));
  float4 b = t.read(uint2(clamp(i + int2(1, 0), int2(0), hi)));
  float4 c = t.read(uint2(clamp(i + int2(0, 1), int2(0), hi)));
  float4 d = t.read(uint2(clamp(i + int2(1, 1), int2(0), hi)));
  return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}
inline float3 pq_encode(float3 linear, float nits) {
  float3 y = max(linear, 0.f) * (nits / 10000.f);
  float3 p = pow(clamp(y, 0.f, 1.f), float3(2610.f / 16384.f));
  return pow((3424.f / 4096.f + (2413.f / 128.f) * p) / (1.f + (2392.f / 128.f) * p), float3(2523.f / 32.f));
}
inline float3 pq_decode(float3 code, float nits) {
  float3 p = pow(clamp(code, 0.f, 1.f), float3(32.f / 2523.f));
  return pow(max(p - 3424.f / 4096.f, 0.f) / max(2413.f / 128.f - (2392.f / 128.f) * p, 1.e-7f), float3(16384.f / 2610.f)) * (10000.f / nits);
}
inline float3 srgb_decode(float3 v) { return select(pow((max(v, 0.f) + .055f) / 1.055f, float3(2.4f)), v / 12.92f, v <= .04045f); }
inline float3 srgb_encode(float3 v) { return select(1.055f * pow(max(v, 0.f), float3(1.f / 2.4f)) - .055f, 12.92f * v, v <= .0031308f); }
inline uint2 depth_motion_coord(uint2 gid, constant AnrConvert &p) {
  if (p.renderWidth == p.anrWidth && p.renderHeight == p.anrHeight) return gid;
  return min(uint2((float2(gid) + .5f) * float2(p.renderWidth, p.renderHeight) / float2(p.anrWidth, p.anrHeight)),
             uint2(p.renderWidth - 1u, p.renderHeight - 1u));
}

// encoding bits:
//   0..1 : 0 = linear scRGB HDR, 1 = SDR sRGB code, 2 = HDR10 PQ code
//   bit 3 (8)  : V.B20 native passthrough
//   bit 4 (16) : cleanColor texture has hardware _sRGB format (.read() returns linear)
//   bit 5 (32) : ui texture has hardware _sRGB format (.read() returns linear)
//   bit 6 (64) : output texture expects linear RGB (because swapchain source was _sRGB)
kernel void anr_import(texture2d<float, access::read> color       [[texture(0)]],
                       texture2d<float, access::read> depth       [[texture(1)]],
                       texture2d<float, access::read> motion      [[texture(2)]],
                       texture2d<float, access::write> pq         [[texture(3)]],
                       texture2d<float, access::write> depthCopy  [[texture(4)]],
                       texture2d<float, access::write> motionCopy [[texture(5)]],
                       constant AnrConvert &p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.anrWidth || gid.y >= p.anrHeight) return;
  const uint enc = p.encoding & 3u;
  const bool nativePass = (p.encoding & 8u) != 0u;
  float3 rgb = scaled(p) ? bilinear(color, (float2(gid) + .5f) * float2(p.width, p.height) / float2(p.anrWidth, p.anrHeight)).rgb
                         : color.read(gid).rgb;
  if ((p.encoding & 16u) != 0u && enc == 1u) rgb = srgb_encode(rgb);
  if (!nativePass) {
    if (enc == 1u) rgb = srgb_decode(rgb);
    if (enc != 2u) rgb = pq_encode(rgb, p.whiteNits);
  }
  rgb = select(rgb, float3(0), !isfinite(rgb));
  pq.write(float4(rgb, 1.f), gid);
  uint2 low = depth_motion_coord(gid, p);
  float z = depth.read(low).x;
  if (!isfinite(z)) z = p.depthReversed ? 0.f : 1.f;
  depthCopy.write(float4(z, 0.f, 0.f, 0.f), gid);
  float2 mv = motion.read(low).xy;
  mv = select(mv, float2(0), !isfinite(mv));
  motionCopy.write(float4(mv, 0.f, 0.f), gid);
}

kernel void anr_import_dm(texture2d<float, access::read> depth       [[texture(1)]],
                          texture2d<float, access::read> motion      [[texture(2)]],
                          texture2d<float, access::write> depthCopy  [[texture(4)]],
                          texture2d<float, access::write> motionCopy [[texture(5)]],
                          constant AnrConvert &p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.anrWidth || gid.y >= p.anrHeight) return;
  uint2 low = depth_motion_coord(gid, p);
  float z = depth.read(low).x;
  if (!isfinite(z)) z = p.depthReversed ? 0.f : 1.f;
  depthCopy.write(float4(z, 0.f, 0.f, 0.f), gid);
  float2 mv = motion.read(low).xy;
  mv = select(mv, float2(0), !isfinite(mv));
  motionCopy.write(float4(mv, 0.f, 0.f), gid);
}

kernel void anr_export(texture2d<float, access::read> pq          [[texture(0)]],
                       texture2d<float, access::write> output     [[texture(1)]],
                       texture2d<float, access::read> cleanColor  [[texture(2)]],
                       texture2d<float, access::read> ui          [[texture(3)]],
                       constant AnrConvert &p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.width || gid.y >= p.height) return;
  const uint enc = p.encoding & 3u;
  const bool nativePass = (p.encoding & 8u) != 0u;
  float3 rgb;
  if (scaled(p)) {
    // The network ran smaller: bilinear back to the output size, then contrast-adaptive sharpening
    // (5 taps one output pixel apart, limited to the neighbourhood's range), in the network's encoding.
    const float2 k = float2(p.anrWidth, p.anrHeight) / float2(p.width, p.height);
    const float2 c0 = (float2(gid) + .5f) * k;
    float3 c = bilinear(pq, c0).rgb;
    if (p.sharp > 0.f) {
      float3 n = bilinear(pq, c0 - float2(0, k.y)).rgb, s = bilinear(pq, c0 + float2(0, k.y)).rgb;
      float3 w = bilinear(pq, c0 - float2(k.x, 0)).rgb, e = bilinear(pq, c0 + float2(k.x, 0)).rgb;
      float3 mn = min(c, min(min(n, s), min(w, e))), mx = max(c, max(max(n, s), max(w, e)));
      float3 amp = sqrt(clamp(min(mn, max(1.f - mx, 0.f)) / max(mx, 1.e-4f), 0.f, 1.f));
      float3 wt = -amp * (0.125f * p.sharp);
      c = clamp((c + wt * (n + s + w + e)) / (1.f + 4.f * wt), mn, mx);
    }
    rgb = c;
  } else {
    rgb = pq.read(gid).rgb;
  }
  if (!nativePass && enc != 2u) {
    rgb = pq_decode(rgb, p.whiteNits);
    if (enc == 1u) rgb = srgb_encode(rgb);
  }
  const uint uiMode = p.uiMode & 255u;
  if (uiMode == 2u) {
    float4 hud = ui.read(gid);
    float3 clean = cleanColor.read(gid).rgb;
    if ((p.encoding & 32u) != 0u && enc == 1u) hud.rgb = srgb_encode(hud.rgb);
    if ((p.encoding & 16u) != 0u && enc == 1u) clean = srgb_encode(clean);
    if (all(isfinite(hud.rgb)) && all(isfinite(clean))) {
      float3 delta = hud.rgb - clean;
      float uiDiff = max(abs(delta.x), max(abs(delta.y), abs(delta.z)));
      float upper = max(1.f, max(max(clean.x, max(clean.y, clean.z)), max(hud.x, max(hud.y, hud.z))));
      float lowerB = min(0.f, min(min(clean.x, min(clean.y, clean.z)), min(hud.x, min(hud.y, hud.z))));
      float uiMag = max(upper, -lowerB);
      float3 room = select(max(clean - float3(lowerB), float3(1.e-7f)),
                           max(float3(upper) - clean, float3(1.e-7f)), delta >= 0.f);
      float3 lowerOp = abs(delta) / room;
      float lower = max(lowerOp.x, max(lowerOp.y, lowerOp.z));
      float flr = max(p.uiNoiseFloor, 1.e-7f) * uiMag;
      float contrast = smoothstep(flr, 8.f * flr, uiDiff);
      float uiOp = clamp(lower * 1.2f, 0.f, 1.f) * contrast;
      rgb = hud.rgb + (1.f - uiOp) * (rgb - clean);
    }
  }
  if ((p.encoding & 64u) != 0u && enc == 1u) rgb = srgb_decode(rgb);
  output.write(float4(rgb, 1.f), gid);
}
)";
} // namespace

void fg_record_impl(const d3dmtl_cmd_metalfx_fg_prepare *c, id<MTLTexture> depth, id<MTLTexture> motion,
                    id<MTLTexture> hudless) {
  std::lock_guard<std::mutex> g(fg_lock);
  fg_latest.depth = depth;
  fg_latest.motion = motion;
  fg_latest.hudless = hudless;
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
#if 0
static bool no_prev_reuse() {
  static const bool on = getenv("D3D12MTL_FG_PREV_COPY") && getenv("D3D12MTL_FG_PREV_COPY")[0] == '1';
  return on;
}

static bool fg_present_queued(SwapChain *S, Queue *q, id<MTLTexture> src, const FgFrame &f);
#endif
static void fg_count_and_log(SwapChain *S, uint32_t mult = 2, const char *engine = "ANR 2x");

static bool is_srgb_tex_format(MTLPixelFormat fmt) {
  return fmt == MTLPixelFormatBGRA8Unorm_sRGB || fmt == MTLPixelFormatRGBA8Unorm_sRGB;
}

static MTLPixelFormat anr_writeable_out_format(MTLPixelFormat fmt) {
  switch (fmt) {
  case MTLPixelFormatBGRA8Unorm: return MTLPixelFormatBGRA8Unorm;
  case MTLPixelFormatRGBA8Unorm: return MTLPixelFormatRGBA8Unorm;
  case MTLPixelFormatRGB10A2Unorm:
  case MTLPixelFormatBGR10A2Unorm: return MTLPixelFormatRGB10A2Unorm;
  case MTLPixelFormatRGBA16Float:
  case MTLPixelFormatBGRA8Unorm_sRGB:
  case MTLPixelFormatRGBA8Unorm_sRGB: return MTLPixelFormatRGBA16Float;
  default: return MTLPixelFormatRGBA8Unorm;
  }
}

static bool format_matches_anr_v2_native(MTLPixelFormat fmt, anr::Encoding enc) {
  switch (enc) {
  case anr::Encoding::SRGB8: return fmt == MTLPixelFormatRGBA8Unorm || fmt == MTLPixelFormatBGRA8Unorm;
  case anr::Encoding::SCRGB16: return fmt == MTLPixelFormatRGBA16Float;
  case anr::Encoding::PQ10:
  default: return fmt == MTLPixelFormatRGB10A2Unorm;
  }
}

static std::string resolve_anr_runtime_dir(uint32_t w, uint32_t h) {
  NSString *root = nil;
  if (const char *env = getenv("FSR4_ANR_RUNTIME"); env && *env) {
    root = [NSString stringWithUTF8String:env];
  } else {
    root = [NSHomeDirectory() stringByAppendingPathComponent:@"projects/protium-release/anr_runtime_v20"];
  }
  NSFileManager *fm = NSFileManager.defaultManager;
  NSString *manifest = [root stringByAppendingPathComponent:@"manifest.json"];
  if ([fm fileExistsAtPath:manifest]) return root.UTF8String;
  NSString *prof = [root stringByAppendingPathComponent:[NSString stringWithFormat:@"%ux%u", w, h]];
  if ([fm fileExistsAtPath:[prof stringByAppendingPathComponent:@"manifest.json"]]) return prof.UTF8String;
  return "";
}

namespace {
constexpr int kHotkeyUnset = -999;
std::atomic<int> g_hotkey_mode{kHotkeyUnset};
std::atomic<double> g_last_hotkey_ts{0.0};
std::atomic<double> g_osd_until{0.0};
std::atomic<int> g_osd_mode{2};

const char *fg_mode_name(int m) {
  return m >= 3 ? "ANR 3x" : "ANR 2x";
}
} // namespace

int fg_effective_mode() {
  if (resolve_anr_runtime_dir(1920, 1080).empty()) return -1;
  const int hk = g_hotkey_mode.load(std::memory_order_acquire);
  if (hk == 2 || hk == 3) return hk;
  const int v = (int)std::lround(live_value("D3D12MTL_ANR_FG", 2.0));
  if (v <= 0) return -1;
  return v >= 3 ? 3 : 2;
}

void fg_cycle_hotkey_mode(const char *source) {
  const double now = CACurrentMediaTime();
  const double prev = g_last_hotkey_ts.load(std::memory_order_relaxed);
  if (now - prev < 0.22) return;
  g_last_hotkey_ts.store(now, std::memory_order_relaxed);

  // When in-game FG is enabled, Option+G / F9 strictly toggles between ANR 2x and ANR 3x
  // (turning FG off completely is handled by the game's own Frame Generation menu toggle).
  const int cur = fg_effective_mode();
  if (cur < 0) return;
  const int next = (cur >= 3) ? 2 : 3;
  g_hotkey_mode.store(next, std::memory_order_release);
  g_osd_mode.store(next, std::memory_order_release);
  g_osd_until.store(now + 2.6, std::memory_order_release);
  BERR("Frame generation hotkey (%s): %s -> %s (press Option+G or F9 to switch ANR 2x <-> ANR 3x)",
       source ? source : "key", fg_mode_name(cur), fg_mode_name(next));
}

bool fg_osd_state(int *mode_out, float *alpha_out) {
  const double until = g_osd_until.load(std::memory_order_acquire);
  if (until <= 0.0) return false;
  const double rem = until - CACurrentMediaTime();
  if (rem <= 0.0) return false;
  if (mode_out) *mode_out = g_osd_mode.load(std::memory_order_acquire);
  if (alpha_out) *alpha_out = (float)std::clamp(rem / 0.35, 0.0, 1.0);
  return true;
}

static void pack_anr_frame_constants(uint32_t uw, uint32_t uh, uint32_t rw, uint32_t rh, float mv_sx, float mv_sy,
                                     float jx, float jy, float near_p, float far_p, bool depth_rev, bool state_valid,
                                     uint8_t out[204]) {
  memset(out, 0, 204);
  const float values[] = {
      near_p, far_p, near_p, far_p,
      mv_sx * (float)uw / (float)std::max(1u, rw),
      mv_sy * (float)uh / (float)std::max(1u, rh),
      jx, jy,
  };
  memcpy(out, values, sizeof(values));
  const uint32_t flags = 128u | (depth_rev ? 1u : 0u) | (state_valid ? 256u : 0u);
  memcpy(out + 32, &flags, sizeof(flags));
  const uint32_t sizes[] = {uw, uh, uw, uh, 0, 0, 0, 0, 0, 0};
  memcpy(out + 36, sizes, sizeof(sizes));
  const float camera[] = {1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0};
  memcpy(out + 76, camera, sizeof(camera));
}

// ANR FG-V.B20 neural 2x / 3x frame generation on the presenting queue.
// Returns true when generated + real frames were presented; sets *primed = true when the first/reset
// frame primed ANR history so the caller presents the real frame without falling back to MetalFX FG.
static bool anr_fg_present(SwapChain *S, Queue *q, id<MTLTexture> src, const FgFrame &f, int mult, bool *primed) {
  *primed = false;
  Device *d = S->device;
  id<MTLTexture> depth = f.depth, motion = f.motion;
  const d3dmtl_cmd_metalfx_fg_prepare &p = f.p;
  if (!std::isfinite(p.mv_scale_x) || !std::isfinite(p.mv_scale_y) || p.mv_scale_x == 0.f || p.mv_scale_y == 0.f)
    return false;

  const uint32_t uw = (uint32_t)src.width, uh = (uint32_t)src.height;
  const uint32_t rw = std::min<uint32_t>(p.render_w ? p.render_w : (uint32_t)depth.width, (uint32_t)depth.width);
  const uint32_t rh = std::min<uint32_t>(p.render_h ? p.render_h : (uint32_t)depth.height, (uint32_t)depth.height);
  if (!uw || !uh || !rw || !rh || rw > uw || rh > uh) return false;

  const bool hdr10_pq = swapchain_is_hdr10_pq(S, src);
  const int color_enc = (src.pixelFormat == MTLPixelFormatRGBA16Float) ? 0
                      : hdr10_pq ? 2
                      : 1;
  const MTLPixelFormat out_fmt = anr_writeable_out_format(src.pixelFormat);

  // D3D12MTL_ANR_SCALE (live, default 0.8): the network runs at this fraction of the output size and its
  // frames are upscaled and sharpened (D3D12MTL_ANR_SHARP, default 2) in the export pass; real frames stay
  // at full size. Cost per real frame (tests/bench/anr_bench.mm): 1728x1117 2x 6.2 ms, 3x 7.8 ms; at 2/3
  // size 3.4 / 4.7 ms. Expedition 33, 3x (2026-12-02): full 77.6 shown / 25.9 real fps, 0.8 83.2 / 27.7,
  // 2/3 87.9 / 29.3 but visibly soft generated frames. 1 = full size. The runtime takes 640x360 at least.
  const double anr_scale = std::clamp(live_value("D3D12MTL_ANR_SCALE", 0.8), 0.25, 1.0);
  uint32_t aw = uw, ah = uh;
  if (anr_scale < 0.999) {
    aw = std::max<uint32_t>(640, (uint32_t)std::lround(uw * anr_scale));
    ah = std::max<uint32_t>(360, (uint32_t)std::lround(uh * anr_scale));
    if (aw >= uw || ah >= uh) aw = uw, ah = uh;
  }
  const bool anr_scaled = aw != uw || ah != uh;

  if (!S->anr) S->anr = new AnrState{};
  AnrState *A = S->anr;
  const bool need_init = !A->rt || A->w != uw || A->h != uh || A->aw != aw || A->ah != ah || A->color_enc != color_enc || A->out_fmt != out_fmt ||
                         A->src_fmt != src.pixelFormat;
  if (need_init) {
    char key_buf[128];
    snprintf(key_buf, sizeof(key_buf), "%ux%u:%ux%u:%d:%lu:%lu", uw, uh, aw, ah, color_enc, (unsigned long)out_fmt,
             (unsigned long)src.pixelFormat);
    if (A->fail_key == key_buf) return false;

    const std::string rdir = resolve_anr_runtime_dir(uw, uh);
    if (rdir.empty()) {
      BERR("ANR frame generation: runtime not found (set FSR4_ANR_RUNTIME or place ~/projects/protium-release/anr_runtime_v20); falling back to MetalFX");
      A->fail_key = key_buf;
      return false;
    }

    if (A->rt) {
      A->wait_idle();
      for (int i = 0; i < 4; i++)
        if (A->slot_done[i] && q->timeline.signaledValue < A->slot_done[i])
          [q->timeline waitUntilSignaledValue:A->slot_done[i] timeoutMS:2000];
      A->release_gpu(d);
    }

    auto rt = std::make_unique<anr::Runtime>(d->mtl, rdir);
    const anr::Encoding v2_enc = color_enc == 1 ? anr::Encoding::SRGB8
                               : color_enc == 0 ? anr::Encoding::SCRGB16
                                                : anr::Encoding::PQ10;
    std::string err;
    if (!rt->initialize(err, aw, ah, v2_enc, anr::PhaseMode::ThreeX)) {
      BERR("ANR frame generation: init %ux%u failed (%s); falling back to MetalFX", aw, ah, err.c_str());
      A->fail_key = key_buf;
      return false;
    }

    NSError *merr = nil;
    MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
    ld.source = kAnrHelpersSource;
    id<MTLLibrary> hlib = [d->compiler newLibraryWithDescriptor:ld error:&merr];
    auto make_pso = [&](NSString *name) -> id<MTLComputePipelineState> {
      if (!hlib) return nil;
      MTL4LibraryFunctionDescriptor *fd = [MTL4LibraryFunctionDescriptor new];
      fd.library = hlib;
      fd.name = name;
      MTL4ComputePipelineDescriptor *cpd = [MTL4ComputePipelineDescriptor new];
      cpd.computeFunctionDescriptor = fd;
      cpd.maxTotalThreadsPerThreadgroup = 256;
      cpd.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
      return [d->compiler newComputePipelineStateWithDescriptor:cpd compilerTaskOptions:nil error:&merr];
    };
    A->pso_import = make_pso(@"anr_import");
    A->pso_import_dm = make_pso(@"anr_import_dm");
    A->pso_export = make_pso(@"anr_export");

    const MTLPixelFormat int_fmt = !rt->is_v2() ? MTLPixelFormatRGB10A2Unorm
                                 : rt->encoding() == anr::Encoding::SRGB8 ? MTLPixelFormatRGBA8Unorm
                                 : rt->encoding() == anr::Encoding::SCRGB16 ? MTLPixelFormatRGBA16Float
                                                                            : MTLPixelFormatRGB10A2Unorm;
    auto mk_tex = [&](MTLPixelFormat fmt, MTLTextureUsage extra = MTLTextureUsageShaderWrite, bool net = false) -> id<MTLTexture> {
      MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:net ? aw : uw
                                                                                   height:net ? ah : uh mipmapped:NO];
      td.storageMode = MTLStorageModePrivate;
      td.usage = MTLTextureUsageShaderRead | extra;
      id<MTLTexture> t = [d->mtl newTextureWithDescriptor:td];
      if (t) d->add(t);
      return t;
    };
    A->color = mk_tex(int_fmt, MTLTextureUsageShaderWrite, true);
    A->depth = mk_tex(MTLPixelFormatR32Float, MTLTextureUsageShaderWrite, true);
    A->motion = mk_tex(MTLPixelFormatRG16Float, MTLTextureUsageShaderWrite, true);
    A->generated = mk_tex(int_fmt, MTLTextureUsageShaderWrite, true);
    for (int s = 0; s < 2; s++) {
      for (int k = 0; k < 3; k++)
        A->out[s][k] = mk_tex(out_fmt, MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget);
      A->real_copy[s] = mk_tex(src.pixelFormat, 0);
    }

    if (!A->pq) {
      A->pq = [d->mtl newMTL4CommandQueue];
      [A->pq addResidencySet:d->residency];
      A->pq_ev = [d->mtl newSharedEvent];
      A->worker = dispatch_queue_create("d3d12mtl.anr_present",
                                        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
      A->sem = dispatch_semaphore_create(1);
    }

    bool ok_slots = (A->pq != nil && A->pq_ev != nil && A->worker != nil && A->sem != nil);
    for (int i = 0; i < 4; i++) {
      A->constants[i] = [d->mtl newBufferWithLength:64 options:MTLResourceStorageModeShared];
      if (A->constants[i]) d->add(A->constants[i]);
      else ok_slots = false;
      MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
      atd.maxBufferBindCount = 1;
      atd.maxTextureBindCount = 6;
      A->import_args[i] = [d->mtl newArgumentTableWithDescriptor:atd error:&merr];
      for (int k = 0; k < 3; k++) {
        A->export_args[i][k] = [d->mtl newArgumentTableWithDescriptor:atd error:&merr];
        if (!A->export_args[i][k]) ok_slots = false;
      }
      if (!A->import_args[i]) ok_slots = false;
      A->slot_done[i] = 0;
    }
    MTL4ArgumentTableDescriptor *patd = [MTL4ArgumentTableDescriptor new];
    patd.maxTextureBindCount = 1;
    for (int s = 0; s < 2; s++) {
      for (int k = 0; k < 4; k++) {
        A->present_args[s][k] = [d->mtl newArgumentTableWithDescriptor:patd error:&merr];
        if (!A->present_args[s][k]) ok_slots = false;
      }
    }
    if (!A->pso_import || !A->pso_import_dm || !A->pso_export || !A->color || !A->depth || !A->motion || !A->generated ||
        !A->out[0][0] || !A->out[0][1] || !A->out[0][2] || !A->out[1][0] || !A->out[1][1] || !A->out[1][2] ||
        !A->real_copy[0] || !A->real_copy[1] || !ok_slots) {
      BERR("ANR frame generation: helper pipeline/texture allocation failed; falling back to MetalFX");
      A->release_gpu(d);
      A->fail_key = key_buf;
      return false;
    }

    A->rt = std::move(rt);
    A->w = uw;
    A->h = uh;
    A->aw = aw;
    A->ah = ah;
    A->color_enc = color_enc;
    A->out_fmt = out_fmt;
    A->src_fmt = src.pixelFormat;
    A->fail_key.clear();
    A->have_history = false;
    A->swap_pending = false;
    const int eff_m = mult >= 3 ? 3 : 2;
    g_osd_mode.store(eff_m, std::memory_order_release);
    g_osd_until.store(CACurrentMediaTime() + 2.6, std::memory_order_release);
    BERR("ANR frame generation: %s (%s) ready at %ux%u, network %ux%u (render %ux%u, encoding %s, mode %dx; Option+G / F9 switches 2x <-> 3x)",
         A->rt->release_name().c_str(), A->rt->backend_name().c_str(), uw, uh, aw, ah, rw, rh,
         color_enc == 1 ? "srgb8" : color_enc == 0 ? "scrgb16" : "pq10", eff_m);
  }
  d->commit_residency();

  float near_p = p.near_plane, far_p = p.far_plane;
  if (!std::isfinite(near_p) || near_p > 1e8f) near_p = 1e6f;
  if (!std::isfinite(far_p) || far_p > 1e8f) far_p = 1e6f;
  if (near_p > 0.f && far_p > 0.f && near_p > far_p) std::swap(near_p, far_p);
  if (!(near_p > 0.f)) near_p = 0.1f;
  if (!(far_p > near_p)) far_p = std::max(near_p * 10000.f, 100000.f);
  const float jx = std::isfinite(p.jitter_x) ? std::clamp(p.jitter_x, -0.5f, 0.5f) : 0.f;
  const float jy = std::isfinite(p.jitter_y) ? std::clamp(p.jitter_y, -0.5f, 0.5f) : 0.f;
  const bool depth_rev = (p.flags & D3DMTL_MFX_DEPTH_REVERSED) != 0;

  const double now = CACurrentMediaTime();
  const bool gap = A->last_wall > 0 && (now - A->last_wall) > 0.5;
  A->last_wall = now;
  const bool do_prime = !A->have_history || ((p.flags & D3DMTL_MFX_RESET) != 0) || gap;

  const bool use_hudless = f.hudless && f.hudless != src && f.hudless.width == src.width && f.hudless.height == src.height &&
                           (f.hudless.usage & MTLTextureUsageShaderRead) && live_value("D3D12MTL_ANR_UI", 1.0) > 0.0;
  id<MTLTexture> clean_src = use_hudless ? f.hudless : src;
  id<MTLTexture> ui_src = use_hudless ? src : nil;
  const uint32_t ui_mode = use_hudless ? 2u : 0u;

  const bool is_v2 = A->rt->is_v2();
  const int eff_mult = !is_v2 ? 2 : (mult >= 3 ? 3 : 2);
  const bool clean_srgb = is_srgb_tex_format(clean_src.pixelFormat);
  const bool ui_srgb = ui_src && is_srgb_tex_format(ui_src.pixelFormat);
  const bool out_linear = is_srgb_tex_format(src.pixelFormat);

  const bool color_native = !clean_srgb && (is_v2 ? format_matches_anr_v2_native(clean_src.pixelFormat, A->rt->encoding())
                                                  : (color_enc == 2 && clean_src.pixelFormat == MTLPixelFormatRGB10A2Unorm));
  const bool dm_native = depth.pixelFormat == MTLPixelFormatR32Float && motion.pixelFormat == MTLPixelFormatRG16Float &&
                         rw == uw && rh == uh;
  // A smaller network needs the import (downsample) and the export (upsample) passes.
  const bool direct_import = !anr_scaled && color_native && dm_native;
  const bool dm_only_import = !anr_scaled && !direct_import && is_v2 && color_native;
  const bool direct_export = !anr_scaled && (ui_mode == 0) && !out_linear &&
                             (is_v2 ? format_matches_anr_v2_native(out_fmt, A->rt->encoding())
                                    : (color_enc == 2 && out_fmt == MTLPixelFormatRGB10A2Unorm));

  const float noise_floor = (src.pixelFormat == MTLPixelFormatRGBA16Float) ? 1.e-4f
                          : (src.pixelFormat == MTLPixelFormatRGB10A2Unorm || src.pixelFormat == MTLPixelFormatBGR10A2Unorm)
                              ? (2.5f / 1023.f)
                              : (2.5f / 255.f);
  const uint32_t enc_bits = (uint32_t)color_enc | (is_v2 ? 8u : 0u) | (clean_srgb ? 16u : 0u) | (ui_srgb ? 32u : 0u) |
                            (out_linear ? 64u : 0u);

  const unsigned set_idx = A->next_set;
  const bool async_present = live_value("D3D12MTL_ANR_ASYNC_PRESENT", 1.0) > 0.0;
  if (!do_prime && async_present) {
    const double tw0 = CACurrentMediaTime();
    bool acquired = false;
    for (int attempt = 0; attempt < 6; attempt++) {
      if (dispatch_semaphore_wait(A->sem, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)) == 0) {
        acquired = true;
        break;
      }
      if (!present_fg_allowed() || A->shutting_down.load(std::memory_order_acquire) ||
          S->fg_shutting_down.load(std::memory_order_acquire))
        break;
    }
    S->fg_wait_backlog += CACurrentMediaTime() - tw0;
    if (!acquired) {
      A->have_history = false;
      return false;
    }
    const uint64_t need_ev = A->set_free_at[set_idx].load();
    if (need_ev && A->pq_ev.signaledValue < need_ev)
      [A->pq_ev waitUntilSignaledValue:need_ev timeoutMS:300];
  }

  std::unique_lock<std::mutex> g(q->lock);
  const unsigned slot = A->next_slot;
  A->next_slot = (slot + 1) & 3u;
  if (A->slot_done[slot] && q->timeline.signaledValue < A->slot_done[slot])
    [q->timeline waitUntilSignaledValue:A->slot_done[slot] timeoutMS:1000];

  if (A->swap_pending) {
    A->rt->swap_history();
    A->swap_pending = false;
  }
  A->rt->set_frame_slot(slot);

  const float anr_sharp = anr_scaled ? (float)std::clamp(live_value("D3D12MTL_ANR_SHARP", 2.0), 0.0, 4.0) : 0.f;
  AnrConvert conv = {uw, uh, rw, rh, enc_bits, depth_rev ? 1u : 0u, 203.f, ui_mode, noise_floor, aw, ah, anr_sharp};
  memcpy(A->constants[slot].contents, &conv, sizeof(conv));
  uint8_t hard_frame[204];
  pack_anr_frame_constants(aw, ah, rw, rh, p.mv_scale_x, p.mv_scale_y, jx, jy, near_p, far_p, depth_rev, !do_prime, hard_frame);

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

  const MTLSize h_groups = MTLSizeMake((uw + 15) / 16, (uh + 15) / 16, 1);   // export: output size
  const MTLSize n_groups = MTLSizeMake((aw + 15) / 16, (ah + 15) / 16, 1);   // import: network size
  const MTLSize h_threads = MTLSizeMake(16, 16, 1);
  anr::FrameExtras extras;
  if (!direct_import) {
    extras.import = ^(id encoder) {
      auto enc = (id<MTL4ComputeCommandEncoder>)encoder;
      id<MTL4ArgumentTable> args = A->import_args[slot];
      [args setAddress:A->constants[slot].gpuAddress atIndex:0];
      id<MTLTexture> texs[6] = {clean_src, depth, motion, A->color, A->depth, A->motion};
      for (unsigned i = 0; i < 6; i++) [args setTexture:texs[i].gpuResourceID atIndex:i];
      [enc setComputePipelineState:dm_only_import ? A->pso_import_dm : A->pso_import];
      [enc setArgumentTable:args];
      [enc dispatchThreadgroups:n_groups threadsPerThreadgroup:h_threads];
    };
  }
  if (!direct_export) {
    extras.exportPhase = ^(id encoder, unsigned phase) {
      auto enc = (id<MTL4ComputeCommandEncoder>)encoder;
      const unsigned pidx = std::min(phase, 2u);
      id<MTL4ArgumentTable> args = A->export_args[slot][pidx];
      [args setAddress:A->constants[slot].gpuAddress atIndex:0];
      id<MTLTexture> dst = A->out[set_idx][pidx];
      id<MTLTexture> texs[4] = {A->generated, dst, clean_src, ui_src ?: clean_src};
      for (unsigned i = 0; i < 4; i++) [args setTexture:texs[i].gpuResourceID atIndex:i];
      [enc setComputePipelineState:A->pso_export];
      [enc setArgumentTable:args];
      [enc dispatchThreadgroups:h_groups threadsPerThreadgroup:h_threads];
    };
  }

  id<MTLTexture> pair_c = (direct_import || dm_only_import) ? clean_src : A->color;
  id<MTLTexture> pair_d = direct_import ? depth : A->depth;
  id<MTLTexture> pair_m = direct_import ? motion : A->motion;

  if (do_prime) {
    id<MTL4CommandAllocator> alloc0 = q->acquire_allocator();
    id<MTL4CommandBuffer> cb0 = [d->mtl newCommandBuffer];
    [cb0 beginCommandBufferWithAllocator:alloc0];
    std::string err;
    const bool ok = A->rt->reset_history(cb0, true, err) &&
                    A->rt->encode_frame(cb0, pair_c, pair_d, pair_m, hard_frame, sizeof(hard_frame), nullptr, nullptr, 0, err, extras);
    submit(cb0, alloc0, nil, 0);
    A->slot_done[slot] = q->submits;
    if (!ok) {
      BERR("ANR frame generation: prime failed (%s)", err.c_str());
      A->have_history = false;
      return false;
    }
    A->have_history = true;
    A->swap_pending = true;
    *primed = true;
    return false;
  }

  const unsigned phase_cnt = (unsigned)(eff_mult - 1);
  const double phases[3] = {
      eff_mult == 4 ? 0.25 : (eff_mult == 3 ? (1.0 / 3.0) : 0.5),
      eff_mult == 4 ? 0.50 : (2.0 / 3.0),
      0.75,
  };
  id<MTLTexture> targets[3] = {
      direct_export ? A->out[set_idx][0] : A->generated,
      direct_export ? A->out[set_idx][1] : A->generated,
      direct_export ? A->out[set_idx][2] : A->generated,
  };

  if (async_present) {
    A->next_set = (set_idx + 1) & 1u;
    id<MTL4CommandAllocator> alloc1 = q->acquire_allocator();
    id<MTL4CommandBuffer> cb1 = [d->mtl newCommandBuffer];
    [cb1 beginCommandBufferWithAllocator:alloc1];
    std::string err;
    const bool ok = A->rt->encode_frame(cb1, pair_c, pair_d, pair_m, hard_frame, sizeof(hard_frame), phases, targets, phase_cnt, err, extras);
    if (!ok) {
      BERR("ANR frame generation: encode failed (%s); resetting history", err.c_str());
      submit(cb1, alloc1, nil, 0);
      A->slot_done[slot] = q->submits;
      A->have_history = false;
      dispatch_semaphore_signal(A->sem);
      return false;
    }
    {
      id<MTL4ComputeCommandEncoder> ce = [cb1 computeCommandEncoder];
      [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
      [ce copyFromTexture:src toTexture:A->real_copy[set_idx]];
      [ce endEncoding];
    }
    submit(cb1, alloc1, nil, 0);
    const uint64_t ready_val = q->submits;
    A->slot_done[slot] = ready_val;
    A->have_history = true;
    A->swap_pending = true;
    S->fg_generated += phase_cnt;
    S->presents++;
    const uint64_t cur_present = S->presents;

    if (const char *dir = getenv("D3D12MTL_SCREENSHOT_DIR")) {
      std::string trig = std::string(dir) + "/shot";
      bool full = access(trig.c_str(), F_OK) == 0;
      if (full) unlink(trig.c_str());
      if (full || cur_present % 300 == 299) {
        uint32_t bpr_real = (uint32_t)(src.width * bytes_per_pixel(src.pixelFormat));
        uint32_t bpr_gen = (uint32_t)(A->out[set_idx][0].width * bytes_per_pixel(A->out[set_idx][0].pixelFormat));
        if (bpr_real && bpr_gen) {
          id<MTLBuffer> b_real = [d->mtl newBufferWithLength:(NSUInteger)bpr_real * src.height options:MTLResourceStorageModeShared];
          id<MTLBuffer> b_gen[3] = {};
          d->add(b_real);
          for (unsigned k = 0; k < phase_cnt; k++) {
            b_gen[k] = [d->mtl newBufferWithLength:(NSUInteger)bpr_gen * uh options:MTLResourceStorageModeShared];
            d->add(b_gen[k]);
          }
          d->commit_residency();
          id<MTL4CommandAllocator> alloc_s = q->acquire_allocator();
          id<MTL4CommandBuffer> cb_s = [d->mtl newCommandBuffer];
          [cb_s beginCommandBufferWithAllocator:alloc_s];
          id<MTL4ComputeCommandEncoder> ce = [cb_s computeCommandEncoder];
          [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
          [ce copyFromTexture:A->real_copy[set_idx] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(uw, uh, 1) toBuffer:b_real destinationOffset:0
          destinationBytesPerRow:bpr_real destinationBytesPerImage:(NSUInteger)bpr_real * uh];
          for (unsigned k = 0; k < phase_cnt; k++) {
            [ce copyFromTexture:A->out[set_idx][k] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                     sourceSize:MTLSizeMake(uw, uh, 1) toBuffer:b_gen[k] destinationOffset:0
            destinationBytesPerRow:bpr_gen destinationBytesPerImage:(NSUInteger)bpr_gen * uh];
          }
          [ce endEncoding];
          submit(cb_s, alloc_s, nil, 0);
          [q->timeline waitUntilSignaledValue:q->submits timeoutMS:5000];
          const char *sub_names[3] = {"/gen", "/gen2", "/gen3"};
          for (unsigned k = 0; k < phase_cnt; k++) {
            std::string gdir = std::string(dir) + sub_names[k];
            mkdir(gdir.c_str(), 0755);
            write_screenshot(gdir.c_str(), cur_present, b_gen[k], A->out[set_idx][k].pixelFormat, uw, uh, bpr_gen, full ? 1 : 4);
            d->remove(b_gen[k]);
          }
          write_screenshot(dir, cur_present, b_real, src.pixelFormat, uw, uh, bpr_real, full ? 1 : 4);
          d->remove(b_real);
        }
      }
    }

    const double eff_period = S->fg_period > 0 ? S->fg_period : (p.frame_time_ms > 0 ? p.frame_time_ms / 1000.0 : 1.0 / 60.0);
    id<MTLSharedEvent> game_tl = q->timeline;
    id<MTLRenderPipelineState> rpso = (S->hdr10_active && S->pso_pq_edr) ? S->pso_pq_edr : S->pso;
    const bool probing = S->probe != nil;
    g.unlock();

    fg_count_and_log(S, (uint32_t)eff_mult, eff_mult == 4 ? "ANR 4x" : eff_mult == 3 ? "ANR 3x" : "ANR 2x");

    dispatch_semaphore_t sem = A->sem;
    dispatch_async(A->worker, ^{
      auto pq_alloc = [&]() -> id<MTL4CommandAllocator> {
        const uint64_t done = A->pq_ev.signaledValue;
        for (auto &a : A->pq_allocs)
          if (a.second <= done) { [a.first reset]; a.second = UINT64_MAX; return a.first; }
        id<MTL4CommandAllocator> a = [d->mtl newCommandAllocator];
        A->pq_allocs.push_back({a, UINT64_MAX});
        return a;
      };
      auto pq_blit_present = [&](id<MTLTexture> tex, id<MTL4ArgumentTable> arg_tbl, double after) {
        id<CAMetalDrawable> drw = nil;
        if (!A->shutting_down.load(std::memory_order_acquire) &&
            !S->fg_shutting_down.load(std::memory_order_acquire) &&
            (present_app_active() || probing)) {
          const double td0 = CACurrentMediaTime();
          drw = [S->layer nextDrawable];
          S->fg_wait_drawable += CACurrentMediaTime() - td0;
        }
        if (!drw) {
          const uint64_t sig = ++A->pq_val;
          [A->pq signalEvent:A->pq_ev value:sig];
          return sig;
        }
        id<MTL4CommandAllocator> pa = pq_alloc();
        id<MTL4CommandBuffer> pcb = [d->mtl newCommandBuffer];
        [pcb beginCommandBufferWithAllocator:pa];
        if (id<MTLResidencySet> rs = S->layer.residencySet) [pcb useResidencySet:rs];
        MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
        pass.colorAttachments[0].texture = drw.texture;
        pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTL4RenderCommandEncoder> renc = [pcb renderCommandEncoderWithDescriptor:pass];
        [renc barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageFragment visibilityOptions:MTL4VisibilityOptionDevice];
        [renc setRenderPipelineState:rpso];
        [arg_tbl setTexture:tex.gpuResourceID atIndex:0];
        [renc setArgumentTable:arg_tbl atStages:MTLRenderStageFragment];
        [renc setViewport:(MTLViewport){0, 0, (double)drw.texture.width, (double)drw.texture.height, 0, 1}];
        [renc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        draw_fg_osd(d, renc, drw.texture.pixelFormat, (uint32_t)drw.texture.width, (uint32_t)drw.texture.height);
        [renc endEncoding];
        [pcb endCommandBuffer];
        [A->pq waitForDrawable:drw];
        id<MTL4CommandBuffer> pcbs[] = {pcb};
        [A->pq commit:pcbs count:1];
        [A->pq signalDrawable:drw];
        if (after > 0 && (present_fg_allowed() || probing)) [drw presentAfterMinimumDuration:after];
        else [drw present];
        const uint64_t sig = ++A->pq_val;
        [A->pq signalEvent:A->pq_ev value:sig];
        for (auto &a : A->pq_allocs)
          if (a.first == pa) a.second = sig;
        return sig;
      };

      [A->pq waitForEvent:game_tl value:ready_val];
      const double step = std::clamp(eff_period / (double)eff_mult, 1.0 / 360.0, 0.05);
      pq_blit_present(A->out[set_idx][0], A->present_args[set_idx][0], 0);
      for (unsigned k = 1; k < phase_cnt; k++)
        pq_blit_present(A->out[set_idx][k], A->present_args[set_idx][k], step);
      A->set_free_at[set_idx] = pq_blit_present(A->real_copy[set_idx], A->present_args[set_idx][3], step);
      dispatch_semaphore_signal(sem);
    });
    return true;
  }

  const double t_gen0 = CACurrentMediaTime();
  id<CAMetalDrawable> gen0 = [S->layer nextDrawable];
  S->fg_wait_drawable += CACurrentMediaTime() - t_gen0;
  if (!gen0) return false;

  id<MTL4CommandAllocator> alloc1 = q->acquire_allocator();
  id<MTL4CommandBuffer> cb1 = [d->mtl newCommandBuffer];
  [cb1 beginCommandBufferWithAllocator:alloc1];
  if (id<MTLResidencySet> rs = S->layer.residencySet) [cb1 useResidencySet:rs];
  std::string err;
  const bool ok = A->rt->encode_frame(cb1, pair_c, pair_d, pair_m, hard_frame, sizeof(hard_frame), phases, targets, phase_cnt, err, extras);
  if (!ok) {
    BERR("ANR frame generation: encode failed (%s); resetting history", err.c_str());
    submit(cb1, alloc1, nil, 0);
    A->slot_done[slot] = q->submits;
    A->have_history = false;
    return false;
  }
  blit_to_drawable(S, cb1, A->out[set_idx][0], gen0);
  submit(cb1, alloc1, gen0, 0);
  A->slot_done[slot] = q->submits;
  A->have_history = true;
  A->swap_pending = true;
  S->fg_generated++;

  const double eff_period = S->fg_period > 0 ? S->fg_period : (p.frame_time_ms > 0 ? p.frame_time_ms / 1000.0 : 1.0 / 60.0);
  const double step = std::clamp(eff_period / (double)eff_mult, 1.0 / 360.0, 0.05);
  for (unsigned k = 1; k < phase_cnt; k++) {
    const double t_gk = CACurrentMediaTime();
    id<CAMetalDrawable> gk = [S->layer nextDrawable];
    S->fg_wait_drawable += CACurrentMediaTime() - t_gk;
    if (gk) {
      id<MTL4CommandAllocator> alloc_mid = q->acquire_allocator();
      id<MTL4CommandBuffer> cb_mid = [d->mtl newCommandBuffer];
      [cb_mid beginCommandBufferWithAllocator:alloc_mid];
      if (id<MTLResidencySet> rs = S->layer.residencySet) [cb_mid useResidencySet:rs];
      blit_to_drawable(S, cb_mid, A->out[set_idx][k], gk);
      submit(cb_mid, alloc_mid, gk, step);
      S->fg_generated++;
    }
  }
  const double t_real0 = CACurrentMediaTime();
  id<CAMetalDrawable> real = [S->layer nextDrawable];
  S->fg_wait_drawable += CACurrentMediaTime() - t_real0;
  id<MTL4CommandAllocator> alloc2 = q->acquire_allocator();
  id<MTL4CommandBuffer> cb2 = [d->mtl newCommandBuffer];
  [cb2 beginCommandBufferWithAllocator:alloc2];
  if (id<MTLResidencySet> rs = S->layer.residencySet) [cb2 useResidencySet:rs];
  if (real) blit_to_drawable(S, cb2, src, real);
  submit(cb2, alloc2, real, step);
  S->presents++;
  fg_count_and_log(S, (uint32_t)eff_mult, eff_mult == 4 ? "ANR 4x" : eff_mult == 3 ? "ANR 3x" : "ANR 2x");
  return true;
}

static bool fg_present(SwapChain *S, Queue *q, id<MTLTexture> src, const FgFrame &f) {
  const int eff_mode = fg_effective_mode();
  if (eff_mode < 0) { // Hotkey bypassed FG (1x Off)
    if (S->anr) { S->anr->wait_idle(); S->anr->have_history = false; }
    S->fg_have_prev = false;
    S->fg_ring_prev = -1;
    return false;
  }

  const double now_top = CACurrentMediaTime();
  if (S->fg_last > 0) {
    const double dt = now_top - S->fg_last;
    S->fg_period = S->fg_period > 0 ? S->fg_period * 0.8 + dt * 0.2 : dt;
  }
  S->fg_last = now_top;

  static const double min_fps = getenv("D3D12MTL_FG_MIN_FPS") ? atof(getenv("D3D12MTL_FG_MIN_FPS")) : 0;
  if (min_fps > 0 && S->fg_period > 0) {
    const double fps = 1.0 / S->fg_period;
    if (!S->fg_paused && fps < min_fps) {
      S->fg_paused = true;
      BLOG("Frame generation paused: %.1f real frames a second, below %.1f (D3D12MTL_FG_MIN_FPS)", fps, min_fps);
    } else if (S->fg_paused && fps > min_fps * 1.15) {
      S->fg_paused = false;
      BLOG("Frame generation resumed: %.1f real frames a second", fps);
    }
    if (S->fg_paused) {
      S->fg_ring_prev = -1;
      S->fg_prev_src = src;
      if (S->anr) { S->anr->wait_idle(); S->anr->have_history = false; }
      return false;
    }
  }

  bool primed = false;
  if (anr_fg_present(S, q, src, f, eff_mode, &primed)) return true;
  return false;
}

#if 0 // Legacy MetalFX 2x frame interpolator disabled: ANR 2x/3x is the sole neural FG path.
static bool unused_metalfx_fg_tail(SwapChain *S, Queue *q, id<MTLTexture> src, const FgFrame &f) {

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
#endif

static std::atomic<uint64_t> g_fgq_us{0}; // GPU time on the frame generation queue (profile)

static void fg_count_and_log(SwapChain *S, uint32_t mult, const char *engine) {
  S->fps_n += mult; // displayed frames
  const double t = CACurrentMediaTime();
  if (S->fps_t0 == 0) S->fps_t0 = t;
  if (t - S->fps_t0 < 5.0) return;
  const double real_frames = std::max(1.0, S->fps_n / (double)mult);
  BLOG("fps: %.1f%s displayed with %s frame generation (%.1f rendered; %llu generated so far); CPU waiting for drawables "
       "%.1f ms, game waiting for the frame generation thread %.1f ms, frame generation queue %.1f ms of GPU per real frame",
       S->fps_n / (t - S->fps_t0), live_tag().c_str(), engine, real_frames / (t - S->fps_t0), (unsigned long long)S->fg_generated,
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

#if 0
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

    if (S->fg_shutting_down.load(std::memory_order_acquire)) {
      S->fg_ring_free_at[s] = S->fg_ev_val;
      S->fg_jobs_done++;
      return;
    }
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
    id<CAMetalDrawable> real = nil;
    if (!S->fg_shutting_down.load(std::memory_order_acquire)) {
      const double t_real0 = CACurrentMediaTime();
      real = [S->layer nextDrawable];
      S->fg_wait_drawable += CACurrentMediaTime() - t_real0;
    }
    if (real) {
      id<MTL4CommandAllocator> alloc2 = fg_alloc();
      id<MTL4CommandBuffer> cb2 = [d->mtl newCommandBuffer];
      [cb2 beginCommandBufferWithAllocator:alloc2];
      if (id<MTLResidencySet> rs = S->layer.residencySet) [cb2 useResidencySet:rs];
      blit_to_drawable(S, cb2, S->fg_ring_c[s], real);
      fg_submit(cb2, alloc2, real, std::min(S->fg_period * 0.5, 0.05));
    } else {
      [S->fg_q signalEvent:S->fg_ev value:++S->fg_ev_val];
    }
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
#endif

bool fg_try_present(SwapChain *S, Queue *q, id<MTLTexture> src) {
  FgFrame fgf;
  const bool taken = fg_take(&fgf);
  const bool allow = present_fg_allowed() || (S->probe != nil);
  const bool fg_on = allow && taken && (fgf.p.flags & D3DMTL_MFX_FG_ENABLED) && fgf.depth && fgf.motion && src;
  if (fg_on) S->layer.displaySyncEnabled = YES; // pacing generated and real frames needs the display clock
  if (fg_on && fg_present(S, q, src, fgf)) return true;
  if (!fg_on) {
    S->fg_have_prev = false;
    S->fg_ring_prev = -1;
    if (S->anr) S->anr->have_history = false;
  }
  return false;
}

void fg_record(const d3dmtl_cmd_metalfx_fg_prepare *c, id<MTLTexture> depth, id<MTLTexture> motion,
               id<MTLTexture> hudless) {
  fg_record_impl(c, depth, motion, hudless);
}

} // namespace d3d12mtl::backend
