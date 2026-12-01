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
#include "present_internal.hpp"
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
"}\n"
"fragment float4 present_pq_edr_fs(V in [[stage_in]], texture2d<float> src [[texture(0)]]) {\n"
"  float4 s = src.read(uint2(in.pos.xy));\n"
"  float3 pq = clamp(s.rgb, 0.0f, 1.0f);\n"
"  float3 p = pow(pq, float3(32.0f / 2523.0f));\n"
"  float3 num = max(p - (3424.0f / 4096.0f), 0.0f);\n"
"  float3 den = max((2413.0f / 128.0f) - (2392.0f / 128.0f) * p, 1e-6f);\n"
"  float3 nits = 10000.0f * pow(num / den, float3(16384.0f / 2610.0f));\n"
"  float3 c2020 = nits * (1.0f / 203.0f);\n"
"  float3 c709 = float3(\n"
"       1.6604910f * c2020.r - 0.5876411f * c2020.g - 0.0728499f * c2020.b,\n"
"      -0.1245505f * c2020.r + 1.1328999f * c2020.g - 0.0083494f * c2020.b,\n"
"      -0.0181508f * c2020.r - 0.1005789f * c2020.g + 1.1187297f * c2020.b);\n"
"  c709 = select(c709, float3(0.0f), !isfinite(c709));\n"
"  return float4(clamp(c709, -2.0f, 16.0f), 1.0f);\n"
"}\n"
"struct OsdV { float4 pos [[position]]; float2 uv; };\n"
"vertex OsdV present_osd_vs(uint vid [[vertex_id]]) {\n"
"  float2 uv = float2((vid << 1) & 2, vid & 2);\n"
"  OsdV v; v.pos = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1); v.uv = uv; return v;\n"
"}\n"
"#define R_(a,b,c,d,e) (((a)<<4u)|((b)<<3u)|((c)<<2u)|((d)<<1u)|(e))\n"
"#define G56(r0,r1,r2,r3,r4,r5) (((r0)<<25u)|((r1)<<20u)|((r2)<<15u)|((r3)<<10u)|((r4)<<5u)|(r5))\n"
"static inline uint glyph56(uint ch) {\n"
"  switch (ch) {\n"
"  case 'F': return G56(R_(1,1,1,1,1), R_(1,0,0,0,0), R_(1,1,1,1,0), R_(1,0,0,0,0), R_(1,0,0,0,0), R_(1,0,0,0,0));\n"
"  case 'G': return G56(R_(0,1,1,1,0), R_(1,0,0,0,0), R_(1,0,1,1,1), R_(1,0,0,0,1), R_(1,0,0,0,1), R_(0,1,1,1,0));\n"
"  case ':': return G56(R_(0,0,0,0,0), R_(0,0,1,0,0), R_(0,0,0,0,0), R_(0,0,0,0,0), R_(0,0,1,0,0), R_(0,0,0,0,0));\n"
"  case 'A': return G56(R_(0,1,1,1,0), R_(1,0,0,0,1), R_(1,0,0,0,1), R_(1,1,1,1,1), R_(1,0,0,0,1), R_(1,0,0,0,1));\n"
"  case 'N': return G56(R_(1,0,0,0,1), R_(1,1,0,0,1), R_(1,0,1,0,1), R_(1,0,0,1,1), R_(1,0,0,0,1), R_(1,0,0,0,1));\n"
"  case 'R': return G56(R_(1,1,1,1,0), R_(1,0,0,0,1), R_(1,1,1,1,0), R_(1,0,1,0,0), R_(1,0,0,1,0), R_(1,0,0,0,1));\n"
"  case 'M': return G56(R_(1,0,0,0,1), R_(1,1,0,1,1), R_(1,0,1,0,1), R_(1,0,0,0,1), R_(1,0,0,0,1), R_(1,0,0,0,1));\n"
"  case 'E': return G56(R_(1,1,1,1,1), R_(1,0,0,0,0), R_(1,1,1,1,0), R_(1,0,0,0,0), R_(1,0,0,0,0), R_(1,1,1,1,1));\n"
"  case 'T': return G56(R_(1,1,1,1,1), R_(0,0,1,0,0), R_(0,0,1,0,0), R_(0,0,1,0,0), R_(0,0,1,0,0), R_(0,0,1,0,0));\n"
"  case 'L': return G56(R_(1,0,0,0,0), R_(1,0,0,0,0), R_(1,0,0,0,0), R_(1,0,0,0,0), R_(1,0,0,0,0), R_(1,1,1,1,1));\n"
"  case 'X': return G56(R_(1,0,0,0,1), R_(0,1,0,1,0), R_(0,0,1,0,0), R_(0,1,0,1,0), R_(1,0,0,0,1), R_(1,0,0,0,1));\n"
"  case 'O': return G56(R_(0,1,1,1,0), R_(1,0,0,0,1), R_(1,0,0,0,1), R_(1,0,0,0,1), R_(1,0,0,0,1), R_(0,1,1,1,0));\n"
"  case '1': return G56(R_(0,0,1,0,0), R_(0,1,1,0,0), R_(0,0,1,0,0), R_(0,0,1,0,0), R_(0,0,1,0,0), R_(0,1,1,1,0));\n"
"  case '2': return G56(R_(0,1,1,1,0), R_(1,0,0,0,1), R_(0,0,0,1,0), R_(0,0,1,0,0), R_(0,1,0,0,0), R_(1,1,1,1,1));\n"
"  case '3': return G56(R_(1,1,1,1,0), R_(0,0,0,0,1), R_(0,1,1,1,0), R_(0,0,0,0,1), R_(0,0,0,0,1), R_(1,1,1,1,0));\n"
"  case '4': return G56(R_(1,0,0,1,0), R_(1,0,0,1,0), R_(1,0,0,1,0), R_(1,1,1,1,1), R_(0,0,0,1,0), R_(0,0,0,1,0));\n"
"  default: return 0u;\n"
"  }\n"
"}\n"
"struct OsdParams { int mode; uint pad0, pad1, pad2; };\n"
"fragment float4 present_osd_fs(OsdV in [[stage_in]], constant OsdParams &P [[buffer(0)]]) {\n"
"  const float2 sz = float2(180.0, 26.0);\n"
"  float2 p = in.uv * sz;\n"
"  float2 q = abs(p - 0.5 * sz) - (0.5 * sz - float2(5.0));\n"
"  float dist = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - 5.0;\n"
"  if (dist > 0.5) discard_fragment();\n"
"  float edge = clamp(0.5 - dist, 0.0, 1.0);\n"
"  float3 accent = P.mode >= 1 ? float3(0.18, 0.92, 0.52) : float3(1.0, 0.55, 0.20);\n"
"  float3 col = p.x < 6.0 ? accent : float3(0.06, 0.08, 0.11);\n"
"  float a = (p.x < 6.0 ? 0.95 : 0.86) * edge;\n"
"  int gx = int((p.x - 14.0) * 0.5), gy = int((p.y - 7.0) * 0.5);\n"
"  if (gx >= 0 && gy >= 0 && gy < 6) {\n"
"    int ci = gx / 6, cc = gx % 6;\n"
"    if (cc < 5 && ci < 14) {\n"
"      const constant char *s = P.mode >= 3 ? \"FG: ANR 3X    \" : \"FG: ANR 2X    \";\n"
"      uint g = glyph56(uint(uchar(s[ci])));\n"
"      if ((g >> uint((5 - gy) * 5 + (4 - cc))) & 1u) { col = float3(0.97, 0.99, 1.0); a = 0.98 * edge; }\n"
"    }\n"
"  }\n"
"  return float4(col, a);\n"
"}\n";

