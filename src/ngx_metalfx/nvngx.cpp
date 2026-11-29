// nvngx.dll replacement: NVIDIA NGX's DLSS Super Resolution, done by MetalFX's temporal scaler through
// d3d12mtl (SPDX-License-Identifier: LGPL-2.1-or-later).
//
// Games built with the DLSS SDK link NVIDIA's small NGX loader statically. At NVSDK_NGX_D3D12_Init it
// loads the "NGX core" (nvngx.dll next to the game, or _nvngx.dll from the folder named in the registry
// value HKLM\SOFTWARE\NVIDIA Corporation\Global\NGXCore\FullPath) and then forwards every NVSDK_NGX_*
// call to the core's exports of the same name. This DLL is such a core. It reports DLSS Super Resolution
// as available, answers the optimal-settings callback with the usual DLSS render scales, and records each
// evaluate into the game's command list as a d3d12mtl MetalFX command (include/d3d12mtl_metalfx.h), the
// same path as our FFX upscaler (src/ffx_metalfx).
//
// The NGX interface below is written from the public DLSS SDK documentation and headers (names, values
// and calling conventions only). NVSDK_NGX_Parameter is a C++ interface compiled by the game with MSVC;
// MSVC lays out overloaded virtual functions in reverse declaration order, so the vtable is built by
// hand (see kParamVtbl) instead of relying on this compiler's C++ ABI.
#include <windows.h>
#include <d3d12.h>

#include <algorithm>
#include <cmath>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <mutex>
#include <string>

#include "d3d12mtl_abi.h"
// llvm-mingw's d3d12.h declares no __uuidof for these
__CRT_UUID_DECL(ID3D12Device, 0x189819f1, 0x1db6, 0x4b57, 0xbe, 0x54, 0x18, 0x21, 0x33, 0x9b, 0x85, 0xf7)
__CRT_UUID_DECL(ID3D12Resource, 0x696442be, 0xa72e, 0x4059, 0xbc, 0x79, 0x5b, 0x5c, 0x98, 0x04, 0x0f, 0xad)
#include "d3d12mtl_metalfx.h"

namespace {

// ---- NGX subset ----
typedef uint32_t Result;
constexpr Result kSuccess = 0x1, kFail = 0xBAD00000u, kFeatureNotSupported = kFail | 1, kFeatureNotFound = kFail | 4,
                 kInvalidParameter = kFail | 5;
enum : int { kFeatureSuperSampling = 1, kFeatureFrameGeneration = 11, kFeatureRayReconstruction = 13 };
enum : int { kPerfMaxPerf = 0, kPerfBalanced, kPerfMaxQuality, kPerfUltraPerformance, kPerfUltraQuality, kPerfDLAA };
enum : int {
  kFlagHDR = 1 << 0,
  kFlagMVLowRes = 1 << 1,
  kFlagMVJittered = 1 << 2,
  kFlagDepthInverted = 1 << 3,
  kFlagAutoExposure = 1 << 6,
};
enum : uint32_t { kSupportAdapterUnsupported = 4, kSupportNotImplemented = 16 };

struct Handle { unsigned int Id; };
struct FeatureRequirement { uint32_t FeatureSupported; unsigned int MinHWArchitecture; char MinOSVersion[255]; };
struct FeatureDiscoveryInfo { int SDKVersion; int FeatureID; /* identifier, path and feature info follow */ };

void log(const char *fmt, ...) {
  static int n;
  if (n++ > 20000) return;
  char b[512];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(b, sizeof(b), fmt, ap);
  va_end(ap);
  OutputDebugStringA(b);
  static FILE *f = [] {
    char path[1024] = "";
    if (const char *e = getenv("NGX_METALFX_LOG")) snprintf(path, sizeof(path), "%s", e);
    else if (const char *e = getenv("STEAMPLAY_LOG")) snprintf(path, sizeof(path), "%s%s.ngx", e[0] == '/' ? "Z:" : "", e);
    return path[0] ? fopen(path, "a") : nullptr;
  }();
  if (f) { fprintf(f, "ngx-metalfx: %s\n", b); fflush(f); }
  else fprintf(stderr, "ngx-metalfx: %s\n", b);
}

// ---- parameters: a typed key/value map; Get converts between the numeric types as NGX does ----
enum class Kind : uint8_t { ULL, F, D, UI, I, Ptr };
struct Value {
  Kind kind;
  union { unsigned long long ull; double d; long long i; void *p; };
};

// Older DLSS SDKs name some parameters with two-byte codes ("#" + index); they are the same values as
// the long names, so both spellings map to one key.
const char *canonical(const char *n) {
  if (!n || n[0] != '#' || !n[1] || n[2]) return n;
  switch ((unsigned char)n[1]) {
  case 0x01: return "SuperSampling.Available";
  case 0x03: return "ImageSuperResolution.Available";
  case 0x0f: return "Scale";
  case 0x10: return "Width";
  case 0x11: return "Height";
  case 0x12: return "OutWidth";
  case 0x13: return "OutHeight";
  case 0x14: return "Sharpness";
  case 0x1e: return "Color";
  case 0x22: return "Output";
  case 0x25: return "Reset";
  case 0x27: return "MotionVectors";
  case 0x2c: return "MV.Scale.X";
  case 0x2d: return "MV.Scale.Y";
  case 0x30: return "SizeInBytes";
  case 0x35: return "CreationNodeMask";
  case 0x36: return "VisibilityNodeMask";
  case 0x38: return "MV.Offset.X";
  case 0x39: return "MV.Offset.Y";
  case 0x3d: return "Depth";
  case 0x3e: return "DLSSOptimalSettingsCallback";
  case 0x3f: return "PerfQualityValue";
  case 0x40: return "RTXValue";
  case 0x41: return "DLSSMode";
  case 0x44: return "Snippet.OptLevel";
  case 0x45: return "Snippet.IsDevBranch";
  default: return n;
  }
}

struct Params;
extern void *const kParamVtbl[];

struct Params {
  void *const *vtbl = kParamVtbl;   // must stay the first member: the game calls through it
  std::mutex lock;
  std::map<std::string, Value> values;

