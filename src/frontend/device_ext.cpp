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
  bool compute = false;
  D3D12_SHADER_BYTECODE as = {}, ms = {};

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
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_AS: SUB(D3D12_SHADER_BYTECODE, as = v)
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_MS: SUB(D3D12_SHADER_BYTECODE, ms = v)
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
  if (ms.pShaderBytecode && ms.BytecodeLength) return create_object<PipelineState>(riid, ppv, this, g, as, ms);
  if (compute) return create_object<PipelineState>(riid, ppv, this, c);
  return create_object<PipelineState>(riid, ppv, this, g);
}


// ---- ID3D12Device10: castable formats ----

namespace {
// A resource made by the committed/placed/reserved paths that need flags set before init().
HRESULT make_resource(Device *dev, const D3D12_HEAP_PROPERTIES &heap, D3D12_HEAP_FLAGS flags, const D3D12_RESOURCE_DESC &desc,
                      const Placement &place, bool force_view, bool sparse, REFIID riid, void **ppv) {
  if (ppv) *ppv = nullptr;
  auto *r = new Resource(dev, heap, flags, desc, place);
  r->force_format_view = force_view;
  r->sparse = sparse;
  if (HRESULT hr = r->init(); FAILED(hr)) { r->Release(); return hr; }
  if (!ppv) { r->Release(); return S_FALSE; }
  HRESULT hr = r->QueryInterface(riid, ppv);
  r->Release();
  return hr;
}
} // namespace

HRESULT STDMETHODCALLTYPE Device::CreateCommittedResource3(const D3D12_HEAP_PROPERTIES *heap, D3D12_HEAP_FLAGS flags,
                                                           const D3D12_RESOURCE_DESC1 *desc, D3D12_BARRIER_LAYOUT,
                                                           const D3D12_CLEAR_VALUE *, ID3D12ProtectedResourceSession *,
                                                           UINT32 castable, const DXGI_FORMAT *, REFIID riid, void **ppv) {
  if (!heap || !desc) return E_INVALIDARG;
  return make_resource(this, *heap, flags, from_desc1(*desc), Placement(), castable > 0, false, riid, ppv);
}

HRESULT STDMETHODCALLTYPE Device::CreatePlacedResource2(ID3D12Heap *heap, UINT64 offset, const D3D12_RESOURCE_DESC1 *desc,
                                                        D3D12_BARRIER_LAYOUT, const D3D12_CLEAR_VALUE *, UINT32 castable,
                                                        const DXGI_FORMAT *, REFIID riid, void **ppv) {
  if (!heap || !desc) return E_INVALIDARG;
  Heap *h = static_cast<Heap *>(heap);
  const D3D12_HEAP_DESC &hd = h->desc();
  Placement place;
  if (h->mtl_heap()) place = {h->mtl_heap(), offset, heap};
  return make_resource(this, hd.Properties, hd.Flags, from_desc1(*desc), place, castable > 0, false, riid, ppv);
}

// ---- tiled (reserved) resources: Metal placement sparse ----

d3dmtl_handle Heap::ensure_mtl_heap() {
  if (heap_) return heap_;
  d3dmtl_heap_create a = {};
  a.device = device()->handle();
  a.size = std::max<UINT64>(desc_.SizeInBytes, 65536);
  a.storage = D3DMTL_STORAGE_PRIVATE;
  if (backend_call(D3DMTL_CALL_HEAP_CREATE, &a) == D3DMTL_OK) heap_ = a.heap;
  return heap_;
}