// SwapChain struct and Frame Generation live in present_internal.hpp / framegen.mm.
} // namespace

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
                      uint32_t scale) {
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

namespace {

std::atomic<bool> g_app_active{true};
std::atomic<bool> g_win_minimized{false};
std::atomic<double> g_app_fg_resume_at{0.0};

void ensure_app_lifecycle_observers() {
  static std::once_flag once;
  std::call_once(once, [] {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    if (!nc) return;
    NSOperationQueue *mq = [NSOperationQueue mainQueue];
    auto on_resign = ^(NSNotification *) {
      g_app_active.store(false, std::memory_order_release);
      g_app_fg_resume_at.store(CACurrentMediaTime() + 0.65, std::memory_order_release);
    };
    auto on_active = ^(NSNotification *) {
      g_app_active.store(true, std::memory_order_release);
      g_win_minimized.store(false, std::memory_order_release);
      g_app_fg_resume_at.store(CACurrentMediaTime() + 0.65, std::memory_order_release);
    };
    [nc addObserverForName:@"NSApplicationWillResignActiveNotification" object:nil queue:mq usingBlock:on_resign];
    [nc addObserverForName:@"NSApplicationDidResignActiveNotification" object:nil queue:mq usingBlock:on_resign];
    [nc addObserverForName:@"NSApplicationWillBecomeActiveNotification" object:nil queue:mq usingBlock:on_active];
    [nc addObserverForName:@"NSApplicationDidBecomeActiveNotification" object:nil queue:mq usingBlock:on_active];
    [nc addObserverForName:@"NSWindowWillMiniaturizeNotification" object:nil queue:mq usingBlock:^(NSNotification *) {
      g_win_minimized.store(true, std::memory_order_release);
      g_app_fg_resume_at.store(CACurrentMediaTime() + 0.65, std::memory_order_release);
    }];
    [nc addObserverForName:@"NSWindowDidDeminiaturizeNotification" object:nil queue:mq usingBlock:^(NSNotification *) {
      g_win_minimized.store(false, std::memory_order_release);
      g_app_fg_resume_at.store(CACurrentMediaTime() + 0.65, std::memory_order_release);
    }];
  });
}

bool screen_supports_edr() {
  if (const char *e = getenv("D3D12MTL_HDR"); e && e[0] == '0') return false;
  if (Class screen = NSClassFromString(@"NSScreen")) {
    id main = [screen valueForKey:@"mainScreen"];
    NSNumber *v = main ? [main valueForKey:@"maximumPotentialExtendedDynamicRangeColorComponentValue"] : nil;
    if (v && v.doubleValue > 1.01) return true;
  }
  return false;
}

id<MTLRenderPipelineState> present_pso(Device *d, MTLPixelFormat fmt, bool pq_edr, std::string &error) {
  static std::mutex &lock = *new std::mutex;
  struct Entry { const void *dev; MTLPixelFormat fmt; bool pq_edr; id<MTLRenderPipelineState> pso; };
  static auto &cache = *new std::vector<Entry>;
  const void *dev_key = (__bridge const void *)d->mtl;
  {
    std::lock_guard<std::mutex> g(lock);
    for (const auto &e : cache)
      if (e.dev == dev_key && e.fmt == fmt && e.pq_edr == pq_edr) return e.pso;
  }
  NSError *err = nil;
  MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
  ld.source = kPresentSource;
  id<MTLLibrary> lib = [d->compiler newLibraryWithDescriptor:ld error:&err];
  if (!lib) { error = std::string("present shader: ") + err.localizedDescription.UTF8String; return nil; }
  MTL4LibraryFunctionDescriptor *vf = [MTL4LibraryFunctionDescriptor new];
  vf.library = lib; vf.name = @"present_vs";
  MTL4LibraryFunctionDescriptor *ff = [MTL4LibraryFunctionDescriptor new];
  ff.library = lib; ff.name = pq_edr ? @"present_pq_edr_fs" : @"present_fs";
  MTL4RenderPipelineDescriptor *rpd = [MTL4RenderPipelineDescriptor new];
  rpd.vertexFunctionDescriptor = vf;
  rpd.fragmentFunctionDescriptor = ff;
  rpd.colorAttachments[0].pixelFormat = fmt;
  id<MTLRenderPipelineState> pso = [d->compiler newRenderPipelineStateWithDescriptor:rpd compilerTaskOptions:nil error:&err];
  if (!pso) { error = std::string("present pipeline: ") + err.localizedDescription.UTF8String; return nil; }
  {
    std::lock_guard<std::mutex> g(lock);
    if (cache.size() >= 16) cache.erase(cache.begin());
    cache.push_back({dev_key, fmt, pq_edr, pso});
  }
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

bool present_app_active() {
  return g_app_active.load(std::memory_order_acquire) && !g_win_minimized.load(std::memory_order_acquire);
}

bool present_fg_allowed() {
  return present_app_active() && CACurrentMediaTime() >= g_app_fg_resume_at.load(std::memory_order_acquire);
}

bool swapchain_is_hdr10_pq(const SwapChain *S, id<MTLTexture> src) {
  if (!S || !src) return false;
  const bool is_rgb10 = src.pixelFormat == MTLPixelFormatRGB10A2Unorm || src.pixelFormat == MTLPixelFormatBGR10A2Unorm;
  if (!is_rgb10) return false;
  if (S->color_space == 12) return true;
  return S->edr_capable && S->color_space == 0 && hdr_scene_active();
}

static void apply_layer_colorspace(CAMetalLayer *layer, uint32_t cs) {
  // Both scRGB (cs == 1) and decoded HDR10 PQ (cs == 12, decoded by present_pq_edr_fs into linear
  // Extended sRGB nits/203.0) present through Apple's native kCGColorSpaceExtendedLinearSRGB EDR path.
  // That guarantees 0.0 = pure 0-nit black and >1.0 = true XDR highlights in BOTH Composited and Direct modes.
  const bool edr = (cs == 12 || cs == 1);
  CFStringRef name = edr ? kCGColorSpaceExtendedLinearSRGB : kCGColorSpaceSRGB;
  CGColorSpaceRef space = CGColorSpaceCreateWithName(name);
  layer.colorspace = space;
  CGColorSpaceRelease(space);
  layer.wantsExtendedDynamicRangeContent = edr;
  layer.EDRMetadata = nil;
  BLOG("swap chain: colour space %u (%s)", cs, cs == 12 ? "HDR10 PQ -> Extended Linear EDR" : cs == 1 ? "scRGB, EDR" : "SDR sRGB");
}

static void sync_swapchain_hdr10_mode(SwapChain *S, id<MTLTexture> src) {
  const bool want_hdr10 = swapchain_is_hdr10_pq(S, src);
  if (want_hdr10 == S->hdr10_active) return;
  fg_queue_idle(S);
  std::string error;
  if (want_hdr10) {
    if (!S->pso_pq_edr) S->pso_pq_edr = present_pso(S->device, MTLPixelFormatRGBA16Float, true, error);
    if (!S->pso_pq_edr) { BERR("%s", error.c_str()); return; }
    S->layer.pixelFormat = MTLPixelFormatRGBA16Float;
    apply_layer_colorspace(S->layer, 12u);
    S->hdr10_active = true;
    BLOG("swap chain: switched 10-bit output to HDR10 PQ -> Extended Linear EDR (cs=%u, scene_hdr=%d)",
         S->color_space, (int)hdr_scene_active());
  } else {
    const MTLPixelFormat fmt = S->color_space == 1 ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGR10A2Unorm;
    id<MTLRenderPipelineState> pso = present_pso(S->device, fmt, false, error);
    if (!pso) { BERR("%s", error.c_str()); return; }
    S->pso = pso;
    S->layer.pixelFormat = fmt;
    apply_layer_colorspace(S->layer, S->color_space == 1 ? 1u : 0u);
    S->hdr10_active = false;
    BLOG("swap chain: restored 10-bit output to SDR sRGB (cs=%u)", S->color_space);
  }
}

uint32_t swapchain_create(d3dmtl_swapchain_create *a) {
  ensure_app_lifecycle_observers();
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
  id<MTLRenderPipelineState> pso = present_pso(d, (MTLPixelFormat)a->layer_format, false, error);
  if (!pso) {
    snprintf(a->error, sizeof(a->error), "%s", error.c_str());
    if (m->view_release_metal_view) m->view_release_metal_view(metal_view);
    return D3DMTL_E_FAIL;
  }
  MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
  atd.maxTextureBindCount = 1;
  NSError *err = nil;
  id<MTL4ArgumentTable> args = [d->mtl newArgumentTableWithDescriptor:atd error:&err];

  const uint32_t init_cs = (MTLPixelFormat)a->layer_format == MTLPixelFormatRGBA16Float ? 1u : 0u;
  layer.device = d->mtl;
  layer.pixelFormat = (MTLPixelFormat)a->layer_format;
  // Explicitly set initial color space: scRGB linear EDR only for FP16 swap chains; integer 8/10-bit
  // swap chains start strictly in SDR sRGB (until HDR10 PQ is explicitly set or detected).
  apply_layer_colorspace(layer, init_cs);
  bool probing = getenv("D3D12MTL_PRESENT_PROBE") != nullptr;
  layer.framebufferOnly = !probing; // the probe copies out of the drawable
  layer.opaque = YES; // required by macOS for Direct-to-Display (bypassing WindowServer alpha compositing)
  layer.drawableSize = CGSizeMake(a->width, a->height);
  if (a->width && layer.bounds.size.width > 0) layer.contentsScale = (CGFloat)a->width / layer.bounds.size.width;
  layer.maximumDrawableCount = 3;
  layer.allowsNextDrawableTimeout = YES;

  auto *S = new SwapChain;
  S->device = d;
  S->metal_view = metal_view;
  S->layer = layer;
  S->pso = pso;
  S->args = args;
  S->width = a->width;
  S->height = a->height;
  S->color_space = init_cs;
  S->edr_capable = screen_supports_edr();
  S->hdr10_active = false;
  if (probing) {
    S->probe = [d->mtl newBufferWithLength:16 options:MTLResourceStorageModeShared];
    d->add(S->probe);
  }
  a->swapchain = (d3dmtl_handle)(uintptr_t)S;
  BLOG("swap chain %ux%u on HWND %#llx (edr_capable=%d)", a->width, a->height, (unsigned long long)a->hwnd, (int)S->edr_capable);
  return D3DMTL_OK;
}

uint32_t swapchain_destroy(d3dmtl_handle_arg *a) {
  auto *S = reinterpret_cast<SwapChain *>((uintptr_t)a->handle);
  if (!S) return D3DMTL_OK;
  S->fg_shutting_down.store(true, std::memory_order_release);
  if (S->pq_ev) [S->pq_ev waitUntilSignaledValue:S->pq_val timeoutMS:2000]; // presents still on their queue
  if (S->probe && (S->probe_queue || S->pq)) {
    if (S->probe_queue) [S->probe_queue->timeline waitUntilSignaledValue:S->probe_done_at timeoutMS:2000];
    const uint8_t *px = (const uint8_t *)S->probe.contents;
    fprintf(stderr, "d3d12mtl present probe: drawable pixel (4,4) of the last frame = B%u G%u R%u A%u\n", px[0], px[1],
            px[2], px[3]);
    S->device->remove(S->probe);
  }
  fg_queue_idle(S); // frame generation work still reads our textures and presents drawables
  fg_destroy(S);
  const MacdrvFunctions *m = macdrv();
  if (m && m->view_release_metal_view && S->metal_view) m->view_release_metal_view(S->metal_view);
  delete S;
  return D3DMTL_OK;
}

uint32_t swapchain_resize(d3dmtl_swapchain_resize *a) {
  auto *S = reinterpret_cast<SwapChain *>((uintptr_t)a->swapchain);
  fg_queue_idle(S);
  if (a->color_space) S->color_space = a->color_space - 1;
  const bool want_hdr10 = (S->color_space == 12);
  MTLPixelFormat target_fmt = want_hdr10 ? MTLPixelFormatRGBA16Float
                            : a->layer_format ? (MTLPixelFormat)a->layer_format
                                              : S->layer.pixelFormat;
  if (target_fmt != S->layer.pixelFormat || want_hdr10 != S->hdr10_active) {
    std::string error;
    if (want_hdr10) {
      if (!S->pso_pq_edr) S->pso_pq_edr = present_pso(S->device, MTLPixelFormatRGBA16Float, true, error);
      if (!S->pso_pq_edr) { BERR("%s", error.c_str()); return D3DMTL_E_FAIL; }
    } else {
      id<MTLRenderPipelineState> pso = present_pso(S->device, target_fmt, false, error);
      if (!pso) { BERR("%s", error.c_str()); return D3DMTL_E_FAIL; }
      S->pso = pso;
    }
    S->layer.pixelFormat = target_fmt;
    S->hdr10_active = want_hdr10;
  }
  if (a->color_space) {
    apply_layer_colorspace(S->layer, S->color_space);
  }
  if (a->width) {
    S->width = a->width;
    S->height = a->height;
    S->layer.drawableSize = CGSizeMake(a->width, a->height);
    if (S->layer.bounds.size.width > 0) S->layer.contentsScale = (CGFloat)a->width / S->layer.bounds.size.width;
  }
  return D3DMTL_OK;
}

void draw_fg_osd(Device *d, id<MTL4RenderCommandEncoder> enc, MTLPixelFormat dst_fmt, uint32_t dst_w, uint32_t dst_h) {
  int mode = 0;
  float alpha = 0;
  if (!fg_osd_state(&mode, &alpha) || alpha <= 0.01f || dst_w < 200 || dst_h < 80) return;

  struct OsdCache {
    const void *dev;
    MTLPixelFormat fmt;
    id<MTLRenderPipelineState> pso;
    id<MTLBuffer> buf;
    id<MTL4ArgumentTable> args[5];
  };
  static std::mutex &lock = *new std::mutex;
  static auto &cache = *new std::vector<OsdCache>;
  const void *dev_key = (__bridge const void *)d->mtl;
  OsdCache item{};
  {
    std::lock_guard<std::mutex> g(lock);
    for (const auto &c : cache)
      if (c.dev == dev_key && c.fmt == dst_fmt) { item = c; break; }
  }
  if (!item.pso) {
    NSError *err = nil;
    MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
    ld.source = kPresentSource;
    id<MTLLibrary> lib = [d->compiler newLibraryWithDescriptor:ld error:&err];
    if (!lib) return;
    MTL4LibraryFunctionDescriptor *vf = [MTL4LibraryFunctionDescriptor new];
    vf.library = lib; vf.name = @"present_osd_vs";
    MTL4LibraryFunctionDescriptor *ff = [MTL4LibraryFunctionDescriptor new];
    ff.library = lib; ff.name = @"present_osd_fs";
    MTL4RenderPipelineDescriptor *rpd = [MTL4RenderPipelineDescriptor new];
    rpd.vertexFunctionDescriptor = vf;
    rpd.fragmentFunctionDescriptor = ff;
    rpd.colorAttachments[0].pixelFormat = dst_fmt;
    rpd.colorAttachments[0].blendingState = MTL4BlendStateEnabled;
    rpd.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
    rpd.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
    rpd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    rpd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    rpd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    rpd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    id<MTLRenderPipelineState> pso = [d->compiler newRenderPipelineStateWithDescriptor:rpd compilerTaskOptions:nil error:&err];
    if (!pso) return;
    id<MTLBuffer> buf = [d->mtl newBufferWithLength:5 * 16 options:MTLResourceStorageModeShared];
    if (!buf) return;
    const int modes[5] = {2, 3, 4, 0, -1};
    for (int i = 0; i < 5; i++) {
      int32_t cell[4] = {modes[i], 0, 0, 0};
      memcpy((uint8_t *)buf.contents + i * 16, cell, 16);
    }
    d->add(buf);
    d->commit_residency();
    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
    atd.maxBufferBindCount = 1;
    item = {dev_key, dst_fmt, pso, buf, {}};
    for (int i = 0; i < 5; i++) {
      item.args[i] = [d->mtl newArgumentTableWithDescriptor:atd error:&err];
      if (!item.args[i]) return;
      [item.args[i] setAddress:buf.gpuAddress + (uint64_t)(i * 16) atIndex:0];
    }
    std::lock_guard<std::mutex> g(lock);
    if (cache.size() >= 8) cache.erase(cache.begin());
    cache.push_back(item);
  }

  const int idx = mode >= 4 ? 2 : mode == 3 ? 1 : mode >= 1 ? 0 : mode == 0 ? 3 : 4;
  const double scale = dst_w >= 2400 ? 2.0 : 1.0;
  [enc setRenderPipelineState:item.pso];
  [enc setArgumentTable:item.args[idx] atStages:MTLRenderStageFragment];
  [enc setViewport:(MTLViewport){24.0 * scale, 24.0 * scale, 288.0 * scale, 44.0 * scale, 0, 1}];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}

// Draw `tex` into `drawable` (full-screen triangle), in a new render encoder of `cb`.
void blit_to_drawable(SwapChain *S, id<MTL4CommandBuffer> cb, id<MTLTexture> tex, id<CAMetalDrawable> drawable) {
  MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
  pass.colorAttachments[0].texture = drawable.texture;
  pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTL4RenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
  [enc barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageFragment visibilityOptions:MTL4VisibilityOptionDevice];
  [enc setRenderPipelineState:(S->hdr10_active && S->pso_pq_edr) ? S->pso_pq_edr : S->pso];
  [S->args setTexture:tex.gpuResourceID atIndex:0];
  [enc setArgumentTable:S->args atStages:MTLRenderStageFragment];
  [enc setViewport:(MTLViewport){0, 0, (double)drawable.texture.width, (double)drawable.texture.height, 0, 1}];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  draw_fg_osd(S->device, enc, drawable.texture.pixelFormat, (uint32_t)drawable.texture.width, (uint32_t)drawable.texture.height);
  [enc endEncoding];
}



static uint32_t swapchain_present_impl(d3dmtl_swapchain_present *a, bool *generated) {
  ensure_app_lifecycle_observers();
  auto *S = reinterpret_cast<SwapChain *>((uintptr_t)a->swapchain);
  Queue *q = que(a->queue);
  id<MTLTexture> src = borrow<id<MTLTexture>>(a->texture);
  if (a->flags & D3DMTL_PRESENT_FG_CYCLE) fg_cycle_hotkey_mode("Win32");

  // Cmd+Tab freeze guard: while the app is inactive or minimized, never contend on CAMetalLayer
  // drawables or ANR worker semaphores (which deadlock against Wine's synchronous main-thread
  // activation messages). Keep the Win32 present thread moving smoothly at ~60 Hz instead.
  if (!present_app_active() && !S->probe) {
    S->layer.displaySyncEnabled = NO;
    fg_invalidate_history(S);
    usleep(16000);
    S->presents++;
    return D3DMTL_OK;
  }

  sync_swapchain_hdr10_mode(S, src);
  S->layer.displaySyncEnabled = (a->sync_interval > 0) && present_fg_allowed();

  // ANR 2x / 3x frame generation (framegen.mm): a prepare arrived since the last present and FG is on.
  if (fg_try_present(S, q, src)) { *generated = true; return D3DMTL_OK; }

  fg_queue_idle(S); // frame generation presents first, in order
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
  [enc setRenderPipelineState:(S->hdr10_active && S->pso_pq_edr) ? S->pso_pq_edr : S->pso];
  [S->args setTexture:src.gpuResourceID atIndex:0];
  [enc setArgumentTable:S->args atStages:MTLRenderStageFragment];
  [enc setViewport:(MTLViewport){0, 0, (double)drawable.texture.width, (double)drawable.texture.height, 0, 1}];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  draw_fg_osd(S->device, enc, drawable.texture.pixelFormat, (uint32_t)drawable.texture.width, (uint32_t)drawable.texture.height);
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
      if (ctl && active && present_fg_allowed() && visible && !mini && win && screen && !CGRectEqualToRect(wf, sf) &&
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

// Update the macOS Dock / Cmd+Tab / menu bar display name to the running game's window title
// instead of wine.app's static "wine" CFBundleName, and mirror the game's app icon to the window.
static void sync_app_identity(SwapChain *S) {
  if (!S->layer) return;
  static double last = 0;
  const double now = CACurrentMediaTime();
  if (now - last < 1.0) return;
  last = now;
  static std::atomic<bool> busy{false};
  if (busy.exchange(true)) return;
  CAMetalLayer *layer = S->layer;
  dispatch_async(dispatch_get_main_queue(), ^{
    @autoreleasepool {
      @try {
        Class nsAppCls = NSClassFromString(@"NSApplication");
        if (!nsAppCls) { busy = false; return; }
        auto msg_o = [](id o, const char *sel) { return ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel)); };
        id app = msg_o((id)nsAppCls, "sharedApplication");
        id view = (id)layer.delegate;
        id win = view && [view respondsToSelector:sel_registerName("window")] ? msg_o(view, "window") : nil;
        NSString *raw = win && [win respondsToSelector:sel_registerName("title")] ? (NSString *)msg_o(win, "title") : nil;
        NSString *title = raw ? [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : nil;
        static std::string &last_title = *new std::string;
        if (title && title.length > 0 && last_title != title.UTF8String) {
          last_title = title.UTF8String;
          using GetAsnFn = const void *(*)(void);
          using SetItemFn = int32_t (*)(int32_t, const void *, CFStringRef, CFTypeRef, CFDictionaryRef *);
          static void *cs = dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY);
          static auto get_asn = (GetAsnFn)(cs ? dlsym(cs, "_LSGetCurrentApplicationASN") : nullptr);
          static auto set_item = (SetItemFn)(cs ? dlsym(cs, "_LSSetApplicationInformationItem") : nullptr);
          static CFStringRef *k_name = (CFStringRef *)(cs ? dlsym(cs, "_kLSDisplayNameKey") : nullptr);
          if (get_asn && set_item && k_name && *k_name) {
            if (const void *asn = get_asn())
              set_item(-2 /* kLSDefaultSessionID */, asn, *k_name, (__bridge CFStringRef)title, nullptr);
          }
          // Also update the top-left macOS application menu title.
          id menu = app && [app respondsToSelector:sel_registerName("mainMenu")] ? msg_o(app, "mainMenu") : nil;
          if (menu && [menu respondsToSelector:sel_registerName("numberOfItems")] &&
              ((NSInteger (*)(id, SEL))objc_msgSend)(menu, sel_registerName("numberOfItems")) > 0) {
            id item0 = ((id (*)(id, SEL, NSInteger))objc_msgSend)(menu, sel_registerName("itemAtIndex:"), 0);
            if (item0 && [item0 respondsToSelector:sel_registerName("setTitle:")])
              ((void (*)(id, SEL, id))objc_msgSend)(item0, sel_registerName("setTitle:"), title);
            id sub = item0 && [item0 respondsToSelector:sel_registerName("submenu")] ? msg_o(item0, "submenu") : nil;
            if (sub && [sub respondsToSelector:sel_registerName("setTitle:")])
              ((void (*)(id, SEL, id))objc_msgSend)(sub, sel_registerName("setTitle:"), title);
          }
          BLOG("app identity: set macOS display name to \"%s\"", last_title.c_str());
        }
        // Mirror the game's Dock icon onto the window's miniwindow image.
        id icon = app && [app respondsToSelector:sel_registerName("applicationIconImage")] ? msg_o(app, "applicationIconImage") : nil;
        if (win && icon && [win respondsToSelector:sel_registerName("setMiniwindowImage:")])
          ((void (*)(id, SEL, id))objc_msgSend)(win, sel_registerName("setMiniwindowImage:"), icon);
      } @catch (id) {}
    }
    busy = false;
  });
}

uint32_t swapchain_present(d3dmtl_swapchain_present *a) {
  bool generated = false;
  uint32_t r = swapchain_present_impl(a, &generated);
  if (auto *S = reinterpret_cast<SwapChain *>((uintptr_t)a->swapchain)) {
    hud_tick(S->width, S->height, S->fg_generated, S->fg_paused);
    capture_guard(S);
    sync_app_identity(S);
  }
  return r;
}


} // namespace d3d12mtl::backend