  void set(const char *name, Value v) {
    name = canonical(name);
    if (!name) return;
    std::lock_guard<std::mutex> g(lock);
    values[name] = v;
  }
  bool get(const char *name, Value *out) {
    name = canonical(name);
    if (!name) return false;
    std::lock_guard<std::mutex> g(lock);
    auto it = values.find(name);
    if (it == values.end()) return false;
    *out = it->second;
    return true;
  }
  template <typename T> Result get_num(const char *name, T *out) {
    Value v;
    if (!out || !get(name, &v)) return kInvalidParameter;
    switch (v.kind) {
    case Kind::ULL: *out = (T)v.ull; break;
    case Kind::UI: *out = (T)(unsigned int)v.ull; break;
    case Kind::I: *out = (T)v.i; break;
    case Kind::F: case Kind::D: *out = (T)v.d; break;
    case Kind::Ptr: *out = (T)(uintptr_t)v.p; break;
    }
    return kSuccess;
  }
  Result get_ptr(const char *name, void **out) {
    Value v;
    if (!out || !get(name, &v)) return kInvalidParameter;
    *out = v.kind == Kind::Ptr ? v.p : (void *)(uintptr_t)v.ull;
    return kSuccess;
  }
  void set_ull(const char *n, unsigned long long x) { Value v{Kind::ULL, {}}; v.ull = x; set(n, v); }
  void set_ui(const char *n, unsigned int x) { Value v{Kind::UI, {}}; v.ull = x; set(n, v); }
  void set_i(const char *n, int x) { Value v{Kind::I, {}}; v.i = x; set(n, v); }
  void set_f(const char *n, float x) { Value v{Kind::F, {}}; v.d = x; set(n, v); }
  void set_d(const char *n, double x) { Value v{Kind::D, {}}; v.d = x; set(n, v); }
  void set_p(const char *n, void *x) { Value v{Kind::Ptr, {}}; v.p = x; set(n, v); }
  unsigned ui(const char *n, unsigned dflt = 0) { unsigned x = dflt; return get_num(n, &x) == kSuccess ? x : dflt; }
  int i(const char *n, int dflt = 0) { int x = dflt; return get_num(n, &x) == kSuccess ? x : dflt; }
  float f(const char *n, float dflt = 0) { float x = dflt; return get_num(n, &x) == kSuccess ? x : dflt; }
  void *p(const char *n) { void *x = nullptr; get_ptr(n, &x); return x; }
};

bool trace() { static const bool t = getenv("NGX_METALFX_TRACE") != nullptr; return t; }
void trace_get(const char *how, const char *n, Result r) {
  static int count;
  if (trace() && count++ < 400) log("trace: %s(%s) -> %#x", how, n ? canonical(n) : "?", r);
}
void trace_set(const char *how, const char *n, double v) {
  static int count;
  if (trace() && count++ < 400) log("trace: %s(%s, %g)", how, n ? canonical(n) : "?", v);
}

// The vtable entries: `this` first, as MSVC's x64 member calls pass it.
void p_set_ull(Params *t, const char *n, unsigned long long v) { trace_set("v.SetULL", n, (double)v); t->set_ull(n, v); }
void p_set_f(Params *t, const char *n, float v) { trace_set("v.SetF", n, v); t->set_f(n, v); }
void p_set_d(Params *t, const char *n, double v) { trace_set("v.SetD", n, v); t->set_d(n, v); }
void p_set_ui(Params *t, const char *n, unsigned int v) { trace_set("v.SetUI", n, v); t->set_ui(n, v); }
void p_set_i(Params *t, const char *n, int v) { trace_set("v.SetI", n, v); t->set_i(n, v); }
void p_set_ptr(Params *t, const char *n, void *v) { trace_set("v.SetPtr", n, (double)(uintptr_t)v); t->set_p(n, v); }
Result p_get_ull(Params *t, const char *n, unsigned long long *v) { Result r = t->get_num(n, v); trace_get("v.GetULL", n, r); return r; }
Result p_get_f(Params *t, const char *n, float *v) { Result r = t->get_num(n, v); trace_get("v.GetF", n, r); return r; }
Result p_get_d(Params *t, const char *n, double *v) { Result r = t->get_num(n, v); trace_get("v.GetD", n, r); return r; }
Result p_get_ui(Params *t, const char *n, unsigned int *v) { Result r = t->get_num(n, v); trace_get("v.GetUI", n, r); return r; }
Result p_get_i(Params *t, const char *n, int *v) { Result r = t->get_num(n, v); trace_get("v.GetI", n, r); return r; }
Result p_get_ptr(Params *t, const char *n, void **v) { Result r = t->get_ptr(n, v); trace_get("v.GetPTR", n, r); return r; }
void p_reset(Params *t) { std::lock_guard<std::mutex> g(t->lock); t->values.clear(); }

// Declared order: Set(ull, float, double, uint, int, ID3D11Resource*, ID3D12Resource*, void*),
// Get(the same eight, as pointers), Reset(). MSVC reverses each overload group.
void *const kParamVtbl[] = {
    (void *)p_set_ptr, (void *)p_set_ptr, (void *)p_set_ptr, (void *)p_set_i, (void *)p_set_ui, (void *)p_set_d,
    (void *)p_set_f,   (void *)p_set_ull,
    (void *)p_get_ptr, (void *)p_get_ptr, (void *)p_get_ptr, (void *)p_get_i, (void *)p_get_ui, (void *)p_get_d,
    (void *)p_get_f,   (void *)p_get_ull,
    (void *)p_reset,
};

// ---- DLSS behaviour ----
float scale_for(int quality) {
  switch (quality) {
  case kPerfMaxPerf: return 0.5f;
  case kPerfBalanced: return 0.58f;
  case kPerfMaxQuality: return 0.6667f;
  case kPerfUltraPerformance: return 0.3333f;
  case kPerfUltraQuality: return 0.77f;
  case kPerfDLAA: return 1.0f;
  default: return 0.6667f;
  }
}

Result __cdecl optimal_settings(Params *p) {
  if (!p) return kInvalidParameter;
  unsigned w = p->ui("Width"), h = p->ui("Height");
  int q = p->i("PerfQualityValue", kPerfMaxQuality);
  if (!w || !h) return kInvalidParameter;
  float s = scale_for(q);
  // D3D12MTL_DLSS_SCALE overrides the scale for every quality mode (e.g. 0.5).
  if (const char *e = getenv("D3D12MTL_DLSS_SCALE")) { float o = (float)atof(e); if (o > 0.2f && o <= 1.0f) s = o; }
  unsigned ow = (unsigned)lroundf(w * s), oh = (unsigned)lroundf(h * s);
  p->set_ui("OutWidth", ow);
  p->set_ui("OutHeight", oh);
  p->set_ui("DLSS.Get.Dynamic.Max.Render.Width", w);
  p->set_ui("DLSS.Get.Dynamic.Max.Render.Height", h);
  p->set_ui("DLSS.Get.Dynamic.Min.Render.Width", (unsigned)lroundf(w * 0.3333f));
  p->set_ui("DLSS.Get.Dynamic.Min.Render.Height", (unsigned)lroundf(h * 0.3333f));
  p->set_f("Sharpness", 0.0f);
  p->set_f("Scale", s);
  p->set_f("SuperSampling.ScaleFactor", s);
  p->set_ui("SizeInBytes", 0);
  static int logged;
  if (logged++ < 12) log("optimal settings: %ux%u quality %d -> render %ux%u", w, h, q, ow, oh);
  return kSuccess;
}

// DLSS frame generation (feature 11, through Streamline's sl.dlss_g) with MetalFX's frame
// interpolator: offered unless D3D12MTL_DLSSG=0 (the Steam tool's -dxm-no-dlssg); the player turns
// it on in the game. Streamline needs our NVAPI (src/nvapi) to get this far.
bool dlssg_explore() {
  static const bool on = [] { const char *e = getenv("D3D12MTL_DLSSG"); return !e || e[0] != '0'; }();
  return on;
}
void dump_params(const char *what, Params *p) {
  std::lock_guard<std::mutex> g(p->lock);
  log("%s: %zu parameters", what, p->values.size());
  for (auto &kv : p->values) {
    const Value &v = kv.second;
    switch (v.kind) {
    case Kind::Ptr: log("  %s = ptr %p", kv.first.c_str(), v.p); break;
    case Kind::F: case Kind::D: log("  %s = %g", kv.first.c_str(), v.d); break;
    default: log("  %s = %lld (%#llx)", kv.first.c_str(), v.i, v.ull); break;
    }
  }
}

Result __cdecl get_stats(Params *p) {
  if (p) p->set_ull("SizeInBytes", 0);
  return kSuccess;
}

void populate(Params *p) {
  p->set_i("SuperSampling.Available", 1);
  p->set_i("SuperSampling.NeedsUpdatedDriver", 0);
  p->set_ui("SuperSampling.MinDriverVersionMajor", 0);
  p->set_ui("SuperSampling.MinDriverVersionMinor", 0);
  p->set_i("SuperSampling.FeatureInitResult", (int)kSuccess);
  // Not provided: ray reconstruction, DLSS frame generation, image super resolution.
  p->set_i("SuperSamplingDenoising.Available", 0);
  p->set_i("SuperSamplingDenoising.FeatureInitResult", (int)kFeatureNotSupported);
  p->set_i("FrameGeneration.Available", dlssg_explore() ? 1 : 0);
  if (dlssg_explore()) {
    p->set_i("FrameGeneration.NeedsUpdatedDriver", 0);
    p->set_i("FrameGeneration.FeatureInitResult", (int)kSuccess);
    p->set_ui("FrameGeneration.MinDriverVersionMajor", 0);
    p->set_ui("FrameGeneration.MinDriverVersionMinor", 0);
  }
  p->set_i("FrameInterpolation.Available", 0);
  p->set_i("ImageSuperResolution.Available", 0);
  p->set_i("DeepDVC.Available", 0);
  p->set_i("Snippet.OptLevel", 0);
  p->set_i("Snippet.IsDevBranch", 0);
  p->set_p("DLSSOptimalSettingsCallback", (void *)optimal_settings);
  p->set_p("DLSSGetStatsCallback", (void *)get_stats);
}

struct Feature {
  unsigned w = 0, h = 0, out_w = 0, out_h = 0;
  int flags = 0, quality = 0;
  uint64_t evaluations = 0;
};
std::mutex &g_lock = *new std::mutex;   // immortal: games call in during exit
std::map<unsigned, Feature> &g_features = *new std::map<unsigned, Feature>;
unsigned g_next_id = 1;
Params *g_global_params;   // NVSDK_NGX_D3D12_GetParameters (the deprecated shared object)

const GUID kInterpGuid = D3DMTL_METALFX_INTERP_GUID_INIT, kFgGuid = D3DMTL_METALFX_FG_GUID_INIT;

bool is_d3d12mtl(ID3D12GraphicsCommandList *list) {
  static const GUID probe = D3DMTL_METALFX_PROBE_INIT;
  uint32_t one = 1;
  return list->SetPrivateData(probe, sizeof(one), &one) == (HRESULT)D3DMTL_METALFX_PROBE_OK;
}

Result init(const char *how, ID3D12Device *device) {
  log("init (%s): device %p; DLSS Super Resolution is MetalFX", how, (void *)device);
  return kSuccess;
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

// DLSS frame generation (Streamline's sl.dlss_g): it presents DLSSG.OutputInterpolated, then
// DLSSG.OutputReal. OutputReal is the back buffer (the game's frame with its UI). OutputInterpolated
// is made by MetalFX's frame interpolator from the previous and the current UI-less frames
// (DLSSG.HUDLess), depth and motion vectors, with the UI (DLSSG.UI, colour + alpha) laid over it.
// The previous UI-less frame is our own copy. Without HUDLess the back buffer is interpolated.
// D3D12MTL_DLSSG_COPY=1: the interpolated frame is a copy of the real one (no MetalFX).
ID3D12Resource *g_fg_prev;       // the previous frame's colour input
// The DLSS upscaler's inputs of the latest frame (evaluate): frame generation takes its depth and
// motion vectors, which carry the characters' own motion (Streamline's did not, in Expedition 33).
struct SrInputs {
  ID3D12Resource *depth, *motion;
  float mv_scale_x, mv_scale_y;
  unsigned render_w, render_h, out_w, out_h;
  bool display_res_mv;
  uint64_t serial;
};
SrInputs g_sr = {};
uint64_t g_sr_used = 0;
uint32_t g_fg_without_sr = 0; // frame generation evaluations in a row without a DLSS upscale
uint64_t g_fg_prev_frames;       // evaluations since g_fg_prev was made
LARGE_INTEGER g_fg_last;

void copy_whole(ID3D12GraphicsCommandList *list, ID3D12Resource *dst, ID3D12Resource *src) {
  const D3D12_RESOURCE_DESC sd = desc_of(src), dd = desc_of(dst);
  if (dd.Width == sd.Width && dd.Height == sd.Height && dd.Format == sd.Format) {
    list->CopyResource(dst, src);
    return;
  }
  D3D12_TEXTURE_COPY_LOCATION d = {dst, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}}, s = {src, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}};
  D3D12_BOX box = {0, 0, 0, (UINT)std::min<UINT64>(dd.Width, sd.Width), std::min(dd.Height, sd.Height), 1};
  list->CopyTextureRegion(&d, 0, 0, 0, &s, &box);
}

