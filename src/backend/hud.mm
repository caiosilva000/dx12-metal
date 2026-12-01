// Metal Performance HUD custom metrics (MTL_HUD_ENABLED=1, Steam tool's -dxm-hud).
// Displays D3D12 -> Metal 4 shader tasks, FEX translation time, CPU/GPU usage, draws/dispatches,
// MetalFX upscale mode/resolution, and MetalFX Frame Gen status.
#import <Foundation/Foundation.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include "backend.hpp"
#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <mutex>
#include <string>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace d3d12mtl::backend {

namespace {
std::atomic<uint64_t> g_hud_up{0};       // in_w | in_h << 16 | out_w << 32 | out_h << 48
std::atomic<uint32_t> g_hud_up_flags{0}; // bit 0: DXM-CleanSR-v3 active
std::atomic<double> g_hud_up_reuse_time{0};
std::atomic<double> g_hud_up_time{0};

// FEX's live statistics (FEX_PROFILESTATS=1, which the Steam tool sets with -dxm-hud): FEX keeps per
// thread counters in POSIX shared memory "fex-<pid>-stats" (FEXCore/Utils/SHMStats.h, the format
// FEXTop reads): a 64-byte header {Version, AppType, ThreadStatsSize, fex_version[48], Head, Size, Pad},
// then slots of ThreadStatsSize bytes {Next, TID, JIT time, signal time, SIGBUS, SMC, float fallback,
// ..., JIT count (version 2)}. We map it read-only and sum the live threads.
struct FexStats { uint64_t jit_cycles, sigbus, smc, jit_count; bool has_count; };
bool fex_read(FexStats *out) {
  static int fd = -2;
  static const uint8_t *base = nullptr;
  static size_t mapped = 0;
  if (fd == -2) {
    char name[64];
    snprintf(name, sizeof(name), "fex-%d-stats", (int)getpid());
    fd = shm_open(name, O_RDONLY, 0);
    BLOG("HUD: FEX statistics %s (%s)", fd >= 0 ? "found" : "not available (FEX_PROFILESTATS=1 turns them on)", name);
  }
  if (fd < 0) return false;
  struct stat st;
  if (fstat(fd, &st) || st.st_size < 64) return false;
  if ((size_t)st.st_size != mapped) {
    if (base) munmap((void *)base, mapped);
    base = (const uint8_t *)mmap(nullptr, (size_t)st.st_size, PROT_READ, MAP_SHARED, fd, 0);
    if (base == MAP_FAILED) { base = nullptr; mapped = 0; return false; }
    mapped = (size_t)st.st_size;
  }
  const uint8_t version = base[0];
  uint16_t slot;
  memcpy(&slot, base + 2, 2);
  static bool told;
  if (!told) {
    told = true;
    uint64_t raw[12] = {};
    if (mapped >= 64 + 96) memcpy(raw, base + 64, sizeof(raw));
    BLOG("HUD: FEX statistics version %u, %u-byte slots, \"%.48s\"; first slot %llx %llx %llx %llx %llx %llx %llx %llx %llx %llx %llx %llx",
         version, slot, (const char *)base + 4, (unsigned long long)raw[0], (unsigned long long)raw[1], (unsigned long long)raw[2],
         (unsigned long long)raw[3], (unsigned long long)raw[4], (unsigned long long)raw[5], (unsigned long long)raw[6],
         (unsigned long long)raw[7], (unsigned long long)raw[8], (unsigned long long)raw[9], (unsigned long long)raw[10],
         (unsigned long long)raw[11]);
  }
  if (version < 1 || slot < 48) return false;
  *out = {};
  out->has_count = version >= 2 && slot >= 80;
  for (size_t off = 64; off + slot <= mapped; off += slot) {
    const uint8_t *t = base + off;
    uint32_t tid;
    memcpy(&tid, t + 4, 4);
    if (!tid) continue;
    uint64_t v[10] = {};
    memcpy(v, t + 8, std::min<size_t>(sizeof(v), slot - 8));
    out->jit_cycles += v[0];
    out->sigbus += v[2];
    out->smc += v[3];
    if (out->has_count) out->jit_count += v[8];
  }
  return true;
}

uint64_t cycle_frequency() {
  uint64_t f = 0;
  __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(f));
  return f ? f : 24000000;
}

struct Hud {
  id service = nil;
  bool modern = false, tried = false;
  NSMutableArray<NSString *> *keys = nil;
  double last = 0;
  uint64_t calls = 0, calls_at_last = 0, gen_at_last = 0, pso_at_last = 0, msc_at_last = 0;
  FexStats fex_last = {};
  bool fex_have_last = false;
  double cpu_last = 0;
};
Hud &hud = *new Hud;
std::mutex &hud_lock = *new std::mutex;

