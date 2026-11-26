// M1 hello triangle. Compiled ahead of time to DXIL (vs_6_0 / ps_6_0) by DXC and embedded in
// the test, so the test needs no compiler at runtime.
//
// Root signature (built in the test with D3D12SerializeRootSignature):
//   param 0: 4 root constants at b0 — a colour multiplier
// Vertices come from SV_VertexID, so no vertex buffer or input layout is needed yet.

cbuffer Tint : register(b0) {
  float4 tint;
};

struct VSOut {
  float4 pos : SV_Position;
  float4 col : COLOR0;
};

VSOut vs_main(uint vid : SV_VertexID) {
  // One triangle that covers the whole viewport (3 vertices, clipped by the rasterizer).
  float2 uv = float2((vid << 1) & 2, vid & 2);
  VSOut o;
  o.pos = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1);
  o.col = float4(1, 1, 1, 1);
  return o;
}

float4 ps_main(VSOut i) : SV_Target0 {
  return i.col * tint;
}
