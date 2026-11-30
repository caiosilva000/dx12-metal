// d3d12mtl Metal 4 backend (the unix side under Wine).
// SPDX-License-Identifier: LGPL-2.1-or-later
//
// Owns every Metal object. Entered only through d3d12mtl_backend_call() (include/d3d12mtl_abi.h).
// Built with ARC.
#include "backend.hpp"
#import <QuartzCore/QuartzCore.h>
#import <MetalFX/MetalFX.h>
#include "../common/formats.hpp"
#include "../common/stages.hpp"

#include <algorithm>
#include <cmath>
#include <vector>
#include <string>
#include <sys/stat.h>
#include <map>
#include <unordered_map>
#include <mutex>
#include <cstring>
#include <unistd.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <mach/mach.h>
#include <atomic>

using namespace d3d12mtl::backend;

// ---- the PE side's Metal numbers must equal the SDK's ----
#define D3DMTL_CHECK_FMT(name, value) static_assert(value == MTLPixelFormat##name, #name);
D3DMTL_PIXEL_FORMATS(D3DMTL_CHECK_FMT)
#undef D3DMTL_CHECK_FMT

namespace s = d3d12mtl::mtlstage;
static_assert(s::Vertex == MTLStageVertex && s::Fragment == MTLStageFragment && s::Tile == MTLStageTile);
static_assert(s::Object == MTLStageObject && s::Mesh == MTLStageMesh && s::ResourceState == MTLStageResourceState);
static_assert(s::Dispatch == MTLStageDispatch && s::Blit == MTLStageBlit);
static_assert(s::AccelerationStructure == MTLStageAccelerationStructure && s::MachineLearning == MTLStageMachineLearning);
static_assert(s::All == (uint64_t)MTLStageAll);
static_assert(s::VisibilityNone == MTL4VisibilityOptionNone && s::VisibilityDevice == MTL4VisibilityOptionDevice);
static_assert(s::VisibilityResourceAlias == MTL4VisibilityOptionResourceAlias);

// Metal enums the PE side writes into commands (documented in d3d12mtl_abi.h).
static_assert(MTLCullModeNone == 0 && MTLCullModeFront == 1 && MTLCullModeBack == 2);
static_assert(MTLWindingClockwise == 0 && MTLWindingCounterClockwise == 1);
static_assert(MTLTriangleFillModeFill == 0 && MTLTriangleFillModeLines == 1);
static_assert(MTLDepthClipModeClip == 0 && MTLDepthClipModeClamp == 1);
static_assert(MTLPrimitiveTypePoint == 0 && MTLPrimitiveTypeLine == 1 && MTLPrimitiveTypeLineStrip == 2 &&
              MTLPrimitiveTypeTriangle == 3 && MTLPrimitiveTypeTriangleStrip == 4);
static_assert(MTLPrimitiveTopologyClassUnspecified == 0 && MTLPrimitiveTopologyClassPoint == 1 &&
              MTLPrimitiveTopologyClassLine == 2 && MTLPrimitiveTopologyClassTriangle == 3);

// The command stream layout is shared with 32-bit PE code: pin the sizes.
static_assert(sizeof(d3dmtl_cmd_header) == 8);
static_assert(sizeof(d3dmtl_cmd_barrier) % 8 == 0 && sizeof(d3dmtl_cmd_clear_rtv) % 8 == 0);
static_assert(sizeof(d3dmtl_cmd_copy_buffer) % 8 == 0 && sizeof(d3dmtl_cmd_copy_tex_buf) % 8 == 0);
static_assert(sizeof(d3dmtl_cmd_copy_tex_tex) % 8 == 0 && sizeof(d3dmtl_cmd_set_pso) % 8 == 0);
static_assert(sizeof(d3dmtl_cmd_set_render_targets) % 8 == 0 && sizeof(d3dmtl_cmd_set_viewports) % 8 == 0);
static_assert(sizeof(d3dmtl_cmd_set_scissors) % 8 == 0 && sizeof(d3dmtl_cmd_set_root_args) % 8 == 0);
static_assert(sizeof(d3dmtl_cmd_draw) % 8 == 0 && sizeof(d3dmtl_cmd_dispatch) % 8 == 0);
static_assert(sizeof(d3dmtl_cmd_set_index_buffer) % 8 == 0 && sizeof(d3dmtl_cmd_set_vertex_buffers) % 8 == 0);
static_assert(sizeof(d3dmtl_cmd_draw_indexed) % 8 == 0 && sizeof(d3dmtl_cmd_set_blend_factor) % 8 == 0);
static_assert(sizeof(d3dmtl_cmd_set_stencil_ref) % 8 == 0 && sizeof(d3dmtl_cmd_clear_dsv) % 8 == 0);
static_assert(sizeof(d3dmtl_cmd_execute_indirect) % 8 == 0 && sizeof(d3dmtl_cmd_fill_u64) % 8 == 0);
static_assert(sizeof(MTLDrawPrimitivesIndirectArguments) == 16 && sizeof(MTLDrawIndexedPrimitivesIndirectArguments) == 20 &&
              sizeof(MTLDispatchThreadgroupsIndirectArguments) == 12);
static_assert(sizeof(d3dmtl_cmd_set_descriptor_heaps) % 8 == 0 && sizeof(d3dmtl_cmd_set_compute_pso) % 8 == 0);
static_assert(sizeof(d3dmtl_descriptor) == D3DMTL_DESCRIPTOR_SIZE);
static_assert(MTLCompareFunctionNever == 0 && MTLCompareFunctionAlways == 7);
namespace vx = d3d12mtl::mtlvtx;
static_assert(vx::UChar4 == MTLVertexFormatUChar4 && vx::UChar2Normalized == MTLVertexFormatUChar2Normalized);
static_assert(vx::UChar4Normalized == MTLVertexFormatUChar4Normalized && vx::UShort2Normalized == MTLVertexFormatUShort2Normalized);
static_assert(vx::UShort4Normalized == MTLVertexFormatUShort4Normalized && vx::Short2Normalized == MTLVertexFormatShort2Normalized);
static_assert(vx::Short4Normalized == MTLVertexFormatShort4Normalized && vx::Half2 == MTLVertexFormatHalf2);
static_assert(vx::Half4 == MTLVertexFormatHalf4 && vx::Float == MTLVertexFormatFloat && vx::Float2 == MTLVertexFormatFloat2);
static_assert(vx::Float3 == MTLVertexFormatFloat3 && vx::Float4 == MTLVertexFormatFloat4 && vx::Int == MTLVertexFormatInt);
static_assert(vx::Int2 == MTLVertexFormatInt2 && vx::Int3 == MTLVertexFormatInt3 && vx::Int4 == MTLVertexFormatInt4);
static_assert(vx::UInt == MTLVertexFormatUInt && vx::UInt2 == MTLVertexFormatUInt2 && vx::UInt3 == MTLVertexFormatUInt3);
static_assert(vx::UInt4 == MTLVertexFormatUInt4 && vx::UInt1010102Normalized == MTLVertexFormatUInt1010102Normalized);
static_assert(vx::UChar4Normalized_BGRA == MTLVertexFormatUChar4Normalized_BGRA && vx::Half == MTLVertexFormatHalf);
static_assert(vx::FloatRG11B10 == MTLVertexFormatFloatRG11B10);
static_assert(vx::UChar2 == MTLVertexFormatUChar2 && vx::Char2 == MTLVertexFormatChar2 && vx::Char4 == MTLVertexFormatChar4);
static_assert(vx::Char2Normalized == MTLVertexFormatChar2Normalized && vx::Char4Normalized == MTLVertexFormatChar4Normalized);
static_assert(vx::UShort2 == MTLVertexFormatUShort2 && vx::UShort4 == MTLVertexFormatUShort4 && vx::Short2 == MTLVertexFormatShort2);
static_assert(vx::Short4 == MTLVertexFormatShort4 && vx::UChar == MTLVertexFormatUChar && vx::Char == MTLVertexFormatChar);
static_assert(vx::UCharNormalized == MTLVertexFormatUCharNormalized && vx::CharNormalized == MTLVertexFormatCharNormalized);
static_assert(vx::UShort == MTLVertexFormatUShort && vx::Short == MTLVertexFormatShort);
static_assert(vx::UShortNormalized == MTLVertexFormatUShortNormalized && vx::ShortNormalized == MTLVertexFormatShortNormalized);
static_assert(MTLIndexTypeUInt16 == 0 && MTLIndexTypeUInt32 == 1);
namespace tx = d3d12mtl::mtltex;
static_assert(tx::Type1D == MTLTextureType1D && tx::Type1DArray == MTLTextureType1DArray && tx::Type2D == MTLTextureType2D);
static_assert(tx::Type2DArray == MTLTextureType2DArray && tx::Type2DMultisample == MTLTextureType2DMultisample);
static_assert(tx::TypeCube == MTLTextureTypeCube && tx::TypeCubeArray == MTLTextureTypeCubeArray && tx::Type3D == MTLTextureType3D);
static_assert(tx::Type2DMultisampleArray == MTLTextureType2DMultisampleArray);

namespace {
bool has_depth(MTLPixelFormat f);
bool has_stencil(MTLPixelFormat f);

// Metal Shader Converter's fixed bind points (metal_irconverter_runtime.h, 4.0.3).
constexpr NSUInteger kIRDescriptorHeapBindPoint = 0;
constexpr NSUInteger kIRSamplerHeapBindPoint = 1;
constexpr NSUInteger kIRArgumentBufferBindPoint = 2;
constexpr NSUInteger kIRArgumentBufferDrawArgumentsBindPoint = 4;
constexpr NSUInteger kIRArgumentBufferUniformsBindPoint = 5;
constexpr NSUInteger kIRVertexBufferBindPoint = 6;

// Bump allocator over the queue's upload chunks for one submit.
class Uploader {
public:
  explicit Uploader(Queue *q) : q_(q) {}
  ~Uploader() {
    for (id<MTLBuffer> b : used_) q_->chunks.push_back({b, q_->submits + 1}); // the submit in progress
  }
  // Like alloc, also giving the chunk and the offset in it (for copies out of upload memory).
  uint64_t alloc_in(uint64_t size, uint64_t align, void **cpu, id<MTLBuffer> *buf, uint64_t *off) {
    uint64_t gpu = alloc(size, align, cpu);
    *buf = cur_;
    *off = gpu - cur_.gpuAddress;
    return gpu;
  }
  // Returns the GPU address; *cpu receives the CPU pointer.
  uint64_t alloc(uint64_t size, uint64_t align, void **cpu) {
    offset_ = (offset_ + align - 1) & ~(align - 1);
    if (!cur_ || offset_ + size > cur_.length) {
      cur_ = q_->acquire_chunk(size);
      used_.push_back(cur_);
      offset_ = 0;
    }
    *cpu = (uint8_t *)cur_.contents + offset_;
    uint64_t gpu = cur_.gpuAddress + offset_;
    offset_ += size;
    return gpu;
  }

private:
  Queue *q_;
  id<MTLBuffer> cur_ = nil;
  uint64_t offset_ = 0;
  std::vector<id<MTLBuffer>> used_;
};

// ---- command stream replay ----

// What a submit did, for the GPU error log: counts and the pipelines used (D3D12MTL_TRACE_SYNC).
// Why each encoder of a command list began (D3D12MTL_PROFILE): 0 first of its list, 1 after an
// application barrier, then with no application barrier in between: 2 render->render, 3 render->compute,
// 4 compute->render, 5 compute->compute. Only 2-5 could drop the full queue barrier (narrow barriers).
std::atomic<uint32_t> g_enc_start[6];
std::atomic<uint32_t> g_lists_continued;
// Render-pass merge headroom (D3D12MTL_PROFILE): a list ended in a render pass and the next list's
// first pass has the same attachments with no clear and no application barrier before it.
std::atomic<uint32_t> g_render_list_ends, g_render_merge_candidates, g_render_lists_continued;
std::atomic<uint32_t> g_render_kept, g_render_not_kept_uav, g_render_block_op[64]; // why render passes did not continue // command lists that went on in the previous list's compute encoder
// D3D12MTL_LIST_MERGE=0: every command list ends its encoders (as before 2026-11-29).
bool list_merge() {
  static const bool on = !getenv("D3D12MTL_LIST_MERGE") || atoi(getenv("D3D12MTL_LIST_MERGE")) != 0;
  return on;
}
// D3D12MTL_LIST_MERGE=2: compute encoders only (render passes end with their list, as before).
bool render_list_merge() {
  static const bool on = list_merge() && !(getenv("D3D12MTL_LIST_MERGE") && atoi(getenv("D3D12MTL_LIST_MERGE")) == 2);
  return on;
}
// Store-action headroom (D3D12MTL_PROFILE): attachments stored at the end of a pass, and how many of
// those the same command list clears at the start of a later pass with no draw, dispatch or copy in
// between (a store nothing could read: it could have been DontCare).
std::atomic<uint32_t> g_att_stored, g_att_store_then_clear, g_att_store_then_clear_later;
bool profile_on();

struct SubmitSummary {
  uint32_t draws = 0, dispatches = 0, indirect = 0;
  uint32_t encoders = 0, render_encoders = 0, barriers = 0, ei_commands = 0, merged_barriers = 0;
  uint32_t deferred_clears = 0; // clears that became a render pass's load action
  std::vector<const Pipeline *> psos;
  void use(const Pipeline *p) {
    if (!p || psos.size() >= 64) return;
    if (!psos.empty() && psos.back() == p) return;
    if (std::find(psos.begin(), psos.end(), p) == psos.end()) psos.push_back(p);
  }
  std::string str() const {
    std::string s = std::to_string(draws) + " draws, " + std::to_string(dispatches) + " dispatches, " +
                    std::to_string(indirect) + " indirect; PSOs";
    for (const Pipeline *p : psos) s += " #" + std::to_string(p->id) + " " + p->name;
    return s;
  }
};


// ---- D3D12MTL_PEEK_DIR: per-render-pass statistics of one frame (debugging) ----
// Touch <dir>/trigger while the game runs: the next frame's render passes copy a crop of
// render target 0 to memory, and at the following present every pass is logged in order with
// its format, NaN/Inf count, mean and max, plus a thumbnail of the full-screen ones.
struct PeekEntry {
  Queue *q; uint64_t done_at; uint32_t seq;
  id<MTLBuffer> buf; MTLPixelFormat fmt; uint32_t w, h, bpr, full_w, full_h;
  std::string names;
};
std::mutex &peek_lock = *new std::mutex;
std::vector<PeekEntry> peek_entries;
std::atomic<bool> peek_active{false};
uint64_t peek_bytes = 0;
uint32_t peek_seq = 0;

// Memory the copies of one peeked frame may use (D3D12MTL_PEEK_MB, default 1536).
uint64_t peek_budget() {
  static const uint64_t mb = getenv("D3D12MTL_PEEK_MB") ? strtoull(getenv("D3D12MTL_PEEK_MB"), nullptr, 10) : 1536;
  return mb << 20;
}

const char *peek_dir() {
  static const char *d = getenv("D3D12MTL_PEEK_DIR");
  return d;
}
// D3D12MTL_PEEK_ONLY=<name>: only passes and dispatches whose pipeline names contain it.
std::string peek_filter; // from the trigger file's contents, else D3D12MTL_PEEK_ONLY
bool peek_wanted(const std::string &names, uint32_t width = 0) {
  static const char *env = getenv("D3D12MTL_PEEK_ONLY");
  const char *only = !peek_filter.empty() ? peek_filter.c_str() : env;
  if (!only) return true;
  for (const char *p = only; *p;) {
    const char *e = strchr(p, '|');
    std::string tok(p, e ? (size_t)(e - p) : strlen(p));
    if (tok == "@full" ? width >= 1400 : (!tok.empty() && names.find(tok) != std::string::npos)) return true;
    if (!e) break;
    p = e + 1;
  }
  return false;
}

static float h2f(uint16_t h) { __fp16 v; memcpy(&v, &h, 2); return (float)v; }
static float f11(uint32_t v, int mbits) {
  uint32_t m = v & ((1u << mbits) - 1), e = v >> mbits;
  if (e == 31) return m ? NAN : INFINITY;
  if (e == 0) return ldexpf((float)m, -14 - mbits);
  return ldexpf(1.0f + (float)m / (1 << mbits), (int)e - 15);
}

// Decodes one texel into up to 4 floats; returns the channel count, 0 if the format is unknown.
static int peek_texel(MTLPixelFormat f, const uint8_t *p, float *o) {
  switch (f) {
  case MTLPixelFormatRGBA16Float: for (int i = 0; i < 4; i++) o[i] = h2f(((const uint16_t *)p)[i]); return 4;
  case MTLPixelFormatRG16Float: for (int i = 0; i < 2; i++) o[i] = h2f(((const uint16_t *)p)[i]); return 2;
  case MTLPixelFormatR16Float: o[0] = h2f(*(const uint16_t *)p); return 1;
  case MTLPixelFormatRGBA32Float: memcpy(o, p, 16); return 4;
  case MTLPixelFormatRG32Float: memcpy(o, p, 8); return 2;
  case MTLPixelFormatR32Float: memcpy(o, p, 4); return 1;
  case MTLPixelFormatRG11B10Float: {
    uint32_t v; memcpy(&v, p, 4);
    o[0] = f11(v & 0x7ff, 6); o[1] = f11((v >> 11) & 0x7ff, 6); o[2] = f11(v >> 22, 5); return 3;
  }
  case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB:
    for (int i = 0; i < 4; i++) o[i] = p[i] / 255.0f; return 4;
  case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB:
    o[0] = p[2] / 255.0f; o[1] = p[1] / 255.0f; o[2] = p[0] / 255.0f; o[3] = p[3] / 255.0f; return 4;
  case MTLPixelFormatRGB10A2Unorm: {
    uint32_t v; memcpy(&v, p, 4);
    o[0] = (v & 1023) / 1023.0f; o[1] = ((v >> 10) & 1023) / 1023.0f; o[2] = ((v >> 20) & 1023) / 1023.0f; return 3;
  }
  case MTLPixelFormatR8Unorm: o[0] = p[0] / 255.0f; return 1;
  case MTLPixelFormatRG8Unorm: o[0] = p[0] / 255.0f; o[1] = p[1] / 255.0f; return 2;
  case MTLPixelFormatR32Uint: { uint32_t v; memcpy(&v, p, 4); o[0] = (float)v; return 1; }
  default: return 0;
  }
}

static uint32_t peek_bpp(MTLPixelFormat f) {
  switch (f) {
  case MTLPixelFormatRGBA32Float: return 16;
  case MTLPixelFormatRGBA16Float: case MTLPixelFormatRG32Float: return 8;
  case MTLPixelFormatR8Unorm: return 1;
  case MTLPixelFormatRG8Unorm: case MTLPixelFormatR16Float: return 2;
  case MTLPixelFormatRG16Float: case MTLPixelFormatR32Float: case MTLPixelFormatRG11B10Float:
  case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: case MTLPixelFormatBGRA8Unorm:
  case MTLPixelFormatBGRA8Unorm_sRGB: case MTLPixelFormatRGB10A2Unorm: case MTLPixelFormatR32Uint: return 4;
  default: return 0;
  }
}

// Called at every present: finishes a peeked frame, and arms the next one when triggered.
void peek_present_impl() {
  const char *dir = peek_dir();
  if (!dir) return;
  if (peek_active.exchange(false)) {
    std::vector<PeekEntry> list;
    { std::lock_guard<std::mutex> g(peek_lock); list.swap(peek_entries); peek_bytes = 0; }
    static int frame = 0;
    frame++;
    std::string logpath = std::string(dir) + "/peek" + std::to_string(frame) + ".txt";
    FILE *log = fopen(logpath.c_str(), "w");
    for (PeekEntry &e : list) {
      [e.q->timeline waitUntilSignaledValue:e.done_at timeoutMS:10000];
      const uint8_t *base = (const uint8_t *)e.buf.contents;
      if (e.fmt == MTLPixelFormatInvalid) {
        const uint64_t *u = (const uint64_t *)base;
        const float *f = (const float *)base;
        if (log)
          fprintf(log, "%4u %s: tables %#llx %#llx ids %#llx %#llx | t0 %gx%g centre %g %g %g quarter %g %g %g | u0 %gx%g centre %g %g %g\n",
                  e.seq, e.names.c_str(), (unsigned long long)u[0], (unsigned long long)u[1], (unsigned long long)u[2],
                  (unsigned long long)u[3], f[8], f[9], f[10], f[11], f[12], f[13], f[14], f[15], f[16], f[17], f[18], f[19], f[20]);
        e.q->device->remove(e.buf);
        continue;
      }
      uint32_t bpp = peek_bpp(e.fmt);
      double sum[4] = {0, 0, 0, 0}; float mx = -INFINITY; uint64_t nan = 0, inf = 0, n = 0; int ch = 0;
      for (uint32_t y = 0; y < e.h; y++)
        for (uint32_t x = 0; x < e.w; x++) {
          float o[4] = {0, 0, 0, 0};
          ch = peek_texel(e.fmt, base + (size_t)y * e.bpr + (size_t)x * bpp, o);
          for (int i = 0; i < ch; i++) {
            if (std::isnan(o[i])) { nan++; continue; }
            if (std::isinf(o[i])) { inf++; continue; }
            sum[i] += o[i]; mx = std::max(mx, o[i]);
          }
          n++;
        }
      if (log)
        fprintf(log, "%4u fmt %3lu %ux%u (crop %ux%u): nan %llu inf %llu mean %.4g %.4g %.4g %.4g max %.4g | %s\n", e.seq,
                (unsigned long)e.fmt, e.full_w, e.full_h, e.w, e.h, (unsigned long long)nan, (unsigned long long)inf,
                n ? sum[0] / n : 0, n ? sum[1] / n : 0, n ? sum[2] / n : 0, n ? sum[3] / n : 0, mx, e.names.c_str());
      if (e.full_w >= 640 && ch >= 1) {
        std::string path = std::string(dir) + "/f" + std::to_string(frame) + "_" + std::to_string(e.seq) + ".ppm";
        if (FILE *f = fopen(path.c_str(), "wb")) {
          uint32_t tw = e.w / 4, th = e.h / 4;
          fprintf(f, "P6\n%u %u\n255\n", tw, th);
          for (uint32_t y = 0; y < th; y++)
            for (uint32_t x = 0; x < tw; x++) {
              float o[4] = {0, 0, 0, 0};
              peek_texel(e.fmt, base + (size_t)(y * 4) * e.bpr + (size_t)(x * 4) * bpp, o);
              uint8_t px[3];
              for (int i = 0; i < 3; i++) {
                float v = ch == 1 ? o[0] : o[i];
                if (std::isnan(v)) { px[0] = 255; px[1] = 0; px[2] = 255; break; }
                v = v < 0 ? 0 : v / (1 + v) * 2; // compress HDR
                px[i] = (uint8_t)std::min(255.0f, v * 255);
              }
              fwrite(px, 1, 3, f);
            }
          fclose(f);
        }
      }
      e.q->device->remove(e.buf);
    }
    if (log) fclose(log);
    BLOG("peek: frame %d logged %zu render passes to %s", frame, list.size(), logpath.c_str());
  }
  std::string trig = std::string(dir) + "/trigger";
  if (access(trig.c_str(), F_OK) == 0) {
    peek_filter.clear();
    if (FILE *f = fopen(trig.c_str(), "r")) {
      char buf[512] = {0};
      size_t n = fread(buf, 1, sizeof(buf) - 1, f);
      fclose(f);
      while (n && (buf[n - 1] == '\n' || buf[n - 1] == ' ')) buf[--n] = 0;
      peek_filter = buf;
    }
    unlink(trig.c_str());
    peek_seq = 0;
    peek_active = true;
  }
}

bool sync_all();
std::atomic<uint32_t> g_pass_end_by[64];
// D3D12MTL_SKIP=<name>|<name>... (debugging): draws and dispatches of pipelines whose names contain
// one of them are skipped, to find which one keeps the GPU busy until a timeout.
bool skipped(const Pipeline *p) {
  static const char *env = getenv("D3D12MTL_SKIP");
  if (!env || !p) return false;
  for (const char *q = env; *q;) {
    const char *e = strchr(q, '|');
    std::string tok(q, e ? (size_t)(e - q) : strlen(q));
    // "=NAME": the whole entry name; otherwise any name containing the token.
    if (!tok.empty() && (tok[0] == '=' ? p->name == tok.substr(1) : p->name.find(tok) != std::string::npos)) return true;
    if (!e) break;
    q = e + 1;
  }
  return false;
}
// D3D12MTL_PASS_MERGE=1 (experiment, off by default): render passes go on across barriers that
// cannot touch their output. Measured: no gain in Expedition 33 (its splits are real target changes).
bool pass_merge() {
  static const bool on = getenv("D3D12MTL_PASS_MERGE") != nullptr;
  return on;
}
id<MTLComputePipelineState> probe_pipeline(Device *d);

// D3D12MTL_SSGI_VOXEL=1 (experimental): kernels of ssgi_voxel.inc and their persistent grid.
struct SsgiVoxel {
  id<MTLComputePipelineState> inject, resolve, down, gather, check;
  id<MTLBuffer> grid;      // 64^3 packed words
  id<MTLTexture> vox;      // 64^3 RGBA16F, 7 mips
  id<MTLTexture> dbg;      // diagnostics
  id<MTLTexture> own_gi, own_ao; // gather output, blitted into the pass's UAVs
  float voxel = 30.0f, gi_scale = 1.0f, ao_strength = 0.5f;
  uint32_t max_age = 120;
  uint32_t calls = 0, blits = 0, missed = 0;
  bool ok = false;
};
struct SsgiParams { // ssgi_voxel.inc Params
  uint64_t root, grid;
  uint32_t top[9];
  int32_t index[9];
  MTLResourceID vox_w, vox_r, vox_s;
  uint32_t out_w, out_h;
  float voxel, gi_scale;
  uint32_t max_age, lod;
  float ao_strength;
  uint32_t pad;
  MTLResourceID dbg_tex, own_gi, own_ao;
};
static_assert(sizeof(SsgiParams) == 168, "SsgiParams layout");
SsgiVoxel *ssgi_voxel(Device *d);
// D3D12MTL_SSGI_VOXEL diagnostics: resource ID -> description of the texture view.
bool ssgi_debug_views() { static const bool on = getenv("D3D12MTL_SSGI_VOXEL") != nullptr; return on; }
std::mutex &view_info_lock = *new std::mutex; // never destroyed (used until the process exits)
std::unordered_map<uint64_t, __weak id<MTLTexture>> &view_obj = *new std::unordered_map<uint64_t, __weak id<MTLTexture>>; // weak: views come and go every frame
void note_view(uint64_t rid, id<MTLTexture> v) {
  std::lock_guard<std::mutex> g(view_info_lock);
  view_obj[rid] = v;
}
std::string view_desc(uint64_t rid) {
  id<MTLTexture> v;
  {
    std::lock_guard<std::mutex> g(view_info_lock);
    auto it = view_obj.find(rid);
    if (it == view_obj.end() || !(v = it->second)) return "unknown id";
  }
  char b[200];
  snprintf(b, sizeof(b), "%lux%lu fmt %lu usage %#lx storage %lu", (unsigned long)v.width, (unsigned long)v.height,
           (unsigned long)v.pixelFormat, (unsigned long)v.usage, (unsigned long)v.storageMode);
  return b;
}
id<MTLTexture> view_object(uint64_t rid) {
  std::lock_guard<std::mutex> g(view_info_lock);
  auto it = view_obj.find(rid);
  return it == view_obj.end() ? nil : it->second;
}
std::string view_residency(Device *d, uint64_t rid) {
  id<MTLTexture> v;
  {
    std::lock_guard<std::mutex> g(view_info_lock);
    auto it = view_obj.find(rid);
    if (it == view_obj.end() || !(v = it->second)) return "?";
  }
  id<MTLTexture> t = v.parentTexture ? v.parentTexture : v;
  std::lock_guard<std::mutex> g(d->residency_lock);
  char b[160];
  snprintf(b, sizeof(b), "parent in set %d, heap %p in set %d, set size %llu", (int)[d->residency containsAllocation:t], (__bridge void *)t.heap,
           t.heap ? (int)[d->residency containsAllocation:t.heap] : -1, (unsigned long long)d->residency.allocationCount);
  return b;
}

id<MTLRenderPipelineState> clear_pipeline(Device *d, MTLPixelFormat format, NSUInteger samples);

// D3D12MTL_NANITE_CHECK=1 (debugging): Unreal 5's Nanite streaming reads its GPU page requests back
// ({count, pad, pad} then 12-byte {RuntimeResourceID, PageIndex << 3 | NumPages, Priority}) and does
// not range-check PageIndex in shipping builds: a garbage request crashes Expedition 33. Copies into
// CPU-visible buffers of 64 KB or more are scanned once the GPU has finished them; requests whose page
// index is implausible are logged with their neighbours.
// Experiment modes: 2 keeps the buffer referenced until the copy is done but reads nothing; 3 reads
// the requests without keeping a reference.
int nanite_check_mode() {
  static const int m = getenv("D3D12MTL_NANITE_CHECK") ? std::max(1, atoi(getenv("D3D12MTL_NANITE_CHECK"))) : 0;
  return m;
}
uint64_t nanite_mgr();
// Scan readbacks: asked for (D3D12MTL_NANITE_CHECK), or for a game with a known Nanite fix.
bool nanite_check() { return nanite_check_mode() != 0 || nanite_mgr() != 0; }
struct NaniteCopy { Queue *q; uint64_t submit; id<MTLBuffer> buf; const uint8_t *contents; uint64_t offset, size; };
std::mutex &nanite_lock = *new std::mutex;
std::vector<NaniteCopy> &nanite_copies = *new std::vector<NaniteCopy>;
void nanite_note_copy(Queue *q, id<MTLBuffer> dst, uint64_t offset, uint64_t size) {
  if (dst.storageMode != MTLStorageModeShared || size < 65536 || size % 12) return;
  std::lock_guard<std::mutex> g(nanite_lock);
  if (nanite_copies.size() < 256)
    nanite_copies.push_back({q, q->submits + 1, nanite_check_mode() == 3 ? nil : dst, (const uint8_t *)dst.contents, offset, size});
}
// D3D12MTL_NANITE_MGR=<address> (with the check on): the game's Nanite streaming manager, to check each
// request against the resource it names. Layout read from Expedition 33's code (UE 5.4): +0x10 resource
// table, +0x18 its size; 24-byte entries {FResources *, RuntimeResourceID, first page}; FResources +0x70
// page count, +0x88 root page count. Memory is read with vm_read_overwrite (a bad pointer fails, it
// does not crash).
template <class T> bool peek_mem(uint64_t addr, T *out) {
  vm_size_t got = 0;
  return addr && vm_read_overwrite(mach_task_self(), (vm_address_t)addr, sizeof(T), (vm_address_t)out, &got) == KERN_SUCCESS &&
         got == sizeof(T);
}
// Games whose Nanite streaming manager we know (address of the global object, and code bytes that must
// match, so another build of the game leaves the fix off). Expedition 33: the request processing at
// 0x143B7FE00 starts "mov rdx, [rcx+0x540]; mov rbp, rcx; mov ecx, 0x3FFFF; cmp [rdx], ecx; cmovb ecx,
// [rdx]; test ecx, ecx" (the mapped readback, the request count clamp).
// Addresses are RVAs from the executable's load address: Wine maps it at its preferred 0x140000000
// only when that range is free, and some runs it was not (the fix then stayed off).
struct NaniteProfile { const char *game; uint64_t code; uint8_t bytes[22]; uint64_t mgr; };
extern std::atomic<uint64_t> g_exe_base;
const NaniteProfile kNaniteProfiles[] = {
    {"Clair Obscur: Expedition 33 (Steam build of 2026-11)", 0x3b7fe08,
     {0x48, 0x8b, 0x91, 0x40, 0x05, 0x00, 0x00, 0x48, 0x8b, 0xe9, 0xb9, 0xff, 0xff, 0x03, 0x00, 0x39, 0x0a, 0x0f, 0x42, 0x0a, 0x85, 0xc9},
     0x94d3968},
};
// D3D12MTL_NANITE_MGR=<hex> names the manager by hand; D3D12MTL_NANITE_FIX=0 turns the known-game fix off.
uint64_t nanite_mgr() {
  // Checked again every half second for the first minutes until it matches: the first call comes
  // early (the first queue signal), and a failed check must not turn the fix off for the session.
  static std::atomic<uint64_t> found{0};
  static std::atomic<int> tries{0};
  static std::atomic<double> last{0};
  uint64_t f = found.load(std::memory_order_relaxed);
  if (f) return f;
  if (tries.load(std::memory_order_relaxed) > 600) return 0; // five minutes: not a known game
  double now = CACurrentMediaTime();
  if (now - last.load() < 0.5) return 0;
  last = now;
  int t = tries++;
  uint64_t a = [t]() -> uint64_t {
    if (const char *e = getenv("D3D12MTL_NANITE_MGR")) return (uint64_t)strtoull(e, nullptr, 16);
    if (const char *e = getenv("D3D12MTL_NANITE_FIX"); e && e[0] == '0') return (uint64_t)0;
    const uint64_t base = g_exe_base.load();
    if (!base) return (uint64_t)0; // not known yet (the device reports it)
    for (const NaniteProfile &p : kNaniteProfiles) {
      uint8_t got[sizeof(p.bytes)] = {};
      vm_size_t n = 0;
      kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)(base + p.code), sizeof(got), (vm_address_t)got, &n);
      if (kr != KERN_SUCCESS || n != sizeof(got) || memcmp(got, p.bytes, sizeof(got))) {
        if (kr == KERN_SUCCESS && got[0] == p.bytes[0] && got[1] == p.bytes[1])
          if (t < 3) BERR("Nanite request filter: %s's code at %#llx differs (another build?): left off", p.game, (unsigned long long)(base + p.code));
        continue;
      }
      BLOG("Nanite request filter on for %s (executable at %#llx): out-of-range page requests are dropped before the game "
           "reads them", p.game, (unsigned long long)base);
      return base + p.mgr;
    }
    return (uint64_t)0;
  }();
  if (a) found = a;
  else if (t == 0 && !getenv("D3D12MTL_NANITE_MGR")) {
    uint8_t got[4] = {};
    vm_size_t n = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)(g_exe_base.load() + kNaniteProfiles[0].code), 4,
                                         (vm_address_t)got, &n);
    BLOG("Nanite request filter: no known game yet (executable at %#llx; read %d: %02x %02x %02x %02x)",
         (unsigned long long)g_exe_base.load(), kr, got[0], got[1], got[2], got[3]);
  }
  return a;
}
// The game's resource table, read once per scan (one vm_read for the table, one per resource seen):
// a read per request cost ~20 ms a frame on the path of the game's fences.
struct NaniteTable {
  struct Entry { uint64_t res; uint32_t id, base; uint64_t more; }; // 24 bytes, as the game's
  static_assert(sizeof(Entry) == 24, "the game's resource table entry");
  std::vector<Entry> entries;
  std::unordered_map<uint32_t, int64_t> pages;
  bool ok = false;
  void load() {
    entries.clear();
    pages.clear();
    uint64_t mgr = nanite_mgr(), table = 0;
    uint32_t n = 0;
    ok = peek_mem(mgr + 0x10, &table) && peek_mem(mgr + 0x18, &n) && n <= 0x20000;
    if (!ok || !n) return;
    entries.resize(n);
    vm_size_t got = 0;
    ok = vm_read_overwrite(mach_task_self(), (vm_address_t)table, n * sizeof(Entry), (vm_address_t)entries.data(), &got) ==
             KERN_SUCCESS && got == n * sizeof(Entry);
  }
  // Page count of a resource, or -1 when the request's ID names none (stale), -2 when unreadable.
  int64_t page_count(uint32_t id) {
    if (!ok) return -2;
    uint32_t slot = id & 0x1ffff;
    if (slot >= entries.size()) return -1;
    const Entry &e = entries[slot];
    if (e.id != id || !e.res) return -1;
    auto it = pages.find(id);
    if (it != pages.end()) return it->second;
    uint32_t n = 0;
    int64_t r = peek_mem(e.res + 0x70, &n) ? (int64_t)n : -2;
    pages[id] = r;
    return r;
  }
};
NaniteTable &nanite_table = *new NaniteTable; // under nanite_lock
int64_t nanite_pages(uint32_t id) { return nanite_table.page_count(id); }

