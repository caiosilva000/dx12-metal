// M2 compute test. Root signature (built in tests/m2_compute.cpp):
//   0: 2 root constants at b0      1: table {SRV t0, UAV u0} in a shader-visible heap
//   2: root UAV u1 (GPU address)
cbuffer Params : register(b0) { uint mul; uint add; };
StructuredBuffer<uint> input : register(t0);
RWStructuredBuffer<uint> output : register(u0);
RWStructuredBuffer<uint> direct : register(u1);

[numthreads(64, 1, 1)]
void cs_main(uint id : SV_DispatchThreadID) {
  output[id] = input[id] * mul + add;
  direct[id] = id ^ 0x5a5au;
}
