// d3d12mtl — newer ID3D12Device methods (Device1..9), heaps and placed resources, pipeline
// state streams. SPDX-License-Identifier: LGPL-2.1-or-later
#include "frontend.hpp"
#include "../common/formats.hpp"

#include <algorithm>
#include <thread>
#include <vector>

namespace d3d12mtl {

namespace {

D3D12_RESOURCE_DESC from_desc1(const D3D12_RESOURCE_DESC1 &d) {
  D3D12_RESOURCE_DESC r = {};
  r.Dimension = d.Dimension;
  r.Alignment = d.Alignment;
  r.Width = d.Width;
  r.Height = d.Height;
  r.DepthOrArraySize = d.DepthOrArraySize;
  r.MipLevels = d.MipLevels;
  r.Format = d.Format;
  r.SampleDesc = d.SampleDesc;
  r.Layout = d.Layout;
  r.Flags = d.Flags;
  return r;
}

constexpr UINT64 align_up(UINT64 v, UINT64 a) { return (v + a - 1) & ~(a - 1); }

} // namespace

// ---- Heap: placed resources get their own memory for now ----
//
// D3D12 heaps let resources alias memory. With D3D12MTL_HEAP_ALIAS=1 an ID3D12Heap is an MTLHeap of
// placement type and placed resources go to their offsets in it, aliasing as in D3D12 (Unreal's
// transient allocator relies on that). Otherwise (the default) placed resources are created like
// committed ones, each with its own memory, and overlapping ones do not alias.
bool heap_alias() {
  static const bool on = getenv_any("D3D12MTL_HEAP_ALIAS") && getenv_any("D3D12MTL_HEAP_ALIAS")[0] == '1';
  return on;
}

Heap::Heap(Device *device, const D3D12_HEAP_DESC &desc) : ComObject(device), desc_(desc) {}

Heap::~Heap() {
  if (heap_) {
    d3dmtl_resource_destroy a = {device()->handle(), heap_};
    backend_call(D3DMTL_CALL_RESOURCE_DESTROY, &a);
  }
}

HRESULT Heap::init() {
  if (getenv_any("D3D12MTL_TRACE_PLACED"))
    D3D12MTL_ERR("heap %p: %llu bytes, type %u, flags %#x, alignment %llu", (void *)this, (unsigned long long)desc_.SizeInBytes,
                 desc_.Properties.Type, (unsigned)desc_.Flags, (unsigned long long)desc_.Alignment);
  if (!heap_alias()) return S_OK;
  const D3D12_HEAP_PROPERTIES &p = desc_.Properties;
  bool cpu_visible = p.Type == D3D12_HEAP_TYPE_UPLOAD || p.Type == D3D12_HEAP_TYPE_READBACK ||
                     (p.Type == D3D12_HEAP_TYPE_CUSTOM && p.CPUPageProperty != D3D12_CPU_PAGE_PROPERTY_NOT_AVAILABLE);
  d3dmtl_heap_create a = {};
  a.device = device()->handle();
  a.size = std::max<UINT64>(desc_.SizeInBytes, 65536);
  a.storage = cpu_visible ? D3DMTL_STORAGE_SHARED : D3DMTL_STORAGE_PRIVATE;
  if (backend_call(D3DMTL_CALL_HEAP_CREATE, &a) != D3DMTL_OK) {
    D3D12MTL_ERR("heap of %llu bytes: MTLHeap creation failed", (unsigned long long)a.size);
    return E_OUTOFMEMORY;
  }
  heap_ = a.heap;
  return S_OK;
}

HRESULT STDMETHODCALLTYPE Device::CreateHeap(const D3D12_HEAP_DESC *desc, REFIID riid, void **ppv) {
  if (!desc) return E_INVALIDARG;
  if (ppv) *ppv = nullptr;
  auto *h = new Heap(this, *desc);
  if (HRESULT hr = h->init(); FAILED(hr)) { h->Release(); return hr; }
  if (!ppv) { h->Release(); return S_FALSE; }
  HRESULT hr = h->QueryInterface(riid, ppv);
  h->Release();
  return hr;
}

HRESULT STDMETHODCALLTYPE Device::CreateHeap1(const D3D12_HEAP_DESC *desc, ID3D12ProtectedResourceSession *, REFIID riid,
                                              void **ppv) {
  return CreateHeap(desc, riid, ppv);
}

HRESULT STDMETHODCALLTYPE Device::CreatePlacedResource(ID3D12Heap *heap, UINT64 offset, const D3D12_RESOURCE_DESC *desc,
                                                       D3D12_RESOURCE_STATES state, const D3D12_CLEAR_VALUE *clear,
                                                       REFIID riid, void **ppv) {
  if (!heap || !desc) return E_INVALIDARG;
  Heap *h = static_cast<Heap *>(heap);
  // D3D12MTL_TRACE_PLACED=1 (debugging): every placed resource, its heap and the result.
  static const bool trace = getenv_any("D3D12MTL_TRACE_PLACED") != nullptr;
  static bool once;
  if (!once) {
    once = true;
    D3D12MTL_LOG(h->mtl_heap() ? "placed resources alias in MTLHeaps (D3D12MTL_HEAP_ALIAS)" : "placed resources get their own memory (no aliasing)");
  }
  const D3D12_HEAP_DESC &hd = h->desc();
  Placement place;
  if (h->mtl_heap()) place = {h->mtl_heap(), offset, heap};
  HRESULT hr = create_object<Resource>(riid, ppv, this, hd.Properties, hd.Flags, *desc, place);
  if (trace)
    D3D12MTL_ERR("placed: heap %p (%llu bytes, flags %#x) offset %llu: dim %u %llux%ux%u fmt %u mips %u flags %#x -> %#lx",
                 (void *)heap, (unsigned long long)hd.SizeInBytes, (unsigned)hd.Flags, (unsigned long long)offset, desc->Dimension,
                 (unsigned long long)desc->Width, desc->Height, desc->DepthOrArraySize, desc->Format, desc->MipLevels,
                 (unsigned)desc->Flags, (unsigned long)hr);
  return hr;
}

HRESULT STDMETHODCALLTYPE Device::CreatePlacedResource1(ID3D12Heap *heap, UINT64 offset, const D3D12_RESOURCE_DESC1 *desc,
                                                        D3D12_RESOURCE_STATES state, const D3D12_CLEAR_VALUE *clear,
                                                        REFIID riid, void **ppv) {
  if (!desc) return E_INVALIDARG;
  D3D12_RESOURCE_DESC d = from_desc1(*desc);
  return CreatePlacedResource(heap, offset, &d, state, clear, riid, ppv);
}

HRESULT STDMETHODCALLTYPE Device::CreateCommittedResource1(const D3D12_HEAP_PROPERTIES *heap, D3D12_HEAP_FLAGS flags,
                                                           const D3D12_RESOURCE_DESC *desc, D3D12_RESOURCE_STATES state,
                                                           const D3D12_CLEAR_VALUE *clear, ID3D12ProtectedResourceSession *,
                                                           REFIID riid, void **ppv) {
  return CreateCommittedResource(heap, flags, desc, state, clear, riid, ppv);
}

HRESULT STDMETHODCALLTYPE Device::CreateCommittedResource2(const D3D12_HEAP_PROPERTIES *heap, D3D12_HEAP_FLAGS flags,
                                                           const D3D12_RESOURCE_DESC1 *desc, D3D12_RESOURCE_STATES state,
                                                           const D3D12_CLEAR_VALUE *clear, ID3D12ProtectedResourceSession *,
                                                           REFIID riid, void **ppv) {
  if (!desc) return E_INVALIDARG;
  D3D12_RESOURCE_DESC d = from_desc1(*desc);
  return CreateCommittedResource(heap, flags, &d, state, clear, riid, ppv);
}

void STDMETHODCALLTYPE Device::GetCopyableFootprints1(const D3D12_RESOURCE_DESC1 *desc, UINT first, UINT num, UINT64 base,
                                                      D3D12_PLACED_SUBRESOURCE_FOOTPRINT *layouts, UINT *rows,
                                                      UINT64 *row_sizes, UINT64 *total) {
  D3D12_RESOURCE_DESC d = from_desc1(*desc);
  GetCopyableFootprints(&d, first, num, base, layouts, rows, row_sizes, total);
}

// Size and alignment D3D12 would give a resource in a heap: an estimate from the copy footprint
// (Apple GPUs choose their own layouts; what matters to engines is a consistent, large-enough
// number aligned to 64 KB).
D3D12_RESOURCE_ALLOCATION_INFO Device::allocation_info(UINT n, const D3D12_RESOURCE_DESC *descs,
                                                       D3D12_RESOURCE_ALLOCATION_INFO1 *each) {
  D3D12_RESOURCE_ALLOCATION_INFO total = {0, D3D12_DEFAULT_RESOURCE_PLACEMENT_ALIGNMENT};
  for (UINT i = 0; i < n; i++) {
    D3D12_RESOURCE_DESC d = normalize_desc(descs[i]);
    UINT64 align = d.Alignment ? d.Alignment : D3D12_DEFAULT_RESOURCE_PLACEMENT_ALIGNMENT;
    UINT64 size;
    if (d.Dimension == D3D12_RESOURCE_DIMENSION_BUFFER) {
      size = d.Width;
    } else {
      UINT subs = d.MipLevels * (d.Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE3D ? 1 : d.DepthOrArraySize);
      UINT64 bytes = 0;
      GetCopyableFootprints(&d, 0, subs, 0, nullptr, nullptr, nullptr, &bytes);
      size = bytes == UINT64_MAX ? d.Width * d.Height * 16 : bytes;
      size *= std::max<UINT>(1, d.SampleDesc.Count);
      // Placed textures go into MTLHeaps: Metal's own size and alignment (compression metadata, tiling).
      uint64_t msize = 0, malign = 0;
      if (heap_alias() && texture_heap_size(this, d, &msize, &malign)) {
        size = std::max<UINT64>(size, msize);
        align = std::max<UINT64>(align, malign);
      }
    }
    size = align_up(std::max<UINT64>(size, 1), align);
    static const bool trace = getenv_any("D3D12MTL_TRACE_PLACED") != nullptr;
    if (trace)
      D3D12MTL_ERR("allocation info: dim %u %llux%ux%u fmt %u mips %u flags %#x align %llu -> %llu bytes, alignment %llu", d.Dimension,
                   (unsigned long long)d.Width, d.Height, d.DepthOrArraySize, d.Format, d.MipLevels, (unsigned)d.Flags,
                   (unsigned long long)d.Alignment, (unsigned long long)size, (unsigned long long)align);
    UINT64 offset = align_up(total.SizeInBytes, align);
    if (each) each[i] = {offset, align, size};
    total.SizeInBytes = offset + size;
    total.Alignment = std::max(total.Alignment, align);
  }
  return total;
}

#if defined(_MSC_VER) || !defined(_WIN32)
D3D12_RESOURCE_ALLOCATION_INFO STDMETHODCALLTYPE Device::GetResourceAllocationInfo(UINT, UINT n, const D3D12_RESOURCE_DESC *d) {
  return allocation_info(n, d, nullptr);
}
D3D12_RESOURCE_ALLOCATION_INFO STDMETHODCALLTYPE Device::GetResourceAllocationInfo1(UINT, UINT n, const D3D12_RESOURCE_DESC *d,
                                                                                    D3D12_RESOURCE_ALLOCATION_INFO1 *e) {
  return allocation_info(n, d, e);
}
#else
D3D12_RESOURCE_ALLOCATION_INFO *STDMETHODCALLTYPE Device::GetResourceAllocationInfo(D3D12_RESOURCE_ALLOCATION_INFO *r, UINT,
                                                                                    UINT n, const D3D12_RESOURCE_DESC *d) {
  *r = allocation_info(n, d, nullptr);
  return r;
}
D3D12_RESOURCE_ALLOCATION_INFO *STDMETHODCALLTYPE Device::GetResourceAllocationInfo1(D3D12_RESOURCE_ALLOCATION_INFO *r, UINT,
                                                                                     UINT n, const D3D12_RESOURCE_DESC *d,
                                                                                     D3D12_RESOURCE_ALLOCATION_INFO1 *e) {
  *r = allocation_info(n, d, e);
  return r;
}
#endif

HRESULT STDMETHODCALLTYPE Device::CreateCommandList1(UINT nodeMask, D3D12_COMMAND_LIST_TYPE type, D3D12_COMMAND_LIST_FLAGS,
                                                     REFIID riid, void **ppv) {
  // Like CreateCommandList, but the list starts closed and needs no allocator.
  if (ppv) *ppv = nullptr;
  auto *l = new CommandList(this, type);
  l->Close();
  if (!ppv) { l->Release(); return S_FALSE; }
  HRESULT hr = l->QueryInterface(riid, ppv);
  l->Release();
  return hr;
}

// Residency is managed by the device's MTLResidencySet: everything is resident.
HRESULT STDMETHODCALLTYPE Device::MakeResident(UINT, ID3D12Pageable *const *) { return S_OK; }
HRESULT STDMETHODCALLTYPE Device::Evict(UINT, ID3D12Pageable *const *) { return S_OK; }
HRESULT STDMETHODCALLTYPE Device::SetResidencyPriority(UINT, ID3D12Pageable *const *, const D3D12_RESIDENCY_PRIORITY *) { return S_OK; }
HRESULT STDMETHODCALLTYPE Device::EnqueueMakeResident(D3D12_RESIDENCY_FLAGS, UINT, ID3D12Pageable *const *, ID3D12Fence *fence,
                                                      UINT64 value) {
  return fence ? fence->Signal(value) : S_OK;
}

HRESULT STDMETHODCALLTYPE Device::SetEventOnMultipleFenceCompletion(ID3D12Fence *const *fences, const UINT64 *values, UINT n,
                                                                    D3D12_MULTIPLE_FENCE_WAIT_FLAGS flags, HANDLE event) {
  bool any = flags & D3D12_MULTIPLE_FENCE_WAIT_FLAG_ANY;
  std::vector<std::pair<Fence *, UINT64>> waits;
  for (UINT i = 0; i < n; i++) {
    auto *f = static_cast<Fence *>(fences[i]);
    f->AddRef();
    waits.emplace_back(f, values[i]);
  }
  auto wait = [waits, any]() {
    for (;;) {
      bool all_done = true, one_done = false;
      for (auto &w : waits) {
        bool done = w.first->GetCompletedValue() >= w.second;
        all_done &= done;
        one_done |= done;
      }
      if (any ? one_done : all_done) break;
      // Block on the first pending fence for a short while, then re-check them all.
      for (auto &w : waits)
        if (w.first->GetCompletedValue() < w.second) { w.first->wait(w.second, 2); break; }
    }
    for (auto &w : waits) w.first->Release();
  };
  if (!event) {
    wait();
    return S_OK;
  }
#ifdef _WIN32
  std::thread([wait, event]() {
    wait();
    SetEvent(event);
  }).detach();
  return S_OK;
#else
  for (auto &w : waits) w.first->Release();
  return E_NOTIMPL;
#endif
}

// ---- pipeline state streams (ID3D12Device2::CreatePipelineState) ----
//
// The stream is a sequence of subobjects laid out like d3dx12's CD3DX12_PIPELINE_STATE_STREAM_SUBOBJECT:
//   struct alignas(void*) { D3D12_PIPELINE_STATE_SUBOBJECT_TYPE type; Inner inner; };
// so each subobject's inner value starts at the type rounded up to the inner type's alignment,
// and the next subobject starts at the end rounded up to pointer size.

namespace {
using RootSignaturePtr = ID3D12RootSignature *;
template <class T> constexpr size_t inner_offset() { return (sizeof(D3D12_PIPELINE_STATE_SUBOBJECT_TYPE) + alignof(T) - 1) & ~(alignof(T) - 1); }
template <class T> constexpr size_t subobject_size() {
  return (inner_offset<T>() + sizeof(T) + sizeof(void *) - 1) & ~(sizeof(void *) - 1);
}

D3D12_DEPTH_STENCIL_DESC ds_from1(const D3D12_DEPTH_STENCIL_DESC1 &d) {
  return {d.DepthEnable, d.DepthWriteMask, d.DepthFunc, d.StencilEnable, d.StencilReadMask, d.StencilWriteMask, d.FrontFace, d.BackFace};
}
D3D12_DEPTH_STENCIL_DESC ds_from2(const D3D12_DEPTH_STENCIL_DESC2 &d) {
  D3D12_DEPTH_STENCIL_DESC r = {};
  r.DepthEnable = d.DepthEnable;
  r.DepthWriteMask = d.DepthWriteMask;
  r.DepthFunc = d.DepthFunc;
  r.StencilEnable = d.StencilEnable;
  r.StencilReadMask = (UINT8)d.FrontFace.StencilReadMask;
  r.StencilWriteMask = (UINT8)d.FrontFace.StencilWriteMask;
  r.FrontFace = {d.FrontFace.StencilFailOp, d.FrontFace.StencilDepthFailOp, d.FrontFace.StencilPassOp, d.FrontFace.StencilFunc};
  r.BackFace = {d.BackFace.StencilFailOp, d.BackFace.StencilDepthFailOp, d.BackFace.StencilPassOp, d.BackFace.StencilFunc};
  return r;
}
template <class R> D3D12_RASTERIZER_DESC rs_from(const R &d) {
  D3D12_RASTERIZER_DESC r = {};
  r.FillMode = d.FillMode;
  r.CullMode = d.CullMode;
  r.FrontCounterClockwise = d.FrontCounterClockwise;
  r.DepthBias = (INT)d.DepthBias;
  r.DepthBiasClamp = d.DepthBiasClamp;
  r.SlopeScaledDepthBias = d.SlopeScaledDepthBias;
  r.DepthClipEnable = d.DepthClipEnable;
  r.ForcedSampleCount = d.ForcedSampleCount;
  r.ConservativeRaster = d.ConservativeRaster;
  return r;
}
} // namespace

HRESULT STDMETHODCALLTYPE Device::CreatePipelineState(const D3D12_PIPELINE_STATE_STREAM_DESC *desc, REFIID riid, void **ppv) {
  if (ppv) *ppv = nullptr;
  if (!desc || !desc->pPipelineStateSubobjectStream) return E_INVALIDARG;
  D3D12_GRAPHICS_PIPELINE_STATE_DESC g = {};
  D3D12_COMPUTE_PIPELINE_STATE_DESC c = {};
  g.SampleMask = UINT_MAX;
  g.SampleDesc.Count = 1;
  g.RasterizerState = {D3D12_FILL_MODE_SOLID, D3D12_CULL_MODE_BACK, FALSE, 0, 0, 0, TRUE, FALSE, FALSE, 0,
                       D3D12_CONSERVATIVE_RASTERIZATION_MODE_OFF};
  g.DepthStencilState.DepthEnable = TRUE;
  g.DepthStencilState.DepthWriteMask = D3D12_DEPTH_WRITE_MASK_ALL;
  g.DepthStencilState.DepthFunc = D3D12_COMPARISON_FUNC_LESS;
  for (auto &rt : g.BlendState.RenderTarget) {
    rt.SrcBlend = rt.SrcBlendAlpha = D3D12_BLEND_ONE;
    rt.DestBlend = rt.DestBlendAlpha = D3D12_BLEND_ZERO;
    rt.BlendOp = rt.BlendOpAlpha = D3D12_BLEND_OP_ADD;
    rt.LogicOp = D3D12_LOGIC_OP_NOOP;
    rt.RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
  }
  bool compute = false, mesh = false;

  const uint8_t *p = static_cast<const uint8_t *>(desc->pPipelineStateSubobjectStream);
  const uint8_t *end = p + desc->SizeInBytes;
  while (p < end) {
    auto type = *reinterpret_cast<const D3D12_PIPELINE_STATE_SUBOBJECT_TYPE *>(p);
    size_t step = 0;
#define SUB(T, assign)                                                                             \
  {                                                                                                \
    const T &v = *reinterpret_cast<const T *>(p + inner_offset<T>());                              \
    assign;                                                                                        \
    step = subobject_size<T>();                                                                    \
    break;                                                                                         \
  }
    switch (type) {
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_ROOT_SIGNATURE: SUB(RootSignaturePtr, g.pRootSignature = c.pRootSignature = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VS: SUB(D3D12_SHADER_BYTECODE, g.VS = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PS: SUB(D3D12_SHADER_BYTECODE, g.PS = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DS: SUB(D3D12_SHADER_BYTECODE, g.DS = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_HS: SUB(D3D12_SHADER_BYTECODE, g.HS = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_GS: SUB(D3D12_SHADER_BYTECODE, g.GS = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_CS: SUB(D3D12_SHADER_BYTECODE, c.CS = v; compute = v.BytecodeLength > 0)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_AS: SUB(D3D12_SHADER_BYTECODE, (void)v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_MS: SUB(D3D12_SHADER_BYTECODE, mesh = v.BytecodeLength > 0)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_STREAM_OUTPUT: SUB(D3D12_STREAM_OUTPUT_DESC, g.StreamOutput = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_BLEND: SUB(D3D12_BLEND_DESC, g.BlendState = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_SAMPLE_MASK: SUB(UINT, g.SampleMask = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RASTERIZER: SUB(D3D12_RASTERIZER_DESC, g.RasterizerState = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RASTERIZER1: SUB(D3D12_RASTERIZER_DESC1, g.RasterizerState = rs_from(v))
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RASTERIZER2: SUB(D3D12_RASTERIZER_DESC2, g.RasterizerState = rs_from(v))
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL: SUB(D3D12_DEPTH_STENCIL_DESC, g.DepthStencilState = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL1: SUB(D3D12_DEPTH_STENCIL_DESC1, g.DepthStencilState = ds_from1(v))
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL2: SUB(D3D12_DEPTH_STENCIL_DESC2, g.DepthStencilState = ds_from2(v))
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_INPUT_LAYOUT: SUB(D3D12_INPUT_LAYOUT_DESC, g.InputLayout = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_IB_STRIP_CUT_VALUE: SUB(D3D12_INDEX_BUFFER_STRIP_CUT_VALUE, g.IBStripCutValue = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PRIMITIVE_TOPOLOGY: SUB(D3D12_PRIMITIVE_TOPOLOGY_TYPE, g.PrimitiveTopologyType = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RENDER_TARGET_FORMATS:
      SUB(D3D12_RT_FORMAT_ARRAY, g.NumRenderTargets = v.NumRenderTargets;
          for (UINT i = 0; i < 8; i++) g.RTVFormats[i] = v.RTFormats[i])
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL_FORMAT: SUB(DXGI_FORMAT, g.DSVFormat = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_SAMPLE_DESC: SUB(DXGI_SAMPLE_DESC, g.SampleDesc = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_NODE_MASK: SUB(UINT, g.NodeMask = c.NodeMask = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_CACHED_PSO: SUB(D3D12_CACHED_PIPELINE_STATE, (void)v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_FLAGS: SUB(D3D12_PIPELINE_STATE_FLAGS, g.Flags = c.Flags = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VIEW_INSTANCING: SUB(D3D12_VIEW_INSTANCING_DESC, (void)v)
    default:
      D3D12MTL_ERR("CreatePipelineState: subobject type %u not supported", type);
      return E_INVALIDARG;
    }
#undef SUB
    p += step;
  }
  if (mesh) {
    D3D12MTL_ERR("CreatePipelineState: mesh shader pipelines are not implemented yet (M5)");
    return E_NOTIMPL;
  }
  if (compute) return create_object<PipelineState>(riid, ppv, this, c);
  return create_object<PipelineState>(riid, ppv, this, g);
}

} // namespace d3d12mtl
