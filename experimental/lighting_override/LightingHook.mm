// LightingHook.mm — experimental replacement of UE5's Lumen GI and virtual shadow maps by the
// voxel cone + bitmask shadow passes in VoxelInject.metal / LightingKernels.metal.
//
// Objective-C++ (not .cpp): Metal 4 has only an Objective-C API here (no metal-cpp in this tree),
// and d3d12mtl's backend replays D3D12 command lists into MTL4ComputeCommandEncoders, so the hook
// lives at that replay point rather than in the PE-side ID3D12GraphicsCommandList::Dispatch (which
// only records commands; no Metal encoder exists there).
//
// Integration (backend.mm, Replayer::dispatch_compute), not done in the shipping build:
//     if (g_lighting && g_lighting->on_dispatch({cmp_.pso->name.c_str(), cmp_.pso->threads, {c->x, c->y, c->z},
//                                                cmp_.pso->id, compute(), first_uav_resource_id()})) {
//       [compute() setArgumentTable:queue_->args];  // the hook used its own table
//       cmp_.pso_dirty = true;
//       return;                                     // original dispatch dropped
//     }
//
// Hot path: classification is a lookup in a fixed table cached per pipeline id; parameters go to
// a fixed ring in shared memory; every Metal object is created in init(). No heap allocation per
// dispatch or per frame.
#import <Metal/Metal.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <string>
#include <string_view>

namespace d3d12mtl::lighting {

enum class Role : uint8_t {
  Unknown = 0,  // not classified yet
  Pass,         // not ours: run normally
  Drop,         // Lumen / VSM work this override makes unnecessary
  ShadowOut,    // writes the shadow mask lighting reads: run bitmask_shadow into its UAV instead
  LightOut,     // writes indirect lighting: run voxel_cone_gi into its UAV instead
};

// UE 5.4 compute entry points (prefix match) and their thread-group size; 0 = any size. Names as
// d3d12mtl logs them ("compute PSO #n <entry>, numthreads x,y,z").
struct Signature {
  std::string_view prefix;
  uint16_t tg_x, tg_y;
  Role role;
};
constexpr std::array kSignatures{
    // Virtual shadow maps: page marking/allocation/rendering bookkeeping, then the projection that
    // writes the per-pixel shadow mask the deferred light pass samples.
    Signature{"VirtualShadowMapProjection", 8, 8, Role::ShadowOut},
    Signature{"VirtualShadowMap", 0, 0, Role::Drop},
    // Lumen: the final screen-probe integration writes the indirect diffuse; everything that feeds
    // it (scene cards, radiance cache, probe tracing) is dropped.
    Signature{"ScreenProbeIntegrate", 0, 0, Role::LightOut},
    Signature{"ScreenProbe", 0, 0, Role::Drop},
    Signature{"LumenScene", 0, 0, Role::Drop},
    Signature{"LumenCard", 0, 0, Role::Drop},
    Signature{"LumenRadianceCache", 0, 0, Role::Drop},
    Signature{"LumenReflection", 0, 0, Role::Drop},
};

// What the replayer knows about one dispatch.
struct DispatchInfo {
  const char *entry;                 // MSC entry name of the compute pipeline
  MTLSize threads;                   // numthreads
  std::array<uint32_t, 3> groups;    // Dispatch(x, y, z)
  uint32_t pipeline_id;              // d3d12mtl's creation-order id
  id<MTL4ComputeCommandEncoder> enc; // the open compute encoder
  uint64_t out_uav;                  // MTLResourceID of the pass's first UAV (from the descriptor table)
};

// Per-frame inputs. The camera comes from UE's View uniform buffer (FViewUniformShaderParameters:
// ClipToTranslatedWorld, PrevClipToTranslatedWorld, ...): its byte offsets differ between engine
// versions and must be configured per game; the scene textures are the DSV and render targets the
// replayer saw bound in the base pass.
struct FrameInputs {
  uint64_t depth, gbuffer_a, color, prev_color; // MTLResourceIDs
  uint32_t width, height;
  float clip_to_world[16];       // column-major, as MSL float4x4
  float world_to_prev_clip[16];
  float camera_pos[3];
  float light_dir[3];            // towards the light
  bool reversed_z;
  bool valid;
};

class LightingOverride {
public:
  static constexpr uint32_t kGrid = 64;
  static constexpr uint32_t kMips = 7;          // 64 .. 1
  static constexpr uint32_t kInjectEvery = 4;   // frames
  static constexpr uint32_t kRingBytes = 64 * 1024;

