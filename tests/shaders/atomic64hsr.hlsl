// M4 Nanite HW raster HSR + ROV + compact layout test:
// - cs_main simulates a prior SW-raster pass writing nearer depths to a checkerboard of pixels.
// - vs_main/ps_main simulate opaque Nanite HW raster using SV_Position.z as the 64-bit depth word,
//   triggering both ROV (0 atomics) and synthetic memoryless Reversed-Z Depth32Float HSR.
RWTexture2D<uint64_t> V : register(u0);

uint hash32(uint x) {
  x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu; x ^= x >> 16;
  return x;
}

[numthreads(8, 8, 1)]
void cs_main(uint3 tid : SV_DispatchThreadID) {
  if (tid.x >= 64 || tid.y >= 32) return;
  if (((tid.x / 8) + (tid.y / 8)) & 1u) {
    // Nearer than any HW instance (0.75f > max HW z = 20/64 = 0.3125f): must survive HSR pass!
    uint64_t v = ((uint64_t)asuint(0.75f) << 32) | 0xBEEFu;
    InterlockedMax(V[tid.xy], v);
  }
}

struct VSOut { float4 pos : SV_Position; nointerpolation uint inst : INST; };

VSOut vs_main(uint id : SV_VertexID, uint inst : SV_InstanceID) {
  VSOut o;
  float2 uv = float2((id << 1) & 2, id & 2);
  uint level = hash32(inst * 0x9E3779B1u ^ 7u) % 20u; // 32 instances -> 20 levels (ties happen)
  o.pos = float4(uv * float2(2, -2) + float2(-1, 1), (float)(level + 1u) * 0.015625f, 1);
  o.inst = inst;
  return o;
}

void ps_main(VSOut i) {
  uint64_t v = ((uint64_t)asuint(i.pos.z) << 32) | (uint64_t)(i.inst + 1u);
  InterlockedMax(V[uint2(i.pos.xy)], v);
}
