// amd_fidelityfx_upscaler_dx12.dll replacement: the FidelityFX API's upscaler, done by MetalFX's
// temporal scaler through d3d12mtl (SPDX-License-Identifier: LGPL-2.1-or-later).
//
// Games built on the FidelityFX SDK (FFX API) load this DLL from their own folder and call its five
// exports. The structures below follow AMD's MIT-licensed FFX API headers (ffx_api.h,
// ffx_api_types.h, ffx_upscale.h; FidelityFX SDK, Copyright (c) Advanced Micro Devices, Inc.).
// Queries (render size, jitter) answer as FSR does; the upscale itself is recorded into the game's
// command list as a d3d12mtl MetalFX command (include/d3d12mtl_metalfx.h). On a D3D12 that is not
// d3d12mtl the dispatch fails.
#include <windows.h>
#include <d3d12.h>

#include <cmath>
#include <cstdarg>
#include <cstdlib>
#include <cstdint>
#include <cstdio>
#include <cstring>

#include "d3d12mtl_abi.h"
#include "d3d12mtl_metalfx.h"

namespace {

// ---- FFX API subset ----
struct ffxApiHeader {
  uint64_t type;
  ffxApiHeader *pNext;
};
struct ffxAllocationCallbacks {
  void *pUserData;
  void *(*alloc)(void *, uint64_t);
  void (*dealloc)(void *, void *);
};
enum : uint32_t { RET_OK = 0, RET_ERROR = 1, RET_UNKNOWN_DESCTYPE = 2, RET_PARAMETER = 6 };

constexpr uint64_t kQueryGetVersions = 4, kQueryProviderVersion = 6;
constexpr uint64_t kCreateUpscale = 0x10000, kDispatchUpscale = 0x10001, kQueryRatio = 0x10002, kQueryRenderRes = 0x10003,
                   kQueryPhaseCount = 0x10004, kQueryJitter = 0x10005, kDispatchReactiveMask = 0x10006,
                   kQueryMem = 0x10008, kQueryMem2 = 0x10009, kQueryResources = 0x1000a;

struct Dims { uint32_t width, height; };
struct Coords { float x, y; };
struct ResDesc { uint32_t type, format, width, height, depth, mipCount, flags, usage; };
struct Resource { void *resource; ResDesc description; uint32_t state; };
struct MemUsage { uint64_t total, aliasable; };

struct CreateUpscale { ffxApiHeader header; uint32_t flags; Dims maxRenderSize, maxUpscaleSize; void *fpMessage; };
struct DispatchUpscale {
  ffxApiHeader header;
  void *commandList;
  Resource color, depth, motionVectors, exposure, reactive, transparencyAndComposition, output;
  Coords jitterOffset, motionVectorScale;
  Dims renderSize, upscaleSize;
  bool enableSharpening;
  float sharpness, frameTimeDelta, preExposure;
  bool reset;
  float cameraNear, cameraFar, cameraFovAngleVertical, viewSpaceToMetersFactor;
  uint32_t flags;
};
struct QueryRatio { ffxApiHeader header; uint32_t qualityMode; float *pOutUpscaleRatio; };
struct QueryRenderRes { ffxApiHeader header; uint32_t displayWidth, displayHeight, qualityMode; uint32_t *pOutRenderWidth, *pOutRenderHeight; };
struct QueryPhaseCount { ffxApiHeader header; uint32_t renderWidth, displayWidth; int32_t *pOutPhaseCount; };
struct QueryJitter { ffxApiHeader header; int32_t index, phaseCount; float *pOutX, *pOutY; };
struct QueryMem { ffxApiHeader header; MemUsage *usage; };
struct QueryMem2 { ffxApiHeader header; void *device; Dims maxRenderSize, maxUpscaleSize; uint32_t flags; MemUsage *usage; };
struct QueryResources { ffxApiHeader header; uint64_t required, optional; };
struct QueryVersions { ffxApiHeader header; uint64_t createDescType; void *device; uint64_t *outputCount; uint64_t *versionIds; const char **versionNames; };
struct QueryProviderVersion { ffxApiHeader header; uint64_t versionId; const char *versionName; };

enum : uint32_t {
  ENABLE_HDR = 1u << 0,
  ENABLE_DISPLAY_RES_MV = 1u << 1,
  ENABLE_MV_JITTER_CANCELLATION = 1u << 2,
  ENABLE_DEPTH_INVERTED = 1u << 3,
  ENABLE_AUTO_EXPOSURE = 1u << 5,
};

// Reported provider: the FSR 3.1 version line the game expects from this DLL on non-AMD GPUs.
constexpr uint64_t kVersionId = (3u << 22) | (1u << 12) | 5u;
const char *const kVersionName = "3.1.5 (MetalFX)";

struct Context {
  uint32_t magic = 0x4d465858; // "XXFM"
  uint32_t flags = 0;
  Dims max_render{}, max_upscale{};
};

void log(const char *fmt, ...) {
  static int n;
  if (n++ > 40) return;
  char b[512];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(b, sizeof(b), fmt, ap);
  va_end(ap);
  OutputDebugStringA(b);
  fprintf(stderr, "ffx-metalfx: %s\n", b);
}

float ratio(uint32_t mode) {
  switch (mode) {
  case 0: return 1.0f;
  case 1: return 1.5f;
  case 2: return 1.7f;
  case 3: return 2.0f;
  case 4: return 3.0f;
  default: return 0.0f;
  }
}

float halton(int32_t index, int32_t base) {
  float f = 1.0f, result = 0.0f;
  for (int32_t i = index; i > 0;) {
    f /= (float)base;
    result += f * (float)(i % base);
    i = (int32_t)std::floor((float)i / (float)base);
  }
  return result;
}

Context *ctx_of(void **context) {
  if (!context || !*context) return nullptr;
  auto *c = static_cast<Context *>(*context);
  return c->magic == 0x4d465858 ? c : nullptr;
}

uint32_t query_one(Context *c, ffxApiHeader *h) {
  switch (h->type) {
  case kQueryGetVersions: {
    auto *q = reinterpret_cast<QueryVersions *>(h);
    if (q->createDescType != kCreateUpscale) {
      if (q->outputCount) *q->outputCount = 0;
      return RET_OK;
    }
    if (q->outputCount) {
      if (q->versionIds && *q->outputCount >= 1) q->versionIds[0] = kVersionId;
      if (q->versionNames && *q->outputCount >= 1) q->versionNames[0] = kVersionName;
      *q->outputCount = 1;
    }
    return RET_OK;
  }
  case kQueryProviderVersion: {
    auto *q = reinterpret_cast<QueryProviderVersion *>(h);
    q->versionId = kVersionId;
    q->versionName = kVersionName;
    return RET_OK;
  }
  case kQueryRatio: {
    auto *q = reinterpret_cast<QueryRatio *>(h);
    float r = ratio(q->qualityMode);
    if (!r) return RET_PARAMETER;
    if (q->pOutUpscaleRatio) *q->pOutUpscaleRatio = r;
    return RET_OK;
  }
  case kQueryRenderRes: {
    auto *q = reinterpret_cast<QueryRenderRes *>(h);
    float r = ratio(q->qualityMode);
    if (!r) return RET_PARAMETER;
    if (q->pOutRenderWidth) *q->pOutRenderWidth = (uint32_t)((float)q->displayWidth / r);
    if (q->pOutRenderHeight) *q->pOutRenderHeight = (uint32_t)((float)q->displayHeight / r);
    return RET_OK;
  }
  case kQueryPhaseCount: {
    auto *q = reinterpret_cast<QueryPhaseCount *>(h);
    if (!q->renderWidth || !q->pOutPhaseCount) return RET_PARAMETER;
    float s = (float)q->displayWidth / (float)q->renderWidth;
    *q->pOutPhaseCount = (int32_t)(8.0f * s * s);
    return RET_OK;
  }
  case kQueryJitter: {
    auto *q = reinterpret_cast<QueryJitter *>(h);
    if (!q->pOutX || !q->pOutY || q->phaseCount <= 0) return RET_PARAMETER;
    int32_t i = (q->index % q->phaseCount) + 1;
    *q->pOutX = halton(i, 2) - 0.5f;
    *q->pOutY = halton(i, 3) - 0.5f;
    return RET_OK;
  }
  case kQueryMem: {
    auto *q = reinterpret_cast<QueryMem *>(h);
    if (q->usage) *q->usage = {};
    return RET_OK;
  }
  case kQueryMem2: {
    auto *q = reinterpret_cast<QueryMem2 *>(h);
    if (q->usage) *q->usage = {};
    return RET_OK;
  }
  case kQueryResources: {
    auto *q = reinterpret_cast<QueryResources *>(h);
    q->required = 1 | 2 | 4; // colour, depth, motion vectors
    q->optional = 8 | 16 | 32;
    return RET_OK;
  }
  default:
    log("query: unknown desc type %#llx", (unsigned long long)h->type);
    return RET_UNKNOWN_DESCTYPE;
  }
}

bool is_d3d12mtl(ID3D12GraphicsCommandList *list) {
  static const GUID probe = D3DMTL_METALFX_PROBE_INIT;
  uint32_t one = 1;
  return list->SetPrivateData(probe, sizeof(one), &one) == (HRESULT)D3DMTL_METALFX_PROBE_OK;
}

uint32_t dispatch_upscale(Context *c, const DispatchUpscale *d) {
  auto *list = static_cast<ID3D12GraphicsCommandList *>(d->commandList);
  if (!list) return RET_PARAMETER;
  static int checked = -1;
  if (checked < 0) {
    checked = is_d3d12mtl(list) ? 1 : 0;
    log("dispatch: %s", checked ? "d3d12mtl found, upscaling with MetalFX" : "not running on d3d12mtl: no upscale");
  }
  if (!checked) return RET_ERROR;
  d3dmtl_metalfx_params p = {};
  p.version = D3DMTL_METALFX_VERSION;
  p.color = static_cast<ID3D12Resource *>(d->color.resource);
  p.depth = static_cast<ID3D12Resource *>(d->depth.resource);
  p.motion = static_cast<ID3D12Resource *>(d->motionVectors.resource);
  p.exposure = static_cast<ID3D12Resource *>(d->exposure.resource);
  p.reactive = static_cast<ID3D12Resource *>(d->reactive.resource);
  p.output = static_cast<ID3D12Resource *>(d->output.resource);
  p.render_w = d->renderSize.width;
  p.render_h = d->renderSize.height;
  p.out_w = d->upscaleSize.width;
  p.out_h = d->upscaleSize.height;
  // D3D12MTL_MFX_JITTER_SIGN / _MV_SIGN: conventions to try if the picture smears.
  static const float jsign = getenv("D3D12MTL_MFX_JITTER_SIGN") ? (float)atof(getenv("D3D12MTL_MFX_JITTER_SIGN")) : 1.0f;
  static const float msign = getenv("D3D12MTL_MFX_MV_SIGN") ? (float)atof(getenv("D3D12MTL_MFX_MV_SIGN")) : 1.0f;
  p.jitter_x = d->jitterOffset.x * jsign;
  p.jitter_y = d->jitterOffset.y * jsign;
  p.mv_scale_x = d->motionVectorScale.x * msign;
  p.mv_scale_y = d->motionVectorScale.y * msign;
  p.pre_exposure = d->preExposure;
  p.flags = (d->reset ? D3DMTL_MFX_RESET : 0) | ((c->flags & ENABLE_DEPTH_INVERTED) ? D3DMTL_MFX_DEPTH_REVERSED : 0) |
            ((c->flags & ENABLE_AUTO_EXPOSURE) ? D3DMTL_MFX_AUTO_EXPOSURE : 0);
  static bool first = true;
  if (first) {
    first = false;
    log("dispatch: render %ux%u -> %ux%u, jitter %.3f %.3f, mv scale %.1f %.1f, pre-exposure %.3f, context flags %#x, "
        "dispatch flags %#x, exposure %p, reactive %p",
        p.render_w, p.render_h, p.out_w, p.out_h, d->jitterOffset.x, d->jitterOffset.y, d->motionVectorScale.x,
        d->motionVectorScale.y, d->preExposure, c->flags, d->flags, (void *)p.exposure, (void *)p.reactive);
  }
  static const GUID record = D3DMTL_METALFX_GUID_INIT;
  return SUCCEEDED(list->SetPrivateData(record, sizeof(p), &p)) ? RET_OK : RET_ERROR;
}

} // namespace

