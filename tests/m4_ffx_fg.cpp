// M4 FFX frame generation swap chain (x86-64 Windows build only): our amd_fidelityfx DLL
// (src/ffx_metalfx, copied next to this program).
//  1. A frame generation swap chain made for a window (FFX "for HWND" description) is a working
//     IDXGISwapChain4.
//  2. Its interpolation command list query returns a real, open command list. Unreal's FFX plugin
//     records into it and skips frame generation when the query fails (Expedition 33).
//  3. Work recorded there runs on the game queue: at the frame generation dispatch that names the
//     list, or at the next query when no dispatch comes. A copy recorded in the list is checked.
//  4. Its interpolation texture query returns a real texture of the back buffer's size (Lies of P
//     copies into it; the null resource we returned crashed the game), and a copy into it runs.
#include "test_common.hpp"

#include <dxgi1_6.h>

#include <cstdint>
#include <utility>

namespace {
struct Header { uint64_t type; Header *pNext; };
struct SwapForHwnd {
  Header header;
  IDXGISwapChain4 **swapchain;
  HWND hwnd;
  DXGI_SWAP_CHAIN_DESC1 *desc;
  DXGI_SWAP_CHAIN_FULLSCREEN_DESC *fullscreenDesc;
  IDXGIFactory *dxgiFactory;
  ID3D12CommandQueue *gameQueue;
};
struct QueryCmdList { Header header; void **pOutCommandList; };
struct DispatchFg { Header header; void *commandList; uint8_t rest[512]; };
struct ResDesc { uint32_t type, format, width, height, depth, mipCount, flags, usage; };
struct Resource { void *resource; ResDesc description; uint32_t state; };
struct QueryTexture { Header header; Resource *pOutTexture; };
constexpr uint64_t kSwapForHwnd = 0x30006, kSwapQueryCmdList = 0x30003, kSwapQueryTexture = 0x30004, kDispatchFg = 0x20003;

typedef uint32_t (*PFN_Create)(void **, Header *, const void *);
typedef uint32_t (*PFN_Destroy)(void **, const void *);
typedef uint32_t (*PFN_Query)(void **, Header *);
typedef uint32_t (*PFN_Dispatch)(void **, const Header *);

static D3D12_RESOURCE_DESC desc_of(ID3D12Resource *r) { // mingw's headers return it through a pointer
  D3D12_RESOURCE_DESC d;
#if defined(_MSC_VER) || !defined(_WIN32)
  d = r->GetDesc();
#else
  r->GetDesc(&d);
#endif
  return d;
}

LRESULT CALLBACK wndproc(HWND h, UINT m, WPARAM w, LPARAM l) { return DefWindowProcW(h, m, w, l); }
} // namespace

