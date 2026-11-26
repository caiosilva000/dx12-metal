// d3d12mtl — IDXGISwapChain4 for D3D12 command queues (Wine build only).
// SPDX-License-Identifier: LGPL-2.1-or-later
//
// dxgi.dll's CreateSwapChainForHwnd hands D3D12 queues to d3d12mtl_create_swapchain() here.
// Back buffers are committed render-target textures of the queue's device; Present makes one
// backend call that copies the current back buffer into the window's CAMetalLayer on the
// queue (src/backend/present.mm).
#include "../common/formats.hpp"
#include "../dxgi/dxgi_common.hpp"

#include <algorithm>

namespace d3d12mtl {

namespace {

class SwapChain final
    : public ComObject<DxgiObjectBase<Stub_IDXGISwapChain4<IDXGISwapChain4>>, IDXGISwapChain4, IDXGISwapChain3,
                       IDXGISwapChain2, IDXGISwapChain1, IDXGISwapChain, IDXGIDeviceSubObject, IDXGIObject> {
public:
  SwapChain(CommandQueue *queue, HWND hwnd, const DXGI_SWAP_CHAIN_DESC1 &desc)
      : queue_(queue), hwnd_(hwnd), desc_(desc) {
    queue_->AddRef();
  }

  ~SwapChain() {
    // D3D12 requires the application to have flushed its work; wait for ours on the queue.
    release_buffers();
    if (handle_) {
      d3dmtl_handle_arg a = {handle_};
      backend_call(D3DMTL_CALL_SWAPCHAIN_DESTROY, &a);
    }
    if (latency_event_) CloseHandle(latency_event_);
    queue_->Release();
  }

  HRESULT init() {
    fill_size();
    if (!layer_format(desc_.Format)) {
      D3D12MTL_ERR("swap chain format %u is not supported", desc_.Format);
      return DXGI_ERROR_INVALID_CALL;
    }
    if (desc_.BufferCount < 2 || desc_.BufferCount > DXGI_MAX_SWAP_CHAIN_BUFFERS) return DXGI_ERROR_INVALID_CALL;
    d3dmtl_swapchain_create a = {};
    a.device = queue_->device()->handle();
    a.hwnd = (uint64_t)(uintptr_t)hwnd_;
    a.width = desc_.Width;
    a.height = desc_.Height;
    a.layer_format = layer_format(desc_.Format);
    if (backend_call(D3DMTL_CALL_SWAPCHAIN_CREATE, &a) != D3DMTL_OK) {
      D3D12MTL_ERR("swap chain: %s", a.error);
      return DXGI_ERROR_UNSUPPORTED;
    }
    handle_ = a.swapchain;
    latency_event_ = CreateEventW(nullptr, FALSE, TRUE, nullptr);
    return make_buffers();
  }

  // IDXGIDeviceSubObject: a D3D12 swap chain's "device" is its command queue.
  HRESULT STDMETHODCALLTYPE GetDevice(REFIID riid, void **device) override { return queue_->QueryInterface(riid, device); }

  HRESULT STDMETHODCALLTYPE Present(UINT sync_interval, UINT flags) override {
    if (flags & DXGI_PRESENT_TEST) return S_OK;
    d3dmtl_swapchain_present a = {};
    a.swapchain = handle_;
    a.queue = queue_->handle();
    a.texture = buffers_[index_]->handle();
    a.sync_interval = sync_interval;
    if (backend_call(D3DMTL_CALL_SWAPCHAIN_PRESENT, &a) != D3DMTL_OK) return DXGI_ERROR_DEVICE_REMOVED;
    index_ = (index_ + 1) % desc_.BufferCount;
    present_count_++;
    if (latency_event_) SetEvent(latency_event_);
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE Present1(UINT sync, UINT flags, const DXGI_PRESENT_PARAMETERS *) override {
    return Present(sync, flags);
  }

  HRESULT STDMETHODCALLTYPE GetBuffer(UINT idx, REFIID riid, void **surface) override {
    if (!surface) return E_POINTER;
    *surface = nullptr;
    if (idx >= buffers_.size()) return DXGI_ERROR_INVALID_CALL;
    return buffers_[idx]->QueryInterface(riid, surface);
  }
  UINT STDMETHODCALLTYPE GetCurrentBackBufferIndex() override { return index_; }

  HRESULT STDMETHODCALLTYPE ResizeBuffers(UINT count, UINT width, UINT height, DXGI_FORMAT format, UINT flags) override {
    if (count) desc_.BufferCount = count;
    if (format != DXGI_FORMAT_UNKNOWN) {
      if (!layer_format(format)) return DXGI_ERROR_INVALID_CALL;
      desc_.Format = format;
    }
    desc_.Width = width;
    desc_.Height = height;
    desc_.Flags = flags;
    fill_size();
    release_buffers();
    d3dmtl_swapchain_resize a = {handle_, desc_.Width, desc_.Height, layer_format(desc_.Format), 0};
    if (backend_call(D3DMTL_CALL_SWAPCHAIN_RESIZE, &a) != D3DMTL_OK) return E_FAIL;
    index_ = 0;
    return make_buffers();
  }

  HRESULT STDMETHODCALLTYPE GetDesc(DXGI_SWAP_CHAIN_DESC *d) override {
    if (!d) return E_POINTER;
    memset(d, 0, sizeof(*d));
    d->BufferDesc.Width = desc_.Width;
    d->BufferDesc.Height = desc_.Height;
    d->BufferDesc.Format = desc_.Format;
    d->BufferDesc.RefreshRate = {60, 1};
    d->SampleDesc = desc_.SampleDesc;
    d->BufferUsage = desc_.BufferUsage;
    d->BufferCount = desc_.BufferCount;
    d->OutputWindow = hwnd_;
    d->Windowed = TRUE;
    d->SwapEffect = desc_.SwapEffect;
    d->Flags = desc_.Flags;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE GetDesc1(DXGI_SWAP_CHAIN_DESC1 *d) override {
    if (!d) return E_POINTER;
    *d = desc_;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE GetFullscreenDesc(DXGI_SWAP_CHAIN_FULLSCREEN_DESC *d) override {
    if (!d) return E_POINTER;
    memset(d, 0, sizeof(*d));
    d->RefreshRate = {60, 1};
    d->Windowed = TRUE;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE GetHwnd(HWND *h) override {
    if (!h) return E_POINTER;
    *h = hwnd_;
    return S_OK;
  }
  // Exclusive fullscreen is not a thing on macOS; games run borderless in their window.
  HRESULT STDMETHODCALLTYPE SetFullscreenState(WINBOOL fullscreen, IDXGIOutput *) override { return S_OK; }
  HRESULT STDMETHODCALLTYPE GetFullscreenState(WINBOOL *fullscreen, IDXGIOutput **target) override {
    if (fullscreen) *fullscreen = FALSE;
    if (target) *target = nullptr;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE GetContainingOutput(IDXGIOutput **output) override {
    if (output) *output = nullptr;
    return DXGI_ERROR_UNSUPPORTED; // outputs (monitors) come with IDXGIOutput support
  }
  HRESULT STDMETHODCALLTYPE GetFrameStatistics(DXGI_FRAME_STATISTICS *) override { return DXGI_ERROR_FRAME_STATISTICS_DISJOINT; }
  HRESULT STDMETHODCALLTYPE GetLastPresentCount(UINT *n) override {
    if (!n) return E_POINTER;
    *n = present_count_;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE SetMaximumFrameLatency(UINT n) override { max_latency_ = n; return S_OK; }
  HRESULT STDMETHODCALLTYPE GetMaximumFrameLatency(UINT *n) override {
    if (!n) return E_POINTER;
    *n = max_latency_;
    return S_OK;
  }
  // Signalled after every Present. CAMetalLayer's nextDrawable already limits frames in flight.
  HANDLE STDMETHODCALLTYPE GetFrameLatencyWaitableObject() override {
    HANDLE h = nullptr;
    if (latency_event_) DuplicateHandle(GetCurrentProcess(), latency_event_, GetCurrentProcess(), &h, 0, FALSE, DUPLICATE_SAME_ACCESS);
    return h;
  }
  HRESULT STDMETHODCALLTYPE CheckColorSpaceSupport(DXGI_COLOR_SPACE_TYPE cs, UINT *support) override {
    if (!support) return E_POINTER;
    *support = cs == DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709 ? DXGI_SWAP_CHAIN_COLOR_SPACE_SUPPORT_FLAG_PRESENT : 0;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE SetColorSpace1(DXGI_COLOR_SPACE_TYPE cs) override {
    return cs == DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709 ? S_OK : E_INVALIDARG;
  }
  HRESULT STDMETHODCALLTYPE SetHDRMetaData(DXGI_HDR_METADATA_TYPE, UINT, void *) override { return S_OK; }

private:
  void fill_size() {
    if (desc_.Width && desc_.Height) return;
    RECT r = {};
    GetClientRect(hwnd_, &r);
    if (!desc_.Width) desc_.Width = std::max<LONG>(1, r.right - r.left);
    if (!desc_.Height) desc_.Height = std::max<LONG>(1, r.bottom - r.top);
  }

  HRESULT make_buffers() {
    D3D12_HEAP_PROPERTIES heap = {D3D12_HEAP_TYPE_DEFAULT};
    D3D12_RESOURCE_DESC rd = {};
    rd.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    rd.Width = desc_.Width;
    rd.Height = desc_.Height;
    rd.DepthOrArraySize = 1;
    rd.MipLevels = 1;
    rd.Format = desc_.Format;
    rd.SampleDesc.Count = 1;
    rd.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;
    for (UINT i = 0; i < desc_.BufferCount; i++) {
      Resource *r = nullptr;
      HRESULT hr = create_object<Resource>(__uuidof(ID3D12Resource), (void **)&r, queue_->device(), heap,
                                           D3D12_HEAP_FLAG_NONE, rd);
      if (FAILED(hr)) return hr;
      buffers_.push_back(r);
    }
    return S_OK;
  }

  void release_buffers() {
    if (!buffers_.empty()) {
      // The GPU may still read the last presented buffer: drain the queue first.
      ID3D12Fence *fence = nullptr;
      if (SUCCEEDED(queue_->device()->CreateFence(0, D3D12_FENCE_FLAG_NONE, __uuidof(ID3D12Fence), (void **)&fence))) {
        queue_->Signal(fence, 1);
        fence->SetEventOnCompletion(1, nullptr);
        fence->Release();
      }
    }
    for (Resource *r : buffers_) r->Release();
    buffers_.clear();
  }

  CommandQueue *queue_;
  HWND hwnd_;
  DXGI_SWAP_CHAIN_DESC1 desc_;
  d3dmtl_handle handle_ = 0;
  std::vector<Resource *> buffers_;
  UINT index_ = 0;
  UINT present_count_ = 0;
  UINT max_latency_ = 3;
  HANDLE latency_event_ = nullptr;
};

} // namespace
} // namespace d3d12mtl

using namespace d3d12mtl;

extern "C" HRESULT WINAPI d3d12mtl_create_swapchain(IUnknown *queue, IDXGIFactory *factory, HWND hwnd,
                                                    const DXGI_SWAP_CHAIN_DESC1 *desc, IDXGISwapChain1 **out) {
  if (!out || !desc || !queue) return DXGI_ERROR_INVALID_CALL;
  *out = nullptr;
  CommandQueue *q = nullptr;
  if (FAILED(queue->QueryInterface(kCommandQueueIID, (void **)&q))) {
    D3D12MTL_ERR("CreateSwapChain: the device is not a d3d12mtl command queue");
    return DXGI_ERROR_UNSUPPORTED;
  }
  auto *sc = new SwapChain(q, hwnd, *desc);
  q->Release();
  HRESULT hr = sc->init();
  if (FAILED(hr)) { sc->Release(); return hr; }
  sc->set_parent(factory);
  *out = sc;
  return S_OK;
}

extern "C" HRESULT WINAPI d3d12mtl_adapter_info(d3dmtl_device_create *out) {
  if (!out) return E_POINTER;
  memset(out, 0, sizeof(*out));
  out->abi_version = D3DMTL_ABI_VERSION;
  return backend_call(D3DMTL_CALL_ADAPTER_INFO, out) == D3DMTL_OK ? S_OK : E_FAIL;
}
