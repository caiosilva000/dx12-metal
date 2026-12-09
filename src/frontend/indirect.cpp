// d3d12mtl — command signatures for ExecuteIndirect. SPDX-License-Identifier: LGPL-2.1-or-later
#include "frontend.hpp"
#ifndef D3D12_ERROR_DRIVER_VERSION_MISMATCH
#define D3D12_ERROR_DRIVER_VERSION_MISMATCH ((HRESULT)0x887E0002L)
#endif

namespace d3d12mtl {

CommandSignature::CommandSignature(Device *device, const D3D12_COMMAND_SIGNATURE_DESC &desc, ID3D12RootSignature *root)
    : ComObject(device), args_(desc.pArgumentDescs, desc.pArgumentDescs + desc.NumArgumentDescs),
      root_(static_cast<RootSignature *>(root)) {
  stride = desc.ByteStride;
}

HRESULT CommandSignature::init() {
  uint32_t offset = 0;
  bool have_action = false;
  for (const auto &a : args_) {
    if (have_action) {
      D3D12MTL_ERR("CreateCommandSignature: arguments after the draw/dispatch");
      return E_INVALIDARG;
    }
    auto patch = [&](UINT index, uint32_t dst_extra, uint32_t size) {
      if (!root_ || index >= root_->num_params() || num_patches >= D3DMTL_MAX_EI_PATCHES) return false;
      patches[num_patches++] = {offset, root_->param_offset(index) + dst_extra, size, 0};
      return true;
    };
    switch (a.Type) {
    case D3D12_INDIRECT_ARGUMENT_TYPE_DRAW: kind = D3DMTL_EI_DRAW; action_offset = offset; offset += 16; have_action = true; break;
    case D3D12_INDIRECT_ARGUMENT_TYPE_DRAW_INDEXED:
      kind = D3DMTL_EI_DRAW_INDEXED; action_offset = offset; offset += 20; have_action = true; break;
    case D3D12_INDIRECT_ARGUMENT_TYPE_DISPATCH:
      kind = D3DMTL_EI_DISPATCH; action_offset = offset; offset += 12; have_action = true; break;
    case D3D12_INDIRECT_ARGUMENT_TYPE_DISPATCH_MESH:
      kind = D3DMTL_EI_DISPATCH_MESH; action_offset = offset; offset += 12; have_action = true; break;
    case D3D12_INDIRECT_ARGUMENT_TYPE_DISPATCH_RAYS:
      kind = D3DMTL_EI_DISPATCH_RAYS; action_offset = offset; offset += sizeof(D3D12_DISPATCH_RAYS_DESC); have_action = true; break;
    case D3D12_INDIRECT_ARGUMENT_TYPE_CONSTANT:
      if (!patch(a.Constant.RootParameterIndex, a.Constant.DestOffsetIn32BitValues * 4, a.Constant.Num32BitValuesToSet * 4))
        return E_INVALIDARG;
      offset += a.Constant.Num32BitValuesToSet * 4;
      break;
    case D3D12_INDIRECT_ARGUMENT_TYPE_CONSTANT_BUFFER_VIEW:
      if (!patch(a.ConstantBufferView.RootParameterIndex, 0, 8)) return E_INVALIDARG;
      offset += 8;
      break;
    case D3D12_INDIRECT_ARGUMENT_TYPE_SHADER_RESOURCE_VIEW:
      if (!patch(a.ShaderResourceView.RootParameterIndex, 0, 8)) return E_INVALIDARG;
      offset += 8;
      break;
    case D3D12_INDIRECT_ARGUMENT_TYPE_UNORDERED_ACCESS_VIEW:
      if (!patch(a.UnorderedAccessView.RootParameterIndex, 0, 8)) return E_INVALIDARG;
      offset += 8;
      break;
    case D3D12_INDIRECT_ARGUMENT_TYPE_VERTEX_BUFFER_VIEW:
      if (num_vb_args < D3DMTL_MAX_EI_VBS) {
        vb_slots[num_vb_args] = a.VertexBuffer.Slot;
        vb_offsets[num_vb_args] = offset;
        num_vb_args++;
      }
      offset += 16;
      break;
    case D3D12_INDIRECT_ARGUMENT_TYPE_INDEX_BUFFER_VIEW:
      has_ib_arg = 1;
      ib_offset = offset;
      offset += 16;
      break;
    default:
      D3D12MTL_ERR("CreateCommandSignature: argument type %u not supported", a.Type);
      return E_NOTIMPL;
    }
  }
  if (!have_action) return E_INVALIDARG;
  if (!stride) stride = offset;
  return S_OK;
}

HRESULT STDMETHODCALLTYPE Device::CreateCommandSignature(const D3D12_COMMAND_SIGNATURE_DESC *desc, ID3D12RootSignature *root,
                                                         REFIID riid, void **ppv) {
  if (!desc) return E_INVALIDARG;
  return create_object<CommandSignature>(riid, ppv, this, *desc, root);
}

HRESULT QueryHeap::init() {
  static const bool fake_occ = getenv_any("D3D12MTL_OCCLUSION_FAKE") != nullptr;
  static const bool fake_ts = getenv_any("D3D12MTL_FAKE_TIMESTAMPS") != nullptr;
  const bool want_occ = (desc_.Type == D3D12_QUERY_HEAP_TYPE_OCCLUSION) && !fake_occ;
  const bool want_ts = is_timestamp() && !fake_ts;
  if ((!want_occ && !want_ts) || !desc_.Count) return S_OK;
  const UINT nchunks = (desc_.Count + kVisChunkQueries - 1) / kVisChunkQueries;
  vis_chunks_.reserve(nchunks);
  D3D12_HEAP_PROPERTIES hp = {D3D12_HEAP_TYPE_READBACK};
  for (UINT ci = 0; ci < nchunks; ci++) {
    const UINT cnt = std::min<UINT>(kVisChunkQueries, desc_.Count - ci * kVisChunkQueries);
    D3D12_RESOURCE_DESC rd = {};
    rd.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    rd.Width = (UINT64)cnt * 8;
    rd.Height = rd.DepthOrArraySize = rd.MipLevels = 1;
    rd.SampleDesc.Count = 1;
    rd.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
    Resource *r = new Resource(device(), hp, D3D12_HEAP_FLAG_NONE, rd);
    HRESULT hr = r->init();
    if (FAILED(hr)) {
      r->Release();
      for (Resource *prev : vis_chunks_) prev->Release();
      vis_chunks_.clear();
      return hr;
    }
    void *p = nullptr;
    if (SUCCEEDED(r->Map(0, nullptr, &p)) && p) {
      memset(p, 0, rd.Width);
      r->Unmap(0, nullptr);
    }
    vis_chunks_.push_back(r);
  }
  return S_OK;
}

QueryHeap::~QueryHeap() {
  for (Resource *r : vis_chunks_)
    if (r) r->Release();
  vis_chunks_.clear();
}

HRESULT STDMETHODCALLTYPE Device::CreateQueryHeap(const D3D12_QUERY_HEAP_DESC *desc, REFIID riid, void **ppv) {
  if (!desc) return E_INVALIDARG;
  return create_object<QueryHeap>(riid, ppv, this, *desc);
}

HRESULT STDMETHODCALLTYPE Device::CreatePipelineLibrary(const void *blob, SIZE_T size, REFIID riid, void **ppv) {
  if (size && !blob) return E_INVALIDARG;
  if (size) {
    uint64_t magic = 0;
    if (size < sizeof(magic)) return D3D12_ERROR_DRIVER_VERSION_MISMATCH;
    memcpy(&magic, blob, sizeof(magic));
    if (magic != PipelineLibrary::kMagic) return D3D12_ERROR_DRIVER_VERSION_MISMATCH;
  }
  if (!ppv) return S_FALSE;
  return create_object<PipelineLibrary>(riid, ppv, this);
}

PipelineLibrary::~PipelineLibrary() {
  for (auto &e : pipelines_) e.second->Release();
}

HRESULT STDMETHODCALLTYPE PipelineLibrary::StorePipeline(LPCWSTR name, ID3D12PipelineState *pso) {
  if (!pso) return E_INVALIDARG;
  std::lock_guard<std::mutex> g(lock_);
  std::wstring key = name ? name : L"";
  if (pipelines_.count(key)) return E_INVALIDARG; // D3D12: the name is already in use
  pso->AddRef();
  pipelines_[key] = pso;
  return S_OK;
}

HRESULT PipelineLibrary::load(LPCWSTR name, REFIID riid, void **ppv) {
  std::lock_guard<std::mutex> g(lock_);
  auto it = pipelines_.find(name ? name : L"");
  if (it == pipelines_.end()) return E_INVALIDARG;
  return it->second->QueryInterface(riid, ppv);
}

HRESULT STDMETHODCALLTYPE PipelineLibrary::LoadGraphicsPipeline(LPCWSTR name, const D3D12_GRAPHICS_PIPELINE_STATE_DESC *,
                                                                REFIID riid, void **ppv) { return load(name, riid, ppv); }
HRESULT STDMETHODCALLTYPE PipelineLibrary::LoadComputePipeline(LPCWSTR name, const D3D12_COMPUTE_PIPELINE_STATE_DESC *,
                                                               REFIID riid, void **ppv) { return load(name, riid, ppv); }
HRESULT STDMETHODCALLTYPE PipelineLibrary::LoadPipeline(LPCWSTR name, const D3D12_PIPELINE_STATE_STREAM_DESC *, REFIID riid,
                                                        void **ppv) { return load(name, riid, ppv); }

HRESULT STDMETHODCALLTYPE PipelineLibrary::Serialize(void *data, SIZE_T size) {
  if (!data || size < sizeof(kMagic)) return E_INVALIDARG;
  memcpy(data, &kMagic, sizeof(kMagic));
  return S_OK;
}

} // namespace d3d12mtl
