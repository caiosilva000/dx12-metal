// M4 dual-source blend factors with a pixel shader that writes only SV_Target0 (Cyberpunk 2077's
// mirror glass: src + dst * SRC1_COLOR). Missing source 1 must leave the destination visible.
float4 vs_main(float2 pos : POSITION) : SV_Position { return float4(pos, 0, 1); }
float4 ps_main() : SV_Target0 { return float4(0.25, 0.25, 0.25, 0.5); }