  // `msl` = VoxelInject.metal + LightingKernels.metal. `resident` receives every allocation the
  // override creates (d3d12mtl keeps one residency set per device).
  bool init(id<MTLDevice> dev, const char *msl, void (^resident)(id<MTLAllocation>), std::string &err) {
    dev_ = dev;
    NSError *e = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:@(msl) options:[MTLCompileOptions new] error:&e];
    if (!lib) { err = e.localizedDescription.UTF8String; return false; }
    auto pso = [&](const char *name) -> id<MTLComputePipelineState> {
      NSError *pe = nil;
      id<MTLFunction> f = [lib newFunctionWithName:@(name)];
      id<MTLComputePipelineState> p = f ? [dev newComputePipelineStateWithFunction:f error:&pe] : nil;
      if (!p) err = std::string(name) + ": " + (pe ? pe.localizedDescription.UTF8String : "missing");
      return p;
    };
    if (!(inject_ = pso("voxel_inject")) || !(decay_ = pso("voxel_decay")) || !(resolve_ = pso("voxel_resolve")) ||
        !(down_ = pso("voxel_downsample")) || !(shadow_ = pso("bitmask_shadow")) || !(cone_ = pso("voxel_cone_gi")))
      return false;
    grid_ = [dev newBufferWithLength:kGrid * kGrid * kGrid * 4 options:MTLResourceStorageModePrivate];
    ring_ = [dev newBufferWithLength:kRingBytes options:MTLResourceStorageModeShared];
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = MTLTextureType3D;
    td.pixelFormat = MTLPixelFormatRGBA16Float;
    td.width = td.height = td.depth = kGrid;
    td.mipmapLevelCount = kMips;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    td.storageMode = MTLStorageModePrivate;
    vox_ = [dev newTextureWithDescriptor:td];
    td.pixelFormat = MTLPixelFormatR8Unorm;
    occ_ = [dev newTextureWithDescriptor:td];
    if (!vox_ || !occ_) { err = "voxel textures"; return false; }
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.mipFilter = MTLSamplerMipFilterLinear;
    sd.sAddressMode = sd.tAddressMode = sd.rAddressMode = MTLSamplerAddressModeClampToZero;
    sd.supportArgumentBuffers = YES;
    lin_ = [dev newSamplerStateWithDescriptor:sd];
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxBufferBindCount = 4;
    ad.maxTextureBindCount = 8;
    ad.maxSamplerStateBindCount = 1;
    table_ = [dev newArgumentTableWithDescriptor:ad error:&e];
    if (!grid_ || !ring_ || !vox_ || !lin_ || !table_) { err = "allocation failed"; return false; }
    resident(grid_);
    resident(ring_);
    resident(vox_);
    resident(occ_);
    roles_.fill(Role::Unknown);
    return true;
  }

  void set_voxel_size(float s) { voxel_size_ = s; }

  // Once per frame, before the frame's first dispatch.
  void begin_frame(const FrameInputs &in) {
    in_ = in;
    frame_++;
    did_voxels_ = did_shadow_ = did_light_ = false;
    // Grid centred on the camera, snapped to whole voxels (no swimming).
    for (int i = 0; i < 3; i++)
      origin_[i] = (floorf(in.camera_pos[i] / voxel_size_) - float(kGrid / 2)) * voxel_size_;
  }

