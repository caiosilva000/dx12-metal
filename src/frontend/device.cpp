// d3d12mtl — SPDX-License-Identifier: LGPL-2.1-or-later
#include "frontend.hpp"
#include "../common/formats.hpp"

#include <algorithm>

namespace d3d12mtl {

std::atomic<uint64_t> g_backend_calls{0};

FormatInfo format_info(DXGI_FORMAT f) {
  namespace m = mtlfmt;
  switch (f) {
  case DXGI_FORMAT_R8G8B8A8_TYPELESS:
  case DXGI_FORMAT_R8G8B8A8_UNORM: return {m::RGBA8Unorm, 4};
  case DXGI_FORMAT_R8G8B8A8_UNORM_SRGB: return {m::RGBA8Unorm_sRGB, 4};
  case DXGI_FORMAT_R8G8B8A8_UINT: return {m::RGBA8Uint, 4};
  case DXGI_FORMAT_B8G8R8A8_TYPELESS:
  case DXGI_FORMAT_B8G8R8A8_UNORM: return {m::BGRA8Unorm, 4};
  case DXGI_FORMAT_B8G8R8A8_UNORM_SRGB: return {m::BGRA8Unorm_sRGB, 4};
  case DXGI_FORMAT_R10G10B10A2_TYPELESS:
  case DXGI_FORMAT_R10G10B10A2_UNORM: return {m::RGB10A2Unorm, 4};
  case DXGI_FORMAT_R11G11B10_FLOAT: return {m::RG11B10Float, 4};
  case DXGI_FORMAT_R16G16B16A16_TYPELESS:
  case DXGI_FORMAT_R16G16B16A16_FLOAT: return {m::RGBA16Float, 8};
  case DXGI_FORMAT_R32G32B32A32_TYPELESS:
  case DXGI_FORMAT_R32G32B32A32_FLOAT: return {m::RGBA32Float, 16};
  case DXGI_FORMAT_R32G32_FLOAT: return {m::RG32Float, 8};
  case DXGI_FORMAT_R16G16_FLOAT: return {m::RG16Float, 4};
  case DXGI_FORMAT_R32_TYPELESS:
  case DXGI_FORMAT_R32_FLOAT: return {m::R32Float, 4};
  case DXGI_FORMAT_R32_UINT: return {m::R32Uint, 4};
  case DXGI_FORMAT_R16_FLOAT: return {m::R16Float, 2};
  case DXGI_FORMAT_R8G8_UNORM: return {m::RG8Unorm, 2};
  case DXGI_FORMAT_R8_UNORM: return {m::R8Unorm, 1};
  case DXGI_FORMAT_R8_UINT: return {m::R8Uint, 1};
  case DXGI_FORMAT_D32_FLOAT: return {m::Depth32Float, 4};
  case DXGI_FORMAT_D16_UNORM: return {m::Depth16Unorm, 2};
  // Apple GPUs have no 24-bit depth: D24S8 becomes D32S8 (8 bytes in copies: the depth
  // plane alone is what copies see on Metal; planes are handled in M2).
  case DXGI_FORMAT_D24_UNORM_S8_UINT:
  case DXGI_FORMAT_R24G8_TYPELESS:
  case DXGI_FORMAT_R32G8X24_TYPELESS:
  case DXGI_FORMAT_D32_FLOAT_S8X24_UINT: return {m::Depth32Float_Stencil8, 4};
  case DXGI_FORMAT_R16_TYPELESS:
  case DXGI_FORMAT_R16_UNORM: return {m::Depth16Unorm, 2};
  default: return {0, 0};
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
  if (backend_call(D3DMTL_CALL_DEVICE_CREATE, &a) != D3DMTL_OK) return E_FAIL;
  handle_ = a.device;
  memcpy(name_, a.name, sizeof(name_));
  argument_buffers_tier_ = a.argument_buffers_tier;
  luid_.LowPart = 0x4d544c34; // "MTL4"; DXGI's adapter LUID must match this once M1c lands
  D3D12MTL_LOG("device: %s (apple%u, argument buffers tier %u)", name_, a.gpu_family_apple, a.argument_buffers_tier + 1);
  return S_OK;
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
  d->mtl_format = r->mtl_format();
  if (pDesc) {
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
}

void STDMETHODCALLTYPE Device::CreateRenderTargetView(ID3D12Resource *pResource, const D3D12_RENDER_TARGET_VIEW_DESC *pDesc,
                                                      D3D12_CPU_DESCRIPTOR_HANDLE dest) {
  auto *d = reinterpret_cast<RtvDescriptor *>(dest.ptr);
  memset(d, 0, sizeof(*d));
  if (!pResource) return; // null descriptor
  auto *r = static_cast<Resource *>(pResource);
  d->texture = r->handle();
  d->mtl_format = r->mtl_format();
  if (pDesc) {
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
    if (pDesc->Format != DXGI_FORMAT_UNKNOWN && format_info(pDesc->Format).mtl != r->mtl_format())
      D3D12MTL_ERR("RTV with a format that differs from its resource needs a texture view (not yet)");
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
    UINT64 row = (UINT64)w * fi.bytes;
    UINT pitch = (UINT)((row + D3D12_TEXTURE_DATA_PITCH_ALIGNMENT - 1) & ~(UINT64)(D3D12_TEXTURE_DATA_PITCH_ALIGNMENT - 1));
    offset = (offset + D3D12_TEXTURE_DATA_PLACEMENT_ALIGNMENT - 1) & ~(UINT64)(D3D12_TEXTURE_DATA_PLACEMENT_ALIGNMENT - 1);
    if (layouts) {
      layouts[i].Offset = offset;
      layouts[i].Footprint = {d.Format, w, h, depth, pitch};
    }
    if (num_rows) num_rows[i] = h;
    if (row_sizes) row_sizes[i] = row;
    UINT64 sub_size = (UINT64)pitch * h * (depth - 1) + (UINT64)pitch * (h - 1) + row;
    size = offset + sub_size - base;
    offset += (UINT64)pitch * h * depth;
  }
  if (total) *total = size;
}

HRESULT STDMETHODCALLTYPE Device::CheckFeatureSupport(D3D12_FEATURE feature, void *data, UINT size) {
  // Conservative until M2/M3 prove the features. Each answer here is a promise to games.
  switch (feature) {
  case D3D12_FEATURE_D3D12_OPTIONS: {
    if (size != sizeof(D3D12_FEATURE_DATA_D3D12_OPTIONS)) return E_INVALIDARG;
    auto *o = static_cast<D3D12_FEATURE_DATA_D3D12_OPTIONS *>(data);
    memset(o, 0, sizeof(*o));
    o->ResourceBindingTier = D3D12_RESOURCE_BINDING_TIER_2;
    o->TiledResourcesTier = D3D12_TILED_RESOURCES_TIER_NOT_SUPPORTED;
    o->ResourceHeapTier = D3D12_RESOURCE_HEAP_TIER_2;
    o->ConservativeRasterizationTier = D3D12_CONSERVATIVE_RASTERIZATION_TIER_NOT_SUPPORTED;
    o->CrossNodeSharingTier = D3D12_CROSS_NODE_SHARING_TIER_NOT_SUPPORTED;
    o->MaxGPUVirtualAddressBitsPerResource = 40;
    return S_OK;
  }
  case D3D12_FEATURE_ARCHITECTURE: {
    if (size != sizeof(D3D12_FEATURE_DATA_ARCHITECTURE)) return E_INVALIDARG;
    auto *a = static_cast<D3D12_FEATURE_DATA_ARCHITECTURE *>(data);
    if (a->NodeIndex != 0) return E_INVALIDARG;
    a->TileBasedRenderer = TRUE;
    a->UMA = TRUE;
    a->CacheCoherentUMA = TRUE;
    return S_OK;
  }
  case D3D12_FEATURE_FEATURE_LEVELS: {
    if (size != sizeof(D3D12_FEATURE_DATA_FEATURE_LEVELS)) return E_INVALIDARG;
    auto *f = static_cast<D3D12_FEATURE_DATA_FEATURE_LEVELS *>(data);
    f->MaxSupportedFeatureLevel = D3D_FEATURE_LEVEL_11_0;
    for (UINT i = 0; i < f->NumFeatureLevels; i++)
      if (f->pFeatureLevelsRequested[i] <= D3D_FEATURE_LEVEL_11_1)
        f->MaxSupportedFeatureLevel = std::max(f->MaxSupportedFeatureLevel, f->pFeatureLevelsRequested[i]);
    return S_OK;
  }
  case D3D12_FEATURE_SHADER_MODEL: {
    if (size != sizeof(D3D12_FEATURE_DATA_SHADER_MODEL)) return E_INVALIDARG;
    auto *s = static_cast<D3D12_FEATURE_DATA_SHADER_MODEL *>(data);
    s->HighestShaderModel = std::min(s->HighestShaderModel, D3D_SHADER_MODEL_6_0);
    return S_OK;
  }
  case D3D12_FEATURE_FORMAT_SUPPORT: {
    if (size != sizeof(D3D12_FEATURE_DATA_FORMAT_SUPPORT)) return E_INVALIDARG;
    auto *s = static_cast<D3D12_FEATURE_DATA_FORMAT_SUPPORT *>(data);
    FormatInfo fi = format_info(s->Format);
    s->Support1 = D3D12_FORMAT_SUPPORT1_NONE;
    s->Support2 = D3D12_FORMAT_SUPPORT2_NONE;
    if (!fi.mtl) return E_FAIL;
    s->Support1 = D3D12_FORMAT_SUPPORT1_TEXTURE2D | D3D12_FORMAT_SUPPORT1_RENDER_TARGET;
    return S_OK;
  }
  default:
    D3D12MTL_LOG("CheckFeatureSupport: feature %u not answered", feature);
    return E_INVALIDARG;
  }
}

} // namespace d3d12mtl

// ---- exports ----

using namespace d3d12mtl;

extern "C" D3D12MTL_EXPORT HRESULT WINAPI D3D12CreateDevice(IUnknown *pAdapter, D3D_FEATURE_LEVEL MinimumFeatureLevel, REFIID riid,
                                            void **ppDevice) {
  if (ppDevice) *ppDevice = nullptr;
  if (MinimumFeatureLevel > D3D_FEATURE_LEVEL_11_1) {
    D3D12MTL_ERR("D3D12CreateDevice: feature level %#x requested, 11_1 is the maximum so far", MinimumFeatureLevel);
    return E_INVALIDARG;
  }
  // pAdapter is ignored: there is exactly one Metal device. M1c matches it to DXMT's DXGI adapter.
  return create_object<Device>(riid, ppDevice);
}

extern "C" D3D12MTL_EXPORT HRESULT WINAPI D3D12GetDebugInterface(REFIID riid, void **ppvDebug) {
  if (ppvDebug) *ppvDebug = nullptr;
  return E_NOINTERFACE;
}

extern "C" D3D12MTL_EXPORT uint64_t d3d12mtl_debug_backend_calls(void) { return g_backend_calls.load(); }
