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
#include "backend.hpp"

#import <QuartzCore/CAMetalLayer.h>
#include <dlfcn.h>
#include <cstring>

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
  Queue *probe_queue = nullptr;
};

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
  a->supports_metal4 = [mtl supportsFamily:MTLGPUFamilyMetal4];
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
  layer.drawableSize = CGSizeMake(a->width, a->height);
  layer.maximumDrawableCount = 3;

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
  if (S->probe && S->probe_queue) {
    [S->probe_queue->timeline waitUntilSignaledValue:S->probe_done_at timeoutMS:2000];
    const uint8_t *px = (const uint8_t *)S->probe.contents;
    fprintf(stderr, "d3d12mtl present probe: drawable pixel (4,4) of the last frame = B%u G%u R%u A%u\n", px[0], px[1],
            px[2], px[3]);
    S->device->remove(S->probe);
  }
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
  }
  S->width = a->width;
  S->height = a->height;
  S->layer.drawableSize = CGSizeMake(a->width, a->height);
  return D3DMTL_OK;
}

uint32_t swapchain_present(d3dmtl_swapchain_present *a) {
  auto *S = reinterpret_cast<SwapChain *>((uintptr_t)a->swapchain);
  Queue *q = que(a->queue);
  id<MTLTexture> src = borrow<id<MTLTexture>>(a->texture);
  S->layer.displaySyncEnabled = a->sync_interval > 0;

  id<CAMetalDrawable> drawable = [S->layer nextDrawable];
  if (!drawable) {
    BERR("present: no drawable (window hidden or minimized?)");
    return D3DMTL_OK; // D3D12 presents still succeed when nothing is visible
  }

  std::lock_guard<std::mutex> g(q->lock);
  q->device->commit_residency();
  id<MTL4CommandAllocator> alloc = q->acquire_allocator();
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
  if (S->probe) {
    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce barrierAfterQueueStages:MTLStageFragment beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
    [ce copyFromTexture:drawable.texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(4, 4, 0)
             sourceSize:MTLSizeMake(1, 1, 1) toBuffer:S->probe destinationOffset:0 destinationBytesPerRow:16
     destinationBytesPerImage:16];
    [ce endEncoding];
  }
  [cb endCommandBuffer];

  [q->mtl waitForDrawable:drawable];
  id<MTL4CommandBuffer> cbs[] = {cb};
  [q->mtl commit:cbs count:1 options:commit_options(q)];
  [q->mtl signalDrawable:drawable];
  [drawable present];
  q->submits++;
  [q->mtl signalEvent:q->timeline value:q->submits];
  q->allocators.push_back({alloc, q->submits});
  S->probe_queue = q;
  S->probe_done_at = q->submits;
  if (++S->presents % 600 == 1) BLOG("present #%llu (%ux%u)", (unsigned long long)S->presents, S->width, S->height);
  return D3DMTL_OK;
}

} // namespace d3d12mtl::backend
