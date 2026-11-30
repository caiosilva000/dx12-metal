// d3d12mtl backend: adapter facts and swap chains (window output).
// SPDX-License-Identifier: LGPL-2.1-or-later
//
// The window's CAMetalLayer comes from Wine's Mac driver. Protium's winemac.drv exports a table
// `macdrv_functions` with CrossOver's layout for DXMT (dlls/winemac.drv/window.c @ 989127a2):
// get_win_data(hwnd) returns window data whose 4th pointer field is the window's client view;
// macdrv_view_create_metal_view(view, device) puts a Metal view in it, and
// macdrv_view_get_metal_layer(metal_view) returns its CAMetalLayer. Both hop to the main thread
// themselves.
//
// Present: [layer nextDrawable] -> a render pass that copies the back buffer into the drawable
// (one full-screen triangle, texel-exact, also converts RGBA <-> BGRA) -> Metal 4's
// waitForDrawable / commit / signalDrawable / present on the presenting queue, after the
// application's own submissions to it.
#include <unistd.h>
#include <sys/stat.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <fcntl.h>
#include "backend.hpp"
#include <mach/mach.h>
#include <sys/sysctl.h>
#include <cmath>

#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/QuartzCore.h>
#import <MetalFX/MetalFX.h>
#include <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <cstring>
#include <map>
#include <algorithm>

namespace d3d12mtl::backend {

namespace {

struct MacdrvFunctions { // dlls/winemac.drv/window.c, struct macdrv_functions_t
  void (*init_display_devices)(int);
  void *(*get_win_data)(uint64_t hwnd);
  void (*release_win_data)(void *data);
  void *(*get_cocoa_window)(uint64_t hwnd, int require_on_screen);
  void *(*create_metal_device)(void);
  void (*release_metal_device)(void *device);
  void *(*view_create_metal_view)(void *view, void *device);
  void *(*view_get_metal_layer)(void *metal_view);
  void (*view_release_metal_view)(void *metal_view);
  void *on_main_thread;
};

const MacdrvFunctions *macdrv() { return (const MacdrvFunctions *)dlsym(RTLD_DEFAULT, "macdrv_functions"); }

NSString *const kPresentSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct V { float4 pos [[position]]; };\n"
"vertex V present_vs(uint vid [[vertex_id]]) {\n"
"  float2 uv = float2((vid << 1) & 2, vid & 2);\n"
"  V v; v.pos = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1); return v; }\n"
"struct Args { texture2d<float> src; };\n"
"fragment float4 present_fs(V in [[stage_in]], texture2d<float> src [[texture(0)]]) {\n"
"  return src.read(uint2(in.pos.xy));\n"
"}\n";

struct SwapChain {
  Device *device;
  void *metal_view = nullptr;
  CAMetalLayer *layer = nil;
  id<MTLRenderPipelineState> pso;
  id<MTL4ArgumentTable> args;
  uint32_t width = 0, height = 0;
  // D3D12MTL_PRESENT_PROBE=1: copy drawable pixel (4,4) of every present into `probe` and print
  // the last one when the swap chain goes away. Proves what reached the window (tests only).
  id<MTLBuffer> probe;
  uint64_t probe_done_at = 0;
  uint64_t presents = 0;
  double fps_t0 = 0, fps_last = 0, fps_worst = 0;
  uint64_t fps_n = 0;
  Queue *probe_queue = nullptr;
  // MetalFX frame generation
  id<MTL4FXFrameInterpolator> fg;
  id<MTLTexture> fg_prev, fg_out;
  // The previous real frame's back buffer: it stays untouched until the game renders into it again,
  // which comes later on the same queue, so it serves as the interpolator's previous colour without a
  // copy. With a single buffer (src == the last one) fg_prev holds a copy as before.
  id<MTLTexture> fg_prev_src;
  bool fg_paused = false; // D3D12MTL_FG_MIN_FPS: the real frame rate is too low for generation
  id<MTLFence> fg_fence;
  MTLPixelFormat fg_key_color = MTLPixelFormatInvalid, fg_key_depth = MTLPixelFormatInvalid, fg_key_motion = MTLPixelFormatInvalid;
  NSUInteger fg_key_in_w = 0, fg_key_in_h = 0, fg_key_out_w = 0, fg_key_out_h = 0;
  bool fg_have_prev = false;
  double fg_last = 0, fg_period = 0;   // real-frame period (smoothed), for pacing the real frame
  uint64_t fg_generated = 0;
  double fg_wait_drawable = 0; // CPU seconds in nextDrawable (profile)
  // Frame generation on its own queue (D3D12MTL_FG_QUEUE=1, off by default): the game queue only copies the
  // frame's colour, depth and motion into a ring of our textures; interpolation, the blits into the
  // drawables and the presents run on fg_q, which waits for those copies. The GPU then fills the game
  // queue's idle gaps (its fence round trips) with interpolation, and drawable waits never hold up the
  // game. The ring slot of frame N is written again at frame N + 3, after fg_q has signalled it free
  // (checked on the CPU: fg_q waits for the game queue, never the other way round).
  id<MTL4CommandQueue> fg_q;
  id<MTLSharedEvent> fg_ev;
  uint64_t fg_ev_val = 0;
  std::vector<std::pair<id<MTL4CommandAllocator>, uint64_t>> fg_allocs;
  id<MTLTexture> fg_ring_c[3], fg_ring_d[3], fg_ring_m[3];
  std::atomic<uint64_t> fg_ring_free_at[3] = {};
  dispatch_queue_t fg_worker = nil; // D3D12MTL_FG_ASYNC: the frame generation queue's work and presents
  dispatch_semaphore_t fg_backlog = nil;
  std::atomic<uint64_t> fg_jobs_done{0};
  double fg_wait_backlog = 0; // game thread seconds waiting for the worker (profile)
  // D3D12MTL_PRESENT_QUEUE (live): normal presents on their own queue. It waits (event) for the game
  // queue's work, then for the drawable, so the game queue never waits for the display. The game
  // queue in turn waits for the present before last (the back buffer it will draw into next).
  id<MTL4CommandQueue> pq;
  id<MTLSharedEvent> pq_ev;
  uint64_t pq_val = 0, pq_prev_done = 0;
  std::vector<std::pair<id<MTL4CommandAllocator>, uint64_t>> pq_allocs;
  int fg_ring_slot = 0, fg_ring_prev = -1;
};

// Waits (bounded) until the frame generation queue has finished everything committed to it (and
// the worker thread has run every job it was given).
static void fg_queue_idle(SwapChain *S) {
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

uint32_t bytes_per_pixel(MTLPixelFormat f) {
  switch (f) {
  case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB: case MTLPixelFormatRGBA8Unorm:
  case MTLPixelFormatRGBA8Unorm_sRGB: case MTLPixelFormatRGB10A2Unorm: case MTLPixelFormatBGR10A2Unorm: return 4;
  case MTLPixelFormatRGBA16Float: return 8;
  default: return 0;
  }
}

float half_to_float(uint16_t h) {
  uint32_t s = (h >> 15) & 1, e = (h >> 10) & 0x1f, m = h & 0x3ff;
  float v = e == 0 ? m / 1024.0f / 16384.0f : e == 31 ? 65504.0f : (1.0f + m / 1024.0f) * std::ldexp(1.0f, (int)e - 15);
  return s ? -v : v;
}

void write_screenshot(const char *dir, uint64_t n, id<MTLBuffer> buf, MTLPixelFormat f, uint32_t w, uint32_t h, uint32_t bpr,
                      uint32_t scale = 4) {
  std::string path = std::string(dir) + "/frame" + std::to_string(n) + (scale == 1 ? "_full" : "") + ".ppm";
  FILE *out = fopen(path.c_str(), "wb");
  if (!out) return;
  uint32_t ow = w / scale, oh = h / scale;
  fprintf(out, "P6\n%u %u\n255\n", ow, oh);
  const uint8_t *base = (const uint8_t *)buf.contents;
  for (uint32_t y = 0; y < oh; y++)
    for (uint32_t x = 0; x < ow; x++) {
      const uint8_t *p = base + (size_t)(y * scale) * bpr + (size_t)(x * scale) * bytes_per_pixel(f);
      uint8_t rgb[3];
      uint32_t v;
      switch (f) {
      case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB: rgb[0] = p[2]; rgb[1] = p[1]; rgb[2] = p[0]; break;
      case MTLPixelFormatRGB10A2Unorm:
        memcpy(&v, p, 4);
        rgb[0] = (uint8_t)((v & 0x3ff) >> 2); rgb[1] = (uint8_t)(((v >> 10) & 0x3ff) >> 2); rgb[2] = (uint8_t)(((v >> 20) & 0x3ff) >> 2);
        break;
      case MTLPixelFormatBGR10A2Unorm:
        memcpy(&v, p, 4);
        rgb[2] = (uint8_t)((v & 0x3ff) >> 2); rgb[1] = (uint8_t)(((v >> 10) & 0x3ff) >> 2); rgb[0] = (uint8_t)(((v >> 20) & 0x3ff) >> 2);
        break;
      case MTLPixelFormatRGBA16Float:
        for (int c = 0; c < 3; c++) {
          uint16_t hv;
          memcpy(&hv, p + c * 2, 2);
          float fv = std::min(1.0f, std::max(0.0f, half_to_float(hv)));
          rgb[c] = (uint8_t)(std::pow(fv, 1.0f / 2.2f) * 255.0f + 0.5f);
        }
        break;
      default: rgb[0] = p[0]; rgb[1] = p[1]; rgb[2] = p[2]; break;
      }
      fwrite(rgb, 1, 3, out);
    }
  fclose(out);
  BLOG("screenshot %s (%ux%u, format %lu)", path.c_str(), ow, oh, (unsigned long)f);
}

id<MTLRenderPipelineState> present_pso(Device *d, MTLPixelFormat fmt, std::string &error) {
  NSError *err = nil;
  MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
  ld.source = kPresentSource;
  id<MTLLibrary> lib = [d->compiler newLibraryWithDescriptor:ld error:&err];
  if (!lib) { error = std::string("present shader: ") + err.localizedDescription.UTF8String; return nil; }
  MTL4LibraryFunctionDescriptor *vf = [MTL4LibraryFunctionDescriptor new];
  vf.library = lib; vf.name = @"present_vs";
  MTL4LibraryFunctionDescriptor *ff = [MTL4LibraryFunctionDescriptor new];
  ff.library = lib; ff.name = @"present_fs";
  MTL4RenderPipelineDescriptor *rpd = [MTL4RenderPipelineDescriptor new];
  rpd.vertexFunctionDescriptor = vf;
  rpd.fragmentFunctionDescriptor = ff;
  rpd.colorAttachments[0].pixelFormat = fmt;
  id<MTLRenderPipelineState> pso = [d->compiler newRenderPipelineStateWithDescriptor:rpd compilerTaskOptions:nil error:&err];
  if (!pso) error = std::string("present pipeline: ") + err.localizedDescription.UTF8String;
  return pso;
}

void fill_adapter(id<MTLDevice> mtl, d3dmtl_device_create *a) {
  snprintf(a->name, sizeof(a->name), "%s", mtl.name.UTF8String);
  a->recommended_working_set = mtl.recommendedMaxWorkingSetSize;
  a->max_buffer_length = mtl.maxBufferLength;
  a->current_allocated = mtl.currentAllocatedSize;
  uint64_t ram = 0;
  size_t len = sizeof(ram);
  if (sysctlbyname("hw.memsize", &ram, &len, nullptr, 0) == 0) a->total_memory = ram;
  task_vm_info_data_t vm;
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) == KERN_SUCCESS) a->process_footprint = vm.phys_footprint;
  a->supports_metal4 = [mtl supportsFamily:MTLGPUFamilyMetal4];
  // HDR: the screen's EDR headroom (16 on a MacBook Pro XDR display). NSScreen through the
  // runtime: AppKit is loaded in Wine's process (winemac.drv), not in the native tests.
  a->edr_headroom_x100 = 100;
  if (Class screen = NSClassFromString(@"NSScreen")) {
    id main = [screen valueForKey:@"mainScreen"];
    NSNumber *v = main ? [main valueForKey:@"maximumPotentialExtendedDynamicRangeColorComponentValue"] : nil;
    if (v && v.doubleValue > 1.0) a->edr_headroom_x100 = (uint32_t)(v.doubleValue * 100.0);
  }
  a->argument_buffers_tier = (uint32_t)mtl.argumentBuffersSupport;
  a->gpu_family_apple = 0;
  for (int n = 10; n >= 1; n--)
    if ([mtl supportsFamily:(MTLGPUFamily)(MTLGPUFamilyApple1 + n - 1)]) { a->gpu_family_apple = n; break; }
}

} // namespace

