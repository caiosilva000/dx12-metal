// D3D12MTL_PEEK_DIR: per-render-pass statistics & thumbnail dumping of one frame (debugging).
// Touch <dir>/trigger while the game runs: the next frame's render passes copy a crop of
// render target 0 to memory, and at the following present every pass is logged in order with
// its format, NaN/Inf count, mean and max, plus a thumbnail of the full-screen ones.
#import <Metal/Metal.h>
#include "backend.hpp"
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <unistd.h>
#include <thread>
#include <vector>

namespace d3d12mtl::backend {

std::atomic<bool> peek_active{false};

namespace {

struct PeekEntry {
  Queue *q; uint64_t done_at; uint32_t seq;
  id<MTLBuffer> buf; MTLPixelFormat fmt; uint32_t w, h, bpr, full_w, full_h;
  std::string names;
};

std::mutex &peek_lock = *new std::mutex;
std::vector<PeekEntry> &peek_entries = *new std::vector<PeekEntry>;
uint64_t peek_bytes = 0;
uint32_t peek_seq = 0;
std::string &peek_filter = *new std::string; // from the trigger file's contents, else D3D12MTL_PEEK_ONLY

// Memory the copies of one peeked frame may use (D3D12MTL_PEEK_MB, default 1536).
uint64_t peek_budget() {
  static const uint64_t mb = getenv("D3D12MTL_PEEK_MB") ? strtoull(getenv("D3D12MTL_PEEK_MB"), nullptr, 10) : 1536;
  return mb << 20;
}

const char *peek_dir() {
  static const char *d = getenv("D3D12MTL_PEEK_DIR");
  return d;
}

float h2f(uint16_t h) { __fp16 v; memcpy(&v, &h, 2); return (float)v; }
float f11(uint32_t v, int mbits) {
  uint32_t m = v & ((1u << mbits) - 1), e = v >> mbits;
  if (e == 31) return m ? NAN : INFINITY;
  if (e == 0) return ldexpf((float)m, -14 - mbits);
  return ldexpf(1.0f + (float)m / (1 << mbits), (int)e - 15);
}

// Decodes one texel into up to 4 floats; returns the channel count, 0 if the format is unknown.
int peek_texel(MTLPixelFormat f, const uint8_t *p, float *o) {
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
  case MTLPixelFormatR16Unorm: case MTLPixelFormatDepth16Unorm: o[0] = *(const uint16_t *)p / 65535.0f; return 1;
  case MTLPixelFormatR8Uint: o[0] = (float)p[0]; return 1;
  case MTLPixelFormatRG8Unorm: o[0] = p[0] / 255.0f; o[1] = p[1] / 255.0f; return 2;
  case MTLPixelFormatR32Uint: { uint32_t v; memcpy(&v, p, 4); o[0] = (float)v; return 1; }
  default: return 0;
  }
}

} // namespace

// D3D12MTL_PEEK_ONLY=<name>: only passes and dispatches whose pipeline names contain it ('|' separates
// alternatives; '@full': at least 1400 wide; '@w=LO-HI': LO..HI wide). The trigger file's contents override it.
bool peek_wanted(const std::string &names, uint32_t width) {
  static const char *env = getenv("D3D12MTL_PEEK_ONLY");
  const char *only = !peek_filter.empty() ? peek_filter.c_str() : env;
  if (!only) return true;
  for (const char *p = only; *p;) {
    const char *e = strchr(p, '|');
    std::string tok(p, e ? (size_t)(e - p) : strlen(p));
    unsigned lo = 0, hi = 0;
    if (sscanf(tok.c_str(), "@w=%u-%u", &lo, &hi) == 2) { // passes lo..hi wide (0: unknown, kept)
      if (!width || (width >= lo && width <= hi)) return true;
    } else if (tok == "@full" ? width >= 1400 : (!tok.empty() && names.find(tok) != std::string::npos))
      return true;
    if (!e) break;
    p = e + 1;
  }
  return false;
}

uint32_t peek_bpp(MTLPixelFormat f) {
  switch (f) {
  case MTLPixelFormatRGBA32Float: return 16;
  case MTLPixelFormatRGBA16Float: case MTLPixelFormatRG32Float: return 8;
  case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Uint: return 1;
  case MTLPixelFormatRG8Unorm: case MTLPixelFormatR16Float: case MTLPixelFormatR16Unorm: case MTLPixelFormatDepth16Unorm: return 2;
  case MTLPixelFormatRG16Float: case MTLPixelFormatR32Float: case MTLPixelFormatRG11B10Float:
  case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: case MTLPixelFormatBGRA8Unorm:
  case MTLPixelFormatBGRA8Unorm_sRGB: case MTLPixelFormatRGB10A2Unorm: case MTLPixelFormatR32Uint: return 4;
  default: return 0;
  }
}

