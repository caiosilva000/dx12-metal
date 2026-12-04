// M4 query resolves (ResolveQueryData): occlusion results are 1 (visible) and timestamps increase,
//  1. resolved straight into a readback buffer (written by the CPU at replay, D3D12MTL_FILL_CPU),
//  2. resolved into a GPU buffer and copied to readback (written by the GPU).
#include "test_common.hpp"

int main() {
  Gpu g;
  HR(g.init());
  D3D12_QUERY_HEAP_DESC qd = {D3D12_QUERY_HEAP_TYPE_OCCLUSION, 8, 0};
  ID3D12QueryHeap *occ = nullptr, *ts = nullptr;
  HR(g.dev->CreateQueryHeap(&qd, __uuidof(ID3D12QueryHeap), (void **)&occ));
  qd.Type = D3D12_QUERY_HEAP_TYPE_TIMESTAMP;
  HR(g.dev->CreateQueryHeap(&qd, __uuidof(ID3D12QueryHeap), (void **)&ts));
  ID3D12Resource *rb = make_buffer(g.dev, D3D12_HEAP_TYPE_READBACK, 256, D3D12_RESOURCE_STATE_COPY_DEST);
  ID3D12Resource *gpu = make_buffer(g.dev, D3D12_HEAP_TYPE_DEFAULT, 256, D3D12_RESOURCE_STATE_COPY_DEST);
  g.begin();
  for (UINT i = 0; i < 4; i++) { g.list->BeginQuery(occ, D3D12_QUERY_TYPE_OCCLUSION, i); g.list->EndQuery(occ, D3D12_QUERY_TYPE_OCCLUSION, i); }
  for (UINT i = 0; i < 4; i++) g.list->EndQuery(ts, D3D12_QUERY_TYPE_TIMESTAMP, i);
  g.list->ResolveQueryData(occ, D3D12_QUERY_TYPE_OCCLUSION, 0, 4, rb, 0);
  g.list->ResolveQueryData(ts, D3D12_QUERY_TYPE_TIMESTAMP, 0, 4, rb, 32);
  g.list->ResolveQueryData(occ, D3D12_QUERY_TYPE_OCCLUSION, 0, 4, gpu, 0);
  g.list->ResolveQueryData(ts, D3D12_QUERY_TYPE_TIMESTAMP, 0, 4, gpu, 32);
  D3D12_RESOURCE_BARRIER b = transition(gpu, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_COPY_SOURCE);
  g.list->ResourceBarrier(1, &b);
  g.list->CopyBufferRegion(rb, 64, gpu, 0, 64);
  g.submit_and_wait();
  uint64_t *v = nullptr;
  HR(rb->Map(0, nullptr, (void **)&v));
  for (int part = 0; part < 2; part++) {
    const uint64_t *o = v + part * 8, *t = o + 4;
    bool occ_ok = true, ts_ok = true;
    for (int i = 0; i < 4; i++) occ_ok = occ_ok && o[i] == (1u << 24);
    for (int i = 1; i < 4; i++) ts_ok = ts_ok && t[i] > t[i - 1] && t[0] > 0;
    CHECK(occ_ok, "%s: occlusion results %llu %llu %llu %llu (1 = visible)", part ? "via a GPU buffer" : "into readback",
          (unsigned long long)o[0], (unsigned long long)o[1], (unsigned long long)o[2], (unsigned long long)o[3]);
    CHECK(ts_ok, "%s: timestamps increase (%llu .. %llu)", part ? "via a GPU buffer" : "into readback", (unsigned long long)t[0],
          (unsigned long long)t[3]);
  }
  rb->Unmap(0, nullptr);
  rb->Release(); gpu->Release(); occ->Release(); ts->Release();
  g.release();
  return finish("m4_queries");
}