// A readback copy of this queue's that has been submitted but not filtered yet.
bool nanite_pending(Queue *q) {
  std::lock_guard<std::mutex> g(nanite_lock);
  for (const NaniteCopy &c : nanite_copies)
    if (c.q == q && c.submit <= q->submits) return true;
  return false;
}

void nanite_scan_done() {
  std::lock_guard<std::mutex> g(nanite_lock);
  static uint64_t scans, bad_total, defused_total;
  for (size_t i = 0; i < nanite_copies.size();) {
    NaniteCopy &c = nanite_copies[i];
    if (c.q->timeline.signaledValue < c.submit) { i++; continue; }
    if (nanite_mgr()) nanite_table.load();
    const uint32_t *w = (const uint32_t *)(c.contents + c.offset);
    uint32_t count = nanite_check_mode() == 2 ? 0 : std::min<uint32_t>(w[0], (uint32_t)(c.size / 12) - 1);
    uint32_t bad = 0, zero_pages = 0, stale = 0, same = 0;
    // Slots that hold exactly what they held at the previous scan of this buffer were not written
    // this time (priorities change every frame): with the counter counting them, two lanes shared a slot.
    static std::map<const void *, std::vector<uint32_t>> &prev = *new std::map<const void *, std::vector<uint32_t>>;
    std::vector<uint32_t> &pv = prev[c.contents + c.offset];
    for (uint32_t k = 0; k < count; k++) {
      const uint32_t *e = w + 3 + k * 3;
      if (e[0] == 0xffffffffu) continue;
      uint32_t page = e[1] >> 3, num = e[1] & 7;
      if (num == 0) zero_pages++;
      if (pv.size() >= (size_t)(k + 2) * 3 && !memcmp(&pv[(k + 1) * 3], e, 12)) same++; // (a still camera repeats them too)
      int64_t pages = nanite_mgr() ? nanite_pages(e[0]) : -3;
      if (pages == -1) stale++;
      if (page > (1u << 16) || (pages >= 0 && page + std::max(num, 1u) > pages)) {
        if (bad_total + bad < 40) {
          const uint32_t *p = k ? e - 3 : e;
          BERR("nanite check: submit %llu buffer %p+%llu count %u: request %u = {id %#x, page %u, pages %u, prio %#x} "
               "for a resource of %lld pages; "
               "previous {%#x %#x %#x}; header {%#x %#x %#x}",
               (unsigned long long)c.submit, (__bridge void *)c.buf, (unsigned long long)c.offset, w[0], k, e[0], page, num, e[2], (long long)pages,
               p[0], p[1], p[2], w[0], w[1], w[2]);
        }
        // Another request with the same page field: the lane this record's page index came from.
        for (uint32_t j = 0; j < count && bad_total + bad < 40; j++) {
          const uint32_t *f = w + 3 + j * 3;
          if (j != k && f[1] == e[1])
            BERR("nanite check:   same page field in request %u: {id %#x, prio %#x}, resource of %lld pages", j, f[0], f[2],
                 nanite_mgr() ? (long long)nanite_pages(f[0]) : -3ll);
        }
        bad++;
        // Defuse it: Unreal skips requests whose resource ID is ~0 (its own "no request" value).
        if (pages >= 0) const_cast<uint32_t *>(e)[0] = 0xffffffffu, defused_total++;
      }
    }
    pv.assign(w, w + 3 * (size_t)(count + 1));
    bad_total += bad;
    if (++scans % 500 == 1 || bad)
      BLOG("nanite check: %llu scans, last: %u requests, %u implausible, %u with no pages, %u for unknown resources, %u unchanged "
           "slots (size %llu)", (unsigned long long)scans, count, bad, zero_pages, stale, same, (unsigned long long)c.size);
    nanite_copies.erase(nanite_copies.begin() + (long)i);
  }
}

std::atomic<uint64_t> g_ei_unhoisted{0};
std::atomic<uint64_t> g_fill_n{0}, g_fill_bytes{0}, g_fill_cpu{0}; // FILL_U64 (query resolves): count, bytes // indirect draws whose pre-pass got an encoder of its own
constexpr uint32_t kTsCap = 4096; // the most a counter heap may hold on M1
thread_local std::vector<uint32_t> t_ts_pending;
bool pass_profile_on(Queue *) {
  return live_value("D3D12MTL_PASS_PROFILE", 0) != 0;
}

class Replayer {
public:
  Replayer(Queue *q, id<MTL4CommandBuffer> cb, Uploader &up, SubmitSummary *sum = nullptr)
      : sum_(sum ? sum : &own_sum_), queue_(q), cb_(cb), up_(up) {
    if (tsprof_) ts_mark("start");
  }
  // Pass profile: a timestamp after each encoder (cb level), labelled with what ran in it; the
  // indices go to the next commit on this thread (pass_profile_take).
  const bool tsprof_ = pass_profile_on(nullptr);
  std::string ts_what_;
  uint64_t ts_ops_ = 0; // command ops replayed while this encoder was open
  void ts_mark(const std::string &label) {
    Queue *q = queue_;
    if (q->ts_failed) return;
    if (!q->ts_heap) {
      MTL4CounterHeapDescriptor *hd = [MTL4CounterHeapDescriptor new];
      hd.type = MTL4CounterHeapTypeTimestamp;
      hd.count = kTsCap;
      NSError *err = nil;
      q->ts_heap = [q->device->mtl newCounterHeapWithDescriptor:hd error:&err];
      q->ts_labels.assign(kTsCap, std::string());
      if (!q->ts_heap) { BERR("pass profile: no counter heap (%s)", err.localizedDescription.UTF8String); q->ts_failed = true; return; }
    }
    const uint32_t i = q->ts_next++ % kTsCap;
    q->ts_labels[i] = label;
    [cb_ writeTimestampIntoHeap:q->ts_heap atIndex:i];
    t_ts_pending.push_back(i);
  }
  // Chunked commits (D3D12MTL_CHUNK_US, see queue_submit): between encoders, once this much CPU time
  // went into the command buffer, `flush` commits it and returns a new one, so the GPU starts on
  // that work while the rest of the submit is still being encoded.
  std::function<id<MTL4CommandBuffer>(id<MTL4CommandBuffer>)> flush;
  id<MTL4CommandBuffer> command_buffer() const { return cb_; }
  double chunk_us = -1, chunk_t0 = 0, chunk_adapt = -1;
  uint32_t chunk_encoders = 0;
  SubmitSummary own_sum_;
  SubmitSummary *sum_;
  uint32_t noattach_w_ = 0, noattach_h_ = 0; // current pass has no attachments: its size

  // keep_compute: another command list of the same submit follows; a compute encoder still open at
  // the end stays open for it (see below).
  // Whether a command list can go on in the render pass the previous list left open: before its first
  // draw it only sets state, binds exactly the same targets, and has no barrier, clear, copy, dispatch
  // or ExecuteIndirect (whose pre-pass would end the pass anyway).
  bool list_continues_pass(const uint8_t *p, const uint8_t *end) const {
    bool targets = false;
    while (p < end) {
      auto *h = reinterpret_cast<const d3dmtl_cmd_header *>(p);
      if (h->size < sizeof(*h) || p + h->size > end) return false;
      switch (h->op) {
      case D3DMTL_CMD_SET_RENDER_TARGETS:
        if (!same_targets(*reinterpret_cast<const d3dmtl_cmd_set_render_targets *>(h), gfx_.rts)) { g_render_block_op[63]++; return false; }
        targets = true;
        break;
      case D3DMTL_CMD_SET_PSO: case D3DMTL_CMD_SET_VIEWPORTS: case D3DMTL_CMD_SET_SCISSORS: case D3DMTL_CMD_SET_ROOT_ARGS:
      case D3DMTL_CMD_SET_DESCRIPTOR_HEAPS: case D3DMTL_CMD_SET_COMPUTE_PSO: case D3DMTL_CMD_SET_COMPUTE_ROOT_ARGS:
      case D3DMTL_CMD_SET_INDEX_BUFFER: case D3DMTL_CMD_SET_VERTEX_BUFFERS: case D3DMTL_CMD_SET_BLEND_FACTOR:
      case D3DMTL_CMD_SET_STENCIL_REF:
        break;
      case D3DMTL_CMD_DRAW: case D3DMTL_CMD_DRAW_INDEXED:
        if (!targets) g_render_block_op[62]++;
        return targets;
      default:
        g_render_block_op[std::min<uint32_t>(h->op, 61)]++;
        return false;
      }
      p += h->size;
    }
    return false;
  }

  void stream(const uint8_t *p, uint64_t size, bool keep_compute = false) {
    // A render pass left open by the previous list of this submit goes on when this list just draws
    // into the same targets: no tile store and reload of every attachment, no new encoder. Draws of
    // one pass are ordered in submission (raster) order, and nothing ran between the two lists; the
    // previous pass wrote no UAV (else it was ended). Lies of P: ~7 such list boundaries a frame.
    bool cont_render = false;
    if (kind_ == Kind::Render) {
      cont_render = list_continues_pass(p, p + size);
      if (cont_render) {
        g_render_lists_continued++;
        static std::atomic<bool> logged{false};
        if (!logged.exchange(true)) BLOG("command lists now continue a render pass across lists of one submit");
      }
      else end_encoder();
    }
    const d3dmtl_cmd_set_render_targets kept_rts = gfx_.rts;
    // A compute encoder left open by the previous list of this submit goes on: an in-encoder barrier
    // orders this list after all of it, and everything before that encoder was ordered by the queue
    // barrier it began with. Starting a new encoder instead costs ~20-25 us of GPU time on M1
    // (tests/bench/encoder_bench.mm); Expedition 33 starts about 50 lists a frame.
    if (kind_ == Kind::Compute) {
      const MTLStages st = MTLStageDispatch | MTLStageBlit;
      [compute_ barrierAfterEncoderStages:st beforeEncoderStages:st visibilityOptions:MTL4VisibilityOptionDevice];
      sum_->barriers++;
      if (g_lists_continued++ == 0) BLOG("command lists now continue a compute encoder across lists of one submit");
    }
    encoders_ = 0;
    // D3D12 makes resource states decay/promote at ExecuteCommandLists boundaries; every
    // command list starts with a full barrier against earlier work on the queue. Coarse but
    // correct; refined in M5. Graphics state does not carry over between command lists.
    pending_after_ = MTLStageAll;
    pending_before_ = MTLStageAll;
    pending_vis_ = MTL4VisibilityOptionDevice;
    gfx_ = {};
    cmp_ = {};
    heaps_ = {};
    if (cont_render) {
      gfx_.rts = kept_rts;
      gfx_.rts_dirty = false;
      continuing_pass_ = true; // SET_RENDER_TARGETS with the same targets keeps the pass
    }

    const uint8_t *end = p + size;
    while (p < end) {
      auto *h = reinterpret_cast<const d3dmtl_cmd_header *>(p);
      if (h->size < sizeof(*h) || p + h->size > end) {
        BERR("corrupt command stream (op %u size %u)", h->op, h->size);
        break;
      }
      next_ = p + h->size;
      end_ = end;
      cur_op_ = h->op;
      if (tsprof_ && h->op < 64) ts_ops_ |= 1ull << h->op;
      dispatch(h);
      p += h->size;
      if (chunk_us >= 0 && kind_ == Kind::None && sum_->encoders != chunk_encoders) {
        const double now = CACurrentMediaTime();
        // D3D12MTL_CHUNK_ADAPT=n (live): flush only while at most n command buffers of this queue
        // are still unfinished, so a busy GPU gets bigger chunks (fewer command buffer boundaries).
        if ((now - chunk_t0) * 1e6 >= chunk_us &&
            (chunk_adapt < 0 || queue_->commits_issued.load() - queue_->commits_done.load() <= (uint64_t)chunk_adapt)) {
          cb_ = flush(cb_);
          if (tsprof_) ts_mark("start");
          chunk_t0 = now;
          chunk_encoders = sum_->encoders;
        }
      }
    }
    flush_clears();
    if (profile_on()) {
      last_list_render_ = kind_ == Kind::Render;
      if (last_list_render_) { last_list_rts_ = gfx_.rts; g_render_list_ends++; }
    }
    const bool keep = keep_compute && list_merge() &&
                      (kind_ == Kind::Compute || (kind_ == Kind::Render && render_list_merge() && !pass_uav_ && (gfx_.rts.num_rts || gfx_.rts.dsv.texture)));
    if (profile_on() && kind_ == Kind::Render && keep_compute) (keep ? g_render_kept : g_render_not_kept_uav)++;
    if (!keep) end_encoder();
  }

private:
  enum class Kind { None, Compute, Render };

  struct GfxState {
    GraphicsPipeline *pso = nullptr;
    d3dmtl_cmd_set_pso pso_cmd = {};
    d3dmtl_cmd_set_render_targets rts = {};
    d3dmtl_cmd_set_viewports vps = {};
    d3dmtl_cmd_set_scissors scs = {};
    uint64_t root_args = 0;     // GPU address of the current top-level argument buffer copy
    uint32_t root_size = 16;
    bool pso_dirty = false, rts_dirty = true, vps_dirty = true, scs_dirty = true;
    d3dmtl_cmd_set_index_buffer ib = {};
    d3dmtl_vertex_buffer vbs[D3DMTL_MAX_VERTEX_BUFFERS] = {};
    float blend[4] = {0, 0, 0, 0};
    uint32_t stencil_ref = 0;
    bool dyn_dirty = true;      // blend factor + stencil reference
  };
  struct ComputeState {
    Pipeline *pso = nullptr;
    uint64_t root_args = 0;
    uint32_t root_size = 16;
    bool pso_dirty = false;
  };

  void dispatch(const d3dmtl_cmd_header *h) {
    switch (h->op) { // work that could read an attachment stored earlier
    case D3DMTL_CMD_DRAW: case D3DMTL_CMD_DRAW_INDEXED: case D3DMTL_CMD_DISPATCH: case D3DMTL_CMD_EXECUTE_INDIRECT:
    case D3DMTL_CMD_COPY_BUFFER: case D3DMTL_CMD_COPY_TEX_TO_BUF: case D3DMTL_CMD_COPY_BUF_TO_TEX:
    case D3DMTL_CMD_COPY_TEX_TO_TEX: case D3DMTL_CMD_RESOLVE: case D3DMTL_CMD_METALFX_INTERPOLATE: work_stamp_++; break;
    case D3DMTL_CMD_CLEAR_RTV: case D3DMTL_CMD_CLEAR_DSV:
      if (profile_on() && !stored_.empty()) { // a whole clear of a stored attachment
        void *t = h->op == D3DMTL_CMD_CLEAR_RTV ? (void *)(uintptr_t)reinterpret_cast<const d3dmtl_cmd_clear_rtv *>(h)->texture
                                                : (void *)(uintptr_t)reinterpret_cast<const d3dmtl_cmd_clear_dsv *>(h)->dsv.texture;
        auto it = stored_.find(t);
        if (it != stored_.end()) {
          (it->second == work_stamp_ ? g_att_store_then_clear : g_att_store_then_clear_later)++;
          stored_.erase(it);
        }
      }
      break;
    default: break;
    }
    if (!pclears_.empty() && !keeps_pending_clears(h)) flush_clears();
    switch (h->op) {
    case D3DMTL_CMD_BARRIER: {
      auto *c = reinterpret_cast<const d3dmtl_cmd_barrier *>(h);
      app_barrier_ = true;
      // A barrier inside the current encoder orders its earlier and later commands; work of
      // earlier encoders is already ordered by the queue barrier every encoder starts with.
      // Ending the encoder instead (as before) cost a render pass's tile load/store and a full
      // GPU drain per D3D12 barrier.
      // Inside a render pass, a barrier that cannot touch the pass's own output (no bound
      // attachment, no UAV, and no draw of this pass wrote a UAV) only orders work of earlier
      // encoders, which the barrier the pass began with already waited for: the pass goes on
      // instead of ending. Only with D3D12MTL_PASS_MERGE=1 (see pass_merge).
      if (kind_ == Kind::Render && pass_merge() && !(c->flags & D3DMTL_BARRIER_PASS_HAZARD) && !pass_uav_) {
        sum_->merged_barriers++;
        break;
      }
      if (kind_ == Kind::Compute) {
        const MTLStages st = MTLStageDispatch | MTLStageBlit;
        [compute_ barrierAfterEncoderStages:st beforeEncoderStages:st visibilityOptions:MTL4VisibilityOptionDevice];
        sum_->barriers++;
        // An encoder barrier orders this encoder only: later encoders (a render pass sampling
        // what these dispatches wrote) must still start with a queue barrier. Without it Metal
        // runs them concurrently and they read the texture before it is written.
        pending_after_ |= (MTLStages)c->after_stages | st;
        pending_before_ |= (MTLStages)c->before_stages;
        pending_vis_ |= (MTL4VisibilityOptions)c->visibility | MTL4VisibilityOptionDevice;
      } else {
        // Render passes: Metal cannot wait for fragment work inside a pass (tile-based GPUs), so
        // the pass ends and the next encoder starts with the barrier.
        end_encoder();
        pending_after_ |= (MTLStages)c->after_stages;
        pending_before_ |= (MTLStages)c->before_stages;
        pending_vis_ |= (MTL4VisibilityOptions)c->visibility;
      }
      break;
    }
    case D3DMTL_CMD_CLEAR_RTV: clear_rtv(reinterpret_cast<const d3dmtl_cmd_clear_rtv *>(h)); break;
    case D3DMTL_CMD_COPY_BUFFER: {
      if (tsprof_ && ts_what_.find("copy buffer") == std::string::npos) ts_what_ += " copy buffer";
      auto *c = reinterpret_cast<const d3dmtl_cmd_copy_buffer *>(h);
      if (nanite_check()) nanite_note_copy(queue_, borrow<id<MTLBuffer>>(c->dst), c->dst_offset, c->size);
      [compute() copyFromBuffer:borrow<id<MTLBuffer>>(c->src) sourceOffset:c->src_offset
                       toBuffer:borrow<id<MTLBuffer>>(c->dst) destinationOffset:c->dst_offset size:c->size];
      break;
    }
    case D3DMTL_CMD_COPY_TEX_TO_BUF: {
      if (tsprof_ && ts_what_.find("copy tex->buf") == std::string::npos) ts_what_ += " copy tex->buf";
      auto *c = reinterpret_cast<const d3dmtl_cmd_copy_tex_buf *>(h);
      [compute() copyFromTexture:borrow<id<MTLTexture>>(c->texture) sourceSlice:c->slice sourceLevel:c->level
                    sourceOrigin:MTLOriginMake(c->x, c->y, c->z) sourceSize:MTLSizeMake(c->width, c->height, c->depth)
                        toBuffer:borrow<id<MTLBuffer>>(c->buffer) destinationOffset:c->buffer_offset
          destinationBytesPerRow:c->bytes_per_row destinationBytesPerImage:c->bytes_per_image];
      break;
    }
    case D3DMTL_CMD_COPY_BUF_TO_TEX: {
      if (tsprof_ && ts_what_.find("copy buf->tex") == std::string::npos) ts_what_ += " copy buf->tex";
      auto *c = reinterpret_cast<const d3dmtl_cmd_copy_tex_buf *>(h);
      [compute() copyFromBuffer:borrow<id<MTLBuffer>>(c->buffer) sourceOffset:c->buffer_offset
              sourceBytesPerRow:c->bytes_per_row sourceBytesPerImage:c->bytes_per_image
                     sourceSize:MTLSizeMake(c->width, c->height, c->depth)
                      toTexture:borrow<id<MTLTexture>>(c->texture) destinationSlice:c->slice
               destinationLevel:c->level destinationOrigin:MTLOriginMake(c->x, c->y, c->z)];
      break;
    }
    case D3DMTL_CMD_COPY_TEX_TO_TEX: {
      if (tsprof_ && ts_what_.find("copy tex->tex") == std::string::npos) ts_what_ += " copy tex->tex";
      auto *c = reinterpret_cast<const d3dmtl_cmd_copy_tex_tex *>(h);
      [compute() copyFromTexture:borrow<id<MTLTexture>>(c->src) sourceSlice:c->src_slice sourceLevel:c->src_level
                    sourceOrigin:MTLOriginMake(c->src_x, c->src_y, c->src_z)
                      sourceSize:MTLSizeMake(c->width, c->height, c->depth)
                       toTexture:borrow<id<MTLTexture>>(c->dst) destinationSlice:c->dst_slice
                destinationLevel:c->dst_level destinationOrigin:MTLOriginMake(c->dst_x, c->dst_y, c->dst_z)];
      break;
    }
    case D3DMTL_CMD_RESOLVE: resolve(reinterpret_cast<const d3dmtl_cmd_resolve *>(h)); break;
    case D3DMTL_CMD_SET_PSO: {
      auto *c = reinterpret_cast<const d3dmtl_cmd_set_pso *>(h);
      gfx_.pso = reinterpret_cast<GraphicsPipeline *>((uintptr_t)c->pso);
      // A pipeline still compiling in the background (D3D12MTL_ASYNC_PSO): wait for it, or in mode 2
      // keep the proxy (a placeholder: draws skipped) when it writes no UAV.
      if (gfx_.pso && gfx_.pso->async) gfx_.pso = resolve_pso(gfx_.pso, !gfx_.pso->writes_uav);
      gfx_.pso_cmd = *c;
      gfx_.pso_dirty = true;
      break;
    }
    case D3DMTL_CMD_SET_RENDER_TARGETS: {
      auto *c = reinterpret_cast<const d3dmtl_cmd_set_render_targets *>(h);
      // The same targets again while their pass is open: nothing changes (see the barrier case)
      if (kind_ == Kind::Render && !gfx_.rts_dirty && (pass_merge() || continuing_pass_) && same_targets(*c, gfx_.rts)) break;
      gfx_.rts = *c;
      gfx_.rts_dirty = true;
      break;
    }
    case D3DMTL_CMD_SET_VIEWPORTS:
      gfx_.vps = *reinterpret_cast<const d3dmtl_cmd_set_viewports *>(h);
      if (noattach_w_) {
        uint32_t w = 0, hh = 0;
        noattach_size(&w, &hh);
        if (w > noattach_w_ || hh > noattach_h_) gfx_.rts_dirty = true;
      }
      gfx_.vps_dirty = true;
      break;
    case D3DMTL_CMD_SET_SCISSORS:
      gfx_.scs = *reinterpret_cast<const d3dmtl_cmd_set_scissors *>(h);
      gfx_.scs_dirty = true;
      break;
    case D3DMTL_CMD_SET_ROOT_ARGS: {
      auto *c = reinterpret_cast<const d3dmtl_cmd_set_root_args *>(h);
      void *cpu = nullptr;
      gfx_.root_size = (std::max<uint32_t>(c->size, 16) + 15) & ~15u;
      gfx_.root_args = up_.alloc(gfx_.root_size, 16, &cpu);
      memset(cpu, 0, gfx_.root_size);
      memcpy(cpu, c + 1, c->size);
      break;
    }
    case D3DMTL_CMD_DRAW: draw(reinterpret_cast<const d3dmtl_cmd_draw *>(h), nullptr); break;
    case D3DMTL_CMD_SET_DESCRIPTOR_HEAPS:
      heaps_ = *reinterpret_cast<const d3dmtl_cmd_set_descriptor_heaps *>(h);
      break;
    case D3DMTL_CMD_SET_COMPUTE_PSO:
      cmp_.pso = reinterpret_cast<Pipeline *>((uintptr_t)reinterpret_cast<const d3dmtl_cmd_set_compute_pso *>(h)->pso);
      if (cmp_.pso && cmp_.pso->async) cmp_.pso = resolve_pso(cmp_.pso, false); // dispatches are never skipped
      cmp_.pso_dirty = true;
      break;
    case D3DMTL_CMD_SET_COMPUTE_ROOT_ARGS: {
      auto *c = reinterpret_cast<const d3dmtl_cmd_set_root_args *>(h);
      void *cpu = nullptr;
      cmp_.root_size = (std::max<uint32_t>(c->size, 16) + 15) & ~15u;
      cmp_.root_args = up_.alloc(cmp_.root_size, 16, &cpu);
      memset(cpu, 0, cmp_.root_size);
      memcpy(cpu, c + 1, c->size);
      break;
    }
    case D3DMTL_CMD_DISPATCH: dispatch_compute(reinterpret_cast<const d3dmtl_cmd_dispatch *>(h)); break;
    case D3DMTL_CMD_SET_INDEX_BUFFER:
      gfx_.ib = *reinterpret_cast<const d3dmtl_cmd_set_index_buffer *>(h);
      break;
    case D3DMTL_CMD_SET_VERTEX_BUFFERS: {
      auto *c = reinterpret_cast<const d3dmtl_cmd_set_vertex_buffers *>(h);
      for (uint32_t i = 0; i < c->count && c->start + i < D3DMTL_MAX_VERTEX_BUFFERS; i++) gfx_.vbs[c->start + i] = c->vb[i];
      break;
    }
    case D3DMTL_CMD_SET_BLEND_FACTOR:
      memcpy(gfx_.blend, reinterpret_cast<const d3dmtl_cmd_set_blend_factor *>(h)->rgba, sizeof(gfx_.blend));
      gfx_.dyn_dirty = true;
      break;
    case D3DMTL_CMD_SET_STENCIL_REF:
      gfx_.stencil_ref = reinterpret_cast<const d3dmtl_cmd_set_stencil_ref *>(h)->ref;
      gfx_.dyn_dirty = true;
      break;
    case D3DMTL_CMD_CLEAR_DSV: clear_dsv(reinterpret_cast<const d3dmtl_cmd_clear_dsv *>(h)); break;
    case D3DMTL_CMD_DRAW_INDEXED: draw(nullptr, reinterpret_cast<const d3dmtl_cmd_draw_indexed *>(h)); break;
    case D3DMTL_CMD_EXECUTE_INDIRECT: execute_indirect(reinterpret_cast<const d3dmtl_cmd_execute_indirect *>(h)); break;
    case D3DMTL_CMD_FILL_U64: {
      auto *c = reinterpret_cast<const d3dmtl_cmd_fill_u64 *>(h);
      if (!c->count || c->stride < 8) break;
      g_fill_n++;
      g_fill_bytes += (uint64_t)c->count * c->stride;
      // A readback (CPU-visible) destination is written here instead (D3DMTL_FILL_CPU, live,
      // default 1): the values do not come from the GPU (constant occlusion results, CPU-clock
      // timestamps), and a GPU copy between render passes cost an encoder and a full queue
      // barrier each (~53 resolves, 12 encoders, ~1.2 ms of GPU a frame in Expedition 33).
      if (fill_cpu_) {
        id<MTLBuffer> dst = borrow<id<MTLBuffer>>(c->dst);
        if (dst.storageMode == MTLStorageModeShared && c->dst_offset + (uint64_t)c->count * c->stride <= dst.length) {
          uint8_t *p8 = static_cast<uint8_t *>(dst.contents) + c->dst_offset;
          memset(p8, 0, (size_t)c->count * c->stride);
          for (uint32_t i = 0; i < c->count; i++) {
            uint64_t v = c->value + i * c->step;
            memcpy(p8 + (size_t)i * c->stride, &v, 8);
          }
          g_fill_cpu++;
          break;
        }
      }
      void *cpu = nullptr;
      id<MTLBuffer> buf = nil;
      uint64_t off = 0;
      up_.alloc_in((uint64_t)c->count * c->stride, 16, &cpu, &buf, &off);
      memset(cpu, 0, (size_t)c->count * c->stride);
      for (uint32_t i = 0; i < c->count; i++) {
        uint64_t v = c->value + i * c->step;
        memcpy(static_cast<uint8_t *>(cpu) + (size_t)i * c->stride, &v, 8);
      }
      [compute() copyFromBuffer:buf sourceOffset:off toBuffer:borrow<id<MTLBuffer>>(c->dst) destinationOffset:c->dst_offset
                           size:(uint64_t)c->count * c->stride];
      break;
    }
    case D3DMTL_CMD_WRITE_IMMEDIATE: {
      auto *c = reinterpret_cast<const d3dmtl_cmd_write_immediate *>(h);
      if (!c->count) break;
      void *cpu;
      uint64_t base = up_.alloc(sizeof(d3dmtl_write_immediate) * c->count + 16, 16, &cpu);
      memcpy(cpu, c + 1, sizeof(d3dmtl_write_immediate) * c->count);
      uint32_t *n = reinterpret_cast<uint32_t *>(static_cast<uint8_t *>(cpu) + sizeof(d3dmtl_write_immediate) * c->count);
      *n = c->count;
      flush_clears();
      end_encoder();
      id<MTL4ComputeCommandEncoder> enc = [cb_ computeCommandEncoder];
      apply_pending_barrier(enc);
      [enc setComputePipelineState:queue_->write_immediate];
      [queue_->aux_args setAddress:base atIndex:0];
      [queue_->aux_args setAddress:base + sizeof(d3dmtl_write_immediate) * c->count atIndex:1];
      [enc setArgumentTable:queue_->aux_args];
      [enc dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [enc endEncoding];
      break;
    }
    case D3DMTL_CMD_CLEAR_UAV: clear_uav(reinterpret_cast<const d3dmtl_cmd_clear_uav *>(h)); break;
    case D3DMTL_CMD_PEEK: peek_uav(reinterpret_cast<const d3dmtl_cmd_peek *>(h)); break;
    case D3DMTL_CMD_METALFX_UPSCALE: metalfx_upscale(reinterpret_cast<const d3dmtl_cmd_metalfx_upscale *>(h)); break;
    case D3DMTL_CMD_METALFX_INTERPOLATE: metalfx_interpolate(reinterpret_cast<const d3dmtl_cmd_metalfx_interpolate *>(h)); break;
    case D3DMTL_CMD_METALFX_FG_PREPARE: {
      auto *c = reinterpret_cast<const d3dmtl_cmd_metalfx_fg_prepare *>(h);
      id<MTLTexture> depth = borrow<id<MTLTexture>>(c->depth), motion = borrow<id<MTLTexture>>(c->motion);
      if ((c->flags & D3DMTL_MFX_FG_MOTION_RESAMPLE) && depth && motion) motion = resample_motion(c, depth, motion);
      fg_record(c, depth, motion);
      break;
    }
    default:
      BERR("unknown command op %u", h->op);
      break;
    }
  }

  // Upload memory holding `bytes` bytes of the repeated pattern.
  // The pattern is written once and then doubled (log2(bytes) copies): a per-element loop cost
  // ~30 ms of CPU per frame for the 1920x1200 RGBA32 clears of FSR 3 frame generation.
  void pattern_block(const d3dmtl_cmd_clear_uav *c, uint64_t bytes, id<MTLBuffer> *buf, uint64_t *off) {
    void *cpu = nullptr;
    up_.alloc_in(bytes, 16, &cpu, buf, off);
    auto *p = static_cast<uint8_t *>(cpu);
    uint32_t ps = std::max<uint32_t>(1, std::min<uint32_t>(c->pattern_size, 16));
    uint64_t have = std::min<uint64_t>(ps, bytes);
    memcpy(p, c->pattern, (size_t)have);
    while (have < bytes) {
      uint64_t n = std::min(have, bytes - have);
      memcpy(p + have, p, (size_t)n);
      have += n;
    }
  }

  // A zero UAV clear of a texture that can be a render target (d3d12mtl gives every writable
  // colour texture that usage): a render pass that clears it, no upload at all.
  bool clear_texture_by_pass(const d3dmtl_cmd_clear_uav *c, id<MTLTexture> tex) {
    if (!(tex.usage & MTLTextureUsageRenderTarget)) return false;
    for (uint32_t i = 0; i < std::min<uint32_t>(c->pattern_size, 16); i++)
      if (c->pattern[i]) return false;
    switch (tex.pixelFormat) {
    case MTLPixelFormatDepth16Unorm: case MTLPixelFormatDepth32Float: case MTLPixelFormatStencil8:
    case MTLPixelFormatDepth24Unorm_Stencil8: case MTLPixelFormatDepth32Float_Stencil8:
    case MTLPixelFormatX32_Stencil8: case MTLPixelFormatX24_Stencil8:
      return false;
    default: break;
    }
    end_encoder();
    bool is3d = tex.textureType == MTLTextureType3D;
    uint32_t layers = is3d ? c->depth : std::max<uint32_t>(1, c->num_slices);
    for (uint32_t l = 0; l < layers; l++) {
      MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
      pass.colorAttachments[0].texture = tex;
      pass.colorAttachments[0].level = c->level;
      if (is3d)
        pass.colorAttachments[0].depthPlane = l;
      else
        pass.colorAttachments[0].slice = c->first_slice + l;
      pass.colorAttachments[0].loadAction = MTLLoadActionClear;
      pass.colorAttachments[0].storeAction = MTLStoreActionStore;
      pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
      id<MTL4RenderCommandEncoder> enc = [cb_ renderCommandEncoderWithDescriptor:pass];
      apply_pending_barrier(enc);
      [enc endEncoding];
    }
    return true;
  }

  // ResolveSubresource(Region): a render pass that loads the multisampled source and stores it with
  // MultisampleResolve. The resolve target must be a render target of the source's format, covering
  // the whole pass; otherwise the pass resolves into a scratch texture and a blit copies the region.
  void resolve(const d3dmtl_cmd_resolve *c) {
    id<MTLTexture> src = borrow<id<MTLTexture>>(c->src), dst = borrow<id<MTLTexture>>(c->dst);
    if (!src || !dst || !c->width || !c->height) return;
    if (src.sampleCount <= 1) { // not multisampled: a copy
      [compute() copyFromTexture:src sourceSlice:c->src_slice sourceLevel:c->src_level sourceOrigin:MTLOriginMake(c->src_x, c->src_y, 0)
                      sourceSize:MTLSizeMake(c->width, c->height, 1) toTexture:dst destinationSlice:c->dst_slice
                destinationLevel:c->dst_level destinationOrigin:MTLOriginMake(c->dst_x, c->dst_y, 0)];
      return;
    }
    const NSUInteger sw = std::max<NSUInteger>(1, src.width >> c->src_level), sh = std::max<NSUInteger>(1, src.height >> c->src_level);
    const bool whole = !c->src_x && !c->src_y && c->width == sw && c->height == sh && !c->dst_x && !c->dst_y &&
                       std::max<NSUInteger>(1, dst.width >> c->dst_level) == sw && std::max<NSUInteger>(1, dst.height >> c->dst_level) == sh;
    const bool direct = whole && (dst.usage & MTLTextureUsageRenderTarget) && dst.pixelFormat == src.pixelFormat &&
                        (dst.textureType == MTLTextureType2D || dst.textureType == MTLTextureType2DArray);
    id<MTLTexture> target = dst;
    if (!direct) {
      auto &t = queue_->resolve_scratch[{(uint32_t)src.pixelFormat, (uint32_t)sw, (uint32_t)sh}];
      if (!t) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat width:sw height:sh mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        t = [queue_->device->mtl newTextureWithDescriptor:td];
        if (!t) return;
        queue_->device->add(t);
        queue_->device->commit_residency();
      }
      target = t;
    }
    end_encoder();
    MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
    const bool depth = has_depth(src.pixelFormat), stencil_only = !depth && has_stencil(src.pixelFormat);
    MTLRenderPassAttachmentDescriptor *at = depth ? (MTLRenderPassAttachmentDescriptor *)pass.depthAttachment
                                            : stencil_only ? (MTLRenderPassAttachmentDescriptor *)pass.stencilAttachment
                                                           : (MTLRenderPassAttachmentDescriptor *)pass.colorAttachments[0];
    at.texture = src;
    at.level = c->src_level;
    at.slice = c->src_slice;
    at.loadAction = MTLLoadActionLoad;
    at.storeAction = MTLStoreActionMultisampleResolve;
    at.resolveTexture = target;
    at.resolveLevel = direct ? c->dst_level : 0;
    at.resolveSlice = direct ? c->dst_slice : 0;
    if (depth)
      pass.depthAttachment.depthResolveFilter = c->mode == D3DMTL_RESOLVE_MIN ? MTLMultisampleDepthResolveFilterMin
                                              : c->mode == D3DMTL_RESOLVE_MAX ? MTLMultisampleDepthResolveFilterMax
                                                                              : MTLMultisampleDepthResolveFilterSample0;
    pass.renderTargetWidth = sw;
    pass.renderTargetHeight = sh;
    id<MTL4RenderCommandEncoder> enc = [cb_ renderCommandEncoderWithDescriptor:pass];
    apply_pending_barrier(enc);
    [enc endEncoding];
    if (!direct) // the next encoder's queue barrier orders the copy after the pass
      [compute() copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(c->src_x, c->src_y, 0)
                      sourceSize:MTLSizeMake(c->width, c->height, 1) toTexture:dst destinationSlice:c->dst_slice
                destinationLevel:c->dst_level destinationOrigin:MTLOriginMake(c->dst_x, c->dst_y, 0)];
    static std::atomic<int> logged{0};
    if (logged++ < 5)
      BLOG("resolve: %lux%lu format %lu, %lu samples -> %s", (unsigned long)c->width, (unsigned long)c->height,
           (unsigned long)src.pixelFormat, (unsigned long)src.sampleCount, direct ? "the target directly" : "scratch + copy");
  }