// Depth and motion vectors of the frame, copied when sl.dlss_g evaluates: the game (or Streamline)
// writes the next frame's into the same textures before our present-time interpolation runs, which
// made some generated frames use mismatched inputs. Two sets, used in turn.
ID3D12Resource *g_fg_copies[2][2]; // [set][0 depth, 1 motion]

ID3D12Resource *frame_copy(ID3D12GraphicsCommandList *list, ID3D12Resource *src, int set, int which) {
  ID3D12Resource *&dst = g_fg_copies[set][which];
  const D3D12_RESOURCE_DESC sd = desc_of(src);
  if (dst) {
    const D3D12_RESOURCE_DESC dd = desc_of(dst);
    if (dd.Width != sd.Width || dd.Height != sd.Height || dd.Format != sd.Format) {
      dst->Release();
      dst = nullptr;
    }
  }
  if (!dst) {
    ID3D12Device *dev = nullptr;
    if (FAILED(list->GetDevice(__uuidof(ID3D12Device), (void **)&dev))) return src;
    D3D12_RESOURCE_DESC d = sd;
    d.Alignment = 0;
    D3D12_HEAP_PROPERTIES hp = {D3D12_HEAP_TYPE_DEFAULT};
    HRESULT hr = dev->CreateCommittedResource(&hp, D3D12_HEAP_FLAG_NONE, &d, D3D12_RESOURCE_STATE_COMMON, nullptr,
                                              __uuidof(ID3D12Resource), (void **)&dst);
    dev->Release();
    log("frame generation: %s copy %d: %llux%u format %u (hr %#x)", which ? "motion" : "depth", set, (unsigned long long)sd.Width,
        sd.Height, (unsigned)sd.Format, (unsigned)hr);
    if (FAILED(hr)) { dst = nullptr; return src; }
  }
  list->CopyResource(dst, src);
  return dst;
}

