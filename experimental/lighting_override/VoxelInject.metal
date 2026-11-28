// VoxelInject.metal — updates the 64x64x64 voxel grid of the experimental lighting override from
// the G-buffer (scene depth + lit scene colour). Run every 4th frame (LightingHook decides).
//
// Storage: one 32-bit word per voxel in a device buffer (64^3 x 4 B = 1 MB), so that many pixels
// landing in one voxel merge with a single atomic_fetch_max and no race:
//   bits 24..31  frame stamp (low 8 bits of the inject index): newer injections win the max
//   bits 16..23  luminance (8 bit): brighter samples win inside one inject
//   bits  0..15  colour, RGB565 (0 = empty: an occupied voxel always stores a colour >= 1)
// A packed RGB565 grid without the stamp/luminance would be 512 KB but then needs non-atomic
// writes (races). `voxel_resolve` expands the words into an RGBA16Float 3D texture whose alpha is
// occupancy, plus an R8 occupancy texture; `voxel_downsample` builds their mips: averaged for the
// cone tracer (64^3..1^3 x 8 B ~ 2.3 MB), max for the shadow rays (~0.3 MB).
//
// Inject cost: a quarter of the pixels (every second pixel in x and y), each one depth read, one
// colour read, one matrix transform and one atomic: ~0.3 M threads at 1130x636.
#include <metal_stdlib>
using namespace metal;

constant uint kGrid = 64;

struct InjectParams {
  float4x4 clip_to_world;   // inverse view-projection (UE: ClipToTranslatedWorld, plus origin)
  packed_float3 grid_origin;     // world position of voxel (0,0,0)'s corner
  float    voxel_size;      // world units per voxel
  uint2    screen;          // G-buffer size in pixels
  uint     stamp;           // inject counter (only the low 8 bits are stored)
  uint     reversed_z;      // 1 for UE's reversed-Z depth
};

static inline uint pack565(half3 c) {
  c = saturate(c);
  uint r = uint(c.r * 31.0h + 0.5h), g = uint(c.g * 63.0h + 0.5h), b = uint(c.b * 31.0h + 0.5h);
  return max((r << 11) | (g << 5) | b, 1u);
}

static inline half3 unpack565(uint v) {
  return half3(half((v >> 11) & 31u) / 31.0h, half((v >> 5) & 63u) / 63.0h, half(v & 31u) / 31.0h);
}

// One thread per 2x2 pixel block (top-left pixel sampled).
kernel void voxel_inject(constant InjectParams &p        [[buffer(0)]],
                         device atomic_uint *grid         [[buffer(1)]],
                         depth2d<float, access::read> depth [[texture(0)]],
                         texture2d<half, access::read> color  [[texture(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
  const uint2 px = gid * 2;
  if (px.x >= p.screen.x || px.y >= p.screen.y) return;
  const float d = depth.read(px);
  // Sky / far plane: nothing to inject.
  if (p.reversed_z ? d <= 0.0f : d >= 1.0f) return;
  const float2 uv = (float2(px) + 0.5f) / float2(p.screen);
  const float4 clip = float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, d, 1.0f);
  float4 w = p.clip_to_world * clip;
  const float3 world = w.xyz / w.w;
  const float3 g = (world - p.grid_origin) / p.voxel_size;
  if (any(g < 0.0f) || any(g >= float(kGrid))) return;
  const uint3 v = uint3(g);
  const half3 c = color.read(px).rgb;
  const half lum = dot(saturate(c), half3(0.2126h, 0.7152h, 0.0722h));
  const uint word = ((p.stamp & 255u) << 24) | (uint(lum * 255.0h) << 16) | pack565(c);
  atomic_fetch_max_explicit(&grid[(v.z * kGrid + v.y) * kGrid + v.x], word, memory_order_relaxed);
}

// Voxels whose stamp is older than `max_age` injects are emptied (moved or destroyed geometry).
// Stamps wrap at 256; the age is computed modulo 256.
kernel void voxel_decay(device atomic_uint *grid [[buffer(1)]],
                        constant uint &stamp_and_age [[buffer(2)]],   // stamp | (max_age << 8)
                        uint i [[thread_position_in_grid]]) {
  if (i >= kGrid * kGrid * kGrid) return;
  const uint stamp = stamp_and_age & 255u, max_age = stamp_and_age >> 8;
  const uint w = atomic_load_explicit(&grid[i], memory_order_relaxed);
  if (w == 0u) return;
  const uint age = (stamp - (w >> 24)) & 255u;
  if (age > max_age) atomic_store_explicit(&grid[i], 0u, memory_order_relaxed);
}

// Packed words -> RGBA16Float mip 0 (alpha = occupancy), one thread per voxel.
kernel void voxel_resolve(device const uint *grid [[buffer(1)]],
                          texture3d<half, access::write> vox [[texture(2)]],
                          texture3d<half, access::write> occ [[texture(3)]],
                          uint3 v [[thread_position_in_grid]]) {
  if (any(v >= kGrid)) return;
  const uint w = grid[(v.z * kGrid + v.y) * kGrid + v.x];
  const uint c = w & 0xffffu;
  vox.write(c ? half4(unpack565(c), 1.0h) : half4(0.0h), v);
  occ.write(half4(c ? 1.0h : 0.0h), v);
}

// Mip n -> n+1: average of 8 children, premultiplied by occupancy so empty space fades the
// colour instead of darkening it.
// The occupancy mips (R8, for the shadow rays) take the max instead: surfaces are one-voxel
// shells, and averaging would thin a shell to 1/2^mip, below any hit threshold.
kernel void voxel_downsample(texture3d<half, access::read> src      [[texture(0)]],
                             texture3d<half, access::write> dst     [[texture(1)]],
                             texture3d<half, access::read> src_occ  [[texture(2)]],
                             texture3d<half, access::write> dst_occ [[texture(3)]],
                             constant uint &lod                     [[buffer(3)]],   // level written
                             uint3 v [[thread_position_in_grid]]) {
  if (v.x >= dst.get_width(lod) || v.y >= dst.get_height(lod) || v.z >= dst.get_depth(lod)) return;
  half4 sum = 0.0h;
  half occ = 0.0h;
#pragma unroll
  for (uint k = 0; k < 8; k++) {
    const uint3 c = v * 2 + uint3(k & 1u, (k >> 1) & 1u, k >> 2);
    const half4 s = src.read(c, lod - 1);
    sum += half4(s.rgb * s.a, s.a);
    occ = max(occ, src_occ.read(c, lod - 1).r);
  }
  const half a = sum.a * 0.125h;
  dst.write(half4(sum.a > 0.0h ? sum.rgb / sum.a : half3(0.0h), a), v, lod);
  dst_occ.write(half4(occ), v, lod);
}