int main() {
  WNDCLASSW wc = {};
  wc.lpfnWndProc = wndproc;
  wc.hInstance = GetModuleHandleW(nullptr);
  wc.lpszClassName = L"d3d12mtl_m4_ffx_fg";
  RegisterClassW(&wc);
  HWND hwnd = CreateWindowW(wc.lpszClassName, L"m4_ffx_fg", WS_OVERLAPPEDWINDOW, 100, 100, 256, 256, nullptr, nullptr,
                            wc.hInstance, nullptr);
  CHECK(hwnd != nullptr, "window created");

  IDXGIFactory4 *factory = nullptr;
  HR(CreateDXGIFactory2(0, __uuidof(IDXGIFactory4), (void **)&factory));
  ID3D12Device *dev = nullptr;
  HR(D3D12CreateDevice(nullptr, D3D_FEATURE_LEVEL_11_0, __uuidof(ID3D12Device), (void **)&dev));
  D3D12_COMMAND_QUEUE_DESC qd = {D3D12_COMMAND_LIST_TYPE_DIRECT};
  ID3D12CommandQueue *queue = nullptr;
  HR(dev->CreateCommandQueue(&qd, __uuidof(ID3D12CommandQueue), (void **)&queue));
  ID3D12Fence *fence = nullptr;
  HR(dev->CreateFence(0, D3D12_FENCE_FLAG_NONE, __uuidof(ID3D12Fence), (void **)&fence));

  wchar_t path[MAX_PATH];
  GetModuleFileNameW(nullptr, path, MAX_PATH);
  wcscpy(wcsrchr(path, L'\\') + 1, L"amd_fidelityfx_upscaler_dx12.dll");
  HMODULE ffx = LoadLibraryW(path);
  CHECK(ffx != nullptr, "amd_fidelityfx_upscaler_dx12.dll loads");
  if (!ffx) return finish("m4_ffx_fg");
  auto create = (PFN_Create)(void *)GetProcAddress(ffx, "ffxCreateContext");
  auto destroy = (PFN_Destroy)(void *)GetProcAddress(ffx, "ffxDestroyContext");
  auto query = (PFN_Query)(void *)GetProcAddress(ffx, "ffxQuery");
  auto dispatch = (PFN_Dispatch)(void *)GetProcAddress(ffx, "ffxDispatch");
  CHECK(create && destroy && query && dispatch, "FFX exports");

  // 1. The swap chain
  DXGI_SWAP_CHAIN_DESC1 sd = {};
  sd.Width = 256;
  sd.Height = 256;
  sd.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
  sd.SampleDesc.Count = 1;
  sd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
  sd.BufferCount = 2;
  sd.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
  IDXGISwapChain4 *sc = nullptr;
  SwapForHwnd cd = {{kSwapForHwnd, nullptr}, &sc, hwnd, &sd, nullptr, factory, queue};
  void *swapctx = nullptr;
  CHECK(create(&swapctx, &cd.header, nullptr) == 0 && swapctx && sc, "frame generation swap chain created");
  if (!swapctx || !sc) return finish("m4_ffx_fg");

  // 2-3. Three rounds through the list ring: an upload buffer's value copied into a readback buffer.
  ID3D12Resource *src = make_buffer(dev, D3D12_HEAP_TYPE_UPLOAD, 256, D3D12_RESOURCE_STATE_GENERIC_READ);
  ID3D12Resource *dst = make_buffer(dev, D3D12_HEAP_TYPE_READBACK, 256, D3D12_RESOURCE_STATE_COPY_DEST);
  uint32_t *in = nullptr, *out = nullptr;
  HR(src->Map(0, nullptr, (void **)&in));
  HR(dst->Map(0, nullptr, (void **)&out));
  UINT64 fv = 0;
  for (uint32_t round = 0; round < 4; round++) {
    const uint32_t value = 0x51F00 + round;
    in[0] = value;
    out[0] = 0;
    void *list = nullptr;
    QueryCmdList q = {{kSwapQueryCmdList, nullptr}, &list};
    CHECK(query(&swapctx, &q.header) == 0 && list, "round %u: interpolation command list %p", round, list);
    if (!list) break;
    auto *gl = static_cast<ID3D12GraphicsCommandList *>(list);
    gl->CopyBufferRegion(dst, 0, src, 0, 4);
    if (round < 3) { // the frame generation dispatch that names the list runs it
      DispatchFg d = {};
      d.header.type = kDispatchFg;
      d.commandList = list;
      CHECK(dispatch(&swapctx, &d.header) == 0, "round %u: frame generation dispatch", round);
    } else { // no dispatch: the next query runs it
      void *next = nullptr;
      QueryCmdList q2 = {{kSwapQueryCmdList, nullptr}, &next};
      CHECK(query(&swapctx, &q2.header) == 0 && next, "round %u: next query", round);
    }
    HR(queue->Signal(fence, ++fv));
    if (fence->GetCompletedValue() < fv) fence->SetEventOnCompletion(fv, nullptr);
    CHECK(out[0] == value, "round %u: copy recorded in the list ran (%#x, want %#x)", round, out[0], value);
  }

  // 4. The interpolation texture
  Resource tex = {};
  QueryTexture qt = {{kSwapQueryTexture, nullptr}, &tex};
  ID3D12Resource *bb = nullptr;
  HR(sc->GetBuffer(0, __uuidof(ID3D12Resource), (void **)&bb));
  const D3D12_RESOURCE_DESC bd = desc_of(bb);
  CHECK(query(&swapctx, &qt.header) == 0 && tex.resource && tex.description.width == bd.Width && tex.description.height == bd.Height,
        "interpolation texture %p, %ux%u (back buffer %llux%u)", tex.resource, tex.description.width, tex.description.height,
        (unsigned long long)bd.Width, bd.Height);
  if (tex.resource) {
    void *list = nullptr;
    QueryCmdList q = {{kSwapQueryCmdList, nullptr}, &list};
    HR(query(&swapctx, &q.header) == 0 ? S_OK : E_FAIL);
    auto *gl = static_cast<ID3D12GraphicsCommandList *>(list);
    auto *it = static_cast<ID3D12Resource *>(tex.resource);
    D3D12_RESOURCE_BARRIER b[2] = {transition(bb, D3D12_RESOURCE_STATE_PRESENT, D3D12_RESOURCE_STATE_COPY_SOURCE),
                                   transition(it, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_DEST)};
    gl->ResourceBarrier(2, b);
    D3D12_TEXTURE_COPY_LOCATION dl = {it, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}}, sl = {bb, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}};
    gl->CopyTextureRegion(&dl, 0, 0, 0, &sl, nullptr);
    for (auto &x : b) std::swap(x.Transition.StateBefore, x.Transition.StateAfter);
    gl->ResourceBarrier(2, b);
    DispatchFg d = {};
    d.header.type = kDispatchFg;
    d.commandList = list;
    CHECK(dispatch(&swapctx, &d.header) == 0, "copy from the back buffer into the interpolation texture dispatched");
    HR(queue->Signal(fence, ++fv));
    if (fence->GetCompletedValue() < fv) fence->SetEventOnCompletion(fv, nullptr);
    Resource again = {};
    QueryTexture qt2 = {{kSwapQueryTexture, nullptr}, &again};
    CHECK(query(&swapctx, &qt2.header) == 0 && again.resource == tex.resource, "the same interpolation texture the next time");
  }
  bb->Release();

  CHECK(destroy(&swapctx, nullptr) == 0, "swap chain context destroyed");

  // 5. Auto-reactive mask generation (kDispatchReactiveMask, 0x10006): |0.7 - 0.2| * 1.0 = 0.5 written to UAV.
  {
    struct Dims { uint32_t w, h; };
    struct CreateUpscale { Header header; uint32_t flags; Dims maxRender, maxUpscale; void *fpMessage; };
    struct DispatchReactive {
      Header header;
      void *commandList;
      Resource opaque, preUpscale, outReactive;
      Dims renderSize;
      float scale, cutoff, binaryVal;
      uint32_t flags;
    };
    CreateUpscale cu = {{0x10000, nullptr}, 0, {16, 16}, {16, 16}, nullptr};
    void *upctx = nullptr;
    CHECK(create(&upctx, &cu.header, nullptr) == 0 && upctx, "upscale context created for reactive mask");
    D3D12_HEAP_PROPERTIES def = {D3D12_HEAP_TYPE_DEFAULT};
    auto mktex = [&](DXGI_FORMAT fmt, D3D12_RESOURCE_FLAGS fl, D3D12_RESOURCE_STATES st) -> ID3D12Resource * {
      D3D12_RESOURCE_DESC td = {D3D12_RESOURCE_DIMENSION_TEXTURE2D, 0, 16, 16, 1, 1, fmt, {1, 0}, D3D12_TEXTURE_LAYOUT_UNKNOWN, fl};
      ID3D12Resource *r = nullptr;
      dev->CreateCommittedResource(&def, D3D12_HEAP_FLAG_NONE, &td, st, nullptr, __uuidof(ID3D12Resource), (void **)&r);
      return r;
    };
    ID3D12Resource *t_op = mktex(DXGI_FORMAT_R32G32B32A32_FLOAT, D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET, D3D12_RESOURCE_STATE_RENDER_TARGET);
    ID3D12Resource *t_pr = mktex(DXGI_FORMAT_R32G32B32A32_FLOAT, D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET, D3D12_RESOURCE_STATE_RENDER_TARGET);
    ID3D12Resource *t_rm = mktex(DXGI_FORMAT_R32_FLOAT, D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_UNORDERED_ACCESS);
    D3D12_DESCRIPTOR_HEAP_DESC rhd = {D3D12_DESCRIPTOR_HEAP_TYPE_RTV, 2};
    ID3D12DescriptorHeap *rh = nullptr;
    HR(dev->CreateDescriptorHeap(&rhd, __uuidof(ID3D12DescriptorHeap), (void **)&rh));
    D3D12_CPU_DESCRIPTOR_HANDLE r0 = cpu_start(rh), r1 = r0;
    r1.ptr += dev->GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_RTV);
    dev->CreateRenderTargetView(t_op, nullptr, r0);
    dev->CreateRenderTargetView(t_pr, nullptr, r1);
    ID3D12CommandAllocator *ca = nullptr;
    ID3D12GraphicsCommandList *cl = nullptr;
    HR(dev->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_DIRECT, __uuidof(ID3D12CommandAllocator), (void **)&ca));
    HR(dev->CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_DIRECT, ca, nullptr, __uuidof(ID3D12GraphicsCommandList), (void **)&cl));
    const float c0[4] = {0.2f, 0.2f, 0.2f, 1.0f}, c1[4] = {0.7f, 0.2f, 0.2f, 1.0f};
    cl->ClearRenderTargetView(r0, c0, 0, nullptr);
    cl->ClearRenderTargetView(r1, c1, 0, nullptr);
    DispatchReactive dr = {};
    dr.header.type = 0x10006;
    dr.commandList = cl;
    dr.opaque.resource = t_op;
    dr.preUpscale.resource = t_pr;
    dr.outReactive.resource = t_rm;
    dr.renderSize = {16, 16};
    dr.scale = 1.0f;
    dr.flags = 8u; // USE_COMPONENTS_MAX
    CHECK(dispatch(&upctx, &dr.header) == 0, "kDispatchReactiveMask dispatched");
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT rfp = {};
    UINT64 rtot = 0;
    D3D12_RESOURCE_DESC rmd = desc_of(t_rm);
    dev->GetCopyableFootprints(&rmd, 0, 1, 0, &rfp, nullptr, nullptr, &rtot);
    ID3D12Resource *rrb = make_buffer(dev, D3D12_HEAP_TYPE_READBACK, rtot, D3D12_RESOURCE_STATE_COPY_DEST);
    D3D12_RESOURCE_BARRIER rb_bar = transition(t_rm, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE);
    cl->ResourceBarrier(1, &rb_bar);
    D3D12_TEXTURE_COPY_LOCATION dloc = {rrb, D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, {}}, sloc = {t_rm, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, {}};
    dloc.PlacedFootprint = rfp;
    cl->CopyTextureRegion(&dloc, 0, 0, 0, &sloc, nullptr);
    cl->Close();
    ID3D12CommandList *cls[] = {cl};
    queue->ExecuteCommandLists(1, cls);
    HR(queue->Signal(fence, ++fv));
    if (fence->GetCompletedValue() < fv) fence->SetEventOnCompletion(fv, nullptr);
    float *rmap = nullptr;
    HR(rrb->Map(0, nullptr, (void **)&rmap));
    float rv = rmap[0];
    rrb->Unmap(0, nullptr);
    CHECK(rv > 0.48f && rv < 0.52f, "reactive mask output %.3f (expected 0.50)", rv);
    destroy(&upctx, nullptr);
    rrb->Release(); cl->Release(); ca->Release(); rh->Release(); t_rm->Release(); t_pr->Release(); t_op->Release();
  }
  sc->Release();
  src->Release();
  dst->Release();
  fence->Release();
  queue->Release();
  dev->Release();
  factory->Release();
  DestroyWindow(hwnd);
  return finish("m4_ffx_fg");
}