bool peek_reserve_bytes(uint64_t bytes) {
  std::lock_guard<std::mutex> g(peek_lock);
  if (peek_bytes + bytes > peek_budget()) return false;
  peek_bytes += bytes;
  return true;
}

void peek_push(Queue *q, uint64_t done_at, id<MTLBuffer> buf, MTLPixelFormat fmt,
               uint32_t w, uint32_t h, uint32_t bpr, uint32_t full_w, uint32_t full_h, std::string names) {
  std::lock_guard<std::mutex> g(peek_lock);
  peek_entries.push_back({q, done_at, peek_seq++, buf, fmt, w, h, bpr, full_w, full_h, std::move(names)});
}

// Called at every present: finishes a peeked frame, and arms the next one when triggered.
void peek_present() {
  const char *dir = peek_dir();
  if (!dir) return;
  // A peeked frame is finished once every pass in it was submitted (a pass recorded for a later submit, e.g. on
  // another queue, must not be waited for here: the present holds its queue's lock, and waiting 10 s per such
  // pass hung Cyberpunk 2077). Up to 120 presents later; passes still unsubmitted then are dropped.
  static bool finishing = false;
  static int tries = 0;
  if (peek_active.exchange(false)) { finishing = true; tries = 0; }
  if (finishing) {
    bool ready = true;
    {
      std::lock_guard<std::mutex> g(peek_lock);
      for (const PeekEntry &e : peek_entries)
        if (e.done_at > __atomic_load_n(&e.q->submits, __ATOMIC_RELAXED)) { ready = false; break; }
    }
    if (!ready && ++tries < 120) return;
    finishing = false;
    std::vector<PeekEntry> list;
    { std::lock_guard<std::mutex> g(peek_lock); list.swap(peek_entries); peek_bytes = 0; }
    // Read back on a thread of its own: a long stall in the present tripped Cyberpunk 2077's watchdog (int 3).
    static int frames = 0;
    const int frame = ++frames;
    std::thread([list = std::move(list), dir, frame]() mutable {
      @autoreleasepool {
        std::string logpath = std::string(dir) + "/peek" + std::to_string(frame) + ".txt";
        FILE *log = fopen(logpath.c_str(), "w");
        for (PeekEntry &e : list) {
          if (e.done_at > __atomic_load_n(&e.q->submits, __ATOMIC_RELAXED) ||
              ![e.q->timeline waitUntilSignaledValue:e.done_at timeoutMS:2000]) {
            e.q->device->remove(e.buf);
            continue;
          }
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
          static const uint32_t min_w = getenv("D3D12MTL_PEEK_MINW") ? (uint32_t)atoi(getenv("D3D12MTL_PEEK_MINW")) : 640;
          if (e.full_w >= min_w && ch >= 1) {
            std::string path = std::string(dir) + "/f" + std::to_string(frame) + "_" + std::to_string(e.seq) + ".ppm";
            if (FILE *f = fopen(path.c_str(), "wb")) {
              const uint32_t k = e.full_w < 640 ? 1 : 4, tw = e.w / k, th = e.h / k;
              fprintf(f, "P6\n%u %u\n255\n", tw, th);
              for (uint32_t y = 0; y < th; y++)
                for (uint32_t x = 0; x < tw; x++) {
                  float o[4] = {0, 0, 0, 0};
                  peek_texel(e.fmt, base + (size_t)(y * k) * e.bpr + (size_t)(x * k) * bpp, o);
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
            // one-channel float data (depth, R32Float) also raw, for exact values: <w> x <h> floats, rows of bpr bytes
            if (e.fmt == MTLPixelFormatR32Float)
              if (FILE *f = fopen((std::string(dir) + "/f" + std::to_string(frame) + "_" + std::to_string(e.seq) + "_" +
                                   std::to_string(e.w) + "x" + std::to_string(e.h) + "_" + std::to_string(e.bpr) + ".f32").c_str(), "wb")) {
                fwrite(base, 1, (size_t)e.bpr * e.h, f);
                fclose(f);
              }
          }
          e.q->device->remove(e.buf);
        }
        if (log) fclose(log);
        BLOG("peek: frame %d logged %zu render passes to %s", frame, list.size(), logpath.c_str());
      }
    }).detach();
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

} // namespace d3d12mtl::backend