  void clear_uav(const d3dmtl_cmd_clear_uav *c) {
    if (!clear_uav_impl(c)) return; // cleared by a render pass: the next encoder's queue barrier orders it
    // Commands of one Metal 4 encoder run unordered; a clear must land before what follows it
    // (D3D12 orders back-to-back clears and the work after them on the same queue in practice).
    const MTLStages st = MTLStageDispatch | MTLStageBlit;
    [compute() barrierAfterEncoderStages:st beforeEncoderStages:st visibilityOptions:MTL4VisibilityOptionDevice];
  }

  // Returns whether the clear went into the compute encoder.
  bool clear_uav_impl(const d3dmtl_cmd_clear_uav *c) {
    uint32_t ps = std::max<uint32_t>(1, std::min<uint32_t>(c->pattern_size, 16));
    if (!c->is_texture) {
      if (!c->size) return false;
      id<MTLBuffer> dst = borrow<id<MTLBuffer>>(c->dst);
      bool same = true;
      for (uint32_t i = 1; i < ps; i++) same &= c->pattern[i] == c->pattern[0];
      if (same) {
        [compute() fillBuffer:dst range:NSMakeRange(c->offset, c->size) value:c->pattern[0]];
        return true;
      }
      uint64_t block = std::min<uint64_t>(c->size, (1u << 20) / ps * ps);
      id<MTLBuffer> src = nil;
      uint64_t off = 0;
      pattern_block(c, block, &src, &off);
      for (uint64_t done = 0; done < c->size; done += block)
        [compute() copyFromBuffer:src sourceOffset:off toBuffer:dst destinationOffset:c->offset + done
                             size:std::min<uint64_t>(block, c->size - done)];
      return true;
    }
    id<MTLTexture> tex = borrow<id<MTLTexture>>(c->dst);
    static const bool pass_clear = getenv("D3D12MTL_PASS_CLEAR") != nullptr; // wrong frames with FSR 3 frame generation
    if (pass_clear && clear_texture_by_pass(c, tex)) return false;
    uint64_t row = (uint64_t)c->width * ps, plane = row * c->height;
    // One depth plane at a time keeps the upload small for 3D textures. Zero clears (most of
    // them) copy from the device's zero buffer instead: no upload and no CPU fill.
    id<MTLBuffer> src = nil;
    uint64_t off = 0;
    bool zero = true;
    for (uint32_t i = 0; i < ps; i++) zero &= c->pattern[i] == 0;
    if (zero)
      src = queue_->device->zeros(plane);
    else
      pattern_block(c, plane, &src, &off);
    for (uint32_t s = 0; s < std::max<uint32_t>(1, c->num_slices); s++)
      for (uint32_t z = 0; z < c->depth; z++)
        [compute() copyFromBuffer:src sourceOffset:off sourceBytesPerRow:row sourceBytesPerImage:plane
                       sourceSize:MTLSizeMake(c->width, c->height, 1) toTexture:tex
                 destinationSlice:c->first_slice + s destinationLevel:c->level destinationOrigin:MTLOriginMake(0, 0, z)];
    return true;
  }

  // Deferred clears. On a tile-based GPU a clear as its own render pass writes the whole target
  // to memory, and the pass that draws next reads it all back. A whole-view, single-slice clear
  // is kept pending instead: the next render pass that binds that exact attachment clears it as
  // its load action (in tile memory). Anything else that could touch the target first (copies,
  // dispatches, a pass that does not bind it, the end of the command list) encodes the pending
  // clears as before. D3D12MTL_NO_DEFER_CLEAR=1 turns it off.
  struct PendingClear {
    bool depth;
    d3dmtl_cmd_clear_rtv rtv;
    d3dmtl_cmd_clear_dsv dsv;
  };
  std::vector<PendingClear> pclears_;

  static bool defer_clears() {
    static const bool on = getenv("D3D12MTL_NO_DEFER_CLEAR") == nullptr;
    return on;
  }

  // Commands that cannot read or write a render target before the next pass begins.
  bool keeps_pending_clears(const d3dmtl_cmd_header *h) const {
    switch (h->op) {
    case D3DMTL_CMD_BARRIER: case D3DMTL_CMD_CLEAR_RTV: case D3DMTL_CMD_CLEAR_DSV: case D3DMTL_CMD_SET_PSO:
    case D3DMTL_CMD_SET_RENDER_TARGETS: case D3DMTL_CMD_SET_VIEWPORTS: case D3DMTL_CMD_SET_SCISSORS:
    case D3DMTL_CMD_SET_ROOT_ARGS: case D3DMTL_CMD_SET_DESCRIPTOR_HEAPS: case D3DMTL_CMD_SET_COMPUTE_PSO:
    case D3DMTL_CMD_SET_COMPUTE_ROOT_ARGS: case D3DMTL_CMD_SET_INDEX_BUFFER: case D3DMTL_CMD_SET_VERTEX_BUFFERS:
    case D3DMTL_CMD_SET_BLEND_FACTOR: case D3DMTL_CMD_SET_STENCIL_REF:
    case D3DMTL_CMD_DRAW: case D3DMTL_CMD_DRAW_INDEXED: // begin_render_pass takes or flushes them
      return true;
    case D3DMTL_CMD_EXECUTE_INDIRECT:
      return reinterpret_cast<const d3dmtl_cmd_execute_indirect *>(h)->kind != D3DMTL_EI_DISPATCH;
    default:
      return false;
    }
  }

  void flush_clears() {
    std::vector<PendingClear> list;
    list.swap(pclears_);
    for (auto &pc : list) {
      if (pc.depth) clear_dsv_slice(&pc.dsv);
      else clear_rtv_slice(&pc.rtv, pc.rtv.slice);
    }
  }

  void defer(const PendingClear &pc) {
    // A later clear of the same attachment replaces an earlier pending one.
    for (auto it = pclears_.begin(); it != pclears_.end(); ++it) {
      bool same = it->depth == pc.depth &&
                  (pc.depth ? it->dsv.dsv.texture == pc.dsv.dsv.texture && it->dsv.dsv.level == pc.dsv.dsv.level &&
                                  it->dsv.dsv.slice == pc.dsv.dsv.slice
                            : it->rtv.texture == pc.rtv.texture && it->rtv.level == pc.rtv.level && it->rtv.slice == pc.rtv.slice);
      if (same) {
        if (pc.depth) { // depth-only then stencil-only clears combine
          PendingClear m = pc;
          if (!(pc.dsv.flags & D3DMTL_CLEAR_DEPTH) && (it->dsv.flags & D3DMTL_CLEAR_DEPTH)) {
            m.dsv.flags |= D3DMTL_CLEAR_DEPTH;
            m.dsv.depth = it->dsv.depth;
          }
          if (!(pc.dsv.flags & D3DMTL_CLEAR_STENCIL) && (it->dsv.flags & D3DMTL_CLEAR_STENCIL)) {
            m.dsv.flags |= D3DMTL_CLEAR_STENCIL;
            m.dsv.stencil = it->dsv.stencil;
          }
          pclears_.erase(it);
          pclears_.push_back(m);
          return;
        }
        pclears_.erase(it);
        break;
      }
    }
    pclears_.push_back(pc);
  }

  void clear_rtv(const d3dmtl_cmd_clear_rtv *c) {
    if (defer_clears() && !c->num_rects && c->layers <= 1) {
      if (kind_ == Kind::Render) end_encoder(); // the next draw starts a new pass that clears
      PendingClear pc = {};
      pc.rtv = *c;
      defer(pc);
      return;
    }
    flush_clears(); // earlier pending clears (of this target too) come first
    for (uint32_t l = 0; l < std::max<uint32_t>(1, c->layers); l++) clear_rtv_slice(c, c->slice + l);
  }

  void clear_rtv_slice(const d3dmtl_cmd_clear_rtv *c, uint32_t slice) {
    end_encoder();
    MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
    id<MTLTexture> tex = borrow<id<MTLTexture>>(c->texture);
    pass.colorAttachments[0].texture = tex;
    pass.colorAttachments[0].level = c->level;
    if (tex.textureType == MTLTextureType3D)
      pass.colorAttachments[0].depthPlane = slice;
    else
      pass.colorAttachments[0].slice = slice;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(c->color[0], c->color[1], c->color[2], c->color[3]);
    // Rects (Cyberpunk 2077 clears parts of its targets): a draw per rect clipped by a scissor.
    // Rects that cover the whole level are a plain clear.
    const int32_t *rects = reinterpret_cast<const int32_t *>(c + 1);
    const int64_t lw = std::max<int64_t>(1, (int64_t)tex.width >> c->level), lh = std::max<int64_t>(1, (int64_t)tex.height >> c->level);
    bool whole = !c->num_rects;
    for (uint32_t i = 0; i < c->num_rects && !whole; i++)
      whole = rects[i * 4] <= 0 && rects[i * 4 + 1] <= 0 && rects[i * 4 + 2] >= lw && rects[i * 4 + 3] >= lh;
    id<MTLRenderPipelineState> pso = whole ? nil : clear_pipeline(queue_->device, tex.pixelFormat, tex.sampleCount);
    if (!whole && pso) pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
    else if (!whole) BERR("ClearRenderTargetView with rects: no clear pipeline for format %lu; clearing the whole view",
                          (unsigned long)tex.pixelFormat);
    id<MTL4RenderCommandEncoder> enc = [cb_ renderCommandEncoderWithDescriptor:pass];
    apply_pending_barrier(enc);
    if (!whole && pso) {
      [enc setRenderPipelineState:pso];
      [enc setViewport:(MTLViewport){0, 0, (double)lw, (double)lh, 0, 1}];
      void *cpu;
      uint64_t va = up_.alloc(16, 16, &cpu);
      memcpy(cpu, c->color, 16);
      [queue_->aux_args setAddress:va atIndex:0];
      [enc setArgumentTable:queue_->aux_args atStages:MTLRenderStageFragment];
      for (uint32_t i = 0; i < c->num_rects; i++) {
        int64_t x0 = std::clamp<int64_t>(rects[i * 4], 0, lw), y0 = std::clamp<int64_t>(rects[i * 4 + 1], 0, lh);
        int64_t x1 = std::clamp<int64_t>(rects[i * 4 + 2], 0, lw), y1 = std::clamp<int64_t>(rects[i * 4 + 3], 0, lh);
        if (x1 <= x0 || y1 <= y0) continue;
        [enc setScissorRect:(MTLScissorRect){(NSUInteger)x0, (NSUInteger)y0, (NSUInteger)(x1 - x0), (NSUInteger)(y1 - y0)}];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      }
    }
    [enc endEncoding];
  }

  void clear_dsv(const d3dmtl_cmd_clear_dsv *c) {
    if (defer_clears() && c->dsv.layers <= 1) {
      if (kind_ == Kind::Render) end_encoder();
      PendingClear pc = {};
      pc.depth = true;
      pc.dsv = *c;
      defer(pc);
      return;
    }
    for (uint32_t l = 0; l < std::max<uint32_t>(1, c->dsv.layers); l++) {
      d3dmtl_cmd_clear_dsv one = *c;
      one.dsv.slice = c->dsv.slice + l;
      clear_dsv_slice(&one);
    }
  }

  void clear_dsv_slice(const d3dmtl_cmd_clear_dsv *c) {
    end_encoder();
    MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
    id<MTLTexture> tex = borrow<id<MTLTexture>>(c->dsv.texture);
    pass.depthAttachment.texture = tex;
    pass.depthAttachment.level = c->dsv.level;
    pass.depthAttachment.slice = c->dsv.slice;
    pass.depthAttachment.loadAction = (c->flags & D3DMTL_CLEAR_DEPTH) ? MTLLoadActionClear : MTLLoadActionLoad;
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    pass.depthAttachment.clearDepth = c->depth;
    if (c->has_stencil) {
      pass.stencilAttachment.texture = tex;
      pass.stencilAttachment.level = c->dsv.level;
      pass.stencilAttachment.slice = c->dsv.slice;
      pass.stencilAttachment.loadAction = (c->flags & D3DMTL_CLEAR_STENCIL) ? MTLLoadActionClear : MTLLoadActionLoad;
      pass.stencilAttachment.storeAction = MTLStoreActionStore;
      pass.stencilAttachment.clearStencil = c->stencil;
    }
    id<MTL4RenderCommandEncoder> enc = [cb_ renderCommandEncoderWithDescriptor:pass];
    apply_pending_barrier(enc);
    [enc endEncoding];
  }

  // Size of the first bound render target, for default viewports and scissor clamping.
  // Extent of an attachment-less pass: the union of the viewports.
  void noattach_size(uint32_t *w, uint32_t *h) {
    *w = *h = 0;
    for (uint32_t i = 0; i < std::min<uint32_t>(gfx_.vps.count, D3DMTL_MAX_VIEWPORTS); i++) {
      const float *v = gfx_.vps.vp[i];
      *w = std::max<uint32_t>(*w, (uint32_t)std::ceil(std::max(0.0f, v[0] + v[2])));
      *h = std::max<uint32_t>(*h, (uint32_t)std::ceil(std::max(0.0f, v[1] + v[3])));
    }
    *w = std::min<uint32_t>(*w, 16384);
    *h = std::min<uint32_t>(*h, 16384);
  }

  bool rt_size(uint32_t *w, uint32_t *h) {
    if (noattach_w_ && !gfx_.rts.num_rts && !gfx_.rts.dsv.texture) {
      *w = noattach_w_;
      *h = noattach_h_;
      return true;
    }
    if (!gfx_.rts.num_rts && gfx_.rts.dsv.texture) {
      id<MTLTexture> t = borrow<id<MTLTexture>>(gfx_.rts.dsv.texture);
      *w = std::max<uint32_t>(1, (uint32_t)t.width >> gfx_.rts.dsv.level);
      *h = std::max<uint32_t>(1, (uint32_t)t.height >> gfx_.rts.dsv.level);
      return true;
    }
    for (uint32_t i = 0; i < gfx_.rts.num_rts; i++) {
      if (gfx_.rts.rt[i].texture) {
        id<MTLTexture> t = borrow<id<MTLTexture>>(gfx_.rts.rt[i].texture);
        *w = std::max<uint32_t>(1, (uint32_t)t.width >> gfx_.rts.rt[i].level);
        *h = std::max<uint32_t>(1, (uint32_t)t.height >> gfx_.rts.rt[i].level);
        return true;
      }
    }
    return false;
  }

  bool pass_uav_ = false; // a draw of the open render pass used a shader that declares a UAV

  static bool same_targets(const d3dmtl_cmd_set_render_targets &a, const d3dmtl_cmd_set_render_targets &b) {
    if (a.num_rts != b.num_rts || a.dsv_has_stencil != b.dsv_has_stencil) return false;
    if (memcmp(&a.dsv, &b.dsv, sizeof(a.dsv))) return false;
    for (uint32_t i = 0; i < a.num_rts && i < D3DMTL_MAX_RTS; i++)
      if (memcmp(&a.rt[i], &b.rt[i], sizeof(a.rt[i]))) return false;
    return true;
  }

  bool begin_render_pass() {
    if (profile_on() && encoders_ == 0 && last_list_render_ && !app_barrier_ && pclears_.empty()) {
      const auto &a = last_list_rts_, &b = gfx_.rts;
      bool same = a.num_rts == b.num_rts && !memcmp(&a.dsv, &b.dsv, sizeof(a.dsv)) &&
                  !memcmp(a.rt, b.rt, sizeof(a.rt[0]) * std::min<uint32_t>(a.num_rts, D3DMTL_MAX_RTS));
      if (same) g_render_merge_candidates++;
    }
    if (encoders_ == 0) last_list_render_ = false;
    end_encoder();
    pass_uav_ = false;
    // Pending clears of this pass's attachments become its load actions; the others are
    // encoded now, before anything in the pass can sample them.
    const PendingClear *rt_clear[D3DMTL_MAX_RTS] = {};
    const PendingClear *ds_clear = nullptr;
    std::vector<PendingClear> taken;
    if (!pclears_.empty()) {
      taken.reserve(pclears_.size());
      std::vector<PendingClear> rest;
      for (auto &pc : pclears_) {
        bool used = false;
        if (pc.depth) {
          const d3dmtl_rt_binding &b = gfx_.rts.dsv;
          used = b.texture && b.texture == pc.dsv.dsv.texture && b.level == pc.dsv.dsv.level &&
                 b.slice == pc.dsv.dsv.slice && b.layers <= 1;
        } else {
          for (uint32_t i = 0; i < gfx_.rts.num_rts && i < D3DMTL_MAX_RTS && !used; i++) {
            const d3dmtl_rt_binding &b = gfx_.rts.rt[i];
            used = b.texture && b.texture == pc.rtv.texture && b.level == pc.rtv.level && b.slice == pc.rtv.slice &&
                   b.layers <= 1;
          }
        }
        (used ? taken : rest).push_back(pc);
      }
      pclears_.swap(rest);
      flush_clears();
      for (auto &pc : taken) {
        if (pc.depth) { ds_clear = &pc; continue; }
        for (uint32_t i = 0; i < gfx_.rts.num_rts && i < D3DMTL_MAX_RTS; i++)
          if (gfx_.rts.rt[i].texture == pc.rtv.texture && gfx_.rts.rt[i].level == pc.rtv.level &&
              gfx_.rts.rt[i].slice == pc.rtv.slice)
            rt_clear[i] = &pc;
      }
      sum_->deferred_clears += (uint32_t)taken.size();
    }
    hoist_ei_prepass();
    MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
    bool any = false;
    for (uint32_t i = 0; i < gfx_.rts.num_rts && i < D3DMTL_MAX_RTS; i++) {
      const d3dmtl_rt_binding &b = gfx_.rts.rt[i];
      if (!b.texture) continue;
      id<MTLTexture> t = borrow<id<MTLTexture>>(b.texture);
      pass.colorAttachments[i].texture = t;
      pass.colorAttachments[i].level = b.level;
      if (t.textureType == MTLTextureType3D) pass.colorAttachments[i].depthPlane = b.slice;
      else pass.colorAttachments[i].slice = b.slice;
      pass.colorAttachments[i].loadAction = MTLLoadActionLoad;
      pass.colorAttachments[i].storeAction = MTLStoreActionStore;
      if (rt_clear[i]) {
        const float *col = rt_clear[i]->rtv.color;
        pass.colorAttachments[i].loadAction = MTLLoadActionClear;
        pass.colorAttachments[i].clearColor = MTLClearColorMake(col[0], col[1], col[2], col[3]);
      }
      any = true;
    }
    if (gfx_.rts.dsv.texture) {
      id<MTLTexture> t = borrow<id<MTLTexture>>(gfx_.rts.dsv.texture);
      pass.depthAttachment.texture = t;
      pass.depthAttachment.level = gfx_.rts.dsv.level;
      pass.depthAttachment.slice = gfx_.rts.dsv.slice;
      pass.depthAttachment.loadAction = MTLLoadActionLoad;
      pass.depthAttachment.storeAction = MTLStoreActionStore;
      if (ds_clear && (ds_clear->dsv.flags & D3DMTL_CLEAR_DEPTH)) {
        pass.depthAttachment.loadAction = MTLLoadActionClear;
        pass.depthAttachment.clearDepth = ds_clear->dsv.depth;
      }
      if (gfx_.rts.dsv_has_stencil) {
        pass.stencilAttachment.texture = t;
        pass.stencilAttachment.level = gfx_.rts.dsv.level;
        pass.stencilAttachment.slice = gfx_.rts.dsv.slice;
        pass.stencilAttachment.loadAction = MTLLoadActionLoad;
        pass.stencilAttachment.storeAction = MTLStoreActionStore;
        if (ds_clear && (ds_clear->dsv.flags & D3DMTL_CLEAR_STENCIL) && ds_clear->dsv.has_stencil) {
          pass.stencilAttachment.loadAction = MTLLoadActionClear;
          pass.stencilAttachment.clearStencil = ds_clear->dsv.stencil;
        }
      }
      any = true;
    }
    // Layered views (SV_RenderTargetArrayIndex from the vertex shader): all their slices.
    uint32_t layers = 1;
    for (uint32_t i = 0; i < gfx_.rts.num_rts && i < D3DMTL_MAX_RTS; i++)
      if (gfx_.rts.rt[i].texture) layers = std::max<uint32_t>(layers, gfx_.rts.rt[i].layers);
    if (gfx_.rts.dsv.texture) layers = std::max<uint32_t>(layers, gfx_.rts.dsv.layers);
    if (layers > 1) pass.renderTargetArrayLength = layers;
    if (!any) {
      // UAV-only rasterization (no render targets, no depth): an attachment-less pass sized by
      // the viewports, at the pipeline's sample count.
      uint32_t w = 0, h = 0;
      noattach_size(&w, &h);
      if (!w || !h) {
        BERR("draw without render targets, depth or viewport");
        return false;
      }
      pass.renderTargetWidth = w;
      pass.renderTargetHeight = h;
      pass.defaultRasterSampleCount = gfx_.pso ? std::max<uint32_t>(1, gfx_.pso->samples) : 1;
      noattach_w_ = w;
      noattach_h_ = h;
    } else {
      noattach_w_ = noattach_h_ = 0;
    }
    peek_tex_ = nil;
    if (peek_active && gfx_.rts.num_rts && gfx_.rts.rt[0].texture) {
      peek_tex_ = borrow<id<MTLTexture>>(gfx_.rts.rt[0].texture);
      peek_level_ = gfx_.rts.rt[0].level;
      peek_slice_ = gfx_.rts.rt[0].slice;
      peek_names_ = "[tex " + std::to_string((uint64_t)gfx_.rts.rt[0].texture % 100000) + "] ";
    }
    if (profile_on()) {
      auto check = [&](id<MTLTexture> t, MTLLoadAction la) {
        if (!t || la != MTLLoadActionClear) return;
        auto it = stored_.find((__bridge void *)t);
        if (it == stored_.end()) return;
        (it->second == work_stamp_ ? g_att_store_then_clear : g_att_store_then_clear_later)++;
        stored_.erase(it);
      };
      cur_att_.clear();
      for (uint32_t i = 0; i < D3DMTL_MAX_RTS; i++)
        if (pass.colorAttachments[i].texture) {
          check(pass.colorAttachments[i].texture, pass.colorAttachments[i].loadAction);
          cur_att_.push_back((__bridge void *)pass.colorAttachments[i].texture);
        }
      if (pass.depthAttachment.texture) {
        check(pass.depthAttachment.texture, pass.depthAttachment.loadAction);
        cur_att_.push_back((__bridge void *)pass.depthAttachment.texture);
      }
    }
    render_ = [cb_ renderCommandEncoderWithDescriptor:pass];
    sum_->render_encoders++;
    kind_ = Kind::Render;
    apply_pending_barrier(render_);
    [render_ setArgumentTable:queue_->args
                     atStages:MTLRenderStageVertex | MTLRenderStageFragment | MTLRenderStageObject | MTLRenderStageMesh];
    gfx_.rts_dirty = false;
    gfx_.pso_dirty = gfx_.vps_dirty = gfx_.scs_dirty = gfx_.dyn_dirty = true; // state does not survive encoders
    return true;
  }