uint32_t adapter_info(d3dmtl_device_create *a) {
  id<MTLDevice> mtl = MTLCreateSystemDefaultDevice();
  if (!mtl) return D3DMTL_E_FAIL;
  fill_adapter(mtl, a);
  return D3DMTL_OK;
}

static bool mac_hdr_enabled() {
  static const bool on = [] {
    const char *e = getenv("D3D12MTL_HDR");
    if (e && e[0] == '0') return false;
    id main = [NSClassFromString(@"NSScreen") valueForKey:@"mainScreen"];
    NSNumber *v = main ? [main valueForKey:@"maximumPotentialExtendedDynamicRangeColorComponentValue"] : nil;
    return v && v.doubleValue > 1.0;
  }();
  return on;
}

static void apply_layer_colorspace(CAMetalLayer *layer, uint32_t cs) {
  CFStringRef name = cs == 12 /* RGB_FULL_G2084_NONE_P2020 */ ? kCGColorSpaceITUR_2100_PQ
                   : cs == 1 /* RGB_FULL_G10_NONE_P709 */    ? kCGColorSpaceExtendedLinearSRGB
                                                              : kCGColorSpaceSRGB;
  CGColorSpaceRef space = CGColorSpaceCreateWithName(name);
  layer.colorspace = space;
  CGColorSpaceRelease(space);
  layer.wantsExtendedDynamicRangeContent = cs == 12 || cs == 1;
  if (cs == 12) {
    layer.EDRMetadata = [CAEDRMetadata HDR10MetadataWithMinLuminance:0.005f maxLuminance:1000.0f opticalOutputScale:10000.0f];
  } else {
    layer.EDRMetadata = nil;
  }
  BLOG("swap chain: colour space %u (%s)", cs, cs == 12 ? "HDR10 PQ, EDR" : cs == 1 ? "scRGB, EDR" : "SDR");
}

