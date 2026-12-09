// d3d12mtl — SPDX-License-Identifier: LGPL-2.1-or-later
#include "frontend.hpp"
#include "../common/formats.hpp"

#include <algorithm>

namespace d3d12mtl {

std::atomic<uint64_t> g_backend_calls{0};

#ifndef _WIN32
void log_line(const char *text) {
  fputs(text, stderr);
  fputc('\n', stderr);
}
#endif

FormatInfo format_info(DXGI_FORMAT f) {
  namespace m = mtlfmt;
  // {MTLPixelFormat, bytes per pixel (per 4x4 block when block = 4), block size}
  switch (f) {
  case DXGI_FORMAT_R32G32B32A32_TYPELESS: case DXGI_FORMAT_R32G32B32A32_FLOAT: return {m::RGBA32Float, 16, 1};
  case DXGI_FORMAT_R32G32B32A32_UINT: return {m::RGBA32Uint, 16, 1};
  case DXGI_FORMAT_R32G32B32A32_SINT: return {m::RGBA32Sint, 16, 1};
  case DXGI_FORMAT_R16G16B16A16_TYPELESS: case DXGI_FORMAT_R16G16B16A16_FLOAT: return {m::RGBA16Float, 8, 1};
  case DXGI_FORMAT_R16G16B16A16_UNORM: return {m::RGBA16Unorm, 8, 1};
  case DXGI_FORMAT_R16G16B16A16_UINT: return {m::RGBA16Uint, 8, 1};
  case DXGI_FORMAT_R16G16B16A16_SNORM: return {m::RGBA16Snorm, 8, 1};
  case DXGI_FORMAT_R16G16B16A16_SINT: return {m::RGBA16Sint, 8, 1};
  case DXGI_FORMAT_R32G32_TYPELESS: case DXGI_FORMAT_R32G32_FLOAT: return {m::RG32Float, 8, 1};
  case DXGI_FORMAT_R32G32_UINT: return {m::RG32Uint, 8, 1};
  case DXGI_FORMAT_R32G32_SINT: return {m::RG32Sint, 8, 1};
  case DXGI_FORMAT_R32G8X24_TYPELESS: case DXGI_FORMAT_D32_FLOAT_S8X24_UINT: case DXGI_FORMAT_R32_FLOAT_X8X24_TYPELESS:
    return {m::Depth32Float_Stencil8, 4, 1};
  case DXGI_FORMAT_X32_TYPELESS_G8X24_UINT: return {m::X32_Stencil8, 4, 1};
  case DXGI_FORMAT_R10G10B10A2_TYPELESS: case DXGI_FORMAT_R10G10B10A2_UNORM: return {m::RGB10A2Unorm, 4, 1};
  case DXGI_FORMAT_R10G10B10A2_UINT: return {m::RGB10A2Uint, 4, 1};
  case DXGI_FORMAT_R11G11B10_FLOAT: return {m::RG11B10Float, 4, 1};
  case DXGI_FORMAT_R8G8B8A8_TYPELESS: case DXGI_FORMAT_R8G8B8A8_UNORM: return {m::RGBA8Unorm, 4, 1};
  case DXGI_FORMAT_R8G8B8A8_UNORM_SRGB: return {m::RGBA8Unorm_sRGB, 4, 1};
  case DXGI_FORMAT_R8G8B8A8_UINT: return {m::RGBA8Uint, 4, 1};
  case DXGI_FORMAT_R8G8B8A8_SNORM: return {m::RGBA8Snorm, 4, 1};
  case DXGI_FORMAT_R8G8B8A8_SINT: return {m::RGBA8Sint, 4, 1};
  case DXGI_FORMAT_R16G16_TYPELESS: case DXGI_FORMAT_R16G16_FLOAT: return {m::RG16Float, 4, 1};
  case DXGI_FORMAT_R16G16_UNORM: return {m::RG16Unorm, 4, 1};
  case DXGI_FORMAT_R16G16_UINT: return {m::RG16Uint, 4, 1};
  case DXGI_FORMAT_R16G16_SNORM: return {m::RG16Snorm, 4, 1};
  case DXGI_FORMAT_R16G16_SINT: return {m::RG16Sint, 4, 1};
  case DXGI_FORMAT_R32_TYPELESS: case DXGI_FORMAT_R32_FLOAT: return {m::R32Float, 4, 1};
  case DXGI_FORMAT_D32_FLOAT: return {m::Depth32Float, 4, 1};
  case DXGI_FORMAT_R32_UINT: return {m::R32Uint, 4, 1};
  case DXGI_FORMAT_R32_SINT: return {m::R32Sint, 4, 1};
  // Apple GPUs have no 24-bit depth: D24S8 becomes D32S8.
  case DXGI_FORMAT_R24G8_TYPELESS: case DXGI_FORMAT_D24_UNORM_S8_UINT: case DXGI_FORMAT_R24_UNORM_X8_TYPELESS:
    return {m::Depth32Float_Stencil8, 4, 1};
  case DXGI_FORMAT_X24_TYPELESS_G8_UINT: return {m::X32_Stencil8, 4, 1};
  case DXGI_FORMAT_R8G8_TYPELESS: case DXGI_FORMAT_R8G8_UNORM: return {m::RG8Unorm, 2, 1};
  case DXGI_FORMAT_R8G8_UINT: return {m::RG8Uint, 2, 1};
  case DXGI_FORMAT_R8G8_SNORM: return {m::RG8Snorm, 2, 1};
  case DXGI_FORMAT_R8G8_SINT: return {m::RG8Sint, 2, 1};
  case DXGI_FORMAT_R16_TYPELESS: case DXGI_FORMAT_R16_FLOAT: return {m::R16Float, 2, 1};
  case DXGI_FORMAT_D16_UNORM: return {m::Depth16Unorm, 2, 1};
  case DXGI_FORMAT_R16_UNORM: return {m::R16Unorm, 2, 1};
  case DXGI_FORMAT_R16_UINT: return {m::R16Uint, 2, 1};
  case DXGI_FORMAT_R16_SNORM: return {m::R16Snorm, 2, 1};
  case DXGI_FORMAT_R16_SINT: return {m::R16Sint, 2, 1};
  case DXGI_FORMAT_R8_TYPELESS: case DXGI_FORMAT_R8_UNORM: return {m::R8Unorm, 1, 1};
  case DXGI_FORMAT_R8_UINT: return {m::R8Uint, 1, 1};
  case DXGI_FORMAT_R8_SNORM: return {m::R8Snorm, 1, 1};
  case DXGI_FORMAT_R8_SINT: return {m::R8Sint, 1, 1};
  case DXGI_FORMAT_A8_UNORM: return {m::A8Unorm, 1, 1};
  case DXGI_FORMAT_R9G9B9E5_SHAREDEXP: return {m::RGB9E5Float, 4, 1};
  case DXGI_FORMAT_B5G6R5_UNORM: return {m::B5G6R5Unorm, 2, 1};
  case DXGI_FORMAT_B5G5R5A1_UNORM: return {m::BGR5A1Unorm, 2, 1};
  case DXGI_FORMAT_B4G4R4A4_UNORM: return {m::ABGR4Unorm, 2, 1};
  case DXGI_FORMAT_B8G8R8A8_TYPELESS: case DXGI_FORMAT_B8G8R8A8_UNORM:
  case DXGI_FORMAT_B8G8R8X8_TYPELESS: case DXGI_FORMAT_B8G8R8X8_UNORM: return {m::BGRA8Unorm, 4, 1};
  case DXGI_FORMAT_B8G8R8A8_UNORM_SRGB: case DXGI_FORMAT_B8G8R8X8_UNORM_SRGB: return {m::BGRA8Unorm_sRGB, 4, 1};
  // Block-compressed (4x4 texel blocks)
  case DXGI_FORMAT_BC1_TYPELESS: case DXGI_FORMAT_BC1_UNORM: return {m::BC1_RGBA, 8, 4};
  case DXGI_FORMAT_BC1_UNORM_SRGB: return {m::BC1_RGBA_sRGB, 8, 4};
  case DXGI_FORMAT_BC2_TYPELESS: case DXGI_FORMAT_BC2_UNORM: return {m::BC2_RGBA, 16, 4};
  case DXGI_FORMAT_BC2_UNORM_SRGB: return {m::BC2_RGBA_sRGB, 16, 4};
  case DXGI_FORMAT_BC3_TYPELESS: case DXGI_FORMAT_BC3_UNORM: return {m::BC3_RGBA, 16, 4};
  case DXGI_FORMAT_BC3_UNORM_SRGB: return {m::BC3_RGBA_sRGB, 16, 4};
  case DXGI_FORMAT_BC4_TYPELESS: case DXGI_FORMAT_BC4_UNORM: return {m::BC4_RUnorm, 8, 4};
  case DXGI_FORMAT_BC4_SNORM: return {m::BC4_RSnorm, 8, 4};
  case DXGI_FORMAT_BC5_TYPELESS: case DXGI_FORMAT_BC5_UNORM: return {m::BC5_RGUnorm, 16, 4};
  case DXGI_FORMAT_BC5_SNORM: return {m::BC5_RGSnorm, 16, 4};
  case DXGI_FORMAT_BC6H_TYPELESS: case DXGI_FORMAT_BC6H_UF16: return {m::BC6H_RGBUfloat, 16, 4};
  case DXGI_FORMAT_BC6H_SF16: return {m::BC6H_RGBFloat, 16, 4};
  case DXGI_FORMAT_BC7_TYPELESS: case DXGI_FORMAT_BC7_UNORM: return {m::BC7_RGBAUnorm, 16, 4};
  case DXGI_FORMAT_BC7_UNORM_SRGB: return {m::BC7_RGBAUnorm_sRGB, 16, 4};
  default: return {0, 0, 1};
  }
}

uint32_t vertex_format(DXGI_FORMAT f) {
  namespace v = mtlvtx;
  switch (f) {
  case DXGI_FORMAT_R32_FLOAT: return v::Float;
  case DXGI_FORMAT_R32G32_FLOAT: return v::Float2;
  case DXGI_FORMAT_R32G32B32_FLOAT: return v::Float3;
  case DXGI_FORMAT_R32G32B32A32_FLOAT: return v::Float4;
  case DXGI_FORMAT_R32_SINT: return v::Int;
  case DXGI_FORMAT_R32G32_SINT: return v::Int2;
  case DXGI_FORMAT_R32G32B32_SINT: return v::Int3;
  case DXGI_FORMAT_R32G32B32A32_SINT: return v::Int4;
  case DXGI_FORMAT_R32_UINT: return v::UInt;
  case DXGI_FORMAT_R32G32_UINT: return v::UInt2;
  case DXGI_FORMAT_R32G32B32_UINT: return v::UInt3;
  case DXGI_FORMAT_R32G32B32A32_UINT: return v::UInt4;
  case DXGI_FORMAT_R16_FLOAT: return v::Half;
  case DXGI_FORMAT_R16G16_FLOAT: return v::Half2;
  case DXGI_FORMAT_R16G16B16A16_FLOAT: return v::Half4;
  case DXGI_FORMAT_R16G16_UNORM: return v::UShort2Normalized;
  case DXGI_FORMAT_R16G16B16A16_UNORM: return v::UShort4Normalized;
  case DXGI_FORMAT_R16G16_SNORM: return v::Short2Normalized;
  case DXGI_FORMAT_R16G16B16A16_SNORM: return v::Short4Normalized;
  case DXGI_FORMAT_R8G8_UNORM: return v::UChar2Normalized;
  case DXGI_FORMAT_R8G8B8A8_UNORM: return v::UChar4Normalized;
  case DXGI_FORMAT_R8G8B8A8_UINT: return v::UChar4;
  case DXGI_FORMAT_B8G8R8A8_UNORM: return v::UChar4Normalized_BGRA;
  case DXGI_FORMAT_R10G10B10A2_UNORM: return v::UInt1010102Normalized;
  case DXGI_FORMAT_R11G11B10_FLOAT: return v::FloatRG11B10;
  case DXGI_FORMAT_R8G8B8A8_SNORM: return v::Char4Normalized;
  case DXGI_FORMAT_R8G8B8A8_SINT: return v::Char4;
  case DXGI_FORMAT_R8G8_UINT: return v::UChar2;
  case DXGI_FORMAT_R8G8_SINT: return v::Char2;
  case DXGI_FORMAT_R8G8_SNORM: return v::Char2Normalized;
  case DXGI_FORMAT_R16G16_UINT: return v::UShort2;
  case DXGI_FORMAT_R16G16B16A16_UINT: return v::UShort4;
  case DXGI_FORMAT_R16G16_SINT: return v::Short2;
  case DXGI_FORMAT_R16G16B16A16_SINT: return v::Short4;
  case DXGI_FORMAT_R8_UINT: return v::UChar;
  case DXGI_FORMAT_R8_SINT: return v::Char;
  case DXGI_FORMAT_R8_UNORM: return v::UCharNormalized;
  case DXGI_FORMAT_R8_SNORM: return v::CharNormalized;
  case DXGI_FORMAT_R16_UINT: return v::UShort;
  case DXGI_FORMAT_R16_SINT: return v::Short;
  case DXGI_FORMAT_R16_UNORM: return v::UShortNormalized;
  case DXGI_FORMAT_R16_SNORM: return v::ShortNormalized;
  default: return 0;
  }
}

bool is_depth_format(uint32_t m) {
  return m == mtlfmt::Depth16Unorm || m == mtlfmt::Depth32Float || m == mtlfmt::Depth32Float_Stencil8;
}
bool has_stencil(uint32_t m) { return m == mtlfmt::Depth32Float_Stencil8; }

D3D12_RESOURCE_DESC normalize_desc(const D3D12_RESOURCE_DESC &in) {
  D3D12_RESOURCE_DESC d = in;
  if (d.Dimension == D3D12_RESOURCE_DIMENSION_BUFFER) {
    d.MipLevels = 1;
    if (!d.Alignment) d.Alignment = D3D12_DEFAULT_RESOURCE_PLACEMENT_ALIGNMENT;
    return d;
  }
  if (d.MipLevels == 0) {
    uint64_t m = std::max<uint64_t>(d.Width, d.Height);
    if (d.Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE3D) m = std::max<uint64_t>(m, d.DepthOrArraySize);
    UINT16 levels = 1;
    while (m > 1) { m >>= 1; levels++; }
    d.MipLevels = levels;
  }
  if (!d.Alignment)
    d.Alignment = d.SampleDesc.Count > 1 ? D3D12_DEFAULT_MSAA_RESOURCE_PLACEMENT_ALIGNMENT
                                         : D3D12_DEFAULT_RESOURCE_PLACEMENT_ALIGNMENT;
  return d;
}

// ---- Device ----

HRESULT Device::init() {
  d3dmtl_device_create a = {};
  a.abi_version = D3DMTL_ABI_VERSION;
#ifdef _WIN32
  a.exe_base = (uint64_t)(uintptr_t)GetModuleHandleW(nullptr);
#endif
  if (backend_call(D3DMTL_CALL_DEVICE_CREATE, &a) != D3DMTL_OK) return E_FAIL;
  handle_ = a.device;
  memcpy(name_, a.name, sizeof(name_));
  argument_buffers_tier_ = a.argument_buffers_tier;
  caps_sparse_ = a.supports_placement_sparse != 0;
  caps_rt_ = a.supports_raytracing != 0;
  caps_denoiser_ = a.supports_denoiser != 0;
  luid_.LowPart = 0x4d544c34; // "MTL4"; DXGI's adapter LUID must match this once M1c lands
  D3D12MTL_LOG("device: %s (apple%u, argument buffers tier %u)", name_, a.gpu_family_apple, a.argument_buffers_tier + 1);
  return S_OK;
}

namespace {
std::mutex &device_singleton_lock() {
  static auto *m = new std::mutex;
  return *m;
}
Device *&live_singleton_device() {
  static Device *d = nullptr;
  return d;
}
} // namespace

ULONG STDMETHODCALLTYPE Device::Release() {
  ULONG r = --refs_;
  if (r == 0) {
    {
      std::lock_guard<std::mutex> g(device_singleton_lock());
      if (live_singleton_device() == this) live_singleton_device() = nullptr;
    }
    delete this;
  }
  return r;
}

Device::~Device() {
  if (handle_) {
    d3dmtl_handle_arg a = {handle_};
    backend_call(D3DMTL_CALL_DEVICE_DESTROY, &a);
  }
}

HRESULT STDMETHODCALLTYPE Device::CreateCommandQueue(const D3D12_COMMAND_QUEUE_DESC *pDesc, REFIID riid, void **ppv) {
  if (!pDesc) return E_INVALIDARG;
  return create_object<CommandQueue>(riid, ppv, this, *pDesc);
}

HRESULT STDMETHODCALLTYPE Device::CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE type, REFIID riid, void **ppv) {
  if (ppv) *ppv = nullptr;
  auto *a = new CommandAllocator(this, type);
  if (!ppv) { a->Release(); return S_FALSE; }
  HRESULT hr = a->QueryInterface(riid, ppv);
  a->Release();
  return hr;
}