// Streamline's motion vectors (times DLSSG.MvecScale) to MetalFX's pixels: they behave as clip-space
// deltas, so half the size per unit, x turned and y kept (y up). Chosen from generated frames of
// Expedition 33 while turning: (-0.5, +0.5) clean; (+0.5, -0.5) and (+1, -1) holes everywhere;
// (-1, +1) a white, see-through character; (-1, -1) and (+1, +1) smeared. D3D12MTL_DLSSG_MV_SX / _SY
// override the factors.
float mv_sx() { static const float v = getenv("D3D12MTL_DLSSG_MV_SX") ? (float)atof(getenv("D3D12MTL_DLSSG_MV_SX")) : -0.5f; return v; }
float mv_sy() { static const float v = getenv("D3D12MTL_DLSSG_MV_SY") ? (float)atof(getenv("D3D12MTL_DLSSG_MV_SY")) : 0.5f; return v; }

void mark_generated(ID3D12GraphicsCommandList *list, ID3D12Resource *interp, bool interpolated) {
  // D3D12MTL_DLSSG_MARK=1 (debugging): a 24x24 magenta square at the top left of generated frames
  // (R10G10B10A2 or 8-bit RGBA back buffers), to tell them apart in screenshots.
  static const bool mark = getenv("D3D12MTL_DLSSG_MARK") && getenv("D3D12MTL_DLSSG_MARK")[0] == '1';
  static ID3D12Resource *mark_buf;
  if (mark && interpolated) {
    if (!mark_buf) {
      ID3D12Device *dev = nullptr;
      if (SUCCEEDED(list->GetDevice(__uuidof(ID3D12Device), (void **)&dev))) {
        D3D12_HEAP_PROPERTIES hp = {D3D12_HEAP_TYPE_UPLOAD};
        D3D12_RESOURCE_DESC bd = {D3D12_RESOURCE_DIMENSION_BUFFER, 0, 256 * 24, 1, 1, 1, DXGI_FORMAT_UNKNOWN, {1, 0},
                                  D3D12_TEXTURE_LAYOUT_ROW_MAJOR, D3D12_RESOURCE_FLAG_NONE};
        if (SUCCEEDED(dev->CreateCommittedResource(&hp, D3D12_HEAP_FLAG_NONE, &bd, D3D12_RESOURCE_STATE_GENERIC_READ, nullptr,
                                                   __uuidof(ID3D12Resource), (void **)&mark_buf))) {
          uint32_t *m = nullptr;
          const DXGI_FORMAT f = desc_of(interp).Format;
          const uint32_t px = f == DXGI_FORMAT_R10G10B10A2_UNORM ? 0xC00003FFu | (1023u << 20) : 0xFFFF00FFu; // magenta
          if (SUCCEEDED(mark_buf->Map(0, nullptr, (void **)&m))) {
            for (int i = 0; i < 64 * 24; i++) m[i] = px;
            mark_buf->Unmap(0, nullptr);
          }
        }
        dev->Release();
      }
    }
    if (mark_buf) {
      D3D12_TEXTURE_COPY_LOCATION d = {interp, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}};
      D3D12_TEXTURE_COPY_LOCATION s = {mark_buf, D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, {}};
      s.PlacedFootprint.Footprint = {desc_of(interp).Format, 24, 24, 1, 256};
      list->CopyTextureRegion(&d, 0, 0, 0, &s, nullptr);
    }
  }
}

