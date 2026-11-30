// M4 full-screen passes (D3D12MTL_FS_NOLOAD): a render pass whose first draw covers the whole target
// may skip loading it, and must not when the old content still shows. A 64x64 target is filled with
// red by a full-screen triangle, then in a later pass of a new list (a load):
//  1. a full-screen triangle writes green (overwrites: every pixel green);
//  2. a blended triangle (src 0.5, dst 0.5) adds blue to the green: the green must have been loaded;
//  3. a triangle under a viewport over the left half writes white: the right half keeps its colour.
#include "test_common.hpp"
#include "fullscreen_ps.h"
#include "fullscreen_vs.h"

int main() {
  const UINT W = 64, H = 64;
  Gpu g;
  HR(g.init());
  D3D12_ROOT_PARAMETER rp = {};
  rp.ParameterType = D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS;
  rp.Constants.Num32BitValues = 4;
  ID3D12RootSignature *root = make_root_signature(g.dev, {1, &rp, 0, nullptr, D3D12_ROOT_SIGNATURE_FLAG_NONE});
  auto pso = [&](bool blend) {
    D3D12_GRAPHICS_PIPELINE_STATE_DESC pd = {};
    pd.pRootSignature = root;
    pd.VS = {fullscreen_vs, fullscreen_vs_len};
    pd.PS = {fullscreen_ps, fullscreen_ps_len};
    pd.BlendState.RenderTarget[0].RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
    if (blend) {
      auto &b = pd.BlendState.RenderTarget[0];
      b.BlendEnable = TRUE;
      b.SrcBlend = b.DestBlend = D3D12_BLEND_ONE;
      b.SrcBlendAlpha = b.DestBlendAlpha = D3D12_BLEND_ONE;
      b.BlendOp = b.BlendOpAlpha = D3D12_BLEND_OP_ADD;
    }
    pd.SampleMask = UINT_MAX;
    pd.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
    pd.RasterizerState.CullMode = D3D12_CULL_MODE_NONE;
    pd.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
    pd.NumRenderTargets = 1;
    pd.RTVFormats[0] = DXGI_FORMAT_R8G8B8A8_UNORM;
    pd.SampleDesc.Count = 1;
    ID3D12PipelineState *p = nullptr;
    g.dev->CreateGraphicsPipelineState(&pd, __uuidof(ID3D12PipelineState), (void **)&p);
    return p;
  };
  ID3D12PipelineState *opaque = pso(false), *add = pso(true);
  CHECK(opaque && add, "pipelines created");
  D3D12_HEAP_PROPERTIES hp = {D3D12_HEAP_TYPE_DEFAULT};
  D3D12_RESOURCE_DESC rd = {D3D12_RESOURCE_DIMENSION_TEXTURE2D, 0, W, H, 1, 1, DXGI_FORMAT_R8G8B8A8_UNORM, {1, 0},
                            D3D12_TEXTURE_LAYOUT_UNKNOWN, D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET};
  ID3D12Resource *rt = nullptr;
  HR(g.dev->CreateCommittedResource(&hp, D3D12_HEAP_FLAG_NONE, &rd, D3D12_RESOURCE_STATE_RENDER_TARGET, nullptr,
                                    __uuidof(ID3D12Resource), (void **)&rt));
  D3D12_DESCRIPTOR_HEAP_DESC hd = {D3D12_DESCRIPTOR_HEAP_TYPE_RTV, 1};
  ID3D12DescriptorHeap *rtv_heap = nullptr;
  HR(g.dev->CreateDescriptorHeap(&hd, __uuidof(ID3D12DescriptorHeap), (void **)&rtv_heap));
  D3D12_CPU_DESCRIPTOR_HANDLE rtv = cpu_start(rtv_heap);
  g.dev->CreateRenderTargetView(rt, nullptr, rtv);
  ID3D12Resource *rb = make_buffer(g.dev, D3D12_HEAP_TYPE_READBACK, 256 * H, D3D12_RESOURCE_STATE_COPY_DEST);

  auto pass = [&](ID3D12PipelineState *p, const float col[4], float vp_w) {
    g.begin();
    g.list->SetPipelineState(p);
    g.list->SetGraphicsRootSignature(root);
    g.list->OMSetRenderTargets(1, &rtv, FALSE, nullptr);
    D3D12_VIEWPORT vp = {0, 0, vp_w, (float)H, 0, 1};
    g.list->RSSetViewports(1, &vp);
    D3D12_RECT sc = {0, 0, (LONG)W, (LONG)H};
    g.list->RSSetScissorRects(1, &sc);
    g.list->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    g.list->SetGraphicsRoot32BitConstants(0, 4, col, 0);
    g.list->DrawInstanced(3, 1, 0, 0);
    g.submit_and_wait();
  };
  auto read = [&](UINT x, UINT y) {
    g.begin();
    D3D12_RESOURCE_BARRIER b = transition(rt, D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_SOURCE);
    g.list->ResourceBarrier(1, &b);
    D3D12_TEXTURE_COPY_LOCATION dst = {rb, D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, {}};
    dst.PlacedFootprint.Footprint = {DXGI_FORMAT_R8G8B8A8_UNORM, W, H, 1, 256};
    D3D12_TEXTURE_COPY_LOCATION src = {rt, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}};
    g.list->CopyTextureRegion(&dst, 0, 0, 0, &src, nullptr);
    b = transition(rt, D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_RENDER_TARGET);
    g.list->ResourceBarrier(1, &b);
    g.submit_and_wait();
    uint8_t *m = nullptr;
    rb->Map(0, nullptr, (void **)&m);
    uint32_t v;
    memcpy(&v, m + y * 256 + x * 4, 4);
    rb->Unmap(0, nullptr);
    return v; // 0xAABBGGRR
  };
  const float red[4] = {1, 0, 0, 1}, green[4] = {0, 1, 0, 1}, blue[4] = {0, 0, 1, 0}, white[4] = {1, 1, 1, 1};
  pass(opaque, red, W);
  pass(opaque, green, W);
  uint32_t a = read(5, 5), b = read(60, 60);
  CHECK(a == 0xFF00FF00 && b == 0xFF00FF00, "full-screen pass overwrites everything: %08x %08x (want ff00ff00)", a, b);
  pass(add, blue, W);
  a = read(5, 5);
  CHECK(a == 0xFFFFFF00, "blended full-screen pass keeps the old colour: %08x (want ffffff00, green + blue)", a);
  pass(opaque, white, W / 2.0f);
  a = read(5, 5);
  b = read(60, 60);
  CHECK(a == 0xFFFFFFFF && b == 0xFFFFFF00, "half viewport: left %08x (want ffffffff), right %08x (want ffffff00, kept)", a, b);
  rb->Release(); rt->Release(); rtv_heap->Release(); opaque->Release(); add->Release(); root->Release();
  g.release();
  return finish("m4_fullscreen");
}
