// d3d12mtl — command signatures for ExecuteIndirect. SPDX-License-Identifier: LGPL-2.1-or-later
#include "frontend.hpp"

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
    case D3D12_INDIRECT_ARGUMENT_TYPE_INDEX_BUFFER_VIEW:
      D3D12MTL_ERR("ExecuteIndirect: vertex/index buffer view arguments are not implemented yet (ignored)");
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

HRESULT STDMETHODCALLTYPE Device::CreateQueryHeap(const D3D12_QUERY_HEAP_DESC *desc, REFIID riid, void **ppv) {
  if (!desc) return E_INVALIDARG;
  return create_object<QueryHeap>(riid, ppv, this, *desc);
}

} // namespace d3d12mtl
