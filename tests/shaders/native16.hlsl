// M4 native 16-bit shader ops (SM 6.2, -enable-16bit-types): half and uint16_t arithmetic and
// conversions in a compute shader, results written as 32-bit values for the CPU to check.
RWStructuredBuffer<uint> O : register(u0);
[numthreads(64, 1, 1)]
void cs_main(uint id : SV_DispatchThreadID) {
  half a = (half)(id & 15) * (half)0.5;          // 0, 0.5, ... 7.5: exact in half
  half b = a * (half)2.0 + (half)1.0;            // 1 .. 16
  half4 v = half4(a, b, (half)1, (half)2);
  half d = dot(v, half4(1, 1, 1, 1));           // a + b + 3
  uint16_t u = (uint16_t)id * (uint16_t)3 + (uint16_t)7; // wraps at 65536 like uint16
  O[id * 2 + 0] = (uint)(d * (half)2.0);         // 2 * (3a + 4) = 6a + 8
  O[id * 2 + 1] = (uint)u;
}
