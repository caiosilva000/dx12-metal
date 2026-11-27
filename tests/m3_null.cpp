// M3 null descriptors: SRVs/UAVs created with a null resource (D3D12: reads return 0, writes are
// dropped) read by a compute shader, once per command list over several rounds; the GPU must not
// fault or time out (Expedition 33's FSR pass timed out on its first frame).
#include "test_common.hpp"
#include "nullread_cs.h"

#include <cstring>
#include <initializer_list>

int main() {
  Gpu g;
  HR(g.init());
  D3D12_DESCRIPTOR_RANGE ranges[2] = {{D3D12_DESCRIPTOR_RANGE_TYPE_SRV, 6, 0, 0, 0}, {D3D12_DESCRIPTOR_RANGE_TYPE_UAV, 2, 0, 0, 6}};
  D3D12_ROOT_PARAMETER rp[2] = {};
  rp[0].ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
  rp[0].DescriptorTable = {2, ranges};
  rp[1].ParameterType = D3D12_ROOT_PARAMETER_TYPE_UAV;
  rp[1].Descriptor = {2, 0};
  D3D12_STATIC_SAMPLER_DESC ss = {};
  ss.Filter = D3D12_FILTER_MIN_MAG_MIP_LINEAR;
  ss.AddressU = ss.AddressV = ss.AddressW = D3D12_TEXTURE_ADDRESS_MODE_CLAMP;
  ss.MaxLOD = D3D12_FLOAT32_MAX;
  ID3D12RootSignature *root = make_root_signature(g.dev, {2, rp, 1, &ss, D3D12_ROOT_SIGNATURE_FLAG_NONE});
  D3D12_COMPUTE_PIPELINE_STATE_DESC cd = {};
  cd.pRootSignature = root;
  cd.CS = {nullread_cs, nullread_cs_len};
  ID3D12PipelineState *pso = nullptr;
  HR(g.dev->CreateComputePipelineState(&cd, __uuidof(ID3D12PipelineState), (void **)&pso));

  D3D12_DESCRIPTOR_HEAP_DESC hd = {D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, 8, D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE};
  ID3D12DescriptorHeap *heap = nullptr;
  HR(g.dev->CreateDescriptorHeap(&hd, __uuidof(ID3D12DescriptorHeap), (void **)&heap));
  UINT inc = g.dev->GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);
  D3D12_CPU_DESCRIPTOR_HANDLE h = cpu_start(heap);
  auto srv = [&](D3D12_SRV_DIMENSION dim, DXGI_FORMAT f, UINT stride = 0, bool raw = false) {
    D3D12_SHADER_RESOURCE_VIEW_DESC v = {};
    v.Format = f;
    v.ViewDimension = dim;
    v.Shader4ComponentMapping = D3D12_DEFAULT_SHADER_4_COMPONENT_MAPPING;
    if (dim == D3D12_SRV_DIMENSION_BUFFER) {
      v.Buffer.NumElements = 16;
      v.Buffer.StructureByteStride = stride;
      v.Buffer.Flags = raw ? D3D12_BUFFER_SRV_FLAG_RAW : D3D12_BUFFER_SRV_FLAG_NONE;
    } else {
      v.Texture2D.MipLevels = 1; // same offset in every texture union member
    }
    g.dev->CreateShaderResourceView(nullptr, &v, h);
    h.ptr += inc;
  };
  srv(D3D12_SRV_DIMENSION_TEXTURE2D, DXGI_FORMAT_R8G8B8A8_UNORM);
  srv(D3D12_SRV_DIMENSION_BUFFER, DXGI_FORMAT_R32G32B32A32_FLOAT);
  srv(D3D12_SRV_DIMENSION_BUFFER, DXGI_FORMAT_R32_TYPELESS, 0, true);
  srv(D3D12_SRV_DIMENSION_TEXTURECUBE, DXGI_FORMAT_R16G16B16A16_FLOAT);
  srv(D3D12_SRV_DIMENSION_TEXTURE3D, DXGI_FORMAT_R11G11B10_FLOAT);
  srv(D3D12_SRV_DIMENSION_BUFFER, DXGI_FORMAT_UNKNOWN, 4);
  D3D12_UNORDERED_ACCESS_VIEW_DESC u = {};
  u.Format = DXGI_FORMAT_R16G16B16A16_FLOAT;
  u.ViewDimension = D3D12_UAV_DIMENSION_TEXTURE2D;
  g.dev->CreateUnorderedAccessView(nullptr, nullptr, &u, h);
  h.ptr += inc;
  u.Format = DXGI_FORMAT_R32_UINT;
  u.ViewDimension = D3D12_UAV_DIMENSION_BUFFER;
  u.Buffer.NumElements = 16;
  g.dev->CreateUnorderedAccessView(nullptr, nullptr, &u, h);

  ID3D12Resource *ob = make_buffer(g.dev, D3D12_HEAP_TYPE_DEFAULT, 256, D3D12_RESOURCE_STATE_UNORDERED_ACCESS,
                                   D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS);
  ID3D12Resource *rb = make_buffer(g.dev, D3D12_HEAP_TYPE_READBACK, 256, D3D12_RESOURCE_STATE_COPY_DEST);
  int bad = 0;
  uint32_t last[9] = {};
  for (int round = 0; round < 4; round++) {
    g.begin();
    g.list->SetDescriptorHeaps(1, &heap);
    g.list->SetPipelineState(pso);
    g.list->SetComputeRootSignature(root);
    g.list->SetComputeRootDescriptorTable(0, gpu_start(heap));
    g.list->SetComputeRootUnorderedAccessView(1, ob->GetGPUVirtualAddress());
    g.list->Dispatch(1, 1, 1);
    D3D12_RESOURCE_BARRIER b = transition(ob, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE);
    g.list->ResourceBarrier(1, &b);
    g.list->CopyBufferRegion(rb, 0, ob, 0, 64);
    b = transition(ob, D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_UNORDERED_ACCESS);
    g.list->ResourceBarrier(1, &b);
    g.submit_and_wait();
    uint32_t *m = nullptr;
    HR(rb->Map(0, nullptr, (void **)&m));
    memcpy(last, m, sizeof(last));
    rb->Unmap(0, nullptr);
    if (last[8] != 0x1234) bad++;
    for (int i = 0; i < 8; i++)
      if (last[i]) bad++;
  }
  CHECK(bad == 0, "null descriptors read 0: t2d %x buf %x raw %x cube %x 3d %x struct %x uav2d %x uavbuf %x, ran %x",
        last[0], last[1], last[2], last[3], last[4], last[5], last[6], last[7], last[8]);
  for (auto *o : {(IUnknown *)ob, (IUnknown *)rb, (IUnknown *)heap, (IUnknown *)pso, (IUnknown *)root}) o->Release();
  CHECK(g.release() == 0, "device released");
  return finish("M3 null descriptors");
}
