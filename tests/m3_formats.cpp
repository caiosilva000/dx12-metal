// M3 formats test.
//  1. Typed buffer views: compute reads Buffer<uint> (R32_UINT SRV starting at element 4, after
//     other data) and writes RWBuffer<float4> (R32G32B32A32_FLOAT UAV).
//  2. Block compression: an 8x8 BC1 texture (four solid red blocks) uploaded through a
//     block-aware footprint and sampled into a 16x16 target; every pixel must be red.
//  5. Layered rendering: SV_RenderTargetArrayIndex from the vertex shader into a 2-slice array.
//  3. ClearUnorderedAccessView: typed (R32_UINT) and raw buffer views, and a float clear of an
//     R16G16B16A16_FLOAT texture.
#include "test_common.hpp"
#include "formats_cs.h"
#include "layered_ps.h"
#include "layered_vs.h"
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

  // ---- 3. UAV clears ----
  {
    ID3D12Resource *buf = make_buffer(g.dev, D3D12_HEAP_TYPE_DEFAULT, 1024, D3D12_RESOURCE_STATE_UNORDERED_ACCESS,
                                      D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS);
    D3D12_RESOURCE_DESC td = {D3D12_RESOURCE_DIMENSION_TEXTURE2D, 0, 4, 4, 1, 1, DXGI_FORMAT_R16G16B16A16_FLOAT, {1, 0},
                              D3D12_TEXTURE_LAYOUT_UNKNOWN, D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS};
    D3D12_HEAP_PROPERTIES hp = {D3D12_HEAP_TYPE_DEFAULT};
    ID3D12Resource *tex = nullptr;
    HR(g.dev->CreateCommittedResource(&hp, D3D12_HEAP_FLAG_NONE, &td, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, nullptr,
                                      __uuidof(ID3D12Resource), (void **)&tex));
    D3D12_DESCRIPTOR_HEAP_DESC chd = {D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, 3, D3D12_DESCRIPTOR_HEAP_FLAG_NONE};
    ID3D12DescriptorHeap *cpu_heap = nullptr;
    HR(g.dev->CreateDescriptorHeap(&chd, __uuidof(ID3D12DescriptorHeap), (void **)&cpu_heap));
    D3D12_CPU_DESCRIPTOR_HANDLE h0 = cpu_start(cpu_heap), h1 = {h0.ptr + inc}, h2 = {h0.ptr + 2 * inc};
    D3D12_UNORDERED_ACCESS_VIEW_DESC ud = {};
    ud.ViewDimension = D3D12_UAV_DIMENSION_BUFFER;
    ud.Format = DXGI_FORMAT_R32_UINT;
    ud.Buffer.FirstElement = 16; // bytes 64..127
    ud.Buffer.NumElements = 16;
    g.dev->CreateUnorderedAccessView(buf, nullptr, &ud, h0);
    ud.Format = DXGI_FORMAT_R32_TYPELESS;
    ud.Buffer.Flags = D3D12_BUFFER_UAV_FLAG_RAW;
    ud.Buffer.FirstElement = 64; // bytes 256..319
    g.dev->CreateUnorderedAccessView(buf, nullptr, &ud, h1);
    g.dev->CreateUnorderedAccessView(tex, nullptr, nullptr, h2);
    g.begin();
    const UINT zero[4] = {}, u1[4] = {0x12345678u}, u2[4] = {0xabcdu};
    const FLOAT fv[4] = {1.0f, 0.5f, -2.0f, 0.0f};
    D3D12_GPU_DESCRIPTOR_HANDLE none = {};
    g.list->ClearUnorderedAccessViewUint(none, h0, buf, zero, 0, nullptr); // overwritten next
    ud.Buffer.Flags = D3D12_BUFFER_UAV_FLAG_NONE;
    g.list->ClearUnorderedAccessViewUint(none, h0, buf, u1, 0, nullptr);
    g.list->ClearUnorderedAccessViewUint(none, h1, buf, u2, 0, nullptr);
    g.list->ClearUnorderedAccessViewFloat(none, h2, tex, fv, 0, nullptr);
    D3D12_RESOURCE_BARRIER tb[2] = {};
    for (int i = 0; i < 2; i++) {
      tb[i].Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
      tb[i].Transition = {i ? tex : buf, D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES, D3D12_RESOURCE_STATE_UNORDERED_ACCESS,
                          D3D12_RESOURCE_STATE_COPY_SOURCE};
    }
    g.list->ResourceBarrier(2, tb);
    g.list->CopyBufferRegion(readback, 0, buf, 0, 1024);
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT tfp = {};
    g.dev->GetCopyableFootprints(&td, 0, 1, 2048, &tfp, nullptr, nullptr, nullptr);
    D3D12_TEXTURE_COPY_LOCATION tdst = {readback, D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, {}};
    tdst.PlacedFootprint = tfp;
    D3D12_TEXTURE_COPY_LOCATION tsrc = {tex, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}};
    g.list->CopyTextureRegion(&tdst, 0, 0, 0, &tsrc, nullptr);
    g.submit_and_wait();
    uint8_t *mm = nullptr;
    HR(readback->Map(0, nullptr, (void **)&mm));
    const uint32_t *w = reinterpret_cast<const uint32_t *>(mm);
    UINT badw = 0;
    for (UINT i = 16; i < 32; i++) badw += w[i] != 0x12345678u;
    for (UINT i = 64; i < 80; i++) badw += w[i] != 0xabcdu;
    CHECK(badw == 0, "UAV clears of typed and raw buffer views: %08x %08x (%u wrong of 32)", w[16], w[64], badw);
    const uint16_t *t = reinterpret_cast<const uint16_t *>(mm + tfp.Offset);
    // half: 1.0 = 0x3c00, 0.5 = 0x3800, -2.0 = 0xc000, 0 = 0
    UINT badt = 0;
    for (UINT y = 0; y < 4; y++)
      for (UINT x = 0; x < 4; x++) {
        const uint16_t *px = reinterpret_cast<const uint16_t *>(mm + tfp.Offset + y * tfp.Footprint.RowPitch) + x * 4;
        badt += px[0] != 0x3c00 || px[1] != 0x3800 || px[2] != 0xc000 || px[3] != 0;
      }
    CHECK(badt == 0, "UAV float clear of an RGBA16F texture: %04x %04x %04x %04x (%u wrong of 16)", t[0], t[1], t[2], t[3], badt);
    readback->Unmap(0, nullptr);
    cpu_heap->Release();
    tex->Release();
    buf->Release();
  }

  // ---- 4. video-frame upload: B8G8R8A8_TYPELESS texture, YUY2 bytes, round trip ----
  {
    const UINT W = 960, H = 16;
    D3D12_RESOURCE_DESC td = {D3D12_RESOURCE_DIMENSION_TEXTURE2D, 0, W, H, 1, 1, DXGI_FORMAT_B8G8R8A8_TYPELESS, {1, 0},
                              D3D12_TEXTURE_LAYOUT_UNKNOWN, D3D12_RESOURCE_FLAG_NONE};
    D3D12_HEAP_PROPERTIES hp = {D3D12_HEAP_TYPE_DEFAULT};
    ID3D12Resource *tex = nullptr;
    HR(g.dev->CreateCommittedResource(&hp, D3D12_HEAP_FLAG_NONE, &td, D3D12_RESOURCE_STATE_COPY_DEST, nullptr,
                                      __uuidof(ID3D12Resource), (void **)&tex));
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT fp = {};
    UINT64 total = 0;
    g.dev->GetCopyableFootprints(&td, 0, 1, 0, &fp, nullptr, nullptr, &total);
    ID3D12Resource *up = make_buffer(g.dev, D3D12_HEAP_TYPE_UPLOAD, total, D3D12_RESOURCE_STATE_GENERIC_READ);
    uint8_t *u8 = nullptr;
    HR(up->Map(0, nullptr, (void **)&u8));
    for (UINT y = 0; y < H; y++)
      for (UINT x = 0; x < W; x++) {
        uint8_t *px = u8 + fp.Offset + y * fp.Footprint.RowPitch + x * 4;
        px[0] = 0x10; px[1] = 0x80; px[2] = 0x20; px[3] = 0x90; // Y0 U Y1 V
      }
    up->Unmap(0, nullptr);
    g.begin();
    D3D12_TEXTURE_COPY_LOCATION dst = {tex, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}};
    D3D12_TEXTURE_COPY_LOCATION src = {up, D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, {}};
    src.PlacedFootprint = fp;
    g.list->CopyTextureRegion(&dst, 0, 0, 0, &src, nullptr);
    D3D12_RESOURCE_BARRIER b = {};
    b.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
    b.Transition = {tex, D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_COPY_SOURCE};
    g.list->ResourceBarrier(1, &b);
    D3D12_TEXTURE_COPY_LOCATION rd = {readback, D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, {}};
    rd.PlacedFootprint = fp;
    D3D12_TEXTURE_COPY_LOCATION ts = {tex, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}};
    g.list->CopyTextureRegion(&rd, 0, 0, 0, &ts, nullptr);
    g.submit_and_wait();
    uint8_t *mm = nullptr;
    HR(readback->Map(0, nullptr, (void **)&mm));
    const uint8_t *q4 = mm + fp.Offset + 5 * fp.Footprint.RowPitch + 100 * 4;
    UINT badb = 0;
    for (UINT y = 0; y < H; y++)
      for (UINT x = 0; x < W; x++) {
        const uint8_t *px = mm + fp.Offset + y * fp.Footprint.RowPitch + x * 4;
        badb += px[0] != 0x10 || px[1] != 0x80 || px[2] != 0x20 || px[3] != 0x90;
      }
    CHECK(badb == 0, "B8G8R8A8_TYPELESS upload round trip (pitch %u): %02x %02x %02x %02x (%u wrong of %u)",
          fp.Footprint.RowPitch, q4[0], q4[1], q4[2], q4[3], badb, W * H);
    readback->Unmap(0, nullptr);

    // Sampled through a B8G8R8A8_UNORM SRV into the RGBA8 target: RGBA = (Y1, U, Y0, V).
    D3D12_DESCRIPTOR_HEAP_DESC vhd = {D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, 1, D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE};
    ID3D12DescriptorHeap *vheap = nullptr;
    HR(g.dev->CreateDescriptorHeap(&vhd, __uuidof(ID3D12DescriptorHeap), (void **)&vheap));
    D3D12_SHADER_RESOURCE_VIEW_DESC sv = {};
    sv.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    sv.ViewDimension = D3D12_SRV_DIMENSION_TEXTURE2D;
    sv.Shader4ComponentMapping = D3D12_DEFAULT_SHADER_4_COMPONENT_MAPPING;
    sv.Texture2D.MipLevels = 1;
    g.dev->CreateShaderResourceView(tex, &sv, cpu_start(vheap));
    g.begin();
    D3D12_RESOURCE_BARRIER b2[2] = {transition(tex, D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE),
                                    transition(rt, D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_RENDER_TARGET)};
    g.list->ResourceBarrier(2, b2);
    g.list->SetDescriptorHeaps(1, &vheap);
    g.list->SetPipelineState(gpso);
    g.list->SetGraphicsRootSignature(groot);
    g.list->SetGraphicsRootDescriptorTable(0, gpu_start(vheap));
    g.list->OMSetRenderTargets(1, &rtv, FALSE, nullptr);
    D3D12_VIEWPORT vp2 = {0, 0, 16, 16, 0, 1};
    D3D12_RECT sc2 = {0, 0, 16, 16};
    g.list->RSSetViewports(1, &vp2);
    g.list->RSSetScissorRects(1, &sc2);
    g.list->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    g.list->DrawInstanced(3, 1, 0, 0);
    D3D12_RESOURCE_BARRIER b3 = transition(rt, D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_SOURCE);
    g.list->ResourceBarrier(1, &b3);
    D3D12_TEXTURE_COPY_LOCATION rdst2 = {readback, D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, {}};
    rdst2.PlacedFootprint = rfp;
    D3D12_TEXTURE_COPY_LOCATION rsrc2 = {rt, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}};
    g.list->CopyTextureRegion(&rdst2, 0, 0, 0, &rsrc2, nullptr);
    g.submit_and_wait();
    HR(readback->Map(0, nullptr, (void **)&mm));
    const uint8_t *s5 = mm + rfp.Offset + 5 * rfp.Footprint.RowPitch + 5 * 4;
    CHECK(s5[0] == 0x20 && s5[1] == 0x80 && s5[2] == 0x10 && s5[3] == 0x90,
          "BGRA8 SRV of a typeless texture sampled: RGBA %02x %02x %02x %02x (want 20 80 10 90)", s5[0], s5[1], s5[2], s5[3]);
    readback->Unmap(0, nullptr);
    vheap->Release();
    up->Release();
    tex->Release();
  }

  // ---- 5. layered rendering (no geometry shader) ----
  {
    ID3D12RootSignature *lroot = make_root_signature(g.dev, {0, nullptr, 0, nullptr, D3D12_ROOT_SIGNATURE_FLAG_NONE});
    D3D12_GRAPHICS_PIPELINE_STATE_DESC lp = pd;
    lp.pRootSignature = lroot;
    lp.VS = {layered_vs, layered_vs_len};
    lp.PS = {layered_ps, layered_ps_len};
    ID3D12PipelineState *lpso = nullptr;
    HR(g.dev->CreateGraphicsPipelineState(&lp, __uuidof(ID3D12PipelineState), (void **)&lpso));
    D3D12_RESOURCE_DESC ad = {D3D12_RESOURCE_DIMENSION_TEXTURE2D, 0, 16, 16, 2, 1, DXGI_FORMAT_R8G8B8A8_UNORM, {1, 0},
                              D3D12_TEXTURE_LAYOUT_UNKNOWN, D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET};
    ID3D12Resource *arr = nullptr;
    HR(g.dev->CreateCommittedResource(&def, D3D12_HEAP_FLAG_NONE, &ad, D3D12_RESOURCE_STATE_RENDER_TARGET, nullptr,
                                      __uuidof(ID3D12Resource), (void **)&arr));
    D3D12_RENDER_TARGET_VIEW_DESC rv = {};
    rv.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    rv.ViewDimension = D3D12_RTV_DIMENSION_TEXTURE2DARRAY;
    rv.Texture2DArray.ArraySize = 2;
    g.dev->CreateRenderTargetView(arr, &rv, rtv);
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT lf[2];
    g.dev->GetCopyableFootprints(&ad, 0, 2, 0, lf, nullptr, nullptr, nullptr);
    g.begin();
    const float black[4] = {0, 0, 0, 1};
    g.list->ClearRenderTargetView(rtv, black, 0, nullptr);
    g.list->SetPipelineState(lpso);
    g.list->SetGraphicsRootSignature(lroot);
    g.list->OMSetRenderTargets(1, &rtv, FALSE, nullptr);
    D3D12_VIEWPORT vp3 = {0, 0, 16, 16, 0, 1};
    D3D12_RECT sc3 = {0, 0, 16, 16};
    g.list->RSSetViewports(1, &vp3);
    g.list->RSSetScissorRects(1, &sc3);
    g.list->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    g.list->DrawInstanced(3, 2, 0, 0);
    D3D12_RESOURCE_BARRIER b4 = transition(arr, D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_SOURCE);
    g.list->ResourceBarrier(1, &b4);
    for (UINT sl = 0; sl < 2; sl++) {
      D3D12_TEXTURE_COPY_LOCATION ld = {readback, D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, {}};
      ld.PlacedFootprint = lf[sl];
      D3D12_TEXTURE_COPY_LOCATION ls = {arr, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}};
      ls.SubresourceIndex = sl;
      g.list->CopyTextureRegion(&ld, 0, 0, 0, &ls, nullptr);
    }
    g.submit_and_wait();
    uint8_t *lm = nullptr;
    HR(readback->Map(0, nullptr, (void **)&lm));
    const uint8_t *p0 = lm + lf[0].Offset + 5 * lf[0].Footprint.RowPitch + 20;
    const uint8_t *p1 = lm + lf[1].Offset + 5 * lf[1].Footprint.RowPitch + 20;
    CHECK(p0[0] == 255 && p0[1] == 0 && p1[0] == 0 && p1[1] == 255,
          "layered rendering from the vertex shader: slice 0 = %u,%u,%u, slice 1 = %u,%u,%u (want red, green)", p0[0], p0[1],
          p0[2], p1[0], p1[1], p1[2]);
    readback->Unmap(0, nullptr);
    arr->Release();
    lpso->Release();
    lroot->Release();
  }

  for (auto *o : {(IUnknown *)rtv_heap, (IUnknown *)rt, (IUnknown *)upload, (IUnknown *)bc, (IUnknown *)gpso, (IUnknown *)groot,
                  (IUnknown *)heap, (IUnknown *)readback, (IUnknown *)dst, (IUnknown *)src, (IUnknown *)cpso, (IUnknown *)croot})
    o->Release();
  CHECK(g.release() == 0, "device released");
  return finish("M3 formats");
}
