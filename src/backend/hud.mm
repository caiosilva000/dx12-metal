// Metal Performance HUD custom metrics (MTL_HUD_ENABLED=1, Steam tool's -dxm-hud).
// Displays D3D12 -> Metal 4 shader tasks, FEX translation time, CPU/GPU usage + live MHz & Watts,
// draws/dispatches, DXM-SR upscale mode/resolution, and DXM-FG / ANR 2x/3x Frame Gen status.
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include "backend.hpp"
#include "present_internal.hpp"
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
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

// Unprivileged Apple Silicon CPU/GPU clock (MHz) & power (Watts) telemetry:
//  - DVFS frequency tables from IOKit `AppleARMIODevice` -> `pmgr` (`voltage-states1/5-sram`, `voltage-states9`)
//  - Live P-core / E-core / GPU state residency + GPU Energy (nJ) from `/usr/lib/libIOReport.dylib`
//  - Live CPU package power (W) from `IOReport` `CPU Energy` when exposed, falling back to `AppleSMC` (`PCPC`/`PHPC`)
struct SMCKeyData_vers_t { char major; char minor; char build; char reserved[1]; uint16_t release; };
struct SMCKeyData_pLimitData_t { uint16_t version; uint16_t length; uint32_t cpuPLimit; uint32_t gpuPLimit; uint32_t memPLimit; };
struct SMCKeyData_keyInfo_t { uint32_t dataSize; uint32_t dataType; uint8_t dataAttributes; };
struct SMCKeyData_t {
  uint32_t key;
  SMCKeyData_vers_t vers;
  SMCKeyData_pLimitData_t pLimitData;
  SMCKeyData_keyInfo_t keyInfo;
  uint8_t result;
  uint8_t status;
  uint8_t data8;
  uint32_t data32;
  uint8_t bytes[32];
};

static uint32_t smc_fourcc(const char *s) {
  return ((uint32_t)(uint8_t)s[0] << 24) | ((uint32_t)(uint8_t)s[1] << 16) | ((uint32_t)(uint8_t)s[2] << 8) | (uint8_t)s[3];
}

static bool smc_read_float(io_connect_t conn, uint32_t key, uint32_t size, float *out) {
  if (!conn || size != 4) return false;
  SMCKeyData_t in = {}, res = {};
  in.key = key;
  in.keyInfo.dataSize = 4;
  in.data8 = 5; // kSMCReadKey
  size_t out_sz = sizeof(res);
  if (IOConnectCallStructMethod(conn, 2, &in, sizeof(in), &res, &out_sz) != KERN_SUCCESS || res.result != 0)
    return false;
  memcpy(out, res.bytes, 4);
  return std::isfinite(*out) && *out >= 0.0f && *out < 250.0f;
}

static uint32_t smc_probe_float_key(io_connect_t conn, const char *const *candidates) {
  if (!conn) return 0;
  for (int i = 0; candidates[i]; i++) {
    uint32_t k = smc_fourcc(candidates[i]);
    SMCKeyData_t in = {}, res = {};
    in.key = k;
    in.data8 = 9; // kSMCReadKeyInfo
    size_t out_sz = sizeof(res);
    if (IOConnectCallStructMethod(conn, 2, &in, sizeof(in), &res, &out_sz) == KERN_SUCCESS && res.result == 0 &&
        res.keyInfo.dataSize == 4 && res.keyInfo.dataType == smc_fourcc("flt ")) {
      float val = 0;
      if (smc_read_float(conn, k, 4, &val)) return k;
    }
  }
  return 0;
}

struct PowerTelemetry {
  bool inited = false;
  bool available = false;
  std::vector<double> ecpu_mhz, pcpu_mhz, gpu_mhz;

  using FnCopyChannels = CFDictionaryRef (*)(CFStringRef, CFStringRef, uint64_t, uint64_t, uint64_t);
  using FnMergeChannels = void (*)(CFDictionaryRef, CFDictionaryRef, CFTypeRef);
  using FnCreateSub = void *(*)(void *, CFMutableDictionaryRef, CFMutableDictionaryRef *, uint64_t, CFTypeRef);
  using FnCreateSamples = CFDictionaryRef (*)(void *, CFMutableDictionaryRef, CFTypeRef);
  using FnCreateDelta = CFDictionaryRef (*)(CFDictionaryRef, CFDictionaryRef, CFTypeRef);
  using FnGetStr = CFStringRef (*)(CFDictionaryRef);
  using FnSimpleGetInt = int64_t (*)(CFDictionaryRef, int32_t);
  using FnStateGetCount = int32_t (*)(CFDictionaryRef);
  using FnStateGetName = CFStringRef (*)(CFDictionaryRef, int32_t);
  using FnStateGetRes = uint64_t (*)(CFDictionaryRef, int32_t);