  // Returns true when the original dispatch must not run.
  bool on_dispatch(const DispatchInfo &d) {
    const Role role = classify(d);
    if (role == Role::Pass || role == Role::Unknown) return false;
    if (!in_.valid) return false;  // no camera/scene inputs this frame: leave UE's passes alone
    if (role == Role::Drop) return true;
    [d.enc setArgumentTable:table_];
    if (!did_voxels_ && frame_ % kInjectEvery == 0) encode_voxels(d.enc);
    did_voxels_ = true;
    if (role == Role::ShadowOut && !did_shadow_) {
      encode_light_pass(d.enc, shadow_, d.out_uav, 3);
      did_shadow_ = true;
    } else if (role == Role::LightOut && !did_light_) {
      [table_ setTexture:MTLResourceID{in_.prev_color} atIndex:3];
      encode_light_pass(d.enc, cone_, d.out_uav, 4);
      did_light_ = true;
    }
    return true;
  }

private:
  Role classify(const DispatchInfo &d) {
    Role &cached = roles_[d.pipeline_id % roles_.size()];
    if (cached != Role::Unknown) return cached;
    Role r = Role::Pass;
    const std::string_view entry(d.entry ? d.entry : "");
    for (const Signature &s : kSignatures)
      if (entry.substr(0, s.prefix.size()) == s.prefix && (!s.tg_x || (s.tg_x == d.threads.width && s.tg_y == d.threads.height))) {
        r = s.role;
        break;
      }
    return cached = r;
  }

  // Copies `bytes` into the parameter ring and returns its GPU address (the ring wraps; with
  // 64 KB and < 1 KB per frame it is never reused while the GPU may still read it).
  uint64_t params(const void *data, uint32_t bytes) {
    bytes = (bytes + 255) & ~255u;
    if (ring_at_ + bytes > kRingBytes) ring_at_ = 0;
    memcpy(static_cast<uint8_t *>(ring_.contents) + ring_at_, data, bytes);
    const uint64_t va = ring_.gpuAddress + ring_at_;
    ring_at_ += bytes;
    return va;
  }

  void barrier(id<MTL4ComputeCommandEncoder> enc) {
    // Mip levels are written and read through the whole texture with a level argument: per-level
    // texture views alias one another, and in a first version the barrier did not order them
    // (mip 1 came out a quarter written, mip 2 empty).
    [enc barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch
                 visibilityOptions:MTL4VisibilityOptionDevice];
  }