Result evaluate_fg(ID3D12GraphicsCommandList *list, Params *p, uint64_t n) {
  auto *bb = (ID3D12Resource *)p->p("DLSSG.Backbuffer");
  auto *real = (ID3D12Resource *)p->p("DLSSG.OutputReal");
  auto *interp = (ID3D12Resource *)p->p("DLSSG.OutputInterpolated");
  auto *hudless = (ID3D12Resource *)p->p("DLSSG.HUDLess");
  auto *ui = (ID3D12Resource *)p->p("DLSSG.UI");
  auto *depth = (ID3D12Resource *)p->p("DLSSG.Depth");
  auto *mvec = (ID3D12Resource *)p->p("DLSSG.MVecs");
  if (!bb || !real || !interp) {
    static int logged;
    if (logged++ < 5) log("frame generation: no back buffer or outputs (%p, %p, %p)", (void *)bb, (void *)real, (void *)interp);
    return kInvalidParameter;
  }
  // Experiments: D3D12MTL_DLSSG_BB=1 interpolates the back buffer (with its UI), D3D12MTL_DLSSG_NO_UI=1
  // leaves the UI overlay out.
  static const bool use_bb = getenv("D3D12MTL_DLSSG_BB") && getenv("D3D12MTL_DLSSG_BB")[0] == '1';
  static const bool no_ui = getenv("D3D12MTL_DLSSG_NO_UI") && getenv("D3D12MTL_DLSSG_NO_UI")[0] == '1';
  if (use_bb) hudless = nullptr;
  ID3D12Resource *color = hudless ? hudless : bb;
  if (!hudless || no_ui) ui = nullptr; // the back buffer already has it
  LARGE_INTEGER now, freq;
  QueryPerformanceCounter(&now);
  QueryPerformanceFrequency(&freq);
  const float dt_ms = g_fg_last.QuadPart ? (float)((now.QuadPart - g_fg_last.QuadPart) * 1000.0 / (double)freq.QuadPart) : 0.0f;
  g_fg_last = now;

  static const bool copy_only = [] { const char *e = getenv("D3D12MTL_DLSSG_COPY"); return e && e[0] == '1'; }();
  // The previous colour: our copy, made again when the colour input changes size or format.
  const D3D12_RESOURCE_DESC cd = desc_of(color);
  bool reset = p->i("DLSSG.Reset") != 0;
  if (g_fg_prev) {
    const D3D12_RESOURCE_DESC pd = desc_of(g_fg_prev);
    if (pd.Width != cd.Width || pd.Height != cd.Height || pd.Format != cd.Format) {
      g_fg_prev->Release();
      g_fg_prev = nullptr;
    }
  }
  if (!g_fg_prev) {
    ID3D12Device *dev = nullptr;
    if (SUCCEEDED(list->GetDevice(__uuidof(ID3D12Device), (void **)&dev))) {
      D3D12_RESOURCE_DESC d = cd;
      d.Flags = D3D12_RESOURCE_FLAG_NONE;
      d.Alignment = 0;
      d.MipLevels = 1;
      D3D12_HEAP_PROPERTIES hp = {D3D12_HEAP_TYPE_DEFAULT};
      HRESULT hr = dev->CreateCommittedResource(&hp, D3D12_HEAP_FLAG_NONE, &d, D3D12_RESOURCE_STATE_COMMON, nullptr,
                                                __uuidof(ID3D12Resource), (void **)&g_fg_prev);
      log("frame generation: previous-colour texture %llux%u format %u (hr %#x); colour from %s, UI %s", (unsigned long long)cd.Width,
          cd.Height, (unsigned)cd.Format, (unsigned)hr, hudless ? "DLSSG.HUDLess" : "the back buffer", ui ? "DLSSG.UI" : "none");
      dev->Release();
    }
    g_fg_prev_frames = 0;
    reset = true;
  }

  // Default: the frame is made at present, by the same MetalFX path as FSR frame generation
  // (present.mm), which gave clean frames in Expedition 33 where interpolating here did not. Both
  // outputs are the real frame; Streamline's present of OutputInterpolated is dropped
  // (D3DMTL_MFX_FG_SKIP_ONE) and the real one's present shows a generated frame, then the real one.
  // D3D12MTL_DLSSG_MODE=list interpolates here instead.
  static const bool in_list = getenv("D3D12MTL_DLSSG_MODE") && !strcmp(getenv("D3D12MTL_DLSSG_MODE"), "list");
  if (!in_list && !copy_only && depth && mvec) {
    copy_whole(list, real, bb); // (OutputInterpolated is copied only if the prepare is refused: its present is dropped)
    d3dmtl_metalfx_fg_params fp = {};
    fp.version = D3DMTL_METALFX_VERSION;
    fp.flags = D3DMTL_MFX_FG_ENABLED | D3DMTL_MFX_FG_SKIP_ONE | (reset ? D3DMTL_MFX_RESET : 0) |
               (p->i("DLSSG.DepthInverted") ? D3DMTL_MFX_DEPTH_REVERSED : 0);
    // D3D12MTL_DLSSG_NO_COPY=1 hands over Streamline's textures as they are.
    static const bool no_copy = getenv("D3D12MTL_DLSSG_NO_COPY") && getenv("D3D12MTL_DLSSG_NO_COPY")[0] == '1';
    fp.depth = depth; // copied below unless the DLSS upscaler's are used
    fp.motion = mvec;
    fp.render_w = p->ui("DLSSG.DepthSubrectWidth");
    fp.render_h = p->ui("DLSSG.DepthSubrectHeight");
    const D3D12_RESOURCE_DESC md = desc_of(mvec);
    const float mw = (float)(p->ui("DLSSG.MVecsSubrectWidth") ? p->ui("DLSSG.MVecsSubrectWidth") : (unsigned)md.Width);
    const float mh = (float)(p->ui("DLSSG.MVecsSubrectHeight") ? p->ui("DLSSG.MVecsSubrectHeight") : md.Height);
    fp.mv_scale_x = mv_sx() * p->f("DLSSG.MvecScaleX", 1.0f) * mw;
    fp.mv_scale_y = mv_sy() * p->f("DLSSG.MvecScaleY", 1.0f) * mh;
    static const float jscale = getenv("D3D12MTL_DLSSG_JITTER") ? (float)atof(getenv("D3D12MTL_DLSSG_JITTER")) : 0.0f;
    fp.jitter_x = jscale * p->f("DLSSG.JitterOffsetX");
    fp.jitter_y = jscale * p->f("DLSSG.JitterOffsetY");
    fp.frame_time_ms = dt_ms > 0 && dt_ms < 250 ? dt_ms : 0;
    // Unreal's FSR plugin hands the FSR path near = FLT_MAX, far = 1 (inverted infinite depth), and
    // that path is the clean one; the same here unless D3D12MTL_DLSSG_NEAR / _FAR are set.
    fp.near_plane = getenv("D3D12MTL_DLSSG_NEAR") ? (float)atof(getenv("D3D12MTL_DLSSG_NEAR")) : 3.402823466e38f;
    fp.far_plane = getenv("D3D12MTL_DLSSG_FAR") ? (float)atof(getenv("D3D12MTL_DLSSG_FAR")) : 1.0f;
    fp.fov_y = p->f("DLSSG.CameraFOV", 1.0f);
    // The DLSS upscaler's depth and motion of this frame when there was one (D3D12MTL_DLSSG_MV=sl:
    // Streamline's always). Its vectors are output-size pixels (x its MV scale), resampled to depth's
    // size by the back end; in depth's pixels they are x render / output.
    static const bool sl_mv = getenv("D3D12MTL_DLSSG_MV") && !strcmp(getenv("D3D12MTL_DLSSG_MV"), "sl");
    SrInputs sr;
    {
      std::lock_guard<std::mutex> g(g_lock);
      sr = g_sr;
    }
    if (!sl_mv && sr.depth && sr.motion && sr.serial != g_sr_used && sr.out_w && sr.out_h) {
      g_sr_used = sr.serial;
      g_fg_without_sr = 0;
      fp.depth = frame_copy(list, sr.depth, (int)(n & 1), 0);
      fp.motion = frame_copy(list, sr.motion, (int)(n & 1), 1);
      fp.render_w = sr.render_w;
      fp.render_h = sr.render_h;
      const float kx = sr.display_res_mv ? (float)sr.render_w / (float)sr.out_w : 1.0f;
      const float ky = sr.display_res_mv ? (float)sr.render_h / (float)sr.out_h : 1.0f;
      static const float ssign = getenv("D3D12MTL_DLSSG_SR_MV_SIGN") ? (float)atof(getenv("D3D12MTL_DLSSG_SR_MV_SIGN")) : 1.0f;
      fp.mv_scale_x = ssign * sr.mv_scale_x * kx;
      fp.mv_scale_y = ssign * sr.mv_scale_y * ky;
      if (sr.display_res_mv) fp.flags |= D3DMTL_MFX_FG_MOTION_RESAMPLE;
      if (n < 2 || n % 600 == 0) log("frame generation: the DLSS upscaler's depth and motion (render %ux%u, output %ux%u, mv scale %.3f %.3f)",
                                     sr.render_w, sr.render_h, sr.out_w, sr.out_h, fp.mv_scale_x, fp.mv_scale_y);
    } else if (!sl_mv && ++g_fg_without_sr > 2) {
      // No DLSS upscale for a few frames (TSR, or another upscaler): Streamline's vectors lack the
      // characters' own motion and the generated frames show the background through them. Only
      // real frames are shown (Streamline's generated present is still dropped); the HUD says
      // "Needs DLSS". D3D12MTL_DLSSG_MV=sl generates from Streamline's vectors anyway.
      fp.flags = (fp.flags & ~D3DMTL_MFX_FG_ENABLED) | D3DMTL_MFX_FG_BLOCKED;
      static int told;
      if (!told++) log("frame generation: no DLSS upscale in use, so no generated frames (choose DLSS as the upscaler)");
    } else if (!no_copy) {
      fp.depth = frame_copy(list, depth, (int)(n & 1), 0);
      fp.motion = frame_copy(list, mvec, (int)(n & 1), 1);
    }
    const bool ok = list->SetPrivateData(kFgGuid, sizeof(fp), &fp) == S_OK;
    if (!ok) copy_whole(list, interp, bb); // Streamline presents it then
    if (n < 2 || n % 600 == 0)
      log("frame generation (at present): prepare %s: render %ux%u, mv scale %.1f %.1f, dt %.1f ms, fov %.3f, reset %d", ok ? "ok" : "REFUSED",
          fp.render_w, fp.render_h, fp.mv_scale_x, fp.mv_scale_y, fp.frame_time_ms, fp.fov_y, reset);
    mark_generated(list, interp, ok); // D3D12MTL_DLSSG_MARK=1: shows whether Streamline's own frame is ever presented
    return kSuccess;
  }

  bool interpolated = false;
  if (!copy_only && g_fg_prev && depth && mvec && g_fg_prev_frames > 0) {
    d3dmtl_metalfx_interp_params ip = {};
    ip.version = D3DMTL_METALFX_VERSION;
    ip.flags = (reset ? D3DMTL_MFX_RESET : 0) | (p->i("DLSSG.DepthInverted") ? D3DMTL_MFX_DEPTH_REVERSED : 0);
    ip.prev_color = g_fg_prev;
    ip.color = color;
    ip.depth = depth;
    ip.motion = mvec;
    ip.ui = ui;
    ip.output = interp;
    ip.depth_w = p->ui("DLSSG.DepthSubrectWidth");
    ip.depth_h = p->ui("DLSSG.DepthSubrectHeight");
    const D3D12_RESOURCE_DESC md = desc_of(mvec);
    const float mw = (float)(p->ui("DLSSG.MVecsSubrectWidth") ? p->ui("DLSSG.MVecsSubrectWidth") : (unsigned)md.Width);
    const float mh = (float)(p->ui("DLSSG.MVecsSubrectHeight") ? p->ui("DLSSG.MVecsSubrectHeight") : md.Height);
    ip.mv_scale_x = mv_sx() * p->f("DLSSG.MvecScaleX", 1.0f) * mw;
    ip.mv_scale_y = mv_sy() * p->f("DLSSG.MvecScaleY", 1.0f) * mh;
    // The colour inputs are the upscaled frames (no jitter left in them): jitter 0 gave the cleanest
    // generated frames (0 / +1 / -1 compared). D3D12MTL_DLSSG_JITTER=<scale> passes Streamline's.
    static const float jscale = getenv("D3D12MTL_DLSSG_JITTER") ? (float)atof(getenv("D3D12MTL_DLSSG_JITTER")) : 0.0f;
    ip.jitter_x = jscale * p->f("DLSSG.JitterOffsetX");
    ip.jitter_y = jscale * p->f("DLSSG.JitterOffsetY");
    ip.delta_time_ms = dt_ms > 0 && dt_ms < 250 ? dt_ms : 0;
    ip.near_plane = getenv("D3D12MTL_DLSSG_NEAR") ? (float)atof(getenv("D3D12MTL_DLSSG_NEAR")) : p->f("DLSSG.CameraNear", 0.1f);
    ip.far_plane = getenv("D3D12MTL_DLSSG_FAR") ? (float)atof(getenv("D3D12MTL_DLSSG_FAR")) : p->f("DLSSG.CameraFar", 10000.0f);
    ip.fov_y = p->f("DLSSG.CameraFOV", 1.0f);
    ip.aspect = p->f("DLSSG.CameraAspectRatio");
    if (ip.depth_w == 0) { const D3D12_RESOURCE_DESC dd = desc_of(depth); ip.depth_w = (uint32_t)dd.Width; ip.depth_h = dd.Height; }
    interpolated = list->SetPrivateData(kInterpGuid, sizeof(ip), &ip) == S_OK;
    if (n < 2 || (n % 600 == 0))
      log("frame generation: interpolate %s: depth %ux%u, mv scale %.1f %.1f, jitter %.3f %.3f, dt %.1f ms, near %g far %g fov %.3f, reset %d",
          interpolated ? "ok" : "REFUSED", ip.depth_w, ip.depth_h, ip.mv_scale_x, ip.mv_scale_y, ip.jitter_x, ip.jitter_y, ip.delta_time_ms,
          ip.near_plane, ip.far_plane, ip.fov_y, reset);
  }
  if (!interpolated) copy_whole(list, interp, bb); // first frame, or no MetalFX: repeat the real frame
  mark_generated(list, interp, interpolated);
  copy_whole(list, real, bb);
  if (g_fg_prev) {
    list->CopyResource(g_fg_prev, color);
    g_fg_prev_frames++;
  }
  if (n == 0) log("frame generation: back buffer %llux%u format %u", (unsigned long long)desc_of(bb).Width, desc_of(bb).Height, (unsigned)desc_of(bb).Format);
  return kSuccess;
}

