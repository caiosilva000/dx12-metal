// M4 MetalFX frame interpolation into a given texture (D3DMTL_METALFX_INTERP_GUID, what our NGX core
// records for DLSS frame generation): two flat frames of the same colour, flat depth, zero motion.
// The output, cleared to another colour first, must come out as that colour: the interpolator ran
// and wrote the texture. A UI texture (fully transparent) is laid over it.
#include "test_common.hpp"
#include "d3d12mtl_abi.h"
#include "d3d12mtl_metalfx.h"

#include <cmath>
#include <cstring>
#include <utility>

static ID3D12Resource *tex(ID3D12Device *dev, UINT w, UINT h, DXGI_FORMAT f, D3D12_RESOURCE_FLAGS flags, D3D12_RESOURCE_STATES st,
                           const D3D12_CLEAR_VALUE *cv = nullptr) {
  D3D12_HEAP_PROPERTIES hp = {D3D12_HEAP_TYPE_DEFAULT};
  D3D12_RESOURCE_DESC d = {D3D12_RESOURCE_DIMENSION_TEXTURE2D, 0, w, h, 1, 1, f, {1, 0}, D3D12_TEXTURE_LAYOUT_UNKNOWN, flags};
  ID3D12Resource *r = nullptr;
  if (FAILED(dev->CreateCommittedResource(&hp, D3D12_HEAP_FLAG_NONE, &d, st, cv, __uuidof(ID3D12Resource), (void **)&r))) return nullptr;
  return r;
}

