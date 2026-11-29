// M4 large bindless tables: an unbounded SRV range (bufs[]) indexed per thread, and SM 6.6
// ResourceDescriptorHeap with the same heap.
StructuredBuffer<uint> bufs[] : register(t0, space1);
RWStructuredBuffer<uint> outp : register(u0);
cbuffer P : register(b0) { uint count; uint heap_mode; };

[numthreads(64, 1, 1)]
void cs_main(uint i : SV_DispatchThreadID) {
  uint idx = (i * 7919u) % count;
  uint v;
  if (heap_mode != 0) {
    StructuredBuffer<uint> b = ResourceDescriptorHeap[NonUniformResourceIndex(idx + 1)]; // heap slot 0 is the UAV
    v = b[0];
  } else {
    v = bufs[NonUniformResourceIndex(idx)][0];
  }
  outp[i] = v;
}