HRESULT STDMETHODCALLTYPE Device::CreateReservedResource(const D3D12_RESOURCE_DESC *desc, D3D12_RESOURCE_STATES,
                                                         const D3D12_CLEAR_VALUE *, REFIID riid, void **ppv) {
  if (!desc) return E_INVALIDARG;
  if (!supports_placement_sparse()) return E_NOTIMPL;
  D3D12_HEAP_PROPERTIES hp = {D3D12_HEAP_TYPE_DEFAULT};
  return make_resource(this, hp, D3D12_HEAP_FLAG_NONE, *desc, Placement(), false, true, riid, ppv);
}
HRESULT STDMETHODCALLTYPE Device::CreateReservedResource1(const D3D12_RESOURCE_DESC *desc, D3D12_RESOURCE_STATES s,
                                                          const D3D12_CLEAR_VALUE *c, ID3D12ProtectedResourceSession *,
                                                          REFIID riid, void **ppv) {
  return CreateReservedResource(desc, s, c, riid, ppv);
}
HRESULT STDMETHODCALLTYPE Device::CreateReservedResource2(const D3D12_RESOURCE_DESC *desc, D3D12_BARRIER_LAYOUT,
                                                          const D3D12_CLEAR_VALUE *c, ID3D12ProtectedResourceSession *,
                                                          UINT32 castable, const DXGI_FORMAT *, REFIID riid, void **ppv) {
  if (!desc) return E_INVALIDARG;
  if (!supports_placement_sparse()) return E_NOTIMPL;
  D3D12_HEAP_PROPERTIES hp = {D3D12_HEAP_TYPE_DEFAULT};
  return make_resource(this, hp, D3D12_HEAP_FLAG_NONE, *desc, Placement(), castable > 0, true, riid, ppv);
}

namespace {
constexpr UINT64 kTile = 65536;
constexpr UINT kPackedTile = 0xffffffffu;

// Where each tile of a reserved resource lives: per array slice the tiles of the standard mips (x fastest, then y,
// then z), then the tail's tiles.
struct Tiling {
  uint32_t tw = 1, th = 1, td = 1;           // tile shape in texels (textures)
  uint32_t mips = 1, slices = 1, std_mips = 1, tail_tiles = 0;
  struct Mip { uint32_t w, h, d, start; };
  std::vector<Mip> mip;
  uint32_t std_total = 0, per_slice = 0;
  bool buffer = false;
};

Tiling make_tiling(Resource *r) {
  Tiling t;
  const D3D12_RESOURCE_DESC &d = r->desc();
  if (d.Dimension == D3D12_RESOURCE_DIMENSION_BUFFER) {
    t.buffer = true;
    uint32_t n = (uint32_t)((d.Width + kTile - 1) / kTile);
    t.mip.push_back({n, 1, 1, 0});
    t.std_total = t.per_slice = n;
    return t;
  }
  t.tw = r->sparse_tile_w; t.th = r->sparse_tile_h; t.td = r->sparse_tile_d;
  t.mips = d.MipLevels;
  t.slices = d.Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE3D ? 1 : d.DepthOrArraySize;
  t.std_mips = std::min<uint32_t>(r->first_mip_in_tail, t.mips);
  t.tail_tiles = t.std_mips < t.mips ? (r->tail_size_bytes + kTile - 1) / kTile : 0;
  uint32_t start = 0;
  for (uint32_t m = 0; m < t.std_mips; m++) {
    uint32_t w = std::max<uint64_t>(1, d.Width >> m), h = std::max<uint32_t>(1, d.Height >> m);
    uint32_t dp = d.Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE3D ? std::max<uint32_t>(1, d.DepthOrArraySize >> m) : 1;
    Tiling::Mip mp = {(w + t.tw - 1) / t.tw, (h + t.th - 1) / t.th, (dp + t.td - 1) / t.td, start};
    start += mp.w * mp.h * mp.d;
    t.mip.push_back(mp);
  }
  t.std_total = start;
  t.per_slice = start + t.tail_tiles;
  return t;
}

// A D3D12 tile coordinate as an index among all tiles of the resource.
uint64_t tile_index(const Tiling &t, const D3D12_TILED_RESOURCE_COORDINATE &c) {
  if (t.buffer) return c.X;
  uint32_t mip = c.Subresource % t.mips, slice = c.Subresource / t.mips;
  uint64_t base = (uint64_t)slice * t.per_slice;
  if (mip >= t.std_mips) return base + t.std_total + c.X;
  const Tiling::Mip &m = t.mip[mip];
  return base + m.start + ((uint64_t)c.Z * m.h + c.Y) * m.w + c.X;
}

struct TilePos { uint32_t level, slice, x, y, z; bool tail; };
TilePos tile_pos(const Tiling &t, uint64_t idx) {
  if (t.buffer) return {0, 0, (uint32_t)idx, 0, 0, false};
  uint32_t slice = (uint32_t)(idx / t.per_slice), r = (uint32_t)(idx % t.per_slice);
  if (r >= t.std_total) return {t.std_mips, slice, r - t.std_total, 0, 0, true};
  for (uint32_t m = 0; m < t.std_mips; m++) {
    const Tiling::Mip &mp = t.mip[m];
    if (r < mp.start + mp.w * mp.h * mp.d) {
      uint32_t rr = r - mp.start;
      return {m, slice, rr % mp.w, (rr / mp.w) % mp.h, rr / (mp.w * mp.h), false};
    }
  }
  return {0, slice, 0, 0, 0, false};
}

// Indices of the tiles a region covers, in D3D12's order.
void region_tiles(const Tiling &t, const D3D12_TILED_RESOURCE_COORDINATE &c, const D3D12_TILE_REGION_SIZE &sz,
                  std::vector<uint64_t> &out) {
  if (!sz.UseBox) {
    uint64_t base = tile_index(t, c);
    for (UINT i = 0; i < sz.NumTiles; i++) out.push_back(base + i);
    return;
  }
  uint32_t mip = t.buffer ? 0 : c.Subresource % t.mips, slice = t.buffer ? 0 : c.Subresource / t.mips;
  uint64_t base = (uint64_t)slice * t.per_slice;
  if (!t.buffer && mip >= t.std_mips) {
    for (UINT x = 0; x < sz.Width; x++) out.push_back(base + t.std_total + c.X + x);
    return;
  }
  const Tiling::Mip &m = t.mip[mip];
  for (UINT z = 0; z < sz.Depth; z++)
    for (UINT y = 0; y < sz.Height; y++)
      for (UINT x = 0; x < sz.Width; x++)
        out.push_back(base + m.start + ((uint64_t)(c.Z + z) * m.h + c.Y + y) * m.w + c.X + x);
}
} // namespace