HRESULT STDMETHODCALLTYPE Device::CreateCommandList(UINT nodeMask, D3D12_COMMAND_LIST_TYPE type,
                                                    ID3D12CommandAllocator *pAllocator, ID3D12PipelineState *pInitialState,
                                                    REFIID riid, void **ppv) {
  if (ppv) *ppv = nullptr;
  if (!pAllocator) return E_INVALIDARG;
  auto *l = new CommandList(this, type);
  l->Reset(pAllocator, pInitialState); // a new list starts open, recording
  if (!ppv) { l->Release(); return S_FALSE; }
  HRESULT hr = l->QueryInterface(riid, ppv);
  l->Release();
  return hr;
}

HRESULT STDMETHODCALLTYPE Device::CreateDescriptorHeap(const D3D12_DESCRIPTOR_HEAP_DESC *pDesc, REFIID riid, void **ppv) {
  if (!pDesc) return E_INVALIDARG;
  return create_object<DescriptorHeap>(riid, ppv, this, *pDesc);
}

UINT STDMETHODCALLTYPE Device::GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE type) {
  return DescriptorHeap::increment(type);
}

void STDMETHODCALLTYPE Device::CreateDepthStencilView(ID3D12Resource *pResource, const D3D12_DEPTH_STENCIL_VIEW_DESC *pDesc,
                                                      D3D12_CPU_DESCRIPTOR_HANDLE dest) {
  auto *d = reinterpret_cast<RtvDescriptor *>(dest.ptr);
  memset(d, 0, sizeof(*d));
  if (!pResource) return;
  auto *r = static_cast<Resource *>(pResource);
  d->texture = r->handle();
  d->resource = r->handle();
  d->mtl_format = r->mtl_format();
  d->layers = r->array_size();
  if (pDesc) {
    d->layers = 1;
    switch (pDesc->ViewDimension) {
    case D3D12_DSV_DIMENSION_TEXTURE1DARRAY: d->layers = pDesc->Texture1DArray.ArraySize; break;
    case D3D12_DSV_DIMENSION_TEXTURE2DARRAY: d->layers = pDesc->Texture2DArray.ArraySize; break;
    case D3D12_DSV_DIMENSION_TEXTURE2DMSARRAY: d->layers = pDesc->Texture2DMSArray.ArraySize; break;
    default: break;
    }
    switch (pDesc->ViewDimension) {
    case D3D12_DSV_DIMENSION_TEXTURE1D: d->level = pDesc->Texture1D.MipSlice; break;
    case D3D12_DSV_DIMENSION_TEXTURE1DARRAY:
      d->level = pDesc->Texture1DArray.MipSlice; d->slice = pDesc->Texture1DArray.FirstArraySlice; break;
    case D3D12_DSV_DIMENSION_TEXTURE2D: d->level = pDesc->Texture2D.MipSlice; break;
    case D3D12_DSV_DIMENSION_TEXTURE2DARRAY:
      d->level = pDesc->Texture2DArray.MipSlice; d->slice = pDesc->Texture2DArray.FirstArraySlice; break;
    case D3D12_DSV_DIMENSION_TEXTURE2DMSARRAY: d->slice = pDesc->Texture2DMSArray.FirstArraySlice; break;
    default: break;
    }
  }
  if (!d->layers || d->slice) d->layers = 1;
}

