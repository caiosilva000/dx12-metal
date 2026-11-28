// LightingKernels.metal — the two replacement passes of the experimental lighting override.
//
// bitmask_shadow: 8 rays in a small cone around the light direction, each marched 6 voxel steps
//   through the max-mipped occupancy texture; ray k sets bit k when it hits. Visibility =
//   1 - popcount(mask) / 8: a penumbra from one instruction, no blur or denoiser pass. Step k reads
//   mip 1.5*log2(k), whose cells (max of their children) cover the gap between the sparse steps.
//   (A static 1024^2 height map would be cheaper still, but a translation layer has no source for
//   one; the voxel grid it builds itself is used instead.)
// voxel_cone_gi: 1) 4 screen-space steps along the reflection direction against the depth buffer,
//   reusing last frame's colour on a hit; 2) otherwise 4 cones (one along the normal, three
//   tilted) of 4 taps each in the mipmapped grid, the mip growing with the cone's width.
//   Output RGBA16Float: rgb = indirect diffuse + specular, a = ambient occlusion.
#include <metal_stdlib>
using namespace metal;

constant float kGridF = 64.0f;

struct LightParams {
  float4x4 clip_to_world;
  float4x4 world_to_prev_clip;  // reprojection into last frame
  packed_float3 grid_origin;
  float    voxel_size;
  packed_float3 light_dir;           // towards the light, normalised
  float    light_cone;          // penumbra cone half-angle (radians)
  packed_float3 camera_pos;
  uint     reversed_z;
  uint2    screen;
  uint2    pad;
};

static inline float3 world_from_depth(constant LightParams &p, uint2 px, float d) {
  const float2 uv = (float2(px) + 0.5f) / float2(p.screen);
  const float4 w = p.clip_to_world * float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, d, 1.0f);
  return w.xyz / w.w;
}

static inline bool is_sky(constant LightParams &p, float d) { return p.reversed_z ? d <= 0.0f : d >= 1.0f; }

// UE GBufferA stores the world normal as rgb * 0.5 + 0.5.
static inline float3 decode_normal(half4 g) { return normalize(float3(g.rgb) * 2.0f - 1.0f); }

kernel void bitmask_shadow(constant LightParams &p [[buffer(0)]],
                           depth2d<float, access::read> depth [[texture(0)]],
                           texture2d<half, access::read> gbuf_a [[texture(1)]],
                           texture3d<half, access::sample> occ [[texture(5)]],    // max-mipped occupancy
                           texture2d<half, access::write> out_shadow [[texture(3)]],
                           sampler lin [[sampler(0)]],
                           uint2 px [[thread_position_in_grid]]) {
  if (px.x >= p.screen.x || px.y >= p.screen.y) return;
  const float d = depth.read(px);
  if (is_sky(p, d)) { out_shadow.write(half4(1.0h), px); return; }
  const float3 n = decode_normal(gbuf_a.read(px));
  const float3 start = world_from_depth(p, px, d) + n * (p.voxel_size * 1.5f); // leave the own voxel
  // Two axes perpendicular to the light for the cone.
  const float3 t = normalize(cross(p.light_dir, abs(p.light_dir.y) < 0.99f ? float3(0, 1, 0) : float3(1, 0, 0)));
  const float3 b = cross(p.light_dir, t);
  const float spread = tan(p.light_cone);
  const float inv_extent = 1.0f / (kGridF * p.voxel_size);
  uint mask = 0;
#pragma unroll
  for (uint k = 0; k < 8; k++) {
    const float ang = float(k) * (M_PI_F * 0.25f);
    const float3 dir = normalize(p.light_dir + (t * cos(ang) + b * sin(ang)) * spread);
    bool hit = false;
#pragma unroll
    for (uint s = 1; s <= 6; s++) {
      // Steps 1, 4, 9, .. 36 voxels. Surfaces are one-voxel shells (only what the camera saw is
      // injected): far steps read a coarser mip, whose cells (max of their children) cover the gap
      // between the sparse steps. The sample is lifted off the surface by one cell of that mip, or
      // the coarse cell holding the starting surface itself would shadow everything.
      const float mip = log2(float(s));
      const float3 q = start + dir * (p.voxel_size * float(s * s)) + n * (p.voxel_size * exp2(mip) * 1.5f) - p.grid_origin;
      const half o = occ.sample(lin, q * inv_extent, level(mip)).r;
      hit = hit || o > 0.25h;
    }
    mask |= hit ? (1u << k) : 0u;
  }
  out_shadow.write(half4(1.0h - half(popcount(mask)) * 0.125h), px);
}

