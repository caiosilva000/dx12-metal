// M3 formats test.
//  1. Typed buffer views: compute reads Buffer<uint> (R32_UINT SRV starting at element 4, after
//     other data) and writes RWBuffer<float4> (R32G32B32A32_FLOAT UAV).
//  2. Block compression: an 8x8 BC1 texture (four solid red blocks) uploaded through a
//     block-aware footprint and sampled into a 16x16 target; every pixel must be red.
#include "test_common.hpp"
#include "formats_cs.h"
#include "texture_ps.h"
#include "texture_vs.h"

#include <initializer_list>

int main() {
  const UINT N = 256, FIRST = 4; // 16-byte aligned start (unaligned starts: see docs/NOTES.md)
  Gpu g;
  HR(g.init());

  // ---- 1. typed buffers ----
  D3D12_DESCRIPTOR_RANGE ranges[2] = {{D3D12_DESCRIPTOR_RANGE_TYPE_SRV, 1, 0, 0, 0}, {D3D12_DESCRIPTOR_RANGE_TYPE_UAV, 1, 0, 0, 1}};
  D3D12_ROOT_PARAMETER p = {};
  p.ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
  p.DescriptorTable = {2, ranges};
  ID3D12RootSignature *croot = make_root_signature(g.dev, {1, &p, 0, nullptr, D3D12_ROOT_SIGNATURE_FLAG_NONE});
  D3D12_COMPUTE_PIPELINE_STATE_DESC cd = {};
  cd.pRootSignature = croot;
  cd.CS = {formats_cs, formats_cs_len};
  ID3D12PipelineState *cpso = nullptr;
  HR(g.dev->CreateComputePipelineState(&cd, __uuidof(ID3D12PipelineState), (void **)&cpso));
  ID3D12Resource *src = make_buffer(g.dev, D3D12_HEAP_TYPE_UPLOAD, (N + FIRST) * 4, D3D12_RESOURCE_STATE_GENERIC_READ);
  ID3D12Resource *dst = make_buffer(g.dev, D3D12_HEAP_TYPE_DEFAULT, N * 16, D3D12_RESOURCE_STATE_UNORDERED_ACCESS,
                                    D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS);
  ID3D12Resource *readback = make_buffer(g.dev, D3D12_HEAP_TYPE_READBACK, N * 16 + 65536, D3D12_RESOURCE_STATE_COPY_DEST);
  uint32_t *s = nullptr;
  HR(src->Map(0, nullptr, (void **)&s));
  for (UINT i = 0; i < N + FIRST; i++) s[i] = i < FIRST ? 0xdeadu : (i - FIRST) + 100;
  src->Unmap(0, nullptr);
  D3D12_DESCRIPTOR_HEAP_DESC hd = {D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, 3, D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE};
  ID3D12DescriptorHeap *heap = nullptr;
  HR(g.dev->CreateDescriptorHeap(&hd, __uuidof(ID3D12DescriptorHeap), (void **)&heap));
  UINT inc = g.dev->GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);
  D3D12_SHADER_RESOURCE_VIEW_DESC srv = {};
  srv.Format = DXGI_FORMAT_R32_UINT;
  srv.ViewDimension = D3D12_SRV_DIMENSION_BUFFER;
  srv.Shader4ComponentMapping = D3D12_DEFAULT_SHADER_4_COMPONENT_MAPPING;
  srv.Buffer.FirstElement = FIRST;
  srv.Buffer.NumElements = N;
  D3D12_CPU_DESCRIPTOR_HANDLE h = cpu_start(heap);
  g.dev->CreateShaderResourceView(src, &srv, h);
  D3D12_UNORDERED_ACCESS_VIEW_DESC uav = {};
  uav.Format = DXGI_FORMAT_R32G32B32A32_FLOAT;
  uav.ViewDimension = D3D12_UAV_DIMENSION_BUFFER;
  uav.Buffer.NumElements = N;
  h.ptr += inc;
  g.dev->CreateUnorderedAccessView(dst, nullptr, &uav, h);

  // ---- 2. BC1 texture ----
  D3D12_DESCRIPTOR_RANGE srange = {D3D12_DESCRIPTOR_RANGE_TYPE_SRV, 1, 0, 0, 0};
  D3D12_ROOT_PARAMETER gp = {};
  gp.ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
  gp.DescriptorTable = {1, &srange};
  D3D12_STATIC_SAMPLER_DESC ss = {};
  ss.Filter = D3D12_FILTER_MIN_MAG_MIP_POINT;
  ss.AddressU = ss.AddressV = ss.AddressW = D3D12_TEXTURE_ADDRESS_MODE_CLAMP;
  ss.MaxLOD = D3D12_FLOAT32_MAX;
  ID3D12RootSignature *groot = make_root_signature(g.dev, {1, &gp, 1, &ss, D3D12_ROOT_SIGNATURE_FLAG_NONE});
  D3D12_GRAPHICS_PIPELINE_STATE_DESC pd = {};
  pd.pRootSignature = groot;
  pd.VS = {texture_vs, texture_vs_len};
  pd.PS = {texture_ps, texture_ps_len};
  pd.BlendState.RenderTarget[0].RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
  pd.SampleMask = UINT_MAX;
  pd.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
  pd.RasterizerState.CullMode = D3D12_CULL_MODE_NONE;
  pd.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
  pd.NumRenderTargets = 1;
  pd.RTVFormats[0] = DXGI_FORMAT_R8G8B8A8_UNORM;
  pd.SampleDesc.Count = 1;
  ID3D12PipelineState *gpso = nullptr;
  HR(g.dev->CreateGraphicsPipelineState(&pd, __uuidof(ID3D12PipelineState), (void **)&gpso));

  D3D12_HEAP_PROPERTIES def = {D3D12_HEAP_TYPE_DEFAULT};
  D3D12_RESOURCE_DESC td = {};
  td.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
  td.Width = 8;
  td.Height = 8;
  td.DepthOrArraySize = 1;
  td.MipLevels = 1;
  td.Format = DXGI_FORMAT_BC1_UNORM;
  td.SampleDesc.Count = 1;
  ID3D12Resource *bc = nullptr;
  HR(g.dev->CreateCommittedResource(&def, D3D12_HEAP_FLAG_NONE, &td, D3D12_RESOURCE_STATE_COPY_DEST, nullptr,
                                    __uuidof(ID3D12Resource), (void **)&bc));
  D3D12_PLACED_SUBRESOURCE_FOOTPRINT bfp;
  UINT rows = 0;
  UINT64 row_bytes = 0, btotal = 0;
  g.dev->GetCopyableFootprints(&td, 0, 1, 0, &bfp, &rows, &row_bytes, &btotal);
  CHECK(rows == 2 && row_bytes == 16, "BC1 8x8 footprint: %u block rows of %llu bytes (pitch %u)", rows,
        (unsigned long long)row_bytes, bfp.Footprint.RowPitch);
  ID3D12Resource *upload = make_buffer(g.dev, D3D12_HEAP_TYPE_UPLOAD, btotal, D3D12_RESOURCE_STATE_GENERIC_READ);
  uint8_t *u = nullptr;
  HR(upload->Map(0, nullptr, (void **)&u));
  const uint8_t red_block[8] = {0x00, 0xF8, 0x00, 0xF8, 0, 0, 0, 0}; // color0 = color1 = RGB565 red, indices 0
  for (UINT r = 0; r < 2; r++)
    for (UINT b = 0; b < 2; b++) memcpy(u + r * bfp.Footprint.RowPitch + b * 8, red_block, 8);
  upload->Unmap(0, nullptr);
  h.ptr += inc;
  g.dev->CreateShaderResourceView(bc, nullptr, h);
  D3D12_GPU_DESCRIPTOR_HANDLE bc_gpu = gpu_start(heap);
  bc_gpu.ptr += 2 * inc;

  td.Width = td.Height = 16;
  td.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
  td.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;
  ID3D12Resource *rt = nullptr;
  HR(g.dev->CreateCommittedResource(&def, D3D12_HEAP_FLAG_NONE, &td, D3D12_RESOURCE_STATE_RENDER_TARGET, nullptr,
                                    __uuidof(ID3D12Resource), (void **)&rt));
  D3D12_PLACED_SUBRESOURCE_FOOTPRINT rfp;
  g.dev->GetCopyableFootprints(&td, 0, 1, 65536, &rfp, nullptr, nullptr, nullptr);
  D3D12_DESCRIPTOR_HEAP_DESC rhd = {D3D12_DESCRIPTOR_HEAP_TYPE_RTV, 1};
  ID3D12DescriptorHeap *rtv_heap = nullptr;
  HR(g.dev->CreateDescriptorHeap(&rhd, __uuidof(ID3D12DescriptorHeap), (void **)&rtv_heap));
  D3D12_CPU_DESCRIPTOR_HANDLE rtv = cpu_start(rtv_heap);
  g.dev->CreateRenderTargetView(rt, nullptr, rtv);

  // ---- record ----
  g.begin();
  g.list->SetDescriptorHeaps(1, &heap);
  g.list->SetPipelineState(cpso);
  g.list->SetComputeRootSignature(croot);
  g.list->SetComputeRootDescriptorTable(0, gpu_start(heap));
  g.list->Dispatch(N / 64, 1, 1);
  D3D12_TEXTURE_COPY_LOCATION tdst = {bc, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}};
  D3D12_TEXTURE_COPY_LOCATION tsrc = {upload, D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, {}};
  tsrc.PlacedFootprint = bfp;
  g.list->CopyTextureRegion(&tdst, 0, 0, 0, &tsrc, nullptr);
  D3D12_RESOURCE_BARRIER b[2] = {transition(dst, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE),
                                 transition(bc, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE)};
  g.list->ResourceBarrier(2, b);
  g.list->SetPipelineState(gpso);
  g.list->SetGraphicsRootSignature(groot);
  g.list->SetGraphicsRootDescriptorTable(0, bc_gpu);
  g.list->OMSetRenderTargets(1, &rtv, FALSE, nullptr);
  D3D12_VIEWPORT vp = {0, 0, 16, 16, 0, 1};
  D3D12_RECT sc = {0, 0, 16, 16};
  g.list->RSSetViewports(1, &vp);
  g.list->RSSetScissorRects(1, &sc);
  g.list->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
  g.list->DrawInstanced(3, 1, 0, 0);
  D3D12_RESOURCE_BARRIER rb = transition(rt, D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_SOURCE);
  g.list->ResourceBarrier(1, &rb);
  g.list->CopyBufferRegion(readback, 0, dst, 0, N * 16);
  D3D12_TEXTURE_COPY_LOCATION rdst = {readback, D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, {}};
  rdst.PlacedFootprint = rfp;
  D3D12_TEXTURE_COPY_LOCATION rsrc = {rt, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}};
  g.list->CopyTextureRegion(&rdst, 0, 0, 0, &rsrc, nullptr);
  g.submit_and_wait();

  uint8_t *m = nullptr;
  HR(readback->Map(0, nullptr, (void **)&m));
  const float *f = reinterpret_cast<const float *>(m);
  UINT bad = 0;
  for (UINT i = 0; i < N; i++)
    if (f[i * 4] != (float)(i + 100) || f[i * 4 + 1] != (float)((i + 100) * 2) || f[i * 4 + 3] != 1.0f) bad++;
  CHECK(bad == 0, "typed Buffer<uint> (starting at element 4) -> RWBuffer<float4>: dst[5] = %.0f,%.0f (%u wrong of %u)", f[20], f[21], bad, N);
  UINT badpx = 0;
  for (UINT y = 0; y < 16; y++)
    for (UINT x = 0; x < 16; x++) {
      const uint8_t *q = m + rfp.Offset + y * rfp.Footprint.RowPitch + x * 4;
      if (q[0] != 255 || q[1] != 0 || q[2] != 0 || q[3] != 255) badpx++;
    }
  const uint8_t *q = m + rfp.Offset;
  CHECK(badpx == 0, "BC1 texture sampled: pixel %u,%u,%u,%u (%u wrong of 256)", q[0], q[1], q[2], q[3], badpx);
  readback->Unmap(0, nullptr);

  for (auto *o : {(IUnknown *)rtv_heap, (IUnknown *)rt, (IUnknown *)upload, (IUnknown *)bc, (IUnknown *)gpso, (IUnknown *)groot,
                  (IUnknown *)heap, (IUnknown *)readback, (IUnknown *)dst, (IUnknown *)src, (IUnknown *)cpso, (IUnknown *)croot})
    o->Release();
  CHECK(g.release() == 0, "device released");
  return finish("M3 formats");
}