  FnCreateSamples create_samples = nullptr;
  FnCreateDelta create_delta = nullptr;
  FnGetStr get_group = nullptr, get_name = nullptr, get_unit = nullptr;
  FnSimpleGetInt get_int = nullptr;
  FnStateGetCount st_count = nullptr;
  FnStateGetName st_name = nullptr;
  FnStateGetRes st_res = nullptr;

  void *sub = nullptr;
  CFMutableDictionaryRef subbed = nullptr;
  CFDictionaryRef prev_sample = nullptr;

  io_connect_t smc_conn = 0;
  uint32_t smc_cpu_key = 0;
  uint32_t smc_gpu_key = 0;
};
PowerTelemetry &g_pwr = *new PowerTelemetry;

static std::vector<double> parse_pmgr_states(io_registry_entry_t entry, NSString *prop) {
  std::vector<double> out;
  NSData *d = CFBridgingRelease(IORegistryEntryCreateCFProperty(entry, (__bridge CFStringRef)prop, kCFAllocatorDefault, 0));
  if (!d || d.length < 8) return out;
  const uint32_t *p = (const uint32_t *)d.bytes;
  const size_t words = d.length / 4;
  for (size_t i = 0; i + 1 < words; i += 2) {
    uint32_t raw = p[i];
    double mhz = raw >= 10000000u ? (raw / 1000000.0) : raw >= 10000u ? (raw / 1000.0) : (double)raw;
    out.push_back(mhz);
  }
  return out;
}

