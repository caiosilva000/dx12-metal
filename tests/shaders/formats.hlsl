// M3 formats test: typed buffer views (Buffer<T> / RWBuffer<T>).
Buffer<uint> src : register(t0);
RWBuffer<float4> dst : register(u0);

[numthreads(64, 1, 1)]
void cs_main(uint i : SV_DispatchThreadID) {
  uint v = src[i];
  dst[i] = float4(v, v * 2, 0, 1);
}
