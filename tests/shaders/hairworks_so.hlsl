// M4 HairWorks test part 3: VS-only Stream Output (guide-hair skinning style).
cbuffer C : register(b0) { float3 scale; float bias; };

struct VSIn {
  float3 pos : POSITION;
  float3 tan : TANGENT;
};
struct VSOut {
  float3 pos : POSITION;
  float3 tan : TANGENT;
};

VSOut vs_main(VSIn i) {
  VSOut o;
  o.pos = i.pos * scale + bias;
  o.tan = i.tan * 2.0;
  return o;
}

// Passthrough point GS (FXC ConstructGSWithSO / D3D11 CreateGeometryShaderWithStreamOutput pattern).
[maxvertexcount(1)]
void gs_main(point VSOut inp[1], inout PointStream<VSOut> s) {
  s.Append(inp[0]);
}