kernel void voxel_cone_gi(constant LightParams &p [[buffer(0)]],
                          depth2d<float, access::read> depth [[texture(0)]],
                          texture2d<half, access::read> gbuf_a [[texture(1)]],
                          texture3d<half, access::sample> vox [[texture(2)]],
                          texture2d<half, access::sample> prev_color [[texture(3)]],
                          texture2d<half, access::write> out_light [[texture(4)]],
                          sampler lin [[sampler(0)]],
                          uint2 px [[thread_position_in_grid]]) {
  if (px.x >= p.screen.x || px.y >= p.screen.y) return;
  const float d = depth.read(px);
  if (is_sky(p, d)) { out_light.write(half4(0.0h, 0.0h, 0.0h, 1.0h), px); return; }
  const float3 pos = world_from_depth(p, px, d);
  const float3 n = decode_normal(gbuf_a.read(px));
  const float3 v = normalize(p.camera_pos - pos);
  const float3 r = reflect(-v, n);
  const float inv_extent = 1.0f / (kGridF * p.voxel_size);

  // 1) Screen space: 4 steps along r, compared with the depth buffer in last frame's view.
  half3 spec = 0.0h;
  bool spec_hit = false;
#pragma unroll
  for (uint s = 1; s <= 4; s++) {
    const float3 q = pos + r * (p.voxel_size * float(s) * 2.0f);
    const float4 c = p.world_to_prev_clip * float4(q, 1.0f);
    const float2 uv = float2(c.x / c.w * 0.5f + 0.5f, 0.5f - c.y / c.w * 0.5f);
    if (spec_hit || any(uv < 0.0f) || any(uv > 1.0f)) continue;
    const uint2 spx = uint2(uv * float2(p.screen));
    const float scene = depth.read(min(spx, p.screen - 1));
    const float qd = c.z / c.w;
    const bool behind = p.reversed_z ? qd < scene : qd > scene;
    if (behind) { spec = prev_color.sample(lin, uv, level(0.0f)).rgb; spec_hit = true; }
  }

  // 2) Voxel cones: diffuse from 4 cones, specular fallback from one narrow cone along r.
  const float3 t = normalize(cross(n, abs(n.y) < 0.99f ? float3(0, 1, 0) : float3(1, 0, 0)));
  const float3 b = cross(n, t);
  const float3 dirs[4] = {n, normalize(n + t), normalize(n - 0.5f * t + 0.866f * b), normalize(n - 0.5f * t - 0.866f * b)};
  half3 diffuse = 0.0h;
  half occlusion = 0.0h;
#pragma unroll
  for (uint c = 0; c < 4; c++) {
    half4 acc = 0.0h;
#pragma unroll
    for (uint s = 1; s <= 4; s++) {
      const float dist = p.voxel_size * float(1u << s);           // 2, 4, 8, 16 voxels
      const float mip = float(s) - 1.0f;                           // cone width doubles per step
      const half4 smp = vox.sample(lin, (pos + dirs[c] * dist - p.grid_origin) * inv_extent, level(mip));
      acc.rgb += (1.0h - acc.a) * smp.rgb * smp.a;
      acc.a += (1.0h - acc.a) * smp.a;
    }
    diffuse += acc.rgb * (c == 0 ? 0.4h : 0.2h);
    occlusion += acc.a * 0.25h;
  }
  if (!spec_hit) {
    half4 acc = 0.0h;
#pragma unroll
    for (uint s = 1; s <= 4; s++) {
      const half4 smp = vox.sample(lin, (pos + r * (p.voxel_size * float(1u << s)) - p.grid_origin) * inv_extent,
                                   level(float(s) * 0.5f));
      acc.rgb += (1.0h - acc.a) * smp.rgb * smp.a;
      acc.a += (1.0h - acc.a) * smp.a;
    }
    spec = acc.rgb;
  }
  out_light.write(half4(diffuse + spec * 0.25h, 1.0h - occlusion), px);
}
