// libxess.dll replacement: Intel XeSS super resolution done by MetalFX's temporal scaler (+ DXM-SR) through
// d3d12mtl (SPDX-License-Identifier: LGPL-2.1-or-later).
//
// Games that offer XeSS but no FSR 3.1 upscaling (Cyberpunk 2077: FSR 2.1 is compiled into the game, FSR 3.1 only
// for frame generation) get MetalFX through their XeSS setting: the game calls these exports, the upscale is
// recorded into its command list as the same d3d12mtl MetalFX command the FFX DLL uses
// (include/d3d12mtl_metalfx.h). Intel's own libxess.dll runs XeSS's DP4a path, ~460 ms a frame on M1
// (no int8 dot-product hardware). The structures follow Intel's MIT-licensed XeSS SDK headers (xess.h,
// xess_d3d12.h). Only the functions games import are implemented; on a D3D12 that is not d3d12mtl Execute fails.
#include <windows.h>
#include <d3d12.h>
__CRT_UUID_DECL(ID3D12Resource, 0x696442be, 0xa72e, 0x4059, 0xbc, 0x79, 0x5b, 0x5c, 0x98, 0x04, 0x0f, 0xad)

#include <cmath>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "d3d12mtl_abi.h"
#include "d3d12mtl_metalfx.h"

namespace {

enum : int32_t {
  XESS_RESULT_SUCCESS = 0,
  XESS_RESULT_ERROR_UNSUPPORTED_DEVICE = -1,
  XESS_RESULT_ERROR_INVALID_ARGUMENT = -3,
  XESS_RESULT_ERROR_UNINITIALIZED = -7,
  XESS_RESULT_ERROR_UNKNOWN = -1000,
};
enum : uint32_t {
  XESS_INIT_FLAG_HIGH_RES_MV = 1u << 0,
  XESS_INIT_FLAG_INVERTED_DEPTH = 1u << 1,
  XESS_INIT_FLAG_EXPOSURE_SCALE_TEXTURE = 1u << 2,
  XESS_INIT_FLAG_RESPONSIVE_PIXEL_MASK = 1u << 3,
  XESS_INIT_FLAG_USE_NDC_VELOCITY = 1u << 4,
  XESS_INIT_FLAG_EXTERNAL_DESCRIPTOR_HEAP = 1u << 5,
  XESS_INIT_FLAG_LDR_INPUT_COLOR = 1u << 6,
  XESS_INIT_FLAG_JITTERED_MV = 1u << 7,
  XESS_INIT_FLAG_ENABLE_AUTOEXPOSURE = 1u << 8,
};

struct xess_2d_t { uint32_t x, y; };
struct xess_coord_t { uint32_t x, y; };
struct xess_version_t { uint16_t major, minor, patch, reserved; };
struct xess_d3d12_init_params_t {
  xess_2d_t outputResolution;
  int32_t qualitySetting;
  uint32_t initFlags;
  uint32_t creationNodeMask, visibleNodeMask;
  ID3D12Heap *pTempBufferHeap;
  uint64_t bufferHeapOffset;
  ID3D12Heap *pTempTextureHeap;
  uint64_t textureHeapOffset;
  void *pPipelineLibrary;
};
struct xess_d3d12_execute_params_t {
  ID3D12Resource *pColorTexture, *pVelocityTexture, *pDepthTexture, *pExposureScaleTexture,
      *pResponsivePixelMaskTexture, *pOutputTexture;
  float jitterOffsetX, jitterOffsetY, exposureScale;
  uint32_t resetHistory;
  uint32_t inputWidth, inputHeight;
  xess_coord_t inputColorBase, inputMotionVectorBase, inputDepthBase, inputResponsiveMaskBase, reserved0, outputColorBase;
  ID3D12DescriptorHeap *pDescriptorHeap;
  uint32_t descriptorHeapOffset;
};

struct Context {
  uint32_t magic = 0x58655373; // "XeSs"
  bool inited = false;
  xess_2d_t out = {0, 0};
  int32_t quality = 0;
  uint32_t flags = 0;
  float mv_x = 1, mv_y = 1;
};

// Log next to the Steam tool's game log (<log>.xess), else stderr.
void log(const char *fmt, ...) {
  static int n;
  if (n++ > 100) return;
  char b[512];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(b, sizeof(b), fmt, ap);
  va_end(ap);
  static FILE *f = [] {
    char path[1024] = "";
    if (const char *e = getenv("XESS_METALFX_LOG")) snprintf(path, sizeof(path), "%s", e);
    else if (const char *e = getenv("STEAMPLAY_LOG")) snprintf(path, sizeof(path), "%s%s.xess", e[0] == '/' ? "Z:" : "", e);
    return path[0] ? fopen(path, "a") : nullptr;
  }();
  if (f) { fprintf(f, "xess-metalfx: %s\n", b); fflush(f); }
  else fprintf(stderr, "xess-metalfx: %s\n", b);
}

// XeSS 1.3+/2.x scale factors (output / input per axis).
float ratio(int32_t q) {
  switch (q) {
  case 100: return 3.0f;  // ultra performance
  case 101: return 2.3f;  // performance
  case 102: return 2.0f;  // balanced
  case 103: return 1.7f;  // quality
  case 104: return 1.5f;  // ultra quality
  case 105: return 1.3f;  // ultra quality plus
  case 106: return 1.0f;  // native anti-aliasing
  default: return 2.0f;
  }
}

Context *ctx(void *h) {
  auto *c = static_cast<Context *>(h);
  return c && c->magic == 0x58655373 ? c : nullptr;
}

bool is_d3d12mtl(ID3D12GraphicsCommandList *list) {
  static const GUID probe = D3DMTL_METALFX_PROBE_INIT;
  uint32_t one = 1;
  return list->SetPrivateData(probe, sizeof(one), &one) == (HRESULT)D3DMTL_METALFX_PROBE_OK;
}

float env_f(const char *name, float def) {
  const char *v = getenv(name);
  return v ? (float)atof(v) : def;
}

} // namespace

