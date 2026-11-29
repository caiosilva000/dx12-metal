// Fence round trip under Wine (x86-64): ExecuteCommandLists(one tiny list) + Signal, then the CPU
// waits as games do: SetEventOnCompletion + WaitForSingleObject, SetEventOnCompletion(null), or a
// GetCompletedValue spin. Prints microseconds per round trip. Not in the test suite.
//   build: see x64.mk (target bench-fence)
#include <windows.h>
#include <directx/d3d12.h>
#include <dxguids/dxguids.h>
#include <cstdio>

int main() {
  ID3D12Device *dev = nullptr;
  if (FAILED(D3D12CreateDevice(nullptr, D3D_FEATURE_LEVEL_12_0, __uuidof(ID3D12Device), (void **)&dev))) { printf("no device\n"); return 1; }
  D3D12_COMMAND_QUEUE_DESC qd = {D3D12_COMMAND_LIST_TYPE_DIRECT};
  ID3D12CommandQueue *q = nullptr;
  dev->CreateCommandQueue(&qd, __uuidof(ID3D12CommandQueue), (void **)&q);
  ID3D12CommandAllocator *al = nullptr;
  dev->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_DIRECT, __uuidof(ID3D12CommandAllocator), (void **)&al);
  ID3D12GraphicsCommandList *l = nullptr;
  dev->CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_DIRECT, al, nullptr, __uuidof(ID3D12GraphicsCommandList), (void **)&l);
  l->Close();
  ID3D12Fence *f = nullptr;
  dev->CreateFence(0, D3D12_FENCE_FLAG_NONE, __uuidof(ID3D12Fence), (void **)&f);
  HANDLE ev = CreateEventW(nullptr, FALSE, FALSE, nullptr);
  UINT64 v = 0;
  LARGE_INTEGER fr; QueryPerformanceFrequency(&fr);
  const char *names[] = {"event + WaitForSingleObject", "SetEventOnCompletion(null)", "GetCompletedValue spin"};
  for (int mode = 0; mode < 3; mode++) {
    double tot = 0, worst = 0; const int n = 300;
    for (int i = 0; i < n + 20; i++) {
      LARGE_INTEGER t0, t1;
      QueryPerformanceCounter(&t0);
      ID3D12CommandList *ls[] = {l};
      q->ExecuteCommandLists(1, ls);
      q->Signal(f, ++v);
      if (mode == 0) { f->SetEventOnCompletion(v, ev); WaitForSingleObject(ev, INFINITE); }
      else if (mode == 1) f->SetEventOnCompletion(v, nullptr);
      else while (f->GetCompletedValue() < v) {}
      QueryPerformanceCounter(&t1);
      double us = (t1.QuadPart - t0.QuadPart) * 1e6 / fr.QuadPart;
      if (i >= 20) { tot += us; if (us > worst) worst = us; }
      Sleep(1);
    }
    printf("%-30s %6.0f us average, %6.0f us worst\n", names[mode], tot / n, worst);
  }
  return 0;
}