void STDMETHODCALLTYPE Device::CreateRenderTargetView(ID3D12Resource *pResource, const D3D12_RENDER_TARGET_VIEW_DESC *pDesc,
                                                      D3D12_CPU_DESCRIPTOR_HANDLE dest) {
  auto *d = reinterpret_cast<RtvDescriptor *>(dest.ptr);
  memset(d, 0, sizeof(*d));
  if (!pResource) return; // null descriptor
  auto *r = static_cast<Resource *>(pResource);
  d->texture = r->handle();
  d->resource = r->handle();
  d->mtl_format = r->mtl_format();
  const auto &rd = r->desc();
  auto depth_at = [&](uint32_t level) { return std::max<uint32_t>(1, rd.DepthOrArraySize >> level); };
  d->layers = rd.Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE3D ? depth_at(0) : r->array_size();
  if (pDesc) {
    d->layers = 1;
    switch (pDesc->ViewDimension) {
    case D3D12_RTV_DIMENSION_TEXTURE1DARRAY: d->layers = pDesc->Texture1DArray.ArraySize; break;
    case D3D12_RTV_DIMENSION_TEXTURE2DARRAY: d->layers = pDesc->Texture2DArray.ArraySize; break;
    case D3D12_RTV_DIMENSION_TEXTURE2DMSARRAY: d->layers = pDesc->Texture2DMSArray.ArraySize; break;
    case D3D12_RTV_DIMENSION_TEXTURE3D: {
      uint32_t w = pDesc->Texture3D.WSize, d0 = depth_at(pDesc->Texture3D.MipSlice);
      d->layers = w == UINT(-1) ? d0 - std::min(d0, pDesc->Texture3D.FirstWSlice) : w;
      break;
    }
    default: break;
    }
    switch (pDesc->ViewDimension) {
    case D3D12_RTV_DIMENSION_TEXTURE1D: d->level = pDesc->Texture1D.MipSlice; break;
    case D3D12_RTV_DIMENSION_TEXTURE1DARRAY:
      d->level = pDesc->Texture1DArray.MipSlice; d->slice = pDesc->Texture1DArray.FirstArraySlice; break;
    case D3D12_RTV_DIMENSION_TEXTURE2D: d->level = pDesc->Texture2D.MipSlice; break;
    case D3D12_RTV_DIMENSION_TEXTURE2DARRAY:
      d->level = pDesc->Texture2DArray.MipSlice; d->slice = pDesc->Texture2DArray.FirstArraySlice; break;
    case D3D12_RTV_DIMENSION_TEXTURE2DMSARRAY: d->slice = pDesc->Texture2DMSArray.FirstArraySlice; break;
    case D3D12_RTV_DIMENSION_TEXTURE3D:
      d->level = pDesc->Texture3D.MipSlice; d->slice = pDesc->Texture3D.FirstWSlice; break;
    default: break;
    }
    // A render target view in another format (typically the sRGB twin): render into a texture
    // view of that one level and slice instead.
    uint32_t fmt = pDesc->Format != DXGI_FORMAT_UNKNOWN ? format_info(pDesc->Format).mtl : r->mtl_format();
    if (fmt && fmt != r->mtl_format()) {
      uint32_t type = r->texture_type() == mtltex::Type3D ? mtltex::Type3D : mtltex::Type2D;
      if (d3dmtl_handle v = r->view_handle(fmt, type, d->level, type == mtltex::Type3D ? 0 : d->slice)) {
        d->texture = v;
        d->level = 0;
        if (type != mtltex::Type3D) d->slice = 0;
        else d->layers = std::max<uint32_t>(1, d->layers);
        if (type != mtltex::Type3D) d->layers = 1; // a one-slice view
        d->mtl_format = fmt;
      }
    }
  }
  if (!d->layers) d->layers = 1;
  if (d->layers > 1 && d->slice) {
    static bool once;
    if (!once) { once = true; D3D12MTL_ERR("layered render target view starting at slice %u: only that slice is bound", d->slice); }
    d->layers = 1;
  }
}

