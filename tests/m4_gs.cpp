// M4 geometry shader test (GS emulation through Metal mesh pipelines).
// A vertex buffer (POSITION, TEXCOORD0) feeds the vertex shader; the geometry shader writes each
// triangle into array slices 0 and 1 of a 2-slice target with a colour from root constants.
//  1. DrawInstanced: slice 0 red, slice 1 green.
//  2. DrawIndexedInstanced with other colours (blue, white), a 16-bit index buffer.
//  3./4. The same through ExecuteIndirect (2 commands, the first empty), colours swapped.
//  5./6. A point list (no vertex buffer) expanded into quads, 4096 points: DrawInstanced and ExecuteIndirect.
#include "test_common.hpp"
#include "gs_gs.h"
#include "gs_ps.h"
#include "gs_vs.h"
#include "gspt_gs.h"
#include "gspt_ps.h"
#include "gspt_vs.h"

int main() {
  Gpu g;
  HR(g.init());
  D3D12_ROOT_PARAMETER rp = {};
  rp.ParameterType = D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS;
  rp.Constants = {0, 0, 8};
  ID3D12RootSignature *root = make_root_signature(
      g.dev, {1, &rp, 0, nullptr, D3D12_ROOT_SIGNATURE_FLAG_ALLOW_INPUT_ASSEMBLER_INPUT_LAYOUT});
  D3D12_INPUT_ELEMENT_DESC els[2] = {
      {"POSITION", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 0, D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA, 0},
      {"TEXCOORD", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 8, D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA, 0}};
  D3D12_GRAPHICS_PIPELINE_STATE_DESC pd = {};
  pd.pRootSignature = root;
  pd.VS = {gs_vs, gs_vs_len};
  pd.GS = {gs_gs, gs_gs_len};
  pd.PS = {gs_ps, gs_ps_len};
  pd.InputLayout = {els, 2};
  pd.BlendState.RenderTarget[0].RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
  pd.SampleMask = ~0u;
  pd.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
  pd.RasterizerState.CullMode = D3D12_CULL_MODE_NONE;
  pd.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
  pd.NumRenderTargets = 1;
  pd.RTVFormats[0] = DXGI_FORMAT_R8G8B8A8_UNORM;
  pd.SampleDesc.Count = 1;
  ID3D12PipelineState *pso = nullptr;
  HR(g.dev->CreateGraphicsPipelineState(&pd, __uuidof(ID3D12PipelineState), (void **)&pso));

  D3D12_HEAP_PROPERTIES def = {D3D12_HEAP_TYPE_DEFAULT};
  D3D12_RESOURCE_DESC ad = {D3D12_RESOURCE_DIMENSION_TEXTURE2D, 0, 16, 16, 2, 1, DXGI_FORMAT_R8G8B8A8_UNORM, {1, 0},
                            D3D12_TEXTURE_LAYOUT_UNKNOWN, D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET};
  ID3D12Resource *arr = nullptr;
  HR(g.dev->CreateCommittedResource(&def, D3D12_HEAP_FLAG_NONE, &ad, D3D12_RESOURCE_STATE_RENDER_TARGET, nullptr,
                                    __uuidof(ID3D12Resource), (void **)&arr));
  D3D12_DESCRIPTOR_HEAP_DESC rh = {D3D12_DESCRIPTOR_HEAP_TYPE_RTV, 1};
  ID3D12DescriptorHeap *rheap = nullptr;
  HR(g.dev->CreateDescriptorHeap(&rh, __uuidof(ID3D12DescriptorHeap), (void **)&rheap));
  D3D12_CPU_DESCRIPTOR_HANDLE rtv = cpu_start(rheap);
  D3D12_RENDER_TARGET_VIEW_DESC rv = {};
  rv.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
  rv.ViewDimension = D3D12_RTV_DIMENSION_TEXTURE2DARRAY;
  rv.Texture2DArray.ArraySize = 2;
  g.dev->CreateRenderTargetView(arr, &rv, rtv);

  // Full-screen triangle; the vertex buffer starts with 4 unused vertices (offset view).
  const float verts[7][4] = {{9, 9, -1, -1}, {9, 9, -1, -1}, {9, 9, -1, -1}, {9, 9, -1, -1},
                             {-1, 1, 0, 0},  {3, 1, 2, 0},   {-1, -3, 0, 2}};
  ID3D12Resource *vb = make_buffer(g.dev, D3D12_HEAP_TYPE_UPLOAD, sizeof(verts), D3D12_RESOURCE_STATE_GENERIC_READ);
  void *m = nullptr;
  HR(vb->Map(0, nullptr, &m));
  memcpy(m, verts, sizeof(verts));
  vb->Unmap(0, nullptr);
  const uint16_t idx[5] = {7, 7, 2, 0, 1}; // indices 2..4 with base vertex 4
  ID3D12Resource *ib = make_buffer(g.dev, D3D12_HEAP_TYPE_UPLOAD, sizeof(idx), D3D12_RESOURCE_STATE_GENERIC_READ);
  HR(ib->Map(0, nullptr, &m));
  memcpy(m, idx, sizeof(idx));
  ib->Unmap(0, nullptr);
  // ExecuteIndirect arguments: an empty command, then the draw of cases 1/2.
  D3D12_INDIRECT_ARGUMENT_DESC ad_draw = {D3D12_INDIRECT_ARGUMENT_TYPE_DRAW}, ad_idx = {D3D12_INDIRECT_ARGUMENT_TYPE_DRAW_INDEXED};
  D3D12_COMMAND_SIGNATURE_DESC sd_draw = {16, 1, &ad_draw, 0}, sd_idx = {20, 1, &ad_idx, 0};
  ID3D12CommandSignature *sig_draw = nullptr, *sig_idx = nullptr;
  HR(g.dev->CreateCommandSignature(&sd_draw, nullptr, __uuidof(ID3D12CommandSignature), (void **)&sig_draw));
  HR(g.dev->CreateCommandSignature(&sd_idx, nullptr, __uuidof(ID3D12CommandSignature), (void **)&sig_idx));
  const uint32_t ei[13] = {0, 1, 4, 0, 3, 1, 4, 0, /* indexed at 32: */ 0, 1, 2, 4, 0};
  const uint32_t ei_idx[10] = {0, 1, 2, 4, 0, 3, 1, 2, 4, 0};
  ID3D12Resource *args = make_buffer(g.dev, D3D12_HEAP_TYPE_UPLOAD, 128, D3D12_RESOURCE_STATE_GENERIC_READ);
  HR(args->Map(0, nullptr, &m));
  memcpy(m, ei, 32);
  memcpy((uint8_t *)m + 64, ei_idx, sizeof(ei_idx));
  args->Unmap(0, nullptr);
  D3D12_PLACED_SUBRESOURCE_FOOTPRINT lf[2];
  UINT64 total = 0;
  g.dev->GetCopyableFootprints(&ad, 0, 2, 0, lf, nullptr, nullptr, &total);
  ID3D12Resource *readback = make_buffer(g.dev, D3D12_HEAP_TYPE_READBACK, total, D3D12_RESOURCE_STATE_COPY_DEST);

  auto run = [&](bool indexed, bool indirect, const float colors[8], const char *what, const uint8_t want0[4], const uint8_t want1[4]) {
    g.begin();
    const float black[4] = {0, 0, 0, 0};
    g.list->ClearRenderTargetView(rtv, black, 0, nullptr);
    g.list->SetPipelineState(pso);
    g.list->SetGraphicsRootSignature(root);
    g.list->SetGraphicsRoot32BitConstants(0, 8, colors, 0);
    g.list->OMSetRenderTargets(1, &rtv, FALSE, nullptr);
    D3D12_VIEWPORT vp = {0, 0, 16, 16, 0, 1};
    D3D12_RECT sc = {0, 0, 16, 16};
    g.list->RSSetViewports(1, &vp);
    g.list->RSSetScissorRects(1, &sc);
    g.list->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    D3D12_VERTEX_BUFFER_VIEW vbv = {vb->GetGPUVirtualAddress(), sizeof(verts), 16};
    g.list->IASetVertexBuffers(0, 1, &vbv);
    if (indexed) {
      D3D12_INDEX_BUFFER_VIEW ibv = {ib->GetGPUVirtualAddress(), sizeof(idx), DXGI_FORMAT_R16_UINT};
      g.list->IASetIndexBuffer(&ibv);
      if (indirect) g.list->ExecuteIndirect(sig_idx, 2, args, 64, nullptr, 0);
      else g.list->DrawIndexedInstanced(3, 1, 2, 4, 0);
    } else if (indirect) {
      g.list->ExecuteIndirect(sig_draw, 2, args, 0, nullptr, 0);
    } else {
      g.list->DrawInstanced(3, 1, 4, 0);
    }
    D3D12_RESOURCE_BARRIER b = transition(arr, D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_SOURCE);
    g.list->ResourceBarrier(1, &b);
    for (UINT sl = 0; sl < 2; sl++) {
      D3D12_TEXTURE_COPY_LOCATION ld = {readback, D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, {}};
      ld.PlacedFootprint = lf[sl];
      D3D12_TEXTURE_COPY_LOCATION ls = {arr, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}};
      ls.SubresourceIndex = sl;
      g.list->CopyTextureRegion(&ld, 0, 0, 0, &ls, nullptr);
    }
    b = transition(arr, D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_RENDER_TARGET);
    g.list->ResourceBarrier(1, &b);
    g.submit_and_wait();
    uint8_t *lm = nullptr;
    HR(readback->Map(0, nullptr, (void **)&lm));
    const uint8_t *p0 = lm + lf[0].Offset + 5 * lf[0].Footprint.RowPitch + 20;
    const uint8_t *p1 = lm + lf[1].Offset + 11 * lf[1].Footprint.RowPitch + 40;
    CHECK(!memcmp(p0, want0, 4) && !memcmp(p1, want1, 4),
          "%s through a geometry shader: slice 0 = %u,%u,%u,%u, slice 1 = %u,%u,%u,%u (want %u,%u,%u,%u and %u,%u,%u,%u)",
          what, p0[0], p0[1], p0[2], p0[3], p1[0], p1[1], p1[2], p1[3], want0[0], want0[1], want0[2], want0[3], want1[0],
          want1[1], want1[2], want1[3]);
    readback->Unmap(0, nullptr);
  };
  const float c1[8] = {1, 0, 0, 1, 0, 1, 0, 1};
  const uint8_t red[4] = {255, 0, 0, 255}, green[4] = {0, 255, 0, 255};
  run(false, false, c1, "DrawInstanced", red, green);
  const float c2[8] = {0, 0, 1, 1, 1, 1, 1, 1};
  const uint8_t blue[4] = {0, 0, 255, 255}, white[4] = {255, 255, 255, 255};
  run(true, false, c2, "DrawIndexedInstanced", blue, white);
  run(false, true, c2, "ExecuteIndirect draw", blue, white);
  run(true, true, c1, "ExecuteIndirect indexed draw", red, green);

  // Point list through a geometry shader (Elden Ring's embers): every pixel of a 64x64 target is one point's quad.
  pd.VS = {gspt_vs, gspt_vs_len};
  pd.GS = {gspt_gs, gspt_gs_len};
  pd.PS = {gspt_ps, gspt_ps_len};
  pd.InputLayout = {};
  pd.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_POINT;
  pd.pRootSignature = root;
  ID3D12PipelineState *ppso = nullptr;
  HR(g.dev->CreateGraphicsPipelineState(&pd, __uuidof(ID3D12PipelineState), (void **)&ppso));
  D3D12_RESOURCE_DESC pt = {D3D12_RESOURCE_DIMENSION_TEXTURE2D, 0, 64, 64, 1, 1, DXGI_FORMAT_R8G8B8A8_UNORM, {1, 0},
                            D3D12_TEXTURE_LAYOUT_UNKNOWN, D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET};
  ID3D12Resource *ptex = nullptr;
  HR(g.dev->CreateCommittedResource(&def, D3D12_HEAP_FLAG_NONE, &pt, D3D12_RESOURCE_STATE_RENDER_TARGET, nullptr,
                                    __uuidof(ID3D12Resource), (void **)&ptex));
  g.dev->CreateRenderTargetView(ptex, nullptr, rtv);
  D3D12_PLACED_SUBRESOURCE_FOOTPRINT pf;
  UINT64 ptotal = 0;
  g.dev->GetCopyableFootprints(&pt, 0, 1, 0, &pf, nullptr, nullptr, &ptotal);
  ID3D12Resource *prb = make_buffer(g.dev, D3D12_HEAP_TYPE_READBACK, ptotal, D3D12_RESOURCE_STATE_COPY_DEST);
  const uint32_t pargs[4] = {4096, 1, 0, 0};
  HR(args->Map(0, nullptr, &m));
  memcpy((uint8_t *)m + 96, pargs, sizeof(pargs));
  args->Unmap(0, nullptr);
  for (int indirect = 0; indirect < 2; indirect++) {
    g.begin();
    const float black[4] = {0, 0, 0, 0};
    g.list->ClearRenderTargetView(rtv, black, 0, nullptr);
    g.list->SetPipelineState(ppso);
    g.list->SetGraphicsRootSignature(root);
    g.list->OMSetRenderTargets(1, &rtv, FALSE, nullptr);
    D3D12_VIEWPORT vp = {0, 0, 64, 64, 0, 1};
    D3D12_RECT sc = {0, 0, 64, 64};
    g.list->RSSetViewports(1, &vp);
    g.list->RSSetScissorRects(1, &sc);
    g.list->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_POINTLIST);
    if (indirect) g.list->ExecuteIndirect(sig_draw, 1, args, 96, nullptr, 0);
    else g.list->DrawInstanced(4096, 1, 0, 0);
    D3D12_RESOURCE_BARRIER b = transition(ptex, D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_SOURCE);
    g.list->ResourceBarrier(1, &b);
    D3D12_TEXTURE_COPY_LOCATION ld = {prb, D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, {}};
    ld.PlacedFootprint = pf;
    D3D12_TEXTURE_COPY_LOCATION ls = {ptex, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}};
    g.list->CopyTextureRegion(&ld, 0, 0, 0, &ls, nullptr);
    b = transition(ptex, D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_RENDER_TARGET);
    g.list->ResourceBarrier(1, &b);
    g.submit_and_wait();
    uint8_t *lm = nullptr;
    HR(prb->Map(0, nullptr, (void **)&lm));
    int lit = 0;
    for (int y = 0; y < 64; y++)
      for (int x = 0; x < 64; x++) lit += lm[pf.Offset + y * pf.Footprint.RowPitch + x * 4] == 255;
    CHECK(lit == 4096, "%s of 4096 points through a geometry shader: %d of 4096 pixels drawn",
          indirect ? "ExecuteIndirect" : "DrawInstanced", lit);
    prb->Unmap(0, nullptr);
  }
  prb->Release();
  ptex->Release();
  ppso->Release();

  readback->Release();
  args->Release();
  sig_idx->Release();
  sig_draw->Release();
  ib->Release();
  vb->Release();
  rheap->Release();
  arr->Release();
  pso->Release();
  root->Release();
  g.release();
  return finish("m4_gs");
}