uint32_t swapchain_create(d3dmtl_swapchain_create *a) {
  Device *d = dev(a->device);
  const MacdrvFunctions *m = macdrv();
  if (!m || !m->get_win_data || !m->view_create_metal_view || !m->view_get_metal_layer) {
    snprintf(a->error, sizeof(a->error), "winemac.drv's macdrv_functions not found (window output needs Wine's Mac driver)");
    BERR("%s", a->error);
    return D3DMTL_E_FAIL;
  }
  void *data = m->get_win_data(a->hwnd);
  if (!data) {
    snprintf(a->error, sizeof(a->error), "no Mac window data for HWND %#llx", (unsigned long long)a->hwnd);
    BERR("%s", a->error);
    return D3DMTL_E_FAIL;
  }
  void *client_view = ((void **)data)[3]; // hwnd, cocoa_window, (unused view), client view
  void *metal_view = client_view ? m->view_create_metal_view(client_view, (__bridge void *)d->mtl) : nullptr;
  m->release_win_data(data);
  if (!metal_view) {
    snprintf(a->error, sizeof(a->error), "could not create a Metal view in the window");
    BERR("%s", a->error);
    return D3DMTL_E_FAIL;
  }
  CAMetalLayer *layer = (__bridge CAMetalLayer *)m->view_get_metal_layer(metal_view);

  std::string error;
  id<MTLRenderPipelineState> pso = present_pso(d, (MTLPixelFormat)a->layer_format, error);
  if (!pso) {
    snprintf(a->error, sizeof(a->error), "%s", error.c_str());
    if (m->view_release_metal_view) m->view_release_metal_view(metal_view);
    return D3DMTL_E_FAIL;
  }
  MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
  atd.maxTextureBindCount = 1;
  NSError *err = nil;
  id<MTL4ArgumentTable> args = [d->mtl newArgumentTableWithDescriptor:atd error:&err];

  layer.device = d->mtl;
  layer.pixelFormat = (MTLPixelFormat)a->layer_format;
  bool probing = getenv("D3D12MTL_PRESENT_PROBE") != nullptr;
  layer.framebufferOnly = !probing; // the probe copies out of the drawable
  layer.opaque = YES; // required by macOS for Direct-to-Display (bypassing WindowServer alpha compositing)
  layer.drawableSize = CGSizeMake(a->width, a->height);
  if (a->width && layer.bounds.size.width > 0) layer.contentsScale = (CGFloat)a->width / layer.bounds.size.width;
  layer.maximumDrawableCount = 3;
  // 10-bit BGR10A2 swap chains on HDR displays carry HDR10 PQ even if a wrapper (e.g. AMD FSR FG)
  // does not forward SetColorSpace1 to our swap chain.
  if ((MTLPixelFormat)a->layer_format == MTLPixelFormatBGR10A2Unorm && mac_hdr_enabled())
    apply_layer_colorspace(layer, 12);

  auto *S = new SwapChain;
  S->device = d;
  S->metal_view = metal_view;
  S->layer = layer;
  S->pso = pso;
  S->args = args;
  S->width = a->width;
  S->height = a->height;
  if (probing) {
    S->probe = [d->mtl newBufferWithLength:16 options:MTLResourceStorageModeShared];
    d->add(S->probe);
  }
  a->swapchain = (d3dmtl_handle)(uintptr_t)S;
  BLOG("swap chain %ux%u on HWND %#llx", a->width, a->height, (unsigned long long)a->hwnd);
  return D3DMTL_OK;
}

uint32_t swapchain_destroy(d3dmtl_handle_arg *a) {
  auto *S = reinterpret_cast<SwapChain *>((uintptr_t)a->handle);
  if (!S) return D3DMTL_OK;
  if (S->pq_ev) [S->pq_ev waitUntilSignaledValue:S->pq_val timeoutMS:2000]; // presents still on their queue
  if (S->probe && (S->probe_queue || S->pq)) {
    if (S->probe_queue) [S->probe_queue->timeline waitUntilSignaledValue:S->probe_done_at timeoutMS:2000];
    const uint8_t *px = (const uint8_t *)S->probe.contents;
    fprintf(stderr, "d3d12mtl present probe: drawable pixel (4,4) of the last frame = B%u G%u R%u A%u\n", px[0], px[1],
            px[2], px[3]);
    S->device->remove(S->probe);
  }
  fg_queue_idle(S); // frame generation work still reads our textures and presents drawables
  const MacdrvFunctions *m = macdrv();
  if (m && m->view_release_metal_view && S->metal_view) m->view_release_metal_view(S->metal_view);
  delete S;
  return D3DMTL_OK;
}

uint32_t swapchain_resize(d3dmtl_swapchain_resize *a) {
  auto *S = reinterpret_cast<SwapChain *>((uintptr_t)a->swapchain);
  if (a->layer_format && a->layer_format != (uint32_t)S->layer.pixelFormat) {
    std::string error;
    id<MTLRenderPipelineState> pso = present_pso(S->device, (MTLPixelFormat)a->layer_format, error);
    if (!pso) { BERR("%s", error.c_str()); return D3DMTL_E_FAIL; }
    S->pso = pso;
    S->layer.pixelFormat = (MTLPixelFormat)a->layer_format;
    if (!a->color_space) {
      if ((MTLPixelFormat)a->layer_format == MTLPixelFormatBGR10A2Unorm && mac_hdr_enabled())
        apply_layer_colorspace(S->layer, 12);
      else if ((MTLPixelFormat)a->layer_format == MTLPixelFormatBGRA8Unorm && S->layer.wantsExtendedDynamicRangeContent)
        apply_layer_colorspace(S->layer, 0);
    }
  }
  if (a->color_space) {
    // DXGI colour spaces on the layer: HDR10 (ST.2084 PQ, BT.2020) and scRGB (linear, extended
    // sRGB) are shown with EDR, as a Mac app does; anything else is SDR sRGB.
    apply_layer_colorspace(S->layer, a->color_space - 1);
  }
  if (a->width) {
    S->width = a->width;
    S->height = a->height;
    S->layer.drawableSize = CGSizeMake(a->width, a->height);
    if (S->layer.bounds.size.width > 0) S->layer.contentsScale = (CGFloat)a->width / S->layer.bounds.size.width;
  }
  return D3DMTL_OK;
}

