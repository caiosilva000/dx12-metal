// M4 SV_CullDistance: Metal Shader Converter drops it ("Unsupported: culldistance"); the back end turns it into a clip
// distance. The left half (vertices 0-5) has cull distance -1 at every vertex and must vanish; the right half +1.
struct VSOut {
  float4 pos : SV_Position;
  float cull : SV_CullDistance0;
};
VSOut vs_main(uint id : SV_VertexID) {
  const float2 quad[6] = {float2(-1, -1), float2(-1, 1), float2(0, 1), float2(-1, -1), float2(0, 1), float2(0, -1)};
  VSOut o;
  o.pos = float4(quad[id % 6] + float2(id < 6 ? 0 : 1, 0), 0, 1);
  o.cull = id < 6 ? -1 : 1;
  return o;
}
float4 ps_main(VSOut i) : SV_Target0 { return float4(0, 1, 0, 1); }
