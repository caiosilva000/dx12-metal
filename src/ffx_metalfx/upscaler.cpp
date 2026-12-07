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
#include <dxgi1_6.h>
// llvm-mingw's d3d12.h declares no __uuidof for these
__CRT_UUID_DECL(ID3D12Device, 0x189819f1, 0x1db6, 0x4b57, 0xbe, 0x54, 0x18, 0x21, 0x33, 0x9b, 0x85, 0xf7)
__CRT_UUID_DECL(ID3D12Fence, 0x0a753dcf, 0xc4d8, 0x4b91, 0xad, 0xf6, 0xbe, 0x5a, 0x60, 0xd9, 0x5a, 0x76)
__CRT_UUID_DECL(ID3D12CommandAllocator, 0x6102dee4, 0xaf59, 0x4b09, 0xb9, 0x99, 0xb4, 0x4d, 0x73, 0xf0, 0x9b, 0x24)
__CRT_UUID_DECL(ID3D12GraphicsCommandList, 0x5b160d0f, 0xac1b, 0x4185, 0x8b, 0xa8, 0xb3, 0xae, 0x42, 0xa5, 0xa4, 0x55)
__CRT_UUID_DECL(ID3D12Resource, 0x696442be, 0xa72e, 0x4059, 0xbc, 0x79, 0x5b, 0x5c, 0x98, 0x04, 0x0f, 0xad)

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
struct DispatchReactiveMask {
  ffxApiHeader header;
  void *commandList;
  Resource colorOpaqueOnly, colorPreUpscale, outReactive;
  Dims renderSize;
  float scale, cutoffThreshold, binaryValue;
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

enum class Kind { Upscale, FrameGen, SwapChain, AmdProxy };
struct Context {
  uint32_t magic = 0x4d465858; // "XXFM"
  Kind kind = Kind::Upscale;
  void *amd_ctx = nullptr; // forwarded to AMD's original .orig DLL (Kind::AmdProxy)
  uint32_t flags = 0;
  Dims max_render{}, max_upscale{};
  bool fg_enabled = false;   // frame generation: the latest ffxConfigure's frameGenerationEnabled
  uint64_t prepares = 0;
  // Swap chain contexts own a reference, as AMD's do: games release theirs and expect the
  // swap chain to live until ffxDestroyContext (Expedition 33 crashed in a dying swap chain).
  IUnknown *swapchain = nullptr;
  // The swap chain's interpolation command list (QueryCmdList). Unreal's FFX plugin records its
  // frame generation work (prepare, dispatch) only into this list and skips frame generation
  // entirely when the query fails (Expedition 33). We hand out a real list on the game queue and
  // run it when the frame generation dispatch arrives (or at the next query).
  ID3D12CommandQueue *queue = nullptr;
  ID3D12GraphicsCommandList *list = nullptr;
  ID3D12CommandAllocator *allocs[3] = {};
  ID3D12Fence *fence = nullptr;
  uint64_t fence_values[3] = {}, fence_next = 1;
  uint32_t slot = 0;
  bool list_open = false;
  // The swap chain's interpolation texture (QueryTexture): Lies of P's FSR3 plugin copies into it
  // once it has the interpolation list, and crashed on the null resource we used to return. Our
  // frame generation happens at present, so the content is not used.
  ID3D12Resource *interp_tex = nullptr;
};

// ---- frame generation (FidelityFX SDK ffx_framegeneration.h / ffx_api_framegeneration_dx12.h) ----
constexpr uint64_t kCreateFg = 0x20001, kConfigureFg = 0x20002, kDispatchFg = 0x20003, kDispatchFgPrepare = 0x20004,
                   kQueryFgMem = 0x20007,
                   kDispatchFgPrepareV2 = 0x2000c, kQueryFgMem2 = 0x2000b;
constexpr uint64_t kSwapWrap = 0x30001, kSwapQueryCmdList = 0x30003, kSwapQueryTexture = 0x30004,
                   kSwapNew = 0x30005, kSwapForHwnd = 0x30006, kSwapWaitPresents = 0x30007,
                   kSwapQueryMem = 0x30009, kSwapQueryMem2 = 0x3000a;
constexpr uint64_t kVersionFg = (3u << 22) | (1u << 12) | 5u;
const char *const kVersionFgName = "3.1.5 (MetalFX frame interpolation)";

struct CreateFg { ffxApiHeader header; uint32_t flags; Dims displaySize, maxRenderSize; uint32_t backBufferFormat; };
struct ConfigureFg {
  ffxApiHeader header;
  void *swapChain;
  void *presentCallback, *presentCallbackUserContext, *frameGenerationCallback, *frameGenerationCallbackUserContext;
  bool frameGenerationEnabled, allowAsyncWorkloads;
  Resource HUDLessColor;
  uint32_t flags;
  bool onlyPresentGenerated;
  int32_t generationRect[4];
  uint64_t frameID;
};
struct PrepareFg { // ffxDispatchDescFrameGenerationPrepare and ...PrepareV2 (same prefix)
  ffxApiHeader header;
  uint64_t frameID;
  uint32_t flags;
  void *commandList;
  Dims renderSize;
  Coords jitterOffset, motionVectorScale;
  float frameTimeDelta;
  bool reset;
  float cameraNear, cameraFar, cameraFovAngleVertical, viewSpaceToMetersFactor;
  Resource depth, motionVectors;
};
struct SwapWrap { ffxApiHeader header; IDXGISwapChain4 **swapchain; ID3D12CommandQueue *gameQueue; };
struct SwapNew { ffxApiHeader header; IDXGISwapChain4 **swapchain; DXGI_SWAP_CHAIN_DESC *desc; IDXGIFactory *dxgiFactory; ID3D12CommandQueue *gameQueue; };
struct SwapForHwnd {
  ffxApiHeader header;
  IDXGISwapChain4 **swapchain;
  HWND hwnd;
  DXGI_SWAP_CHAIN_DESC1 *desc;
  DXGI_SWAP_CHAIN_FULLSCREEN_DESC *fullscreenDesc;
  IDXGIFactory *dxgiFactory;
  ID3D12CommandQueue *gameQueue;
};
struct QueryCmdList { ffxApiHeader header; void **pOutCommandList; };
struct DispatchFg { ffxApiHeader header; void *commandList; /* presentColor, outputs, ... */ };
struct QueryTexture { ffxApiHeader header; Resource *pOutTexture; };
enum : uint32_t { FG_ENABLE_DEPTH_INVERTED = 1u << 3 };

// Frame generation is on while the game says so (one FG context per process in practice).
bool g_fg_enabled = false;
ID3D12Resource *g_fg_hudless = nullptr;
uint32_t g_backbuffer_ffx_format = 0; // the frame generation context's backBufferFormat (FFX surface format)

// Log: FFX_METALFX_LOG, else next to the Steam tool's game log (<log>.ffx), a Unix path seen
// through drive Z:. A game's stderr goes nowhere under Wine.
void log(const char *fmt, ...) {
  static int n;
  if (n++ > 200) return;
  char b[512];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(b, sizeof(b), fmt, ap);
  va_end(ap);
  OutputDebugStringA(b);
  static FILE *f = [] {
    char path[1024] = "";
    if (const char *e = getenv("FFX_METALFX_LOG")) snprintf(path, sizeof(path), "%s", e);
    else if (const char *e = getenv("STEAMPLAY_LOG")) snprintf(path, sizeof(path), "%s%s.ffx", e[0] == '/' ? "Z:" : "", e);
    return path[0] ? fopen(path, "a") : nullptr;
  }();
  if (f) { fprintf(f, "ffx-metalfx: %s\n", b); fflush(f); }
  else fprintf(stderr, "ffx-metalfx: %s\n", b);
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

Context *g_swapctx = nullptr; // the newest frame generation swap chain context

// Closes the handed-out interpolation list and runs it on the game queue.
void run_interp_list(Context *c) {
  if (!c || !c->list_open) return;
  c->list_open = false;
  if (FAILED(c->list->Close())) { log("interpolation list: Close failed"); return; }
  ID3D12CommandList *l = c->list;
  c->queue->ExecuteCommandLists(1, &l);
  c->fence_values[c->slot] = c->fence_next;
  c->queue->Signal(c->fence, c->fence_next++);
}

ID3D12GraphicsCommandList *open_interp_list(Context *c) {
  if (!c || !c->queue) return nullptr;
  run_interp_list(c);
  if (!c->list) {
    ID3D12Device *dev = nullptr;
    if (FAILED(c->queue->GetDevice(__uuidof(ID3D12Device), (void **)&dev))) return nullptr;
    D3D12_COMMAND_QUEUE_DESC qd;
    c->queue->GetDesc(&qd); // mingw: the struct-return ABI form
    D3D12_COMMAND_LIST_TYPE type = qd.Type;
    bool ok = SUCCEEDED(dev->CreateFence(0, D3D12_FENCE_FLAG_NONE, __uuidof(ID3D12Fence), (void **)&c->fence));
    for (auto &a : c->allocs)
      ok = ok && SUCCEEDED(dev->CreateCommandAllocator(type, __uuidof(ID3D12CommandAllocator), (void **)&a));
    ok = ok && SUCCEEDED(dev->CreateCommandList(0, type, c->allocs[0], nullptr, __uuidof(ID3D12GraphicsCommandList), (void **)&c->list));
    dev->Release();
    if (!ok) { log("interpolation list: creation failed"); return nullptr; }
    c->list->Close();
    log("interpolation list: created (queue type %d)", (int)type);
  }
  c->slot = (c->slot + 1) % 3;
  if (c->fence->GetCompletedValue() < c->fence_values[c->slot]) c->fence->SetEventOnCompletion(c->fence_values[c->slot], nullptr);
  c->allocs[c->slot]->Reset();
  if (FAILED(c->list->Reset(c->allocs[c->slot], nullptr))) return nullptr;
  c->list_open = true;
  return c->list;
}

static D3D12_RESOURCE_DESC desc_of(ID3D12Resource *r) { // mingw's headers return it through a pointer
  D3D12_RESOURCE_DESC d;
#if defined(_MSC_VER) || !defined(_WIN32)
  d = r->GetDesc();
#else
  r->GetDesc(&d);
#endif
  return d;
}

// A texture like the swap chain's back buffer (UAV-capable, so not sRGB), made again when the
// back buffer's size or format changes.
ID3D12Resource *interp_texture(Context *c) {
  if (!c || !c->swapchain) return nullptr;
  IDXGISwapChain *sc = nullptr;
  if (FAILED(c->swapchain->QueryInterface(__uuidof(IDXGISwapChain), (void **)&sc))) return nullptr;
  ID3D12Resource *bb = nullptr;
  HRESULT hr = sc->GetBuffer(0, __uuidof(ID3D12Resource), (void **)&bb);
  sc->Release();
  if (FAILED(hr) || !bb) return nullptr;
  D3D12_RESOURCE_DESC d = desc_of(bb);
  switch (d.Format) {
  case DXGI_FORMAT_R8G8B8A8_UNORM_SRGB: d.Format = DXGI_FORMAT_R8G8B8A8_UNORM; break;
  case DXGI_FORMAT_B8G8R8A8_UNORM_SRGB: d.Format = DXGI_FORMAT_B8G8R8A8_UNORM; break;
  default: break;
  }
  if (c->interp_tex) {
    const D3D12_RESOURCE_DESC o = desc_of(c->interp_tex);
    if (o.Width == d.Width && o.Height == d.Height && o.Format == d.Format) { bb->Release(); return c->interp_tex; }
    c->interp_tex->Release(); // the game no longer uses the old one after a resize
    c->interp_tex = nullptr;
  }
  ID3D12Device *dev = nullptr;
  if (SUCCEEDED(bb->GetDevice(__uuidof(ID3D12Device), (void **)&dev))) {
    d.Flags = D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS | D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;
    d.Alignment = 0;
    D3D12_HEAP_PROPERTIES hp = {D3D12_HEAP_TYPE_DEFAULT};
    hr = dev->CreateCommittedResource(&hp, D3D12_HEAP_FLAG_NONE, &d, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, nullptr,
                                      __uuidof(ID3D12Resource), (void **)&c->interp_tex);
    log("query: interpolation texture %llux%u format %u -> %p (hr %#x)", (unsigned long long)d.Width, d.Height, (unsigned)d.Format,
        (void *)c->interp_tex, (unsigned)hr);
    dev->Release();
  }
  bb->Release();
  return c->interp_tex;
}

uint32_t query_one(Context *c, ffxApiHeader *h) {
  switch (h->type) {
  case kQueryGetVersions: {
    auto *q = reinterpret_cast<QueryVersions *>(h);
    if (q->createDescType == kCreateFg || q->createDescType == kSwapWrap || q->createDescType == kSwapNew ||
        q->createDescType == kSwapForHwnd) {
      if (q->outputCount) {
        if (q->versionIds && *q->outputCount >= 1) q->versionIds[0] = kVersionFg;
        if (q->versionNames && *q->outputCount >= 1) q->versionNames[0] = kVersionFgName;
        *q->outputCount = 1;
      }
      return RET_OK;
    }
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
  case kQueryFgMem: case kSwapQueryMem: {
    auto *q = reinterpret_cast<QueryMem *>(h);
    if (q->usage) *q->usage = {};
    return RET_OK;
  }
  case kQueryFgMem2: case kSwapQueryMem2: {
    // ...V2 structs end with the output pointer; clear what it points to.
    MemUsage **out = reinterpret_cast<MemUsage **>(reinterpret_cast<uint8_t *>(h) +
                                                   (h->type == kQueryFgMem2 ? 8 + 8 + 8 + 8 + 8 + 4 + 4 + 4 + 4 : 8 + 8 + 8 + 8 + 4 + 4 + 8 + 4 + 4));
    if (*out) **out = {};
    return RET_OK;
  }
  case kSwapQueryCmdList: {
    auto *q = reinterpret_cast<QueryCmdList *>(h);
    ID3D12GraphicsCommandList *l = open_interp_list(c);
    if (q->pOutCommandList) *q->pOutCommandList = l;
    static bool once;
    if (!once) { once = true; log("query: the frame generation swap chain's interpolation command list -> %p", (void *)l); }
    return l ? RET_OK : RET_ERROR;
  }
  case kSwapQueryTexture: {
    auto *q = reinterpret_cast<QueryTexture *>(h);
    if (!q->pOutTexture) return RET_PARAMETER;
    *q->pOutTexture = {};
    ID3D12Resource *t = interp_texture(c);
    if (!t) return RET_ERROR;
    const D3D12_RESOURCE_DESC d = desc_of(t);
    q->pOutTexture->resource = t;
    q->pOutTexture->description = {2 /* texture 2D */, g_backbuffer_ffx_format, (uint32_t)d.Width, d.Height, 1, 1, 0, 2 /* UAV */};
    q->pOutTexture->state = 2; // unordered access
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
            ((c->flags & ENABLE_AUTO_EXPOSURE) ? D3DMTL_MFX_AUTO_EXPOSURE : 0) |
            ((c->flags & ENABLE_DISPLAY_RES_MV) ? D3DMTL_MFX_DISPLAY_RES_MV : 0) |
            ((c->flags & ENABLE_MV_JITTER_CANCELLATION) ? D3DMTL_MFX_JITTERED_MV : 0);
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

uint32_t dispatch_fg_prepare(Context *c, const PrepareFg *p) {
  auto *list = static_cast<ID3D12GraphicsCommandList *>(p->commandList);
  if (!list || !p->depth.resource || !p->motionVectors.resource) return RET_PARAMETER;
  if (!is_d3d12mtl(list)) return RET_ERROR;
  d3dmtl_metalfx_fg_params f = {};
  f.version = D3DMTL_METALFX_VERSION;
  f.flags = (g_fg_enabled ? D3DMTL_MFX_FG_ENABLED : 0) | (p->reset ? D3DMTL_MFX_RESET : 0) |
            ((c->flags & FG_ENABLE_DEPTH_INVERTED) ? D3DMTL_MFX_DEPTH_REVERSED : 0);
  f.depth = static_cast<ID3D12Resource *>(p->depth.resource);
  f.motion = static_cast<ID3D12Resource *>(p->motionVectors.resource);
  f.hudless = g_fg_hudless;
  f.render_w = p->renderSize.width;
  f.render_h = p->renderSize.height;
  f.jitter_x = p->jitterOffset.x;
  f.jitter_y = p->jitterOffset.y;
  f.mv_scale_x = p->motionVectorScale.x;
  f.mv_scale_y = p->motionVectorScale.y;
  f.frame_time_ms = p->frameTimeDelta;
  f.near_plane = p->cameraNear;
  f.far_plane = p->cameraFar;
  f.fov_y = p->cameraFovAngleVertical;
  if (c->prepares++ == 0)
    log("frame generation: first prepare, render %ux%u, mv scale %.1f %.1f, near %.2f far %.1f fov %.3f, enabled %d",
        f.render_w, f.render_h, f.mv_scale_x, f.mv_scale_y, f.near_plane, f.far_plane, f.fov_y, (int)g_fg_enabled);
  static const GUID fg = D3DMTL_METALFX_FG_GUID_INIT;
  return SUCCEEDED(list->SetPrivateData(fg, sizeof(f), &f)) ? RET_OK : RET_ERROR;
}

HMODULE g_self = nullptr;

// Single-DLL FidelityFX SDK 1.1 games (e.g. Lies of P's amd_fidelityfx_dx12.dll) bundle both
// upscaling and frame generation in one DLL. Keep MetalFX for upscaling, and forward frame
// generation + swap chain calls to AMD's original `<self>.orig` DLL unless D3D12METAL_METALFX_FG=1.
struct AmdOrig {
  using CreateFn = uint32_t (*)(void **, ffxApiHeader *, const ffxAllocationCallbacks *);
  using DestroyFn = uint32_t (*)(void **, const ffxAllocationCallbacks *);
  using ConfigureFn = uint32_t (*)(void **, const ffxApiHeader *);
  using QueryFn = uint32_t (*)(void **, ffxApiHeader *);
  using DispatchFn = uint32_t (*)(void **, const ffxApiHeader *);
  HMODULE mod = nullptr;
  CreateFn create = nullptr;
  DestroyFn destroy = nullptr;
  ConfigureFn configure = nullptr;
  QueryFn query = nullptr;
  DispatchFn dispatch = nullptr;
  bool tried = false;
  bool ok() {
    if (tried) return mod && create && destroy && configure && query && dispatch;
    tried = true;
    const char *mfx_fg = getenv("D3D12METAL_METALFX_FG");
    if (mfx_fg && mfx_fg[0] == '1') return false;
    if (!g_self) return false;
    wchar_t path[MAX_PATH + 16] = {};
    DWORD n = GetModuleFileNameW(g_self, path, MAX_PATH);
    if (!n || n >= MAX_PATH) return false;
    wcscat(path, L".orig");
    mod = LoadLibraryW(path);
    if (!mod) return false;
    create = reinterpret_cast<CreateFn>(GetProcAddress(mod, "ffxCreateContext"));
    destroy = reinterpret_cast<DestroyFn>(GetProcAddress(mod, "ffxDestroyContext"));
    configure = reinterpret_cast<ConfigureFn>(GetProcAddress(mod, "ffxConfigure"));
    query = reinterpret_cast<QueryFn>(GetProcAddress(mod, "ffxQuery"));
    dispatch = reinterpret_cast<DispatchFn>(GetProcAddress(mod, "ffxDispatch"));
    if (create && destroy && configure && query && dispatch) {
      log("loaded AMD original DLL (.orig): forwarding frame generation & swap chain to AMD FSR FG");
      return true;
    }
    mod = nullptr;
    return false;
  }
} g_amd;

bool is_fg_or_swap_chain_desc(const ffxApiHeader *desc) {
  for (const ffxApiHeader *h = desc; h; h = h->pNext) {
    if (h->type >= 0x20000) return true;
    if (h->type == kQueryGetVersions && reinterpret_cast<const QueryVersions *>(h)->createDescType >= 0x20000) return true;
  }
  return false;
}

} // namespace

extern "C" {

__declspec(dllexport) uint32_t ffxCreateContext(void **context, ffxApiHeader *desc, const ffxAllocationCallbacks *alloc) {
  if (!context) return RET_PARAMETER;
  if (is_fg_or_swap_chain_desc(desc) && g_amd.ok()) {
    void *amd_ctx = nullptr;
    uint32_t r = g_amd.create(&amd_ctx, desc, alloc);
    log("create (AMD .orig): type %#llx -> %u (ctx %p)", desc ? (unsigned long long)desc->type : 0ull, r, amd_ctx);
    if (r != RET_OK) return r;
    auto *c = new Context;
    c->kind = Kind::AmdProxy;
    c->amd_ctx = amd_ctx;
    *context = c;
    return RET_OK;
  }
  Context *c = nullptr;
  for (ffxApiHeader *h = desc; h; h = h->pNext) {
    if (h->type == kCreateFg) {
      auto *f = reinterpret_cast<CreateFg *>(h);
      c = new Context;
      c->kind = Kind::FrameGen;
      c->flags = f->flags;
      log("create: frame generation, flags %#x, display %ux%u, max render %ux%u, back buffer format %u", f->flags,
          f->displaySize.width, f->displaySize.height, f->maxRenderSize.width, f->maxRenderSize.height, f->backBufferFormat);
      g_backbuffer_ffx_format = f->backBufferFormat;
    } else if (h->type == kSwapWrap) {
      // Our swap chain does the frame generation itself: the game keeps presenting with its own.
      auto *w = reinterpret_cast<SwapWrap *>(h);
      c = new Context;
      c->kind = Kind::SwapChain;
      if (w->swapchain && *w->swapchain) (c->swapchain = *w->swapchain)->AddRef();
      if ((c->queue = w->gameQueue)) c->queue->AddRef();
      log("create: frame generation swap chain (wrap %p)", w->swapchain ? (void *)*w->swapchain : nullptr);
    } else if (h->type == kSwapNew) {
      auto *n = reinterpret_cast<SwapNew *>(h);
      IDXGISwapChain *sc = nullptr;
      if (!n->dxgiFactory || !n->swapchain || FAILED(n->dxgiFactory->CreateSwapChain(n->gameQueue, n->desc, &sc))) return RET_ERROR;
      HRESULT hr = sc->QueryInterface(__uuidof(IDXGISwapChain4), (void **)n->swapchain);
      sc->Release();
      if (FAILED(hr)) return RET_ERROR;
      c = new Context;
      c->kind = Kind::SwapChain;
      (c->swapchain = *n->swapchain)->AddRef();
      if ((c->queue = n->gameQueue)) c->queue->AddRef();
      log("create: frame generation swap chain (new)");
    } else if (h->type == kSwapForHwnd) {
      auto *n = reinterpret_cast<SwapForHwnd *>(h);
      IDXGIFactory2 *f2 = nullptr;
      if (!n->dxgiFactory || !n->swapchain || FAILED(n->dxgiFactory->QueryInterface(__uuidof(IDXGIFactory2), (void **)&f2))) return RET_ERROR;
      IDXGISwapChain1 *sc = nullptr;
      HRESULT hr = f2->CreateSwapChainForHwnd(n->gameQueue, n->hwnd, n->desc, n->fullscreenDesc, nullptr, &sc);
      f2->Release();
      if (FAILED(hr)) return RET_ERROR;
      hr = sc->QueryInterface(__uuidof(IDXGISwapChain4), (void **)n->swapchain);
      sc->Release();
      if (FAILED(hr)) return RET_ERROR;
      c = new Context;
      c->kind = Kind::SwapChain;
      (c->swapchain = *n->swapchain)->AddRef();
      if ((c->queue = n->gameQueue)) c->queue->AddRef();
      log("create: frame generation swap chain (for HWND)");
    } else if (h->type == kCreateUpscale) {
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
    for (ffxApiHeader *h = desc; h; h = h->pNext) log("create: unhandled desc type %#llx", (unsigned long long)h->type);
    log("create: no upscale description in the chain (type %#llx)", desc ? (unsigned long long)desc->type : 0ull);
    return RET_UNKNOWN_DESCTYPE;
  }
  if (c->kind == Kind::SwapChain) g_swapctx = c;
  *context = c;
  return RET_OK;
}

__declspec(dllexport) uint32_t ffxDestroyContext(void **context, const ffxAllocationCallbacks *alloc) {
  Context *c = ctx_of(context);
  if (!c) return RET_PARAMETER;
  if (c->kind == Kind::AmdProxy) {
    uint32_t r = g_amd.ok() ? g_amd.destroy(&c->amd_ctx, alloc) : RET_OK;
    delete c;
    *context = nullptr;
    return r;
  }
  if (c->kind == Kind::SwapChain) log("destroy: frame generation swap chain");
  if (c == g_swapctx) g_swapctx = nullptr;
  if (c->list_open) run_interp_list(c);
  if (c->fence && c->fence_next > 1 && c->fence->GetCompletedValue() < c->fence_next - 1)
    c->fence->SetEventOnCompletion(c->fence_next - 1, nullptr);
  if (c->list) c->list->Release();
  if (c->interp_tex) c->interp_tex->Release();
  for (auto *a : c->allocs) if (a) a->Release();
  if (c->fence) c->fence->Release();
  if (c->queue) c->queue->Release();
  if (c->swapchain) c->swapchain->Release();
  delete c;
  *context = nullptr;
  return RET_OK;
}

__declspec(dllexport) uint32_t ffxConfigure(void **context, const ffxApiHeader *desc) {
  if (Context *c = ctx_of(context); c && c->kind == Kind::AmdProxy)
    return g_amd.ok() ? g_amd.configure(&c->amd_ctx, desc) : RET_ERROR;
  for (const ffxApiHeader *h = desc; h; h = h->pNext) {
    if (h->type == kConfigureFg) {
      auto *f = reinterpret_cast<const ConfigureFg *>(h);
      auto *hl = static_cast<ID3D12Resource *>(f->HUDLessColor.resource);
      if (f->frameGenerationEnabled != g_fg_enabled || (hl != nullptr) != (g_fg_hudless != nullptr))
        log("configure: frame generation %s (hudless %p)", f->frameGenerationEnabled ? "on (MetalFX/ANR)" : "off", (void *)hl);
      g_fg_enabled = f->frameGenerationEnabled;
      g_fg_hudless = f->frameGenerationEnabled ? hl : nullptr;
    }
  }
  return RET_OK;
}

__declspec(dllexport) uint32_t ffxQuery(void **context, ffxApiHeader *desc) {
  Context *c = ctx_of(context);
  if (c && c->kind == Kind::AmdProxy) return g_amd.ok() ? g_amd.query(&c->amd_ctx, desc) : RET_ERROR;
  if (!c && is_fg_or_swap_chain_desc(desc) && g_amd.ok()) return g_amd.query(nullptr, desc);
  uint32_t r = RET_OK;
  for (ffxApiHeader *h = desc; h; h = h->pNext) {
    uint32_t e = query_one(c, h);
    if (e != RET_OK) r = e;
    // Each kind of query once, to see what a game asks before it offers frame generation
    static uint64_t seen[32];
    uint64_t key = h->type == kQueryGetVersions ? h->type << 32 ^ reinterpret_cast<QueryVersions *>(h)->createDescType : h->type;
    bool first = true;
    for (auto &k : seen)
      if (k == key) { first = false; break; } else if (!k) { k = key; break; }
    if (first)
      log(h->type == kQueryGetVersions ? "query: type %#llx for create type %#llx on %s context -> %u" : "query: type %#llx%.0llu on %s context -> %u",
          (unsigned long long)h->type, h->type == kQueryGetVersions ? (unsigned long long)reinterpret_cast<QueryVersions *>(h)->createDescType : 0ull,
          !c ? "no" : c->kind == Kind::FrameGen ? "frame generation" : c->kind == Kind::SwapChain ? "swap chain" : "upscale", e);
  }
  return r;
}

__declspec(dllexport) uint32_t ffxDispatch(void **context, const ffxApiHeader *desc) {
  Context *c = ctx_of(context);
  if (!c || !desc) return RET_PARAMETER;
  if (c->kind == Kind::AmdProxy) return g_amd.ok() ? g_amd.dispatch(&c->amd_ctx, desc) : RET_ERROR;
  switch (desc->type) {
  case kDispatchUpscale: return dispatch_upscale(c, reinterpret_cast<const DispatchUpscale *>(desc));
  case kDispatchReactiveMask: {
    auto *rm = reinterpret_cast<const DispatchReactiveMask *>(desc);
    auto *list = static_cast<ID3D12GraphicsCommandList *>(rm->commandList);
    if (!list || !rm->colorOpaqueOnly.resource || !rm->colorPreUpscale.resource || !rm->outReactive.resource) return RET_OK;
    d3dmtl_metalfx_reactive_params rp = {};
    rp.version = D3DMTL_METALFX_VERSION;
    rp.flags = rm->flags;
    rp.opaque = static_cast<ID3D12Resource *>(rm->colorOpaqueOnly.resource);
    rp.pre_upscale = static_cast<ID3D12Resource *>(rm->colorPreUpscale.resource);
    rp.out_reactive = static_cast<ID3D12Resource *>(rm->outReactive.resource);
    rp.render_w = rm->renderSize.width;
    rp.render_h = rm->renderSize.height;
    rp.scale = rm->scale;
    rp.cutoff = rm->cutoffThreshold;
    rp.binary_value = rm->binaryValue;
    static const GUID kReactiveGuid = D3DMTL_METALFX_REACTIVE_GUID_INIT;
    list->SetPrivateData(kReactiveGuid, sizeof(rp), &rp);
    return RET_OK;
  }
  case kDispatchFgPrepare: case kDispatchFgPrepareV2: return dispatch_fg_prepare(c, reinterpret_cast<const PrepareFg *>(desc));
  case kDispatchFg: { // generation happens at present, in d3d12mtl's swap chain; run the list it came in
    auto *d = reinterpret_cast<const DispatchFg *>(desc);
    if (g_swapctx && g_swapctx->list_open && d->commandList == g_swapctx->list) run_interp_list(g_swapctx);
    return RET_OK;
  }
  case kSwapWaitPresents: return RET_OK;
  default:
    log("dispatch: unknown desc type %#llx", (unsigned long long)desc->type);
    return RET_UNKNOWN_DESCTYPE;
  }
}

} // extern "C"

BOOL WINAPI DllMain(HINSTANCE h, DWORD reason, LPVOID) {
  if (reason == DLL_PROCESS_ATTACH) g_self = h;
  return TRUE;
}