  // Render pass, pipeline and fixed-function state, heaps, vertex buffers, root arguments: all
  // a draw needs except its parameters.
  bool prepare_draw() {
    if (!gfx_.pso) { BERR("draw without a pipeline state"); return false; }
    if (gfx_.pso->async) { // a skipped proxy (mode 2): the real pipeline may be ready by now
      if (Pipeline *r = gfx_.pso->async->ready()) { gfx_.pso = r; gfx_.pso_dirty = true; }
    }
    if (gfx_.pso->placeholder || skipped(gfx_.pso)) return false;
    if ((kind_ != Kind::Render || gfx_.rts_dirty) && !begin_render_pass()) return false;
    uint32_t w = 1, h = 1;
    rt_size(&w, &h);

    if (gfx_.pso_dirty) {
      [render_ setRenderPipelineState:gfx_.pso->pso];
      [render_ setCullMode:(MTLCullMode)gfx_.pso_cmd.cull_mode];
      [render_ setFrontFacingWinding:(MTLWinding)gfx_.pso_cmd.winding];
      [render_ setTriangleFillMode:(MTLTriangleFillMode)gfx_.pso_cmd.fill_mode];
      [render_ setDepthClipMode:(MTLDepthClipMode)gfx_.pso_cmd.depth_clip_mode];
      [render_ setDepthStencilState:gfx_.pso->depth_stencil];
      [render_ setDepthBias:gfx_.pso_cmd.depth_bias slopeScale:gfx_.pso_cmd.depth_bias_slope clamp:gfx_.pso_cmd.depth_bias_clamp];
      gfx_.pso_dirty = false;
    }
    if (gfx_.dyn_dirty) {
      [render_ setBlendColorRed:gfx_.blend[0] green:gfx_.blend[1] blue:gfx_.blend[2] alpha:gfx_.blend[3]];
      [render_ setStencilReferenceValue:gfx_.stencil_ref];
      gfx_.dyn_dirty = false;
    }
    if (gfx_.vps_dirty) {
      MTLViewport vp[D3DMTL_MAX_VIEWPORTS];
      uint32_t n = std::min<uint32_t>(gfx_.vps.count, D3DMTL_MAX_VIEWPORTS);
      for (uint32_t i = 0; i < n; i++) {
        const float *v = gfx_.vps.vp[i];
        vp[i] = (MTLViewport){v[0], v[1], v[2], v[3], v[4], v[5]};
      }
      if (!n) { vp[0] = (MTLViewport){0, 0, (double)w, (double)h, 0, 1}; n = 1; }
      [render_ setViewports:vp count:n];
      gfx_.vps_dirty = false;
    }
    if (gfx_.scs_dirty) {
      // D3D12 rects may exceed the target; Metal requires them inside it.
      MTLScissorRect sr[D3DMTL_MAX_VIEWPORTS];
      uint32_t n = std::min<uint32_t>(gfx_.scs.count, D3DMTL_MAX_VIEWPORTS);
      for (uint32_t i = 0; i < n; i++) {
        const int32_t *r = gfx_.scs.rect[i];
        int32_t l = std::clamp<int32_t>(r[0], 0, w), t = std::clamp<int32_t>(r[1], 0, h);
        int32_t rr = std::clamp<int32_t>(r[2], l, w), b = std::clamp<int32_t>(r[3], t, h);
        sr[i] = (MTLScissorRect){(NSUInteger)l, (NSUInteger)t, (NSUInteger)(rr - l), (NSUInteger)(b - t)};
      }
      if (!n) { sr[0] = (MTLScissorRect){0, 0, w, h}; n = 1; }
      [render_ setScissorRects:sr count:n];
      gfx_.scs_dirty = false;
    }

    // Root arguments and MSC's draw parameters. Metal 4 has no setVertexBytes: both live in
    // upload memory and are bound by address; the encoder snapshots the table at the draw.
    if (!gfx_.root_args) {
      void *cpu = nullptr;
      gfx_.root_args = up_.alloc(16, 16, &cpu);
      memset(cpu, 0, 16);
    }
    bind_heaps();
    [queue_->args setAddress:gfx_.root_args atIndex:kIRArgumentBufferBindPoint];
    for (uint32_t i = 0; i < D3DMTL_MAX_VERTEX_BUFFERS; i++)
      if (gfx_.vbs[i].va)
        [queue_->args setAddress:gfx_.vbs[i].va attributeStride:gfx_.vbs[i].stride atIndex:kIRVertexBufferBindPoint + i];
    // Vertex shader inputs that the input layout lacks read this buffer (shader.mm).
    [queue_->args setAddress:queue_->zero_vb.gpuAddress attributeStride:16 atIndex:kIRVertexBufferBindPoint + D3DMTL_MAX_VERTEX_BUFFERS];
    return true;
  }

  void draw(const d3dmtl_cmd_draw *c, const d3dmtl_cmd_draw_indexed *ci) {
    if (!prepare_draw()) return;
    sum_->draws++;
    sum_->use(gfx_.pso);
    peek_after_draw_ = true;
    if (gfx_.pso->writes_uav) pass_uav_ = true;
    if (peek_tex_ && gfx_.pso && peek_names_.size() < 300 && peek_names_.find(gfx_.pso->name) == std::string::npos)
      peek_names_ += "#" + std::to_string(gfx_.pso->id) + " " + gfx_.pso->name + " ";
    // MSC draw parameters: IRRuntimeDrawArgument (16 bytes) or IRRuntimeDrawIndexedArgument
    // (20 bytes) at index 4, and a uint16 at index 5: 0 = non-indexed, else MTLIndexType + 1.
    void *cpu = nullptr;
    uint64_t params = up_.alloc(48, 16, &cpu);
    uint32_t *dp = static_cast<uint32_t *>(cpu);
    if (c) {
      dp[0] = c->vertex_count;
      dp[1] = c->instance_count;
      dp[2] = c->start_vertex;
      dp[3] = c->start_instance;
      *reinterpret_cast<uint16_t *>(dp + 8) = 0;
    } else {
      dp[0] = ci->index_count;
      dp[1] = ci->instance_count;
      dp[2] = ci->start_index;
      dp[3] = (uint32_t)ci->base_vertex;
      dp[4] = ci->start_instance;
      *reinterpret_cast<uint16_t *>(dp + 8) = (uint16_t)(gfx_.ib.index_type + 1);
    }
    if (gfx_.pso->gs) { draw_gs(c, ci, params); return; }
    [queue_->args setAddress:params atIndex:kIRArgumentBufferDrawArgumentsBindPoint];
    [queue_->args setAddress:params + 32 atIndex:kIRArgumentBufferUniformsBindPoint];
    if (c) {
      [render_ drawPrimitives:(MTLPrimitiveType)c->primitive vertexStart:c->start_vertex vertexCount:c->vertex_count
                instanceCount:c->instance_count baseInstance:c->start_instance];
      return;
    }
    if (!gfx_.ib.va) { BERR("DrawIndexedInstanced without an index buffer"); return; }
    uint32_t isize = gfx_.ib.index_type == MTLIndexTypeUInt32 ? 4 : 2;
    uint64_t first = (uint64_t)ci->start_index * isize;
    if (first >= gfx_.ib.size) return;
    [render_ drawIndexedPrimitives:(MTLPrimitiveType)ci->primitive indexCount:ci->index_count
                         indexType:(MTLIndexType)gfx_.ib.index_type indexBuffer:gfx_.ib.va + first
                 indexBufferLength:gfx_.ib.size - first instanceCount:ci->instance_count
                        baseVertex:ci->base_vertex baseInstance:ci->start_instance];
  }

  // A draw through an emulated geometry shader (MSC): IRRuntimeDrawPrimitivesGeometryEmulation /
  // IRRuntimeDrawIndexedPrimitivesGeometryEmulation from metal_irconverter_runtime.h, for Metal 4.
  // The object stage (vertex shader) runs one thread per input vertex and hands primitives to mesh
  // threadgroups (geometry shader); vertex buffers are read through an IRRuntimeVertexBuffers
  // table. `params` already holds the IRRuntimeDrawParams.
  struct IRDrawInfo {
    uint16_t indexType;
    uint8_t primitiveTopology, threadsPerPatch;
    uint16_t maxInputPrimitivesPerMeshThreadgroup, objectThreadgroupVertexStride, meshThreadgroupPrimitiveStride;
    uint16_t gsInstanceCount, patchesPerObjectThreadgroup, inputControlPointsPerPatch;
    uint64_t indexBuffer;
  };
  static_assert(sizeof(IRDrawInfo) == 24);
  struct IRVertexBuffer { uint64_t addr; uint32_t length, stride; };

  void draw_gs(const d3dmtl_cmd_draw *c, const d3dmtl_cmd_draw_indexed *ci, uint64_t params) {
    const Pipeline *p = gfx_.pso;
    // MTLPrimitiveType values equal IRRuntimePrimitiveType for point/line/strip/triangle/strip.
    uint32_t prim = c ? c->primitive : ci->primitive;
    uint32_t verts = prim == 0 ? 1 : prim <= 2 ? 2 : 3, overlap = prim == 2 ? 1 : prim == 4 ? 2 : 0;
    uint32_t count = c ? c->vertex_count : ci->index_count, instances = c ? c->instance_count : ci->instance_count;
    if (!count || !instances) return;
    const uint32_t payload = 16384 - 32;
    uint32_t max_verts = ((payload / std::max<uint32_t>(1, p->gs_vertex_size)) / verts) * verts;
    uint32_t prims = std::min(max_verts / verts, 1024u * p->gs_max_prims);
    prims = std::min(prims, 256u / verts);
    IRDrawInfo info = {};
    info.indexType = c ? 0 : (uint16_t)(gfx_.ib.index_type + 1);
    info.primitiveTopology = (uint8_t)prim;
    info.threadsPerPatch = (uint8_t)verts;
    info.maxInputPrimitivesPerMeshThreadgroup = (uint16_t)p->gs_max_prims;
    info.objectThreadgroupVertexStride = (uint16_t)(prims * verts);
    info.meshThreadgroupPrimitiveStride = (uint16_t)p->gs_max_prims;
    info.gsInstanceCount = (uint16_t)instances;
    info.patchesPerObjectThreadgroup = (uint16_t)prims;
    info.inputControlPointsPerPatch = (uint8_t)verts;
    if (ci) {
      if (!gfx_.ib.va) { BERR("DrawIndexedInstanced without an index buffer"); return; }
      info.indexBuffer = gfx_.ib.va;
    }
    void *cpu = nullptr;
    uint64_t at = up_.alloc(sizeof(IRDrawInfo) + 31 * sizeof(IRVertexBuffer), 16, &cpu);
    memcpy(cpu, &info, sizeof(info));
    auto *vbs = reinterpret_cast<IRVertexBuffer *>(static_cast<uint8_t *>(cpu) + sizeof(IRDrawInfo));
    memset(vbs, 0, 31 * sizeof(IRVertexBuffer));
    for (uint32_t i = 0; i < D3DMTL_MAX_VERTEX_BUFFERS && i < 31; i++)
      vbs[i] = {gfx_.vbs[i].va, gfx_.vbs[i].size, gfx_.vbs[i].stride};
    [queue_->args setAddress:params atIndex:kIRArgumentBufferDrawArgumentsBindPoint];
    [queue_->args setAddress:at atIndex:kIRArgumentBufferUniformsBindPoint];
    [queue_->args setAddress:at + sizeof(IRDrawInfo) atIndex:kIRVertexBufferBindPoint];
    uint32_t tgs = (count - std::min(count, overlap) + prims * verts - 1) / (prims * verts);
    if (!tgs) return;
    [render_ drawMeshThreadgroups:MTLSizeMake(tgs, instances, 1)
        threadsPerObjectThreadgroup:MTLSizeMake(prims * verts + overlap, 1, 1)
          threadsPerMeshThreadgroup:MTLSizeMake(p->gs_max_prims, 1, 1)];
  }