extern "C" {

__declspec(dllexport) int32_t xessGetVersion(xess_version_t *v) {
  if (!v) return XESS_RESULT_ERROR_INVALID_ARGUMENT;
  *v = {2, 0, 1, 0};
  return XESS_RESULT_SUCCESS;
}

__declspec(dllexport) int32_t xessD3D12CreateContext(ID3D12Device *dev, void **out) {
  if (!dev || !out) return XESS_RESULT_ERROR_INVALID_ARGUMENT;
  *out = new Context;
  log("create context (MetalFX)");
  return XESS_RESULT_SUCCESS;
}

__declspec(dllexport) int32_t xessIsOptimalDriver(void *h) { return ctx(h) ? XESS_RESULT_SUCCESS : XESS_RESULT_ERROR_INVALID_ARGUMENT; }

__declspec(dllexport) int32_t xessD3D12Init(void *h, const xess_d3d12_init_params_t *p) {
  Context *c = ctx(h);
  if (!c || !p) return XESS_RESULT_ERROR_INVALID_ARGUMENT;
  c->out = p->outputResolution;
  c->quality = p->qualitySetting;
  c->flags = p->initFlags;
  c->inited = true;
  log("init: output %ux%u, quality %d (x%.2f), flags %#x", c->out.x, c->out.y, c->quality, ratio(c->quality), c->flags);
  return XESS_RESULT_SUCCESS;
}

__declspec(dllexport) int32_t xessGetInputResolution(void *h, const xess_2d_t *out, int32_t quality, xess_2d_t *in) {
  if (!ctx(h) || !out || !in) return XESS_RESULT_ERROR_INVALID_ARGUMENT;
  const float r = ratio(quality);
  in->x = (uint32_t)std::lround(out->x / r);
  in->y = (uint32_t)std::lround(out->y / r);
  return XESS_RESULT_SUCCESS;
}

__declspec(dllexport) int32_t xessSetVelocityScale(void *h, float x, float y) {
  Context *c = ctx(h);
  if (!c) return XESS_RESULT_ERROR_INVALID_ARGUMENT;
  c->mv_x = x;
  c->mv_y = y;
  return XESS_RESULT_SUCCESS;
}

__declspec(dllexport) int32_t xessSetContextParameterF(void *h, int32_t param, float value) {
  if (!ctx(h)) return XESS_RESULT_ERROR_INVALID_ARGUMENT;
  static int n;
  if (n++ < 4) log("context parameter %d = %g (ignored)", param, value);
  return XESS_RESULT_SUCCESS;
}

__declspec(dllexport) int32_t xessD3D12Execute(void *h, ID3D12GraphicsCommandList *list, const xess_d3d12_execute_params_t *e) {
  Context *c = ctx(h);
  if (!c || !list || !e) return XESS_RESULT_ERROR_INVALID_ARGUMENT;
  if (!c->inited) return XESS_RESULT_ERROR_UNINITIALIZED;
  static int checked = -1;
  if (checked < 0) {
    checked = is_d3d12mtl(list) ? 1 : 0;
    log("execute: %s", checked ? "d3d12mtl found, upscaling with MetalFX" : "not running on d3d12mtl: no upscale");
  }
  if (!checked) return XESS_RESULT_ERROR_UNSUPPORTED_DEVICE;
  // XESS_MTL_JITTER_SIGN / XESS_MTL_MV_SIGN: conventions to try if the picture smears.
  static const float jsign = env_f("XESS_MTL_JITTER_SIGN", 1.0f), msign = env_f("XESS_MTL_MV_SIGN", 1.0f);
  d3dmtl_metalfx_params p = {};
  p.version = D3DMTL_METALFX_VERSION;
  p.color = e->pColorTexture;
  p.depth = e->pDepthTexture;
  p.motion = e->pVelocityTexture;
  p.exposure = (c->flags & XESS_INIT_FLAG_EXPOSURE_SCALE_TEXTURE) ? e->pExposureScaleTexture : nullptr;
  p.reactive = (c->flags & XESS_INIT_FLAG_RESPONSIVE_PIXEL_MASK) ? e->pResponsivePixelMaskTexture : nullptr;
  p.output = e->pOutputTexture;
  p.render_w = e->inputWidth;
  p.render_h = e->inputHeight;
  p.out_w = c->out.x;
  p.out_h = c->out.y;
  p.jitter_x = e->jitterOffsetX * jsign;
  p.jitter_y = e->jitterOffsetY * jsign;
  // Velocity is in pixels (of the input, or of the output with HIGH_RES_MV), or NDC with USE_NDC_VELOCITY.
  float sx = c->mv_x * msign, sy = c->mv_y * msign;
  if (c->flags & XESS_INIT_FLAG_USE_NDC_VELOCITY) {
    const bool hi = c->flags & XESS_INIT_FLAG_HIGH_RES_MV;
    sx *= 0.5f * (hi ? c->out.x : e->inputWidth);
    sy *= -0.5f * (hi ? c->out.y : e->inputHeight);
  }
  p.mv_scale_x = sx;
  p.mv_scale_y = sy;
  p.pre_exposure = 1.0f;
  p.flags = (e->resetHistory ? D3DMTL_MFX_RESET : 0) | ((c->flags & XESS_INIT_FLAG_INVERTED_DEPTH) ? D3DMTL_MFX_DEPTH_REVERSED : 0) |
            ((c->flags & XESS_INIT_FLAG_ENABLE_AUTOEXPOSURE) ? D3DMTL_MFX_AUTO_EXPOSURE : 0) |
            ((c->flags & XESS_INIT_FLAG_HIGH_RES_MV) ? D3DMTL_MFX_DISPLAY_RES_MV : 0) |
            ((c->flags & XESS_INIT_FLAG_JITTERED_MV) ? D3DMTL_MFX_JITTERED_MV : 0);
  static bool first = true;
  if (first) {
    first = false;
    log("execute: input %ux%u -> %ux%u, jitter %.3f %.3f, velocity scale %.2f %.2f, exposure scale %.3f, flags %#x, "
        "bases colour %u,%u mv %u,%u depth %u,%u out %u,%u",
        p.render_w, p.render_h, p.out_w, p.out_h, e->jitterOffsetX, e->jitterOffsetY, c->mv_x, c->mv_y, e->exposureScale, c->flags,
        e->inputColorBase.x, e->inputColorBase.y, e->inputMotionVectorBase.x, e->inputMotionVectorBase.y, e->inputDepthBase.x,
        e->inputDepthBase.y, e->outputColorBase.x, e->outputColorBase.y);
  }
  static const GUID record = D3DMTL_METALFX_GUID_INIT;
  return SUCCEEDED(list->SetPrivateData(record, sizeof(p), &p)) ? XESS_RESULT_SUCCESS : XESS_RESULT_ERROR_UNKNOWN;
}

__declspec(dllexport) int32_t xessDestroyContext(void *h) {
  Context *c = ctx(h);
  if (!c) return XESS_RESULT_ERROR_INVALID_ARGUMENT;
  c->magic = 0;
  delete c;
  return XESS_RESULT_SUCCESS;
}

} // extern "C"