void STDMETHODCALLTYPE Device::GetResourceTiling(ID3D12Resource *res, UINT *num_tiles, D3D12_PACKED_MIP_INFO *packed,
                                                 D3D12_TILE_SHAPE *shape, UINT *num_sub, UINT first_sub,
                                                 D3D12_SUBRESOURCE_TILING *subs) {
  auto *r = static_cast<Resource *>(res);
  if (!r || !r->sparse) {
    if (num_tiles) *num_tiles = 0;
    if (packed) *packed = {};
    if (shape) *shape = {};
    if (num_sub) *num_sub = 0;
    return;
  }
  const Tiling t = make_tiling(r);
  if (num_tiles) *num_tiles = (UINT)((uint64_t)t.per_slice * t.slices);
  if (packed) {
    packed->NumStandardMips = (UINT8)t.std_mips;
    packed->NumPackedMips = (UINT8)(t.buffer ? 0 : t.mips - t.std_mips);
    packed->NumTilesForPackedMips = t.tail_tiles;
    packed->StartTileIndexInOverallResource = t.tail_tiles ? t.std_total : 0;
  }
  if (shape) *shape = t.buffer ? D3D12_TILE_SHAPE{(UINT)kTile, 1, 1} : D3D12_TILE_SHAPE{t.tw, t.th, t.td};
  if (num_sub && subs) {
    const UINT total = t.buffer ? 1 : t.mips * t.slices;
    UINT n = std::min(*num_sub, first_sub < total ? total - first_sub : 0);
    for (UINT i = 0; i < n; i++) {
      UINT sub = first_sub + i;
      uint32_t mip = t.buffer ? 0 : sub % t.mips, slice = t.buffer ? 0 : sub / t.mips;
      if (!t.buffer && mip >= t.std_mips) {
        subs[i] = {0, 0, 0, kPackedTile};
      } else {
        const Tiling::Mip &m = t.mip[mip];
        subs[i] = {m.w, (UINT16)m.h, (UINT16)m.d, slice * t.per_slice + m.start};
      }
    }
    *num_sub = n;
  } else if (num_sub) {
    *num_sub = t.buffer ? 1 : t.mips * t.slices;
  }
}

