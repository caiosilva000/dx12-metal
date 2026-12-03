// M4 logic ops: the pixel shader writes a flat uint that the blend unit XORs into an R8_UINT
// target (Cyberpunk 2077 builds a parity mask this way). Metal has no logic ops; the back end
// reads the target through framebuffer fetch and does the XOR in the shader.
struct VSIn {
  float2 pos : POSITION;
  uint value : TEXCOORD0;
};
struct VSOut {
  float4 pos : SV_Position;
  nointerpolation uint value : TEXCOORD0;
};
VSOut vs_main(VSIn i) {
  VSOut o;
  o.pos = float4(i.pos, 0, 1);
  o.value = i.value;
  return o;
}
uint ps_main(VSOut i) : SV_Target0 { return i.value; }