  void encode_voxels(id<MTL4ComputeCommandEncoder> enc) {
    struct { float m[16]; float origin[3]; float voxel; uint32_t screen[2], stamp, reversed; } ip;
    memcpy(ip.m, in_.clip_to_world, sizeof(ip.m));
    memcpy(ip.origin, origin_, sizeof(ip.origin));
    ip.voxel = voxel_size_;
    ip.screen[0] = in_.width;
    ip.screen[1] = in_.height;
    ip.stamp = ++stamp_;
    ip.reversed = in_.reversed_z;
    const uint32_t stamp_age = (stamp_ & 255u) | (8u << 8);  // forget voxels not seen for 8 injects
    [table_ setAddress:params(&ip, sizeof(ip)) atIndex:0];
    [table_ setAddress:grid_.gpuAddress atIndex:1];
    [table_ setAddress:params(&stamp_age, sizeof(stamp_age)) atIndex:2];
    [table_ setTexture:MTLResourceID{in_.depth} atIndex:0];
    [table_ setTexture:MTLResourceID{in_.color} atIndex:1];
    [table_ setTexture:vox_.gpuResourceID atIndex:2];
    [table_ setTexture:occ_.gpuResourceID atIndex:3];
    [enc setComputePipelineState:inject_];
    [enc dispatchThreads:MTLSizeMake((in_.width + 1) / 2, (in_.height + 1) / 2, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    barrier(enc);
    [enc setComputePipelineState:decay_];
    [enc dispatchThreads:MTLSizeMake(kGrid * kGrid * kGrid, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
    barrier(enc);
    [enc setComputePipelineState:resolve_];
    [enc dispatchThreads:MTLSizeMake(kGrid, kGrid, kGrid) threadsPerThreadgroup:MTLSizeMake(4, 4, 4)];
    [enc setComputePipelineState:down_];
    for (uint32_t m = 1; m < kMips; m++) {
      barrier(enc);
      // Whole textures with a level argument (no views: views of one texture alias each other).
      [table_ setTexture:vox_.gpuResourceID atIndex:0];
      [table_ setTexture:vox_.gpuResourceID atIndex:1];
      [table_ setTexture:occ_.gpuResourceID atIndex:2];
      [table_ setTexture:occ_.gpuResourceID atIndex:3];
      [table_ setAddress:params(&m, sizeof(m)) atIndex:3];
      const uint32_t n = kGrid >> m;
      [enc dispatchThreads:MTLSizeMake(n, n, n) threadsPerThreadgroup:MTLSizeMake(std::min(n, 4u), std::min(n, 4u), std::min(n, 4u))];
    }
    barrier(enc);
  }

  void encode_light_pass(id<MTL4ComputeCommandEncoder> enc, id<MTLComputePipelineState> pso, uint64_t out, uint32_t out_slot) {
    struct {
      float c2w[16], w2pc[16];
      float origin[3]; float voxel;
      float light[3]; float cone;
      float cam[3]; uint32_t reversed;
      uint32_t screen[2], pad[2];
    } lp;
    memcpy(lp.c2w, in_.clip_to_world, sizeof(lp.c2w));
    memcpy(lp.w2pc, in_.world_to_prev_clip, sizeof(lp.w2pc));
    memcpy(lp.origin, origin_, sizeof(lp.origin));
    lp.voxel = voxel_size_;
    memcpy(lp.light, in_.light_dir, sizeof(lp.light));
    lp.cone = 0.05f;
    memcpy(lp.cam, in_.camera_pos, sizeof(lp.cam));
    lp.reversed = in_.reversed_z;
    lp.screen[0] = in_.width;
    lp.screen[1] = in_.height;
    lp.pad[0] = lp.pad[1] = 0;
    [table_ setAddress:params(&lp, sizeof(lp)) atIndex:0];
    [table_ setTexture:MTLResourceID{in_.depth} atIndex:0];
    [table_ setTexture:MTLResourceID{in_.gbuffer_a} atIndex:1];
    [table_ setTexture:vox_.gpuResourceID atIndex:2];
    [table_ setTexture:occ_.gpuResourceID atIndex:5];
    [table_ setTexture:MTLResourceID{out} atIndex:out_slot];
    [table_ setSamplerState:lin_.gpuResourceID atIndex:0];
    [enc setComputePipelineState:pso];
    [enc dispatchThreads:MTLSizeMake(in_.width, in_.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    barrier(enc);
  }

  id<MTLDevice> dev_ = nil;
  id<MTLComputePipelineState> inject_ = nil, decay_ = nil, resolve_ = nil, down_ = nil, shadow_ = nil, cone_ = nil;
  id<MTLBuffer> grid_ = nil, ring_ = nil;
  id<MTLTexture> vox_ = nil, occ_ = nil;
  id<MTLSamplerState> lin_ = nil;
  id<MTL4ArgumentTable> table_ = nil;
  std::array<Role, 8192> roles_{};
  FrameInputs in_{};
  float origin_[3] = {0, 0, 0};
  float voxel_size_ = 50.0f;  // UE units (cm): 64 voxels = 32 m around the camera
  uint64_t frame_ = 0;
  uint32_t stamp_ = 0, ring_at_ = 0;
  bool did_voxels_ = false, did_shadow_ = false, did_light_ = false;
};

} // namespace d3d12mtl::lighting
