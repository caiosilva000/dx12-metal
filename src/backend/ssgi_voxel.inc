// ssgi_voxel.inc — MSL source of the experimental voxel replacement of UE5's screen-space GI pass
// (D3D12MTL_SSGI_VOXEL=1; experimental/lighting_override has the stand-alone version and its test).
//
// UE's SSGI compute shader (SSRTDiffuseIndirect.usf, MainCS, numthreads 4,4,16) writes
// IndirectDiffuseOutput (u0) and AmbientOcclusionOutput (u1) from screen-space rays. Instead, the
// backend runs these kernels in its place, reading the pass's own bindings through its root
// arguments (descriptor table entries are {gpu va, MTLResourceID, metadata}):
//   ssgi_inject   every 2x2 pixels: depth -> world position, last frame's colour reprojected ->
//                 one atomic max into a 64^3 grid of packed words (stamp | luminance | RGB565),
//                 addressed toroidally by world cell (the grid scrolls with the camera for free)
//   ssgi_resolve  words -> RGBA16F 3D texture (alpha = occupancy); words older than max_age frames
//                 are emptied
//   ssgi_down     mips 1..6, averaged (premultiplied by occupancy)
//   ssgi_gather   per output pixel: 5 cones of 4 taps in the mipmapped grid -> indirect diffuse and
//                 ambient occlusion
// Unlike screen-space rays, the grid keeps what left the screen (up to max_age frames).
R"MSL(
#include <metal_stdlib>
using namespace metal;

constant int kGrid = 64;

struct Entry { ulong va; texture2d<float> t; ulong meta; };
struct EntryW { ulong va; texture2d<float, access::read_write> t; ulong meta; };
struct EntryU { ulong va; texture2d<uint, access::read_write> t; ulong meta; };

struct Params {
  ulong root;          // the pass's root arguments
  ulong grid;          // 64^3 packed words
  uint top[9];         // t0..t4 (depth, gbuffer A, gbuffer B, HZB, colour), u0, u1, b0, b1
  int index[9];        // descriptor index in the table at `top`; -1: root descriptor (CBVs)
  texture3d<half, access::write> vox_w;
  texture3d<half, access::read> vox_r;
  texture3d<half, access::sample> vox_s;
  uint out_w, out_h;   // dispatched area (groups * 4)
  float voxel;         // world units per voxel
  float gi_scale;
  uint max_age;
  uint lod;            // ssgi_down: level written
  float ao_strength;   // how much of the cones' occlusion becomes AO
  uint pad;
  texture2d<float, access::read_write> dbg_tex; // diagnostics
  texture2d<float, access::write> own_gi;   // our outputs: copied into the pass's UAVs by a blit
  texture2d<float, access::write> own_ao;   // (kernel writes to them through their descriptors are lost)
};

static inline ulong slot(device Params &p, uint k) {
  device const ulong *root = (device const ulong *)p.root;
  const ulong v = root[p.top[k] / 8];
  return p.index[k] < 0 ? v : v + ulong(p.index[k]) * 24ul;
}
static inline texture2d<float> tex(device Params &p, uint k) { return ((device const Entry *)slot(p, k))->t; }
static inline texture2d<float, access::read_write> uav(device Params &p, uint k) { return ((device EntryW *)slot(p, k))->t; }
static inline constant uchar *cbuf(device Params &p, uint k) {
  const ulong a = slot(p, k);
  return p.index[k] < 0 ? (constant uchar *)a : (constant uchar *)((device const Entry *)a)->va;
}
template <typename T> static inline T at(constant uchar *b, uint off) { return *(constant T *)(b + off); }

struct Px {
  bool sky;
  float3 tw;      // translated world position
  float3 world;   // world position (tw - PreViewTranslation)
  float2 screen;  // UE ScreenPos (-1..1, y up)
  float z;        // device depth
  uint2 full;     // full-resolution pixel
};

static inline float3 pre_view(constant uchar *view) {
  return at<packed_float3>(view, 1152) + at<packed_float3>(view, 1168);
}