  // ExecuteIndirect pre-pass for command `c` (see execute_indirect), encoded into `enc`. Returns the
  // packed action arguments and, with root patches, the per-command top-level argument buffers.
  struct EiParams { // ei_prepare's Params
    uint64_t src, count, act_out, root_src, root_out;
    uint32_t stride, max, act_off, act_words, root_size, npatch;
    uint32_t patch[D3DMTL_MAX_EI_PATCHES * 3];
    uint32_t kind; // 0 draw, 1 draw indexed, 2 dispatch
    uint32_t pad;
    uint64_t stats; // Queue::ei_stats, or 0
    uint32_t slot;
  };
  void encode_ei_prepass(id<MTL4ComputeCommandEncoder> enc, const d3dmtl_cmd_execute_indirect *c, uint64_t root_src,
                         uint32_t root_size, uint64_t *act_out_ret, uint64_t *root_base_ret) {
    EiParams *pp;
    uint64_t params = up_.alloc(sizeof(EiParams), 16, (void **)&pp);
    fill_ei_params(pp, c, root_src, root_size, act_out_ret, root_base_ret);
    [enc setComputePipelineState:queue_->ei_prepare];
    [queue_->aux_args setAddress:params atIndex:0];
    [enc setArgumentTable:queue_->aux_args];
    [enc dispatchThreads:MTLSizeMake(c->max_count, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
  }
  void fill_ei_params(EiParams *pp, const d3dmtl_cmd_execute_indirect *c, uint64_t root_src, uint32_t root_size,
                      uint64_t *act_out_ret, uint64_t *root_base_ret) {
    bool dispatch = c->kind == D3DMTL_EI_DISPATCH;
    uint32_t act_size = c->kind == D3DMTL_EI_DRAW ? 16 : c->kind == D3DMTL_EI_DRAW_INDEXED ? 20 : 12;
    if (!root_src) {
      void *cpu = nullptr;
      root_src = up_.alloc(16, 16, &cpu);
      memset(cpu, 0, 16);
    }
    void *cpu = nullptr;
    uint64_t act_out = up_.alloc((uint64_t)c->max_count * 32, 16, &cpu), root_base = 0;
    if (c->num_patches) root_base = up_.alloc((uint64_t)c->max_count * root_size, 16, &cpu);
    *pp = {c->args_va, c->count_va, act_out, root_src, root_base, c->stride, c->max_count, c->action_offset,
           act_size / 4, c->num_patches ? root_size : 0, std::min<uint32_t>(c->num_patches, D3DMTL_MAX_EI_PATCHES), {},
           dispatch ? 2u : c->kind == D3DMTL_EI_DRAW_INDEXED ? 1u : 0u};
    if (queue_->ei_stats) {
      uint32_t slot = queue_->ei_next++ % Queue::kEiSlots;
      memset((uint8_t *)queue_->ei_stats.contents + slot * 16, 0, 16);
      const Pipeline *ps = dispatch ? cmp_.pso : gfx_.pso;
      queue_->ei_info[slot] = {queue_->submits + 1, ps ? ps->id : 0, (uint32_t)c->kind, c->max_count};
      pp->stats = queue_->ei_stats.gpuAddress;
      pp->slot = slot;
    }
    for (uint32_t k = 0; k < pp->npatch; k++) {
      pp->patch[k * 3 + 0] = c->patches[k].src_offset;
      pp->patch[k * 3 + 1] = c->patches[k].dst_offset;
      pp->patch[k * 3 + 2] = c->patches[k].size;
    }
    *act_out_ret = act_out;
    *root_base_ret = root_base;
  }

  // Before a render pass starts: the pre-passes of every indirect draw it will contain (up to the
  // first command that ends the pass) run together in one compute encoder ahead of it. Running
  // them at each draw split the pass every time: ~660 passes and as many full barriers per frame
  // for UE's instance-culled shadow draws (a 520 ms submit).
  struct HoistedEi { const void *cmd; uint64_t act, root_base; };
  std::vector<HoistedEi> hoisted_;
  size_t hoisted_pos_ = 0;
  const uint8_t *next_ = nullptr, *end_ = nullptr; // the command after the one being replayed

  // The same for runs of indirect dispatches (D3D12MTL_EI_COMPUTE_BATCH, live, default 1): at the
  // first one, the pre-passes of it and of every indirect dispatch after it up to the next barrier
  // (or anything but dispatches and their state) run as one batched dispatch. Without it each had a
  // pre-pass between two full in-encoder barriers: ~600 in a row in an Expedition 33 submit (7.7 ms).
  // Valid because D3D12 needs a barrier between writing indirect arguments and using them.
  std::vector<HoistedEi> hoisted_c_;
  size_t hoisted_c_pos_ = 0;
  const d3dmtl_cmd_execute_indirect *hoist_first_ = nullptr; // an indirect draw that begins its pass
  const bool ei_hoist_first_ = live_value("D3D12MTL_EI_HOIST_FIRST", 1) != 0;
  const bool fill_cpu_ = live_value("D3D12MTL_FILL_CPU", 1) != 0;
  const bool ei_cbatch_ = live_value("D3D12MTL_EI_COMPUTE_BATCH", 1) != 0;
  void hoist_ei_dispatches(const d3dmtl_cmd_execute_indirect *first) {
    hoisted_c_.clear();
    hoisted_c_pos_ = 0;
    if (!next_ || !end_) return;
    struct Item { const d3dmtl_cmd_execute_indirect *c; uint64_t root; uint32_t rsize; };
    std::vector<Item> items;
    uint64_t root = cmp_.root_args;
    uint32_t rsize = cmp_.root_size;
    if (first->max_count && first->args_va) items.push_back({first, root, rsize});
    bool stop = false;
    for (const uint8_t *p = next_; p < end_ && !stop;) {
      auto *h = reinterpret_cast<const d3dmtl_cmd_header *>(p);
      if (h->size < sizeof(*h) || p + h->size > end_) break;
      switch (h->op) {
      case D3DMTL_CMD_SET_COMPUTE_ROOT_ARGS: {
        auto *c = reinterpret_cast<const d3dmtl_cmd_set_root_args *>(h);
        void *cpu = nullptr;
        rsize = (std::max<uint32_t>(c->size, 16) + 15) & ~15u;
        root = up_.alloc(rsize, 16, &cpu);
        memset(cpu, 0, rsize);
        memcpy(cpu, c + 1, c->size);
        break;
      }
      case D3DMTL_CMD_EXECUTE_INDIRECT: {
        auto *c = reinterpret_cast<const d3dmtl_cmd_execute_indirect *>(h);
        if (c->kind != D3DMTL_EI_DISPATCH) { stop = true; break; }
        if (c->max_count && c->args_va) items.push_back({c, root, rsize});
        break;
      }
      case D3DMTL_CMD_SET_COMPUTE_PSO: case D3DMTL_CMD_SET_DESCRIPTOR_HEAPS: case D3DMTL_CMD_DISPATCH:
        break;
      default:
        stop = true;
        break;
      }
      p += h->size;
    }
    if (items.empty()) return;
    id<MTL4ComputeCommandEncoder> enc = compute();
    const MTLStages st = MTLStageDispatch | MTLStageBlit;
    [enc barrierAfterEncoderStages:st beforeEncoderStages:st visibilityOptions:MTL4VisibilityOptionDevice];
    EiParams *arr;
    uint64_t base = up_.alloc(sizeof(EiParams) * items.size(), 16, (void **)&arr);
    uint32_t widest = 1;
    for (size_t i = 0; i < items.size(); i++) {
      HoistedEi e{items[i].c, 0, 0};
      fill_ei_params(&arr[i], items[i].c, items[i].root, items[i].rsize, &e.act, &e.root_base);
      widest = std::max(widest, items[i].c->max_count);
      hoisted_c_.push_back(e);
    }
    [enc setComputePipelineState:queue_->ei_prepare_batch];
    [queue_->aux_args setAddress:base atIndex:0];
    [enc setArgumentTable:queue_->aux_args];
    const NSUInteger tx = std::min<NSUInteger>(widest, 64);
    [enc dispatchThreads:MTLSizeMake(widest, items.size(), 1) threadsPerThreadgroup:MTLSizeMake(tx, std::max<NSUInteger>(1, 64 / tx), 1)];
    [enc barrierAfterEncoderStages:st beforeEncoderStages:st visibilityOptions:MTL4VisibilityOptionDevice];
    [enc setArgumentTable:queue_->args];
    cmp_.pso_dirty = true;
  }

  void hoist_ei_prepass() {
    hoisted_.clear();
    hoisted_pos_ = 0;
    if (!next_ || !end_) return;
    uint64_t root = gfx_.root_args;
    uint32_t rsize = gfx_.root_size;
    struct Item { const d3dmtl_cmd_execute_indirect *c; uint64_t root; uint32_t rsize; };
    std::vector<Item> items;
    if (hoist_first_ && hoist_first_->max_count && hoist_first_->args_va) items.push_back({hoist_first_, root, rsize});
    bool stop = false;
    for (const uint8_t *p = next_; p < end_ && !stop;) {
      auto *h = reinterpret_cast<const d3dmtl_cmd_header *>(p);
      if (h->size < sizeof(*h) || p + h->size > end_) break;
      switch (h->op) {
      case D3DMTL_CMD_SET_ROOT_ARGS: {
        auto *c = reinterpret_cast<const d3dmtl_cmd_set_root_args *>(h);
        void *cpu = nullptr;
        rsize = (std::max<uint32_t>(c->size, 16) + 15) & ~15u;
        root = up_.alloc(rsize, 16, &cpu);
        memset(cpu, 0, rsize);
        memcpy(cpu, c + 1, c->size);
        break;
      }
      case D3DMTL_CMD_EXECUTE_INDIRECT: {
        auto *c = reinterpret_cast<const d3dmtl_cmd_execute_indirect *>(h);
        if (c->kind == D3DMTL_EI_DISPATCH) { stop = true; break; }
        if (c->max_count && c->args_va) items.push_back({c, root, rsize});
        break;
      }
      case D3DMTL_CMD_BARRIER:
        if (!pass_merge() || (reinterpret_cast<const d3dmtl_cmd_barrier *>(h)->flags & D3DMTL_BARRIER_PASS_HAZARD)) stop = true;
        break;
      case D3DMTL_CMD_SET_RENDER_TARGETS:
        if (!pass_merge() || !same_targets(*reinterpret_cast<const d3dmtl_cmd_set_render_targets *>(h), gfx_.rts)) stop = true;
        break;
      case D3DMTL_CMD_SET_PSO: case D3DMTL_CMD_DRAW: case D3DMTL_CMD_DRAW_INDEXED: case D3DMTL_CMD_SET_VIEWPORTS:
      case D3DMTL_CMD_SET_SCISSORS: case D3DMTL_CMD_SET_VERTEX_BUFFERS: case D3DMTL_CMD_SET_INDEX_BUFFER:
      case D3DMTL_CMD_SET_BLEND_FACTOR: case D3DMTL_CMD_SET_STENCIL_REF: case D3DMTL_CMD_SET_DESCRIPTOR_HEAPS:
      case D3DMTL_CMD_SET_COMPUTE_PSO: case D3DMTL_CMD_SET_COMPUTE_ROOT_ARGS:
        break; // do not end a render pass
      default:
        stop = true;
        break;
      }
      p += h->size;
    }
    if (items.empty()) return;
    id<MTL4ComputeCommandEncoder> enc = [cb_ computeCommandEncoder];
    apply_pending_barrier(enc);
    // One dispatch for all of them: a dispatch per ExecuteIndirect (UE issues one per mesh draw,
    // ~16,000 a frame in Expedition 33's busy views) cost ~4 us each on the M1 Pro.
    EiParams *arr;
    uint64_t base = up_.alloc(sizeof(EiParams) * items.size(), 16, (void **)&arr);
    uint32_t widest = 1;
    for (size_t i = 0; i < items.size(); i++) {
      HoistedEi e{items[i].c, 0, 0};
      fill_ei_params(&arr[i], items[i].c, items[i].root, items[i].rsize, &e.act, &e.root_base);
      widest = std::max(widest, items[i].c->max_count);
      hoisted_.push_back(e);
    }
    [enc setComputePipelineState:queue_->ei_prepare_batch];
    [queue_->aux_args setAddress:base atIndex:0];
    [enc setArgumentTable:queue_->aux_args];
    const NSUInteger tx = std::min<NSUInteger>(widest, 64);
    [enc dispatchThreads:MTLSizeMake(widest, items.size(), 1) threadsPerThreadgroup:MTLSizeMake(tx, std::max<NSUInteger>(1, 64 / tx), 1)];
    [enc endEncoding];
    // the render encoder's apply_pending_barrier orders the pass after this encoder
  }

  void execute_indirect(const d3dmtl_cmd_execute_indirect *c) {
    if (!c->max_count || !c->args_va) return;
    sum_->indirect++;
    sum_->ei_commands += c->max_count;
    sum_->use(c->kind == D3DMTL_EI_DISPATCH ? cmp_.pso : gfx_.pso);
    bool dispatch = c->kind == D3DMTL_EI_DISPATCH;
    if (!dispatch && peek_tex_ && gfx_.pso && peek_names_.size() < 300)
      peek_names_ += "EI#" + std::to_string(gfx_.pso->id) + " " + gfx_.pso->name + " ";
    uint64_t root_src = dispatch ? cmp_.root_args : gfx_.root_args;
    uint32_t root_size = dispatch ? cmp_.root_size : gfx_.root_size;
    uint32_t act_size = c->kind == D3DMTL_EI_DRAW ? 16 : c->kind == D3DMTL_EI_DRAW_INDEXED ? 20 : 12;
    uint64_t act_base = c->args_va + c->action_offset, act_stride = c->stride;
    uint64_t root_base = 0;

    const HoistedEi *pre = nullptr;
    // An indirect draw that begins a render pass: begin it now, with this draw's pre-pass hoisted
    // with the others (D3D12MTL_EI_HOIST_FIRST, live, default 1). Before, its pre-pass got a compute
    // encoder of its own (~100 a frame in Expedition 33).
    if (!dispatch && ei_hoist_first_ && (kind_ != Kind::Render || gfx_.rts_dirty) && gfx_.pso && !gfx_.pso->async &&
        !gfx_.pso->placeholder && !skipped(gfx_.pso)) {
      hoist_first_ = c;
      begin_render_pass();
      hoist_first_ = nullptr;
    }
    // Hoisted pre-passes are met in order: a cursor, not a search (a search per ExecuteIndirect was
    // quadratic: ~3 us of CPU per command with 20,000 in a pass).
    if (!dispatch && kind_ == Kind::Render && !gfx_.rts_dirty) {
      while (hoisted_pos_ < hoisted_.size() && hoisted_[hoisted_pos_].cmd != c) hoisted_pos_++;
      if (hoisted_pos_ < hoisted_.size()) pre = &hoisted_[hoisted_pos_++];
    }
    if (dispatch && ei_cbatch_) {
      while (hoisted_c_pos_ < hoisted_c_.size() && hoisted_c_[hoisted_c_pos_].cmd != c) hoisted_c_pos_++;
      if (hoisted_c_pos_ >= hoisted_c_.size()) {
        hoist_ei_dispatches(c);
        while (hoisted_c_pos_ < hoisted_c_.size() && hoisted_c_[hoisted_c_pos_].cmd != c) hoisted_c_pos_++;
      }
      if (hoisted_c_pos_ < hoisted_c_.size()) pre = &hoisted_c_[hoisted_c_pos_++];
    }
    if (pre) {
      act_base = pre->act;
      act_stride = 32;
      root_base = pre->root_base;
    } else {
      // GPU pre-pass: per command i, copy (or zero, past the count, or when out of D3D12's limits)
      // the action arguments into a packed array, and build its top-level argument buffer from
      // the current one + patches.
      if (!root_src) {
        void *cpu = nullptr;
        root_src = up_.alloc(16, 16, &cpu);
        memset(cpu, 0, 16);
      }
      void *cpu = nullptr;
      uint64_t act_out = up_.alloc((uint64_t)c->max_count * 32, 16, &cpu);
      if (c->num_patches) root_base = up_.alloc((uint64_t)c->max_count * root_size, 16, &cpu);
      struct Params {
        uint64_t src, count, act_out, root_src, root_out;
        uint32_t stride, max, act_off, act_words, root_size, npatch;
        uint32_t patch[D3DMTL_MAX_EI_PATCHES * 3];
        uint32_t kind; // 0 draw, 1 draw indexed, 2 dispatch
      } *pp;
      uint64_t params = up_.alloc(sizeof(Params), 16, (void **)&pp);
      *pp = {c->args_va, c->count_va, act_out, root_src, root_base, c->stride, c->max_count, c->action_offset,
             act_size / 4, c->num_patches ? root_size : 0, std::min<uint32_t>(c->num_patches, D3DMTL_MAX_EI_PATCHES), {},
             dispatch ? 2u : c->kind == D3DMTL_EI_DRAW_INDEXED ? 1u : 0u};
      for (uint32_t k = 0; k < pp->npatch; k++) {
        pp->patch[k * 3 + 0] = c->patches[k].src_offset;
        pp->patch[k * 3 + 1] = c->patches[k].dst_offset;
        pp->patch[k * 3 + 2] = c->patches[k].size;
      }
      if (dispatch) {
        // Indirect dispatches: the pre-pass runs in the same compute encoder, ordered by
        // in-encoder barriers (an encoder of its own per ExecuteIndirect was the costliest
        // thing in a UE frame).
        id<MTL4ComputeCommandEncoder> enc = compute();
        const MTLStages st = MTLStageDispatch | MTLStageBlit;
        [enc barrierAfterEncoderStages:st beforeEncoderStages:st visibilityOptions:MTL4VisibilityOptionDevice];
        [enc setComputePipelineState:queue_->ei_prepare];
        [queue_->aux_args setAddress:params atIndex:0];
        [enc setArgumentTable:queue_->aux_args];
        [enc dispatchThreads:MTLSizeMake(c->max_count, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [enc barrierAfterEncoderStages:st beforeEncoderStages:st visibilityOptions:MTL4VisibilityOptionDevice];
        [enc setArgumentTable:queue_->args];
        cmp_.pso_dirty = true;
      } else {
        g_ei_unhoisted++;
        end_encoder();
        id<MTL4ComputeCommandEncoder> enc = [cb_ computeCommandEncoder];
        apply_pending_barrier(enc);
        [enc setComputePipelineState:queue_->ei_prepare];
        [queue_->aux_args setAddress:params atIndex:0];
        [enc setArgumentTable:queue_->aux_args];
        [enc dispatchThreads:MTLSizeMake(c->max_count, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [enc endEncoding];
        // apply_pending_barrier of the next encoder orders it after this one.
      }
      act_base = act_out;
      act_stride = 32;
    }

    if (dispatch) {
      if (cmp_.pso && (cmp_.pso->placeholder || skipped(cmp_.pso))) return;
      if (!cmp_.pso || !cmp_.pso->compute) { BERR("ExecuteIndirect dispatch without a compute pipeline"); return; }
      id<MTL4ComputeCommandEncoder> enc = compute();
      if (cmp_.pso_dirty) {
        [enc setComputePipelineState:cmp_.pso->compute];
        cmp_.pso_dirty = false;
      }
      bind_heaps();
      for (uint32_t i = 0; i < c->max_count; i++) {
        [queue_->args setAddress:root_base ? root_base + (uint64_t)i * root_size : (root_src ? root_src : 0)
                         atIndex:kIRArgumentBufferBindPoint];
        [enc dispatchThreadgroupsWithIndirectBuffer:act_base + i * act_stride threadsPerThreadgroup:cmp_.pso->threads];
      }
      return;
    }

    if (!prepare_draw()) return;
    if (gfx_.pso->gs) { // TODO: indirect draws through an emulated geometry shader
      static int n;
      if (n++ < 5) BERR("ExecuteIndirect draw with a geometry shader pipeline (%s): skipped", gfx_.pso->name.c_str());
      return;
    }
    if (gfx_.pso->writes_uav) pass_uav_ = true;
    void *cpu = nullptr;
    uint64_t uniforms = up_.alloc(16, 16, &cpu);
    *static_cast<uint16_t *>(cpu) = c->kind == D3DMTL_EI_DRAW_INDEXED ? (uint16_t)(gfx_.ib.index_type + 1) : 0;
    [queue_->args setAddress:uniforms atIndex:kIRArgumentBufferUniformsBindPoint];
    if (c->kind == D3DMTL_EI_DRAW_INDEXED && !gfx_.ib.va) { BERR("ExecuteIndirect: indexed draws without an index buffer"); return; }
    for (uint32_t i = 0; i < c->max_count; i++) {
      uint64_t act = act_base + i * act_stride;
      if (root_base) [queue_->args setAddress:root_base + (uint64_t)i * root_size atIndex:kIRArgumentBufferBindPoint];
      [queue_->args setAddress:act atIndex:kIRArgumentBufferDrawArgumentsBindPoint]; // MSC reads the same struct
      if (c->kind == D3DMTL_EI_DRAW)
        [render_ drawPrimitives:(MTLPrimitiveType)c->primitive indirectBuffer:act];
      else
        [render_ drawIndexedPrimitives:(MTLPrimitiveType)c->primitive indexType:(MTLIndexType)gfx_.ib.index_type
                           indexBuffer:gfx_.ib.va indexBufferLength:gfx_.ib.size indirectBuffer:act];
    }
  }

  id<MTL4ComputeCommandEncoder> compute() {
    if (kind_ != Kind::Compute) {
      end_encoder();
      compute_ = [cb_ computeCommandEncoder];
      kind_ = Kind::Compute;
      apply_pending_barrier(compute_);
      [compute_ setArgumentTable:queue_->args];
      cmp_.pso_dirty = true; // pipeline state does not survive encoders
    }
    return compute_;
  }

  void bind_heaps() {
    if (heaps_.resource_heap) [queue_->args setAddress:heaps_.resource_heap atIndex:kIRDescriptorHeapBindPoint];
    if (heaps_.sampler_heap) [queue_->args setAddress:heaps_.sampler_heap atIndex:kIRSamplerHeapBindPoint];
  }

  // The voxel kernels in place of UE's SSGI dispatch (D3D12MTL_SSGI_VOXEL=1).
  bool dispatch_ssgi(id<MTL4ComputeCommandEncoder> enc, const d3dmtl_cmd_dispatch *c) {
    SsgiVoxel *V = ssgi_voxel(queue_->device);
    if (!V) return false;
    static const bool diag = getenv("D3D12MTL_SSGI_VOXEL_DEBUG") != nullptr;
    if (++V->calls % 300 == 1 && diag) { // diagnostics: filled voxels (read without synchronisation)
      const uint32_t *w = (const uint32_t *)V->grid.contents;
      uint32_t filled = 0, newest = 0;
      for (uint32_t i = 0; i < 64 * 64 * 64; i++)
        if (w[i]) { filled++; newest = std::max(newest, w[i] >> 24); }
      uint32_t *dbg = (uint32_t *)((uint8_t *)V->grid.contents + 64 * 64 * 64 * 4);
      const float *f = (const float *)dbg;
      BERR("SSGI voxel: dispatch %u (%ux%u groups): %u voxels filled, newest stamp %u; inject threads %u sky %u window %u "
           "offscreen %u nan %u written %u; centre z %g world %g %g %g camera %g %g %g screen %g %g full %g %g",
           V->calls, c->x, c->y, filled, newest, dbg[0], dbg[1], dbg[2], dbg[3], dbg[4], dbg[5], f[8], f[9], f[10], f[11],
           f[12], f[13], f[14], f[15], f[16], f[17], f[18]);
      BERR("SSGI voxel: gather threads %u, outputs %gx%g / %gx%g, lit %u occluded %u bounce %u; u0 holds %g %g %g %g, u1 %g; right after: %g %g %g %g, %g (w %g); write+read %g %g %g %g (w %g mips %g); uint %#x %u float view %#x meta %#x; own texture %g -> %g; via copied id %g (w %g)",
           dbg[24], f[25], f[26], f[27], f[28], dbg[29], dbg[30], dbg[31], f[32], f[33], f[34], f[35], f[36], f[40], f[41], f[42], f[43], f[44], f[45], f[46], f[47], f[48], f[49], f[50], f[51], dbg[52], dbg[53], dbg[54], dbg[55], f[56], f[57], f[58], f[59]);
      const uint64_t *ids = (const uint64_t *)(dbg + 60);
      BERR("SSGI voxel: u0 id %#llx: %s; u1 id %#llx: %s; t0 id %#llx: %s", (unsigned long long)ids[0], view_desc(ids[0]).c_str(),
           (unsigned long long)ids[1], view_desc(ids[1]).c_str(), (unsigned long long)ids[2], view_desc(ids[2]).c_str());
      BERR("SSGI voxel: %u blits, %u without a matching output", V->blits, V->missed);
      BERR("SSGI voxel: residency u0: %s; u1: %s; t0: %s", view_residency(queue_->device, ids[0]).c_str(),
           view_residency(queue_->device, ids[1]).c_str(), view_residency(queue_->device, ids[2]).c_str());
      memset(dbg, 0, 32);
      dbg[24] = dbg[29] = dbg[30] = dbg[31] = 0;
    }
    bind_heaps();
    SsgiParams base = {};
    base.root = cmp_.root_args;
    base.grid = V->grid.gpuAddress;
    memcpy(base.top, cmp_.pso->ssgi_top, sizeof(base.top));
    memcpy(base.index, cmp_.pso->ssgi_index, sizeof(base.index));
    base.vox_w = base.vox_r = base.vox_s = V->vox.gpuResourceID;
    base.out_w = c->x * 4;
    base.out_h = c->y * 4;
    base.voxel = V->voxel;
    base.gi_scale = V->gi_scale;
    base.max_age = V->max_age;
    base.ao_strength = V->ao_strength;
    base.dbg_tex = V->dbg.gpuResourceID;
    if (!V->own_gi || V->own_gi.width != base.out_w || V->own_gi.height != base.out_h) {
      MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:base.out_w
                                                                                    height:base.out_h mipmapped:NO];
      od.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
      od.storageMode = MTLStorageModePrivate;
      od.hazardTrackingMode = MTLHazardTrackingModeUntracked;
      if (V->own_gi) { queue_->device->remove(V->own_gi); queue_->device->remove(V->own_ao); }
      V->own_gi = [queue_->device->mtl newTextureWithDescriptor:od];
      od.pixelFormat = MTLPixelFormatR16Float;
      V->own_ao = [queue_->device->mtl newTextureWithDescriptor:od];
      queue_->device->add(V->own_gi);
      queue_->device->add(V->own_ao);
      queue_->device->commit_residency();
    }
    base.own_gi = V->own_gi.gpuResourceID;
    base.own_ao = V->own_ao.gpuResourceID;
    const MTLStages st = MTLStageDispatch;
    auto run = [&](id<MTLComputePipelineState> pso, uint32_t lod, MTLSize grid, MTLSize tg) {
      void *cpu = nullptr;
      uint64_t gpu = up_.alloc(sizeof(SsgiParams), 16, &cpu);
      base.lod = lod;
      memcpy(cpu, &base, sizeof(base));
      [enc setComputePipelineState:pso];
      [queue_->aux_args setAddress:gpu atIndex:0];
      [enc dispatchThreads:grid threadsPerThreadgroup:tg];
      [enc barrierAfterEncoderStages:st beforeEncoderStages:st visibilityOptions:MTL4VisibilityOptionDevice];
    };
    [enc setArgumentTable:queue_->aux_args];
    static const bool stock = getenv("D3D12MTL_SSGI_VOXEL_STOCK") != nullptr; // with _DEBUG: compare with the game's pass
    if (stock) { // diagnostics: the game's own pass, then a look at its outputs
      [enc setArgumentTable:queue_->args];
      [queue_->args setAddress:cmp_.root_args atIndex:kIRArgumentBufferBindPoint];
      [enc setComputePipelineState:cmp_.pso->compute];
      [enc dispatchThreadgroups:MTLSizeMake(c->x, c->y, c->z) threadsPerThreadgroup:cmp_.pso->threads];
      [enc barrierAfterEncoderStages:st beforeEncoderStages:st visibilityOptions:MTL4VisibilityOptionDevice];
      [enc setArgumentTable:queue_->aux_args];
      run(V->check, 99, MTLSizeMake(1, 1, 1), MTLSizeMake(1, 1, 1));
      [enc setArgumentTable:queue_->args];
      cmp_.pso_dirty = true;
      return true;
    }
    run(V->inject, 0, MTLSizeMake((base.out_w + 1) / 2, (base.out_h + 1) / 2, 1), MTLSizeMake(8, 8, 1));
    run(V->resolve, 0, MTLSizeMake(64, 64, 64), MTLSizeMake(4, 4, 4));
    for (uint32_t lod = 1; lod < 7; lod++) {
      uint32_t n = 64u >> lod;
      run(V->down, lod, MTLSizeMake(n, n, n), MTLSizeMake(std::min(n, 4u), std::min(n, 4u), std::min(n, 4u)));
    }
    run(V->gather, 0, MTLSizeMake(base.out_w, base.out_h, 1), MTLSizeMake(8, 8, 1));
    // The pass's UAVs: the check kernel records their resource IDs each time (the SSGI outputs
    // come from UE's texture pool and stay the same between frames); the blit uses the last ones.
    {
      const uint64_t *ids = (const uint64_t *)((const uint8_t *)V->grid.contents + 64 * 64 * 64 * 4 + 240);
      id<MTLTexture> gi = view_object(ids[0]), ao = view_object(ids[1]);
      auto fits = [&](id<MTLTexture> t, id<MTLTexture> own) {
        return t && t.pixelFormat == own.pixelFormat && t.width + 8 >= own.width && t.height + 8 >= own.height && t.width <= own.width &&
               t.height <= own.height;
      };
      if (fits(gi, V->own_gi) && fits(ao, V->own_ao)) {
        const MTLSize sz = MTLSizeMake(std::min<NSUInteger>(gi.width, V->own_gi.width), std::min<NSUInteger>(gi.height, V->own_gi.height), 1);
        [enc copyFromTexture:V->own_gi sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:sz
                   toTexture:gi destinationSlice:0 destinationLevel:gi.parentRelativeLevel destinationOrigin:MTLOriginMake(0, 0, 0)];
        [enc copyFromTexture:V->own_ao sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:sz
                   toTexture:ao destinationSlice:0 destinationLevel:ao.parentRelativeLevel destinationOrigin:MTLOriginMake(0, 0, 0)];
        V->blits++;
      } else {
        V->missed++;
      }
      const MTLStages sb = MTLStageDispatch | MTLStageBlit;
      [enc barrierAfterEncoderStages:sb beforeEncoderStages:sb visibilityOptions:MTL4VisibilityOptionDevice];
    }
    run(V->check, 0, MTLSizeMake(1, 1, 1), MTLSizeMake(1, 1, 1));
    [enc setArgumentTable:queue_->args];
    cmp_.pso_dirty = true;
    return true;
  }

  void dispatch_compute(const d3dmtl_cmd_dispatch *c) {
    peek_after_draw_ = false;
    if (cmp_.pso && (cmp_.pso->placeholder || skipped(cmp_.pso))) return;
    sum_->dispatches++;
    sum_->use(cmp_.pso);
    if (!cmp_.pso || !cmp_.pso->compute) { BERR("dispatch without a compute pipeline state"); return; }
    id<MTL4ComputeCommandEncoder> enc = compute();
    if (cmp_.pso->ssgi && cmp_.root_args && dispatch_ssgi(enc, c)) return;
    if (cmp_.pso_dirty) {
      [enc setComputePipelineState:cmp_.pso->compute];
      cmp_.pso_dirty = false;
    }
    if (!cmp_.root_args) {
      void *cpu = nullptr;
      cmp_.root_args = up_.alloc(16, 16, &cpu);
      memset(cpu, 0, 16);
    }
    bind_heaps();
    [queue_->args setAddress:cmp_.root_args atIndex:kIRArgumentBufferBindPoint];
    [enc dispatchThreadgroups:MTLSizeMake(c->x, c->y, c->z) threadsPerThreadgroup:cmp_.pso->threads];
    if (peek_active && cmp_.pso->probe) probe(enc, c);
    if (sync_all())
      [enc barrierAfterEncoderStages:MTLStageDispatch | MTLStageBlit beforeEncoderStages:MTLStageDispatch | MTLStageBlit
               visibilityOptions:MTL4VisibilityOptionDevice];
  }

  void probe(id<MTL4ComputeCommandEncoder> enc, const d3dmtl_cmd_dispatch *c) {
    id<MTLComputePipelineState> pso = probe_pipeline(queue_->device);
    if (!pso) return;
    id<MTLBuffer> out = [queue_->device->mtl newBufferWithLength:256 options:MTLResourceStorageModeShared];
    memset(out.contents, 0xff, 256);
    queue_->device->add(out);
    queue_->device->commit_residency();
    void *cpu = nullptr;
    uint64_t params = up_.alloc(16, 16, &cpu);
    uint64_t pv[2] = {cmp_.root_args, out.gpuAddress};
    memcpy(cpu, pv, 16);
    const MTLStages st = MTLStageDispatch | MTLStageBlit;
    [enc barrierAfterEncoderStages:st beforeEncoderStages:st visibilityOptions:MTL4VisibilityOptionDevice];
    [enc setComputePipelineState:pso];
    [queue_->aux_args setAddress:params atIndex:0];
    [enc setArgumentTable:queue_->aux_args];
    [enc dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [enc barrierAfterEncoderStages:st beforeEncoderStages:st visibilityOptions:MTL4VisibilityOptionDevice];
    [enc setArgumentTable:queue_->args];
    cmp_.pso_dirty = true;
    [enc setComputePipelineState:cmp_.pso->compute];
    cmp_.pso_dirty = false;
    std::string names = "PROBE dispatch " + std::to_string(c->x) + "x" + std::to_string(c->y) + "x" + std::to_string(c->z) +
                        " root " + std::to_string(cmp_.root_args);
    std::lock_guard<std::mutex> g(peek_lock);
    peek_entries.push_back({queue_, queue_->submits + 1, peek_seq++, out, MTLPixelFormatInvalid, 0, 0, 0, 0, 0, names});
  }

  // MetalFX temporal upscale (the FFX upscaler replacement, src/ffx_metalfx). MetalFX encodes its
  // own encoders; a fence orders them after everything before (an empty encoder that waits for all
  // earlier work updates it) and the queue barrier of our next encoder orders what follows.
  void metalfx_upscale(const d3dmtl_cmd_metalfx_upscale *c) {
    Device *d = queue_->device;
    id<MTLTexture> color = borrow<id<MTLTexture>>(c->color), depth = borrow<id<MTLTexture>>(c->depth),
                   motion = borrow<id<MTLTexture>>(c->motion), output = borrow<id<MTLTexture>>(c->output);
    id<MTLTexture> exposure = c->exposure ? borrow<id<MTLTexture>>(c->exposure) : nil;
    if (!color || !depth || !motion || !output) return;
    const bool auto_exposure = (c->flags & D3DMTL_MFX_AUTO_EXPOSURE) || !exposure || exposure.pixelFormat != MTLPixelFormatR16Float;
    // Scalers are kept per configuration (formats, sizes).
    struct Key {
      MTLPixelFormat cf, df, mf, of;
      NSUInteger iw, ih, ow, oh;
      bool ae, dmv, jmv;
      bool operator==(const Key &o) const { return !memcmp(this, &o, sizeof(*this)); }
    } key;
    memset(&key, 0, sizeof(key));
    // Sizes from the textures themselves: a game may state an upscale size a few pixels larger than
    // its output texture (Lies of P: 1728x1120 for a 1728x1117 window), and a scaler made for the
    // larger size wrote nothing: a black scene under the UI.
    key = {color.pixelFormat, depth.pixelFormat, motion.pixelFormat, output.pixelFormat, color.width, color.height,
           output.width, output.height, auto_exposure, (c->flags & D3DMTL_MFX_DISPLAY_RES_MV) != 0,
           (c->flags & D3DMTL_MFX_JITTERED_MV) != 0};
    // Never destroyed: game threads may still present while the process exits.
    static std::mutex &lock = *new std::mutex;
    static auto &scalers = *new std::vector<std::pair<Key, id<MTL4FXTemporalScaler>>>;
    static id<MTLFence> fence;
    id<MTL4FXTemporalScaler> sc = nil;
    {
      std::lock_guard<std::mutex> g(lock);
      for (auto &e : scalers)
        if (e.first == key) sc = e.second;
      if (!sc) {
        MTLFXTemporalScalerDescriptor *td = [MTLFXTemporalScalerDescriptor new];
        td.colorTextureFormat = key.cf;
        td.depthTextureFormat = key.df;
        td.motionTextureFormat = key.mf;
        td.outputTextureFormat = key.of;
        td.inputWidth = key.iw;
        td.inputHeight = key.ih;
        td.outputWidth = key.ow;
        td.outputHeight = key.oh;
        td.autoExposureEnabled = key.ae;
        td.inputContentPropertiesEnabled = YES;
        td.inputContentMinScale = [MTLFXTemporalScalerDescriptor supportedInputContentMinScaleForDevice:d->mtl];
        td.inputContentMaxScale = [MTLFXTemporalScalerDescriptor supportedInputContentMaxScaleForDevice:d->mtl];
        if (@available(macOS 27.0, *)) {
          td.outputResolutionMotionVectorsEnabled = key.dmv;   // DLSS from Unreal: dilated, output-size vectors
          td.jitteredMotionVectorsEnabled = key.jmv;
        }
        sc = [td newTemporalScalerWithDevice:d->mtl compiler:d->compiler];
        BERR("MetalFX: temporal scaler %lux%lu -> %lux%lu, formats colour %lu depth %lu motion %lu output %lu, auto exposure %d, "
             "motion texture %lux%lu, output-size motion %d, jittered motion %d: %s",
             (unsigned long)key.iw, (unsigned long)key.ih, (unsigned long)key.ow, (unsigned long)key.oh, (unsigned long)key.cf,
             (unsigned long)key.df, (unsigned long)key.mf, (unsigned long)key.of, key.ae, (unsigned long)motion.width,
             (unsigned long)motion.height, key.dmv, key.jmv, sc ? "ok" : "FAILED");
        if (!sc) return;
        auto missing = [](id<MTLTexture> t, MTLTextureUsage want) { return (t.usage & want) != want; };
        if (missing(color, sc.colorTextureUsage) || missing(depth, sc.depthTextureUsage) || missing(motion, sc.motionTextureUsage) ||
            missing(output, sc.outputTextureUsage))
          BERR("MetalFX: texture usage missing (colour %#lx/%#lx depth %#lx/%#lx motion %#lx/%#lx output %#lx/%#lx)",
               (unsigned long)color.usage, (unsigned long)sc.colorTextureUsage, (unsigned long)depth.usage,
               (unsigned long)sc.depthTextureUsage, (unsigned long)motion.usage, (unsigned long)sc.motionTextureUsage,
               (unsigned long)output.usage, (unsigned long)sc.outputTextureUsage);
        // Window size changes (alt-tab, fullscreen) make new scalers; keep only the newest few.
        if (scalers.size() >= 4) scalers.erase(scalers.begin());
        scalers.push_back({key, sc});
      }
      if (!fence) fence = [d->mtl newFence];
    }
    hud_note_upscale((uint32_t)std::min<NSUInteger>(c->render_w ? c->render_w : color.width, color.width),
                     (uint32_t)std::min<NSUInteger>(c->render_h ? c->render_h : color.height, color.height), (uint32_t)output.width,
                     (uint32_t)output.height);
    sc.colorTexture = color;
    sc.depthTexture = depth;
    sc.motionTexture = motion;
    sc.outputTexture = output;
    sc.exposureTexture = auto_exposure ? nil : exposure;
    sc.inputContentWidth = std::min<NSUInteger>(c->render_w ? c->render_w : color.width, color.width);
    sc.inputContentHeight = std::min<NSUInteger>(c->render_h ? c->render_h : color.height, color.height);
    sc.jitterOffsetX = c->jitter_x;
    sc.jitterOffsetY = c->jitter_y;
    sc.motionVectorScaleX = c->mv_scale_x;
    sc.motionVectorScaleY = c->mv_scale_y;
    sc.preExposure = c->pre_exposure > 0 ? c->pre_exposure : 1.0f;
    sc.reset = (c->flags & D3DMTL_MFX_RESET) != 0;
    sc.depthReversed = (c->flags & D3DMTL_MFX_DEPTH_REVERSED) != 0;
    sc.fence = fence;
    flush_clears();
    end_encoder();
    id<MTL4ComputeCommandEncoder> before = [cb_ computeCommandEncoder];
    apply_pending_barrier(before);
    [before updateFence:fence afterEncoderStages:MTLStageDispatch | MTLStageBlit]; // the stages a compute encoder has
    [before endEncoding];
    [sc encodeToCommandBuffer:cb_];
    if (tsprof_) ts_mark("MetalFX upscale");
    sum_->encoders++;
    // MetalFX's encoders are queue work: the next encoder's queue barrier waits for them.
    pending_after_ = pending_before_ = MTLStageAll;
    pending_vis_ = MTL4VisibilityOptionDevice;
  }

  // Output-size motion vectors -> depth's size (D3DMTL_MFX_FG_MOTION_RESAMPLE), into one of two
  // textures of our own used in turn (the interpolation reads it at the next present).
  id<MTLTexture> resample_motion(const d3dmtl_cmd_metalfx_fg_prepare *c, id<MTLTexture> depth, id<MTLTexture> motion) {
    Device *d = queue_->device;
    if (!queue_->resample_motion || !queue_->tex_args) return motion;
    id<MTLTexture> __strong &t = queue_->mv_resampled[queue_->mv_resampled_next++ & 1];
    if (!t || t.width != depth.width || t.height != depth.height || t.pixelFormat != motion.pixelFormat) {
      if (t) d->remove(t);
      MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:motion.pixelFormat width:depth.width
                                                                                  height:depth.height mipmapped:NO];
      td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
      td.storageMode = MTLStorageModePrivate;
      t = [d->mtl newTextureWithDescriptor:td];
      if (!t) return motion;
      d->add(t);
      d->commit_residency();
      BLOG("frame generation: motion %lux%lu resampled to depth's %lux%lu (content %ux%u)", (unsigned long)motion.width,
           (unsigned long)motion.height, (unsigned long)depth.width, (unsigned long)depth.height, c->render_w, c->render_h);
    }
    struct { float rx, ry; uint32_t cw, ch; } r;
    r.cw = c->render_w ? std::min<uint32_t>(c->render_w, (uint32_t)depth.width) : (uint32_t)depth.width;
    r.ch = c->render_h ? std::min<uint32_t>(c->render_h, (uint32_t)depth.height) : (uint32_t)depth.height;
    r.rx = (float)motion.width / (float)r.cw;
    r.ry = (float)motion.height / (float)r.ch;
    void *cpu = nullptr;
    uint64_t va = up_.alloc(sizeof(r), 16, &cpu);
    memcpy(cpu, &r, sizeof(r));
    flush_clears();
    end_encoder();
    id<MTL4ComputeCommandEncoder> enc = [cb_ computeCommandEncoder];
    apply_pending_barrier(enc);
    [enc setComputePipelineState:queue_->resample_motion];
    [queue_->tex_args setTexture:motion.gpuResourceID atIndex:0];
    [queue_->tex_args setTexture:t.gpuResourceID atIndex:1];
    [queue_->tex_args setAddress:va atIndex:0];
    [enc setArgumentTable:queue_->tex_args];
    [enc dispatchThreads:MTLSizeMake(t.width, t.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [enc endEncoding];
    sum_->encoders++;
    pending_after_ = MTLStageDispatch;
    pending_before_ = MTLStageAll;
    pending_vis_ = MTL4VisibilityOptionDevice;
    return t;
  }

  // MetalFX frame interpolation into a given texture (DLSS frame generation: our NGX core records it
  // into the list Streamline's sl.dlss_g evaluates). Interpolators are kept per configuration.
  void metalfx_interpolate(const d3dmtl_cmd_metalfx_interpolate *c) {
    Device *d = queue_->device;
    id<MTLTexture> prev = borrow<id<MTLTexture>>(c->prev_color), color = borrow<id<MTLTexture>>(c->color),
                   depth = borrow<id<MTLTexture>>(c->depth), motion = borrow<id<MTLTexture>>(c->motion),
                   output = borrow<id<MTLTexture>>(c->output);
    id<MTLTexture> ui = c->ui ? borrow<id<MTLTexture>>(c->ui) : nil;
    if (!prev || !color || !depth || !motion || !output) return;
    struct Key {
      MTLPixelFormat cf, df, mf, of, uf;
      NSUInteger iw, ih, ow, oh;
      bool operator==(const Key &o) const { return !memcmp(this, &o, sizeof(*this)); }
    } key;
    memset(&key, 0, sizeof(key));
    key = {color.pixelFormat, depth.pixelFormat, motion.pixelFormat, output.pixelFormat, ui ? ui.pixelFormat : MTLPixelFormatInvalid,
           depth.width, depth.height, output.width, output.height};
    static std::mutex &lock = *new std::mutex;
    static auto &interps = *new std::vector<std::pair<Key, id<MTL4FXFrameInterpolator>>>;
    static id<MTLFence> fence;
    id<MTL4FXFrameInterpolator> fi = nil;
    {
      std::lock_guard<std::mutex> g(lock);
      for (auto &e : interps)
        if (e.first == key) fi = e.second;
      if (!fi) {
        MTLFXFrameInterpolatorDescriptor *fd = [MTLFXFrameInterpolatorDescriptor new];
        fd.colorTextureFormat = key.cf;
        fd.outputTextureFormat = key.of;
        fd.depthTextureFormat = key.df;
        fd.motionTextureFormat = key.mf;
        if (ui) fd.uiTextureFormat = key.uf;
        fd.inputWidth = key.iw;
        fd.inputHeight = key.ih;
        fd.outputWidth = key.ow;
        fd.outputHeight = key.oh;
        fi = [fd newFrameInterpolatorWithDevice:d->mtl compiler:d->compiler];
        BERR("MetalFX: frame interpolator %lux%lu -> %lux%lu, formats colour %lu depth %lu motion %lu ui %lu output %lu: %s",
             (unsigned long)key.iw, (unsigned long)key.ih, (unsigned long)key.ow, (unsigned long)key.oh, (unsigned long)key.cf,
             (unsigned long)key.df, (unsigned long)key.mf, (unsigned long)key.uf, (unsigned long)key.of, fi ? "ok" : "FAILED");
        if (!fi) return;
        auto missing = [](id<MTLTexture> t, MTLTextureUsage want) { return t && (t.usage & want) != want; };
        if (missing(color, fi.colorTextureUsage) || missing(prev, fi.colorTextureUsage) || missing(depth, fi.depthTextureUsage) ||
            missing(motion, fi.motionTextureUsage) || missing(output, fi.outputTextureUsage) || missing(ui, fi.uiTextureUsage))
          BERR("MetalFX: interpolator texture usage missing (colour %#lx prev %#lx /%#lx depth %#lx/%#lx motion %#lx/%#lx output %#lx/%#lx)",
               (unsigned long)color.usage, (unsigned long)prev.usage, (unsigned long)fi.colorTextureUsage, (unsigned long)depth.usage,
               (unsigned long)fi.depthTextureUsage, (unsigned long)motion.usage, (unsigned long)fi.motionTextureUsage,
               (unsigned long)output.usage, (unsigned long)fi.outputTextureUsage);
        if (interps.size() >= 4) interps.erase(interps.begin());
        interps.push_back({key, fi});
      }
      if (!fence) fence = [d->mtl newFence];
    }
    // Non-finite motion vectors (Streamline's invalid marker) become 0 in a copy of our own.
    // D3D12MTL_DLSSG_RAW_MV=1 hands MetalFX the game's texture as it is.
    static const bool raw_mv = getenv("D3D12MTL_DLSSG_RAW_MV") && getenv("D3D12MTL_DLSSG_RAW_MV")[0] == '1';
    id<MTLTexture> mv = motion;
    if (!raw_mv && queue_->sanitize_motion && queue_->tex_args) {
      id<MTLTexture> __strong &t = queue_->mv_scratch;
      if (!t || t.width != motion.width || t.height != motion.height || t.pixelFormat != motion.pixelFormat) {
        if (t) d->remove(t);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:motion.pixelFormat width:motion.width
                                                                                    height:motion.height mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | fi.motionTextureUsage;
        td.storageMode = MTLStorageModePrivate;
        t = [d->mtl newTextureWithDescriptor:td];
        if (t) {
          d->add(t);
          d->commit_residency();
        }
      }
      if (t) {
        flush_clears();
        end_encoder();
        id<MTL4ComputeCommandEncoder> enc = [cb_ computeCommandEncoder];
        apply_pending_barrier(enc);
        [enc setComputePipelineState:queue_->sanitize_motion];
        [queue_->tex_args setTexture:motion.gpuResourceID atIndex:0];
        [queue_->tex_args setTexture:t.gpuResourceID atIndex:1];
        [enc setArgumentTable:queue_->tex_args];
        [enc dispatchThreads:MTLSizeMake(t.width, t.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [enc endEncoding];
        sum_->encoders++;
        pending_after_ = MTLStageDispatch;
        pending_before_ = MTLStageAll;
        pending_vis_ = MTL4VisibilityOptionDevice;
        mv = t;
      }
    }
    fi.colorTexture = color;
    fi.prevColorTexture = prev;
    fi.depthTexture = depth;
    fi.motionTexture = mv;
    fi.outputTexture = output;
    fi.uiTexture = ui;
    fi.uiTextureComposited = NO;
    fi.motionVectorScaleX = c->mv_scale_x;
    fi.motionVectorScaleY = c->mv_scale_y;
    fi.jitterOffsetX = c->jitter_x;
    fi.jitterOffsetY = c->jitter_y;
    fi.deltaTime = c->delta_time_ms > 0 ? c->delta_time_ms / 1000.0f : 1.0f / 30.0f;
    fi.nearPlane = c->near_plane;
    fi.farPlane = c->far_plane;
    fi.fieldOfView = c->fov_y * 57.29578f;
    fi.aspectRatio = c->aspect > 0 ? c->aspect : (float)output.width / (float)output.height;
    fi.shouldResetHistory = (c->flags & D3DMTL_MFX_RESET) != 0;
    fi.depthReversed = (c->flags & D3DMTL_MFX_DEPTH_REVERSED) != 0;
    fi.contentWidth = std::min<NSUInteger>(c->depth_w ? c->depth_w : depth.width, depth.width);
    fi.contentHeight = std::min<NSUInteger>(c->depth_h ? c->depth_h : depth.height, depth.height);
    fi.fence = fence;
    flush_clears();
    end_encoder();
    id<MTL4ComputeCommandEncoder> before = [cb_ computeCommandEncoder];
    apply_pending_barrier(before);
    [before updateFence:fence afterEncoderStages:MTLStageDispatch | MTLStageBlit];
    [before endEncoding];
    [fi encodeToCommandBuffer:cb_];
    sum_->encoders++;
    pending_after_ = pending_before_ = MTLStageAll;
    pending_vis_ = MTL4VisibilityOptionDevice;
  }

  void apply_pending_barrier(id<MTL4CommandEncoder> enc) {
    {
      const bool render = [enc conformsToProtocol:@protocol(MTL4RenderCommandEncoder)];
      int why = !encoders_ ? 0 : app_barrier_ ? 1 : 2 + (last_render_ ? 0 : 2) + (render ? 0 : 1);
      g_enc_start[why]++;
      app_barrier_ = false;
      last_render_ = render;
    }
    // Metal 4 runs encoders concurrently, across command buffers of the queue too, unless a
    // barrier orders them. D3D12 orders some work without an application barrier (a clear and the
    // draws that follow on the same render target, render-target writes between passes), and work
    // of an earlier ExecuteCommandLists (or an earlier list of the same call) is complete before the
    // next one starts: resources decay to COMMON and are promoted again without barriers, which
    // Unreal relies on. So every encoder waits for all earlier work of the queue, the first of a
    // command list included (it did not until 2026-11-27: intermittent GPU timeouts and garbage
    // in Expedition 33 that went away whenever the GPU ran slower). Coarse; refined in M5.
    {
      const MTLStages all = MTLStageVertex | MTLStageObject | MTLStageMesh | MTLStageFragment | MTLStageDispatch | MTLStageBlit;
      pending_after_ |= all;
      pending_before_ |= all;
      pending_vis_ |= MTL4VisibilityOptionDevice;
    }
    encoders_++;
    sum_->encoders++;
    if (pending_after_) {
      sum_->barriers++;
      [enc barrierAfterQueueStages:pending_after_ beforeStages:pending_before_ visibilityOptions:pending_vis_];
      pending_after_ = 0;
      pending_before_ = 0;
      pending_vis_ = MTL4VisibilityOptionNone;
    }
  }

  uint16_t cur_op_ = 0;
  void end_encoder() {
    if (kind_ == Kind::Render) g_pass_end_by[cur_op_ < 63 ? cur_op_ : 63]++;
    if (kind_ != Kind::None && sync_all()) {
      pending_after_ = pending_before_ = MTLStageAll;
      pending_vis_ = MTL4VisibilityOptionDevice;
    }
    if (kind_ == Kind::Compute) [compute_ endEncoding];
    if (kind_ == Kind::Render) [render_ endEncoding];
    if (tsprof_ && kind_ != Kind::None) {
      const Pipeline *ps = kind_ == Kind::Compute ? cmp_.pso : gfx_.pso;
      std::string ops;
      for (int b = 0; b < 64; b++)
        if (ts_ops_ & (1ull << b) && b != D3DMTL_CMD_BARRIER && b != D3DMTL_CMD_SET_COMPUTE_PSO && b != D3DMTL_CMD_SET_COMPUTE_ROOT_ARGS &&
            b != D3DMTL_CMD_SET_DESCRIPTOR_HEAPS && b != D3DMTL_CMD_SET_ROOT_ARGS && b != D3DMTL_CMD_SET_PSO)
          ops += (ops.empty() ? " ops " : ",") + std::to_string(b);
      ts_mark(std::string(kind_ == Kind::Compute ? "C #" : "R #") + std::to_string(ps ? ps->id : 0) + " " + (ps ? ps->name.substr(0, 40) : "") + ts_what_ +
              (kind_ == Kind::Compute ? ops : ""));
    }
    ts_what_.clear();
    ts_ops_ = 0;
    continuing_pass_ = false;
    if (kind_ == Kind::Render && profile_on()) {
      for (void *t : cur_att_) stored_[t] = work_stamp_;
      g_att_stored += (uint32_t)cur_att_.size();
      cur_att_.clear();
    }
    if (kind_ == Kind::Render && peek_tex_) peek_copy();
    compute_ = nil;
    render_ = nil;
    kind_ = Kind::None;
  }

  // D3D12MTL_PEEK_DIR: copies a centred crop of the pass's render target 0 for peek_present.
  void peek_copy() {
    id<MTLTexture> t = peek_tex_;
    peek_tex_ = nil;
    if (!peek_wanted(peek_names_, (uint32_t)t.width >> peek_level_)) return;
    uint32_t bpp = peek_bpp(t.pixelFormat);
    if (!bpp || t.sampleCount > 1) return;
    bool vol = t.textureType == MTLTextureType3D;
    uint32_t fw = std::max<uint32_t>(1, (uint32_t)t.width >> peek_level_), fh = std::max<uint32_t>(1, (uint32_t)t.height >> peek_level_);
    uint32_t w = std::min<uint32_t>(fw, 1024), h = std::min<uint32_t>(fh, 1024), bpr = (w * bpp + 255) & ~255u;
    {
      std::lock_guard<std::mutex> g(peek_lock);
      if (peek_bytes + (uint64_t)bpr * h > peek_budget()) return;
      peek_bytes += (uint64_t)bpr * h;
    }
    id<MTLBuffer> b = [queue_->device->mtl newBufferWithLength:(NSUInteger)bpr * h options:MTLResourceStorageModeShared];
    queue_->device->add(b);
    queue_->device->commit_residency();
    id<MTL4ComputeCommandEncoder> enc = [cb_ computeCommandEncoder];
    [enc barrierAfterQueueStages:MTLStageFragment beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
    [enc copyFromTexture:t sourceSlice:vol ? 0 : peek_slice_ sourceLevel:peek_level_ sourceOrigin:MTLOriginMake((fw - w) / 2, (fh - h) / 2, vol ? std::max<NSUInteger>(1, t.depth >> peek_level_) / 2 : 0)
              sourceSize:MTLSizeMake(w, h, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:bpr
 destinationBytesPerImage:(NSUInteger)bpr * h];
    [enc endEncoding];
    pending_after_ |= MTLStageBlit; // the next pass may overwrite the target
    pending_before_ |= MTLStageAll;
    pending_vis_ = MTL4VisibilityOptionDevice;
    std::lock_guard<std::mutex> g(peek_lock);
    peek_entries.push_back({queue_, queue_->submits + 1, peek_seq++, b, t.pixelFormat, w, h, bpr, fw, fh, peek_names_});
  }

  void peek_uav(const d3dmtl_cmd_peek *c) {
    if (!peek_active || !c->texture || kind_ == Kind::None) return;
    bool render = kind_ == Kind::Render;
    const Pipeline *pp = peek_after_draw_ ? gfx_.pso : cmp_.pso;
    std::string who = pp ? "#" + std::to_string(pp->id) + " " + pp->name : std::string();
    if (!peek_wanted(who)) return;
    if (render) { // a copy cannot run inside a render pass: end it (the next draw starts another)
      end_encoder();
      pending_after_ |= MTLStageAll;
      pending_before_ |= MTLStageAll;
      pending_vis_ |= MTL4VisibilityOptionDevice;
      compute();
      gfx_.rts_dirty = true;
    }
    id<MTLTexture> t = borrow<id<MTLTexture>>(c->texture);
    uint32_t bpp = peek_bpp(t.pixelFormat);
    if (!bpp || t.sampleCount > 1) return;
    bool vol = t.textureType == MTLTextureType3D; // its middle depth plane
    uint32_t fw = std::max<uint32_t>(1, (uint32_t)t.width >> c->level), fh = std::max<uint32_t>(1, (uint32_t)t.height >> c->level);
    if (fw > 8192) return;
    uint32_t w = std::min<uint32_t>(fw, 1440), h = std::min<uint32_t>(fh, 1024), bpr = (w * bpp + 255) & ~255u;
    {
      std::lock_guard<std::mutex> g(peek_lock);
      if (peek_bytes + (uint64_t)bpr * h > peek_budget()) return;
      peek_bytes += (uint64_t)bpr * h;
    }
    id<MTLBuffer> b = [queue_->device->mtl newBufferWithLength:(NSUInteger)bpr * h options:MTLResourceStorageModeShared];
    queue_->device->add(b);
    queue_->device->commit_residency();
    [compute_ barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
    [compute_ copyFromTexture:t sourceSlice:c->slice sourceLevel:c->level sourceOrigin:MTLOriginMake((fw - w) / 2, (fh - h) / 2, vol ? std::max<NSUInteger>(1, t.depth >> c->level) / 2 : 0)
                   sourceSize:MTLSizeMake(w, h, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:bpr
     destinationBytesPerImage:(NSUInteger)bpr * h];
    [compute_ barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageDispatch | MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
    std::string names = std::string(peek_after_draw_ ? "DRAW" : "CS") + " [tex " + std::to_string((uint64_t)c->texture % 100000) + " L" +
                        std::to_string(c->level) + "] " + who;
    std::lock_guard<std::mutex> g(peek_lock);
    peek_entries.push_back({queue_, queue_->submits + 1, peek_seq++, b, t.pixelFormat, w, h, bpr, fw, fh, names});
  }

  bool peek_after_draw_ = false; // the last draw/dispatch was a draw (peek records follow it)
  id<MTLTexture> peek_tex_ = nil;
  uint32_t peek_level_ = 0, peek_slice_ = 0;
  std::string peek_names_;

  Queue *queue_;
  id<MTL4CommandBuffer> cb_;
  Uploader &up_;
  Kind kind_ = Kind::None;
  id<MTL4ComputeCommandEncoder> compute_ = nil;
  id<MTL4RenderCommandEncoder> render_ = nil;
  GfxState gfx_;
  ComputeState cmp_;
  d3dmtl_cmd_set_descriptor_heaps heaps_ = {};
  uint32_t encoders_ = 0; // encoders begun in this command list
  bool app_barrier_ = false, last_render_ = false; // for g_enc_start
  bool last_list_render_ = false;                   // render-merge headroom
  bool continuing_pass_ = false;                    // this pass came from the previous command list
  d3dmtl_cmd_set_render_targets last_list_rts_ = {};
  uint64_t work_stamp_ = 0;                         // store-action headroom
  std::vector<void *> cur_att_;
  std::unordered_map<void *, uint64_t> stored_;
  MTLStages pending_after_ = 0, pending_before_ = 0;
  MTL4VisibilityOptions pending_vis_ = MTL4VisibilityOptionNone;
};

// ---- calls ----

std::atomic<uint64_t> g_exe_base{0}; // the game executable's load address (0: unknown, native tests)

uint32_t device_create(d3dmtl_device_create *a) {
  if (a->abi_version != D3DMTL_ABI_VERSION) return D3DMTL_E_INVALIDARG;
  if (a->exe_base) g_exe_base = a->exe_base;
  id<MTLDevice> mtl = MTLCreateSystemDefaultDevice();
  if (!mtl) return D3DMTL_E_FAIL;
  if (![mtl supportsFamily:MTLGPUFamilyMetal4]) {
    BERR("device %s does not support MTLGPUFamilyMetal4", mtl.name.UTF8String);
    return D3DMTL_E_FAIL;
  }
  // As MoltenVK's MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION: let Metal compile pipelines
  // on as many threads as it can (games create tens of thousands at first launch).
  // D3D12MTL_MAX_COMPILE=0: the system default.
  if (!(getenv("D3D12MTL_MAX_COMPILE") && *getenv("D3D12MTL_MAX_COMPILE") == '0')) mtl.shouldMaximizeConcurrentCompilation = YES;
  BLOG("Metal compiler threads: %lu", (unsigned long)mtl.maximumConcurrentCompilationTaskCount);
  NSError *err = nil;
  MTLResidencySetDescriptor *rsd = [MTLResidencySetDescriptor new];
  rsd.label = @"d3d12mtl device residency";
  rsd.initialCapacity = 1024;
  id<MTLResidencySet> rs = [mtl newResidencySetWithDescriptor:rsd error:&err];
  if (!rs) {
    BERR("newResidencySet: %s", err.localizedDescription.UTF8String);
    return D3DMTL_E_FAIL;
  }
  id<MTL4Compiler> compiler = [mtl newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&err];
  if (!compiler) {
    BERR("newCompiler: %s", err.localizedDescription.UTF8String);
    return D3DMTL_E_FAIL;
  }
  auto *d = new Device{};
  d->mtl = mtl;
  d->residency = rs;
  d->compiler = compiler;
  a->device = (d3dmtl_handle)(uintptr_t)d;
  snprintf(a->name, sizeof(a->name), "%s", mtl.name.UTF8String);
  a->recommended_working_set = mtl.recommendedMaxWorkingSetSize;
  a->max_buffer_length = mtl.maxBufferLength;
  a->supports_metal4 = 1;
  a->argument_buffers_tier = (uint32_t)mtl.argumentBuffersSupport;
  a->gpu_family_apple = 0;
  for (int n = 10; n >= 1; n--)
    if ([mtl supportsFamily:(MTLGPUFamily)(MTLGPUFamilyApple1 + n - 1)]) { a->gpu_family_apple = n; break; }
  d->apple_family = a->gpu_family_apple;
  BLOG("device %s, apple%u, Metal 4", a->name, a->gpu_family_apple);
  return D3DMTL_OK;
}

// D3D12MTL_PROBE_PSO=<id> (debugging, with D3D12MTL_PEEK_DIR): after dispatches of that pipeline in a
// peeked frame, a kernel reads descriptor 0 of the tables in root parameters 0 and 1 the way the
// shader does and reports what the GPU sees there.
NSString *const kProbeSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct E { ulong va; texture2d<float> t; ulong meta; };\n"
"struct P { ulong root, out; };\n"
"kernel void probe(constant P &p [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
"  if (i) return;\n"
"  device const ulong *root = (device const ulong *)p.root;\n"
"  device float *o = (device float *)p.out;\n"
"  device ulong *ou = (device ulong *)p.out;\n"
"  device const E *srv = (device const E *)root[0];\n"
"  device const E *uav = (device const E *)root[1];\n"
"  ou[0] = root[0]; ou[1] = root[1]; ou[2] = ((device const ulong *)srv)[1]; ou[3] = ((device const ulong *)uav)[1];\n"
"  texture2d<float> t = srv[0].t;\n"
"  uint w = t.get_width(), h = t.get_height();\n"
"  o[8] = w; o[9] = h;\n"
"  float4 c = t.read(uint2(w / 2, h / 2)); o[10] = c.x; o[11] = c.y; o[12] = c.z;\n"
"  c = t.read(uint2(w / 4, h / 4)); o[13] = c.x; o[14] = c.y; o[15] = c.z;\n"
"  texture2d<float> u = uav[0].t;\n"
"  o[16] = u.get_width(); o[17] = u.get_height();\n"
"  c = u.read(uint2(u.get_width() / 2, u.get_height() / 2)); o[18] = c.x; o[19] = c.y; o[20] = c.z;\n"
"}\n";

NSString *const kSsgiVoxelSource = @
#include "ssgi_voxel.inc"
;

SsgiVoxel *ssgi_voxel(Device *d) {
  static SsgiVoxel V;
  static std::once_flag once;
  std::call_once(once, [&] {
    NSError *err = nil;
    MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
    ld.source = kSsgiVoxelSource;
    ld.name = @"ssgi_voxel";
    id<MTLLibrary> lib = [d->compiler newLibraryWithDescriptor:ld error:&err];
    if (!lib) { BERR("SSGI voxel kernels: %s", err.localizedDescription.UTF8String); return; }
    auto make = [&](NSString *name) -> id<MTLComputePipelineState> {
      MTL4LibraryFunctionDescriptor *fd = [MTL4LibraryFunctionDescriptor new];
      fd.library = lib;
      fd.name = name;
      MTL4ComputePipelineDescriptor *cpd = [MTL4ComputePipelineDescriptor new];
      cpd.computeFunctionDescriptor = fd;
      id<MTLComputePipelineState> p = [d->compiler newComputePipelineStateWithDescriptor:cpd compilerTaskOptions:nil error:&err];
      if (!p) BERR("SSGI voxel %s: %s", name.UTF8String, err.localizedDescription.UTF8String);
      return p;
    };
    if (!(V.inject = make(@"ssgi_inject")) || !(V.resolve = make(@"ssgi_resolve")) || !(V.down = make(@"ssgi_down")) ||
        !(V.gather = make(@"ssgi_gather")) || !(V.check = make(@"ssgi_check")))
      return;
    V.grid = [d->mtl newBufferWithLength:64 * 64 * 64 * 4 + 1024 options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
    memset(V.grid.contents, 0, V.grid.length);
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = MTLTextureType3D;
    td.pixelFormat = MTLPixelFormatRGBA16Float;
    td.width = td.height = td.depth = 64;
    td.mipmapLevelCount = 7;
    td.storageMode = MTLStorageModePrivate;
    td.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    V.vox = [d->mtl newTextureWithDescriptor:td];
    MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:4 height:4 mipmapped:NO];
    dd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    dd.storageMode = MTLStorageModePrivate;
    V.dbg = [d->mtl newTextureWithDescriptor:dd];
    if (!V.grid || !V.vox || !V.dbg) return;
    d->add(V.dbg);
    d->add(V.grid);
    d->add(V.vox);
    d->commit_residency();
    if (const char *e = getenv("D3D12MTL_SSGI_VOXEL_SIZE")) V.voxel = std::max(1.0f, (float)atof(e));
    if (const char *e = getenv("D3D12MTL_SSGI_VOXEL_SCALE")) V.gi_scale = (float)atof(e);
    if (const char *e = getenv("D3D12MTL_SSGI_VOXEL_AO")) V.ao_strength = (float)atof(e);
    if (const char *e = getenv("D3D12MTL_SSGI_VOXEL_AGE")) V.max_age = (uint32_t)std::clamp(atoi(e), 1, 250);
    V.ok = true;
    BERR("SSGI voxel: kernels ready (voxel %.0f, scale %.2f, AO %.2f, max age %u)", V.voxel, V.gi_scale, V.ao_strength, V.max_age);
  });
  return V.ok ? &V : nullptr;
}

id<MTLComputePipelineState> probe_pipeline(Device *d) {
  static id<MTLComputePipelineState> pso;
  static std::once_flag once;
  std::call_once(once, [&] {
    NSError *err = nil;
    MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
    ld.source = kProbeSource;
    ld.name = @"probe";
    id<MTLLibrary> lib = [d->compiler newLibraryWithDescriptor:ld error:&err];
    if (!lib) { BERR("probe kernel: %s", err.localizedDescription.UTF8String); return; }
    MTL4LibraryFunctionDescriptor *fd = [MTL4LibraryFunctionDescriptor new];
    fd.library = lib;
    fd.name = @"probe";
    MTL4ComputePipelineDescriptor *cpd = [MTL4ComputePipelineDescriptor new];
    cpd.computeFunctionDescriptor = fd;
    pso = [d->compiler newComputePipelineStateWithDescriptor:cpd compilerTaskOptions:nil error:&err];
    if (!pso) BERR("probe pipeline: %s", err.localizedDescription.UTF8String);
  });
  return pso;
}

// ExecuteIndirect pre-pass (see execute_indirect). Pointers are GPU addresses.
// Rect clears (clear_rtv_slice): a full-screen triangle, the scissor picks the rect.
NSString *const kClearSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct V { float4 pos [[position]]; };\n"
"vertex V clear_vs(uint i [[vertex_id]]) { V v; v.pos = float4(float2((i << 1) & 2, i & 2) * 2.0 - 1.0, 0, 1); return v; }\n"
"fragment float4 clear_f(constant float4 &c [[buffer(0)]]) { return c; }\n"
"fragment uint4 clear_u(constant float4 &c [[buffer(0)]]) { return uint4(c); }\n"
"fragment int4 clear_i(constant float4 &c [[buffer(0)]]) { return int4(c); }\n";

static bool is_uint_format(MTLPixelFormat f) {
  switch (f) {
  case MTLPixelFormatR8Uint: case MTLPixelFormatR16Uint: case MTLPixelFormatRG8Uint: case MTLPixelFormatR32Uint:
  case MTLPixelFormatRG16Uint: case MTLPixelFormatRGBA8Uint: case MTLPixelFormatRGB10A2Uint: case MTLPixelFormatRG32Uint:
  case MTLPixelFormatRGBA16Uint: case MTLPixelFormatRGBA32Uint: return true;
  default: return false;
  }
}
static bool is_sint_format(MTLPixelFormat f) {
  switch (f) {
  case MTLPixelFormatR8Sint: case MTLPixelFormatR16Sint: case MTLPixelFormatRG8Sint: case MTLPixelFormatR32Sint:
  case MTLPixelFormatRG16Sint: case MTLPixelFormatRGBA8Sint: case MTLPixelFormatRG32Sint: case MTLPixelFormatRGBA16Sint:
  case MTLPixelFormatRGBA32Sint: return true;
  default: return false;
  }
}

id<MTLRenderPipelineState> clear_pipeline(Device *d, MTLPixelFormat format, NSUInteger samples) {
  const uint64_t key = (uint64_t)format << 8 | samples;
  std::lock_guard<std::mutex> g(d->clear_pso_lock);
  auto it = d->clear_psos.find(key);
  if (it != d->clear_psos.end()) return it->second;
  static id<MTLLibrary> lib; // under clear_pso_lock
  NSError *err = nil;
  if (!lib) {
    MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
    ld.source = kClearSource;
    lib = [d->compiler newLibraryWithDescriptor:ld error:&err];
    if (!lib) { BERR("clear kernel: %s", err.localizedDescription.UTF8String); return nil; }
  }
  MTL4LibraryFunctionDescriptor *vf = [MTL4LibraryFunctionDescriptor new], *ff = [MTL4LibraryFunctionDescriptor new];
  vf.library = ff.library = lib;
  vf.name = @"clear_vs";
  ff.name = is_uint_format(format) ? @"clear_u" : is_sint_format(format) ? @"clear_i" : @"clear_f";
  MTL4RenderPipelineDescriptor *rpd = [MTL4RenderPipelineDescriptor new];
  rpd.vertexFunctionDescriptor = vf;
  rpd.fragmentFunctionDescriptor = ff;
  rpd.colorAttachments[0].pixelFormat = format;
  rpd.rasterSampleCount = samples;
  id<MTLRenderPipelineState> pso = [d->compiler newRenderPipelineStateWithDescriptor:rpd compilerTaskOptions:nil error:&err];
  if (!pso) BERR("clear pipeline (format %lu): %s", (unsigned long)format, err.localizedDescription.UTF8String);
  d->clear_psos[key] = pso;
  return pso;
}

NSString *const kEiPrepareSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct Params { ulong src, count, act_out, root_src, root_out; uint stride, max, act_off, act_words, root_size, npatch;\n"
"  uint patch[48]; uint kind; uint pad; ulong stats; uint slot; };\n"
"static void prepare(device const Params &p, uint i) {\n"
"  if (i >= p.max) return;\n"
"  uint n = p.count ? min(*(device const uint *)p.count, p.max) : p.max;\n"
"  device const uchar *cmd = (device const uchar *)p.src + (ulong)i * p.stride;\n"
"  device uint *act = (device uint *)(p.act_out + (ulong)i * 32);\n"
"  for (uint k = 0; k < p.act_words; k++)\n"
"    act[k] = i < n ? ((device const uint *)(cmd + p.act_off))[k] : 0u;\n"
"  // Arguments past D3D12's limits (garbage from a skipped producer pass) would keep the GPU\n"
"  // busy until the system kills the work: such commands are dropped.\n"
"  bool bad = p.kind == 2u ? (act[0] > 65535u || act[1] > 65535u || act[2] > 65535u ||\n"
"                             (ulong)act[0] * act[1] * act[2] > (1ul << 22))\n"
"                          : (act[0] > (1u << 26) || act[1] > (1u << 24) || (ulong)act[0] * act[1] > (1ul << 28));\n"
"  if (p.stats && i < n) {\n"
"    ulong w = p.kind == 2u ? (ulong)act[0] * act[1] * act[2] : (ulong)act[0] * act[1];\n"
"    device atomic_uint *st = (device atomic_uint *)(p.stats + (ulong)p.slot * 16);\n"
"    atomic_fetch_max_explicit(&st[0], (uint)min(w, (ulong)0xffffffffu), memory_order_relaxed);\n"
"    atomic_fetch_max_explicit(&st[1], n, memory_order_relaxed);\n"
"    if (bad) atomic_fetch_add_explicit(&st[2], 1u, memory_order_relaxed);\n"
"  }\n"
"  if (bad) for (uint k = 0; k < p.act_words; k++) act[k] = 0u;\n"
"  if (p.root_size) {\n"
"    device uchar *r = (device uchar *)(p.root_out + (ulong)i * p.root_size);\n"
"    device const uchar *t = (device const uchar *)p.root_src;\n"
"    for (uint k = 0; k < p.root_size; k++) r[k] = t[k];\n"
"    for (uint q = 0; q < p.npatch; q++)\n"
"      for (uint k = 0; k < p.patch[q * 3 + 2]; k++) r[p.patch[q * 3 + 1] + k] = cmd[p.patch[q * 3] + k];\n"
"  }\n"
"}\n"
"kernel void ei_prepare(device const Params &p [[buffer(0)]], uint i [[thread_position_in_grid]]) { prepare(p, i); }\n"
"// All pre-passes of a render pass in one dispatch: row y = ExecuteIndirect y, column x = its command x.\n"
"kernel void ei_prepare_batch(device const Params *ps [[buffer(0)]], uint2 g [[thread_position_in_grid]]) { prepare(ps[g.y], g.x); }\n"
"// WriteBufferImmediate: one thread writes them all, in order (the same address may come twice).\n"
"struct WriteImm { ulong va; uint value, pad; };\n"
"kernel void write_immediate(device const WriteImm *w [[buffer(0)]], constant uint &n [[buffer(1)]]) {\n"
"  for (uint i = 0; i < n; i++) *(device uint *)w[i].va = w[i].value;\n"
"}\n"
"// Motion vectors for MetalFX frame interpolation: Streamline marks invalid ones with FLT_MAX, which\n"
"// is infinity in a half-float texture; MetalFX turns such pixels into holes. They become 0.\n"
"kernel void sanitize_motion(texture2d<float, access::read> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],\n"
"                            uint2 g [[thread_position_in_grid]]) {\n"
"  if (g.x >= dst.get_width() || g.y >= dst.get_height()) return;\n"
"  float2 m = src.read(g).xy;\n"
"  if (!all(isfinite(m)) || any(abs(m) > 1.0e4f)) m = float2(0.0f);\n"
"  dst.write(float4(m, 0.0f, 0.0f), g);\n"
"}\n"
"// Output-size motion vectors (the DLSS upscaler's) at depth's size for frame interpolation: each\n"
"// depth pixel takes the vector under its centre; units stay the same (the caller scales them).\n"
"struct Resample { float2 ratio; uint2 content; };\n"
"kernel void resample_motion(texture2d<float, access::read> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],\n"
"                            constant Resample &r [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {\n"
"  if (g.x >= dst.get_width() || g.y >= dst.get_height()) return;\n"
"  float2 m = float2(0.0f);\n"
"  if (g.x < r.content.x && g.y < r.content.y) {\n"
"    uint2 s = min(uint2((float2(g) + 0.5f) * r.ratio), uint2(src.get_width() - 1, src.get_height() - 1));\n"
"    m = src.read(s).xy;\n"
"    if (!all(isfinite(m))) m = float2(0.0f);\n"
"  }\n"
"  dst.write(float4(m, 0.0f, 0.0f), g);\n"
"}\n";

id<MTLComputePipelineState> ei_prepare_pipeline(Device *d, NSString *name = @"ei_prepare") {
  NSError *err = nil;
  MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
  ld.source = kEiPrepareSource;
  id<MTLLibrary> lib = [d->compiler newLibraryWithDescriptor:ld error:&err];
  if (!lib) { BERR("ExecuteIndirect kernel: %s", err.localizedDescription.UTF8String); return nil; }
  MTL4LibraryFunctionDescriptor *fd = [MTL4LibraryFunctionDescriptor new];
  fd.library = lib;
  fd.name = name;
  MTL4ComputePipelineDescriptor *cpd = [MTL4ComputePipelineDescriptor new];
  cpd.computeFunctionDescriptor = fd;
  id<MTLComputePipelineState> pso = [d->compiler newComputePipelineStateWithDescriptor:cpd compilerTaskOptions:nil error:&err];
  if (!pso) BERR("ExecuteIndirect pipeline: %s", err.localizedDescription.UTF8String);
  return pso;
}

void reap_graves(Device *d);

uint32_t queue_create(d3dmtl_queue_create *a) {
  Device *d = dev(a->device);
  id<MTL4CommandQueue> q = [d->mtl newMTL4CommandQueue];
  if (!q) return D3DMTL_E_FAIL;
  [q addResidencySet:d->residency];
  MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
  atd.maxBufferBindCount = kIRVertexBufferBindPoint + D3DMTL_MAX_VERTEX_BUFFERS + 1; // + the zero buffer
  atd.supportAttributeStrides = YES; // D3D12 vertex strides are per binding
  NSError *err = nil;
  id<MTL4ArgumentTable> args = [d->mtl newArgumentTableWithDescriptor:atd error:&err];
  if (!args) {
    BERR("newArgumentTable: %s", err.localizedDescription.UTF8String);
    return D3DMTL_E_FAIL;
  }
  auto *Q = new Queue{};
  Q->device = d;
  Q->mtl = q;
  Q->args = args;
  if (!(Q->ei_prepare = ei_prepare_pipeline(d))) return D3DMTL_E_FAIL;
  if (!(Q->ei_prepare_batch = ei_prepare_pipeline(d, @"ei_prepare_batch"))) return D3DMTL_E_FAIL;
  if (!(Q->write_immediate = ei_prepare_pipeline(d, @"write_immediate"))) return D3DMTL_E_FAIL;
  if (!(Q->sanitize_motion = ei_prepare_pipeline(d, @"sanitize_motion"))) return D3DMTL_E_FAIL;
  if (!(Q->resample_motion = ei_prepare_pipeline(d, @"resample_motion"))) return D3DMTL_E_FAIL;
  MTL4ArgumentTableDescriptor *tex = [MTL4ArgumentTableDescriptor new];
  tex.maxTextureBindCount = 2;
  tex.maxBufferBindCount = 1;
  Q->tex_args = [d->mtl newArgumentTableWithDescriptor:tex error:&err];
  MTL4ArgumentTableDescriptor *aux = [MTL4ArgumentTableDescriptor new];
  aux.maxBufferBindCount = 2;
  Q->aux_args = [d->mtl newArgumentTableWithDescriptor:aux error:&err];
  Q->ei_stats = [d->mtl newBufferWithLength:Queue::kEiSlots * 16 options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
  memset(Q->ei_stats.contents, 0, Queue::kEiSlots * 16);
  d->add(Q->ei_stats);
  Q->zero_vb = [d->mtl newBufferWithLength:64 options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
  memset(Q->zero_vb.contents, 0, 64);
  d->add(Q->zero_vb);
  Q->timeline = [d->mtl newSharedEvent];
  Q->timeline.signaledValue = 0;
  {
    std::lock_guard<std::mutex> g(d->grave_lock);
    d->queues.push_back(Q);
  }
  a->queue = (d3dmtl_handle)(uintptr_t)Q;
  return D3DMTL_OK;
}

uint32_t queue_destroy(d3dmtl_handle_arg *a) {
  Queue *q = que(a->handle);
  if (!q) return D3DMTL_OK;
  // Wait for the queue to drain so allocators and upload memory are not freed under the GPU.
  [q->timeline waitUntilSignaledValue:q->submits timeoutMS:10000];
  for (auto &c : q->chunks) q->device->remove(c.buf);
  {
    std::lock_guard<std::mutex> g(q->device->grave_lock);
    auto &v = q->device->queues;
    v.erase(std::remove(v.begin(), v.end(), q), v.end());
  }
  reap_graves(q->device);
  delete q;
  return D3DMTL_OK;
}

bool trace_sync_impl() {
  static const bool on = getenv("D3D12MTL_TRACE_SYNC") != nullptr;
  return on;
}

// GPU errors (faults, timeouts) only reach us through commit feedback: log the first ones, since
// an aborted command buffer leaves the fences after it unsignaled and the game waiting forever.
// D3D12MTL_SYNC_ALL=1 (debugging): a full barrier after every dispatch and encoder, and every
// submit waits for the GPU. Rules synchronisation in or out as the cause of a rendering bug.
bool sync_all() {
  static const bool on = getenv("D3D12MTL_SYNC_ALL") != nullptr;
  return on;
}

bool profile_on() {
  static const bool on = getenv("D3D12MTL_PROFILE") != nullptr;
  return on;
}

// D3D12MTL_PROFILE=1: every 2 s of submits, log GPU time and what the submits contained, plus the
// slowest submit of the period.
void profile_record(double gpu_s, const SubmitSummary &s) {
  static std::mutex &m = *new std::mutex;
  static double total = 0, worst = 0, t0 = 0;
  static uint64_t n = 0, enc = 0, renc = 0, bar = 0, draws = 0, disp = 0, ei = 0, eic = 0, dclr = 0;
  static std::string worst_what;
  std::lock_guard<std::mutex> g(m);
  if (gpu_s < 0 || gpu_s > 100) gpu_s = 0;
  total += gpu_s; n++; enc += s.encoders; renc += s.render_encoders; bar += s.barriers; draws += s.draws;
  disp += s.dispatches; ei += s.indirect; eic += s.ei_commands; dclr += s.deferred_clears;
  // D3D12MTL_PROFILE_MS=<ms>: also log every submit slower than that (what the GPU time goes to).
  static const double slow_ms = getenv("D3D12MTL_PROFILE_MS") ? atof(getenv("D3D12MTL_PROFILE_MS")) : 0;
  if (slow_ms > 0 && gpu_s * 1000 >= slow_ms) {
    std::string w = s.str();
    if (w.size() > 400) w.resize(400);
    BLOG("profile: submit %.1f ms: %u enc (%u render), %u barriers, %s", gpu_s * 1000, s.encoders, s.render_encoders,
         s.barriers, w.c_str());
  }
  if (gpu_s > worst) {
    worst = gpu_s;
    worst_what = std::to_string(s.encoders) + " enc (" + std::to_string(s.render_encoders) + " render), " +
                 std::to_string(s.barriers) + " barriers, " + s.str();
    if (worst_what.size() > 700) worst_what.resize(700);
  }
  double now = CACurrentMediaTime();
  if (!t0) t0 = now;
  if (now - t0 < 2.0) return;
  {
    std::string why;
    static const char *names[] = {"?", "barrier", "clear_rtv", "copy_buf", "copy_t2b", "copy_b2t", "copy_t2t", "set_pso", "set_rts",
                                  "viewports", "scissors", "root_args", "draw", "heaps", "set_cpso", "croot_args", "dispatch", "ib",
                                  "vbs", "draw_idx", "blend", "stencil", "clear_dsv", "exec_indirect", "fill", "clear_uav", "peek"};
    for (int i = 0; i < 64; i++) {
      uint32_t n = g_pass_end_by[i].exchange(0);
      if (n) why += std::string(" ") + (i < 27 ? names[i] : "op" + std::to_string(i)) + "=" + std::to_string(n);
    }
    BLOG("profile: render passes ended by%s", why.c_str());
    uint32_t e[6];
    for (int i = 0; i < 6; i++) e[i] = g_enc_start[i].exchange(0);
    BLOG("profile: encoders began: first of list %u, after an app barrier %u; with none: render->render %u, render->compute %u, "
         "compute->render %u, compute->compute %u; lists continuing a compute encoder %u", e[0], e[1], e[2], e[3], e[4], e[5],
         g_lists_continued.exchange(0));
    BLOG("profile: lists ending in a render pass %u; next list's first pass on the same attachments, no clear, no barrier: %u; "
         "lists continuing a render pass %u", g_render_list_ends.exchange(0), g_render_merge_candidates.exchange(0),
         g_render_lists_continued.exchange(0));
    std::string blocked;
    for (int i = 0; i < 64; i++)
      if (uint32_t n = g_render_block_op[i].exchange(0)) blocked += " op" + std::to_string(i) + "=" + std::to_string(n);
    BLOG("profile: render passes kept open at a list end %u, ended (UAV or no targets) %u; next list blocked by%s",
         g_render_kept.exchange(0), g_render_not_kept_uav.exchange(0), blocked.c_str());
    BLOG("profile: attachments stored %u; cleared later in the same list with no work in between %u, with work in between %u",
         g_att_stored.exchange(0), g_att_store_then_clear.exchange(0), g_att_store_then_clear_later.exchange(0));
  }
  BLOG("profile %.1fs: %llu submits, GPU %.1f ms busy (%.0f%%), %llu encoders (%llu render), %llu barriers, %llu draws, "
       "%llu dispatches, %llu ExecuteIndirect (%llu commands), %llu clears as load actions; slowest submit %.1f ms: %s",
       now - t0, (unsigned long long)n, total * 1000, 100 * total / (now - t0), (unsigned long long)enc,
       (unsigned long long)renc, (unsigned long long)bar, (unsigned long long)draws, (unsigned long long)disp,
       (unsigned long long)ei, (unsigned long long)eic, (unsigned long long)dclr, worst * 1000, worst_what.c_str());
  total = worst = 0; n = enc = renc = bar = draws = disp = ei = eic = dclr = 0; t0 = now;
}

std::mutex &summaries_lock = *new std::mutex;
std::map<std::pair<Queue *, uint64_t>, std::string> summaries;

void dump_ei(Queue *q, uint64_t first, uint64_t last);
void dump_notes(Queue *q, uint64_t submit);
std::atomic<uint64_t> g_hud_draws{0}, g_hud_dispatches{0}, g_hud_encoders{0}, g_hud_gpu_us{0};
std::atomic<uint64_t> g_gap_us{0}, g_gap_cpu_us{0}, g_gap_n{0}, g_chunks{0};

// D3D12MTL_PROFILE: how long the CPU takes to see a game fence the GPU has reached. For every queue
// signal we note the last command buffer committed before it; its GPU end time (feedback) is when
// the fence was reached. CPU waits that blocked note when they woke. Matched every 5 s.
namespace wake_prof {
struct Sig { uint64_t event, value; Queue *q; uint64_t submit; };
struct Wake { uint64_t event, value; double at; };
std::mutex &lock = *new std::mutex;
std::vector<Sig> &sigs = *new std::vector<Sig>;
std::vector<Wake> &wakes = *new std::vector<Wake>;
std::map<std::pair<Queue *, uint64_t>, double> &ends = *new std::map<std::pair<Queue *, uint64_t>, double>;
void note_signal(uint64_t event, uint64_t value, Queue *q) {
  std::lock_guard<std::mutex> g(lock);
  if (sigs.size() < 200000) sigs.push_back({event, value, q, q->submits});
}
void note_end(Queue *q, uint64_t submit, double end) {
  std::lock_guard<std::mutex> g(lock);
  if (ends.size() < 400000) ends[{q, submit}] = end;
}
void note_wake(uint64_t event, uint64_t value, double at) {
  std::lock_guard<std::mutex> g(lock);
  if (wakes.size() < 100000) wakes.push_back({event, value, at});
}
// Average and worst latency in microseconds of the wakes so far; clears what it used.
void take(double *avg_us, double *worst_us, uint64_t *n) {
  std::lock_guard<std::mutex> g(lock);
  double sum = 0, worst = 0;
  uint64_t cnt = 0;
  std::map<uint64_t, std::vector<const Sig *>> by_event;
  for (const Sig &x : sigs) by_event[x.event].push_back(&x);
  for (const Wake &w : wakes) {
    auto it = by_event.find(w.event);
    if (it == by_event.end()) continue;
    const Sig *best = nullptr;
    for (const Sig *x : it->second)
      if (x->value >= w.value && (!best || x->value < best->value)) best = x;
    if (!best) continue;
    auto e = ends.find({best->q, best->submit});
    if (e == ends.end()) continue;
    const double lat = w.at - e->second;
    if (lat < 0 || lat > 0.1) continue; // another signal reached it first; ignore
    sum += lat;
    worst = std::max(worst, lat);
    cnt++;
  }
  *avg_us = cnt ? sum / cnt * 1e6 : 0;
  *worst_us = worst * 1e6;
  *n = cnt;
  sigs.clear();
  wakes.clear();
  ends.clear();
}
} // namespace wake_prof



// Timeline trace (live D3D12MTL_TRACE=<seconds>, needs D3D12MTL_TRACE_FILE): records CPU submits and
// commits, GPU command buffer times, CPU fence waits and queue signals, then writes them as text
// lines "<kind> <t> ..." (seconds, CACurrentMediaTime clock) for offline analysis.
namespace trace {
std::mutex &lock = *new std::mutex;
std::vector<std::string> &lines = *new std::vector<std::string>;
std::atomic<double> until{0};
std::atomic<bool> on{false};
double checked = 0;
void poll() {
  const double now = CACurrentMediaTime();
  if (now - checked < 0.5) return;
  checked = now;
  static const char *path = getenv("D3D12MTL_TRACE_FILE");
  if (!path) return;
  const double secs = live_value("D3D12MTL_TRACE", 0);
  static double armed_secs = 0;
  if (secs > 0 && armed_secs == 0 && !on) {
    armed_secs = secs;
    until = now + secs;
    on = true;
    BLOG("trace: recording %.1f s", secs);
  }
  if (secs == 0) armed_secs = 0;
  if (on && now > until) {
    on = false;
    std::lock_guard<std::mutex> g(lock);
    FILE *f = fopen(path, "w");
    if (f) {
      for (auto &l : lines) fprintf(f, "%s\n", l.c_str());
      fclose(f);
    }
    BLOG("trace: %zu events written to %s", lines.size(), path);
    lines.clear();
  }
}
void add(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
void add(const char *fmt, ...) {
  if (!on) return;
  char b[256];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(b, sizeof(b), fmt, ap);
  va_end(ap);
  std::lock_guard<std::mutex> g(lock);
  if (lines.size() < 2000000) lines.push_back(b);
}
uint64_t tid() { uint64_t t; pthread_threadid_np(nullptr, &t); return t; }
} // namespace trace

// Pass profile aggregation: GPU time between consecutive timestamps of a command buffer, by the
// label of the encoder that ended at the later one. Reported by pass_profile_report().
std::mutex &g_pp_lock = *new std::mutex;
std::map<std::string, std::pair<double, uint64_t>> &g_pp = *new std::map<std::string, std::pair<double, uint64_t>>;
double g_pp_total = 0;
void pass_profile_add(Queue *q, const std::vector<uint32_t> &idx) {
  static const double freq = (double)[q->device->mtl queryTimestampFrequency];
  std::vector<uint64_t> t(idx.size());
  for (size_t k = 0; k < idx.size(); k++) {
    NSData *d = [q->ts_heap resolveCounterRange:NSMakeRange(idx[k], 1)];
    t[k] = d.length >= 8 ? *(const uint64_t *)d.bytes : 0;
  }
  std::lock_guard<std::mutex> g(g_pp_lock);
  for (size_t k = 1; k < idx.size(); k++) {
    if (!t[k] || !t[k - 1] || t[k] < t[k - 1]) continue;
    const double s = (t[k] - t[k - 1]) / freq;
    if (s > 0.5) continue;
    auto &e = g_pp[q->ts_labels[idx[k]]];
    e.first += s;
    e.second++;
    g_pp_total += s;
  }
}

// When the CPU began encoding the command buffer committed next on this thread (queue_submit sets
// it; each chunk commit moves it on). Splits the GPU idle gaps into our encoding and the rest.
thread_local double t_encode_start = 0;
std::atomic<uint64_t> g_gap_encode_us{0};

// GPU idle that is not the CPU's (the work was committed before the GPU went idle), by what the
// command buffer after the gap began with: an event wait, a present, or neither.
std::atomic<uint64_t> g_gap_wait_us{0}, g_gap_present_us{0}, g_gap_other_us{0};
std::atomic<uint64_t> g_waits_met{0}, g_waits_pending{0}; // GPU event waits: value already reached when queued, or not

MTL4CommitOptions *commit_options_impl(Queue *q, const SubmitSummary *sum = nullptr, bool present = false) {
  const double encode_start = t_encode_start;
  const bool after_wait = q->waited_since_commit.exchange(false);
  t_encode_start = CACurrentMediaTime();
  MTL4CommitOptions *o = [MTL4CommitOptions new];
  uint64_t submit = q->submits + 1;
  if (sum) {
    std::lock_guard<std::mutex> g(summaries_lock);
    summaries[{q, submit}] = sum->str();
    if (submit > 300) summaries.erase(summaries.begin(), summaries.lower_bound({q, submit - 300}));
  }
  SubmitSummary copy = sum ? *sum : SubmitSummary{};
  if (sum) { // HUD: work per frame
    g_hud_draws += sum->draws;
    g_hud_dispatches += sum->dispatches;
    g_hud_encoders += sum->encoders;
  }
  const double committed = CACurrentMediaTime(); // the same clock as the feedback's GPU times
  const uint64_t commit_id = ++q->commits_issued;
  trace::add("C %.6f %p %llu %.6f %llu", committed, (void *)q, (unsigned long long)commit_id, encode_start, (unsigned long long)trace::tid());
  std::vector<uint32_t> ts_idx;
  ts_idx.swap(t_ts_pending);
  [o addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
    q->commits_done++;
    trace::add("G %.6f %p %llu %.6f", fb.GPUStartTime, (void *)q, (unsigned long long)commit_id, fb.GPUEndTime);
    if (ts_idx.size() >= 2 && q->ts_heap) pass_profile_add(q, ts_idx);
    if (fb.GPUEndTime > fb.GPUStartTime && fb.GPUEndTime - fb.GPUStartTime < 10.0)
      g_hud_gpu_us += (uint64_t)((fb.GPUEndTime - fb.GPUStartTime) * 1e6);
    // GPU idle gaps (all queues together): from the latest end seen to this start. A gap is the
    // CPU's when this work was committed after the GPU had gone idle (part of it: commit - last end).
    {
      static std::mutex &m = *new std::mutex;
      static double last_end = 0;
      std::lock_guard<std::mutex> g(m);
      if (last_end > 0 && fb.GPUStartTime > last_end && fb.GPUStartTime - last_end < 1.0) {
        const double gap = fb.GPUStartTime - last_end;
        g_gap_us += (uint64_t)(gap * 1e6);
        g_gap_n++;
        const double not_cpu = committed > last_end ? std::max(0.0, gap - (committed - last_end)) : gap;
        (after_wait ? g_gap_wait_us : present ? g_gap_present_us : g_gap_other_us) += (uint64_t)(not_cpu * 1e6);
        if (committed > last_end) {
          g_gap_cpu_us += (uint64_t)(std::min(gap, committed - last_end) * 1e6);
          // the part while we were encoding this command buffer
          if (encode_start > 0) g_gap_encode_us += (uint64_t)(std::min(gap, std::max(0.0, committed - std::max(last_end, encode_start))) * 1e6);
        }
      }
      last_end = std::max(last_end, fb.GPUEndTime);
    }
    if (profile_on()) {
      profile_record(fb.GPUEndTime - fb.GPUStartTime, copy);
      wake_prof::note_end(q, submit, fb.GPUEndTime);
    }
    static std::atomic<int> errors{0}, slow{0};
    if (!fb.error && fb.GPUEndTime - fb.GPUStartTime > 1.0 && slow++ < 20) {
      std::string what;
      {
        std::lock_guard<std::mutex> g(summaries_lock);
        auto it = summaries.find({q, submit});
        if (it != summaries.end()) what = it->second.substr(0, 300);
      }
      BERR("slow submit %llu on queue %p: GPU time %.3f s; %s", (unsigned long long)submit, (void *)q,
           fb.GPUEndTime - fb.GPUStartTime, what.c_str());
      dump_ei(q, submit, submit);
    }
    if (!fb.error || errors++ >= 20) return;
    std::string what;
    {
      std::lock_guard<std::mutex> g(summaries_lock);
      auto it = summaries.find({q, submit});
      if (it != summaries.end()) what = it->second;
    }
    BERR("GPU error on queue %p submit %llu: %s (code %ld), GPU time %.3f s; %s", (void *)q, (unsigned long long)submit,
         fb.error.localizedDescription.UTF8String, (long)fb.error.code, fb.GPUEndTime - fb.GPUStartTime, what.c_str());
    dump_ei(q, submit, submit);
    dump_notes(q, submit);
  }];
  return o;
}

bool has_depth(MTLPixelFormat f) {
  return f == MTLPixelFormatDepth16Unorm || f == MTLPixelFormatDepth32Float || f == MTLPixelFormatDepth24Unorm_Stencil8 ||
         f == MTLPixelFormatDepth32Float_Stencil8;
}
bool has_stencil(MTLPixelFormat f) {
  return f == MTLPixelFormatStencil8 || f == MTLPixelFormatDepth24Unorm_Stencil8 || f == MTLPixelFormatDepth32Float_Stencil8;
}

// Clears textures created since the last submit to zero (see Device::zero_pending): one render
// pass per mip level, all slices at once.
// New render-target textures are cleared on a queue of their own, and the CPU waits for it, before
// the submit that found them commits. Clearing inside that submit raced with the other queues:
// when an async-compute submit picked the list up, its clears could land after the graphics queue
// had already drawn into the texture. UE draws its colour-grading LUT once, so the LUT stayed
// black and so did every frame.
std::atomic<uint64_t> g_zero_flushes{0}, g_zero_wait_us{0}, g_submit_us{0}, g_submits{0};

void zero_new_textures(Device *d) {
  std::lock_guard<std::mutex> g(d->zero_lock);
  if (d->zero_pending.empty()) return;
  double t0 = CACurrentMediaTime();
  struct Timer { double t0; ~Timer() { g_zero_wait_us += (uint64_t)((CACurrentMediaTime() - t0) * 1e6); g_zero_flushes++; } } timer{t0};
  std::vector<id<MTLTexture>> list;
  list.swap(d->zero_pending);
  if (!d->zero_queue) {
    d->zero_queue = [d->mtl newMTL4CommandQueue];
    [d->zero_queue addResidencySet:d->residency];
    d->zero_alloc = [d->mtl newCommandAllocator];
    d->zero_event = [d->mtl newSharedEvent];
  }
  [d->zero_alloc reset];
  id<MTL4CommandBuffer> cb = [d->mtl newCommandBuffer];
  [cb beginCommandBufferWithAllocator:d->zero_alloc];
  for (id<MTLTexture> t : list) {
    for (NSUInteger level = 0; level < t.mipmapLevelCount; level++) {
      MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
      NSUInteger layers = t.textureType == MTLTextureType3D ? std::max<NSUInteger>(1, t.depth >> level) : t.arrayLength;
      if (t.textureType == MTLTextureTypeCube || t.textureType == MTLTextureTypeCubeArray) layers *= 6;
      if (has_depth(t.pixelFormat) || has_stencil(t.pixelFormat)) {
        if (has_depth(t.pixelFormat)) {
          pass.depthAttachment.texture = t;
          pass.depthAttachment.level = level;
          pass.depthAttachment.loadAction = MTLLoadActionClear;
          pass.depthAttachment.storeAction = MTLStoreActionStore;
          pass.depthAttachment.clearDepth = 0.0;
        }
        if (has_stencil(t.pixelFormat)) {
          pass.stencilAttachment.texture = t;
          pass.stencilAttachment.level = level;
          pass.stencilAttachment.loadAction = MTLLoadActionClear;
          pass.stencilAttachment.storeAction = MTLStoreActionStore;
          pass.stencilAttachment.clearStencil = 0;
        }
      } else {
        pass.colorAttachments[0].texture = t;
        pass.colorAttachments[0].level = level;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
      }
      if (layers > 1) pass.renderTargetArrayLength = layers;
      id<MTL4RenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
      [enc endEncoding];
    }
  }
  [cb endCommandBuffer];
  d->commit_residency();
  id<MTL4CommandBuffer> cbs[] = {cb};
  [d->zero_queue commit:cbs count:1];
  [d->zero_queue signalEvent:d->zero_event value:++d->zero_serial];
  if (![d->zero_event waitUntilSignaledValue:d->zero_serial timeoutMS:10000]) BERR("zeroing new textures timed out");
}


// D3D12MTL_LIVE_FILE=<path>: settings that can change while the game runs, for A/B tests in one
// session (no relaunch, the same scene and heat). The file holds NAME=value lines; it is read again
// when it changes (checked at most twice a second). live_value() prefers the file, then the
// environment, then the default. "tag=<name>" names the current setting in the fps log.
namespace {
std::mutex &g_live_lock = *new std::mutex;
std::map<std::string, std::string> &g_live = *new std::map<std::string, std::string>;
double g_live_checked = 0;
struct timespec g_live_mtime = {};
void live_refresh() {
  static const char *path = getenv("D3D12MTL_LIVE_FILE");
  if (!path) return;
  const double now = CACurrentMediaTime();
  if (now - g_live_checked < 0.5) return;
  g_live_checked = now;
  struct stat st;
  if (stat(path, &st) != 0) return;
  if (st.st_mtimespec.tv_sec == g_live_mtime.tv_sec && st.st_mtimespec.tv_nsec == g_live_mtime.tv_nsec) return;
  g_live_mtime = st.st_mtimespec;
  FILE *f = fopen(path, "r");
  if (!f) return;
  g_live.clear();
  char line[256];
  std::string all;
  while (fgets(line, sizeof(line), f)) {
    std::string l(line);
    while (!l.empty() && (l.back() == '\n' || l.back() == '\r' || l.back() == ' ')) l.pop_back();
    size_t eq = l.find('=');
    if (eq == std::string::npos || l[0] == '#') continue;
    g_live[l.substr(0, eq)] = l.substr(eq + 1);
    all += l + " ";
  }
  fclose(f);
  BLOG("live settings: %s", all.c_str());
}
double live_value_impl(const char *name, double def) {
  if (getenv("D3D12MTL_LIVE_FILE")) {
    std::lock_guard<std::mutex> g(g_live_lock);
    live_refresh();
    auto it = g_live.find(name);
    if (it != g_live.end()) return atof(it->second.c_str());
  }
  const char *e = getenv(name);
  return e ? atof(e) : def;
}
std::string live_tag_impl() {
  if (!getenv("D3D12MTL_LIVE_FILE")) return "";
  std::lock_guard<std::mutex> g(g_live_lock);
  live_refresh();
  auto it = g_live.find("tag");
  return it == g_live.end() ? "" : " [" + it->second + "]";
}
} // namespace

// The game's render (RHI) thread submits; if macOS gives it a low QoS it can land on efficiency
// cores and every submit costs ~2x CPU. D3D12MTL_QOS=0 leaves the thread alone; otherwise the
// submitting thread asks for user-interactive QoS once (logged with what it had before).
static void raise_submit_thread_qos() {
  static thread_local bool done = false;
  if (done) return;
  done = true;
  qos_class_t before = qos_class_self();
  static const bool off = getenv("D3D12MTL_QOS") && atoi(getenv("D3D12MTL_QOS")) == 0;
  int rc = off ? -1 : pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
  // Wine threads have had their scheduling set, which makes the QoS call fail (EPERM); raise the
  // scheduling priority instead.
  int policy = 0, rc2 = -1;
  sched_param sp = {};
  pthread_getschedparam(pthread_self(), &policy, &sp);
  int prio_before = sp.sched_priority;
  if (!off && rc != 0) {
    sp.sched_priority = sched_get_priority_max(policy);
    rc2 = pthread_setschedparam(pthread_self(), policy, &sp);
  }
  BLOG("submit thread %p: QoS was %#x, %s (rc %d); sched policy %d priority %d -> %s (rc %d)", (void *)pthread_self(),
       (unsigned)before, off ? "left alone" : rc == 0 ? "now user-interactive" : "raise failed", rc, policy, prio_before,
       rc2 == 0 ? "max" : "unchanged", rc2);
}

uint32_t queue_submit(d3dmtl_queue_submit *a) {
  raise_submit_thread_qos();
  Queue *q = que(a->queue);
  std::lock_guard<std::mutex> g(q->lock);
  struct Timer { double t0 = CACurrentMediaTime(); ~Timer() { g_submit_us += (uint64_t)((CACurrentMediaTime() - t0) * 1e6); g_submits++; } } timer;
  t_encode_start = timer.t0;
  trace::poll();
  trace::add("S %.6f %p %u %llu", timer.t0, (void *)q, a->count, (unsigned long long)trace::tid());
  q->throttle();
  id<MTL4CommandAllocator> alloc = q->acquire_allocator();
  id<MTL4CommandBuffer> cb = [q->device->mtl newCommandBuffer];
  [cb beginCommandBufferWithAllocator:alloc];
  zero_new_textures(q->device); // done on the GPU before this submit commits
  SubmitSummary sum;
  {
    Uploader up(q);
    auto *streams = reinterpret_cast<const d3dmtl_stream *>((uintptr_t)a->streams);
    double tr = CACurrentMediaTime();
    Replayer r(q, cb, up, &sum); // one for the whole submit: a compute encoder may span lists
    // Chunked commits: the GPU waited for whole submits to be encoded (Expedition 33: ~26 submits a
    // frame, ~0.4 ms idle after each while the next was being encoded). After every chunk_us of
    // encoding, at an encoder boundary, the command buffer so far is committed; queue barriers order
    // the chunks like encoders of one buffer. Their allocators are kept until this submit's timeline
    // value. Default 0 (every encoder boundary): E33 13.30 vs 13.00 fps off (A/B twice), GPU idle
    // 14.6 -> 13.6 ms a frame; 100 and 500 us gained less. D3D12MTL_CHUNK_US=-1 turns it off.
    const double chunk_us = live_value_impl("D3D12MTL_CHUNK_US", 0.0);
    if (chunk_us >= 0) {
      r.chunk_us = chunk_us;
      r.chunk_adapt = live_value_impl("D3D12MTL_CHUNK_ADAPT", -1);
      r.chunk_t0 = CACurrentMediaTime();
      r.flush = [q](id<MTL4CommandBuffer> done) -> id<MTL4CommandBuffer> {
        [done endCommandBuffer];
        q->device->commit_residency();
        id<MTL4CommandBuffer> cbs[] = {done};
        [q->mtl commit:cbs count:1 options:commit_options_impl(q)];
        g_chunks++;
        id<MTL4CommandAllocator> next_alloc = q->acquire_allocator();
        q->allocators.push_back({next_alloc, q->submits + 1}); // free once this whole submit is done
        id<MTL4CommandBuffer> next = [q->device->mtl newCommandBuffer];
        [next beginCommandBufferWithAllocator:next_alloc];
        return next;
      };
    }
    for (uint32_t i = 0; i < a->count; i++)
      r.stream(reinterpret_cast<const uint8_t *>((uintptr_t)streams[i].data), streams[i].size, i + 1 < a->count);
    cb = r.command_buffer(); // the last chunk
    g_replay_us += (uint64_t)((CACurrentMediaTime() - tr) * 1e6);
  } // Uploader returns its chunks tagged with this submit's timeline value
  double tc = CACurrentMediaTime();
  [cb endCommandBuffer];
  q->device->commit_residency(); // after replay: upload chunks may have been created
  id<MTL4CommandBuffer> cbs[] = {cb};
  [q->mtl commit:cbs count:1 options:commit_options_impl(q, &sum)];
  g_commit_us += (uint64_t)((CACurrentMediaTime() - tc) * 1e6);
  q->submits++;
  [q->mtl signalEvent:q->timeline value:q->submits];
  q->allocators.push_back({alloc, q->submits});
  q->trim_chunks();
  reap_graves(q->device);
  if (nanite_check()) nanite_scan_done();
  if (sync_all()) [q->timeline waitUntilSignaledValue:q->submits timeoutMS:20000];
  if (trace_sync_impl()) BLOG("queue %p submit %llu (%u lists)", (void *)q, (unsigned long long)q->submits, a->count);
  return D3DMTL_OK;
}

// What each queue last signalled and waited for, to explain a CPU wait that never ends.
struct QueueSyncNote { Queue *q; uint64_t event, value, submits_then; bool wait; };
std::mutex &g_sync_lock = *new std::mutex;
std::vector<QueueSyncNote> g_sync_notes; // the last 64
std::vector<Queue *> g_queues;
void note_sync(Queue *q, uint64_t event, uint64_t value, bool wait) {
  std::lock_guard<std::mutex> g(g_sync_lock);
  if (std::find(g_queues.begin(), g_queues.end(), q) == g_queues.end()) g_queues.push_back(q);
  g_sync_notes.push_back({q, event, value, q->submits, wait});
  if (g_sync_notes.size() > 64) g_sync_notes.erase(g_sync_notes.begin());
}
extern std::mutex &summaries_lock;
extern std::map<std::pair<Queue *, uint64_t>, std::string> summaries;
// The biggest ExecuteIndirect workloads of submits [first, last] (as the GPU pre-pass saw them).
void dump_ei(Queue *q, uint64_t first, uint64_t last) {
  if (!q->ei_stats) return;
  const uint32_t *st = (const uint32_t *)q->ei_stats.contents;
  std::vector<std::pair<uint32_t, uint32_t>> big;
  for (uint32_t i = 0; i < Queue::kEiSlots; i++)
    if (q->ei_info[i].submit >= first && q->ei_info[i].submit <= last) big.push_back({st[i * 4], i});
  std::sort(big.rbegin(), big.rend());
  for (size_t j = 0; j < big.size() && j < 8; j++) {
    uint32_t i = big[j].second;
    const auto &e = q->ei_info[i];
    BERR("    indirect in submit %llu: pso #%u kind %u, max work %u (%s), active %u of %u, dropped %u",
         (unsigned long long)e.submit, e.pso, e.kind, st[i * 4], e.kind == 2 ? "thread groups" : "vertices x instances",
         st[i * 4 + 1], e.max_count, st[i * 4 + 2]);
  }
}

// The queue's recorded signals and waits just before one of its submits.
void dump_notes(Queue *q, uint64_t submit) {
  std::lock_guard<std::mutex> g(g_sync_lock);
  for (auto &n : g_sync_notes)
    if (n.q == q && n.submits_then + 3 >= submit && n.submits_then < submit)
      BERR("    before it: queue %s event %llx %s %llu (after submit %llu)", n.wait ? "waits for" : "signals",
           (unsigned long long)n.event, n.wait ? ">=" : "=", (unsigned long long)n.value, (unsigned long long)n.submits_then);
}

void dump_sync(uint64_t event) {
  std::lock_guard<std::mutex> g(g_sync_lock);
  for (Queue *q : g_queues) {
    uint64_t done = q->timeline.signaledValue;
    BERR("  queue %p: %llu submits, GPU done with %llu", (void *)q, (unsigned long long)q->submits, (unsigned long long)done);
    std::lock_guard<std::mutex> g2(summaries_lock);
    for (uint64_t k = done + 1; k <= done + 2 && k <= q->submits; k++) {
      auto it = summaries.find({q, k});
      if (it != summaries.end()) BERR("    stuck submit %llu: %s", (unsigned long long)k, it->second.substr(0, 900).c_str());
    }
    dump_ei(q, done + 1, done + 2);
  }
  for (auto &n : g_sync_notes)
    if (n.event == event || n.wait)
      BERR("  queue %p %s event %llx %s %llu (after its submit %llu)%s", (void *)n.q, n.wait ? "waits for" : "signals",
           (unsigned long long)n.event, n.wait ? ">=" : "=", (unsigned long long)n.value, (unsigned long long)n.submits_then,
           n.event == event ? "  <- this event" : "");
}

uint32_t queue_signal(d3dmtl_queue_event *a) {
  Queue *q = que(a->queue);
  std::lock_guard<std::mutex> g(q->lock);
  note_sync(q, a->event, a->value, false);
  if (profile_on()) wake_prof::note_signal(a->event, a->value, q);
  trace::add("Q %.6f %p %llx %llu %llu", CACurrentMediaTime(), (void *)q, (unsigned long long)a->event, (unsigned long long)a->value,
             (unsigned long long)q->commits_issued.load());
  if (nanite_mgr()) {
    struct Priv { id<MTLSharedEvent> ev; uint64_t n; std::atomic<int> inflight{0}; };
    static std::map<Queue *, Priv> &privs = *new std::map<Queue *, Priv>;
    static std::mutex &privs_lock = *new std::mutex;
    Priv *pv;
    {
      std::lock_guard<std::mutex> g2(privs_lock);
      pv = &privs[q];
    }
    // Deferred only after a request readback (about once a frame) and while such a deferred signal
    // is still on its way, so that a later direct signal cannot overtake it.
    if (pv->inflight.load() == 0 && !nanite_pending(q)) {
      [q->mtl signalEvent:borrow<id<MTLSharedEvent>>(a->event) value:a->value];
      if (trace_sync_impl()) BLOG("queue %p signal event %llx = %llu", (void *)q, (unsigned long long)a->event, (unsigned long long)a->value);
      return D3DMTL_OK;
    }
    // The Nanite fix: the game must not see this fence before its request readbacks are filtered.
    // The queue signals a private event after all earlier work (its waits included); a listener
    // filters the finished readbacks and then signals the game's fence from the CPU.
    static MTLSharedEventListener *listener = [[MTLSharedEventListener alloc]
        initWithDispatchQueue:dispatch_queue_create("d3d12mtl.nanite",
                                                    dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0))];
    if (!pv->ev) pv->ev = [q->device->mtl newSharedEvent];
    pv->inflight++;
    const uint64_t n = ++pv->n, v = a->value;
    id<MTLSharedEvent> game = borrow<id<MTLSharedEvent>>(a->event);
    [q->mtl signalEvent:pv->ev value:n];
    [pv->ev notifyListener:listener atValue:n block:^(id<MTLSharedEvent>, uint64_t) {
      nanite_scan_done();
      if (game.signaledValue < v) game.signaledValue = v;
      pv->inflight--;
    }];
  } else {
    [q->mtl signalEvent:borrow<id<MTLSharedEvent>>(a->event) value:a->value];
  }
  if (trace_sync_impl()) BLOG("queue %p signal event %llx = %llu", (void *)q, (unsigned long long)a->event, (unsigned long long)a->value);
  return D3DMTL_OK;
}

uint32_t queue_wait(d3dmtl_queue_event *a) {
  Queue *q = que(a->queue);
  std::lock_guard<std::mutex> g(q->lock);
  note_sync(q, a->event, a->value, true);
  id<MTLSharedEvent> ev = borrow<id<MTLSharedEvent>>(a->event);
  // A GPU wait for a value nothing has signalled yet: if the signal comes late (from the CPU after
  // seconds of pipeline compiles), Metal fails the waiting command buffers with a timeout.
  if (ev.signaledValue < a->value) {
    static std::atomic<int> n{0};
    if (n++ < 50)
      BLOG("queue %p waits (GPU) for event %llx >= %llu, now %llu, before its submit %llu", (void *)q,
           (unsigned long long)a->event, (unsigned long long)a->value, (unsigned long long)ev.signaledValue,
           (unsigned long long)q->submits + 1);
  }
  // D3D12MTL_SKIP_MET_WAITS=1 (live): a wait for a value the event already has (seen from the CPU)
  // is left out: the signal ran after the signalling queue's earlier work completed.
  const bool met = ev.signaledValue >= a->value;
  (met ? g_waits_met : g_waits_pending)++;
  if (met && live_value_impl("D3D12MTL_SKIP_MET_WAITS", 0) != 0) return D3DMTL_OK;
  [q->mtl waitForEvent:ev value:a->value];
  q->waited_since_commit = true;
  if (trace_sync_impl()) BLOG("queue %p wait event %llx >= %llu (now %llu)", (void *)q, (unsigned long long)a->event, (unsigned long long)a->value,
                         (unsigned long long)borrow<id<MTLSharedEvent>>(a->event).signaledValue);
  return D3DMTL_OK;
}

void placed_fallback(const char *what, uint64_t size, uint64_t offset, uint64_t heap_size) {
  static std::atomic<int> n{0};
  if (n++ < 10)
    BERR("placed %s of %llu bytes at %llu could not go into its heap of %llu bytes: own memory (no aliasing)", what,
         (unsigned long long)size, (unsigned long long)offset, (unsigned long long)heap_size);
}

// ID3D12Heap -> MTLHeap of placement type: placed resources go to their D3D12 offsets and alias as
// in D3D12. Untracked: our barriers order the GPU work. The heap is resident as a whole.
// D3D12 heaps start 64 KB-aligned in GPU address space (Unreal's transient allocator aligns absolute
// addresses: heap address + offset). An MTLHeap may start only 16/32 KB-aligned (Expedition 33:
// ...918000), and a 128 MB request then did not fit its fresh 128 MB heap (+32 KB of padding): the
// allocator returned null and the game crashed. So every heap gets 64 KB more, and placed resources
// go `pad` bytes further in, so that D3D12 offset 0 is 64 KB-aligned.
std::mutex &heap_pad_lock = *new std::mutex;
std::unordered_map<void *, uint64_t> &heap_pads = *new std::unordered_map<void *, uint64_t>;
uint64_t heap_pad(id<MTLHeap> h) {
  std::lock_guard<std::mutex> g(heap_pad_lock);
  auto it = heap_pads.find((__bridge void *)h);
  return it == heap_pads.end() ? 0 : it->second;
}

uint32_t heap_create(d3dmtl_heap_create *a) {
  Device *d = dev(a->device);
  MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
  hd.type = MTLHeapTypePlacement;
  hd.size = a->size + 65536;
  hd.storageMode = a->storage == D3DMTL_STORAGE_SHARED ? MTLStorageModeShared : MTLStorageModePrivate;
  hd.hazardTrackingMode = MTLHazardTrackingModeUntracked;
  id<MTLHeap> h = [d->mtl newHeapWithDescriptor:hd];
  if (!h) return D3DMTL_E_OUTOFMEMORY;
  uint64_t pad = 0;
  {
    MTLResourceOptions o = (hd.storageMode == MTLStorageModeShared ? MTLResourceStorageModeShared : MTLResourceStorageModePrivate) |
                           MTLResourceHazardTrackingModeUntracked;
    id<MTLBuffer> probe = [h newBufferWithLength:256 options:o offset:0];
    if (probe) pad = (65536 - probe.gpuAddress % 65536) % 65536;
  }
  {
    std::lock_guard<std::mutex> g(heap_pad_lock);
    heap_pads[(__bridge void *)h] = pad;
  }
  d->add(h);
  a->heap = retain(h);
  return D3DMTL_OK;
}

uint32_t buffer_create(d3dmtl_buffer_create *a) {
  Device *d = dev(a->device);
  MTLResourceOptions opts = MTLResourceHazardTrackingModeUntracked |
      (a->storage == D3DMTL_STORAGE_SHARED ? MTLResourceStorageModeShared : MTLResourceStorageModePrivate);
  id<MTLBuffer> b = nil;
  a->placed = 0;
  if (a->heap) { // a placed resource: in the heap at its offset (its memory may alias other resources')
    id<MTLHeap> heap = borrow<id<MTLHeap>>(a->heap);
    if (heap.storageMode == ((opts & MTLResourceStorageModeShared) ? MTLStorageModeShared : MTLStorageModePrivate))
      b = [heap newBufferWithLength:a->size options:opts offset:a->heap_offset + heap_pad(heap)];
    if (b) a->placed = 1;
    else placed_fallback("buffer", a->size, a->heap_offset, heap.size);
  }
  if (!b) {
    b = [d->mtl newBufferWithLength:a->size options:opts];
    if (!b) return D3DMTL_E_OUTOFMEMORY;
    d->add(b);
  }
  a->gpu_address = b.gpuAddress;
  a->cpu_address = a->storage == D3DMTL_STORAGE_SHARED ? (uint64_t)(uintptr_t)b.contents : 0;
  a->buffer = retain(b);
  return D3DMTL_OK;
}

uint32_t texture_create(d3dmtl_texture_create *a) {
  Device *d = dev(a->device);
  MTLTextureDescriptor *td = [MTLTextureDescriptor new];
  static const MTLTextureType kinds[] = {MTLTextureType1D, MTLTextureType1DArray, MTLTextureType2D,
                                         MTLTextureType2DArray, MTLTextureType2DMultisample,
                                         MTLTextureType2DMultisampleArray, MTLTextureType3D};
  if (a->kind >= sizeof(kinds) / sizeof(kinds[0])) return D3DMTL_E_INVALIDARG;
  td.textureType = kinds[a->kind];
  td.pixelFormat = (MTLPixelFormat)a->pixel_format;
  td.width = a->width;
  td.height = a->height;
  if (a->kind == D3DMTL_TEX_3D) td.depth = a->depth_or_array;
  else td.arrayLength = a->depth_or_array;
  td.mipmapLevelCount = a->mip_levels;
  td.sampleCount = metal_sample_count(d->mtl, a->sample_count);
  MTLTextureUsage usage = 0;
  if (a->usage & D3DMTL_TEX_USAGE_SHADER_READ) usage |= MTLTextureUsageShaderRead;
  if (a->usage & D3DMTL_TEX_USAGE_SHADER_WRITE) usage |= MTLTextureUsageShaderWrite;
  if (a->usage & D3DMTL_TEX_USAGE_RENDER_TARGET) usage |= MTLTextureUsageRenderTarget;
  if (a->usage & D3DMTL_TEX_USAGE_PIXEL_FORMAT_VIEW) usage |= MTLTextureUsagePixelFormatView;
  // D3D12MTL_ATOMIC64_EMU=1: a single-level 2D RG32Uint UAV (UE's 64-bit Nanite visibility buffer)
  // lives in a buffer, so the emulated 64-bit atomics (dxil_patch.cpp) can reach its words as a raw
  // buffer. Fixed row pitch of 32768 bytes, which the rewritten shaders assume.
  if (emulate_atomic64(d) && a->pixel_format == MTLPixelFormatRG32Uint && (usage & MTLTextureUsageShaderWrite) &&
      a->kind == D3DMTL_TEX_2D && a->mip_levels <= 1 && a->depth_or_array <= 1 && a->sample_count <= 1 && a->width <= 4096) {
    NSUInteger pitch = 32768; // dxil_patch.cpp kPitchShift
    NSUInteger size = pitch * a->height;
    if (a->heap_size == UINT64_MAX) { // size query: it gets memory of its own anyway (not placed)
      a->heap_size = size;
      a->heap_align = 65536;
      return D3DMTL_OK;
    }
    a->placed = 0;
    id<MTLBuffer> buf = [d->mtl newBufferWithLength:size options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked];
    if (!buf) return D3DMTL_E_OUTOFMEMORY;
    td.usage = usage;
    td.storageMode = MTLStorageModePrivate;
    td.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    id<MTLTexture> t = [buf newTextureWithDescriptor:td offset:0 bytesPerRow:pitch];
    if (!t) return D3DMTL_E_OUTOFMEMORY;
    d->add(buf);
    d->add(t);
    a->resource_id = t.gpuResourceID._impl;
    a->texture = retain(t);
    a->buffer_va = buf.gpuAddress;
    a->buffer_size = size;
    static std::atomic<int> logged{0};
    if (logged++ < 10) BLOG("64-bit atomic emulation: %ux%u RG32Uint UAV texture in a buffer (pitch %lu)", a->width, a->height, (unsigned long)pitch);
    return D3DMTL_OK;
  }
  const bool size_only = a->heap_size == UINT64_MAX; // D3DMTL_CALL_TEXTURE_SIZE
  const bool in_heap = a->heap && !size_only;
  bool added_rt = false; // render-target usage only for the zero-initialising clear
  // UAV-only textures are zero-initialised too (see zero_new_textures), which needs a render
  // pass: common colour formats get render-target usage for that.
  if ((usage & MTLTextureUsageShaderWrite) && !(usage & MTLTextureUsageRenderTarget) && a->storage != D3DMTL_STORAGE_SHARED &&
      !a->heap && !size_only) { // placed textures are not zeroed (D3D12 leaves them undefined; aliases share the memory)
    // Every uncompressed colour format below 130 is colour-renderable on Apple GPUs (the list of
    // a few common formats this replaced left e.g. RGBA8Uint and R16Sint UAVs holding old memory:
    // garbage that history buffers then kept for the whole run).
    const auto f = (MTLPixelFormat)a->pixel_format;
    if (f != MTLPixelFormatInvalid && f < 130 && !has_depth(f) && !has_stencil(f)) {
      usage |= MTLTextureUsageRenderTarget;
      added_rt = true;
    }
  }
  td.usage = usage;
  td.storageMode = a->storage == D3DMTL_STORAGE_SHARED ? MTLStorageModeShared : MTLStorageModePrivate;
  td.hazardTrackingMode = MTLHazardTrackingModeUntracked;
  // Shader-writable textures without lossless compression: a UAV-written texture read back
  // through a descriptor returned stale contents (a constant colour) while a blit of it saw the
  // written data — UE's TSR output was a flat colour and the frame black (D3D12MTL_GPU_OPT=1: off).
  static const bool gpu_opt = getenv("D3D12MTL_GPU_OPT") != nullptr;
  // D3D12MTL_GPU_OPT=2 (experiment): compression off only for UAV textures given render-target
  // usage just for the clear.
  static const int gpu_opt_mode = getenv("D3D12MTL_GPU_OPT") ? atoi(getenv("D3D12MTL_GPU_OPT")) : 0;
  if ((usage & MTLTextureUsageShaderWrite) && !gpu_opt && true) td.allowGPUOptimizedContents = NO;
  if (gpu_opt_mode == 2) td.allowGPUOptimizedContents = (usage & MTLTextureUsageShaderWrite) && added_rt ? NO : YES;
  if (size_only) {
    MTLSizeAndAlign sa = [d->mtl heapTextureSizeAndAlignWithDescriptor:td];
    a->heap_size = sa.size;
    a->heap_align = sa.align;
    return D3DMTL_OK;
  }
  id<MTLTexture> t = nil;
  a->placed = 0;
  if (in_heap) {
    id<MTLHeap> heap = borrow<id<MTLHeap>>(a->heap);
    if (heap.storageMode == td.storageMode) t = [heap newTextureWithDescriptor:td offset:a->heap_offset + heap_pad(heap)];
    if (t) {
      a->placed = 1;
      a->resource_id = t.gpuResourceID._impl;
      a->texture = retain(t);
      return D3DMTL_OK; // the heap is resident; no zeroing
    }
    placed_fallback("texture", [d->mtl heapTextureSizeAndAlignWithDescriptor:td].size, a->heap_offset, heap.size);
  }
  t = [d->mtl newTextureWithDescriptor:td];
  if (!t && added_rt) { // a format Metal will not render to: no zeroing clear then
    usage &= ~MTLTextureUsageRenderTarget;
    td.usage = usage;
    t = [d->mtl newTextureWithDescriptor:td];
  }
  if (!t) return D3DMTL_E_OUTOFMEMORY;
  d->add(t);
  if ((usage & MTLTextureUsageRenderTarget) && td.storageMode == MTLStorageModePrivate) {
    std::lock_guard<std::mutex> g(d->zero_lock);
    d->zero_pending.push_back(t);
  }
  a->resource_id = t.gpuResourceID._impl;
  a->texture = retain(t);
  return D3DMTL_OK;
}

// Frees the graves whose queues have finished the work submitted before the destroy.
// Snapshots grow monotonically per queue, so the oldest graves finish first.
void reap_graves(Device *d) {
  std::lock_guard<std::mutex> g(d->grave_lock);
  while (!d->graves.empty()) {
    const Device::Grave &gr = d->graves.front();
    bool done = true;
    for (auto &w : gr.wait) {
      if (std::find(d->queues.begin(), d->queues.end(), w.first) == d->queues.end()) continue; // queue gone
      uint64_t target = std::min<uint64_t>(w.second, w.first->submits);
      if (w.first->timeline.signaledValue < target) { done = false; break; }
    }
    if (!done) break;
    d->remove(borrow<id<MTLAllocation>>(gr.h));
    release(gr.h);
    d->graves.pop_front();
  }
}

uint32_t resource_destroy(d3dmtl_resource_destroy *a) {
  if (!a->resource) return D3DMTL_OK;
  Device *d = dev(a->device);
  {
    std::lock_guard<std::mutex> g(d->grave_lock);
    Device::Grave gr{a->resource, {}};
    // +1: a submit may be encoding on another thread right now
    for (Queue *q : d->queues) gr.wait.push_back({q, q->submits + 1});
    d->graves.push_back(std::move(gr));
  }
  reap_graves(d);
  return D3DMTL_OK;
}

uint32_t event_create(d3dmtl_event_create *a) {
  id<MTLSharedEvent> e = [dev(a->device)->mtl newSharedEvent];
  if (!e) return D3DMTL_E_FAIL;
  e.signaledValue = a->initial_value;
  a->event = retain(e);
  return D3DMTL_OK;
}

uint32_t event_value(d3dmtl_event_op *a) {
  a->value = borrow<id<MTLSharedEvent>>(a->event).signaledValue;
  return D3DMTL_OK;
}

uint32_t event_signal_cpu(d3dmtl_event_op *a) {
  borrow<id<MTLSharedEvent>>(a->event).signaledValue = a->value;
  if (trace_sync_impl()) BLOG("CPU signal event %llx = %llu", (unsigned long long)a->event, (unsigned long long)a->value);
  return D3DMTL_OK;
}

uint32_t event_wait_cpu(d3dmtl_event_op *a) {
  id<MTLSharedEvent> e = borrow<id<MTLSharedEvent>>(a->event);
  uint64_t timeout = a->timeout_ms;
  if (timeout == UINT64_MAX) {
    int seconds = 0;
    while (![e waitUntilSignaledValue:a->value timeoutMS:1000])
      if (++seconds == 10 || (trace_sync_impl() && seconds == 3))
      {
        BERR("CPU wait for event %llx >= %llu has taken %d s (value is %llu)", (unsigned long long)a->event,
             (unsigned long long)a->value, seconds, (unsigned long long)e.signaledValue);
        if (seconds == 10) dump_sync(a->event);
      }
    return D3DMTL_OK;
  }
  const bool blocked = (profile_on() || trace::on) && e.signaledValue < a->value;
  const double w0 = CACurrentMediaTime();
  const bool ok = [e waitUntilSignaledValue:a->value timeoutMS:timeout];
  if (ok && blocked) {
    const double w1 = CACurrentMediaTime();
    wake_prof::note_wake(a->event, a->value, w1);
    trace::add("W %.6f %llx %llu %.6f %llu", w0, (unsigned long long)a->event, (unsigned long long)a->value, w1, (unsigned long long)trace::tid());
  }
  return ok ? D3DMTL_OK : D3DMTL_E_TIMEOUT;
}

uint32_t buffer_view_create(d3dmtl_buffer_view_create *a) {
  Device *d = dev(a->device);
  id<MTLBuffer> buf = borrow<id<MTLBuffer>>(a->buffer);
  NSUInteger align = [d->mtl minimumTextureBufferAlignmentForPixelFormat:(MTLPixelFormat)a->pixel_format];
  uint64_t base = a->offset & ~(uint64_t)(align - 1);
  uint32_t elem_off = (uint32_t)((a->offset - base) / a->element_size);
  NSUInteger width = (NSUInteger)a->elements + elem_off;
  if (typed_offset_fix()) {
    // The shaders add (width & 15) to every index (dxil_patch.cpp): width = 16 k + offset, k as
    // small as covers the view, within the buffer (a view cut short loses up to 15 elements).
    const NSUInteger max_w = (buf.length - base) / a->element_size;
    NSUInteger k = ((NSUInteger)a->elements + 15) / 16;
    if (16 * k + elem_off > max_w) k = max_w >= elem_off ? (max_w - elem_off) / 16 : 0;
    if (k) width = 16 * k + elem_off;
    else if (elem_off) BERR("typed buffer view: offset %u elements cannot be encoded (%u elements)", elem_off, a->elements);
  }
  MTLTextureDescriptor *td = [MTLTextureDescriptor
      textureBufferDescriptorWithPixelFormat:(MTLPixelFormat)a->pixel_format
                                       width:width
                             resourceOptions:buf.resourceOptions
                                       usage:MTLTextureUsageShaderRead | (a->writable ? MTLTextureUsageShaderWrite : 0)];
  NSUInteger row = (width * a->element_size + align - 1) & ~(NSUInteger)(align - 1);
  id<MTLTexture> t = [buf newTextureWithDescriptor:td offset:base bytesPerRow:row];
  if (!t) {
    BERR("typed buffer view (format %u, %u elements at %llu) failed", a->pixel_format, a->elements,
         (unsigned long long)a->offset);
    return D3DMTL_E_INVALIDARG;
  }
  static std::atomic<int> logged{0};
  if (logged++ < 50) // UE creates these every frame
    BLOG("typed buffer view: format %u, offset %llu, alignment %lu -> view at %llu + %u elements", a->pixel_format,
         (unsigned long long)a->offset, (unsigned long)align, (unsigned long long)base, elem_off);
  a->resource_id = t.gpuResourceID._impl;
  a->element_offset = elem_off;
  a->view = retain(t);
  return D3DMTL_OK;
}

uint32_t texture_view_create(d3dmtl_texture_view_create *a) {
  id<MTLTexture> t = borrow<id<MTLTexture>>(a->texture);
  id<MTLTexture> v;
  if (a->pixel_format == MTLPixelFormatX32_Stencil8) // D3D12 stencil SRVs return the value in G
    v = [t newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8 textureType:(MTLTextureType)a->texture_type
                                  levels:NSMakeRange(a->level_start, a->level_count)
                                  slices:NSMakeRange(a->slice_start, a->slice_count)
                                 swizzle:MTLTextureSwizzleChannelsMake(MTLTextureSwizzleZero, MTLTextureSwizzleRed,
                                                                       MTLTextureSwizzleZero, MTLTextureSwizzleOne)];
  else
    v = [t newTextureViewWithPixelFormat:(MTLPixelFormat)a->pixel_format
                             textureType:(MTLTextureType)a->texture_type
                                  levels:NSMakeRange(a->level_start, a->level_count)
                                  slices:NSMakeRange(a->slice_start, a->slice_count)];
  if (!v) {
    BERR("texture view (format %u, type %u, levels %u+%u, slices %u+%u) failed", a->pixel_format, a->texture_type,
         a->level_start, a->level_count, a->slice_start, a->slice_count);
    return D3DMTL_E_INVALIDARG;
  }
  a->resource_id = v.gpuResourceID._impl;
  a->view = retain(v);
  if (ssgi_debug_views()) note_view(v.gpuResourceID._impl, v);
  return D3DMTL_OK;
}

} // namespace

namespace d3d12mtl::backend {
std::atomic<uint64_t> g_residency_us{0}, g_residency_commits{0}, g_throttle_us{0}, g_replay_us{0}, g_commit_us{0};

uint64_t gpu_chunks() { return g_chunks.exchange(0); }
void fence_wake_stats(double *avg_us, double *worst_us, uint64_t *n) { wake_prof::take(avg_us, worst_us, n); }
double live_value(const char *name, double def) { return live_value_impl(name, def); }
std::string live_tag() { return live_tag_impl(); }
std::string pass_profile_report(double frames) {
  if (const uint64_t fnn = g_fill_n.exchange(0))
    BLOG("query resolves (FILL_U64): %.1f a frame (%.1f written by the CPU), %.0f KB a frame", fnn / std::max(1.0, frames),
         g_fill_cpu.exchange(0) / std::max(1.0, frames), g_fill_bytes.exchange(0) / 1024.0 / std::max(1.0, frames));
  if (const uint64_t u = g_ei_unhoisted.exchange(0)) BLOG("indirect draws with a pre-pass encoder of their own: %.1f a frame", u / std::max(1.0, frames));
  std::lock_guard<std::mutex> g(g_pp_lock);
  if (g_pp.empty()) return "";
  std::vector<std::pair<double, std::string>> v;
  for (auto &e : g_pp) v.push_back({e.second.first, e.first + " x" + std::to_string((unsigned long long)(e.second.second / std::max(1.0, frames)))});
  std::sort(v.rbegin(), v.rend());
  char b[256];
  snprintf(b, sizeof(b), "pass profile: %.2f ms of encoders a frame; top:", g_pp_total * 1000 / std::max(1.0, frames));
  std::string r = b;
  for (size_t i = 0; i < v.size() && i < 25; i++) {
    snprintf(b, sizeof(b), "\n  %6.2f ms  %s", v[i].first * 1000 / std::max(1.0, frames), v[i].second.c_str());
    r += b;
  }
  g_pp.clear();
  g_pp_total = 0;
  return r;
}
uint64_t gpu_gap_encode_us() { return g_gap_encode_us.exchange(0); }
void gpu_wait_counts(uint64_t *met, uint64_t *pending) { *met = g_waits_met.exchange(0); *pending = g_waits_pending.exchange(0); }
void gpu_gap_kinds(uint64_t *wait_us, uint64_t *present_us, uint64_t *other_us) {
  *wait_us = g_gap_wait_us.exchange(0);
  *present_us = g_gap_present_us.exchange(0);
  *other_us = g_gap_other_us.exchange(0);
}
void gpu_gap_stats(uint64_t *gap_us, uint64_t *cpu_us, uint64_t *n) {
  *gap_us = g_gap_us.exchange(0);
  *cpu_us = g_gap_cpu_us.exchange(0);
  *n = g_gap_n.exchange(0);
}

void hud_gpu_stats(uint64_t *draws, uint64_t *dispatches, uint64_t *encoders, uint64_t *gpu_us) {
  *draws = g_hud_draws.exchange(0);
  *dispatches = g_hud_dispatches.exchange(0);
  *encoders = g_hud_encoders.exchange(0);
  *gpu_us = g_hud_gpu_us.exchange(0);
}

void cpu_stats(uint64_t *zf, uint64_t *zw, uint64_t *su, uint64_t *sn) {
  *zf = g_zero_flushes.exchange(0); *zw = g_zero_wait_us.exchange(0); *su = g_submit_us.exchange(0); *sn = g_submits.exchange(0);
}

void peek_present() { peek_present_impl(); }
MTL4CommitOptions *commit_options(Queue *q) { return commit_options_impl(q, nullptr, true); }
bool trace_sync() { return trace_sync_impl(); }
// D3D12_SAMPLER_DESC -> MTLSamplerState usable from argument buffers, cached by description.
uint32_t sampler_create(d3dmtl_sampler_create *a) {
  Device *d = dev(a->device);
  static std::mutex &lock = *new std::mutex;
  static std::vector<std::pair<std::vector<uint8_t>, id<MTLSamplerState>>> cache;
  std::vector<uint8_t> key((const uint8_t *)&a->filter, (const uint8_t *)&a->resource_id);
  std::lock_guard<std::mutex> g(lock);
  for (auto &e : cache)
    if (e.first == key) { a->resource_id = e.second.gpuResourceID._impl; return D3DMTL_OK; }

  MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
  uint32_t f = a->filter;
  sd.mipFilter = (f & 0x1) ? MTLSamplerMipFilterLinear : MTLSamplerMipFilterNearest;
  sd.magFilter = (f & 0x4) ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
  sd.minFilter = (f & 0x10) ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
  if (f & 0x40) { // anisotropic
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.mipFilter = MTLSamplerMipFilterLinear;
    sd.maxAnisotropy = std::clamp<uint32_t>(a->max_anisotropy, 1, 16);
  }
  uint32_t reduction = (f >> 7) & 3; // 1 = comparison (2/3 = min/max: not on Metal)
  if (reduction == 1 && a->comparison >= 1 && a->comparison <= 8)
    sd.compareFunction = (MTLCompareFunction)(a->comparison - 1);
  auto mode = [](uint32_t m) {
    switch (m) {
    case 2: return MTLSamplerAddressModeMirrorRepeat;
    case 3: return MTLSamplerAddressModeClampToEdge;
    case 4: return MTLSamplerAddressModeClampToBorderColor;
    case 5: return MTLSamplerAddressModeMirrorClampToEdge;
    default: return MTLSamplerAddressModeRepeat;
    }
  };
  sd.sAddressMode = mode(a->address_u);
  sd.tAddressMode = mode(a->address_v);
  sd.rAddressMode = mode(a->address_w);
  // Metal has three border colours; take the nearest.
  const float *b = a->border_color;
  sd.borderColor = b[3] < 0.5f ? MTLSamplerBorderColorTransparentBlack
                 : (b[0] + b[1] + b[2]) > 1.5f ? MTLSamplerBorderColorOpaqueWhite : MTLSamplerBorderColorOpaqueBlack;
  if (getenv("D3D12MTL_TEST_BORDER_BLACK")) sd.borderColor = MTLSamplerBorderColorOpaqueBlack; // experiment
  sd.lodMinClamp = std::max(0.0f, a->min_lod);
  sd.lodMaxClamp = a->max_lod;
  sd.supportArgumentBuffers = YES;
  id<MTLSamplerState> s = [d->mtl newSamplerStateWithDescriptor:sd];
  if (!s) return D3DMTL_E_FAIL;
  cache.emplace_back(key, s);
  a->resource_id = s.gpuResourceID._impl;
  return D3DMTL_OK;
}

} // namespace d3d12mtl::backend

extern "C" uint32_t d3d12mtl_backend_call(uint32_t code, void *params) {
  @autoreleasepool {
    switch (code) {
    case D3DMTL_CALL_DEVICE_CREATE: return device_create((d3dmtl_device_create *)params);
    case D3DMTL_CALL_DEVICE_DESTROY: delete dev(((d3dmtl_handle_arg *)params)->handle); return D3DMTL_OK;
    case D3DMTL_CALL_QUEUE_CREATE: return queue_create((d3dmtl_queue_create *)params);
    case D3DMTL_CALL_QUEUE_DESTROY: return queue_destroy((d3dmtl_handle_arg *)params);
    case D3DMTL_CALL_QUEUE_SUBMIT: return queue_submit((d3dmtl_queue_submit *)params);
    case D3DMTL_CALL_QUEUE_SIGNAL: return queue_signal((d3dmtl_queue_event *)params);
    case D3DMTL_CALL_QUEUE_WAIT: return queue_wait((d3dmtl_queue_event *)params);
    case D3DMTL_CALL_BUFFER_CREATE: return buffer_create((d3dmtl_buffer_create *)params);
    case D3DMTL_CALL_HEAP_CREATE: return heap_create((d3dmtl_heap_create *)params);
    case D3DMTL_CALL_TEXTURE_SIZE: {
      auto *t = (d3dmtl_texture_create *)params;
      t->heap_size = UINT64_MAX; // asks texture_create for the size only
      return texture_create(t);
    }
    case D3DMTL_CALL_TEXTURE_CREATE: return texture_create((d3dmtl_texture_create *)params);
    case D3DMTL_CALL_RESOURCE_DESTROY: return resource_destroy((d3dmtl_resource_destroy *)params);
    case D3DMTL_CALL_EVENT_CREATE: return event_create((d3dmtl_event_create *)params);
    case D3DMTL_CALL_EVENT_DESTROY: release(((d3dmtl_handle_arg *)params)->handle); return D3DMTL_OK;
    case D3DMTL_CALL_EVENT_VALUE: return event_value((d3dmtl_event_op *)params);
    case D3DMTL_CALL_EVENT_SIGNAL_CPU: return event_signal_cpu((d3dmtl_event_op *)params);
    case D3DMTL_CALL_EVENT_WAIT_CPU: return event_wait_cpu((d3dmtl_event_op *)params);
    case D3DMTL_CALL_ROOTSIG_CREATE: return rootsig_create((d3dmtl_rootsig_create *)params);
    case D3DMTL_CALL_ROOTSIG_DESTROY: return rootsig_destroy((d3dmtl_handle_arg *)params);
    case D3DMTL_CALL_PSO_CREATE_GRAPHICS: return pso_create_graphics((d3dmtl_graphics_pso_create *)params);
    case D3DMTL_CALL_PSO_DESTROY: return pso_destroy((d3dmtl_handle_arg *)params);
    case D3DMTL_CALL_ADAPTER_INFO: return adapter_info((d3dmtl_device_create *)params);
    case D3DMTL_CALL_SWAPCHAIN_CREATE: return swapchain_create((d3dmtl_swapchain_create *)params);
    case D3DMTL_CALL_SWAPCHAIN_DESTROY: return swapchain_destroy((d3dmtl_handle_arg *)params);
    case D3DMTL_CALL_SWAPCHAIN_RESIZE: return swapchain_resize((d3dmtl_swapchain_resize *)params);
    case D3DMTL_CALL_SWAPCHAIN_PRESENT: return swapchain_present((d3dmtl_swapchain_present *)params);
    case D3DMTL_CALL_SAMPLER_CREATE: return sampler_create((d3dmtl_sampler_create *)params);
    case D3DMTL_CALL_TEXTURE_VIEW_CREATE: return texture_view_create((d3dmtl_texture_view_create *)params);
    case D3DMTL_CALL_BUFFER_VIEW_CREATE: return buffer_view_create((d3dmtl_buffer_view_create *)params);
    case D3DMTL_CALL_OBJECT_RELEASE: release(((d3dmtl_handle_arg *)params)->handle); return D3DMTL_OK;
    case D3DMTL_CALL_PSO_CREATE_COMPUTE: return pso_create_compute((d3dmtl_compute_pso_create *)params);
    case D3DMTL_CALL_LOG:
      fprintf(stderr, "%.*s\n", (int)sizeof(((d3dmtl_log *)params)->text), ((d3dmtl_log *)params)->text);
      return D3DMTL_OK;
    default: BERR("unknown call %u", code); return D3DMTL_E_INVALIDARG;
    }
  }
}
