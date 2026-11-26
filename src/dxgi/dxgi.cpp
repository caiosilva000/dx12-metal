// d3d12mtl — minimal dxgi.dll for D3D12 on Metal 4 (Wine build). SPDX-License-Identifier: LGPL-2.1-or-later
//
// One factory and one adapter (the Mac's GPU). Swap chains for D3D12 command queues are made by
// d3d12.dll (d3d12mtl_create_swapchain); adapter facts come from d3d12.dll too, so this DLL has
// no unix library of its own.
//
// Not yet: outputs (IDXGIOutput: monitors and display modes), D3D10/11 devices (this dxgi
// replaces Wine's, so Wine's d3d11 does not work in a Wine install that has it).
#include "dxgi_common.hpp"

#include <cwchar>

namespace d3d12mtl {
// The front-end headers reference these; dxgi.dll never crosses to the unix side itself.
std::atomic<uint64_t> g_backend_calls{0};
uint32_t wine_unix_call(uint32_t, void *) { return D3DMTL_E_FAIL; }

namespace {

HMODULE d3d12_module() {
  static HMODULE m = LoadLibraryW(L"d3d12.dll");
  return m;
}

template <class F> F d3d12_proc(const char *name) {
  HMODULE m = d3d12_module();
  return m ? reinterpret_cast<F>(reinterpret_cast<void *>(GetProcAddress(m, name))) : nullptr;
}

constexpr LUID kAdapterLuid = {0x4d544c34, 0}; // "MTL4", the same LUID d3d12.dll's device reports

class Adapter final
    : public ComObject<DxgiObjectBase<Stub_IDXGIAdapter4<IDXGIAdapter4>>, IDXGIAdapter4, IDXGIAdapter3, IDXGIAdapter2,
                       IDXGIAdapter1, IDXGIAdapter, IDXGIObject> {
public:
  HRESULT init() {
    auto info = d3d12_proc<PFN_d3d12mtl_adapter_info>("d3d12mtl_adapter_info");
    if (!info || FAILED(info(&info_))) {
      D3D12MTL_ERR("dxgi: d3d12mtl's d3d12.dll is not available");
      return DXGI_ERROR_NOT_FOUND;
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE GetDesc3(DXGI_ADAPTER_DESC3 *d) override {
    if (!d) return E_INVALIDARG;
    memset(d, 0, sizeof(*d));
    MultiByteToWideChar(CP_UTF8, 0, info_.name, -1, d->Description, (int)(sizeof(d->Description) / sizeof(WCHAR)));
    d->VendorId = 0x106b; // Apple
    // Unified memory: report the GPU working set as dedicated memory (games size budgets by it).
    d->DedicatedVideoMemory = info_.recommended_working_set;
    d->SharedSystemMemory = info_.recommended_working_set;
    d->AdapterLuid = kAdapterLuid;
    d->Flags = DXGI_ADAPTER_FLAG3_NONE;
    d->GraphicsPreemptionGranularity = DXGI_GRAPHICS_PREEMPTION_DMA_BUFFER_BOUNDARY;
    d->ComputePreemptionGranularity = DXGI_COMPUTE_PREEMPTION_DMA_BUFFER_BOUNDARY;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE GetDesc2(DXGI_ADAPTER_DESC2 *d) override {
    if (!d) return E_INVALIDARG;
    DXGI_ADAPTER_DESC3 d3;
    GetDesc3(&d3);
    memset(d, 0, sizeof(*d));
    memcpy(d->Description, d3.Description, sizeof(d->Description));
    d->VendorId = d3.VendorId;
    d->DedicatedVideoMemory = d3.DedicatedVideoMemory;
    d->SharedSystemMemory = d3.SharedSystemMemory;
    d->AdapterLuid = d3.AdapterLuid;
    d->GraphicsPreemptionGranularity = d3.GraphicsPreemptionGranularity;
    d->ComputePreemptionGranularity = d3.ComputePreemptionGranularity;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE GetDesc1(DXGI_ADAPTER_DESC1 *d) override {
    if (!d) return E_INVALIDARG;
    DXGI_ADAPTER_DESC2 d2;
    GetDesc2(&d2);
    memcpy(d, &d2, sizeof(*d)); // DESC1 is the prefix of DESC2
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE GetDesc(DXGI_ADAPTER_DESC *d) override {
    if (!d) return E_INVALIDARG;
    DXGI_ADAPTER_DESC1 d1;
    GetDesc1(&d1);
    memcpy(d, &d1, sizeof(*d)); // DESC is the prefix of DESC1
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE EnumOutputs(UINT idx, IDXGIOutput **output) override {
    if (output) *output = nullptr;
    D3D12MTL_LOG("dxgi: EnumOutputs is not implemented yet");
    return DXGI_ERROR_NOT_FOUND;
  }
  HRESULT STDMETHODCALLTYPE CheckInterfaceSupport(REFGUID guid, LARGE_INTEGER *umd_version) override {
    return DXGI_ERROR_UNSUPPORTED; // D3D10/11 devices are not offered by this dxgi
  }
  HRESULT STDMETHODCALLTYPE QueryVideoMemoryInfo(UINT node, DXGI_MEMORY_SEGMENT_GROUP group,
                                                 DXGI_QUERY_VIDEO_MEMORY_INFO *info) override {
    if (!info || node) return E_INVALIDARG;
    memset(info, 0, sizeof(*info));
    if (group == DXGI_MEMORY_SEGMENT_GROUP_LOCAL) {
      info->Budget = info_.recommended_working_set;
      info->AvailableForReservation = info_.recommended_working_set / 2;
    }
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE SetVideoMemoryReservation(UINT, DXGI_MEMORY_SEGMENT_GROUP, UINT64) override { return S_OK; }
  // Windows signals the event once at registration; some games wait for that (Protium, RDR2).
  HRESULT STDMETHODCALLTYPE RegisterVideoMemoryBudgetChangeNotificationEvent(HANDLE event, DWORD *cookie) override {
    if (!event || !cookie) return E_INVALIDARG;
    SetEvent(event);
    *cookie = ++cookies_;
    return S_OK;
  }
  void STDMETHODCALLTYPE UnregisterVideoMemoryBudgetChangeNotification(DWORD) override {}

private:
  d3dmtl_device_create info_ = {};
  DWORD cookies_ = 0;
};

class Factory final
    : public ComObject<DxgiObjectBase<Stub_IDXGIFactory6<IDXGIFactory6>>, IDXGIFactory6, IDXGIFactory5, IDXGIFactory4,
                       IDXGIFactory3, IDXGIFactory2, IDXGIFactory1, IDXGIFactory, IDXGIObject> {
public:
  explicit Factory(UINT flags) : flags_(flags) {}
  HRESULT init() { return S_OK; }

  HRESULT STDMETHODCALLTYPE EnumAdapterByGpuPreference(UINT idx, DXGI_GPU_PREFERENCE, REFIID iid, void **out) override {
    if (!out) return E_INVALIDARG;
    *out = nullptr;
    if (idx > 0) return DXGI_ERROR_NOT_FOUND;
    auto *a = new Adapter;
    HRESULT hr = a->init();
    if (SUCCEEDED(hr)) {
      a->set_parent(static_cast<IDXGIFactory *>(this));
      hr = a->QueryInterface(iid, out);
    }
    a->Release();
    return hr;
  }
  HRESULT STDMETHODCALLTYPE EnumAdapters1(UINT idx, IDXGIAdapter1 **out) override {
    return EnumAdapterByGpuPreference(idx, DXGI_GPU_PREFERENCE_UNSPECIFIED, __uuidof(IDXGIAdapter1), (void **)out);
  }
  HRESULT STDMETHODCALLTYPE EnumAdapters(UINT idx, IDXGIAdapter **out) override {
    return EnumAdapterByGpuPreference(idx, DXGI_GPU_PREFERENCE_UNSPECIFIED, __uuidof(IDXGIAdapter), (void **)out);
  }
  HRESULT STDMETHODCALLTYPE EnumAdapterByLuid(LUID luid, REFIID iid, void **out) override {
    if (luid.LowPart != kAdapterLuid.LowPart || luid.HighPart != kAdapterLuid.HighPart) {
      if (out) *out = nullptr;
      return DXGI_ERROR_NOT_FOUND;
    }
    return EnumAdapterByGpuPreference(0, DXGI_GPU_PREFERENCE_UNSPECIFIED, iid, out);
  }
  HRESULT STDMETHODCALLTYPE EnumWarpAdapter(REFIID, void **out) override {
    if (out) *out = nullptr;
    return DXGI_ERROR_NOT_FOUND;
  }

  HRESULT STDMETHODCALLTYPE CreateSwapChainForHwnd(IUnknown *device, HWND hwnd, const DXGI_SWAP_CHAIN_DESC1 *desc,
                                                   const DXGI_SWAP_CHAIN_FULLSCREEN_DESC *, IDXGIOutput *,
                                                   IDXGISwapChain1 **out) override {
    if (!out) return DXGI_ERROR_INVALID_CALL;
    *out = nullptr;
    if (!device || !hwnd || !desc) return DXGI_ERROR_INVALID_CALL;
    auto create = d3d12_proc<PFN_d3d12mtl_create_swapchain>("d3d12mtl_create_swapchain");
    if (!create) return DXGI_ERROR_UNSUPPORTED;
    return create(device, static_cast<IDXGIFactory *>(this), hwnd, desc, out);
  }
  HRESULT STDMETHODCALLTYPE CreateSwapChain(IUnknown *device, DXGI_SWAP_CHAIN_DESC *desc, IDXGISwapChain **out) override {
    if (!out) return DXGI_ERROR_INVALID_CALL;
    *out = nullptr;
    if (!desc) return DXGI_ERROR_INVALID_CALL;
    DXGI_SWAP_CHAIN_DESC1 d1 = {};
    d1.Width = desc->BufferDesc.Width;
    d1.Height = desc->BufferDesc.Height;
    d1.Format = desc->BufferDesc.Format;
    d1.SampleDesc = desc->SampleDesc;
    d1.BufferUsage = desc->BufferUsage;
    d1.BufferCount = desc->BufferCount;
    d1.Scaling = DXGI_SCALING_STRETCH;
    d1.SwapEffect = desc->SwapEffect;
    d1.Flags = desc->Flags;
    IDXGISwapChain1 *sc1 = nullptr;
    HRESULT hr = CreateSwapChainForHwnd(device, desc->OutputWindow, &d1, nullptr, nullptr, &sc1);
    if (SUCCEEDED(hr)) *out = sc1;
    return hr;
  }

  HRESULT STDMETHODCALLTYPE MakeWindowAssociation(HWND window, UINT) override { window_ = window; return S_OK; }
  HRESULT STDMETHODCALLTYPE GetWindowAssociation(HWND *window) override {
    if (!window) return DXGI_ERROR_INVALID_CALL;
    *window = window_;
    return S_OK;
  }
  WINBOOL STDMETHODCALLTYPE IsCurrent() override { return TRUE; }
  WINBOOL STDMETHODCALLTYPE IsWindowedStereoEnabled() override { return FALSE; }
  UINT STDMETHODCALLTYPE GetCreationFlags() override { return flags_; }
  HRESULT STDMETHODCALLTYPE CheckFeatureSupport(DXGI_FEATURE feature, void *data, UINT size) override {
    if (feature == DXGI_FEATURE_PRESENT_ALLOW_TEARING && data && size == sizeof(BOOL)) {
      *(BOOL *)data = FALSE;
      return S_OK;
    }
    return DXGI_ERROR_UNSUPPORTED;
  }

private:
  UINT flags_;
  HWND window_ = nullptr;
};

HRESULT create_factory(UINT flags, REFIID riid, void **out) {
  if (!out) return E_POINTER;
  *out = nullptr;
  auto *f = new Factory(flags);
  HRESULT hr = f->QueryInterface(riid, out);
  f->Release();
  return hr;
}

} // namespace
} // namespace d3d12mtl

using namespace d3d12mtl;

extern "C" HRESULT WINAPI CreateDXGIFactory(REFIID riid, void **factory) { return create_factory(0, riid, factory); }
extern "C" HRESULT WINAPI CreateDXGIFactory1(REFIID riid, void **factory) { return create_factory(0, riid, factory); }
extern "C" HRESULT WINAPI CreateDXGIFactory2(UINT flags, REFIID riid, void **factory) {
  return create_factory(flags, riid, factory);
}
extern "C" HRESULT WINAPI DXGIGetDebugInterface1(UINT, REFIID, void **debug) {
  if (debug) *debug = nullptr;
  return E_NOINTERFACE;
}
extern "C" HRESULT WINAPI DXGIDeclareAdapterRemovalSupport(void) { return S_OK; }