static Px pixel(device Params &p, constant uchar *pass, constant uchar *view, uint2 px) {
  Px r;
  const float2 fpos = (float2(px) + 0.5f) * at<float>(pass, 192) + at<float2>(pass, 184);
  r.full = uint2(max(fpos, 0.0f));
  r.z = tex(p, 0).read(r.full).x;
  r.sky = r.z <= 0.0f; // reversed Z
  const float2 rect_min = float2(at<int2>(view, 2160));
  const float4 size = at<float4>(view, 2176);
  r.screen = ((fpos - rect_min) * size.zw - 0.5f) * float2(2.0f, -2.0f);
  const float4x4 clip_to_tw = at<float4x4>(view, 640);
  const float4 w = clip_to_tw * float4(r.screen, max(r.z, 1e-7f), 1.0f);
  r.tw = w.xyz / w.w;
  r.world = r.tw - pre_view(view);
  return r;
}

static inline float3 camera(constant uchar *view) { return at<packed_float3>(view, 1104) - pre_view(view); }
static inline bool in_window(device Params &p, float3 w, float3 cam) {
  return all(abs(w - cam) < float(kGrid / 2 - 4) * p.voxel);
}

// Colours are HDR (pre-exposed): stored as c / (1 + max(c)) in RGB565 and expanded on resolve.
static inline uint pack565(float3 c) {
  c = saturate(c / (1.0f + max(max(c.r, c.g), c.b)));
  const uint r = uint(c.r * 31.0f + 0.5f), g = uint(c.g * 63.0f + 0.5f), b = uint(c.b * 31.0f + 0.5f);
  return max((r << 11) | (g << 5) | b, 1u);
}
static inline float3 unpack565(uint v) {
  const float3 c = float3(float((v >> 11) & 31u) / 31.0f, float((v >> 5) & 63u) / 63.0f, float(v & 31u) / 31.0f);
  return c / max(1.0f - max(max(c.r, c.g), c.b), 1.0f / 64.0f);
}

kernel void ssgi_inject(device Params &p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
  constant uchar *pass = cbuf(p, 7), *view = cbuf(p, 8);
  const uint frame = at<uint>(view, 2428);
  const uint2 px = gid * 2 + uint2(frame & 1u, (frame >> 1) & 1u);
  if (px.x >= p.out_w || px.y >= p.out_h) return;
  const Px r = pixel(p, pass, view, px);
  device atomic_uint *dbg = (device atomic_uint *)(p.grid + 64ul * 64 * 64 * 4);
  device float *dbgf = (device float *)(p.grid + 64ul * 64 * 64 * 4);
  atomic_fetch_add_explicit(&dbg[0], 1u, memory_order_relaxed);
  if (all(px == (uint2(p.out_w / 2, p.out_h / 2) & ~uint2(1u)))) {
    const float3 cam = camera(view);
    dbgf[8] = r.z; dbgf[9] = r.world.x; dbgf[10] = r.world.y; dbgf[11] = r.world.z;
    dbgf[12] = cam.x; dbgf[13] = cam.y; dbgf[14] = cam.z; dbgf[15] = r.screen.x; dbgf[16] = r.screen.y;
    dbgf[17] = float(r.full.x); dbgf[18] = float(r.full.y);
  }
  if (r.sky) { atomic_fetch_add_explicit(&dbg[1], 1u, memory_order_relaxed); return; }
  if (!in_window(p, r.world, camera(view))) { atomic_fetch_add_explicit(&dbg[2], 1u, memory_order_relaxed); return; }
  // Last frame's colour at this point: reprojected, then into the reduced colour buffer's UVs.
  const float4x4 clip_to_prev = at<float4x4>(view, 1984);
  const float4 pc = clip_to_prev * float4(r.screen, r.z, 1.0f);
  const float2 prev = pc.xy / pc.w;
  if (!all(abs(prev) <= 1.0f)) { atomic_fetch_add_explicit(&dbg[3], 1u, memory_order_relaxed); return; }
  const float4 sb = at<float4>(pass, 160);
  const float2 uv = min(prev * sb.xy + sb.zw, at<float2>(pass, 176));
  constexpr sampler lin(filter::linear, address::clamp_to_edge);
  const float3 c = max(tex(p, 4).sample(lin, uv, level(0.0f)).rgb, 0.0f);
  if (any(isnan(c))) { atomic_fetch_add_explicit(&dbg[4], 1u, memory_order_relaxed); return; }
  atomic_fetch_add_explicit(&dbg[5], 1u, memory_order_relaxed);
  const float lum = dot(c / (1.0f + dot(c, float3(0.2126f, 0.7152f, 0.0722f))), float3(0.2126f, 0.7152f, 0.0722f));
  const uint word = ((frame & 255u) << 24) | (uint(saturate(lum) * 255.0f) << 16) | pack565(c);
  const int3 cell = int3(floor(r.world / p.voxel)) & (kGrid - 1);
  device atomic_uint *grid = (device atomic_uint *)p.grid;
  atomic_fetch_max_explicit(&grid[(cell.z * kGrid + cell.y) * kGrid + cell.x], word, memory_order_relaxed);
}

