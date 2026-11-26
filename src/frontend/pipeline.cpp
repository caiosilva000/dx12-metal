// d3d12mtl — SPDX-License-Identifier: LGPL-2.1-or-later
// Root signatures, their serialization, and graphics pipeline states.
#include "frontend.hpp"
#include "../common/formats.hpp"

#include <cctype>
#include <cstddef>
#include <string>

namespace d3d12mtl {

// The ABI passes D3D12's values through; the backend checks MSC uses the same ones.
static_assert(D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE == D3DMTL_ROOT_PARAM_TABLE);
static_assert(D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS == D3DMTL_ROOT_PARAM_CONSTANTS);
static_assert(D3D12_ROOT_PARAMETER_TYPE_CBV == D3DMTL_ROOT_PARAM_CBV);
static_assert(D3D12_ROOT_PARAMETER_TYPE_SRV == D3DMTL_ROOT_PARAM_SRV);
static_assert(D3D12_ROOT_PARAMETER_TYPE_UAV == D3DMTL_ROOT_PARAM_UAV);
static_assert(D3D12_DESCRIPTOR_RANGE_TYPE_SRV == D3DMTL_RANGE_SRV && D3D12_DESCRIPTOR_RANGE_TYPE_UAV == D3DMTL_RANGE_UAV);
static_assert(D3D12_DESCRIPTOR_RANGE_TYPE_CBV == D3DMTL_RANGE_CBV && D3D12_DESCRIPTOR_RANGE_TYPE_SAMPLER == D3DMTL_RANGE_SAMPLER);
static_assert(sizeof(D3D12_STATIC_SAMPLER_DESC) == sizeof(d3dmtl_static_sampler));
static_assert(offsetof(D3D12_STATIC_SAMPLER_DESC, ShaderVisibility) == offsetof(d3dmtl_static_sampler, visibility));
static_assert(D3D12_SHADER_VISIBILITY_ALL == 0 && D3D12_SHADER_VISIBILITY_VERTEX == 1 && D3D12_SHADER_VISIBILITY_PIXEL == 5 &&
              D3D12_SHADER_VISIBILITY_MESH == 7); // = IRShaderVisibility, asserted in backend/shader.mm

// ---- serialized root signature ("D3MR" blob) ----
//
// D3D12SerializeRootSignature output is opaque to applications: they hand it back to
// CreateRootSignature. Our format is a flat copy of the description. Real D3D12 blobs (DXBC
// container with an RTS0 part, as produced by fxc/dxc for games that precompile root
// signatures) are not parsed yet — TODO before M3.

namespace {
constexpr char kMagic[4] = {'D', '3', 'M', 'R'};
struct BlobHeader {
  char magic[4];
  uint32_t version;
  uint32_t num_params;
  uint32_t flags;
  uint32_t num_static_samplers;
  uint32_t num_ranges;
};
// In the blob, d3dmtl_root_param::ranges holds the index of the first range, not a pointer.

template <class Range> d3dmtl_descriptor_range to_range(const Range &r, uint32_t flags) {
  return {(uint32_t)r.RangeType, r.NumDescriptors, r.BaseShaderRegister, r.RegisterSpace,
          r.OffsetInDescriptorsFromTableStart, flags};
}

// Serializes 1.0 and 1.1 descriptions alike.
template <class Desc, class Param>
std::vector<uint8_t> serialize(const Desc &d, bool v11) {
  std::vector<d3dmtl_root_param> params(d.NumParameters);
  std::vector<d3dmtl_descriptor_range> ranges;
  for (UINT i = 0; i < d.NumParameters; i++) {
    const Param &p = d.pParameters[i];
    d3dmtl_root_param &q = params[i];
    memset(&q, 0, sizeof(q));
    q.type = p.ParameterType;
    q.visibility = p.ShaderVisibility;
    switch (p.ParameterType) {
    case D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE:
      q.num_ranges = p.DescriptorTable.NumDescriptorRanges;
      q.ranges = ranges.size();
      for (UINT j = 0; j < q.num_ranges; j++) {
        const auto &r = p.DescriptorTable.pDescriptorRanges[j];
        uint32_t flags = 0;
        if constexpr (std::is_same_v<Param, D3D12_ROOT_PARAMETER1>) flags = r.Flags;
        ranges.push_back(to_range(r, flags));
      }
      break;
    case D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS:
      q.shader_register = p.Constants.ShaderRegister;
      q.register_space = p.Constants.RegisterSpace;
      q.num_32bit_values = p.Constants.Num32BitValues;
      break;
    default:
      q.shader_register = p.Descriptor.ShaderRegister;
      q.register_space = p.Descriptor.RegisterSpace;
      break;
    }
  }
  BlobHeader h = {{kMagic[0], kMagic[1], kMagic[2], kMagic[3]}, 1, d.NumParameters, (uint32_t)d.Flags,
                  d.NumStaticSamplers, (uint32_t)ranges.size()};
  std::vector<uint8_t> out(sizeof(h) + params.size() * sizeof(params[0]) + ranges.size() * sizeof(ranges[0]) +
                           d.NumStaticSamplers * sizeof(D3D12_STATIC_SAMPLER_DESC));
  uint8_t *w = out.data();
  memcpy(w, &h, sizeof(h)); w += sizeof(h);
  if (!params.empty()) { memcpy(w, params.data(), params.size() * sizeof(params[0])); w += params.size() * sizeof(params[0]); }
  if (!ranges.empty()) { memcpy(w, ranges.data(), ranges.size() * sizeof(ranges[0])); w += ranges.size() * sizeof(ranges[0]); }
  // Static samplers (1.1 adds Flags in newer headers; we store the 1.0 layout of the fields we use)
  for (UINT i = 0; i < d.NumStaticSamplers; i++) {
    D3D12_STATIC_SAMPLER_DESC s;
    memset(&s, 0, sizeof(s));
    const auto &src = d.pStaticSamplers[i];
    s.Filter = src.Filter; s.AddressU = src.AddressU; s.AddressV = src.AddressV; s.AddressW = src.AddressW;
    s.MipLODBias = src.MipLODBias; s.MaxAnisotropy = src.MaxAnisotropy; s.ComparisonFunc = src.ComparisonFunc;
    s.BorderColor = src.BorderColor; s.MinLOD = src.MinLOD; s.MaxLOD = src.MaxLOD;
    s.ShaderRegister = src.ShaderRegister; s.RegisterSpace = src.RegisterSpace; s.ShaderVisibility = src.ShaderVisibility;
    memcpy(w, &s, sizeof(s)); w += sizeof(s);
  }
  (void)v11;
  return out;
}

HRESULT make_blobs(const std::vector<uint8_t> &data, ID3DBlob **ppBlob, ID3DBlob **ppError, const char *error) {
  if (ppBlob) *ppBlob = nullptr;
  if (ppError) *ppError = nullptr;
  if (error) {
    if (ppError) *ppError = new Blob(error, strlen(error) + 1);
    return E_INVALIDARG;
  }
  if (!ppBlob) return E_POINTER;
  *ppBlob = new Blob(data.data(), data.size());
  return S_OK;
}
} // namespace

// ---- RootSignature ----

RootSignature::RootSignature(Device *device, const void *blob, size_t size)
    : ComObject(device), blob_((const uint8_t *)blob, (const uint8_t *)blob + size) {}

HRESULT RootSignature::init() {
  if (blob_.size() >= 4 && !memcmp(blob_.data(), "DXBC", 4)) {
    D3D12MTL_ERR("CreateRootSignature: DXBC/RTS0 root signature blobs are not supported yet");
    return E_NOTIMPL;
  }
  if (blob_.size() < sizeof(BlobHeader) || memcmp(blob_.data(), kMagic, 4)) return E_INVALIDARG;
  BlobHeader h;
  memcpy(&h, blob_.data(), sizeof(h));
  size_t need = sizeof(h) + h.num_params * sizeof(d3dmtl_root_param) + h.num_ranges * sizeof(d3dmtl_descriptor_range) +
                h.num_static_samplers * sizeof(D3D12_STATIC_SAMPLER_DESC);
  if (h.version != 1 || blob_.size() < need || h.num_params > D3DMTL_MAX_ROOT_PARAMS) return E_INVALIDARG;

  std::vector<d3dmtl_root_param> params(h.num_params);
  std::vector<d3dmtl_descriptor_range> ranges(h.num_ranges);
  const uint8_t *r = blob_.data() + sizeof(h);
  if (h.num_params) memcpy(params.data(), r, h.num_params * sizeof(params[0]));
  r += h.num_params * sizeof(params[0]);
  if (h.num_ranges) memcpy(ranges.data(), r, h.num_ranges * sizeof(ranges[0]));
  r += h.num_ranges * sizeof(ranges[0]);
  std::vector<d3dmtl_static_sampler> samplers(h.num_static_samplers);
  if (h.num_static_samplers) memcpy(samplers.data(), r, h.num_static_samplers * sizeof(samplers[0]));
  for (auto &p : params) {
    if (p.type != D3DMTL_ROOT_PARAM_TABLE) continue;
    if (p.ranges + p.num_ranges > h.num_ranges) return E_INVALIDARG;
    p.ranges = (uint64_t)(uintptr_t)(ranges.data() + p.ranges); // index -> pointer for the backend
  }

  d3dmtl_rootsig_create a = {};
  a.device = device()->handle();
  a.params = (uint64_t)(uintptr_t)params.data();
  a.num_params = h.num_params;
  a.flags = h.flags;
  a.num_static_samplers = h.num_static_samplers;
  a.static_samplers = (uint64_t)(uintptr_t)samplers.data();
  if (backend_call(D3DMTL_CALL_ROOTSIG_CREATE, &a) != D3DMTL_OK) {
    D3D12MTL_ERR("CreateRootSignature failed in the backend");
    return E_INVALIDARG;
  }
  handle_ = a.rootsig;
  top_level_size_ = a.top_level_size;
  template_.assign(top_level_size_, 0);
  if (a.static_table_offset != UINT32_MAX && a.static_table_offset + 8 <= top_level_size_)
    memcpy(template_.data() + a.static_table_offset, &a.static_table_va, 8);
  offsets_.assign(a.param_offset, a.param_offset + h.num_params);
  for (auto &p : params) types_.push_back(p.type);
  return S_OK;
}

RootSignature::~RootSignature() {
  if (handle_) {
    d3dmtl_handle_arg a = {handle_};
    backend_call(D3DMTL_CALL_ROOTSIG_DESTROY, &a);
  }
}

// ---- PipelineState ----

PipelineState::PipelineState(Device *device, const D3D12_GRAPHICS_PIPELINE_STATE_DESC &desc)
    : ComObject(device), desc_(desc) {}

PipelineState::PipelineState(Device *device, const D3D12_COMPUTE_PIPELINE_STATE_DESC &desc)
    : ComObject(device), cdesc_(desc), compute_(true) {}

HRESULT PipelineState::init_compute() {
  if (!cdesc_.pRootSignature) {
    D3D12MTL_ERR("CreateComputePipelineState: root signatures embedded in shaders are not supported yet");
    return E_INVALIDARG;
  }
  root_ = static_cast<RootSignature *>(cdesc_.pRootSignature);
  root_->AddRef();
  cdesc_.pRootSignature = nullptr;
  d3dmtl_compute_pso_create a = {};
  a.device = device()->handle();
  a.rootsig = root_->handle();
  a.cs = (uint64_t)(uintptr_t)cdesc_.CS.pShaderBytecode;
  a.cs_size = cdesc_.CS.BytecodeLength;
  if (backend_call(D3DMTL_CALL_PSO_CREATE_COMPUTE, &a) != D3DMTL_OK) {
    D3D12MTL_ERR("CreateComputePipelineState: %s", a.error);
    return E_INVALIDARG;
  }
  handle_ = a.pso;
  return S_OK;
}

HRESULT PipelineState::init() {
  if (compute_) return init_compute();
  const auto &d = desc_;
  if (!d.pRootSignature) {
    D3D12MTL_ERR("CreateGraphicsPipelineState: root signatures embedded in shaders are not supported yet");
    return E_INVALIDARG;
  }
  root_ = static_cast<RootSignature *>(d.pRootSignature);
  root_->AddRef();
  desc_.pRootSignature = nullptr; // do not keep a dangling pointer around
  if (d.HS.BytecodeLength || d.DS.BytecodeLength || d.GS.BytecodeLength)
    D3D12MTL_ERR("PSO: hull/domain/geometry shaders are not implemented yet; ignored");
  if (d.StreamOutput.NumEntries) D3D12MTL_ERR("PSO: stream output is not supported; ignored");

  d3dmtl_graphics_pso_create a = {};
  a.device = device()->handle();
  a.rootsig = root_->handle();
  a.vs = (uint64_t)(uintptr_t)d.VS.pShaderBytecode;
  a.vs_size = d.VS.BytecodeLength;
  a.ps = (uint64_t)(uintptr_t)d.PS.pShaderBytecode;
  a.ps_size = d.PS.BytecodeLength;
  a.num_rts = std::min<UINT>(d.NumRenderTargets, D3DMTL_MAX_RTS);
  for (UINT i = 0; i < a.num_rts; i++) {
    a.rt_format[i] = format_info(d.RTVFormats[i]).mtl;
    UINT rt = d.BlendState.IndependentBlendEnable ? i : 0;
    a.rt_write_mask[i] = d.BlendState.RenderTarget[rt].RenderTargetWriteMask;
  }
  a.sample_count = d.SampleDesc.Count;
  a.alpha_to_coverage = d.BlendState.AlphaToCoverageEnable;
  for (UINT i = 0; i < a.num_rts; i++) {
    const auto &b = d.BlendState.RenderTarget[d.BlendState.IndependentBlendEnable ? i : 0];
    if (b.LogicOpEnable) D3D12MTL_ERR("PSO: logic ops are not supported on Metal; RT %u blends normally", i);
    a.blend[i] = {(uint32_t)b.BlendEnable, (uint32_t)b.SrcBlend, (uint32_t)b.DestBlend, (uint32_t)b.BlendOp,
                  (uint32_t)b.SrcBlendAlpha, (uint32_t)b.DestBlendAlpha, (uint32_t)b.BlendOpAlpha, 0};
  }
  // Input layout: resolve APPEND_ALIGNED offsets per slot, map formats, lower-case semantics
  // (MSC's reflection names vertex inputs "position0", "texcoord3", ...).
  d3dmtl_input_element elems[D3DMTL_MAX_INPUT_ELEMENTS] = {};
  uint32_t slot_end[D3DMTL_MAX_VERTEX_BUFFERS] = {};
  a.num_elements = std::min<UINT>(d.InputLayout.NumElements, D3DMTL_MAX_INPUT_ELEMENTS);
  for (UINT i = 0; i < a.num_elements; i++) {
    const D3D12_INPUT_ELEMENT_DESC &e = d.InputLayout.pInputElementDescs[i];
    d3dmtl_input_element &o = elems[i];
    for (size_t k = 0; e.SemanticName[k] && k + 1 < sizeof(o.semantic); k++) o.semantic[k] = (char)tolower(e.SemanticName[k]);
    o.semantic_index = e.SemanticIndex;
    o.vertex_format = vertex_format(e.Format);
    if (!o.vertex_format) {
      D3D12MTL_ERR("PSO: vertex format %u not supported", e.Format);
      return E_INVALIDARG;
    }
    o.slot = std::min<UINT>(e.InputSlot, D3DMTL_MAX_VERTEX_BUFFERS - 1);
    o.offset = e.AlignedByteOffset == D3D12_APPEND_ALIGNED_ELEMENT ? ((slot_end[o.slot] + 3) & ~3u) : e.AlignedByteOffset;
    UINT bytes = format_info(e.Format).bytes;
    if (!bytes) { // vertex-only formats not in the texture table
      switch (e.Format) {
      case DXGI_FORMAT_R32G32B32_FLOAT: case DXGI_FORMAT_R32G32B32_UINT: case DXGI_FORMAT_R32G32B32_SINT: bytes = 12; break;
      case DXGI_FORMAT_R32G32B32A32_UINT: case DXGI_FORMAT_R32G32B32A32_SINT: bytes = 16; break;
      case DXGI_FORMAT_R32G32_UINT: case DXGI_FORMAT_R32G32_SINT: bytes = 8; break;
      case DXGI_FORMAT_R32_SINT: bytes = 4; break;
      default: bytes = 8; break;
      }
    }
    slot_end[o.slot] = o.offset + bytes;
    o.per_instance = e.InputSlotClass == D3D12_INPUT_CLASSIFICATION_PER_INSTANCE_DATA;
    o.step_rate = e.InstanceDataStepRate;
  }
  a.elements = (uint64_t)(uintptr_t)elems;
  const auto &dsd = d.DepthStencilState;
  if (d.DSVFormat != DXGI_FORMAT_UNKNOWN) {
    a.depth_stencil.depth_enable = dsd.DepthEnable;
    a.depth_stencil.depth_write = dsd.DepthWriteMask == D3D12_DEPTH_WRITE_MASK_ALL;
    a.depth_stencil.depth_func = dsd.DepthFunc;
    a.depth_stencil.stencil_enable = dsd.StencilEnable;
    a.depth_stencil.stencil_read_mask = dsd.StencilReadMask;
    a.depth_stencil.stencil_write_mask = dsd.StencilWriteMask;
    const D3D12_DEPTH_STENCILOP_DESC *faces[2] = {&dsd.FrontFace, &dsd.BackFace};
    uint32_t *outs[2] = {a.depth_stencil.front, a.depth_stencil.back};
    for (int f = 0; f < 2; f++) {
      outs[f][0] = faces[f]->StencilFailOp;
      outs[f][1] = faces[f]->StencilDepthFailOp;
      outs[f][2] = faces[f]->StencilPassOp;
      outs[f][3] = faces[f]->StencilFunc;
    }
  }
  switch (d.PrimitiveTopologyType) {
  case D3D12_PRIMITIVE_TOPOLOGY_TYPE_POINT: a.topology_class = 1; break;
  case D3D12_PRIMITIVE_TOPOLOGY_TYPE_LINE: a.topology_class = 2; break;
  case D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE: a.topology_class = 3; break;
  default:
    D3D12MTL_ERR("PSO: primitive topology type %u not supported", d.PrimitiveTopologyType);
    return E_INVALIDARG;
  }
  if (backend_call(D3DMTL_CALL_PSO_CREATE_GRAPHICS, &a) != D3DMTL_OK) {
    D3D12MTL_ERR("CreateGraphicsPipelineState: %s", a.error);
    return E_INVALIDARG;
  }
  handle_ = a.pso;

  // Raster state that Metal sets on the encoder (values asserted in backend.mm)
  const auto &rs = d.RasterizerState;
  cull_ = rs.CullMode == D3D12_CULL_MODE_FRONT ? 1 : rs.CullMode == D3D12_CULL_MODE_BACK ? 2 : 0;
  winding_ = rs.FrontCounterClockwise ? 1 : 0;
  fill_ = rs.FillMode == D3D12_FILL_MODE_WIREFRAME ? 1 : 0;
  clip_ = rs.DepthClipEnable ? 0 : 1;
  // D3D12's DepthBias is in units of the depth format's minimum resolvable difference; Metal's
  // setDepthBias takes the same kind of constant (float formats differ slightly).
  depth_bias_ = (float)rs.DepthBias;
  depth_bias_slope_ = rs.SlopeScaledDepthBias;
  depth_bias_clamp_ = rs.DepthBiasClamp;
  return S_OK;
}

PipelineState::~PipelineState() {
  if (handle_) {
    d3dmtl_handle_arg a = {handle_};
    backend_call(D3DMTL_CALL_PSO_DESTROY, &a);
  }
  if (root_) root_->Release();
}

void PipelineState::fill(d3dmtl_cmd_set_pso *c) const {
  c->pso = handle_;
  c->cull_mode = cull_;
  c->winding = winding_;
  c->fill_mode = fill_;
  c->depth_clip_mode = clip_;
  c->depth_bias = depth_bias_;
  c->depth_bias_slope = depth_bias_slope_;
  c->depth_bias_clamp = depth_bias_clamp_;
}

// ---- Device ----

HRESULT STDMETHODCALLTYPE Device::CreateRootSignature(UINT nodeMask, const void *blob, SIZE_T size, REFIID riid,
                                                      void **ppv) {
  if (!blob || !size) return E_INVALIDARG;
  return create_object<RootSignature>(riid, ppv, this, blob, (size_t)size);
}

HRESULT STDMETHODCALLTYPE Device::CreateComputePipelineState(const D3D12_COMPUTE_PIPELINE_STATE_DESC *pDesc, REFIID riid,
                                                             void **ppv) {
  if (!pDesc) return E_INVALIDARG;
  return create_object<PipelineState>(riid, ppv, this, *pDesc);
}

HRESULT STDMETHODCALLTYPE Device::CreateGraphicsPipelineState(const D3D12_GRAPHICS_PIPELINE_STATE_DESC *pDesc,
                                                              REFIID riid, void **ppv) {
  if (!pDesc) return E_INVALIDARG;
  return create_object<PipelineState>(riid, ppv, this, *pDesc);
}

} // namespace d3d12mtl

