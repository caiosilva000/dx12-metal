// M4 Nanite's virtual shadow map hardware rasteriser, in miniature: an attachment-less pass with a
// 512x512 viewport, instances drawn by ExecuteIndirect with a nonzero StartInstance, SV_ClipDistance, flat
// uint/int4 attributes, a perspective-interpolated (z, w) and a 32-bit InterlockedMax into slice 1
// of a RWTexture2DArray<uint> at a page-translated address. Instance i draws an 8x8 square at
// virtual (base_i + 8 * page_i); its pixels land in physical page i of a 64x64 array (8x8 pages).
// As UE's masked materials do: the triangles overhang the square (out-of-bounds lanes return), a
// quad-wide depth test on the pool decides early out, then an alpha test samples a mipmapped mask
// with implicit derivatives (mip 0: alpha (x + y) & 1; coarser mips 0.5, which would pass).
// As UE's stale cluster entries naming a view past InViews: instance 6 reads its scale past the
// structured buffer's view, which D3D12 returns as 0 (all its vertices at 0: nothing drawn).
RWTexture2DArray<uint> Pool : register(u0);
Texture2D<float4> Mask : register(t0);
StructuredBuffer<float4> Views : register(t1);
SamplerState S : register(s0);

struct VSOut {
  float2 zw : TEXCOORD0;
  noperspective float2 uv : TEXCOORD3;      // mask texel coordinates / 64
  nointerpolation uint4 meta : TEXCOORD1;   // .y = flags (slice in bits 23+), .z = physical page
  nointerpolation int4 rect : TEXCOORD2;    // xy = -virtual origin, zw = size
  float4 pos : SV_Position;
  float clip : SV_ClipDistance0;
};

float2 base_of(uint inst) { return float2(1001 + (inst % 4) * 3700, 901 + (inst / 4) * 3900); }

VSOut vs_main(uint vid : SV_VertexID, uint inst : SV_InstanceID) {
  VSOut o;
  // As UE's VSM hardware raster: two huge triangles (12,000 virtual pixels wide) drawn into a
  // 512x512 viewport that is a window on the virtual map, starting at the square's 128-pixel page.
  const float2 c[6] = {float2(0, 0), float2(1, 0), float2(0, 1), float2(1, 0), float2(1, 1), float2(0, 1)};
  float2 org = base_of(inst);
  float2 win = floor(org / 128) * 128;
  float2 p = org + 4 + (c[vid] - 0.5) * 12000;
  float w = 1.0 + 0.25 * vid;                        // vertices at different w: perspective matters
  // depth sloped across the huge triangles (+-0.18 over them), as a lit terrain's in a shadow map
  float depth = 0.05 + 0.03 * inst + 2e-5 * (p.x - org.x - 4) + 1e-5 * (p.y - org.y - 4);
  float2 ndc = (p - win) / 256.0 - 1.0;
  const float s = Views[inst == 6 ? 100 : 1].x; // 1, or 0 past the view (the buffer holds 1.0 there)
  o.pos = float4(ndc.x * w, -ndc.y * w, 0.5 * w, w) * s;
  // As UE's large world coordinates: a tile offset and the view's (+-1e5) cancel in precise adds,
  // then the fast-math rest adds to the sum. Reassociated, depth loses everything below 1e5's ulp.
  precise float tile = 1.0e5 + (float)inst, view_tile = -(1.0e5 + (float)(inst * 3u) / 3.0); // not foldable
  precise float lwc = tile + view_tile;
  o.zw = float2((lwc + depth) * w, w) * s;
  o.meta = uint4(0, 1u << 23, inst, 0);
  o.rect = int4(-(int2)(org - win), 8, 8);
  o.uv = (float2((inst % 8) * 8, (inst / 8) * 8) + p - org) / 64.0;
  o.clip = (inst == 5) ? (p.x - (org.x + 4)) * w : 1.0;  // instance 5: left half clipped (x w: clip space is linear)
  return o;
}

// The pixel shader reads no SV_ClipDistance (as UE's): the vertex stage's clip distance must still clip.
struct PSIn {
  float2 zw : TEXCOORD0;
  noperspective float2 uv : TEXCOORD3;
  nointerpolation uint4 meta : TEXCOORD1;
  nointerpolation int4 rect : TEXCOORD2;
  float4 pos : SV_Position;
};

void ps_main(PSIn i) {
  int2 v = (int2)i.pos.xy + i.rect.xy;
  if (any(v < 0) || any(v >= i.rect.zw)) return;
  uint page = i.meta.z;
  uint3 a = uint3((page % 8) * 8 + v.x, (page / 8) * 8 + v.y, i.meta.y >> 23);
  uint d = asuint(saturate(i.zw.x / i.zw.y));
  uint vis = Pool[a] < d;
  if ((vis | QuadReadAcrossX(vis) | QuadReadAcrossY(vis) | QuadReadAcrossDiagonal(vis)) == 0) return;
  if (Mask.SampleBias(S, i.uv, 0).a < 0.333) return;
  InterlockedMax(Pool[a], d);
}
