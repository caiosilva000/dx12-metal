// M4 DLSS -> MetalFX (x86-64 Windows build only): our NGX core (src/ngx_metalfx, nvngx.dll next to
// this program) and the signature filter of our dxgi.dll (src/dxgi/ngx_trust.hpp).
//  1. WinVerifyTrust looked up with GetProcAddress accepts our nvngx.dll and still rejects another
//     unsigned file (this program).
//  2. Capability parameters: DLSS available, through the C accessors, the MSVC-ordered vtable a game
//     calls, and the old two-byte parameter codes ("#\x01").
//  3. The optimal-settings callback gives the DLSS render scale (Quality: 2/3).
//  4. CreateFeature + EvaluateFeature on 64x64 -> 128x128 textures: MetalFX writes the output (a flat
//     colour comes out as that colour), with output-resolution motion vectors as Unreal sends them.
#include "test_common.hpp"

#include <dxgi1_6.h>
#include <wintrust.h>

#include <cmath>
#include <cstdlib>
#include <cwchar>

typedef unsigned int NgxResult;
constexpr NgxResult kNgxOk = 1;
struct NgxHandle { unsigned int Id; };
typedef NgxResult(__cdecl *PFN_InitProjectId)(const char *, int, const char *, const wchar_t *, ID3D12Device *, int, const void *);
typedef NgxResult(__cdecl *PFN_GetParams)(void **);
typedef NgxResult(__cdecl *PFN_DestroyParams)(void *);
typedef NgxResult(__cdecl *PFN_Create)(ID3D12GraphicsCommandList *, int, void *, NgxHandle **);
typedef NgxResult(__cdecl *PFN_Evaluate)(ID3D12GraphicsCommandList *, const NgxHandle *, void *, void *);
typedef NgxResult(__cdecl *PFN_Release)(NgxHandle *);
typedef void(__cdecl *PFN_SetUI)(void *, const char *, unsigned);
typedef void(__cdecl *PFN_SetI)(void *, const char *, int);
typedef void(__cdecl *PFN_SetF)(void *, const char *, float);
typedef void(__cdecl *PFN_SetRes)(void *, const char *, ID3D12Resource *);
typedef NgxResult(__cdecl *PFN_GetI)(void *, const char *, int *);
typedef NgxResult(__cdecl *PFN_GetUI)(void *, const char *, unsigned *);
typedef NgxResult(__cdecl *PFN_GetPtr)(void *, const char *, void **);
typedef NgxResult(__cdecl *PFN_Callback)(void *);

// The game's view of NVSDK_NGX_Parameter: MSVC reverses each overload group, so Get(int*) is slot 11
// (Get: void*, D3D12, D3D11, int, uint, double, float, ull = slots 8..15).
typedef NgxResult (*PFN_VGetI)(void *self, const char *, int *);
static NgxResult vtable_get_i(void *params, const char *name, int *out) {
  void **vtbl = *(void ***)params;
  return ((PFN_VGetI)vtbl[11])(params, name, out);
}

