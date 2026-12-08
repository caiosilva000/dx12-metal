// SPDX-License-Identifier: LGPL-2.1-or-later
// Native Metal 4 unit test for built-in DXM-FG Next v3.2 (src/backend/dxm_fg_next.mm).
// Verifies all 11 compute kernels under MTL_DEBUG_LAYER=1 across BGRA8Unorm (2x & 3x),
// RGB10A2Unorm (2x, odd dimensions), RGBA16Float (3x), 4-slot pipelining, reset_history,
// moving multi-depth parallax accuracy (PSNR > 30 dB), and static HUD preservation.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "dxm_fg_next.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

using d3d12mtl::backend::DxmFgRuntime;

namespace {

static uint16_t f32_to_f16(float f) {
  __fp16 h = (__fp16)f;
  uint16_t bits = 0;
  memcpy(&bits, &h, sizeof(bits));
  return bits;
}

static float f16_to_f32(uint16_t bits) {
  __fp16 h = 0;
  memcpy(&h, &bits, sizeof(bits));
  return (float)h;
}

struct SceneSample {
  float r, g, b;
  float depth; // reversed-Z: near = 0.80, far = 0.10
  float mvx, mvy; // backward flow (pos0 - pos1) in pixels per 1.0 frame
};

// Deterministic multi-depth parallax scene with smooth background, sharp moving foreground card,
// and an optional static HUD badge at (14..42, 14..30).
// When ue5_fast_orbit is true, uses UE5 infinite reversed-Z (near=0.1m: character at 2m -> 0.05,
// background at 30m -> 0.00333) with a 220 px/frame background pan around a centered character.
static SceneSample eval_scene(float x, float y, float t, bool with_hud, uint32_t w, uint32_t h,
                              bool ue5_fast_orbit = false) {
  const float bg_vx = ue5_fast_orbit ? -220.0f : 4.0f;
  const float bg_vy = ue5_fast_orbit ? 0.0f : 1.0f;
  const float fg_vx = ue5_fast_orbit ? 0.0f : -5.0f;
  const float fg_vy = ue5_fast_orbit ? 0.0f : 2.0f;
  const float bg_z  = ue5_fast_orbit ? (0.1f / 30.0f) : 0.10f;
  const float fg_z  = ue5_fast_orbit ? (0.1f / 2.0f)  : 0.80f;

  // Static HUD badge (constant color & depth across frames, zero visual motion)
  if (with_hud && x >= 14.0f && x < 42.0f && y >= 14.0f && y < 30.0f) {
    bool border = (x < 16.0f || x >= 40.0f || y < 16.0f || y >= 28.0f);
    float r = border ? 0.95f : 0.18f;
    float g = border ? 0.82f : 0.65f;
    float b = border ? 0.15f : 0.92f;
    // Deliberately keep background MV under the HUD to test depth-guarded static HUD identity lock.
    return {r, g, b, bg_z, -bg_vx, -bg_vy};
  }

  // Foreground rectangle / centered 3rd-person character
  const float cx = (float)w * (ue5_fast_orbit ? 0.50f : 0.52f) + fg_vx * t;
  const float cy = (float)h * 0.48f + fg_vy * t;
  const float rx = ue5_fast_orbit ? 44.0f : (float)w * 0.16f;
  const float ry = ue5_fast_orbit ? 52.0f : (float)h * 0.22f;
  if (std::fabs(x - cx) <= rx && std::fabs(y - cy) <= ry) {
    float lx = (x - (cx - rx)) / std::max(1.0f, 2.0f * rx);
    float ly = (y - (cy - ry)) / std::max(1.0f, 2.0f * ry);
    float stripe = 0.5f + 0.5f * std::sin((lx * 6.0f + ly * 3.0f) * 3.14159265f);
    float r = std::clamp(0.15f + 0.65f * lx + 0.12f * stripe, 0.0f, 1.0f);
    float g = std::clamp(0.20f + 0.55f * (1.0f - ly) + 0.10f * stripe, 0.0f, 1.0f);
    float b = std::clamp(0.35f + 0.45f * stripe, 0.0f, 1.0f);
    return {r, g, b, fg_z, -fg_vx, -fg_vy};
  }

  // Smooth textured background
  float bx = (x - bg_vx * t) / (float)w;
  float by = (y - bg_vy * t) / (float)h;
  float w1 = 0.5f + 0.5f * std::sin((bx * 4.0f + by * 2.0f) * 3.14159265f);
  float w2 = 0.5f + 0.5f * std::cos((bx * 3.0f - by * 5.0f) * 3.14159265f);
  float r = std::clamp(0.12f + 0.45f * w1 + 0.20f * w2, 0.0f, 1.0f);
  float g = std::clamp(0.18f + 0.35f * w2 + 0.22f * (1.0f - w1), 0.0f, 1.0f);
  float b = std::clamp(0.25f + 0.40f * w1 * w2 + 0.15f * w2, 0.0f, 1.0f);
  return {r, g, b, bg_z, -bg_vx, -bg_vy};
}

static void upload_frame(id<MTLTexture> colorTex, id<MTLTexture> depthTex, id<MTLTexture> motionTex,
                         MTLPixelFormat colorFmt, uint32_t w, uint32_t h, float t, bool with_hud,
                         bool ue5_fast_orbit = false) {
  std::vector<float> depthBuf((size_t)w * h);
  std::vector<uint16_t> mvBuf((size_t)w * h * 2);

  if (colorFmt == MTLPixelFormatBGRA8Unorm) {
    std::vector<uint8_t> cbuf((size_t)w * h * 4);
    for (uint32_t y = 0; y < h; ++y) {
      for (uint32_t x = 0; x < w; ++x) {
        SceneSample s = eval_scene((float)x, (float)y, t, with_hud, w, h, ue5_fast_orbit);
        size_t i = (size_t)y * w + x;
        cbuf[i * 4 + 0] = (uint8_t)std::lround(std::clamp(s.b, 0.0f, 1.0f) * 255.0f);
        cbuf[i * 4 + 1] = (uint8_t)std::lround(std::clamp(s.g, 0.0f, 1.0f) * 255.0f);
        cbuf[i * 4 + 2] = (uint8_t)std::lround(std::clamp(s.r, 0.0f, 1.0f) * 255.0f);
        cbuf[i * 4 + 3] = 255;
        depthBuf[i] = s.depth;
        mvBuf[i * 2 + 0] = f32_to_f16(s.mvx);
        mvBuf[i * 2 + 1] = f32_to_f16(s.mvy);
      }
    }
    [colorTex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:cbuf.data() bytesPerRow:w * 4];
  } else if (colorFmt == MTLPixelFormatRGB10A2Unorm) {
    std::vector<uint32_t> cbuf((size_t)w * h);
    for (uint32_t y = 0; y < h; ++y) {
      for (uint32_t x = 0; x < w; ++x) {
        SceneSample s = eval_scene((float)x, (float)y, t, with_hud, w, h, ue5_fast_orbit);
        size_t i = (size_t)y * w + x;
        uint32_t r = (uint32_t)std::lround(std::clamp(s.r, 0.0f, 1.0f) * 1023.0f) & 1023u;
        uint32_t g = (uint32_t)std::lround(std::clamp(s.g, 0.0f, 1.0f) * 1023.0f) & 1023u;
        uint32_t b = (uint32_t)std::lround(std::clamp(s.b, 0.0f, 1.0f) * 1023.0f) & 1023u;
        cbuf[i] = r | (g << 10) | (b << 20) | (3u << 30);
        depthBuf[i] = s.depth;
        mvBuf[i * 2 + 0] = f32_to_f16(s.mvx);
        mvBuf[i * 2 + 1] = f32_to_f16(s.mvy);
      }
    }
    [colorTex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:cbuf.data() bytesPerRow:w * 4];
  } else {
    // MTLPixelFormatRGBA16Float
    std::vector<uint16_t> cbuf((size_t)w * h * 4);
    for (uint32_t y = 0; y < h; ++y) {
      for (uint32_t x = 0; x < w; ++x) {
        SceneSample s = eval_scene((float)x, (float)y, t, with_hud, w, h, ue5_fast_orbit);
        size_t i = (size_t)y * w + x;
        cbuf[i * 4 + 0] = f32_to_f16(s.r);
        cbuf[i * 4 + 1] = f32_to_f16(s.g);
        cbuf[i * 4 + 2] = f32_to_f16(s.b);
        cbuf[i * 4 + 3] = f32_to_f16(1.0f);
        depthBuf[i] = s.depth;
        mvBuf[i * 2 + 0] = f32_to_f16(s.mvx);
        mvBuf[i * 2 + 1] = f32_to_f16(s.mvy);
      }
    }
    [colorTex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:cbuf.data() bytesPerRow:w * 8];
  }

  [depthTex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:depthBuf.data() bytesPerRow:w * 4];
  [motionTex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:mvBuf.data() bytesPerRow:w * 4];
}

struct Metrics {
  double psnr = 0.0;
  double hud_mae = 0.0;
  uint32_t nonfinite = 0;
};

static Metrics read_and_eval(id<MTLTexture> tex, MTLPixelFormat fmt, uint32_t w, uint32_t h, float t_gt, bool with_hud,
                             bool ue5_fast_orbit = false) {
  std::vector<float> rgb((size_t)w * h * 3, 0.0f);
  if (fmt == MTLPixelFormatBGRA8Unorm) {
    std::vector<uint8_t> raw((size_t)w * h * 4);
    [tex getBytes:raw.data() bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    for (size_t i = 0; i < (size_t)w * h; ++i) {
      rgb[i * 3 + 0] = raw[i * 4 + 2] / 255.0f;
      rgb[i * 3 + 1] = raw[i * 4 + 1] / 255.0f;
      rgb[i * 3 + 2] = raw[i * 4 + 0] / 255.0f;
    }
  } else if (fmt == MTLPixelFormatRGB10A2Unorm) {
    std::vector<uint32_t> raw((size_t)w * h);
    [tex getBytes:raw.data() bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    for (size_t i = 0; i < (size_t)w * h; ++i) {
      uint32_t v = raw[i];
      rgb[i * 3 + 0] = (float)(v & 1023u) / 1023.0f;
      rgb[i * 3 + 1] = (float)((v >> 10) & 1023u) / 1023.0f;
      rgb[i * 3 + 2] = (float)((v >> 20) & 1023u) / 1023.0f;
    }
  } else {
    std::vector<uint16_t> raw((size_t)w * h * 4);
    [tex getBytes:raw.data() bytesPerRow:w * 8 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    for (size_t i = 0; i < (size_t)w * h; ++i) {
      rgb[i * 3 + 0] = f16_to_f32(raw[i * 4 + 0]);
      rgb[i * 3 + 1] = f16_to_f32(raw[i * 4 + 1]);
      rgb[i * 3 + 2] = f16_to_f32(raw[i * 4 + 2]);
    }
  }

  Metrics m{};
  double mse_sum = 0.0;
  uint64_t mse_cnt = 0;
  double hud_sum = 0.0;
  uint64_t hud_cnt = 0;

  // Exclude an 8px border around the frame edge to avoid out-of-frame disocclusion bias.
  for (uint32_t y = 0; y < h; ++y) {
    for (uint32_t x = 0; x < w; ++x) {
      size_t i = (size_t)y * w + x;
      float r = rgb[i * 3 + 0], g = rgb[i * 3 + 1], b = rgb[i * 3 + 2];
      if (!std::isfinite(r) || !std::isfinite(g) || !std::isfinite(b)) {
        m.nonfinite++;
        continue;
      }
      SceneSample gt = eval_scene((float)x, (float)y, t_gt, with_hud, w, h, ue5_fast_orbit);
      double dr = (double)r - gt.r;
      double dg = (double)g - gt.g;
      double db = (double)b - gt.b;
      if (with_hud && x >= 15 && x < 41 && y >= 15 && y < 29) {
        hud_sum += (std::fabs(dr) + std::fabs(dg) + std::fabs(db)) / 3.0;
        hud_cnt++;
      }
      uint32_t xpad = ue5_fast_orbit ? 16u : 8u;
      if (x >= xpad && x + xpad < w && y >= 8 && y + 8 < h) {
        mse_sum += (dr * dr + dg * dg + db * db) / 3.0;
        mse_cnt++;
      }
    }
  }
  double mse = mse_cnt ? (mse_sum / (double)mse_cnt) : 1.0;
  m.psnr = mse <= 1e-12 ? 99.0 : 10.0 * std::log10(1.0 / mse);
  m.hud_mae = hud_cnt ? (hud_sum / (double)hud_cnt) : 0.0;
  return m;
}

static bool run_suite(id<MTLDevice> dev, id<MTL4Compiler> compiler, id<MTL4CommandQueue> queue,
                      id<MTLResidencySet> res, id<MTLSharedEvent> ev, uint64_t &evVal,
                      const char *label, MTLPixelFormat fmt, uint32_t w, uint32_t h,
                      unsigned mult, bool with_hud, unsigned frames_to_run,
                      bool ue5_fast_orbit = false) {
  int addCount = 0, removeCount = 0;
  DxmFgRuntime rt;
  std::string err;
  bool ok = rt.initialize(
      dev, compiler, w, h, fmt,
      [&](id<MTLAllocation> a) { [res addAllocation:a]; addCount++; },
      [&](id<MTLAllocation> a) { [res removeAllocation:a]; removeCount++; },
      err);
  if (!ok) {
    fprintf(stderr, "FAIL [%s]: initialize failed: %s\n", label, err.c_str());
    return false;
  }

  auto mkShared = [&](MTLPixelFormat pf, MTLTextureUsage usage) -> id<MTLTexture> {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = usage;
    id<MTLTexture> t = [dev newTextureWithDescriptor:td];
    [res addAllocation:t];
    return t;
  };
  auto mkPrivOut = [&](MTLPixelFormat pf) -> id<MTLTexture> {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> t = [dev newTextureWithDescriptor:td];
    [res addAllocation:t];
    return t;
  };

  id<MTLTexture> inColor = mkShared(fmt, MTLTextureUsageShaderRead);
  id<MTLTexture> inDepth = mkShared(MTLPixelFormatR32Float, MTLTextureUsageShaderRead);
  id<MTLTexture> inMotion = mkShared(MTLPixelFormatRG16Float, MTLTextureUsageShaderRead);
  id<MTLTexture> privOut[2] = {mkPrivOut(fmt), mkPrivOut(fmt)};
  id<MTLTexture> readOut[2] = {mkShared(fmt, MTLTextureUsageShaderRead), mkShared(fmt, MTLTextureUsageShaderRead)};
  [res commit];

  id<MTL4CommandAllocator> alloc = [dev newCommandAllocator];
  auto submit_and_wait = [&](id<MTL4CommandBuffer> cb) -> bool {
    [cb endCommandBuffer];
    id<MTL4CommandBuffer> cbs[1] = {cb};
    [queue commit:cbs count:1];
    const uint64_t sig = ++evVal;
    [queue signalEvent:ev value:sig];
    bool done = [ev waitUntilSignaledValue:sig timeoutMS:5000];
    [alloc reset];
    return done;
  };

  const unsigned phaseCount = mult - 1u;
  const double phases2[1] = {0.5};
  const double phases3[2] = {1.0 / 3.0, 2.0 / 3.0};
  const double *phases = (mult == 3) ? phases3 : phases2;

  bool passed = true;
  double worstPsnr = 1e9;
  double worstHudMae = 0.0;

  for (unsigned step = 0; step < frames_to_run; ++step) {
    const bool isPrime = (step == 0 || step == 3); // test reset_history mid-stream at step 3
    const float t = (float)step;
    upload_frame(inColor, inDepth, inMotion, fmt, w, h, t, with_hud, ue5_fast_orbit);

    if (isPrime) {
      rt.reset_history();
    } else {
      rt.swap_history();
    }
    rt.set_frame_slot(step & 3u);

    anr::FrameExtras extras;
    DxmFgRuntime *rtPtr = &rt;
    extras.import = ^(id encoder) {
      auto ce = (id<MTL4ComputeCommandEncoder>)encoder;
      [ce copyFromTexture:inColor toTexture:rtPtr->current_color()];
      [ce copyFromTexture:inDepth toTexture:rtPtr->current_depth()];
    };
    if (!isPrime) {
      id<MTLTexture> p0 = privOut[0], p1 = privOut[1];
      id<MTLTexture> r0 = readOut[0], r1 = readOut[1];
      extras.retire = ^(id encoder) {
        auto ce = (id<MTL4ComputeCommandEncoder>)encoder;
        [ce copyFromTexture:p0 toTexture:r0];
        if (phaseCount > 1u) [ce copyFromTexture:p1 toTexture:r1];
      };
    }

    id<MTL4CommandBuffer> cb = [dev newCommandBuffer];
    [cb beginCommandBufferWithAllocator:alloc];
    ok = rt.encode_frame(cb, inMotion, 1.0f, 1.0f, /*depthRev=*/true,
                         /*hudLock=*/with_hud, /*hudThresh=*/0.004f,
                         isPrime ? nullptr : phases,
                         isPrime ? nullptr : privOut,
                         isPrime ? 0u : phaseCount,
                         err, extras);
    if (!ok) {
      fprintf(stderr, "FAIL [%s] step %u: encode_frame failed: %s\n", label, step, err.c_str());
      passed = false;
      break;
    }
    if (!submit_and_wait(cb)) {
      fprintf(stderr, "FAIL [%s] step %u: GPU timeout\n", label, step);
      passed = false;
      break;
    }

    if (!isPrime) {
      for (unsigned k = 0; k < phaseCount; ++k) {
        float t_gt = (float)(step - 1) + (float)phases[k];
        Metrics m = read_and_eval(readOut[k], fmt, w, h, t_gt, with_hud, ue5_fast_orbit);
        worstPsnr = std::min(worstPsnr, m.psnr);
        worstHudMae = std::max(worstHudMae, m.hud_mae);
        if (m.nonfinite != 0) {
          fprintf(stderr, "FAIL [%s] step %u phase %u: %u non-finite pixels\n", label, step, k, m.nonfinite);
          passed = false;
        }
        if (m.psnr < 30.0) {
          fprintf(stderr, "FAIL [%s] step %u phase %u: PSNR %.2f dB < 30.0 dB\n", label, step, k, m.psnr);
          passed = false;
        }
        if (with_hud && m.hud_mae > 0.01) {
          fprintf(stderr, "FAIL [%s] step %u phase %u: HUD MAE %.5f > 0.01\n", label, step, k, m.hud_mae);
          passed = false;
        }
      }
    }
  }

  // Cleanup & residency leak verification
  [res removeAllocation:inColor];
  [res removeAllocation:inDepth];
  [res removeAllocation:inMotion];
  for (int k = 0; k < 2; ++k) {
    [res removeAllocation:privOut[k]];
    [res removeAllocation:readOut[k]];
  }
  rt.release();
  [res commit];

  if (addCount <= 0 || addCount != removeCount) {
    fprintf(stderr, "FAIL [%s]: residency mismatch add=%d remove=%d\n", label, addCount, removeCount);
    passed = false;
  }

  printf("%s [%s] %ux%u %ux: min_PSNR=%.2f dB%s (allocs=%d)\n",
         passed ? "PASS" : "FAIL", label, w, h, mult, worstPsnr,
         with_hud ? ([NSString stringWithFormat:@" max_HudMAE=%.5f", worstHudMae].UTF8String) : "",
         addCount);
  return passed;
}

} // namespace

int main() {
  @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) {
      fprintf(stderr, "FAIL: no Metal device\n");
      return 1;
    }
    NSError *err = nil;
    id<MTL4CommandQueue> queue = [dev newMTL4CommandQueue];
    MTL4CompilerDescriptor *cd = [MTL4CompilerDescriptor new];
    id<MTL4Compiler> compiler = [dev newCompilerWithDescriptor:cd error:&err];
    MTLResidencySetDescriptor *rsd = [MTLResidencySetDescriptor new];
    rsd.initialCapacity = 64;
    id<MTLResidencySet> res = [dev newResidencySetWithDescriptor:rsd error:&err];
    id<MTLSharedEvent> ev = [dev newSharedEvent];
    if (!queue || !compiler || !res || !ev) {
      fprintf(stderr, "FAIL: Metal 4 setup failed: %s\n", err ? err.localizedDescription.UTF8String : "unknown");
      return 1;
    }
    [queue addResidencySet:res];

    uint64_t evVal = 0;
    bool allOk = true;
    allOk &= run_suite(dev, compiler, queue, res, ev, evVal, "BGRA8_2x_HUD_4slot", MTLPixelFormatBGRA8Unorm, 256, 160, 2, true, 6);
    allOk &= run_suite(dev, compiler, queue, res, ev, evVal, "BGRA8_3x_HUD_4slot", MTLPixelFormatBGRA8Unorm, 256, 160, 3, true, 5);
    allOk &= run_suite(dev, compiler, queue, res, ev, evVal, "RGB10A2_2x_OddDim",  MTLPixelFormatRGB10A2Unorm, 131, 97, 2, false, 3);
    allOk &= run_suite(dev, compiler, queue, res, ev, evVal, "RGBA16F_3x_PQ",      MTLPixelFormatRGBA16Float, 192, 128, 3, true, 4);
    allOk &= run_suite(dev, compiler, queue, res, ev, evVal, "UE5_RevZ_FastPan220px_Orbit", MTLPixelFormatRGB10A2Unorm, 768, 160, 3, false, 3, true);

    if (!allOk) return 1;
    printf("m4_dxm_fg: ALL SUITES PASSED\n");
    return 0;
  }
}
