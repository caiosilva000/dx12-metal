// 6-face cubemap projection GS test (UE4 OnePassPointShadowProjection pattern):
// Exercises BOTH:
//  - VS with its own CB0 (VISIBILITY_VERTEX) + existing SV_InstanceID (rewritten via udiv 6)
//  - GS with separate CB0 (VISIBILITY_GEOMETRY) holding 6 projection matrices at regs 29..52,
//    per-face frustum culling, AND copying world_pos.xyz (TEXCOORD6) into shadow_pos (TEXCOORD7)
//    while ignoring VS's TEXCOORD7 and TEXCOORD8 outputs!
cbuffer VsCB : register(b0) {
  float4 tint_scale;
};

cbuffer GsCB : register(b0) {
  float4 gs_pad[29];
  float4 face_rows[24]; // 6 faces x 4 rows (registers 29..52)
};

struct VSIn {
  float3 pos : POSITION;
  float4 col : COLOR0;
  float4 inst_off : TEXCOORD1;
  uint iid : SV_InstanceID;
};

struct VSOut {
  float4 col : TEXCOORD0;
  float3 shadow_pos : TEXCOORD7; // unused by GS (GS copies world_pos.xyz instead!)
  float4 world_pos : TEXCOORD6;
  float3 unused_n : TEXCOORD8;
};

struct GSOut {
  float4 col : TEXCOORD0;
  float3 shadow_pos : TEXCOORD7;
  float4 pos : SV_Position;
  nointerpolation uint slice : SV_RenderTargetArrayIndex;
};

VSOut vs_main(VSIn i) {
  VSOut o;
  // Instance 0 -> b unchanged (0.5); instance 1 -> b += 0.25 (0.75) to verify udiv 6 preserves SV_InstanceID.
  o.col = i.col * tint_scale + float4(0.0f, 0.0f, (float)i.iid * 0.25f, 0.0f);
  o.shadow_pos = float3(-999.0f, -999.0f, -999.0f);
  o.world_pos = float4(i.pos + i.inst_off.xyz, 1.0f);
  o.unused_n = i.pos * 0.5f;
  return o;
}

float4 project_face(float4 wp, uint f) {
  uint b = f * 4u;
  return wp.x * face_rows[b + 0u] + wp.y * face_rows[b + 1u] +
         wp.z * face_rows[b + 2u] + wp.w * face_rows[b + 3u];
}

[maxvertexcount(18)]
void gs_main(triangle VSOut v[3], inout TriangleStream<GSOut> s) {
  [unroll]
  for (uint f = 0u; f < 6u; f++) {
    float4 p0 = project_face(v[0].world_pos, f);
    float4 p1 = project_face(v[1].world_pos, f);
    float4 p2 = project_face(v[2].world_pos, f);
    bool out_l = (p0.x < -p0.w) && (p1.x < -p1.w) && (p2.x < -p2.w);
    bool out_r = (p0.x >  p0.w) && (p1.x >  p1.w) && (p2.x >  p2.w);
    bool out_b = (p0.y < -p0.w) && (p1.y < -p1.w) && (p2.y < -p2.w);
    bool out_t = (p0.y >  p0.w) && (p1.y >  p1.w) && (p2.y >  p2.w);
    bool out_n = (p0.z < -p0.w) && (p1.z < -p1.w) && (p2.z < -p2.w);
    bool out_f = (p0.z >  p0.w) && (p1.z >  p1.w) && (p2.z >  p2.w);
    if (!(out_l || out_r || out_b || out_t || out_n || out_f)) {
      GSOut o;
      o.slice = f;
      o.col = v[0].col; o.shadow_pos = v[0].world_pos.xyz; o.pos = p0; s.Append(o);
      o.col = v[1].col; o.shadow_pos = v[1].world_pos.xyz; o.pos = p1; s.Append(o);
      o.col = v[2].col; o.shadow_pos = v[2].world_pos.xyz; o.pos = p2; s.Append(o);
      s.RestartStrip();
    }
  }
}

float4 ps_main(GSOut i) : SV_Target0 {
  // Verify pos_copies delivered world_pos.xyz (> 5.0) rather than VS's unused -999.0 TEXCOORD7.
  return i.col * (i.shadow_pos.z > 5.0f ? 1.0f : 0.0f);
}