static bool power_init() {
  if (g_pwr.inited) return g_pwr.available;
  g_pwr.inited = true;

  io_iterator_t it = 0;
  if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleARMIODevice"), &it) == KERN_SUCCESS) {
    io_registry_entry_t e;
    while ((e = IOIteratorNext(it))) {
      io_name_t nm = {};
      if (IORegistryEntryGetName(e, nm) == KERN_SUCCESS && strcmp(nm, "pmgr") == 0) {
        g_pwr.ecpu_mhz = parse_pmgr_states(e, @"voltage-states1-sram");
        g_pwr.pcpu_mhz = parse_pmgr_states(e, @"voltage-states5-sram");
        g_pwr.gpu_mhz = parse_pmgr_states(e, @"voltage-states9");
      }
      IOObjectRelease(e);
    }
    IOObjectRelease(it);
  }

  io_service_t smc_svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
  if (smc_svc) {
    if (IOServiceOpen(smc_svc, mach_task_self(), 0, &g_pwr.smc_conn) == KERN_SUCCESS) {
      static const char *const kCpuKeys[] = {"PCPC", "PHPC", "PCPT", "PSVC", nullptr};
      static const char *const kGpuKeys[] = {"PG0C", "PG0R", "PCPG", nullptr};
      g_pwr.smc_cpu_key = smc_probe_float_key(g_pwr.smc_conn, kCpuKeys);
      g_pwr.smc_gpu_key = smc_probe_float_key(g_pwr.smc_conn, kGpuKeys);
    }
    IOObjectRelease(smc_svc);
  }

  void *lib = dlopen("/usr/lib/libIOReport.dylib", RTLD_LAZY);
  if (!lib) return false;
  auto copy_ch = (PowerTelemetry::FnCopyChannels)dlsym(lib, "IOReportCopyChannelsInGroup");
  auto merge_ch = (PowerTelemetry::FnMergeChannels)dlsym(lib, "IOReportMergeChannels");
  auto create_sub = (PowerTelemetry::FnCreateSub)dlsym(lib, "IOReportCreateSubscription");
  g_pwr.create_samples = (PowerTelemetry::FnCreateSamples)dlsym(lib, "IOReportCreateSamples");
  g_pwr.create_delta = (PowerTelemetry::FnCreateDelta)dlsym(lib, "IOReportCreateSamplesDelta");
  g_pwr.get_group = (PowerTelemetry::FnGetStr)dlsym(lib, "IOReportChannelGetGroup");
  g_pwr.get_name = (PowerTelemetry::FnGetStr)dlsym(lib, "IOReportChannelGetChannelName");
  g_pwr.get_unit = (PowerTelemetry::FnGetStr)dlsym(lib, "IOReportChannelGetUnitLabel");
  g_pwr.get_int = (PowerTelemetry::FnSimpleGetInt)dlsym(lib, "IOReportSimpleGetIntegerValue");
  g_pwr.st_count = (PowerTelemetry::FnStateGetCount)dlsym(lib, "IOReportStateGetCount");
  g_pwr.st_name = (PowerTelemetry::FnStateGetName)dlsym(lib, "IOReportStateGetNameForIndex");
  g_pwr.st_res = (PowerTelemetry::FnStateGetRes)dlsym(lib, "IOReportStateGetResidency");
  if (!copy_ch || !merge_ch || !create_sub || !g_pwr.create_samples || !g_pwr.create_delta ||
      !g_pwr.get_group || !g_pwr.get_name || !g_pwr.get_unit || !g_pwr.get_int ||
      !g_pwr.st_count || !g_pwr.st_name || !g_pwr.st_res)
    return false;

  CFDictionaryRef en_ch = copy_ch((__bridge CFStringRef)@"Energy Model", nullptr, 0, 0, 0);
  if (!en_ch) return false;
  CFMutableDictionaryRef merged = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, en_ch);
  CFRelease(en_ch);
  if (CFDictionaryRef c_ch = copy_ch((__bridge CFStringRef)@"CPU Stats", (__bridge CFStringRef)@"CPU Complex Performance States", 0, 0, 0)) {
    merge_ch(merged, c_ch, nullptr);
    CFRelease(c_ch);
  }
  if (CFDictionaryRef g_ch = copy_ch((__bridge CFStringRef)@"GPU Stats", (__bridge CFStringRef)@"GPU Performance States", 0, 0, 0)) {
    merge_ch(merged, g_ch, nullptr);
    CFRelease(g_ch);
  }
  g_pwr.sub = create_sub(nullptr, merged, &g_pwr.subbed, 0, nullptr);
  CFRelease(merged);
  if (!g_pwr.sub || !g_pwr.subbed) return false;
  g_pwr.prev_sample = g_pwr.create_samples(g_pwr.sub, g_pwr.subbed, nullptr);
  g_pwr.available = (g_pwr.prev_sample != nullptr);
  BLOG("HUD telemetry: IOReport=%s (P-CPU states=%zu, GPU states=%zu, SMC CPU key=%#x)",
       g_pwr.available ? "on" : "off", g_pwr.pcpu_mhz.size(), g_pwr.gpu_mhz.size(), g_pwr.smc_cpu_key);
  return g_pwr.available;
}