Result evaluate(ID3D12GraphicsCommandList *list, const Handle *h, Params *p) {
  if (!list || !h || !p) return kInvalidParameter;
  Feature f;
  {
    std::lock_guard<std::mutex> g(g_lock);
    auto it = g_features.find(h->Id);
    if (it == g_features.end()) return kFeatureNotFound;
    f = it->second;
    it->second.evaluations++;
  }
  if (f.flags == -11) { // DLSS frame generation
    if (f.evaluations < 3 || f.evaluations % 600 == 0) {
      char what[64];
      snprintf(what, sizeof(what), "evaluate: DLSS frame generation #%llu", (unsigned long long)f.evaluations);
      dump_params(what, p);
    }
    return evaluate_fg(list, p, f.evaluations);
  }
  static int checked = -1;
  if (checked < 0) {
    checked = is_d3d12mtl(list) ? 1 : 0;
    log("evaluate: %s", checked ? "d3d12mtl found, upscaling with MetalFX" : "not running on d3d12mtl: no upscale");
  }
  if (!checked) return kFail;

  d3dmtl_metalfx_params m = {};
  m.version = D3DMTL_METALFX_VERSION;
  m.color = static_cast<ID3D12Resource *>(p->p("Color"));
  m.output = static_cast<ID3D12Resource *>(p->p("Output"));
  m.depth = static_cast<ID3D12Resource *>(p->p("Depth"));
  m.motion = static_cast<ID3D12Resource *>(p->p("MotionVectors"));
  m.exposure = static_cast<ID3D12Resource *>(p->p("ExposureTexture"));
  m.reactive = nullptr;
  if (!m.color || !m.output || !m.depth || !m.motion) {
    log("evaluate: missing input (color %p output %p depth %p motion %p)", (void *)m.color, (void *)m.output,
        (void *)m.depth, (void *)m.motion);
    return kInvalidParameter;
  }
  m.render_w = p->ui("DLSS.Render.Subrect.Dimensions.Width", 0);
  m.render_h = p->ui("DLSS.Render.Subrect.Dimensions.Height", 0);
  if (!m.render_w || !m.render_h) { m.render_w = f.w; m.render_h = f.h; }
  m.out_w = f.out_w;
  m.out_h = f.out_h;
  m.jitter_x = p->f("Jitter.Offset.X");
  m.jitter_y = p->f("Jitter.Offset.Y");
  m.mv_scale_x = p->f("MV.Scale.X", 1.0f);
  m.mv_scale_y = p->f("MV.Scale.Y", 1.0f);
  if (m.mv_scale_x == 0.0f) m.mv_scale_x = 1.0f;
  if (m.mv_scale_y == 0.0f) m.mv_scale_y = 1.0f;
  // D3D12MTL_MFX_JITTER_SIGN / _MV_SIGN: conventions to try if the picture smears (as for FFX).
  static const float jsign = getenv("D3D12MTL_MFX_JITTER_SIGN") ? (float)atof(getenv("D3D12MTL_MFX_JITTER_SIGN")) : 1.0f;
  static const float msign = getenv("D3D12MTL_MFX_MV_SIGN") ? (float)atof(getenv("D3D12MTL_MFX_MV_SIGN")) : 1.0f;
  m.jitter_x *= jsign;
  m.jitter_y *= jsign;
  m.mv_scale_x *= msign;
  m.mv_scale_y *= msign;
  m.pre_exposure = p->f("DLSS.Pre.Exposure", 1.0f);
  if (m.pre_exposure == 0.0f) m.pre_exposure = 1.0f;
  m.flags = (p->i("Reset") ? D3DMTL_MFX_RESET : 0) | ((f.flags & kFlagDepthInverted) ? D3DMTL_MFX_DEPTH_REVERSED : 0) |
            ((f.flags & kFlagAutoExposure) || !m.exposure ? D3DMTL_MFX_AUTO_EXPOSURE : 0) |
            ((f.flags & kFlagMVLowRes) ? 0 : D3DMTL_MFX_DISPLAY_RES_MV) | ((f.flags & kFlagMVJittered) ? D3DMTL_MFX_JITTERED_MV : 0);
  if (f.evaluations == 0) {
    log("evaluate: render %ux%u -> %ux%u, jitter %.3f %.3f, mv scale %.1f %.1f, pre-exposure %.3f, flags %#x, "
        "color base %u,%u, exposure %p, reset %d",
        m.render_w, m.render_h, m.out_w, m.out_h, m.jitter_x, m.jitter_y, m.mv_scale_x, m.mv_scale_y, m.pre_exposure,
        f.flags, p->ui("DLSS.Input.Color.Subrect.Base.X"), p->ui("DLSS.Input.Color.Subrect.Base.Y"),
        (void *)m.exposure, p->i("Reset"));
  }
  {
    std::lock_guard<std::mutex> g(g_lock); // for frame generation (evaluate_fg)
    g_sr = {m.depth, m.motion, m.mv_scale_x, m.mv_scale_y, m.render_w, m.render_h, m.out_w, m.out_h,
            (m.flags & D3DMTL_MFX_DISPLAY_RES_MV) != 0, g_sr.serial + 1};
  }
  static const GUID record = D3DMTL_METALFX_GUID_INIT;
  return SUCCEEDED(list->SetPrivateData(record, sizeof(m), &m)) ? kSuccess : kFail;
}

} // namespace

