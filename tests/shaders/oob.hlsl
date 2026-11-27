// M3 robust buffer access: views cover elements 0-3 of buffers that hold more data; reads past
// the view must return 0 and writes past it must be dropped (D3D12 rules).
Buffer<uint> tb : register(t0);
ByteAddressBuffer rb : register(t1);
StructuredBuffer<uint> sb : register(t2);
RWBuffer<uint> utb : register(u0);
RWStructuredBuffer<uint> o : register(u1);

[numthreads(1, 1, 1)]
void cs_main() {
  o[0] = tb[2];       // inside: 0x100 + 2
  o[1] = tb[10];      // outside: 0
  o[2] = rb.Load(40); // outside (view is 16 bytes): 0
  o[3] = sb[12];      // outside: 0
  utb[12] = 0xdead;   // outside: dropped
  utb[1] = 0xbeef;    // inside
}