HRESULT STDMETHODCALLTYPE Device::CreateCommittedResource(const D3D12_HEAP_PROPERTIES *pHeap, D3D12_HEAP_FLAGS flags,
                                                          const D3D12_RESOURCE_DESC *pDesc, D3D12_RESOURCE_STATES state,
                                                          const D3D12_CLEAR_VALUE *pClear, REFIID riid, void **ppv) {
  if (!pHeap || !pDesc) return E_INVALIDARG;
  return create_object<Resource>(riid, ppv, this, *pHeap, flags, *pDesc);
}

HRESULT STDMETHODCALLTYPE Device::CreateFence(UINT64 initial, D3D12_FENCE_FLAGS flags, REFIID riid, void **ppv) {
  return create_object<Fence>(riid, ppv, this, initial);
}

void STDMETHODCALLTYPE Device::GetCopyableFootprints(const D3D12_RESOURCE_DESC *pDesc, UINT first, UINT num,
                                                     UINT64 base, D3D12_PLACED_SUBRESOURCE_FOOTPRINT *layouts,
                                                     UINT *num_rows, UINT64 *row_sizes, UINT64 *total) {
  D3D12_RESOURCE_DESC d = normalize_desc(*pDesc);
  UINT64 offset = base;
  if (d.Dimension == D3D12_RESOURCE_DIMENSION_BUFFER) {
    if (layouts) {
      layouts[0].Offset = base;
      layouts[0].Footprint = {DXGI_FORMAT_UNKNOWN, (UINT)d.Width, 1, 1, (UINT)d.Width};
    }
    if (num_rows) num_rows[0] = 1;
    if (row_sizes) row_sizes[0] = d.Width;
    if (total) *total = d.Width;
    return;
  }
  FormatInfo fi = format_info(d.Format);
  if (!fi.bytes) {
    D3D12MTL_ERR("GetCopyableFootprints: unsupported format %u", d.Format);
    if (total) *total = UINT64_MAX;
    return;
  }
  UINT array = d.Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE3D ? 1 : d.DepthOrArraySize;
  UINT64 size = 0;
  for (UINT i = 0; i < num; i++) {
    UINT sub = first + i;
    UINT level = sub % d.MipLevels;
    if (sub / d.MipLevels >= array) break;
    UINT w = std::max<UINT>(1, (UINT)(d.Width >> level));
    UINT h = std::max<UINT>(1, d.Height >> level);
    UINT depth = d.Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE3D ? std::max<UINT>(1, d.DepthOrArraySize >> level) : 1;
    UINT bw = (w + fi.block - 1) / fi.block, bh = (h + fi.block - 1) / fi.block; // in blocks
    UINT64 row = (UINT64)bw * fi.bytes;
    UINT pitch = (UINT)((row + D3D12_TEXTURE_DATA_PITCH_ALIGNMENT - 1) & ~(UINT64)(D3D12_TEXTURE_DATA_PITCH_ALIGNMENT - 1));
    offset = (offset + D3D12_TEXTURE_DATA_PLACEMENT_ALIGNMENT - 1) & ~(UINT64)(D3D12_TEXTURE_DATA_PLACEMENT_ALIGNMENT - 1);
    if (layouts) {
      layouts[i].Offset = offset;
      // D3D12 rounds block-compressed footprints up to whole blocks
      layouts[i].Footprint = {d.Format, fi.block > 1 ? bw * fi.block : w, fi.block > 1 ? bh * fi.block : h, depth, pitch};
    }
    h = bh; // rows below are block rows
    if (num_rows) num_rows[i] = h;
    if (row_sizes) row_sizes[i] = row;
    UINT64 sub_size = (UINT64)pitch * h * (depth - 1) + (UINT64)pitch * (h - 1) + row;
    size = offset + sub_size - base;
    offset += (UINT64)pitch * h * depth;
  }
  if (total) *total = size;
}

} // namespace d3d12mtl