static bool power_sample(double dt, double *cpu_mhz_out, double *cpu_w_out, double *gpu_mhz_out, double *gpu_w_out) {
  if (!power_init() || dt <= 0.05) return false;
  CFDictionaryRef cur = g_pwr.create_samples(g_pwr.sub, g_pwr.subbed, nullptr);
  if (!cur) return false;
  CFDictionaryRef delta = g_pwr.create_delta(g_pwr.prev_sample, cur, nullptr);
  CFRelease(g_pwr.prev_sample);
  g_pwr.prev_sample = cur;
  if (!delta) return false;

  double cpu_j = 0.0, gpu_j = 0.0;
  double p_mhz_sum = 0.0, p_res_sum = 0.0;
  double e_mhz_sum = 0.0, e_res_sum = 0.0;
  double g_mhz_sum = 0.0, g_res_sum = 0.0;

  NSArray *arr = [(__bridge NSDictionary *)delta objectForKey:@"IOReportChannels"];
  for (id item in arr) {
    CFDictionaryRef d = (__bridge CFDictionaryRef)item;
    NSString *grp = (__bridge NSString *)g_pwr.get_group(d);
    NSString *nm = (__bridge NSString *)g_pwr.get_name(d);
    if (!grp || !nm) continue;

    if ([grp isEqualToString:@"Energy Model"]) {
      const bool is_cpu = [nm isEqualToString:@"CPU Energy"];
      const bool is_gpu = [nm isEqualToString:@"GPU Energy"];
      if (is_cpu || is_gpu) {
        NSString *un = (__bridge NSString *)g_pwr.get_unit(d);
        double scale = 1e-3;
        if (un) {
          if ([un isEqualToString:@"nJ"]) scale = 1e-9;
          else if ([un isEqualToString:@"uJ"] || [un isEqualToString:@"µJ"]) scale = 1e-6;
          else if ([un isEqualToString:@"mJ"]) scale = 1e-3;
          else if ([un isEqualToString:@"J"]) scale = 1.0;
        }
        int64_t raw = g_pwr.get_int(d, 0);
        if (raw > 0) {
          if (is_cpu) cpu_j += (double)raw * scale;
          else gpu_j += (double)raw * scale;
        }
      }
    } else if ([grp isEqualToString:@"CPU Stats"]) {
      const bool is_p = [nm hasPrefix:@"PCPU"] && ![nm hasPrefix:@"PCPM"];
      const bool is_e = [nm isEqualToString:@"ECPU"];
      const auto &tbl = is_p ? g_pwr.pcpu_mhz : g_pwr.ecpu_mhz;
      if ((is_p || is_e) && !tbl.empty()) {
        int cnt = g_pwr.st_count(d);
        size_t act_ord = 0;
        for (int i = 0; i < cnt; i++) {
          NSString *sn = (__bridge NSString *)g_pwr.st_name(d, i);
          const char *cs = sn ? sn.UTF8String : "";
          if (!cs[0] || strcmp(cs, "IDLE") == 0 || strcmp(cs, "OFF") == 0 || strcmp(cs, "DOWN") == 0) continue;
          size_t idx = act_ord++;
          if (cs[0] == 'V' && cs[1] >= '0' && cs[1] <= '9') idx = (size_t)atoi(cs + 1);
          idx = std::min(idx, tbl.size() - 1);
          uint64_t r = g_pwr.st_res(d, i);
          if (r > 0) {
            if (is_p) { p_mhz_sum += tbl[idx] * (double)r; p_res_sum += (double)r; }
            else { e_mhz_sum += tbl[idx] * (double)r; e_res_sum += (double)r; }
          }
        }
      }
    } else if ([grp isEqualToString:@"GPU Stats"] && [nm isEqualToString:@"GPUPH"] && !g_pwr.gpu_mhz.empty()) {
      int cnt = g_pwr.st_count(d);
      size_t act_ord = 1;
      for (int i = 0; i < cnt; i++) {
        NSString *sn = (__bridge NSString *)g_pwr.st_name(d, i);
        const char *cs = sn ? sn.UTF8String : "";
        if (!cs[0] || strcmp(cs, "OFF") == 0 || strcmp(cs, "IDLE") == 0 || strcmp(cs, "DOWN") == 0) continue;
        size_t idx = act_ord++;
        if (cs[0] == 'P' && cs[1] >= '0' && cs[1] <= '9') idx = (size_t)atoi(cs + 1);
        idx = std::min(idx, g_pwr.gpu_mhz.size() - 1);
        uint64_t r = g_pwr.st_res(d, i);
        if (r > 0 && g_pwr.gpu_mhz[idx] > 0.0) {
          g_mhz_sum += g_pwr.gpu_mhz[idx] * (double)r;
          g_res_sum += (double)r;
        }
      }
    }
  }
  CFRelease(delta);

  float smc_w = 0.0f;
  double cpu_w = cpu_j / dt;
  if (cpu_w < 0.01 && g_pwr.smc_cpu_key && smc_read_float(g_pwr.smc_conn, g_pwr.smc_cpu_key, 4, &smc_w))
    cpu_w = smc_w;
  double gpu_w = gpu_j / dt;
  if (gpu_w < 0.001 && g_pwr.smc_gpu_key && smc_read_float(g_pwr.smc_conn, g_pwr.smc_gpu_key, 4, &smc_w))
    gpu_w = smc_w;

  *cpu_mhz_out = p_res_sum > 0.0 ? (p_mhz_sum / p_res_sum) : (e_res_sum > 0.0 ? (e_mhz_sum / e_res_sum) : 0.0);
  *cpu_w_out = cpu_w;
  *gpu_mhz_out = g_res_sum > 0.0 ? (g_mhz_sum / g_res_sum) : 0.0;
  *gpu_w_out = gpu_w;
  return true;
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
  // P11: rolling 120-frame window for live 1% low FPS telemetry.
  static double frame_prev_t = 0.0;
  static double dt_ring[120] = {};
  static unsigned dt_pos = 0, dt_cnt = 0;
  if (frame_prev_t > 0.0) {
    const double fdt = now - frame_prev_t;
    if (fdt >= 0.001 && fdt <= 1.0) {
      dt_ring[dt_pos] = fdt;
      dt_pos = (dt_pos + 1u) % 120u;
      if (dt_cnt < 120u) dt_cnt++;
    }
  }
  frame_prev_t = now;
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
  if (compiling >= 10000)
    snprintf(b, sizeof(b), "%u tasks", compiling);
  else
    snprintf(b, sizeof(b), "%u shader task%s", compiling, compiling == 1 ? "" : "s");
  lines.push_back({"io.github.tessera-macos.api", "D3D12 -> Metal 4", b, compiling ? kHudOrange : UINT32_MAX});
  // FEX: time spent translating x86 code to ARM, per second.
  FexStats fx;
  if (fex_read(&fx)) {
    if (hud.fex_have_last) {
      const double jit_ms = fx.jit_cycles >= hud.fex_last.jit_cycles
                                ? (fx.jit_cycles - hud.fex_last.jit_cycles) * 1000.0 / (double)cycle_frequency() / dt : 0;
      snprintf(b, sizeof(b), "%.0f ms/s", jit_ms);
      lines.push_back({"io.github.tessera-macos.fex", "FEX", b, jit_ms > 50 ? kHudOrange : UINT32_MAX});
    } else
      lines.push_back({"io.github.tessera-macos.fex", "FEX", "-"});
    hud.fex_last = fx;
    hud.fex_have_last = true;
  }
  // CPU/GPU clock and power lines: off by default since 2026-12-02 (the user's choice); D3D12MTL_HUD_POWER=1 shows them.
  static const bool show_pwr = getenv("D3D12MTL_HUD_POWER") && getenv("D3D12MTL_HUD_POWER")[0] == '1';
  double cpu_mhz = 0, cpu_w = 0, gpu_mhz = 0, gpu_w = 0;
  const bool have_pwr = show_pwr && power_sample(dt, &cpu_mhz, &cpu_w, &gpu_mhz, &gpu_w);

  // The process's CPU use: all its threads, in % of all cores.
  struct rusage ru;
  if (!getrusage(RUSAGE_SELF, &ru)) {
    const double cpu_s = ru.ru_utime.tv_sec + ru.ru_utime.tv_usec / 1e6 + ru.ru_stime.tv_sec + ru.ru_stime.tv_usec / 1e6;
    if (hud.cpu_last > 0) {
      static const unsigned cores = std::max(1u, (unsigned)[NSProcessInfo processInfo].activeProcessorCount);
      const double pct = (cpu_s - hud.cpu_last) / dt / cores * 100.0;
      snprintf(b, sizeof(b), "%.0f%%", std::max(0.0, pct));
      lines.push_back({"io.github.tessera-macos.cpu", "CPU usage", b, pct > 90 ? kHudOrange : UINT32_MAX});
    } else
      lines.push_back({"io.github.tessera-macos.cpu", "CPU usage", "-"});
    hud.cpu_last = cpu_s;
  }
  if (have_pwr && (cpu_mhz > 0.0 || cpu_w > 0.0)) {
    snprintf(b, sizeof(b), "%.0f MHz  %.1f W", cpu_mhz, cpu_w);
    lines.push_back({"io.github.tessera-macos.cpupwr", "CPU clock / power", b});
  }
  // GPU work per real frame and the GPU's busy share.
  uint64_t draws, dispatches, encoders, gpu_us;
  hud_gpu_stats(&draws, &dispatches, &encoders, &gpu_us);
  const double frames = std::max(1.0, real_fps * dt);
  const double busy = gpu_us / 1e6 / dt;
  snprintf(b, sizeof(b), "%.0f passes  %.0f%%", encoders / frames, std::min(100.0, busy * 100));
  lines.push_back({"io.github.tessera-macos.gpu", "GPU usage", b, busy > 0.95 ? kHudOrange : UINT32_MAX});
  if (have_pwr && (gpu_mhz > 0.0 || gpu_w > 0.0)) {
    snprintf(b, sizeof(b), "%.0f MHz  %.1f W", gpu_mhz, gpu_w);
    lines.push_back({"io.github.tessera-macos.gpupwr", "GPU clock / power", b});
  }
  snprintf(b, sizeof(b), "%.0f draws", draws / frames);
  lines.push_back({"io.github.tessera-macos.work", "Per frame", b});
  snprintf(b, sizeof(b), "%.0f dispatches", dispatches / frames);
  lines.push_back({"io.github.tessera-macos.work2", "", b});
  const uint64_t up = g_hud_up.load();
  const uint32_t up_flags = g_hud_up_flags.load();
  const bool upscaling = up && now - g_hud_up_time.load() < 1.0;
  const bool cnn_on = (up_flags & 1u) != 0;
  const char *sr_name = (!upscaling || cnn_on) ? "DXM-SR" : "MetalFX Upscale";
  const char *sr_val = !upscaling ? "Off" : cnn_on ? "Active" : "Temporal";
  lines.push_back({"io.github.tessera-macos.mfx", sr_name, sr_val, upscaling ? kHudGreen : UINT32_MAX});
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
  lines.push_back({"io.github.tessera-macos.res", mode, b});
  const int fg_mode = fg_effective_mode();
  char fg_label_buf[48];
  snprintf(fg_label_buf, sizeof(fg_label_buf), "%s %dx Frame Gen", fg_engine_label(), fg_mode >= 3 ? 3 : 2);
  lines.push_back({"io.github.tessera-macos.fg", fg_label_buf, fg_active ? "Active" : fg_paused ? "Paused" : "Inactive",
                   fg_active ? kHudGreen : kHudRed});
  if (fg_active) {
    snprintf(b, sizeof(b), "%.0f -> %.0f fps", real_fps, real_fps + gen_fps);
    lines.push_back({"io.github.tessera-macos.fgfps", "Base -> Output", b});
  }
  // P11: 1% low FPS + macOS thermal / battery / charger guard status.
  if (dt_cnt >= 16u) {
    double tmp[120];
    memcpy(tmp, dt_ring, dt_cnt * sizeof(double));
    const unsigned idx99 = std::min(dt_cnt - 1u, (unsigned)std::floor(dt_cnt * 0.99));
    std::nth_element(tmp, tmp + idx99, tmp + dt_cnt);
    const double p99_ms = tmp[idx99] * 1000.0;
    const double low1_fps = tmp[idx99] > 1e-6 ? (1.0 / tmp[idx99]) : 0.0;
    snprintf(b, sizeof(b), "%.0f fps (%.1f ms)", low1_fps, p99_ms);
    lines.push_back({"io.github.tessera-macos.low1", "1% Low", b, low1_fps < 30.0 ? kHudOrange : UINT32_MAX});
  }
  {
    const PowerThermalSnapshot pt = pacing_power_thermal_snapshot();
    static const char *const kTherm[] = {"Nominal", "Fair", "Serious", "Critical"};
    const char *tn = kTherm[std::clamp(pt.thermal_state, 0, 3)];
    uint32_t tcol = pt.thermal_state >= 3 || pt.charger_draining ? kHudRed
                  : pt.thermal_state == 2 ? kHudOrange : UINT32_MAX;
    if (pt.charger_draining) {
      snprintf(b, sizeof(b), "%s  Drain %dW (%d%%)", tn, pt.adapter_watts, pt.battery_pct);
    } else if (pt.battery_pct >= 0) {
      snprintf(b, sizeof(b), "%s  %s %d%%", tn, pt.on_battery ? "Bat" : "AC", pt.battery_pct);
    } else {
      snprintf(b, sizeof(b), "%s  AC", tn);
    }
    lines.push_back({"io.github.tessera-macos.thermal", "Thermal / Power", b, tcol});
  }
  hud_set_lines(lines);
  static int n;
  if (n++ % 20 == 0) { // the values in the log every 10 s
    std::string all;
    for (auto &l : lines) all += l.name + " = " + l.value + "; ";
    BLOG("HUD: %s", all.c_str());
  }
}

void hud_note_upscale(uint32_t in_w, uint32_t in_h, uint32_t out_w, uint32_t out_h, bool cnn_active) {
  const double now = CACurrentMediaTime();
  g_hud_up.store((uint64_t)(in_w & 0xffff) | (uint64_t)(in_h & 0xffff) << 16 | (uint64_t)(out_w & 0xffff) << 32 | (uint64_t)(out_h & 0xffff) << 48);
  g_hud_up_flags.store(cnn_active ? 1u : 0u);
  g_hud_up_time.store(now);
}

} // namespace d3d12mtl::backend