#define NGX_EXPORT extern "C" __declspec(dllexport)

// ---- init / shutdown ----
NGX_EXPORT Result NVSDK_NGX_D3D12_Init(unsigned long long app_id, const wchar_t *path, ID3D12Device *device,
                                       const void *feature_info, int sdk_version) {
  return init("app id", device);
}
NGX_EXPORT Result NVSDK_NGX_D3D12_Init_Ext(unsigned long long app_id, const wchar_t *path, ID3D12Device *device,
                                           int sdk_version, const void *feature_info) {
  return init("app id, ext", device);
}
NGX_EXPORT Result NVSDK_NGX_D3D12_Init_ProjectID(const char *project_id, int engine_type, const char *engine_version,
                                                 const wchar_t *path, ID3D12Device *device, int sdk_version,
                                                 const void *feature_info) {
  log("init: project %s, engine type %d version %s", project_id ? project_id : "?", engine_type,
      engine_version ? engine_version : "?");
  return init("project id", device);
}
NGX_EXPORT Result NVSDK_NGX_D3D12_Init_with_ProjectID(const char *project_id, int engine_type, const char *engine_version,
                                                      const wchar_t *path, ID3D12Device *device, const void *params,
                                                      int sdk_version) {
  return init("with project id", device);
}
NGX_EXPORT Result NVSDK_NGX_D3D12_Shutdown(void) { log("shutdown"); return kSuccess; }
NGX_EXPORT Result NVSDK_NGX_D3D12_Shutdown1(ID3D12Device *device) { log("shutdown"); return kSuccess; }

// ---- parameter objects ----
NGX_EXPORT Result NVSDK_NGX_D3D12_GetParameters(Params **out) {
  if (!out) return kInvalidParameter;
  std::lock_guard<std::mutex> g(g_lock);
  if (!g_global_params) { g_global_params = new Params; populate(g_global_params); }
  *out = g_global_params;
  return kSuccess;
}
NGX_EXPORT Result NVSDK_NGX_D3D12_AllocateParameters(Params **out) {
  if (!out) return kInvalidParameter;
  *out = new Params;
  populate(*out);
  return kSuccess;
}
NGX_EXPORT Result NVSDK_NGX_D3D12_GetCapabilityParameters(Params **out) {
  if (!out) return kInvalidParameter;
  *out = new Params;
  populate(*out);
  static bool once;
  if (!once) { once = true; log("capability parameters: DLSS Super Resolution available"); }
  return kSuccess;
}
NGX_EXPORT Result NVSDK_NGX_D3D12_PopulateParameters_Impl(Params *p) {
  if (!p) return kInvalidParameter;
  populate(p);
  return kSuccess;
}
NGX_EXPORT Result NVSDK_NGX_D3D12_DestroyParameters(Params *p) {
  if (p && p != g_global_params) delete p;
  return kSuccess;
}

NGX_EXPORT Result NVSDK_NGX_D3D12_GetScratchBufferSize(int feature, const Params *p, size_t *out) {
  if (!out) return kInvalidParameter;
  *out = 0;
  return kSuccess;
}

NGX_EXPORT Result NVSDK_NGX_D3D12_GetFeatureRequirements(IUnknown *adapter, const FeatureDiscoveryInfo *info,
                                                         FeatureRequirement *out) {
  if (!info || !out) return kInvalidParameter;
  memset(out, 0, sizeof(*out));
  out->FeatureSupported = info->FeatureID == kFeatureSuperSampling || (info->FeatureID == kFeatureFrameGeneration && dlssg_explore())
                              ? 0 : kSupportAdapterUnsupported;
  out->MinHWArchitecture = 0;
  snprintf(out->MinOSVersion, sizeof(out->MinOSVersion), "10.0.0");
  log("feature requirements: feature %d -> %s", info->FeatureID, out->FeatureSupported ? "unsupported" : "supported");
  return kSuccess;
}

