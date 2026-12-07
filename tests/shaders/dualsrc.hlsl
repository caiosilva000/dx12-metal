// M4 dual-source blending:
// - ps_main writes only SV_Target0 (Cyberpunk 2077 mirror glass: src + dst * SRC1_COLOR); missing
//   source 1 must fall back to 1 and leave the destination visible.
// - ps1_main writes SV_Target0 and SV_Target1 (Cyberpunk 2077 wetness/decal masks) so MSC emits
//   [[color(0), index(1)]] for hardware dual-source blending.
float4 vs_main(float2 pos : POSITION) : SV_Position { return float4(pos, 0, 1); }
float4 ps_main() : SV_Target0 { return float4(0.25, 0.25, 0.25, 0.5); }

struct DualOut {
  float4 c0 : SV_Target0;
  float4 c1 : SV_Target1;
};

DualOut ps1_main() {
  DualOut o;
  o.c0 = float4(0.25, 0.80, 0.75, 0.20);
  o.c1 = float4(0.00, 0.50, 1.00, 0.40);
  return o;
}