extern "C" {

__declspec(dllexport) uint32_t ffxCreateContext(void **context, ffxApiHeader *desc, const ffxAllocationCallbacks *) {
  if (!context) return RET_PARAMETER;
  Context *c = nullptr;
  for (ffxApiHeader *h = desc; h; h = h->pNext) {
    if (h->type == kCreateUpscale) {
      auto *u = reinterpret_cast<CreateUpscale *>(h);
      c = new Context;
      c->flags = u->flags;
      c->max_render = u->maxRenderSize;
      c->max_upscale = u->maxUpscaleSize;
      log("create: flags %#x, max render %ux%u, max output %ux%u", u->flags, u->maxRenderSize.width, u->maxRenderSize.height,
          u->maxUpscaleSize.width, u->maxUpscaleSize.height);
    }
  }
  if (!c) {
    log("create: no upscale description in the chain (type %#llx)", desc ? (unsigned long long)desc->type : 0ull);
    return RET_UNKNOWN_DESCTYPE;
  }
  *context = c;
  return RET_OK;
}

__declspec(dllexport) uint32_t ffxDestroyContext(void **context, const ffxAllocationCallbacks *) {
  Context *c = ctx_of(context);
  if (!c) return RET_PARAMETER;
  delete c;
  *context = nullptr;
  return RET_OK;
}

__declspec(dllexport) uint32_t ffxConfigure(void **, const ffxApiHeader *) { return RET_OK; }

__declspec(dllexport) uint32_t ffxQuery(void **context, ffxApiHeader *desc) {
  Context *c = ctx_of(context);
  uint32_t r = RET_OK;
  for (ffxApiHeader *h = desc; h; h = h->pNext) {
    uint32_t e = query_one(c, h);
    if (e != RET_OK) r = e;
  }
  return r;
}

__declspec(dllexport) uint32_t ffxDispatch(void **context, const ffxApiHeader *desc) {
  Context *c = ctx_of(context);
  if (!c || !desc) return RET_PARAMETER;
  switch (desc->type) {
  case kDispatchUpscale: return dispatch_upscale(c, reinterpret_cast<const DispatchUpscale *>(desc));
  case kDispatchReactiveMask: return RET_OK; // MetalFX makes no use of it
  default:
    log("dispatch: unknown desc type %#llx", (unsigned long long)desc->type);
    return RET_UNKNOWN_DESCTYPE;
  }
}

} // extern "C"

BOOL WINAPI DllMain(HINSTANCE, DWORD, LPVOID) { return TRUE; }