namespace {
struct TileRun { uint64_t first; uint64_t count; int64_t heap; bool map; };

// Consecutive resource tiles that go to consecutive heap tiles (or all unmap) become one Metal operation.
std::vector<d3dmtl_tile_op> tile_ops(const Tiling &t, const std::vector<std::pair<uint64_t, int64_t>> &tiles) {
  // tiles: (resource tile index, heap tile or -1 = unmap)
  std::vector<d3dmtl_tile_op> ops;
  for (size_t i = 0; i < tiles.size();) {
    size_t j = i + 1;
    const TilePos p = tile_pos(t, tiles[i].first);
    while (j < tiles.size() && (tiles[j].second < 0) == (tiles[i].second < 0) &&
           tiles[j].first == tiles[j - 1].first + 1 &&
           (tiles[i].second < 0 || tiles[j].second == tiles[j - 1].second + 1)) {
      const TilePos q = tile_pos(t, tiles[j].first);
      // a texture run stays in one row of one mip (or in the tail)
      if (!t.buffer && (q.level != p.level || q.slice != p.slice || q.y != p.y || q.z != p.z || q.tail != p.tail)) break;
      j++;
    }
    d3dmtl_tile_op op = {};
    op.map = tiles[i].second >= 0;
    op.heap_offset = op.map ? (uint64_t)tiles[i].second : 0;
    if (t.buffer) {
      op.buf_offset = p.x;
      op.buf_count = j - i;
    } else {
      op.level = p.level; op.slice = p.slice;
      op.x = p.x; op.y = p.y; op.z = p.z; op.w = (uint32_t)(j - i); op.h = 1; op.d = 1;
    }
    ops.push_back(op);
    i = j;
  }
  return ops;
}
} // namespace

void STDMETHODCALLTYPE CommandQueue::UpdateTileMappings(ID3D12Resource *res, UINT num_regions,
                                                        const D3D12_TILED_RESOURCE_COORDINATE *coords,
                                                        const D3D12_TILE_REGION_SIZE *sizes, ID3D12Heap *heap, UINT num_ranges,
                                                        const D3D12_TILE_RANGE_FLAGS *flags, const UINT *heap_offsets,
                                                        const UINT *counts, D3D12_TILE_MAPPING_FLAGS) {
  auto *r = static_cast<Resource *>(res);
  if (!r || !r->sparse) return;
  const Tiling t = make_tiling(r);
  // regions -> tile indices
  std::vector<uint64_t> idx;
  if (!num_regions || !coords) {
    for (uint64_t i = 0; i < (uint64_t)t.per_slice * t.slices; i++) idx.push_back(i);
  } else {
    for (UINT i = 0; i < num_regions; i++) {
      D3D12_TILE_REGION_SIZE sz = sizes ? sizes[i] : D3D12_TILE_REGION_SIZE{1, FALSE, 1, 1, 1};
      region_tiles(t, coords[i], sz, idx);
    }
  }
  // ranges -> heap tile (or unmap / skip) per region tile
  std::vector<std::pair<uint64_t, int64_t>> tiles;
  size_t at = 0;
  const UINT nr = num_ranges ? num_ranges : 1;
  for (UINT i = 0; i < nr && at < idx.size(); i++) {
    const D3D12_TILE_RANGE_FLAGS f = flags ? flags[i] : D3D12_TILE_RANGE_FLAG_NONE;
    const UINT n = counts ? counts[i] : (UINT)(idx.size() - at);
    const UINT first = heap_offsets ? heap_offsets[i] : 0;
    for (UINT k = 0; k < n && at < idx.size(); k++, at++) {
      if (f & D3D12_TILE_RANGE_FLAG_SKIP) continue;
      if (f & D3D12_TILE_RANGE_FLAG_NULL) tiles.push_back({idx[at], -1});
      else if (f & D3D12_TILE_RANGE_FLAG_REUSE_SINGLE_TILE) tiles.push_back({idx[at], (int64_t)first});
      else tiles.push_back({idx[at], (int64_t)first + k});
    }
  }
  std::vector<d3dmtl_tile_op> ops = tile_ops(t, tiles);
  if (ops.empty()) return;
  bool any_map = false;
  for (auto &o : ops) any_map |= o.map != 0;
  d3dmtl_tile_mapping_update a = {};
  a.queue = queue_;
  a.resource = r->handle();
  a.heap = any_map && heap ? static_cast<Heap *>(heap)->ensure_mtl_heap() : 0;
  a.is_buffer = t.buffer;
  a.count = (uint32_t)ops.size();
  a.ops = (uint64_t)(uintptr_t)ops.data();
  backend_call(D3DMTL_CALL_UPDATE_TILE_MAPPINGS, &a);
}