kernel void ssgi_resolve(device Params &p [[buffer(0)]], uint3 v [[thread_position_in_grid]]) {
  if (any(v >= uint(kGrid))) return;
  constant uchar *view = cbuf(p, 8);
  const uint frame = at<uint>(view, 2428);
  device uint *grid = (device uint *)p.grid;
  const uint i = (v.z * kGrid + v.y) * kGrid + v.x;
  uint w = grid[i];
  if (w != 0u && ((frame - (w >> 24)) & 255u) > p.max_age) { w = 0u; grid[i] = 0u; }
  p.vox_w.write(w ? half4(half3(min(unpack565(w & 0xffffu), 1000.0f)), 1.0h) : half4(0.0h), v);
}

kernel void ssgi_down(device Params &p [[buffer(0)]], uint3 v [[thread_position_in_grid]]) {
  const uint lod = p.lod;
  const uint n = uint(kGrid) >> lod;
  if (any(v >= n)) return;
  float4 sum = 0.0f;
  for (uint k = 0; k < 8; k++) {
    const uint3 c = v * 2 + uint3(k & 1u, (k >> 1) & 1u, k >> 2);
    const float4 s = float4(p.vox_r.read(c, lod - 1));
    sum += float4(s.rgb * s.a, s.a);
  }
  p.vox_w.write(half4(half3(sum.a > 0.0f ? sum.rgb / sum.a : 0.0f), half(sum.a * 0.125f)), v, lod);
}

