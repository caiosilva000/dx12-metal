// d3d12mtl — DXGI pieces shared by dxgi.dll and d3d12.dll's swap chain (Windows/Wine build only).
// SPDX-License-Identifier: LGPL-2.1-or-later
#pragma once
#ifndef _WIN32
#error "DXGI objects exist only in the Wine (PE) build"
#endif

#include "../frontend/frontend.hpp"
#include "../common/formats.hpp"
#include <dxgi1_6.h>
#include "dxgi_stubs.hpp"

namespace d3d12mtl {

// IDXGIObject: private data and parent.
template <class Stub> class DxgiObjectBase : public Stub {
public:
  void set_parent(IUnknown *parent) {
    if (parent) parent->AddRef();
    if (parent_) parent_->Release();
    parent_ = parent;
  }
  ~DxgiObjectBase() { if (parent_) parent_->Release(); }

  HRESULT STDMETHODCALLTYPE GetParent(REFIID riid, void **parent) override {
    if (!parent) return E_POINTER;
    *parent = nullptr;
    return parent_ ? parent_->QueryInterface(riid, parent) : E_NOINTERFACE;
  }
  HRESULT STDMETHODCALLTYPE SetPrivateData(REFGUID guid, UINT size, const void *data) override {
    std::lock_guard<std::mutex> g(lock_);
    for (size_t i = 0; i < pd_.size(); i++)
      if (pd_[i].first == guid) { pd_.erase(pd_.begin() + i); break; }
    if (data && size) pd_.emplace_back(guid, std::vector<uint8_t>((const uint8_t *)data, (const uint8_t *)data + size));
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE SetPrivateDataInterface(REFGUID guid, const IUnknown *object) override { return S_OK; }
  HRESULT STDMETHODCALLTYPE GetPrivateData(REFGUID guid, UINT *size, void *data) override {
    std::lock_guard<std::mutex> g(lock_);
    if (!size) return E_INVALIDARG;
    for (auto &e : pd_) {
      if (e.first != guid) continue;
      if (!data) { *size = (UINT)e.second.size(); return S_OK; }
      if (*size < e.second.size()) { *size = (UINT)e.second.size(); return DXGI_ERROR_MORE_DATA; }
      *size = (UINT)e.second.size();
      memcpy(data, e.second.data(), e.second.size());
      return S_OK;
    }
    *size = 0;
    return DXGI_ERROR_NOT_FOUND;
  }

private:
  IUnknown *parent_ = nullptr;
  std::mutex lock_;
  std::vector<std::pair<GUID, std::vector<uint8_t>>> pd_;
};

// MTLPixelFormat of the CAMetalLayer for a swap chain format + DXGI color space (0 = unsupported).
// Crucial: 10-bit SDR (R10G10B10A2_UNORM with G22_NONE_P709, e.g. Expedition 33) MUST use integer
// BGR10A2Unorm + sRGB; using RGBA16Float in SDR makes macOS treat gamma-2.2 pixels as linear light
// and applies gamma a second time (milky gray blacks). Switch to RGBA16Float only when HDR10 PQ is set.
inline uint32_t layer_format(DXGI_FORMAT f, DXGI_COLOR_SPACE_TYPE cs = DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709) {
  switch (f) {
  case DXGI_FORMAT_R8G8B8A8_UNORM:
  case DXGI_FORMAT_R8G8B8A8_UNORM_SRGB:
  case DXGI_FORMAT_B8G8R8A8_UNORM:
  case DXGI_FORMAT_B8G8R8A8_UNORM_SRGB: return mtlfmt::BGRA8Unorm;
  case DXGI_FORMAT_R10G10B10A2_UNORM:
    return cs == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020 ? mtlfmt::RGBA16Float : mtlfmt::BGR10A2Unorm;
  case DXGI_FORMAT_R16G16B16A16_FLOAT: return mtlfmt::RGBA16Float;
  default: return 0;
  }
}

// What d3d12.dll exports for dxgi.dll (looked up with GetProcAddress).
typedef HRESULT(WINAPI *PFN_d3d12mtl_create_swapchain)(IUnknown *queue, IDXGIFactory *factory, HWND hwnd,
                                                      const DXGI_SWAP_CHAIN_DESC1 *desc, IDXGISwapChain1 **out);
typedef HRESULT(WINAPI *PFN_d3d12mtl_adapter_info)(d3dmtl_device_create *out);

} // namespace d3d12mtl