bool hud_init() {
  if (hud.tried) return hud.service != nil;
  hud.tried = true;
  const char *e = getenv("MTL_HUD_ENABLED"), *l = getenv("D3D12MTL_HUD_LINES");
  if (!e || e[0] != '1' || (l && l[0] == '0')) return false;
  hud.modern = [NSProcessInfo processInfo].operatingSystemVersion.majorVersion >= 27;
  Class cls = objc_lookUpClass(hud.modern ? "MTLHUDService" : "_CADeveloperHUDProperties");
  if (!cls || ![cls respondsToSelector:@selector(instance)]) { BLOG("HUD lines: no HUD service class"); return false; }
  id svc = ((id (*)(id, SEL))objc_msgSend)((id)cls, @selector(instance));
  SEL add = hud.modern ? @selector(insertMetric:after:name:unit:nameColor:valueColor:visualType:options:) : @selector(addLabel:after:);
  if (!svc || ![svc respondsToSelector:add] || ![svc respondsToSelector:@selector(updateLabel:value:)]) {
    BLOG("HUD lines: the HUD service lacks the selectors we use");
    return false;
  }
  hud.service = svc;
  hud.keys = [NSMutableArray array];
  BLOG("HUD lines: on (%s)", hud.modern ? "MTLHUDService" : "_CADeveloperHUDProperties");
  return true;
}

struct HudLine {
  const char *key;    // stays the same while the line is shown
  std::string name;   // left
  std::string value;  // right
  uint32_t value_color = UINT32_MAX; // 0xAABBGGRR (the HUD's shader unpacks it with unpack_unorm4x8_to_float); ~0 = default
};
constexpr uint32_t kHudGreen = 0xFF59C734u, kHudRed = 0xFF3A45FFu, kHudOrange = 0xFF0A9FFFu;

// Shows `lines` in this order: from the first line that differs (by key), the old ones are removed
// and the rest inserted again. The HUD refuses an identifier it had before, so re-inserted lines get
// a fresh identifier (key + "#" + a counter).
void hud_set_lines(const std::vector<HudLine> &lines) {
  @autoreleasepool {
    static std::vector<std::string> &bases = *new std::vector<std::string>;
    static uint64_t generation = 0;
    size_t keep = 0;
    while (keep < bases.size() && keep < lines.size() && bases[keep] == lines[keep].key) keep++;
    while (hud.keys.count > keep) {
      if ([hud.service respondsToSelector:@selector(remove:)])
        ((void (*)(id, SEL, id))objc_msgSend)(hud.service, @selector(remove:), hud.keys.lastObject);
      [hud.keys removeLastObject];
      bases.pop_back();
    }
    for (size_t i = hud.keys.count; i < lines.size(); i++) {
      // The first line goes after the HUD's own "Frame Interval" line (the lines still get Apple's
      // "Custom Metrics" title). D3D12MTL_HUD_AFTER changes the anchor.
      static NSString *anchor = getenv("D3D12MTL_HUD_AFTER") ? [NSString stringWithUTF8String:getenv("D3D12MTL_HUD_AFTER")]
                                                             : @"com.apple.hud-stat.present-interval";
      NSString *prev = i ? hud.keys[i - 1] : anchor;
      NSString *key = [NSString stringWithFormat:@"%s#%llu", lines[i].key, (unsigned long long)generation++];
      NSString *name = [NSString stringWithUTF8String:lines[i].name.c_str()];
      BOOL ok;
      if (hud.modern)
        ok = ((BOOL (*)(id, SEL, id, id, id, id, uint32_t, uint32_t, uint32_t, uint64_t))objc_msgSend)(
            hud.service, @selector(insertMetric:after:name:unit:nameColor:valueColor:visualType:options:), key, prev, name, @"",
            UINT32_MAX, lines[i].value_color, 1u, 0ull);
      else
        ok = ((BOOL (*)(id, SEL, id, id))objc_msgSend)(hud.service, @selector(addLabel:after:), key, prev);
      static int logged;
      if (logged++ < 24 || !ok) BLOG("HUD lines: \"%s\" added: %s", lines[i].name.c_str(), ok ? "yes" : "no");
      [hud.keys addObject:key];
      bases.push_back(lines[i].key);
    }
    const bool colors = hud.modern && [hud.service respondsToSelector:@selector(updateMetricColor:nameColor:valueColor:)];
    const bool names = hud.modern && [hud.service respondsToSelector:@selector(updateMetricName:name:)];
    const bool label_metric = hud.modern && [hud.service respondsToSelector:@selector(updateLabelMetric:label:)];
    for (size_t i = 0; i < lines.size(); i++) {
      // The older HUD has no name column: name and value in one label.
      NSString *v = [NSString stringWithUTF8String:(hud.modern ? lines[i].value : lines[i].name + "  " + lines[i].value).c_str()];
      if (label_metric)
        ((void (*)(id, SEL, id, id))objc_msgSend)(hud.service, @selector(updateLabelMetric:label:), hud.keys[i], v);
      else
        ((void (*)(id, SEL, id, id))objc_msgSend)(hud.service, @selector(updateLabel:value:), hud.keys[i], v);
      if (colors)
        ((void (*)(id, SEL, id, uint32_t, uint32_t))objc_msgSend)(hud.service, @selector(updateMetricColor:nameColor:valueColor:), hud.keys[i],
                                                                  UINT32_MAX, lines[i].value_color);
      if (names) // names can change (the upscale mode)
        ((void (*)(id, SEL, id, id))objc_msgSend)(hud.service, @selector(updateMetricName:name:), hud.keys[i],
                                                  [NSString stringWithUTF8String:lines[i].name.c_str()]);
    }
  }
}

} // namespace