// Draw `tex` into `drawable` (full-screen triangle), in a new render encoder of `cb`.
static void blit_to_drawable(SwapChain *S, id<MTL4CommandBuffer> cb, id<MTLTexture> tex, id<CAMetalDrawable> drawable) {
  MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
  pass.colorAttachments[0].texture = drawable.texture;
  pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTL4RenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
  [enc barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageFragment visibilityOptions:MTL4VisibilityOptionDevice];
  [enc setRenderPipelineState:S->pso];
  [S->args setTexture:tex.gpuResourceID atIndex:0];
  [enc setArgumentTable:S->args atStages:MTLRenderStageFragment];
  [enc setViewport:(MTLViewport){0, 0, (double)drawable.texture.width, (double)drawable.texture.height, 0, 1}];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [enc endEncoding];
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

// ---- Metal HUD lines of our own (MTL_HUD_ENABLED=1, the Steam tool's -dxm-hud) ----
// Apple's performance HUD takes extra labels through a private class: MTLHUDService on macOS 27,
// _CADeveloperHUDProperties before. Lines go below the HUD's graph; they are refreshed twice a
// second. If the class or a selector is missing, nothing is added. D3D12MTL_HUD_LINES=0 turns
// them off.
namespace {
std::atomic<uint64_t> g_hud_up{0};       // in_w | in_h << 16 | out_w << 32 | out_h << 48
std::atomic<double> g_hud_up_time{0};
// FEX's live statistics (FEX_PROFILESTATS=1, which the Steam tool sets with -dxm-hud): FEX keeps per
// thread counters in POSIX shared memory "fex-<pid>-stats" (FEXCore/Utils/SHMStats.h, the format
// FEXTop reads): a 64-byte header {Version, AppType, ThreadStatsSize, fex_version[48], Head, Size, Pad},
// then slots of ThreadStatsSize bytes {Next, TID, JIT time, signal time, SIGBUS, SMC, float fallback,
// ..., JIT count (version 2)}. We map it read-only and sum the live threads.
struct FexStats { uint64_t jit_cycles, sigbus, smc, jit_count; bool has_count; };
bool fex_read(FexStats *out) {
  static int fd = -2;
  static const uint8_t *base = nullptr;
  static size_t mapped = 0;
  if (fd == -2) {
    char name[64];
    snprintf(name, sizeof(name), "fex-%d-stats", (int)getpid());
    fd = shm_open(name, O_RDONLY, 0);
    BLOG("HUD: FEX statistics %s (%s)", fd >= 0 ? "found" : "not available (FEX_PROFILESTATS=1 turns them on)", name);
  }
  if (fd < 0) return false;
  struct stat st;
  if (fstat(fd, &st) || st.st_size < 64) return false;
  if ((size_t)st.st_size != mapped) {
    if (base) munmap((void *)base, mapped);
    base = (const uint8_t *)mmap(nullptr, (size_t)st.st_size, PROT_READ, MAP_SHARED, fd, 0);
    if (base == MAP_FAILED) { base = nullptr; mapped = 0; return false; }
    mapped = (size_t)st.st_size;
  }
  const uint8_t version = base[0];
  uint16_t slot;
  memcpy(&slot, base + 2, 2);
  static bool told;
  if (!told) {
    told = true;
    uint64_t raw[12] = {};
    if (mapped >= 64 + 96) memcpy(raw, base + 64, sizeof(raw));
    BLOG("HUD: FEX statistics version %u, %u-byte slots, \"%.48s\"; first slot %llx %llx %llx %llx %llx %llx %llx %llx %llx %llx %llx %llx",
         version, slot, (const char *)base + 4, (unsigned long long)raw[0], (unsigned long long)raw[1], (unsigned long long)raw[2],
         (unsigned long long)raw[3], (unsigned long long)raw[4], (unsigned long long)raw[5], (unsigned long long)raw[6],
         (unsigned long long)raw[7], (unsigned long long)raw[8], (unsigned long long)raw[9], (unsigned long long)raw[10],
         (unsigned long long)raw[11]);
  }
  if (version < 1 || slot < 48) return false;
  *out = {};
  out->has_count = version >= 2 && slot >= 80;
  for (size_t off = 64; off + slot <= mapped; off += slot) {
    const uint8_t *t = base + off;
    uint32_t tid;
    memcpy(&tid, t + 4, 4);
    if (!tid) continue;
    uint64_t v[10] = {};
    memcpy(v, t + 8, std::min<size_t>(sizeof(v), slot - 8));
    out->jit_cycles += v[0];
    out->sigbus += v[2];
    out->smc += v[3];
    if (out->has_count) out->jit_count += v[8];
  }
  return true;
}
uint64_t cycle_frequency() {
  uint64_t f = 0;
  __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(f));
  return f ? f : 24000000;
}

struct Hud {
  id service = nil;
  bool modern = false, tried = false;
  NSMutableArray<NSString *> *keys = nil;
  double last = 0;
  uint64_t calls = 0, calls_at_last = 0, gen_at_last = 0, pso_at_last = 0, msc_at_last = 0;
  FexStats fex_last = {};
  bool fex_have_last = false;
  double cpu_last = 0;
};
Hud &hud = *new Hud;
std::mutex &hud_lock = *new std::mutex;

bool hud_init() {
  if (hud.tried) return hud.service != nil;
  hud.tried = true;
  const char *e = getenv("MTL_HUD_ENABLED"), *l = getenv("D3D12MTL_HUD_LINES");
  if (!e || e[0] != '1' || (l && l[0] == '0')) return false;
  hud.modern = [NSProcessInfo processInfo].operatingSystemVersion.majorVersion >= 27;
  Class cls = objc_lookUpClass(hud.modern ? "MTLHUDService" : "_CADeveloperHUDProperties");
  if (!cls || ![cls respondsToSelector:@selector(instance)]) { BLOG("HUD lines: no HUD service class"); return false; }
  id svc = ((id (*)(id, SEL))objc_msgSend)((id)cls, @selector(instance));
  SEL add = hud.modern ? @selector(insertMetric:after:name:unit:nameColor:valueColor:visualType:options:) : @selector(addLabel:after:);
  if (!svc || ![svc respondsToSelector:add] || ![svc respondsToSelector:@selector(updateLabel:value:)]) {
    BLOG("HUD lines: the HUD service lacks the selectors we use");
    return false;
  }
  hud.service = svc;
  hud.keys = [NSMutableArray array];
  BLOG("HUD lines: on (%s)", hud.modern ? "MTLHUDService" : "_CADeveloperHUDProperties");
  return true;
}

struct HudLine {
  const char *key;    // stays the same while the line is shown
  std::string name;   // left
  std::string value;  // right
  uint32_t value_color = UINT32_MAX; // 0xAABBGGRR (the HUD's shader unpacks it with unpack_unorm4x8_to_float); ~0 = default
};
constexpr uint32_t kHudGreen = 0xFF59C734u, kHudRed = 0xFF3A45FFu, kHudOrange = 0xFF0A9FFFu;

// Shows `lines` in this order: from the first line that differs (by key), the old ones are removed
// and the rest inserted again. The HUD refuses an identifier it had before, so re-inserted lines get
// a fresh identifier (key + "#" + a counter).
void hud_set_lines(const std::vector<HudLine> &lines) {
  @autoreleasepool {
    static std::vector<std::string> &bases = *new std::vector<std::string>;
    static uint64_t generation = 0;
    size_t keep = 0;
    while (keep < bases.size() && keep < lines.size() && bases[keep] == lines[keep].key) keep++;
    while (hud.keys.count > keep) {
      if ([hud.service respondsToSelector:@selector(remove:)])
        ((void (*)(id, SEL, id))objc_msgSend)(hud.service, @selector(remove:), hud.keys.lastObject);
      [hud.keys removeLastObject];
      bases.pop_back();
    }
    for (size_t i = hud.keys.count; i < lines.size(); i++) {
      // The first line goes after the HUD's own "Frame Interval" line (the lines still get Apple's
      // "Custom Metrics" title). D3D12MTL_HUD_AFTER changes the anchor.
      static NSString *anchor = getenv("D3D12MTL_HUD_AFTER") ? [NSString stringWithUTF8String:getenv("D3D12MTL_HUD_AFTER")]
                                                             : @"com.apple.hud-stat.present-interval";
      NSString *prev = i ? hud.keys[i - 1] : anchor;
      NSString *key = [NSString stringWithFormat:@"%s#%llu", lines[i].key, (unsigned long long)generation++];
      NSString *name = [NSString stringWithUTF8String:lines[i].name.c_str()];
      BOOL ok;
      if (hud.modern)
        ok = ((BOOL (*)(id, SEL, id, id, id, id, uint32_t, uint32_t, uint32_t, uint64_t))objc_msgSend)(
            hud.service, @selector(insertMetric:after:name:unit:nameColor:valueColor:visualType:options:), key, prev, name, @"",
            UINT32_MAX, lines[i].value_color, 1u, 0ull);
      else
        ok = ((BOOL (*)(id, SEL, id, id))objc_msgSend)(hud.service, @selector(addLabel:after:), key, prev);
      static int logged;
      if (logged++ < 24 || !ok) BLOG("HUD lines: \"%s\" added: %s", lines[i].name.c_str(), ok ? "yes" : "no");
      [hud.keys addObject:key];
      bases.push_back(lines[i].key);
    }
    const bool colors = hud.modern && [hud.service respondsToSelector:@selector(updateMetricColor:nameColor:valueColor:)];
    const bool names = hud.modern && [hud.service respondsToSelector:@selector(updateMetricName:name:)];
    const bool label_metric = hud.modern && [hud.service respondsToSelector:@selector(updateLabelMetric:label:)];
    for (size_t i = 0; i < lines.size(); i++) {
      // The older HUD has no name column: name and value in one label.
      NSString *v = [NSString stringWithUTF8String:(hud.modern ? lines[i].value : lines[i].name + "  " + lines[i].value).c_str()];
      if (label_metric)
        ((void (*)(id, SEL, id, id))objc_msgSend)(hud.service, @selector(updateLabelMetric:label:), hud.keys[i], v);
      else
        ((void (*)(id, SEL, id, id))objc_msgSend)(hud.service, @selector(updateLabel:value:), hud.keys[i], v);
      if (colors)
        ((void (*)(id, SEL, id, uint32_t, uint32_t))objc_msgSend)(hud.service, @selector(updateMetricColor:nameColor:valueColor:), hud.keys[i],
                                                                  UINT32_MAX, lines[i].value_color);
      if (names) // names can change (the upscale mode)
        ((void (*)(id, SEL, id, id))objc_msgSend)(hud.service, @selector(updateMetricName:name:), hud.keys[i],
                                                  [NSString stringWithUTF8String:lines[i].name.c_str()]);
    }
  }
}

// Once per present: refreshes the lines twice a second.
void hud_tick(SwapChain *S, bool generated) {
  std::lock_guard<std::mutex> g(hud_lock);
  if (!hud_init()) return;
  hud.calls++; // real frames: one present call each
  const double now = CACurrentMediaTime();
  if (hud.last == 0) { hud.last = now; hud.calls_at_last = hud.calls; hud.gen_at_last = S->fg_generated; return; }
  if (now - hud.last < 0.5) return;
  const double dt = now - hud.last;
  const uint64_t gen = S->fg_generated;
  const double real_fps = (hud.calls - hud.calls_at_last) / dt, gen_fps = gen >= hud.gen_at_last ? (gen - hud.gen_at_last) / dt : 0;
  hud.calls_at_last = hud.calls;
  hud.gen_at_last = gen;
  hud.last = now;
  const bool fg_active = gen_fps > 0.5 && !S->fg_paused;
  char b[96];
  std::vector<HudLine> lines;
  // Shader tasks: pipelines waiting for or in background compilation (hitches in new places).
  const uint32_t compiling = pso_in_flight();
  snprintf(b, sizeof(b), "%u shader task%s", compiling, compiling == 1 ? "" : "s");
  lines.push_back({"io.github.dx12-metal.api", "D3D12 -> Metal 4", b, compiling ? kHudOrange : UINT32_MAX});
  // FEX: time spent translating x86 code to ARM, per second.
  // (Lines keep their place from the first refresh: "-" until there is a value.)
  FexStats fx;
  if (fex_read(&fx)) {
    if (hud.fex_have_last) {
      const double jit_ms = fx.jit_cycles >= hud.fex_last.jit_cycles
                                ? (fx.jit_cycles - hud.fex_last.jit_cycles) * 1000.0 / (double)cycle_frequency() / dt : 0;
      snprintf(b, sizeof(b), "%.0f ms/s", jit_ms);
      lines.push_back({"io.github.dx12-metal.fex", "FEX", b, jit_ms > 50 ? kHudOrange : UINT32_MAX});
    } else
      lines.push_back({"io.github.dx12-metal.fex", "FEX", "-"});
    hud.fex_last = fx;
    hud.fex_have_last = true;
  }
  // The process's CPU use: all its threads, in % of all cores.
  struct rusage ru;
  if (!getrusage(RUSAGE_SELF, &ru)) {
    const double cpu_s = ru.ru_utime.tv_sec + ru.ru_utime.tv_usec / 1e6 + ru.ru_stime.tv_sec + ru.ru_stime.tv_usec / 1e6;
    if (hud.cpu_last > 0) {
      static const unsigned cores = std::max(1u, (unsigned)[NSProcessInfo processInfo].activeProcessorCount);
      const double pct = (cpu_s - hud.cpu_last) / dt / cores * 100.0;
      snprintf(b, sizeof(b), "%.0f%%", std::max(0.0, pct));
      lines.push_back({"io.github.dx12-metal.cpu", "CPU usage", b, pct > 90 ? kHudOrange : UINT32_MAX});
    } else
      lines.push_back({"io.github.dx12-metal.cpu", "CPU usage", "-"});
    hud.cpu_last = cpu_s;
  }
  // GPU work per real frame and the GPU's busy share.
  uint64_t draws, dispatches, encoders, gpu_us;
  hud_gpu_stats(&draws, &dispatches, &encoders, &gpu_us);
  const double frames = std::max(1.0, real_fps * dt);
  const double busy = gpu_us / 1e6 / dt;
  snprintf(b, sizeof(b), "%.0f passes  %.0f%%", encoders / frames, std::min(100.0, busy * 100));
  lines.push_back({"io.github.dx12-metal.gpu", "GPU usage", b, busy > 0.95 ? kHudOrange : UINT32_MAX});
  snprintf(b, sizeof(b), "%.0f draws", draws / frames);
  lines.push_back({"io.github.dx12-metal.work", "Per frame", b});
  snprintf(b, sizeof(b), "%.0f dispatches", dispatches / frames);
  lines.push_back({"io.github.dx12-metal.work2", "", b});
  const uint64_t up = g_hud_up.load();
  const bool upscaling = up && now - g_hud_up_time.load() < 1.0;
  lines.push_back({"io.github.dx12-metal.mfx", "MetalFX", upscaling ? "Temporal" : "Off"});
  // The upscale mode, named by the render scale as DLSS/FSR presets go, and the input size.
  const unsigned in_w = upscaling ? (unsigned)(up & 0xffff) : S->width, in_h = upscaling ? (unsigned)((up >> 16) & 0xffff) : S->height;
  const unsigned out_w = upscaling ? (unsigned)((up >> 32) & 0xffff) : S->width;
  const double scale = out_w ? (double)in_w / out_w : 1.0;
  const char *mode = !upscaling ? "Native" : scale >= 0.99 ? "Native AA" : scale >= 0.72 ? "Ultra Quality" : scale >= 0.62 ? "Quality"
                   : scale >= 0.54 ? "Balanced" : scale >= 0.42 ? "Performance" : "Ultra Performance";
  snprintf(b, sizeof(b), "%ux%u", in_w, in_h);
  lines.push_back({"io.github.dx12-metal.res", mode, b});
  lines.push_back({"io.github.dx12-metal.fg", "MetalFX Frame Gen", fg_active ? "Active" : S->fg_paused ? "Paused" : "Inactive",
                   fg_active ? kHudGreen : kHudRed});
  if (fg_active) {
    snprintf(b, sizeof(b), "%.0f -> %.0f fps", real_fps, real_fps + gen_fps);
    lines.push_back({"io.github.dx12-metal.fgfps", "Base -> Output", b});
  }
  hud_set_lines(lines);
  static int n;
  if (n++ % 20 == 0) { // the values in the log every 10 s
    std::string all;
    for (auto &l : lines) all += l.name + " = " + l.value + "; ";
    BLOG("HUD: %s", all.c_str());
  }
}
} // namespace