kernel void ssgi_gather(device Params &p [[buffer(0)]], uint2 px [[thread_position_in_grid]]) {
  if (px.x >= p.out_w || px.y >= p.out_h) return;
  constant uchar *pass = cbuf(p, 7), *view = cbuf(p, 8);
  texture2d<float, access::write> out_gi = p.own_gi, out_ao = p.own_ao;
  device atomic_uint *dbg = (device atomic_uint *)(p.grid + 64ul * 64 * 64 * 4);
  device float *dbgf = (device float *)(p.grid + 64ul * 64 * 64 * 4);
  atomic_fetch_add_explicit(&dbg[24], 1u, memory_order_relaxed);
  if (px.x == 0 && px.y == 0) {
    dbgf[25] = float(out_gi.get_width()); dbgf[26] = float(out_gi.get_height());
    dbgf[27] = float(out_ao.get_width()); dbgf[28] = float(out_ao.get_height());
    // What the outputs hold now (last frame's write, unless something else wrote them since).
    const float4 g = tex(p, 5).read(uint2(p.out_w / 2, p.out_h / 2));
    dbgf[32] = g.x; dbgf[33] = g.y; dbgf[34] = g.z; dbgf[35] = g.w;
    dbgf[36] = tex(p, 6).read(uint2(p.out_w / 2, p.out_h / 2)).x;
  }
  if (px.x >= out_gi.get_width() || px.y >= out_gi.get_height()) return;
  const Px r = pixel(p, pass, view, px);
  if (p.gi_scale < 0.0f) { out_gi.write(float4(-p.gi_scale, 0.0f, 0.0f, 1.0f), px); out_ao.write(float4(1.0f), px); return; }
  if (r.sky) { out_gi.write(float4(0.0f, 0.0f, 0.0f, 1.0f), px); out_ao.write(float4(1.0f), px); return; }
  const float3 n = normalize(tex(p, 1).read(r.full).xyz * 2.0f - 1.0f); // GBufferA: normal * 0.5 + 0.5
  const float3 cam = camera(view);
  const float3 t = normalize(cross(n, abs(n.z) < 0.99f ? float3(0, 0, 1) : float3(1, 0, 0)));
  const float3 b = cross(n, t);
  // One cone along the normal, four at 60 degrees around it.
  const float3 dirs[5] = {n, normalize(n + 1.7f * t), normalize(n - 1.7f * t), normalize(n + 1.7f * b), normalize(n - 1.7f * b)};
  const float weights[5] = {0.28f, 0.18f, 0.18f, 0.18f, 0.18f};
  constexpr sampler wrap(filter::linear, mip_filter::linear, address::repeat);
  const float inv_extent = 1.0f / (float(kGrid) * p.voxel);
  const float3 start = r.world + n * (p.voxel * 1.5f); // leave the surface's own voxel
  float3 diffuse = 0.0f;
  float occlusion = 0.0f;
  for (uint c = 0; c < 5; c++) {
    float4 acc = 0.0f;
    for (uint s = 0; s < 4; s++) {
      const float3 q = start + dirs[c] * (p.voxel * 1.5f * float(1u << s)); // 1.5, 3, 6, 12 voxels
      if (!in_window(p, q, cam)) break;
      const float4 smp = float4(p.vox_s.sample(wrap, q * inv_extent, level(float(s))));
      acc.rgb += (1.0f - acc.a) * smp.rgb * smp.a;
      acc.a += (1.0f - acc.a) * smp.a;
    }
    diffuse += acc.rgb * weights[c];
    occlusion += acc.a * weights[c];
  }
  atomic_fetch_add_explicit(&dbg[29], 1u, memory_order_relaxed);
  if (occlusion > 0.01f) atomic_fetch_add_explicit(&dbg[30], 1u, memory_order_relaxed);
  if (dot(diffuse, 1.0f) > 0.01f) atomic_fetch_add_explicit(&dbg[31], 1u, memory_order_relaxed);
  out_gi.write(float4(diffuse * p.gi_scale, 1.0f), px);
  out_ao.write(float4(saturate(1.0f - occlusion * p.ao_strength)), px);
}

// Diagnostics: the outputs right after ssgi_gather.
kernel void ssgi_check(device Params &p [[buffer(0)]], uint i [[thread_position_in_grid]]) {
  if (i) return;
  device float *dbgf = (device float *)(p.grid + 64ul * 64 * 64 * 4);
  const float4 g = tex(p, 5).read(uint2(p.out_w / 2, p.out_h / 2));
  dbgf[40] = g.x; dbgf[41] = g.y; dbgf[42] = g.z; dbgf[43] = g.w;
  dbgf[44] = tex(p, 6).read(uint2(p.out_w / 2, p.out_h / 2)).x;
  dbgf[45] = float(tex(p, 5).get_width());
  {
    const float4 prev = p.dbg_tex.read(uint2(1, 1));
    dbgf[56] = prev.x;
    p.dbg_tex.write(float4(prev.x + 1.0f, 2.0f, 3.0f, 4.0f), uint2(1, 1));
    p.dbg_tex.fence();
    dbgf[57] = p.dbg_tex.read(uint2(1, 1)).x;
  }
  if (p.lod == 99) return; // stock pass: read only
  device uint *dbgu = (device uint *)dbgf;
  device ulong *ids = (device ulong *)(dbgu + 60);
  ids[0] = ((device const ulong *)slot(p, 5))[1];
  ids[1] = ((device const ulong *)slot(p, 6))[1];
  ids[2] = ((device const ulong *)slot(p, 0))[1];
}
)MSL"
