// M4 occlusion queries: quad 0 is a full-screen occluder at depth 0.5, quad 1 a small quad behind it (0.8, hidden
// with depth test LESS_EQUAL), quad 2 the same small quad in front (0.2, visible: 16x32 pixels of a 64x64 target).
cbuffer C : register(b0) { uint q; };
float4 vs_main(uint id : SV_VertexID) : SV_Position {
  const float2 quad[6] = {float2(0, 0), float2(0, 1), float2(1, 1), float2(0, 0), float2(1, 1), float2(1, 0)};
  const float2 p = quad[id];
  if (q == 0) return float4(p * 2 - 1, 0.5, 1);
  return float4(p * float2(0.5, 1) + float2(-0.5, -0.5), q == 1 ? 0.8 : 0.2, 1);
}
float4 ps_main() : SV_Target0 { return float4(0, 1, 0, 1); }