void hud_note_upscale(uint32_t in_w, uint32_t in_h, uint32_t out_w, uint32_t out_h) {
  g_hud_up.store((uint64_t)(in_w & 0xffff) | (uint64_t)(in_h & 0xffff) << 16 | (uint64_t)(out_w & 0xffff) << 32 | (uint64_t)(out_h & 0xffff) << 48);
  g_hud_up_time.store(CACurrentMediaTime());
}

static uint32_t swapchain_present_impl(d3dmtl_swapchain_present *a, bool *generated) {
  auto *S = reinterpret_cast<SwapChain *>((uintptr_t)a->swapchain);
  Queue *q = que(a->queue);
  id<MTLTexture> src = borrow<id<MTLTexture>>(a->texture);
  S->layer.displaySyncEnabled = a->sync_interval > 0;

  // MetalFX frame generation: a prepare arrived since the last present and FG is on.
  FgFrame fgf;
  const bool fg_taken = fg_take(&fgf);
  const bool fg_on = fg_taken && (fgf.p.flags & D3DMTL_MFX_FG_ENABLED) && fgf.depth && fgf.motion && src;
  if (fg_on) S->layer.displaySyncEnabled = YES; // pacing generated and real frames needs the display clock
  if (fg_on && fg_present(S, q, src, fgf)) { *generated = true; return D3DMTL_OK; }
  if (!fg_on) { S->fg_have_prev = false; S->fg_ring_prev = -1; }

  if (S->fg_worker) dispatch_sync(S->fg_worker, ^{}); // frame generation presents first, in order
  id<CAMetalDrawable> drawable = [S->layer nextDrawable];
  if (!drawable) {
    BERR("present: no drawable (window hidden or minimized?)");
    return D3DMTL_OK; // D3D12 presents still succeed when nothing is visible
  }

  std::lock_guard<std::mutex> g(q->lock);
  q->device->commit_residency();
  const bool own_pq = live_value("D3D12MTL_PRESENT_QUEUE", 0) != 0;
  if (own_pq && !S->pq) {
    S->pq = [q->device->mtl newMTL4CommandQueue];
    [S->pq addResidencySet:q->device->residency];
    S->pq_ev = [q->device->mtl newSharedEvent];
    BLOG("present: on its own queue (D3D12MTL_PRESENT_QUEUE)");
  }
  id<MTL4CommandAllocator> alloc = nil;
  if (own_pq) {
    const uint64_t done = S->pq_ev.signaledValue;
    for (auto &a : S->pq_allocs)
      if (a.second <= done) { [a.first reset]; a.second = UINT64_MAX; alloc = a.first; break; }
    if (!alloc) { alloc = [q->device->mtl newCommandAllocator]; S->pq_allocs.push_back({alloc, UINT64_MAX}); }
  } else {
    alloc = q->acquire_allocator();
  }
  id<MTL4CommandBuffer> cb = [q->device->mtl newCommandBuffer];
  [cb beginCommandBufferWithAllocator:alloc];
  // Drawables are not in the device residency set; CAMetalLayer keeps its own (macOS 26+),
  // which Metal 4 requires for rendering into them. The back buffer is in the device's set.
  if (id<MTLResidencySet> rs = S->layer.residencySet) [cb useResidencySet:rs];
  MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
  pass.colorAttachments[0].texture = drawable.texture;
  pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTL4RenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
  // Wait for the application's rendering into the back buffer (earlier submits on this queue).
  [enc barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageFragment visibilityOptions:MTL4VisibilityOptionDevice];
  [enc setRenderPipelineState:S->pso];
  [S->args setTexture:src.gpuResourceID atIndex:0];
  [enc setArgumentTable:S->args atStages:MTLRenderStageFragment];
  [enc setViewport:(MTLViewport){0, 0, (double)drawable.texture.width, (double)drawable.texture.height, 0, 1}];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [enc endEncoding];
  // D3D12MTL_SCREENSHOT_DIR=<dir>: every 300th present, save the back buffer (what the game drew)
  // as a quarter-size PPM image, for checking a game's output without screen access.
  static const char *shot_dir = getenv("D3D12MTL_SCREENSHOT_DIR");
  id<MTLBuffer> shot = nil;
  uint32_t shot_bpr = 0;
  // Touching <dir>/shot takes one full-size screenshot at the next present (the file is removed).
  bool full_shot = false;
  if (shot_dir) {
    std::string trig = std::string(shot_dir) + "/shot";
    if (access(trig.c_str(), F_OK) == 0) { unlink(trig.c_str()); full_shot = true; }
  }
  if (shot_dir && (full_shot || S->presents % 300 == 299)) {
    shot_bpr = (uint32_t)(src.width * bytes_per_pixel(src.pixelFormat));
    if (shot_bpr) {
      shot = [S->device->mtl newBufferWithLength:(NSUInteger)shot_bpr * src.height options:MTLResourceStorageModeShared];
      S->device->add(shot);
      S->device->commit_residency();
      if (id<MTLResidencySet> rs = S->device->residency) [cb useResidencySet:rs];
      id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
      [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
      [ce copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(src.width, src.height, 1) toBuffer:shot destinationOffset:0
      destinationBytesPerRow:shot_bpr destinationBytesPerImage:(NSUInteger)shot_bpr * src.height];
      [ce endEncoding];
    }
  }
  if (S->probe) {
    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce barrierAfterQueueStages:MTLStageFragment beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
    [ce copyFromTexture:drawable.texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(4, 4, 0)
             sourceSize:MTLSizeMake(1, 1, 1) toBuffer:S->probe destinationOffset:0 destinationBytesPerRow:16
     destinationBytesPerImage:16];
    [ce endEncoding];
  }
  [cb endCommandBuffer];

  const double tw0 = CACurrentMediaTime();
  if (own_pq) {
    // the present queue: after everything the game queue has been given, then the drawable
    [S->pq waitForEvent:q->timeline value:q->submits];
    [S->pq waitForDrawable:drawable];
    id<MTL4CommandBuffer> cbs[] = {cb};
    [S->pq commit:cbs count:1];
    trace_present(q, tw0, CACurrentMediaTime());
    [S->pq signalDrawable:drawable];
    [drawable present];
    [S->pq signalEvent:S->pq_ev value:++S->pq_val];
    for (auto &a : S->pq_allocs)
      if (a.first == alloc) a.second = S->pq_val;
    // The game queue goes on, but not into the back buffer of the present before this one until
    // that present has read it (with two buffers, the next frame draws into it).
    if (S->pq_prev_done) [q->mtl waitForEvent:S->pq_ev value:S->pq_prev_done];
    S->pq_prev_done = S->pq_val;
  } else {
    [q->mtl waitForDrawable:drawable];
    id<MTL4CommandBuffer> cbs[] = {cb};
    [q->mtl commit:cbs count:1 options:commit_options(q)];
    trace_present(q, tw0, CACurrentMediaTime()); // the present's command buffer is the one just committed
    [q->mtl signalDrawable:drawable];
    [drawable present];
    q->submits++;
    [q->mtl signalEvent:q->timeline value:q->submits];
    q->allocators.push_back({alloc, q->submits});
    S->pq_prev_done = 0;
  }
  S->probe_queue = q;
  S->probe_done_at = q->submits;
  if (own_pq) {
    S->probe_queue = nullptr; // (the probe is read after the present queue's event below)
    if (S->probe) [S->pq_ev waitUntilSignaledValue:S->pq_val timeoutMS:2000];
  }
  if (shot) {
    if (own_pq) [S->pq_ev waitUntilSignaledValue:S->pq_val timeoutMS:5000];
    else [q->timeline waitUntilSignaledValue:q->submits timeoutMS:5000];
    write_screenshot(shot_dir, S->presents + 1, shot, src.pixelFormat, (uint32_t)src.width, (uint32_t)src.height, shot_bpr,
                     full_shot ? 1 : 4);
    S->device->remove(shot);
  }
  peek_present();
  // D3D12MTL_CAPTURE_DIR=<dir> (debugging, needs MTL_CAPTURE_ENABLED=1): touch <dir>/capture
  // while the game runs; the GPU work of the next frame (present to present) is written to
  // <dir>/frame<N>.gputrace, for gpudebug / Xcode.
  if (const char *cdir = getenv("D3D12MTL_CAPTURE_DIR")) {
    static int state = 0; // 0 idle, 1 capturing
    MTLCaptureManager *cm = [MTLCaptureManager sharedCaptureManager];
    std::string trig = std::string(cdir) + "/capture";
    if (state == 1) {
      [cm stopCapture];
      state = 0;
      BLOG("capture stopped at present %llu", (unsigned long long)S->presents);
    } else if (access(trig.c_str(), F_OK) == 0) {
      unlink(trig.c_str());
      MTLCaptureDescriptor *cd = [MTLCaptureDescriptor new];
      cd.captureObject = S->device->mtl;
      cd.destination = MTLCaptureDestinationGPUTraceDocument;
      std::string out = std::string(cdir) + "/frame" + std::to_string(S->presents) + ".gputrace";
      cd.outputURL = [NSURL fileURLWithPath:@(out.c_str())];
      NSError *err = nil;
      if ([cm startCaptureWithDescriptor:cd error:&err]) {
        state = 1;
        BLOG("capture started: %s", out.c_str());
      } else {
        BERR("capture failed: %s", err.localizedDescription.UTF8String);
      }
    }
  }
  {
    // Frame rate every 5 s (always logged with D3D12MTL_LOG): presents per second, worst frame.
    double now = CACurrentMediaTime();
    if (S->fps_t0 == 0) S->fps_t0 = S->fps_last = now;
    S->fps_worst = std::max(S->fps_worst, now - S->fps_last);
    S->fps_last = now;
    S->fps_n++;
    if (now - S->fps_t0 >= 5.0) {
      uint64_t zf, zw, su, sn;
      cpu_stats(&zf, &zw, &su, &sn);
      BLOG("fps: %.1f%s (avg %.1f ms, worst %.1f ms, sync %u); CPU in submits %.1f ms/frame (%llu submits), zeroing new textures %llu x %.1f ms",
           S->fps_n / (now - S->fps_t0), live_tag().c_str(), 1000 * (now - S->fps_t0) / S->fps_n, 1000 * S->fps_worst, a->sync_interval, su / 1000.0 / S->fps_n,
           (unsigned long long)sn, (unsigned long long)zf, zf ? zw / 1000.0 / zf : 0.0);
      {
        uint64_t gu, gc, gn;
        gpu_gap_stats(&gu, &gc, &gn);
        const uint64_t ge = gpu_gap_encode_us();
        BLOG("gpu idle: %.1f ms over %.1f s in %llu gaps (%.1f ms per frame); %.1f ms of it waiting for work the CPU committed late "
             "(%.1f ms while we encoded it); %llu early chunk commits",
             gu / 1000.0, now - S->fps_t0, (unsigned long long)gn, gu / 1000.0 / std::max<uint64_t>(1, S->fps_n), gc / 1000.0,
             ge / 1000.0, (unsigned long long)gpu_chunks());
        uint64_t kw, kp, ko;
        gpu_gap_kinds(&kw, &kp, &ko);
        uint64_t wm, wp;
        gpu_wait_counts(&wm, &wp);
        BLOG("gpu idle with work already committed: %.1f ms after event waits, %.1f ms before presents, %.1f ms other (per frame); "
             "GPU event waits a frame: %.1f already reached when queued, %.1f not yet",
             kw / 1000.0 / std::max<uint64_t>(1, S->fps_n), kp / 1000.0 / std::max<uint64_t>(1, S->fps_n),
             ko / 1000.0 / std::max<uint64_t>(1, S->fps_n), wm / (double)std::max<uint64_t>(1, S->fps_n),
             wp / (double)std::max<uint64_t>(1, S->fps_n));
        {
          std::string pp = pass_profile_report((double)S->fps_n);
          if (!pp.empty()) BLOG("%s", pp.c_str());
        }
        double wa, ww;
        uint64_t wn;
        fence_wake_stats(&wa, &ww, &wn);
        if (wn) BLOG("fence wake-ups: %llu CPU waits saw the GPU's signal %.0f us late on average (worst %.0f us)", (unsigned long long)wn, wa, ww);
      }
      BLOG("cpu: replay %.1f ms, end+commit %.1f ms, residency commits %llu (%.1f ms), throttle waits %.1f ms over %.1f s",
           g_replay_us.exchange(0) / 1000.0, g_commit_us.exchange(0) / 1000.0,
           (unsigned long long)g_residency_commits.exchange(0), g_residency_us.exchange(0) / 1000.0, g_throttle_us.exchange(0) / 1000.0,
           now - S->fps_t0);
      uint64_t mh, mm, mu;
      msc_stats(&mh, &mm, &mu);
      static uint64_t last_mh = 0, last_mm = 0;
      if (mh != last_mh || mm != last_mm)
      {
        uint64_t pn, pu;
        pso_stats(&pn, &pu);
        BLOG("shaders: %llu converted by MSC (%.1f s CPU in all), %llu from the shader cache; %llu pipelines compiled by Metal (%.1f s); "
             "background: %llu pipelines, %llu not ready within the grace period, command lists waited %llu times (%.1f s), "
             "%llu draws skipped",
             (unsigned long long)mm, mu / 1e6, (unsigned long long)mh, (unsigned long long)pn, pu / 1e6,
             (unsigned long long)g_async_psos.load(), (unsigned long long)g_async_late.load(), (unsigned long long)g_async_waits.load(),
             g_async_wait_us.load() / 1e6, (unsigned long long)g_async_skips.load());
      }
      last_mh = mh;
      last_mm = mm;
      S->fps_t0 = now;
      S->fps_n = 0;
      S->fps_worst = 0;
    }
  }
  if (++S->presents % 300 == 1) {
    task_vm_info_data_t vm{};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count);
    BLOG("present #%llu (%ux%u): Metal allocated %.0f MB, process footprint %.0f MB, residency %.0f MB",
         (unsigned long long)S->presents, S->width, S->height, S->device->mtl.currentAllocatedSize / 1048576.0,
         vm.phys_footprint / 1048576.0, S->device->residency.allocatedSize / 1048576.0);
    // D3D12MTL_MEMDUMP=1: the 40 largest allocations, by kind and size class.
    if (getenv("D3D12MTL_MEMDUMP")) {
      NSArray<id<MTLAllocation>> *all;
      {
        std::lock_guard<std::mutex> g(S->device->residency_lock);
        all = S->device->residency.allAllocations;
      }
      std::vector<std::pair<uint64_t, std::string>> v;
      std::map<std::string, std::pair<uint64_t, uint64_t>> groups;
      for (id<MTLAllocation> a in all) {
        uint64_t size = a.allocatedSize;
        char d[200];
        if ([(id)a conformsToProtocol:@protocol(MTLTexture)]) {
          id<MTLTexture> t = (id<MTLTexture>)a;
          snprintf(d, sizeof(d), "texture %lux%lux%lu fmt %lu mips %lu type %lu", (unsigned long)t.width, (unsigned long)t.height,
                   (unsigned long)std::max(t.depth, t.arrayLength), (unsigned long)t.pixelFormat, (unsigned long)t.mipmapLevelCount,
                   (unsigned long)t.textureType);
          groups[t.storageMode == MTLStorageModePrivate ? "textures (private)" : "textures (shared)"].first += size;
          groups[t.storageMode == MTLStorageModePrivate ? "textures (private)" : "textures (shared)"].second++;
        } else {
          id<MTLBuffer> b = (id<MTLBuffer>)a;
          snprintf(d, sizeof(d), "buffer %lu %s %s", (unsigned long)b.length, b.storageMode == MTLStorageModePrivate ? "private" : "shared",
                   b.label ? b.label.UTF8String : "");
          std::string k = b.storageMode == MTLStorageModePrivate ? "buffers (private)" : "buffers (shared)";
          if (b.label) k += std::string(" ") + b.label.UTF8String;
          groups[k].first += size;
          groups[k].second++;
        }
        v.push_back({size, d});
      }
      std::sort(v.begin(), v.end(), [](auto &x, auto &y) { return x.first > y.first; });
      for (auto &g : groups) BLOG("memdump: %s: %llu allocations, %.0f MB", g.first.c_str(), (unsigned long long)g.second.second, g.second.first / 1048576.0);
      for (size_t i = 0; i < v.size() && i < 40; i++) BLOG("memdump: %.1f MB %s", v[i].first / 1048576.0, v[i].second.c_str());
    }
  }
  return D3DMTL_OK;
}