// Once per present: refreshes the lines twice a second.
void hud_tick(uint32_t width, uint32_t height, uint64_t fg_generated, bool fg_paused) {
  std::lock_guard<std::mutex> g(hud_lock);
  if (!hud_init()) return;
  hud.calls++; // real frames: one present call each
  const double now = CACurrentMediaTime();
  if (hud.last == 0) { hud.last = now; hud.calls_at_last = hud.calls; hud.gen_at_last = fg_generated; return; }
  if (now - hud.last < 0.5) return;
  const double dt = now - hud.last;
  const uint64_t gen = fg_generated;
  const double real_fps = (hud.calls - hud.calls_at_last) / dt, gen_fps = gen >= hud.gen_at_last ? (gen - hud.gen_at_last) / dt : 0;
  hud.calls_at_last = hud.calls;
  hud.gen_at_last = gen;
  hud.last = now;
  const bool fg_active = gen_fps > 0.5 && !fg_paused;
  char b[96];
  std::vector<HudLine> lines;
  // Shader tasks: pipelines waiting for or in background compilation (hitches in new places).
  const uint32_t compiling = pso_in_flight();
  snprintf(b, sizeof(b), "%u shader task%s", compiling, compiling == 1 ? "" : "s");
  lines.push_back({"io.github.dx12-metal.api", "D3D12 -> Metal 4", b, compiling ? kHudOrange : UINT32_MAX});
  // FEX: time spent translating x86 code to ARM, per second.
  FexStats fx;
  if (fex_read(&fx)) {
    if (hud.fex_have_last) {
      const double jit_ms = fx.jit_cycles >= hud.fex_last.jit_cycles
                                ? (fx.jit_cycles - hud.fex_last.jit_cycles) * 1000.0 / (double)cycle_frequency() / dt : 0;
      snprintf(b, sizeof(b), "%.0f ms/s", jit_ms);
      lines.push_back({"io.github.dx12-metal.fex", "FEX", b, jit_ms > 50 ? kHudOrange : UINT32_MAX});
    } else
      lines.push_back({"io.github.dx12-metal.fex", "FEX", "-"});
    hud.fex_last = fx;
    hud.fex_have_last = true;
  }
  // The process's CPU use: all its threads, in % of all cores.
  struct rusage ru;
  if (!getrusage(RUSAGE_SELF, &ru)) {
    const double cpu_s = ru.ru_utime.tv_sec + ru.ru_utime.tv_usec / 1e6 + ru.ru_stime.tv_sec + ru.ru_stime.tv_usec / 1e6;
    if (hud.cpu_last > 0) {
      static const unsigned cores = std::max(1u, (unsigned)[NSProcessInfo processInfo].activeProcessorCount);
      const double pct = (cpu_s - hud.cpu_last) / dt / cores * 100.0;
      snprintf(b, sizeof(b), "%.0f%%", std::max(0.0, pct));
      lines.push_back({"io.github.dx12-metal.cpu", "CPU usage", b, pct > 90 ? kHudOrange : UINT32_MAX});
    } else
      lines.push_back({"io.github.dx12-metal.cpu", "CPU usage", "-"});
    hud.cpu_last = cpu_s;
  }
  // GPU work per real frame and the GPU's busy share.
  uint64_t draws, dispatches, encoders, gpu_us;
  hud_gpu_stats(&draws, &dispatches, &encoders, &gpu_us);
  const double frames = std::max(1.0, real_fps * dt);
  const double busy = gpu_us / 1e6 / dt;
  snprintf(b, sizeof(b), "%.0f passes  %.0f%%", encoders / frames, std::min(100.0, busy * 100));
  lines.push_back({"io.github.dx12-metal.gpu", "GPU usage", b, busy > 0.95 ? kHudOrange : UINT32_MAX});
  snprintf(b, sizeof(b), "%.0f draws", draws / frames);
  lines.push_back({"io.github.dx12-metal.work", "Per frame", b});
  snprintf(b, sizeof(b), "%.0f dispatches", dispatches / frames);
  lines.push_back({"io.github.dx12-metal.work2", "", b});
  const uint64_t up = g_hud_up.load();
  const uint32_t up_flags = g_hud_up_flags.load();
  const bool upscaling = up && now - g_hud_up_time.load() < 1.0;
  const bool cnn_on = (up_flags & 1u) != 0;
  const bool cnn_reuse = cnn_on && (now - g_hud_up_reuse_time.load() < 0.25);
  const char *sr_name = (!upscaling || cnn_on) ? "DXM-CleanSR v3" : "MetalFX Upscale";
  const char *sr_val = !upscaling ? "Off (Native)" : cnn_on ? (cnn_reuse ? "Active (2F Reuse)" : "Active (Full)") : "Temporal";
  lines.push_back({"io.github.dx12-metal.mfx", sr_name, sr_val, upscaling ? kHudGreen : UINT32_MAX});
  // The upscale mode, named by the render scale as DLSS/FSR presets go, and input -> output size.
  const unsigned in_w = upscaling ? (unsigned)(up & 0xffff) : width, in_h = upscaling ? (unsigned)((up >> 16) & 0xffff) : height;
  const unsigned out_w = upscaling ? (unsigned)((up >> 32) & 0xffff) : width, out_h = upscaling ? (unsigned)((up >> 48) & 0xffff) : height;
  const double scale = out_w ? (double)in_w / out_w : 1.0;
  const char *mode = !upscaling ? "Native" : scale >= 0.99 ? "Native AA" : scale >= 0.72 ? "Ultra Quality" : scale >= 0.62 ? "Quality"
                   : scale >= 0.54 ? "Balanced" : scale >= 0.42 ? "Performance" : "Ultra Performance";
  if (upscaling)
    snprintf(b, sizeof(b), "%ux%u -> %ux%u", in_w, in_h, out_w, out_h);
  else
    snprintf(b, sizeof(b), "%ux%u", in_w, in_h);
  lines.push_back({"io.github.dx12-metal.res", mode, b});
  const int fg_mode = fg_effective_mode();
  const char *fg_label = fg_mode >= 3 ? "ANR 3x Frame Gen"
                       : fg_mode >= 1 ? "ANR 2x Frame Gen"
                                      : "ANR Frame Gen";
  lines.push_back({"io.github.dx12-metal.fg", fg_label, fg_mode < 1 ? "Off (1x)" : fg_active ? "Active" : fg_paused ? "Paused" : "Inactive",
                   fg_active ? kHudGreen : kHudRed});
  if (fg_active) {
    snprintf(b, sizeof(b), "%.0f -> %.0f fps", real_fps, real_fps + gen_fps);
    lines.push_back({"io.github.dx12-metal.fgfps", "Base -> Output", b});
  }
  hud_set_lines(lines);
  static int n;
  if (n++ % 20 == 0) { // the values in the log every 10 s
    std::string all;
    for (auto &l : lines) all += l.name + " = " + l.value + "; ";
    BLOG("HUD: %s", all.c_str());
  }
}

void hud_note_upscale(uint32_t in_w, uint32_t in_h, uint32_t out_w, uint32_t out_h, bool cnn_active, bool cnn_reuse) {
  const double now = CACurrentMediaTime();
  g_hud_up.store((uint64_t)(in_w & 0xffff) | (uint64_t)(in_h & 0xffff) << 16 | (uint64_t)(out_w & 0xffff) << 32 | (uint64_t)(out_h & 0xffff) << 48);
  g_hud_up_flags.store(cnn_active ? 1u : 0u);
  if (cnn_reuse) g_hud_up_reuse_time.store(now);
  g_hud_up_time.store(now);
}

} // namespace d3d12mtl::backend