int main() {
  Gpu g;
  HR(g.init());
  const UINT W = 256, H = 160, IW = 128, IH = 80;
  const auto RT = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET, UAV = D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;
  ID3D12Resource *prev = tex(g.dev, W, H, DXGI_FORMAT_R10G10B10A2_UNORM, RT, D3D12_RESOURCE_STATE_RENDER_TARGET);
  ID3D12Resource *color = tex(g.dev, W, H, DXGI_FORMAT_R10G10B10A2_UNORM, RT, D3D12_RESOURCE_STATE_RENDER_TARGET);
  ID3D12Resource *out = tex(g.dev, W, H, DXGI_FORMAT_R10G10B10A2_UNORM, (D3D12_RESOURCE_FLAGS)(RT | UAV), D3D12_RESOURCE_STATE_RENDER_TARGET);
  ID3D12Resource *ui = tex(g.dev, W, H, DXGI_FORMAT_B8G8R8A8_UNORM, RT, D3D12_RESOURCE_STATE_RENDER_TARGET);
  ID3D12Resource *motion = tex(g.dev, IW, IH, DXGI_FORMAT_R16G16_FLOAT, RT, D3D12_RESOURCE_STATE_RENDER_TARGET);
  D3D12_CLEAR_VALUE dcv = {DXGI_FORMAT_D32_FLOAT, {}};
  dcv.DepthStencil.Depth = 0.5f;
  ID3D12Resource *depth = tex(g.dev, IW, IH, DXGI_FORMAT_D32_FLOAT, D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL, D3D12_RESOURCE_STATE_DEPTH_WRITE, &dcv);

  D3D12_DESCRIPTOR_HEAP_DESC rd = {D3D12_DESCRIPTOR_HEAP_TYPE_RTV, 5};
  ID3D12DescriptorHeap *rtvs = nullptr;
  HR(g.dev->CreateDescriptorHeap(&rd, __uuidof(ID3D12DescriptorHeap), (void **)&rtvs));
  D3D12_DESCRIPTOR_HEAP_DESC dd = {D3D12_DESCRIPTOR_HEAP_TYPE_DSV, 1};
  ID3D12DescriptorHeap *dsvs = nullptr;
  HR(g.dev->CreateDescriptorHeap(&dd, __uuidof(ID3D12DescriptorHeap), (void **)&dsvs));
  const UINT inc = g.dev->GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_RTV);
  ID3D12Resource *targets[5] = {prev, color, out, ui, motion};
  D3D12_CPU_DESCRIPTOR_HANDLE h[5];
  for (int i = 0; i < 5; i++) {
    h[i] = cpu_start(rtvs);
    h[i].ptr += i * inc;
    g.dev->CreateRenderTargetView(targets[i], nullptr, h[i]);
  }
  D3D12_CPU_DESCRIPTOR_HANDLE dh = cpu_start(dsvs);
  g.dev->CreateDepthStencilView(depth, nullptr, dh);

  D3D12_PLACED_SUBRESOURCE_FOOTPRINT fp = {};
  UINT64 total = 0;
  D3D12_RESOURCE_DESC od = {D3D12_RESOURCE_DIMENSION_TEXTURE2D, 0, W, H, 1, 1, DXGI_FORMAT_R10G10B10A2_UNORM, {1, 0}, D3D12_TEXTURE_LAYOUT_UNKNOWN, D3D12_RESOURCE_FLAG_NONE};
  g.dev->GetCopyableFootprints(&od, 0, 1, 0, &fp, nullptr, nullptr, &total);
  ID3D12Resource *rb = make_buffer(g.dev, D3D12_HEAP_TYPE_READBACK, total, D3D12_RESOURCE_STATE_COPY_DEST);

  const float orange[4] = {1.0f, 0.5f, 0.0f, 1.0f}, green[4] = {0, 1, 0, 1}, clear[4] = {0, 0, 0, 0}, zero[4] = {0, 0, 0, 0};
  uint32_t bad = 0;
  for (int frame = 0; frame < 3; frame++) {
    g.begin();
    g.list->ClearRenderTargetView(h[0], orange, 0, nullptr);
    g.list->ClearRenderTargetView(h[1], orange, 0, nullptr);
    g.list->ClearRenderTargetView(h[2], green, 0, nullptr);
    g.list->ClearRenderTargetView(h[3], clear, 0, nullptr);
    g.list->ClearRenderTargetView(h[4], zero, 0, nullptr);
    g.list->ClearDepthStencilView(dh, D3D12_CLEAR_FLAG_DEPTH, 0.5f, 0, 0, nullptr);
    d3dmtl_metalfx_interp_params ip = {};
    ip.version = D3DMTL_METALFX_VERSION;
    ip.flags = frame == 0 ? D3DMTL_MFX_RESET | D3DMTL_MFX_DEPTH_REVERSED : D3DMTL_MFX_DEPTH_REVERSED;
    ip.prev_color = prev;
    ip.color = color;
    ip.depth = depth;
    ip.motion = motion;
    ip.ui = ui;
    ip.output = out;
    ip.depth_w = IW;
    ip.depth_h = IH;
    ip.mv_scale_x = IW;
    ip.mv_scale_y = IH;
    ip.delta_time_ms = 33.3f;
    ip.near_plane = 0.1f;
    ip.far_plane = 1000.0f;
    ip.fov_y = 1.0f;
    ip.aspect = (float)W / H;
    const GUID kInterp = D3DMTL_METALFX_INTERP_GUID_INIT;
    CHECK(g.list->SetPrivateData(kInterp, sizeof(ip), &ip) == S_OK, "frame %d: interpolation recorded", frame);
    D3D12_RESOURCE_BARRIER b = transition(out, D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_SOURCE);
    g.list->ResourceBarrier(1, &b);
    D3D12_TEXTURE_COPY_LOCATION dst = {rb, D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, {}};
    dst.PlacedFootprint = fp;
    D3D12_TEXTURE_COPY_LOCATION src = {out, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}};
    g.list->CopyTextureRegion(&dst, 0, 0, 0, &src, nullptr);
    std::swap(b.Transition.StateBefore, b.Transition.StateAfter);
    g.list->ResourceBarrier(1, &b);
    g.submit_and_wait();
  }
  const uint8_t *m = nullptr;
  HR(rb->Map(0, nullptr, (void **)&m));
  uint32_t first = 0;
  for (UINT y = 0; y < H; y++)
    for (UINT x = 0; x < W; x++) {
      uint32_t v;
      memcpy(&v, m + fp.Offset + y * fp.Footprint.RowPitch + x * 4, 4);
      if (!x && !y) first = v;
      const float r = (v & 1023) / 1023.0f, gg = ((v >> 10) & 1023) / 1023.0f, bb = ((v >> 20) & 1023) / 1023.0f;
      bad += fabsf(r - 1.0f) > 0.05f || fabsf(gg - 0.5f) > 0.05f || bb > 0.05f;
    }
  rb->Unmap(0, nullptr);
  CHECK(bad == 0, "interpolated output is the frames' colour, not the green it held (%u of %u pixels wrong, first %#x)", bad, W * H, first);
  rb->Release(); dsvs->Release(); rtvs->Release();
  for (auto *t : targets) t->Release();
  depth->Release();
  g.release();
  return finish("m4_mfx_interp");
}