// D3D12MTL_CAPTURE_GUARD=1 (the Steam tool sets it with CaptureDisplaysForFullscreen): Wine's Mac driver
// releases the captured displays at Cmd+Tab; when the game is brought back, it looks for a full-screen
// window (updateFullscreenWindows) before Unreal has restored its minimized window, finds none, and the
// game stays composited by WindowServer (~20 % of the GPU in Expedition 33). Twice a second, on the main
// thread: when the app is active and the swap chain's window is visible, not minimized, covers its screen
// and that display is not captured for 1 s, ask Wine's controller to look again (the same call it makes
// itself; it captures only if its own window counts as full screen). Logs each change.
static void capture_guard(SwapChain *S) {
  static const bool on = getenv("D3D12MTL_CAPTURE_GUARD") && getenv("D3D12MTL_CAPTURE_GUARD")[0] == '1';
  if (!on || !S->layer) return;
  static double last = 0;
  const double now = CACurrentMediaTime();
  if (now - last < 0.5) return;
  last = now;
  static std::atomic<bool> busy{false};
  if (busy.exchange(true)) return;
  CAMetalLayer *layer = S->layer;
  dispatch_async(dispatch_get_main_queue(), ^{
    @autoreleasepool {
      static int streak = 0, state = -1; // state: 0 n/a, 1 captured, 2 not captured
      auto msg_b = [](id o, const char *sel) { return ((BOOL (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel)); };
      auto msg_o = [](id o, const char *sel) { return ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel)); };
      auto msg_r = [](id o, const char *sel) { return ((CGRect (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel)); };
      int now_state = 0;
      id ctl = nil;
      Class wc = NSClassFromString(@"WineApplicationController");
      if (wc && [(id)wc respondsToSelector:sel_registerName("sharedController")]) ctl = msg_o((id)wc, "sharedController");
      // Wine's own record of the capture (CGDisplayIsCaptured is no longer supported by macOS)
      auto captured = [&]() -> bool {
        BOOL v = NO;
        @try { v = [[ctl valueForKey:@"displaysCapturedForFullscreen"] boolValue]; } @catch (id) {}
        return v;
      };
      id app = msg_o((id)NSClassFromString(@"NSApplication"), "sharedApplication");
      id view = (id)layer.delegate;
      id win = view && [view respondsToSelector:sel_registerName("window")] ? msg_o(view, "window") : nil;
      id screen = win ? msg_o(win, "screen") : nil;
      const bool active = app && msg_b(app, "isActive"), visible = win && msg_b(win, "isVisible"),
                 mini = win && msg_b(win, "isMiniaturized");
      CGRect wf = win ? msg_r(win, "frame") : CGRectZero;
      const CGRect sf = screen ? msg_r(screen, "frame") : CGRectZero;
      // When switching from Exclusive Fullscreen to Borderless, macOS/winemac can leave a screen-sized
      // borderless window shifted below the menu bar (e.g. y = -37..-66), exposing the menu bar and
      // forcing Composited mode (~20% GPU). Snap it back to the screen frame so Wine captures it.
      if (ctl && active && visible && !mini && win && screen && !CGRectEqualToRect(wf, sf) &&
          fabs(wf.size.width - sf.size.width) <= 1.0 && fabs(wf.size.height - sf.size.height) <= 1.0) {
        const NSUInteger mask = ((NSUInteger (*)(id, SEL))objc_msgSend)(win, sel_registerName("styleMask"));
        if (!(mask & 1 /* NSWindowStyleMaskTitled */)) {
          ((void (*)(id, SEL, CGRect, BOOL))objc_msgSend)(win, sel_registerName("setFrame:display:"), sf, YES);
          wf = msg_r(win, "frame");
          if (CGRectEqualToRect(wf, sf)) {
            if ([ctl respondsToSelector:sel_registerName("updateFullscreenWindows")]) {
              ((void (*)(id, SEL))objc_msgSend)(ctl, sel_registerName("updateFullscreenWindows"));
              if ([ctl respondsToSelector:sel_registerName("adjustWindowLevels")])
                ((void (*)(id, SEL))objc_msgSend)(ctl, sel_registerName("adjustWindowLevels"));
            }
            BLOG("display capture: snapped displaced borderless window back to screen (%.0fx%.0f), captured=%d",
                 sf.size.width, sf.size.height, (int)captured());
          }
        }
      }
      if (ctl && active && visible && !mini && CGRectEqualToRect(wf, sf)) {
        if (!layer.opaque) layer.opaque = YES;
        if (win) {
          if (!msg_b(win, "isOpaque")) ((void (*)(id, SEL, BOOL))objc_msgSend)(win, sel_registerName("setOpaque:"), YES);
          if (msg_b(win, "hasShadow")) ((void (*)(id, SEL, BOOL))objc_msgSend)(win, sel_registerName("setHasShadow:"), NO);
        }
        now_state = captured() ? 1 : 2;
      }
      if (now_state != state) {
        BLOG("display capture: %s (active %d, visible %d, minimized %d, window %.0f,%.0f %.0fx%.0f, screen %.0fx%.0f)",
             now_state == 1 ? "full-screen window, display captured (direct)"
             : now_state == 2 ? "full-screen window, display NOT captured (composited)"
                              : "not applicable",
             (int)active, (int)visible, (int)mini, wf.origin.x, wf.origin.y, wf.size.width, wf.size.height, sf.size.width,
             sf.size.height);
        state = now_state;
      }
      // D3D12MTL_TEST_CMDTAB (live, tests only): 1 = what Wine does at Cmd+Tab (release the capture, activate
      // another app); 3 = the same with the window minimized first; 2 = bring this app back to the front.
      static int test_step = 0;
      const int want = (int)live_value("D3D12MTL_TEST_CMDTAB", 0);
      if (want != test_step) {
        test_step = want;
        if ((want == 1 || want == 3) && [ctl respondsToSelector:sel_registerName("handleCommandTab")]) {
          BLOG("display capture test: Cmd+Tab away%s", want == 3 ? ", window minimized" : "");
          if (want == 3 && win) ((void (*)(id, SEL, id))objc_msgSend)(win, sel_registerName("miniaturize:"), nil);
          ((void (*)(id, SEL))objc_msgSend)(ctl, sel_registerName("handleCommandTab"));
        } else if (want == 2 && app) {
          BLOG("display capture test: back to the game");
          ((void (*)(id, SEL, BOOL))objc_msgSend)(app, sel_registerName("activateIgnoringOtherApps:"), YES);
        }
      }
      streak = now_state == 2 ? streak + 1 : 0;
      if (streak >= 2) {
        streak = 0;
        BOOL wine_fs = NO;
        @try { wine_fs = [[win valueForKey:@"fullscreen"] boolValue]; } @catch (id) {}
        if ([ctl respondsToSelector:sel_registerName("updateFullscreenWindows")]) {
          ((void (*)(id, SEL))objc_msgSend)(ctl, sel_registerName("updateFullscreenWindows"));
          if ([ctl respondsToSelector:sel_registerName("adjustWindowLevels")])
            ((void (*)(id, SEL))objc_msgSend)(ctl, sel_registerName("adjustWindowLevels"));
        }
        BLOG("display capture: asked Wine to capture again (its window full screen: %d): %s", (int)wine_fs,
             captured() ? "captured" : "still not captured");
      }
    }
    busy = false;
  });
}

uint32_t swapchain_present(d3dmtl_swapchain_present *a) {
  bool generated = false;
  uint32_t r = swapchain_present_impl(a, &generated);
  if (auto *S = reinterpret_cast<SwapChain *>((uintptr_t)a->swapchain)) { hud_tick(S, generated); capture_guard(S); }
  return r;
}

void fg_record(const d3dmtl_cmd_metalfx_fg_prepare *c, id<MTLTexture> depth, id<MTLTexture> motion) { fg_record_impl(c, depth, motion); }

} // namespace d3d12mtl::backend