int main() {
  _putenv("D3D12MTL_DLSSG=1"); // DLSS frame generation is experimental (opt-in); the NGX core reads the CRT environment
  // 1. The signature filter (dxgi.dll installs it when the program loads it or makes a factory).
  IDXGIFactory1 *factory = nullptr;
  HR(CreateDXGIFactory1(__uuidof(IDXGIFactory1), (void **)&factory));
  wchar_t self[MAX_PATH], dir[MAX_PATH], ngx_path[MAX_PATH];
  GetModuleFileNameW(nullptr, self, MAX_PATH);
  wcscpy(dir, self);
  *wcsrchr(dir, L'\\') = 0;
  swprintf(ngx_path, MAX_PATH, L"%ls\\nvngx.dll", dir);
  auto wvt = (LONG(WINAPI *)(HWND, GUID *, LPVOID))(void *)GetProcAddress(LoadLibraryW(L"wintrust.dll"), "WinVerifyTrust");
  CHECK(wvt != nullptr, "WinVerifyTrust found");
  if (wvt) {
    GUID action = {0xaac56b, 0xcd44, 0x11d0, {0x8c, 0xc2, 0x0, 0xc0, 0x4f, 0xc2, 0x95, 0xee}}; // WINTRUST_ACTION_GENERIC_VERIFY_V2
    auto verify = [&](const wchar_t *path) {
      WINTRUST_FILE_INFO fi = {sizeof(fi), path, nullptr, nullptr};
      WINTRUST_DATA wd = {};
      wd.cbStruct = sizeof(wd);
      wd.dwUIChoice = WTD_UI_NONE;
      wd.fdwRevocationChecks = WTD_REVOKE_NONE;
      wd.dwUnionChoice = WTD_CHOICE_FILE;
      wd.pFile = &fi;
      wd.dwStateAction = WTD_STATEACTION_VERIFY;
      LONG r = wvt(nullptr, &action, &wd);
      wd.dwStateAction = WTD_STATEACTION_CLOSE;
      wvt(nullptr, &action, &wd);
      return r;
    };
    LONG ours = verify(ngx_path), other = verify(self);
    CHECK(ours == 0, "our NGX core passes the signature check (%#lx)", (unsigned long)ours);
    CHECK(other != 0, "another unsigned file still fails it (%#lx)", (unsigned long)other);
  }

  // 2. The NGX core.
  HMODULE ngx = LoadLibraryW(ngx_path);
  CHECK(ngx != nullptr, "nvngx.dll loads");
  if (!ngx) return finish("m4_ngx");
#define NGX(type, name) auto name = (type)(void *)GetProcAddress(ngx, "NVSDK_NGX_" #name)
  NGX(PFN_InitProjectId, D3D12_Init_ProjectID);
  NGX(PFN_GetParams, D3D12_GetCapabilityParameters);
  NGX(PFN_GetParams, D3D12_AllocateParameters);
  NGX(PFN_DestroyParams, D3D12_DestroyParameters);
  NGX(PFN_Create, D3D12_CreateFeature);
  NGX(PFN_Evaluate, D3D12_EvaluateFeature);
  NGX(PFN_Release, D3D12_ReleaseFeature);
  NGX(PFN_SetUI, Parameter_SetUI);
  NGX(PFN_SetI, Parameter_SetI);
  NGX(PFN_SetF, Parameter_SetF);
  NGX(PFN_SetRes, Parameter_SetD3d12Resource);
  NGX(PFN_GetI, Parameter_GetI);
  NGX(PFN_GetUI, Parameter_GetUI);
  NGX(PFN_GetPtr, Parameter_GetVoidPointer);
#undef NGX
  CHECK(D3D12_Init_ProjectID && D3D12_GetCapabilityParameters && D3D12_CreateFeature && D3D12_EvaluateFeature &&
            Parameter_GetI && Parameter_GetVoidPointer,
        "NGX exports present");

  Gpu g;
  HR(g.init());
  CHECK(D3D12_Init_ProjectID("test", 1, "5.4", L".", g.dev, 0x15, nullptr) == kNgxOk, "init");
  void *caps = nullptr;
  CHECK(D3D12_GetCapabilityParameters(&caps) == kNgxOk && caps, "capability parameters");
  int avail = -1, avail_v = -1, avail_short = -1;
  Parameter_GetI(caps, "SuperSampling.Available", &avail);
  vtable_get_i(caps, "SuperSampling.Available", &avail_v);
  Parameter_GetI(caps, "#\x01", &avail_short);
  CHECK(avail == 1 && avail_v == 1 && avail_short == 1, "DLSS available (C %d, vtable %d, short code %d)", avail, avail_v,
        avail_short);
  int needs_driver = -1;
  vtable_get_i(caps, "SuperSampling.NeedsUpdatedDriver", &needs_driver);
  CHECK(needs_driver == 0, "no driver update needed (%d)", needs_driver);

  // 3. Optimal settings: 1728x1117 at Quality (2) -> 1152x745.
  void *cb = nullptr;
  Parameter_GetVoidPointer(caps, "DLSSOptimalSettingsCallback", &cb);
  CHECK(cb != nullptr, "optimal settings callback");
  if (cb) {
    Parameter_SetUI(caps, "Width", 1728);
    Parameter_SetUI(caps, "Height", 1117);
    Parameter_SetI(caps, "PerfQualityValue", 2);
    CHECK(((PFN_Callback)cb)(caps) == kNgxOk, "callback runs");
    unsigned w = 0, h = 0;
    Parameter_GetUI(caps, "OutWidth", &w);
    Parameter_GetUI(caps, "OutHeight", &h);
    CHECK(w == 1152 && h == 745, "Quality render size %ux%u (1152x745)", w, h);
  }

  // 4. A feature, evaluated on real textures.
  const UINT IW = 64, IH = 64, OW = 128, OH = 128;
  D3D12_HEAP_PROPERTIES def = {D3D12_HEAP_TYPE_DEFAULT};
  auto tex = [&](UINT w, UINT h, DXGI_FORMAT f, D3D12_RESOURCE_FLAGS flags, D3D12_RESOURCE_STATES st) -> ID3D12Resource * {
    D3D12_RESOURCE_DESC d = {D3D12_RESOURCE_DIMENSION_TEXTURE2D, 0, w, h, 1, 1, f, {1, 0}, D3D12_TEXTURE_LAYOUT_UNKNOWN, flags};
    ID3D12Resource *r = nullptr;
    g.dev->CreateCommittedResource(&def, D3D12_HEAP_FLAG_NONE, &d, st, nullptr, __uuidof(ID3D12Resource), (void **)&r);
    return r;
  };
  ID3D12Resource *color = tex(IW, IH, DXGI_FORMAT_R16G16B16A16_FLOAT, D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET, D3D12_RESOURCE_STATE_RENDER_TARGET);
  ID3D12Resource *depth = tex(IW, IH, DXGI_FORMAT_D32_FLOAT, D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL, D3D12_RESOURCE_STATE_DEPTH_WRITE);
  ID3D12Resource *motion = tex(OW, OH, DXGI_FORMAT_R16G16_FLOAT, D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET, D3D12_RESOURCE_STATE_RENDER_TARGET);
  ID3D12Resource *output = tex(OW, OH, DXGI_FORMAT_R16G16B16A16_FLOAT, D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_UNORDERED_ACCESS);

  D3D12_DESCRIPTOR_HEAP_DESC rh = {D3D12_DESCRIPTOR_HEAP_TYPE_RTV, 2};
  D3D12_DESCRIPTOR_HEAP_DESC dh = {D3D12_DESCRIPTOR_HEAP_TYPE_DSV, 1};
  ID3D12DescriptorHeap *rheap = nullptr, *dheap = nullptr;
  HR(g.dev->CreateDescriptorHeap(&rh, __uuidof(ID3D12DescriptorHeap), (void **)&rheap));
  HR(g.dev->CreateDescriptorHeap(&dh, __uuidof(ID3D12DescriptorHeap), (void **)&dheap));
  D3D12_CPU_DESCRIPTOR_HANDLE rtv_color = cpu_start(rheap), rtv_motion = rtv_color, dsv = cpu_start(dheap);
  rtv_motion.ptr += g.dev->GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_RTV);
  g.dev->CreateRenderTargetView(color, nullptr, rtv_color);
  g.dev->CreateRenderTargetView(motion, nullptr, rtv_motion);
  g.dev->CreateDepthStencilView(depth, nullptr, dsv);

  void *params = nullptr;
  CHECK(D3D12_AllocateParameters(&params) == kNgxOk && params, "parameters");
  Parameter_SetUI(params, "Width", IW);
  Parameter_SetUI(params, "Height", IH);
  Parameter_SetUI(params, "OutWidth", OW);
  Parameter_SetUI(params, "OutHeight", OH);
  Parameter_SetI(params, "PerfQualityValue", 0);
  Parameter_SetI(params, "DLSS.Feature.Create.Flags", (1 << 0) | (1 << 3) | (1 << 6)); // HDR, inverted depth, auto exposure
  NgxHandle *h = nullptr;
  g.begin();
  CHECK(D3D12_CreateFeature(g.list, 1, params, &h) == kNgxOk && h, "create DLSS feature");
  NgxHandle *hfg = nullptr;
  void *fgp = nullptr;
  CHECK(D3D12_AllocateParameters(&fgp) == kNgxOk && fgp, "frame generation parameters");
  CHECK(D3D12_CreateFeature(g.list, 11, fgp, &hfg) == kNgxOk && hfg, "DLSS frame generation is offered (MetalFX)");

  const float flat[4] = {0.25f, 0.5f, 0.75f, 1.0f}, zero[4] = {};
  float out_px[4] = {};
  ID3D12Resource *readback = nullptr;
  D3D12_PLACED_SUBRESOURCE_FOOTPRINT fp;
  UINT64 total = 0;
  {
    D3D12_RESOURCE_DESC od = {D3D12_RESOURCE_DIMENSION_TEXTURE2D, 0, OW, OH, 1, 1, DXGI_FORMAT_R16G16B16A16_FLOAT, {1, 0},
                              D3D12_TEXTURE_LAYOUT_UNKNOWN, D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS};
    g.dev->GetCopyableFootprints(&od, 0, 1, 0, &fp, nullptr, nullptr, &total);
    readback = make_buffer(g.dev, D3D12_HEAP_TYPE_READBACK, total, D3D12_RESOURCE_STATE_COPY_DEST);
  }
  for (int frame = 0; frame < 4 && h; frame++) {
    if (frame) g.begin();
    g.list->ClearRenderTargetView(rtv_color, flat, 0, nullptr);
    g.list->ClearRenderTargetView(rtv_motion, zero, 0, nullptr);
    g.list->ClearDepthStencilView(dsv, D3D12_CLEAR_FLAG_DEPTH, 0.0f, 0, 0, nullptr);
    Parameter_SetD3d12Resource(params, "Color", color);
    Parameter_SetD3d12Resource(params, "Depth", depth);
    Parameter_SetD3d12Resource(params, "MotionVectors", motion);
    Parameter_SetD3d12Resource(params, "Output", output);
    Parameter_SetF(params, "Jitter.Offset.X", frame & 1 ? 0.25f : -0.25f);
    Parameter_SetF(params, "Jitter.Offset.Y", frame & 2 ? 0.25f : -0.25f);
    Parameter_SetF(params, "MV.Scale.X", 1.0f);
    Parameter_SetF(params, "MV.Scale.Y", 1.0f);
    Parameter_SetI(params, "Reset", frame == 0);
    Parameter_SetUI(params, "DLSS.Render.Subrect.Dimensions.Width", IW);
    Parameter_SetUI(params, "DLSS.Render.Subrect.Dimensions.Height", IH);
    CHECK(D3D12_EvaluateFeature(g.list, h, params, nullptr) == kNgxOk, "evaluate frame %d", frame);
    if (frame == 3) {
      D3D12_RESOURCE_BARRIER b = transition(output, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE);
      g.list->ResourceBarrier(1, &b);
      D3D12_TEXTURE_COPY_LOCATION dst = {readback, D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, {}};
      dst.PlacedFootprint = fp;
      D3D12_TEXTURE_COPY_LOCATION src = {output, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}};
      g.list->CopyTextureRegion(&dst, 0, 0, 0, &src, nullptr);
    }
    g.submit_and_wait();
  }
  if (h) {
    uint16_t *m = nullptr;
    HR(readback->Map(0, nullptr, (void **)&m));
    // Centre pixel, half floats.
    const uint16_t *px = (const uint16_t *)((const uint8_t *)m + (OH / 2) * fp.Footprint.RowPitch) + (OW / 2) * 4;
    for (int c = 0; c < 4; c++) {
      uint16_t v = px[c];
      int e = (v >> 10) & 31, f = v & 1023;
      out_px[c] = e ? ldexpf(1.0f + f / 1024.0f, e - 15) : ldexpf(f / 1024.0f, -14);
    }
    readback->Unmap(0, nullptr);
    bool ok = true;
    for (int c = 0; c < 3; c++) ok = ok && fabsf(out_px[c] - flat[c]) < 0.08f;
    CHECK(ok, "MetalFX output %.3f %.3f %.3f (expected %.2f %.2f %.2f)", out_px[0], out_px[1], out_px[2], flat[0], flat[1], flat[2]);
    CHECK(D3D12_ReleaseFeature(h) == kNgxOk, "release");
  }

  // 5. DLSS frame generation as Streamline's sl.dlss_g drives it: the upscaled frame (flat colour)
  // is the back buffer and the UI-less frame; two evaluations. By default the frame is generated at
  // present (a frame generation prepare is recorded; both outputs are the real frame, Streamline's
  // own present is dropped), so the interpolated output must hold the flat colour.
  if (hfg) {
    ID3D12Resource *real = tex(OW, OH, DXGI_FORMAT_R16G16B16A16_FLOAT, D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_UNORDERED_ACCESS);
    ID3D12Resource *interp = tex(OW, OH, DXGI_FORMAT_R16G16B16A16_FLOAT, D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_UNORDERED_ACCESS);
    ID3D12Resource *mv = tex(IW, IH, DXGI_FORMAT_R16G16_FLOAT, D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET, D3D12_RESOURCE_STATE_RENDER_TARGET);
    for (int frame = 0; frame < 2; frame++) {
      g.begin();
      Parameter_SetD3d12Resource(fgp, "DLSSG.Backbuffer", output);
      Parameter_SetD3d12Resource(fgp, "DLSSG.HUDLess", output);
      Parameter_SetD3d12Resource(fgp, "DLSSG.Depth", depth);
      Parameter_SetD3d12Resource(fgp, "DLSSG.MVecs", mv);
      Parameter_SetD3d12Resource(fgp, "DLSSG.OutputReal", real);
      Parameter_SetD3d12Resource(fgp, "DLSSG.OutputInterpolated", interp);
      Parameter_SetUI(fgp, "DLSSG.DepthSubrectWidth", IW);
      Parameter_SetUI(fgp, "DLSSG.DepthSubrectHeight", IH);
      Parameter_SetF(fgp, "DLSSG.MvecScaleX", 1.0f);
      Parameter_SetF(fgp, "DLSSG.MvecScaleY", 1.0f);
      Parameter_SetI(fgp, "DLSSG.DepthInverted", 1);
      Parameter_SetF(fgp, "DLSSG.CameraNear", 0.1f);
      Parameter_SetF(fgp, "DLSSG.CameraFar", 1000.0f);
      Parameter_SetF(fgp, "DLSSG.CameraFOV", 1.0f);
      CHECK(D3D12_EvaluateFeature(g.list, hfg, fgp, nullptr) == kNgxOk, "frame generation evaluate %d", frame);
      if (frame == 1) {
        D3D12_RESOURCE_BARRIER b = transition(interp, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE);
        g.list->ResourceBarrier(1, &b);
        D3D12_TEXTURE_COPY_LOCATION dst = {readback, D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, {}};
        dst.PlacedFootprint = fp;
        D3D12_TEXTURE_COPY_LOCATION src = {interp, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}};
        g.list->CopyTextureRegion(&dst, 0, 0, 0, &src, nullptr);
      }
      g.submit_and_wait();
    }
    uint16_t *m = nullptr;
    HR(readback->Map(0, nullptr, (void **)&m));
    const uint16_t *px = (const uint16_t *)((const uint8_t *)m + (OH / 2) * fp.Footprint.RowPitch) + (OW / 2) * 4;
    float fg_px[4];
    for (int c = 0; c < 4; c++) {
      uint16_t v = px[c];
      int e = (v >> 10) & 31, f = v & 1023;
      fg_px[c] = e ? ldexpf(1.0f + f / 1024.0f, e - 15) : ldexpf(f / 1024.0f, -14);
    }
    readback->Unmap(0, nullptr);
    bool ok = true;
    for (int c = 0; c < 3; c++) ok = ok && fabsf(fg_px[c] - flat[c]) < 0.08f;
    CHECK(ok, "interpolated output %.3f %.3f %.3f (expected %.2f %.2f %.2f)", fg_px[0], fg_px[1], fg_px[2], flat[0], flat[1], flat[2]);
    CHECK(D3D12_ReleaseFeature(hfg) == kNgxOk, "release frame generation");
    mv->Release();
    interp->Release();
    real->Release();
  }
  if (fgp) D3D12_DestroyParameters(fgp);
  D3D12_DestroyParameters(params);
  D3D12_DestroyParameters(caps);
  readback->Release();
  output->Release();
  motion->Release();
  depth->Release();
  color->Release();
  rheap->Release();
  dheap->Release();
  g.release();
  factory->Release();
  return finish("m4_ngx");
}