void STDMETHODCALLTYPE CommandQueue::CopyTileMappings(ID3D12Resource *dst, const D3D12_TILED_RESOURCE_COORDINATE *dc,
                                                      ID3D12Resource *src, const D3D12_TILED_RESOURCE_COORDINATE *sc,
                                                      const D3D12_TILE_REGION_SIZE *size, D3D12_TILE_MAPPING_FLAGS) {
  auto *d = static_cast<Resource *>(dst);
  auto *s = static_cast<Resource *>(src);
  if (!d || !s || !d->sparse || !s->sparse || !dc || !sc || !size) return;
  const Tiling dt = make_tiling(d), st = make_tiling(s);
  std::vector<uint64_t> di, si;
  D3D12_TILE_REGION_SIZE sz = *size;
  region_tiles(st, *sc, sz, si);
  region_tiles(dt, *dc, sz, di);
  const size_t n = std::min(di.size(), si.size());
  std::vector<d3dmtl_tile_copy_op> ops;
  for (size_t i = 0; i < n;) {
    size_t j = i + 1;
    const TilePos p = tile_pos(st, si[i]), q = tile_pos(dt, di[i]);
    while (j < n && si[j] == si[j - 1] + 1 && di[j] == di[j - 1] + 1) {
      if (!st.buffer) {
        const TilePos a = tile_pos(st, si[j]), b = tile_pos(dt, di[j]);
        if (a.level != p.level || a.slice != p.slice || a.y != p.y || a.z != p.z || a.tail != p.tail ||
            b.level != q.level || b.slice != q.slice || b.y != q.y || b.z != q.z || b.tail != q.tail)
          break;
      }
      j++;
    }
    d3dmtl_tile_copy_op op = {};
    if (st.buffer) {
      op.src_offset = p.x; op.dst_offset = q.x; op.count = j - i;
    } else {
      op.src_x = p.x; op.src_y = p.y; op.src_z = p.z; op.w = (uint32_t)(j - i); op.h = 1; op.d = 1;
      op.src_level = p.level; op.src_slice = p.slice;
      op.dst_x = q.x; op.dst_y = q.y; op.dst_z = q.z; op.dst_level = q.level; op.dst_slice = q.slice;
    }
    ops.push_back(op);
    i = j;
  }
  if (ops.empty()) return;
  d3dmtl_tile_mapping_copy a = {};
  a.queue = queue_;
  a.src = s->handle();
  a.dst = d->handle();
  a.is_buffer = st.buffer;
  a.count = (uint32_t)ops.size();
  a.ops = (uint64_t)(uintptr_t)ops.data();
  backend_call(D3DMTL_CALL_COPY_TILE_MAPPINGS, &a);
}

// ---- ray tracing: sizes of acceleration structures ----

