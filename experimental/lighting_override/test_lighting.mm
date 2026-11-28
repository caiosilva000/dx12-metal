// Standalone check of the lighting override on this GPU (no game, no D3D12):
//   clang++ -std=c++20 -O2 -fobjc-arc test_lighting.mm -framework Metal -framework Foundation -o /tmp/test_lighting
//   /tmp/test_lighting   (run from this directory: it reads the two .metal files)
// Scene, seen from straight above (orthographic, 1130x636, reversed Z off): a floor at height 2 and
// a 10-high box in the middle; the light comes from +x, 45 degrees up. Expected: the floor just
// left (-x) of the box is shadowed, the floor far from it is lit; the voxel grid is not empty; the
// GI output is finite. GPU time is measured per frame with and without the voxel update.
#import <Metal/Metal.h>
#include <cmath>
#include <cstdio>
#include <fstream>
#include <sstream>
#include <vector>
#define private public  // the test reads the grid
#include "LightingHook.mm"
#undef private

using namespace d3d12mtl::lighting;

static std::string slurp(const char *p) {
  std::ifstream f(p);
  std::stringstream s;
  s << f.rdbuf();
  return s.str();
}

int main() {
  @autoreleasepool {
    const uint32_t W = 1130, H = 636;
    const float extent = 32.0f;  // world units across the screen
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    id<MTLResidencySet> rs = [dev newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
    std::string src = slurp("VoxelInject.metal") + "\n" + slurp("LightingKernels.metal");
    // Both files declare the same includes; drop the second "using namespace" duplicate is fine in MSL.
    LightingOverride lo;
    std::string err;
    if (!lo.init(dev, src.c_str(), ^(id<MTLAllocation> a) { [rs addAllocation:a]; }, err)) {
      printf("init failed: %s\n", err.c_str());
      return 1;
    }
    lo.set_voxel_size(0.5f);

    // Scene textures.
    auto tex = [&](MTLPixelFormat f, MTLTextureUsage u) {
      MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:W height:H mipmapped:NO];
      d.usage = u;
      d.storageMode = MTLStorageModePrivate;
      id<MTLTexture> t = [dev newTextureWithDescriptor:d];
      [rs addAllocation:t];
      return t;
    };
    id<MTLTexture> depth = tex(MTLPixelFormatDepth32Float, MTLTextureUsageShaderRead);
    id<MTLTexture> gbuf = tex(MTLPixelFormatRGBA8Unorm, MTLTextureUsageShaderRead);
    id<MTLTexture> color = tex(MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead);
    id<MTLTexture> shadow = tex(MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> light = tex(MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    // Height field: depth d = 1 - height / 32 (camera above, looking down -z).
    std::vector<float> dz(W * H);
    std::vector<uint32_t> nrm(W * H, 0xff7f7f7fu | (0xffu << 16));  // normal (0,0,1) -> rgb 127,127,255
    std::vector<uint16_t> col(W * H * 4);
    auto box = [&](uint32_t x, uint32_t y) { return x > W / 2 - 60 && x < W / 2 + 60 && y > H / 2 - 60 && y < H / 2 + 60; };
    for (uint32_t y = 0; y < H; y++)
      for (uint32_t x = 0; x < W; x++) {
        float h = box(x, y) ? 10.0f : 2.0f;
        dz[y * W + x] = 1.0f - h / 32.0f;
        // colour: grey floor, red box (half floats)
        const uint16_t one = 0x3c00, half_ = 0x3800, zero = 0;
        uint16_t *c = &col[(y * W + x) * 4];
        c[0] = box(x, y) ? one : half_; c[1] = box(x, y) ? zero : half_; c[2] = box(x, y) ? zero : half_; c[3] = one;
      }
    auto upload = [&](id<MTLTexture> t, const void *data, uint32_t bpp) {
      id<MTLBuffer> b = [dev newBufferWithBytes:data length:(NSUInteger)W * H * bpp options:MTLResourceStorageModeShared];
      id<MTLCommandQueue> q = [dev newCommandQueue];
      id<MTLCommandBuffer> cb = [q commandBuffer];
      id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
      [be copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:W * bpp sourceBytesPerImage:W * H * bpp
              sourceSize:MTLSizeMake(W, H, 1) toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
      [be endEncoding];
      [cb commit];
      [cb waitUntilCompleted];
    };
    upload(depth, dz.data(), 4);
    upload(gbuf, nrm.data(), 4);
    upload(color, col.data(), 8);

    // Orthographic camera: clip (x,y in -1..1, z = d) -> world (x*16+16, y*9+9 scaled, 32*(1-d)).
    FrameInputs in{};
    in.depth = depth.gpuResourceID._impl;
    in.gbuffer_a = gbuf.gpuResourceID._impl;
    in.color = color.gpuResourceID._impl;
    in.prev_color = color.gpuResourceID._impl;
    in.width = W;
    in.height = H;
    const float sx = extent / 2, sy = extent * H / W / 2;
    float m[16] = {sx, 0, 0, 0,  0, sy, 0, 0,  0, 0, -32, 0,  sx, sy, 32, 1};  // column-major
    memcpy(in.clip_to_world, m, sizeof(m));
    // world -> clip (inverse of the above), for the screen-space step
    float inv[16] = {1 / sx, 0, 0, 0,  0, 1 / sy, 0, 0,  0, 0, -1.0f / 32, 0,  -1, -1, 1, 1};
    memcpy(in.world_to_prev_clip, inv, sizeof(inv));
    in.camera_pos[0] = sx; in.camera_pos[1] = sy; in.camera_pos[2] = 8;  // grid (32 units) centred on the camera must contain the scene
    const float l = 1 / sqrtf(2);
    in.light_dir[0] = l; in.light_dir[1] = 0; in.light_dir[2] = l;
    in.valid = true;
    [rs commit];

    id<MTL4CommandQueue> q = [dev newMTL4CommandQueue];
    [q addResidencySet:rs];
    id<MTL4CommandAllocator> alloc = [dev newCommandAllocator];
    double times[8] = {};
    for (int f = 0; f < 8; f++) {
      lo.begin_frame(in);
      id<MTL4CommandBuffer> cb = [dev newCommandBuffer];
      [cb beginCommandBufferWithAllocator:alloc];
      id<MTL4ComputeCommandEncoder> enc = [cb computeCommandEncoder];
      // The two UE passes the hook recognises, as the replayer would report them.
      bool a = lo.on_dispatch({"VirtualShadowMapProjection", MTLSizeMake(8, 8, 1), {1, 1, 1}, 101, enc, shadow.gpuResourceID._impl});
      bool b = lo.on_dispatch({"ScreenProbeIntegrateCS", MTLSizeMake(8, 8, 1), {1, 1, 1}, 102, enc, light.gpuResourceID._impl});
      bool c = lo.on_dispatch({"LumenSceneDirectLightingTraceDistanceFieldShadowsCS", MTLSizeMake(8, 4, 1), {1, 1, 1}, 103, enc, 0});
      bool d = lo.on_dispatch({"TSRResolveHistory", MTLSizeMake(8, 8, 1), {1, 1, 1}, 104, enc, 0});
      if (f == 0) printf("dispatch handled: VSM projection %d, screen-probe integrate %d, Lumen scene (drop) %d, TSR (pass) %d\n", a, b, c, d);
      [enc endEncoding];
      [cb endCommandBuffer];
      __block double gpu = 0;
      dispatch_semaphore_t done = dispatch_semaphore_create(0);
      MTL4CommitOptions *o = [MTL4CommitOptions new];
      [o addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
        if (fb.error) printf("GPU error: %s\n", fb.error.localizedDescription.UTF8String);
        gpu = fb.GPUEndTime - fb.GPUStartTime;
        dispatch_semaphore_signal(done);
      }];
      id<MTL4CommandBuffer> cbs[] = {cb};
      [q commit:cbs count:1 options:o];
      dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
      times[f] = gpu * 1000;
      [alloc reset];
    }
    printf("GPU ms per frame (voxel update on frames 4 and 8 = index 3, 7):");
    for (double t : times) printf(" %.3f", t);
    printf("\n");

    // Read back the shadow and light outputs.
    auto readback = [&](id<MTLTexture> t, std::vector<uint16_t> &out) {
      out.resize((size_t)W * H * 4);
      id<MTLBuffer> b = [dev newBufferWithLength:(NSUInteger)W * H * 8 options:MTLResourceStorageModeShared];
      id<MTLCommandQueue> q3 = [dev newCommandQueue];
      id<MTLCommandBuffer> cb = [q3 commandBuffer];
      id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
      [be copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1)
                 toBuffer:b destinationOffset:0 destinationBytesPerRow:W * 8 destinationBytesPerImage:W * H * 8];
      [be endEncoding];
      [cb commit];
      [cb waitUntilCompleted];
      memcpy(out.data(), b.contents, out.size() * 2);
    };
    auto h2f = [](uint16_t h) { __fp16 v; memcpy(&v, &h, 2); return (float)v; };
    std::vector<uint16_t> sh, li;
    readback(shadow, sh);
    readback(light, li);
    // Floor strip left of the box (x from box edge - 16 .. -2 px = ~0.5 .. 0.06 world units per px)
    double near_sum = 0, far_sum = 0;
    int nn = 0, nf = 0, nan = 0;
    for (uint32_t y = H / 2 - 40; y < H / 2 + 40; y++) {
      // Only the box's top face is in the grid (a top-down camera never sees its sides), so the
      // shadow is the band whose rays reach height 10 above the box: 3.9-7.3 units = 140-255 px.
      for (uint32_t x = W / 2 - 60 - 250; x < W / 2 - 60 - 145; x++) { near_sum += h2f(sh[(y * W + x) * 4]); nn++; }
      for (uint32_t x = 10; x < 60; x++) { far_sum += h2f(sh[(y * W + x) * 4]); nf++; }
    }
    for (size_t i = 0; i < li.size(); i++) nan += std::isnan(h2f(li[i])) || std::isinf(h2f(li[i]));
    float gi_mid = h2f(li[((H / 2 + 100) * W + W / 2) * 4]);
    {
      id<MTLBuffer> gb = [dev newBufferWithLength:64 * 64 * 64 * 4 options:MTLResourceStorageModeShared];
      id<MTLCommandQueue> q4 = [dev newCommandQueue];
      id<MTLCommandBuffer> cb = [q4 commandBuffer];
      id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
      [be copyFromBuffer:lo.grid_ sourceOffset:0 toBuffer:gb destinationOffset:0 size:64 * 64 * 64 * 4];
      [be endEncoding];
      [cb commit];
      [cb waitUntilCompleted];
      const uint32_t *g = (const uint32_t *)gb.contents;
      printf("occupied voxels per z layer (non-zero only):");
      for (int z = 0; z < 64; z++) {
        int n = 0;
        for (int i = 0; i < 64 * 64; i++) n += g[z * 4096 + i] != 0;
        if (n) printf(" z%d:%d", z, n);
      }
      printf("\n");
      for (uint32_t m = 0; m < 4; m++) {
        const uint32_t n = 64 >> m;
        id<MTLBuffer> ob = [dev newBufferWithLength:n * n * n options:MTLResourceStorageModeShared];
        for (id<MTLTexture> t in @[ lo.occ_, lo.vox_ ]) {
          id<MTLBuffer> buf = t == lo.occ_ ? ob : [dev newBufferWithLength:n * n * n * 8 options:MTLResourceStorageModeShared];
          uint32_t bpp = t == lo.occ_ ? 1 : 8;
          id<MTLCommandBuffer> cb2 = [q4 commandBuffer];
          id<MTLBlitCommandEncoder> be2 = [cb2 blitCommandEncoder];
          [be2 copyFromTexture:t sourceSlice:0 sourceLevel:m sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(n, n, n)
                      toBuffer:buf destinationOffset:0 destinationBytesPerRow:n * bpp destinationBytesPerImage:n * n * bpp];
          [be2 endEncoding];
          [cb2 commit];
          [cb2 waitUntilCompleted];
          int nz = 0;
          const uint8_t *b8 = (const uint8_t *)buf.contents;
          for (uint32_t i = 0; i < n * n * n * bpp; i++) nz += b8[i] != 0;
          printf("mip %u %s: %d non-zero bytes\n", m, t == lo.occ_ ? "occ" : "vox", nz);
        }
      }
    }
    {
      int shadowed = 0, minx = W, maxx = 0;
      for (uint32_t y = 0; y < H; y++)
        for (uint32_t x = 0; x < W; x++)
          if (h2f(sh[(y * W + x) * 4]) < 0.99f) { shadowed++; minx = std::min<int>(minx, x); maxx = std::max<int>(maxx, x); }
      printf("shadowed pixels: %d (x %d..%d)\n", shadowed, minx, maxx);
    }
    printf("visibility: floor next to the box %.2f, far floor %.2f (want low, ~1)\n", near_sum / nn, far_sum / nf);
    printf("GI output: %d non-finite values, sample rgb.r %.3f a %.3f\n", nan, gi_mid, h2f(li[((H / 2 + 100) * W + W / 2) * 4 + 3]));
  }
  return 0;
}