// ---- exports ----

using namespace d3d12mtl;

extern "C" D3D12MTL_EXPORT HRESULT WINAPI D3D12CreateDevice(IUnknown *pAdapter, D3D_FEATURE_LEVEL MinimumFeatureLevel, REFIID riid,
                                            void **ppDevice) {
  if (ppDevice) *ppDevice = nullptr;
  log_printf("d3d12mtl: ", "D3D12CreateDevice(adapter %p, minimum feature level %#x)", (void *)pAdapter, MinimumFeatureLevel);
  if (MinimumFeatureLevel > kMaxFeatureLevel) {
    D3D12MTL_ERR("D3D12CreateDevice: feature level %#x requested, %#x is the maximum", MinimumFeatureLevel, kMaxFeatureLevel);
    return E_INVALIDARG;
  }
  // Capability probe (ppDevice == nullptr): avoid constructing/destroying a Metal device + MTL4Compiler.
  if (!ppDevice) return S_FALSE;
  // Singleton per adapter LUID while a live Device exists (matches D3D12 on Windows).
  {
    std::lock_guard<std::mutex> g(device_singleton_lock());
    Device *cur = live_singleton_device();
    if (cur && cur->try_addref()) {
      HRESULT removed = cur->GetDeviceRemovedReason();
      if (FAILED(removed)) {
        cur->Release();
        return removed;
      }
      HRESULT hr = cur->QueryInterface(riid, ppDevice);
      cur->Release();
      return hr;
    }
  }
  auto *obj = new Device;
  HRESULT hr = obj->init();
  if (FAILED(hr)) { obj->Release(); return hr; }
  {
    std::lock_guard<std::mutex> g(device_singleton_lock());
    if (!live_singleton_device()) live_singleton_device() = obj;
  }
  hr = obj->QueryInterface(riid, ppDevice);
  obj->Release();
  return hr;
}