void STDMETHODCALLTYPE Device::GetRaytracingAccelerationStructurePrebuildInfo(
    const D3D12_BUILD_RAYTRACING_ACCELERATION_STRUCTURE_INPUTS *in, D3D12_RAYTRACING_ACCELERATION_STRUCTURE_PREBUILD_INFO *info) {
  if (!info) return;
  *info = {};
  if (!in || !supports_raytracing()) return;
  std::vector<d3dmtl_rt_geom_desc> geoms;
  rt_geoms(*in, geoms);
  d3dmtl_rt_prebuild_info a = {};
  a.device = handle();
  a.is_tlas = in->Type == D3D12_RAYTRACING_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL;
  a.build_flags = in->Flags;
  a.count = a.is_tlas ? in->NumDescs : (uint32_t)geoms.size();
  a.geoms = (uint64_t)(uintptr_t)geoms.data();
  if (backend_call(D3DMTL_CALL_RT_PREBUILD_INFO, &a) != D3DMTL_OK) return;
  info->ResultDataMaxSizeInBytes = a.result_bytes;
  info->ScratchDataSizeInBytes = a.scratch_bytes;
  info->UpdateScratchDataSizeInBytes = a.update_scratch_bytes;
}

// ---- in-process shared handles (CreateSharedHandle / OpenSharedHandle / OpenSharedHandleByName) ----

namespace {
std::mutex &shared_handle_lock() {
  static auto *m = new std::mutex();
  return *m;
}
auto &shared_handle_map() {
  static auto *m = new std::unordered_map<uintptr_t, ID3D12DeviceChild *>();
  return *m;
}
auto &shared_name_map() {
  static auto *m = new std::unordered_map<std::wstring, uintptr_t>();
  return *m;
}
std::atomic<uintptr_t> g_next_shared_handle{0x53480001ULL};
} // namespace

HRESULT STDMETHODCALLTYPE Device::CreateSharedHandle(ID3D12DeviceChild *pObject, const SECURITY_ATTRIBUTES *,
                                                     DWORD, LPCWSTR Name, HANDLE *pHandle) {
  if (!pObject || !pHandle) return E_INVALIDARG;
  *pHandle = nullptr;
  std::lock_guard<std::mutex> g(shared_handle_lock());
  std::wstring key;
  if (Name && *Name) {
    key = Name;
    if (shared_name_map().count(key)) return E_INVALIDARG;
  }
  uintptr_t tok = g_next_shared_handle.fetch_add(4);
  pObject->AddRef();
  shared_handle_map()[tok] = pObject;
  if (!key.empty()) shared_name_map()[key] = tok;
  *pHandle = (HANDLE)tok;
  return S_OK;
}

HRESULT STDMETHODCALLTYPE Device::OpenSharedHandle(HANDLE NTHandle, REFIID riid, void **ppvObj) {
  if (!NTHandle || !ppvObj) return E_INVALIDARG;
  *ppvObj = nullptr;
  ID3D12DeviceChild *obj = nullptr;
  {
    std::lock_guard<std::mutex> g(shared_handle_lock());
    auto it = shared_handle_map().find((uintptr_t)NTHandle);
    if (it == shared_handle_map().end()) return E_INVALIDARG;
    obj = it->second;
    obj->AddRef();
  }
  HRESULT hr = obj->QueryInterface(riid, ppvObj);
  obj->Release();
  return hr;
}

HRESULT STDMETHODCALLTYPE Device::OpenSharedHandleByName(LPCWSTR Name, DWORD, HANDLE *pNTHandle) {
  if (!Name || !*Name || !pNTHandle) return E_INVALIDARG;
  *pNTHandle = nullptr;
  std::lock_guard<std::mutex> g(shared_handle_lock());
  auto it = shared_name_map().find(std::wstring(Name));
  if (it == shared_name_map().end()) return E_INVALIDARG;
  *pNTHandle = (HANDLE)it->second;
  return S_OK;
}

} // namespace d3d12mtl