using namespace d3d12mtl;

extern "C" D3D12MTL_EXPORT HRESULT WINAPI D3D12SerializeRootSignature(const D3D12_ROOT_SIGNATURE_DESC *pDesc,
                                                                      D3D_ROOT_SIGNATURE_VERSION Version,
                                                                      ID3DBlob **ppBlob, ID3DBlob **ppErrorBlob) {
  if (!pDesc) return make_blobs({}, ppBlob, ppErrorBlob, "null root signature description");
  return make_blobs(serialize<D3D12_ROOT_SIGNATURE_DESC, D3D12_ROOT_PARAMETER>(*pDesc, false), ppBlob, ppErrorBlob, nullptr);
}

extern "C" D3D12MTL_EXPORT HRESULT WINAPI D3D12SerializeVersionedRootSignature(
    const D3D12_VERSIONED_ROOT_SIGNATURE_DESC *pDesc, ID3DBlob **ppBlob, ID3DBlob **ppErrorBlob) {
  if (!pDesc) return make_blobs({}, ppBlob, ppErrorBlob, "null root signature description");
  switch (pDesc->Version) {
  case D3D_ROOT_SIGNATURE_VERSION_1_0:
    return make_blobs(serialize<D3D12_ROOT_SIGNATURE_DESC, D3D12_ROOT_PARAMETER>(pDesc->Desc_1_0, false), ppBlob,
                      ppErrorBlob, nullptr);
  case D3D_ROOT_SIGNATURE_VERSION_1_1:
    return make_blobs(serialize<D3D12_ROOT_SIGNATURE_DESC1, D3D12_ROOT_PARAMETER1>(pDesc->Desc_1_1, true), ppBlob,
                      ppErrorBlob, nullptr);
  default:
    return make_blobs({}, ppBlob, ppErrorBlob, "root signature version 1.2 is not supported yet");
  }
}