extern "C" D3D12MTL_EXPORT HRESULT WINAPI D3D12GetDebugInterface(REFIID riid, void **ppvDebug) {
  D3D12MTL_LOG("D3D12GetDebugInterface: no debug layer");
  if (ppvDebug) *ppvDebug = nullptr;
  return E_NOINTERFACE;
}

namespace {
// CLSID_D3D12SDKConfiguration & CLSID_D3D12DeviceFactory: defined inline so PE builds do not depend on an external GUID archive.
static constexpr GUID kClsidD3D12SDKConfiguration = {
    0x7cda6aca, 0xa03e, 0x49c8, {0x94, 0x58, 0x03, 0x34, 0xd2, 0x0e, 0x07, 0xce}};
static constexpr GUID kClsidD3D12DeviceFactory = {
    0x114863bf, 0xc386, 0x4aee, {0xb3, 0x9d, 0x8f, 0x0b, 0xbb, 0x06, 0x29, 0x55}};

class DeviceFactory final : public ComObject<ID3D12DeviceFactory, ID3D12DeviceFactory> {
public:
  HRESULT STDMETHODCALLTYPE InitializeFromGlobalState() override { return S_OK; }
  HRESULT STDMETHODCALLTYPE ApplyToGlobalState() override { return S_OK; }
  HRESULT STDMETHODCALLTYPE SetFlags(D3D12_DEVICE_FACTORY_FLAGS flags) override {
    flags_ = flags;
    return S_OK;
  }
  D3D12_DEVICE_FACTORY_FLAGS STDMETHODCALLTYPE GetFlags() override { return flags_; }
  HRESULT STDMETHODCALLTYPE GetConfigurationInterface(REFCLSID clsid, REFIID iid, void **ppv) override {
    return D3D12GetInterface(clsid, iid, ppv);
  }
  HRESULT STDMETHODCALLTYPE EnableExperimentalFeatures(UINT n, const IID *iids, void *configs, UINT *sizes) override {
    return D3D12EnableExperimentalFeatures(n, iids, configs, sizes);
  }
  HRESULT STDMETHODCALLTYPE CreateDevice(IUnknown *adapter, D3D_FEATURE_LEVEL feature_level, REFIID riid,
                                         void **ppvDevice) override {
    if (ppvDevice) *ppvDevice = nullptr;
    if (feature_level > kMaxFeatureLevel) return E_INVALIDARG;
    if (!ppvDevice) return S_FALSE;
    if (flags_ & D3D12_DEVICE_FACTORY_FLAG_DISALLOW_STORING_NEW_DEVICE_AS_SINGLETON) {
      return create_object<Device>(riid, ppvDevice);
    }
    return D3D12CreateDevice(adapter, feature_level, riid, ppvDevice);
  }

private:
  D3D12_DEVICE_FACTORY_FLAGS flags_ = D3D12_DEVICE_FACTORY_FLAG_NONE;
};

class SDKConfiguration final
    : public ComObject<ID3D12SDKConfiguration1, ID3D12SDKConfiguration1, ID3D12SDKConfiguration> {
public:
  HRESULT STDMETHODCALLTYPE SetSDKVersion(UINT version, LPCSTR path) override {
    D3D12MTL_LOG("ID3D12SDKConfiguration::SetSDKVersion(%u, %s): ok", version, path ? path : "(null)");
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE CreateDeviceFactory(UINT version, LPCSTR path, REFIID riid, void **ppvFactory) override {
    if (ppvFactory) *ppvFactory = nullptr;
    if (!ppvFactory) return E_POINTER;
    D3D12MTL_LOG("ID3D12SDKConfiguration1::CreateDeviceFactory(%u, %s): ok", version, path ? path : "(null)");
    auto *fac = new DeviceFactory;
    HRESULT hr = fac->QueryInterface(riid, ppvFactory);
    fac->Release();
    return hr;
  }
  void STDMETHODCALLTYPE FreeUnusedSDKs() override {}
};
} // namespace

// Agility SDK version symbol (619 matches GPTK 4.0b3 d3d12core.dll).
extern "C" D3D12MTL_EXPORT const UINT D3D12SDKVersion = 619;

// Agility SDK configuration (ID3D12SDKConfiguration1) & ID3D12DeviceFactory via D3D12GetInterface.
extern "C" D3D12MTL_EXPORT HRESULT WINAPI D3D12GetInterface(REFCLSID clsid, REFIID riid, void **ppv) {
  if (ppv) *ppv = nullptr;
  if (clsid == kClsidD3D12SDKConfiguration) {
    if (!ppv) return E_POINTER;
    auto *cfg = new SDKConfiguration;
    HRESULT hr = cfg->QueryInterface(riid, ppv);
    cfg->Release();
    return hr;
  }
  if (clsid == kClsidD3D12DeviceFactory) {
    if (!ppv) return E_POINTER;
    auto *fac = new DeviceFactory;
    HRESULT hr = fac->QueryInterface(riid, ppv);
    fac->Release();
    return hr;
  }
  D3D12MTL_LOG("D3D12GetInterface: not supported");
  return E_NOINTERFACE;
}

extern "C" D3D12MTL_EXPORT HRESULT WINAPI D3D12EnableExperimentalFeatures(UINT n, const IID *iids, void *configs,
                                                                         UINT *sizes) {
  D3D12MTL_LOG("D3D12EnableExperimentalFeatures(%u): not supported", n);
  return E_NOINTERFACE;
}

extern "C" D3D12MTL_EXPORT HRESULT WINAPI D3D12CreateRootSignatureDeserializer(const void *, SIZE_T, REFIID, void **ppv) {
  D3D12MTL_ERR("D3D12CreateRootSignatureDeserializer is not implemented yet");
  if (ppv) *ppv = nullptr;
  return E_NOTIMPL;
}

extern "C" D3D12MTL_EXPORT HRESULT WINAPI D3D12CreateVersionedRootSignatureDeserializer(const void *, SIZE_T, REFIID,
                                                                                       void **ppv) {
  D3D12MTL_ERR("D3D12CreateVersionedRootSignatureDeserializer is not implemented yet");
  if (ppv) *ppv = nullptr;
  return E_NOTIMPL;
}

extern "C" D3D12MTL_EXPORT uint64_t d3d12mtl_debug_backend_calls(void) { return g_backend_calls.load(); }
