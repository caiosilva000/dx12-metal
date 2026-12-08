// d3d12mtl — minimal dxgi.dll for D3D12 on Metal 4 (Wine build). SPDX-License-Identifier: LGPL-2.1-or-later
//
// One factory and one adapter (the Mac's GPU). Swap chains for D3D12 command queues are made by
// d3d12.dll (d3d12mtl_create_swapchain); adapter facts come from d3d12.dll too, so this DLL has
// no unix library of its own.
//
// Not yet: outputs (IDXGIOutput: monitors and display modes), D3D10/11 devices (this dxgi
// replaces Wine's, so Wine's d3d11 does not work in a Wine install that has it).
#include "dxgi_common.hpp"
#include "ngx_trust.hpp"
#include "crash_info.hpp"
#include "probe_transient.hpp"

#include <algorithm>
#include <cmath>
#include <cwchar>
#include <string>
#include <vector>

namespace d3d12mtl {
// The front-end headers reference these; dxgi.dll never crosses to the unix side itself.
std::atomic<uint64_t> g_backend_calls{0};
uint32_t wine_unix_call(uint32_t, void *) { return D3DMTL_E_FAIL; }
void log_line(const char *text) {
  static auto fn = reinterpret_cast<void(WINAPI *)(const char *)>(
      reinterpret_cast<void *>(GetProcAddress(LoadLibraryW(L"d3d12.dll"), "d3d12mtl_log_line")));
  if (fn) fn(text);
}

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

// One monitor, as Wine's user32 sees the Mac's displays.
// The main screen's EDR headroom x 100 from the back end (100 = SDR); 100 with D3D12MTL_HDR=0.
uint32_t edr_headroom_x100() {
  static const uint32_t v = [] {
    char e[8];
    DWORD n = GetEnvironmentVariableA("D3D12MTL_HDR", e, sizeof(e));
    if (n && n < sizeof(e) && e[0] == '0') return 100u;
    auto info = d3d12_proc<PFN_d3d12mtl_adapter_info>("d3d12mtl_adapter_info");
    d3dmtl_device_create a = {};
    return info && SUCCEEDED(info(&a)) ? a.edr_headroom_x100 : 100u;
  }();
  return v;
}

class Output final
    : public ComObject<DxgiObjectBase<Stub_IDXGIOutput6<IDXGIOutput6>>, IDXGIOutput6, IDXGIOutput5, IDXGIOutput4,
                       IDXGIOutput3, IDXGIOutput2, IDXGIOutput1, IDXGIOutput, IDXGIObject> {
public:
  Output(HMONITOR monitor) : monitor_(monitor) {
    info_.cbSize = sizeof(info_);
    GetMonitorInfoW(monitor, &info_);
  }

  HRESULT STDMETHODCALLTYPE GetDesc(DXGI_OUTPUT_DESC *d) override {
    if (!d) return E_INVALIDARG;
    memset(d, 0, sizeof(*d));
    memcpy(d->DeviceName, info_.szDevice, sizeof(d->DeviceName));
    d->DesktopCoordinates = info_.rcMonitor;
    d->AttachedToDesktop = TRUE;
    d->Rotation = DXGI_MODE_ROTATION_IDENTITY;
    d->Monitor = monitor_;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE GetDesc1(DXGI_OUTPUT_DESC1 *d) override {
    if (!d) return E_INVALIDARG;
    memset(d, 0, sizeof(*d));
    DXGI_OUTPUT_DESC d0;
    GetDesc(&d0);
    memcpy(d->DeviceName, d0.DeviceName, sizeof(d->DeviceName));
    d->DesktopCoordinates = d0.DesktopCoordinates;
    d->AttachedToDesktop = TRUE;
    d->Rotation = DXGI_MODE_ROTATION_IDENTITY;
    d->Monitor = monitor_;
    // HDR-capable screens (EDR headroom, e.g. the MacBook Pro XDR display: Display P3, 1000 nits
    // full screen, 1600 peak) report HDR10 as Windows does with HDR on, so games offer HDR.
    // D3D12MTL_HDR=0: SDR (sRGB, 500 nits).
    bool hdr = edr_headroom_x100() > 100;
    d->BitsPerColor = hdr ? 10 : 8;
    d->ColorSpace = hdr ? DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020 : DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;
    if (hdr) { // ITU-R BT.2020 primaries, D65 (matches G2084_NONE_P2020 so UE4/UE5 HDRGetMetaData selects Rec2020_D65)
      d->RedPrimary[0] = 0.708f; d->RedPrimary[1] = 0.292f;
      d->GreenPrimary[0] = 0.170f; d->GreenPrimary[1] = 0.797f;
      d->BluePrimary[0] = 0.131f; d->BluePrimary[1] = 0.046f;
    } else { // sRGB primaries, D65
      d->RedPrimary[0] = 0.64f; d->RedPrimary[1] = 0.33f;
      d->GreenPrimary[0] = 0.30f; d->GreenPrimary[1] = 0.60f;
      d->BluePrimary[0] = 0.15f; d->BluePrimary[1] = 0.06f;
    }
    d->WhitePoint[0] = 0.3127f; d->WhitePoint[1] = 0.3290f;
    d->MinLuminance = hdr ? 0.0005f : 0.5f;
    d->MaxLuminance = hdr ? 1600.0f : 500.0f;
    d->MaxFullFrameLuminance = hdr ? 1000.0f : 500.0f;
    D3D12MTL_LOG("IDXGIOutput6::GetDesc1: colour space %u (EDR headroom x100 %u)", (unsigned)d->ColorSpace, edr_headroom_x100());
    return S_OK;
  }

  // The display modes Wine reports for this monitor, for the formats a swap chain can use.
  HRESULT STDMETHODCALLTYPE GetDisplayModeList1(DXGI_FORMAT format, UINT flags, UINT *count, DXGI_MODE_DESC1 *modes) override {
    if (!count) return DXGI_ERROR_INVALID_CALL;
    if (format != DXGI_FORMAT_R8G8B8A8_UNORM && format != DXGI_FORMAT_R8G8B8A8_UNORM_SRGB &&
        format != DXGI_FORMAT_B8G8R8A8_UNORM && format != DXGI_FORMAT_B8G8R8A8_UNORM_SRGB &&
        format != DXGI_FORMAT_R10G10B10A2_UNORM && format != DXGI_FORMAT_R16G16B16A16_FLOAT) {
      *count = 0;
      return S_OK;
    }
    std::vector<DXGI_MODE_DESC1> list;
    const LONG desk_w = info_.rcMonitor.right - info_.rcMonitor.left;
    const LONG desk_h = info_.rcMonitor.bottom - info_.rcMonitor.top;
    DEVMODEW dm = {};
    dm.dmSize = sizeof(dm);
    for (DWORD i = 0; EnumDisplaySettingsExW(info_.szDevice, i, &dm, 0); i++) {
      if (dm.dmBitsPerPel && dm.dmBitsPerPel < 24) continue;
      // Hide Retina/oversize modes above the current desktop (e.g. 3456x2234 when WINE_MAC_RETINA=0
      // exposes a 1728x1117 desktop): Wine refuses to switch to them, yet games still resize backbuffers to 2x.
      if (desk_w > 0 && desk_h > 0 && ((LONG)dm.dmPelsWidth > desk_w || (LONG)dm.dmPelsHeight > desk_h)) continue;
      DXGI_MODE_DESC1 m = {};
      m.Width = dm.dmPelsWidth;
      m.Height = dm.dmPelsHeight;
      m.RefreshRate = {dm.dmDisplayFrequency ? dm.dmDisplayFrequency : 60, 1};
      m.Format = format;
      m.ScanlineOrdering = DXGI_MODE_SCANLINE_ORDER_PROGRESSIVE;
      m.Scaling = DXGI_MODE_SCALING_UNSPECIFIED;
      bool dup = false;
      for (auto &e : list)
        if (e.Width == m.Width && e.Height == m.Height && e.RefreshRate.Numerator == m.RefreshRate.Numerator) dup = true;
      if (!dup) list.push_back(m);
    }
    if (list.empty()) { // Wine without modes: the desktop size
      DXGI_MODE_DESC1 m = {};
      m.Width = info_.rcMonitor.right - info_.rcMonitor.left;
      m.Height = info_.rcMonitor.bottom - info_.rcMonitor.top;
      m.RefreshRate = {60, 1};
      m.Format = format;
      list.push_back(m);
    }
    std::sort(list.begin(), list.end(), [](const DXGI_MODE_DESC1 &a, const DXGI_MODE_DESC1 &b) {
      return a.Width != b.Width ? a.Width < b.Width : a.Height != b.Height ? a.Height < b.Height
                                                                           : a.RefreshRate.Numerator < b.RefreshRate.Numerator;
    });
    static bool logged = false;
    if (!logged) {
      logged = true;
      std::string all;
      for (auto &m : list) all += " " + std::to_string(m.Width) + "x" + std::to_string(m.Height) + "@" + std::to_string(m.RefreshRate.Numerator);
      D3D12MTL_LOG("DXGI display modes (desktop %ldx%ld):%s", info_.rcMonitor.right - info_.rcMonitor.left,
                   info_.rcMonitor.bottom - info_.rcMonitor.top, all.c_str());
    }
    if (!modes) {
      *count = (UINT)list.size();
      return S_OK;
    }
    UINT n = std::min<UINT>(*count, (UINT)list.size());
    for (UINT i = 0; i < n; i++) modes[i] = list[i];
    HRESULT hr = n < list.size() ? DXGI_ERROR_MORE_DATA : S_OK;
    *count = n;
    return hr;
  }
  HRESULT STDMETHODCALLTYPE GetDisplayModeList(DXGI_FORMAT format, UINT flags, UINT *count, DXGI_MODE_DESC *modes) override {
    if (!count) return DXGI_ERROR_INVALID_CALL;
    if (!modes) return GetDisplayModeList1(format, flags, count, nullptr);
    std::vector<DXGI_MODE_DESC1> tmp(*count);
    HRESULT hr = GetDisplayModeList1(format, flags, count, tmp.data());
    for (UINT i = 0; i < *count; i++) memcpy(&modes[i], &tmp[i], sizeof(DXGI_MODE_DESC)); // DESC is DESC1's prefix
    return hr;
  }
  HRESULT STDMETHODCALLTYPE FindClosestMatchingMode1(const DXGI_MODE_DESC1 *want, DXGI_MODE_DESC1 *closest, IUnknown *) override {
    if (!want || !closest) return DXGI_ERROR_INVALID_CALL;
    DXGI_FORMAT f = want->Format == DXGI_FORMAT_UNKNOWN ? DXGI_FORMAT_R8G8B8A8_UNORM : want->Format;
    UINT n = 0;
    GetDisplayModeList1(f, 0, &n, nullptr);
    if (!n) return DXGI_ERROR_NOT_FOUND;
    std::vector<DXGI_MODE_DESC1> list(n);
    GetDisplayModeList1(f, 0, &n, list.data());
    auto score = [&](const DXGI_MODE_DESC1 &m) {
      double s = 0;
      if (want->Width) s += std::abs((double)m.Width - want->Width) + std::abs((double)m.Height - want->Height);
      if (want->RefreshRate.Numerator && want->RefreshRate.Denominator)
        s += std::abs((double)m.RefreshRate.Numerator - (double)want->RefreshRate.Numerator / want->RefreshRate.Denominator) * 0.01;
      return s;
    };
    *closest = *std::min_element(list.begin(), list.end(), [&](auto &a, auto &b) { return score(a) < score(b); });
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE FindClosestMatchingMode(const DXGI_MODE_DESC *want, DXGI_MODE_DESC *closest, IUnknown *device) override {
    if (!want || !closest) return DXGI_ERROR_INVALID_CALL;
    DXGI_MODE_DESC1 w = {}, c = {};
    memcpy(&w, want, sizeof(*want));
    HRESULT hr = FindClosestMatchingMode1(&w, &c, device);
    if (SUCCEEDED(hr)) memcpy(closest, &c, sizeof(*closest));
    return hr;
  }
  HRESULT STDMETHODCALLTYPE WaitForVBlank() override {
    Sleep(1000 / 120); // no vblank interrupt is exposed; presents pace themselves with vsync
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE TakeOwnership(IUnknown *, WINBOOL) override { return S_OK; }
  void STDMETHODCALLTYPE ReleaseOwnership() override {}
  HRESULT STDMETHODCALLTYPE GetGammaControlCapabilities(DXGI_GAMMA_CONTROL_CAPABILITIES *caps) override {
    if (!caps) return E_INVALIDARG;
    memset(caps, 0, sizeof(*caps));
    return S_OK;
  }
  WINBOOL STDMETHODCALLTYPE SupportsOverlays() override { return FALSE; }
  HRESULT STDMETHODCALLTYPE CheckHardwareCompositionSupport(UINT *flags) override {
    if (!flags) return E_INVALIDARG;
    *flags = DXGI_HARDWARE_COMPOSITION_SUPPORT_FLAG_FULLSCREEN |
             DXGI_HARDWARE_COMPOSITION_SUPPORT_FLAG_WINDOWED |
             DXGI_HARDWARE_COMPOSITION_SUPPORT_FLAG_CURSOR_STRETCHED;
    return S_OK;
  }

private:
  HMONITOR monitor_;
  MONITORINFOEXW info_ = {};
};

BOOL CALLBACK collect_monitor(HMONITOR m, HDC, LPRECT, LPARAM out) {
  auto *list = reinterpret_cast<std::vector<HMONITOR> *>(out);
  MONITORINFO mi = {sizeof(mi)};
  GetMonitorInfoW(m, &mi);
  // Primary monitor first, as Windows orders outputs
  if (mi.dwFlags & MONITORINFOF_PRIMARY) list->insert(list->begin(), m);
  else list->push_back(m);
  return TRUE;
}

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
    // Optional custom display name (D3D12MTL_GPU_NAME, e.g. "Apple M1 Pro (16-Core GPU)") while
    // keeping VendorId untouched so DLSS (0x10DE) / FSR FG (0x1002) vendor hooks keep working.
    static const std::string custom_name = [] {
      char buf[256] = {};
      DWORD n = GetEnvironmentVariableA("D3D12MTL_GPU_NAME", buf, sizeof(buf));
      return (n && n < sizeof(buf)) ? std::string(buf, n) : std::string();
    }();
    const char *desc_utf8 = custom_name.empty() ? info_.name : custom_name.c_str();
    MultiByteToWideChar(CP_UTF8, 0, desc_utf8, -1, d->Description, (int)(sizeof(d->Description) / sizeof(WCHAR)));
    d->Description[(sizeof(d->Description) / sizeof(WCHAR)) - 1] = 0;
    // Apple. D3D12MTL_VENDOR_ID (e.g. 0x1002, AMD; 0x10DE, NVIDIA) for games that offer features by vendor:
    // Expedition 33 offers FSR frame generation only to AMD/NVIDIA/Intel adapters.
    static const UINT vendor = [] {
      char v[32];
      DWORD n = GetEnvironmentVariableA("D3D12MTL_VENDOR_ID", v, sizeof(v));
      return n && n < sizeof(v) ? (UINT)strtoul(v, nullptr, 0) : 0x106bu;
    }();
    static const UINT dev_id = [] {
      char v[32];
      DWORD n = GetEnvironmentVariableA("D3D12MTL_DEVICE_ID", v, sizeof(v));
      return n && n < sizeof(v) ? (UINT)strtoul(v, nullptr, 0) : 0u;
    }();
    d->VendorId = vendor;
    d->DeviceId = dev_id;
    // Unified memory: report the GPU working set as dedicated memory (games size budgets by it).
    d->DedicatedVideoMemory = budget();
    d->SharedSystemMemory = info_.recommended_working_set - budget();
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
    d->DeviceId = d3.DeviceId;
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
    if (!output) return E_INVALIDARG;
    *output = nullptr;
    std::vector<HMONITOR> monitors;
    EnumDisplayMonitors(nullptr, nullptr, collect_monitor, (LPARAM)&monitors);
    if (idx >= monitors.size()) return DXGI_ERROR_NOT_FOUND;
    auto *o = new Output(monitors[idx]);
    o->set_parent(static_cast<IDXGIAdapter *>(this));
    *output = o;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE CheckInterfaceSupport(REFGUID guid, LARGE_INTEGER *umd_version) override {
    return DXGI_ERROR_UNSUPPORTED; // D3D10/11 devices are not offered by this dxgi
  }
  HRESULT STDMETHODCALLTYPE QueryVideoMemoryInfo(UINT node, DXGI_MEMORY_SEGMENT_GROUP group,
                                                 DXGI_QUERY_VIDEO_MEMORY_INFO *info) override {
    if (!info || node) return E_INVALIDARG;
    memset(info, 0, sizeof(*info));
    if (group == DXGI_MEMORY_SEGMENT_GROUP_LOCAL) {
      // The budget is Metal's recommended working set (all of the GPU's share of unified memory),
      // with no cap from the process's RAM (the user's choice, 2026-11-30): a budget under
      // CurrentUsage makes Unreal's residency manager evict and wait for the GPU at every submit.
      // D3D12MTL_RAM_PERCENT=<n> (30-95) brings back the cap: what is left of n % of the Mac's RAM
      // after the process's other memory. Texture pools are sized from DedicatedVideoMemory.
      d3dmtl_device_create now = {};
      auto fn = d3d12_proc<PFN_d3d12mtl_adapter_info>("d3d12mtl_adapter_info");
      uint64_t b = std::max<uint64_t>(info_.recommended_working_set, budget());
      if (fn && SUCCEEDED(fn(&now))) {
        info->CurrentUsage = now.current_allocated;
        char v[8];
        const uint64_t pct = GetEnvironmentVariableA("D3D12MTL_RAM_PERCENT", v, sizeof(v)) ? strtoull(v, nullptr, 10) : 0;
        if (pct >= 30 && pct <= 95 && now.total_memory && now.process_footprint) {
          uint64_t limit = now.total_memory / 100 * pct;
          uint64_t other = now.process_footprint > now.current_allocated ? now.process_footprint - now.current_allocated : 0;
          uint64_t room = limit > other ? limit - other : 0;
          b = std::max<uint64_t>(room, 1ull << 30);
        }
      }
      info->Budget = b;
      info->AvailableForReservation = b / 2;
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
  uint64_t budget() const {
    char v[16];
    if (GetEnvironmentVariableA("D3D12MTL_VRAM_MB", v, sizeof(v))) {
      uint64_t mb = strtoull(v, nullptr, 10);
      if (mb) return mb << 20;
    }
    return std::max<uint64_t>(info_.recommended_working_set / 3, 2ull << 30);
  }
  DWORD cookies_ = 0;
};

class Factory final
#ifdef __IDXGIFactory7_INTERFACE_DEFINED__
    : public ComObject<DxgiObjectBase<Stub_IDXGIFactory7<IDXGIFactory7>>, IDXGIFactory7, IDXGIFactory6, IDXGIFactory5,
                       IDXGIFactory4, IDXGIFactory3, IDXGIFactory2, IDXGIFactory1, IDXGIFactory, IDXGIObject> {
#else
    : public ComObject<DxgiObjectBase<Stub_IDXGIFactory6<IDXGIFactory6>>, IDXGIFactory6, IDXGIFactory5, IDXGIFactory4,
                       IDXGIFactory3, IDXGIFactory2, IDXGIFactory1, IDXGIFactory, IDXGIObject> {
#endif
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
#ifdef __IDXGIFactory7_INTERFACE_DEFINED__
  HRESULT STDMETHODCALLTYPE RegisterAdaptersChangedEvent(HANDLE event, DWORD *cookie) override {
    if (!event || !cookie) return E_INVALIDARG;
    *cookie = ++adapter_event_cookie_;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE UnregisterAdaptersChangedEvent(DWORD) override { return S_OK; }
#endif

private:
  UINT flags_;
  HWND window_ = nullptr;
  DWORD adapter_event_cookie_ = 0;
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

void ngx_log(const char *text) { d3d12mtl::log_line(text); }

extern "C" HRESULT WINAPI CreateDXGIFactory(REFIID riid, void **factory) {
  ngx_trust_patch(true);
  return create_factory(0, riid, factory);
}
extern "C" HRESULT WINAPI CreateDXGIFactory1(REFIID riid, void **factory) {
  ngx_trust_patch(true);
  return create_factory(0, riid, factory);
}
extern "C" HRESULT WINAPI CreateDXGIFactory2(UINT flags, REFIID riid, void **factory) {
  ngx_trust_patch(true);
  return create_factory(flags, riid, factory);
}

// The game's executable is patched as soon as it loads us (most games import dxgi.dll), before its
// DLSS SDK code looks up WinVerifyTrust; the factory calls above catch modules loaded later.
extern "C" BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, LPVOID) {
  if (reason == DLL_PROCESS_ATTACH) {
    DisableThreadLibraryCalls(instance);
    ngx_trust_patch(false);
    crash_info::install();
    probe_transient::install(); // D3D12MTL_PROBE_E33_TRANSIENT=1 only (debugging)
  }
  return TRUE;
}
extern "C" HRESULT WINAPI DXGIGetDebugInterface1(UINT, REFIID, void **debug) {
  if (debug) *debug = nullptr;
  return E_NOINTERFACE;
}
extern "C" HRESULT WINAPI DXGIDeclareAdapterRemovalSupport(void) { return S_OK; }