// ---- features ----
NGX_EXPORT Result NVSDK_NGX_D3D12_CreateFeature(ID3D12GraphicsCommandList *list, int feature, Params *p, Handle **out) {
  if (!p || !out) return kInvalidParameter;
  if (feature == kFeatureFrameGeneration && dlssg_explore()) {
    dump_params("create: DLSS frame generation", p);
    Feature f;
    f.flags = -11; // marks a frame generation feature
    unsigned id;
    {
      std::lock_guard<std::mutex> g(g_lock);
      id = g_next_id++;
      g_features[id] = f;
    }
    *out = new Handle{id};
    return kSuccess;
  }
  if (feature != kFeatureSuperSampling) {
    log("create: feature %d not provided", feature);
    return kFeatureNotSupported;
  }
  Feature f;
  f.w = p->ui("Width");
  f.h = p->ui("Height");
  f.out_w = p->ui("OutWidth");
  f.out_h = p->ui("OutHeight");
  f.flags = p->i("DLSS.Feature.Create.Flags");
  f.quality = p->i("PerfQualityValue");
  if (!f.w || !f.h || !f.out_w || !f.out_h) {
    log("create: bad sizes %ux%u -> %ux%u", f.w, f.h, f.out_w, f.out_h);
    return kInvalidParameter;
  }
  unsigned id;
  {
    std::lock_guard<std::mutex> g(g_lock);
    id = g_next_id++;
    g_features[id] = f;
  }
  *out = new Handle{id};
  log("create: DLSS #%u, render %ux%u -> %ux%u, quality %d, flags %#x (hdr %d, low-res mv %d, jittered mv %d, "
      "inverted depth %d, auto exposure %d)",
      id, f.w, f.h, f.out_w, f.out_h, f.quality, f.flags, !!(f.flags & kFlagHDR), !!(f.flags & kFlagMVLowRes),
      !!(f.flags & kFlagMVJittered), !!(f.flags & kFlagDepthInverted), !!(f.flags & kFlagAutoExposure));
  return kSuccess;
}

NGX_EXPORT Result NVSDK_NGX_D3D12_ReleaseFeature(Handle *h) {
  if (!h) return kInvalidParameter;
  {
    std::lock_guard<std::mutex> g(g_lock);
    auto it = g_features.find(h->Id);
    if (it != g_features.end() && it->second.flags == -11 && g_fg_prev) { // frame generation: its previous-colour copy
      g_fg_prev->Release();
      g_fg_prev = nullptr;
    }
    g_features.erase(h->Id);
  }
  log("release: DLSS #%u", h->Id);
  delete h;
  return kSuccess;
}

NGX_EXPORT Result NVSDK_NGX_D3D12_EvaluateFeature(ID3D12GraphicsCommandList *list, const Handle *h, Params *p,
                                                  void *progress) {
  return evaluate(list, h, p);
}
NGX_EXPORT Result NVSDK_NGX_D3D12_EvaluateFeature_C(ID3D12GraphicsCommandList *list, const Handle *h, Params *p,
                                                    void *progress) {
  return evaluate(list, h, p);
}

NGX_EXPORT Result NVSDK_NGX_UpdateFeature(const void *app_id, int feature) { return kSuccess; }

// ---- C accessors (the loader forwards NVSDK_NGX_Parameter_* here) ----
NGX_EXPORT void NVSDK_NGX_Parameter_SetULL(Params *p, const char *n, unsigned long long v) { if (p) p->set_ull(n, v); }
NGX_EXPORT void NVSDK_NGX_Parameter_SetF(Params *p, const char *n, float v) { if (p) p->set_f(n, v); }
NGX_EXPORT void NVSDK_NGX_Parameter_SetD(Params *p, const char *n, double v) { if (p) p->set_d(n, v); }
NGX_EXPORT void NVSDK_NGX_Parameter_SetUI(Params *p, const char *n, unsigned int v) { if (p) p->set_ui(n, v); }
NGX_EXPORT void NVSDK_NGX_Parameter_SetI(Params *p, const char *n, int v) { if (p) p->set_i(n, v); }
NGX_EXPORT void NVSDK_NGX_Parameter_SetD3d11Resource(Params *p, const char *n, void *v) { if (p) p->set_p(n, v); }
NGX_EXPORT void NVSDK_NGX_Parameter_SetD3d12Resource(Params *p, const char *n, void *v) { if (p) p->set_p(n, v); }
NGX_EXPORT void NVSDK_NGX_Parameter_SetVoidPointer(Params *p, const char *n, void *v) { if (p) p->set_p(n, v); }
NGX_EXPORT Result NVSDK_NGX_Parameter_GetULL(Params *p, const char *n, unsigned long long *v) { Result r = p ? p->get_num(n, v) : kInvalidParameter; trace_get("c.GetULL", n, r); return r; }
NGX_EXPORT Result NVSDK_NGX_Parameter_GetF(Params *p, const char *n, float *v) { Result r = p ? p->get_num(n, v) : kInvalidParameter; trace_get("c.GetF", n, r); return r; }
NGX_EXPORT Result NVSDK_NGX_Parameter_GetD(Params *p, const char *n, double *v) { Result r = p ? p->get_num(n, v) : kInvalidParameter; trace_get("c.GetD", n, r); return r; }
NGX_EXPORT Result NVSDK_NGX_Parameter_GetUI(Params *p, const char *n, unsigned int *v) { Result r = p ? p->get_num(n, v) : kInvalidParameter; trace_get("c.GetUI", n, r); return r; }
NGX_EXPORT Result NVSDK_NGX_Parameter_GetI(Params *p, const char *n, int *v) { Result r = p ? p->get_num(n, v) : kInvalidParameter; trace_get("c.GetI", n, r); return r; }
NGX_EXPORT Result NVSDK_NGX_Parameter_GetD3d11Resource(Params *p, const char *n, void **v) { Result r = p ? p->get_ptr(n, v) : kInvalidParameter; trace_get("c.GetD3d11Resource", n, r); return r; }
NGX_EXPORT Result NVSDK_NGX_Parameter_GetD3d12Resource(Params *p, const char *n, void **v) { Result r = p ? p->get_ptr(n, v) : kInvalidParameter; trace_get("c.GetD3d12Resource", n, r); return r; }
NGX_EXPORT Result NVSDK_NGX_Parameter_GetVoidPointer(Params *p, const char *n, void **v) { Result r = p ? p->get_ptr(n, v) : kInvalidParameter; trace_get("c.GetVoidPointer", n, r); return r; }

// Driver-side queries some loaders make; harmless answers.
NGX_EXPORT uint32_t NVSDK_NGX_GetAPIVersion(void) { return 0x15; }
NGX_EXPORT uint32_t NVSDK_NGX_GetSnippetVersion(void) { return 0x03070000; }
NGX_EXPORT uint32_t NVSDK_NGX_GetGPUArchitecture(void) { return 0x190; }   // Ada

BOOL WINAPI DllMain(HINSTANCE, DWORD reason, LPVOID) {
  if (reason == DLL_PROCESS_ATTACH) log("loaded");
  return TRUE;
}
