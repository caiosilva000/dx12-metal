// d3d12mtl — DXIL rewriting: 64-bit typed-UAV atomics emulated with 32-bit ones (Apple7 / M1).
// SPDX-License-Identifier: LGPL-2.1-or-later
//
// Unreal's Nanite rasterizers write their visibility buffer with InterlockedMax on a
// RWTexture2D<uint64> (R32G32_UINT): depth in the high word, cluster/triangle ids in the low word.
// M1 GPUs have no 64-bit atomics, so Metal refuses those pipelines. With
// D3D12MTL_ATOMIC64_EMU=1 each such atomic (UMax, result unused: every case in UE 5.4) becomes
// three 32-bit atomics on the same memory seen as a raw buffer:
//   old_hi = atomicUMax(hi, new_hi)
//   atomicAnd(lo, new_hi > old_hi ? 0 : ~0)          // a nearer surface won: forget the old ids
//   atomicUMax(lo, new_hi >= old_hi ? new_lo : 0)    // ties keep the larger id, like the 64-bit max
// No loops, so no GPU hang. A loser that raced past a later winner can leave its ids in one
// pixel for one frame.
// The texture lives in a buffer (backend texture_create: linear, bytesPerRow 32768) and its UAV
// descriptor carries that buffer's address and size next to the texture view: shaders that were
// not rewritten see the texture, rewritten ones a raw buffer, through the same descriptor.
//
// The rewrite goes through DXC's own disassembler and assembler (libdxcompiler.dylib next to
// d3d12.so): container -> LLVM IR text -> edited text -> container.
#include <algorithm>
#include <strings.h>
#include <dlfcn.h>
#include <cstdio>
#include <cstdlib>
#include <atomic>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <map>
#include <regex>
#include <set>
#include <string>
#include <unordered_map>
#include <map>
#include <vector>

namespace d3d12mtl::backend {

namespace {


struct GUIDx { uint32_t a; uint16_t b, c; uint8_t d[8]; };
typedef int32_t (*CreateFn)(const GUIDx &, const GUIDx &, void **);

const GUIDx kClsidCompiler = {0x73e22d93, 0xe6ce, 0x47f3, {0xb5, 0xbf, 0xf0, 0x66, 0x4f, 0x39, 0xc1, 0xb0}};
const GUIDx kClsidLibrary = {0x6245d6af, 0x66e0, 0x48fd, {0x80, 0xb4, 0x4d, 0x27, 0x17, 0x96, 0x74, 0x8c}};
const GUIDx kClsidAssembler = {0xd728db68, 0xf903, 0x4f80, {0x94, 0xcd, 0xdc, 0xcf, 0x76, 0xec, 0x71, 0x51}};
const GUIDx kIidLibrary = {0xe5204dc7, 0xd18c, 0x4c3c, {0xbd, 0xfb, 0x85, 0x16, 0x73, 0x98, 0x0f, 0xe7}};
const GUIDx kIidCompiler = {0x8c210bf3, 0x011f, 0x4422, {0x8d, 0x70, 0x6f, 0x9a, 0xcb, 0x8d, 0xb6, 0x17}};
const GUIDx kIidAssembler = {0x091f7a26, 0x1c1f, 0x4948, {0x90, 0x4b, 0xe6, 0xe3, 0xa8, 0xa7, 0x71, 0xd5}};

// COM through vtables (IUnknown: 0 QueryInterface, 1 AddRef, 2 Release).
template <typename F> F slot(void *obj, int i) { return reinterpret_cast<F>((*reinterpret_cast<void ***>(obj))[i]); }
void release(void *obj) {
  if (obj) slot<uint32_t (*)(void *)>(obj, 2)(obj);
}
const uint8_t *blob_ptr(void *b) { return (const uint8_t *)slot<void *(*)(void *)>(b, 3)(b); }
size_t blob_size(void *b) { return slot<size_t (*)(void *)>(b, 4)(b); }

struct Dxc {
  void *library = nullptr, *compiler = nullptr, *assembler = nullptr;
  std::mutex lock;
  std::string error;
};

// DxcCreateInstance of the library found once; each thread then gets its own library, compiler
// and assembler objects (one shared set behind a lock serialised every shader-compiling thread:
// a first launch of Lies of P spent ~16 minutes of CPU there).
CreateFn dxc_create(std::string *error) {
  static CreateFn create = nullptr;
  static std::string err;
  static std::once_flag once;
  std::call_once(once, [] {
    std::vector<std::string> paths;
    if (const char *e = getenv("D3D12MTL_DXCOMPILER_PATH")) paths.push_back(e);
    Dl_info info;
    if (dladdr((const void *)&dxc_create, &info) && info.dli_fname) {
      std::string self = info.dli_fname;
      paths.push_back(self.substr(0, self.rfind('/') + 1) + "libdxcompiler.dylib");
    }
    paths.push_back("/usr/local/lib/libdxcompiler.dylib");
    for (auto &p : paths) {
      void *lib = dlopen(p.c_str(), RTLD_NOW | RTLD_LOCAL);
      if (!lib) continue;
      if ((create = (CreateFn)dlsym(lib, "DxcCreateInstance"))) return;
    }
    err = "libdxcompiler.dylib not found or incomplete";
  });
  if (error) *error = err;
  return create;
}

Dxc &dxc() {
  thread_local Dxc d;
  thread_local bool tried = false;
  if (!tried) {
    tried = true;
    CreateFn create = dxc_create(&d.error);
    if (create && !(create(kClsidLibrary, kIidLibrary, &d.library) >= 0 && create(kClsidCompiler, kIidCompiler, &d.compiler) >= 0 &&
                    create(kClsidAssembler, kIidAssembler, &d.assembler) >= 0)) {
      d.library = nullptr;
      d.error = "libdxcompiler.dylib: DxcCreateInstance failed";
    }
  }
  return d;
}

// Row pitch of a 64-bit UAV texture kept in a buffer: fixed, so the rewritten shaders need no
// width (textures up to 4096 texels wide; backend texture_create uses the same value).
// D3D12MTL_A64_PITCH=<bytes> (a power of two, 8192..65536; default 32768 = 4096 texels x 8 bytes):
// textures wider than pitch / 8 texels are not emulated.
int pitch_shift() {
  static const int shift = [] {
    const char *e = getenv("D3D12MTL_A64_PITCH");
    const unsigned long v = e ? strtoul(e, nullptr, 10) : 32768;
    for (int s = 13; s <= 16; s++)
      if (v == (1ul << s)) return s;
    return 15;
  }();
  return shift;
}

std::vector<std::string> split_lines(const std::string &s) {
  std::vector<std::string> v;
  size_t a = 0;
  while (a <= s.size()) {
    size_t b = s.find('\n', a);
    if (b == std::string::npos) b = s.size();
    v.emplace_back(s, a, b - a);
    a = b + 1;
  }
  return v;
}

// Rewrites the IR text. Returns the number of atomics replaced, or -1 (with `err`) when the
// shader uses its 64-bit UAV texture in a way the emulation does not handle.
//
// The UAV texture the 64-bit atomics target becomes a raw buffer in this shader (Metal Shader
// Converter picks the access kind from the resource declaration): its !dx.resources record gets
// kind RawBuffer, its annotateHandle properties those of a RWByteAddressBuffer, its textureLoads
// become rawBufferLoads and its atomics the 32-bit sequence above, all at byte offset
// y * 32768 + x * 8.
int rewrite(std::string &ir, std::string &err) {
  std::vector<std::string> L = split_lines(ir);
  static const std::regex atomic_re(
      R"(^  (%[\w.]+) = call i64 @dx\.op\.atomicBinOp\.i64\(i32 78, %dx\.types\.Handle (%[\w.]+), i32 (\d+), i32 ([^,]+), i32 ([^,]+), i32 ([^,]+), i64 ([^)]+)\).*)");
  static const std::regex annot_re(
      R"(^  (%[\w.]+) = call %dx\.types\.Handle @dx\.op\.annotateHandle\(i32 216, %dx\.types\.Handle (%[\w.]+), %dx\.types\.ResourceProperties \{ i32 (\d+), i32 (\d+) \}\).*)");
  static const std::regex bind_re(
      R"(^  (%[\w.]+) = call %dx\.types\.Handle @dx\.op\.createHandleFromBinding\(i32 217, %dx\.types\.ResBind \{ i32 (\d+), i32 (\d+), i32 (\d+), i8 1 \}.*)");
  static const std::regex load_re(
      R"(^  (%[\w.]+) = call %dx\.types\.ResRet\.i32 @dx\.op\.textureLoad\.i32\(i32 66, %dx\.types\.Handle (%[\w.]+), i32 ([^,]+), i32 ([^,]+), i32 ([^,]+), i32 ([^,]+), i32 ([^,]+), i32 ([^,]+), i32 ([^)]+)\).*)");
  static const std::regex name_re(R"(%[\w.]+)");

  // Which handles annotate which base, where bases are bound, and every use of every name.
  std::map<std::string, std::string> annot_base;
  std::map<std::string, std::pair<std::string, std::string>> base_bind; // base -> (space, lower)
  std::map<std::string, int> uses;
  std::set<std::string> bases;
  int atomics = 0;
  for (const std::string &l : L) {
    std::smatch m;
    if (std::regex_match(l, m, annot_re)) annot_base[m[1]] = m[2];
    else if (std::regex_match(l, m, bind_re)) base_bind[m[1]] = {m[4], m[2]};
    for (auto it = std::sregex_iterator(l.begin(), l.end(), name_re); it != std::sregex_iterator(); ++it) uses[it->str()]++;
  }
  for (const std::string &l : L) {
    std::smatch m;
    if (!std::regex_match(l, m, atomic_re)) continue;
    if (m[3] != "7") { err = "64-bit atomic op " + m[3].str() + " (only UMax is emulated)"; return -1; }
    if (uses[m[1]] > 1) { err = "64-bit atomic result is used"; return -1; }
    auto a = annot_base.find(m[2]);
    if (a == annot_base.end()) { err = "64-bit atomic on a handle without annotateHandle"; return -1; }
    if (!base_bind.count(a->second)) { err = "64-bit atomic on a resource not bound by register"; return -1; }
    bases.insert(a->second);
    atomics++;
  }
  if (!atomics) return 0;
  std::set<std::string> handles;
  for (auto &[h, b] : annot_base)
    if (bases.count(b)) handles.insert(h);

  std::vector<std::string> out;
  out.reserve(L.size() + atomics * 24);
  int k = 0;
  // Default on since 2026-11-30 (E33 at native: 19.15 vs 18.05 fps, twice; same picture and unit-test
  // error rate). D3D12MTL_A64_EARLYZ=0 turns it off.
  static const bool earlyz = !getenv("D3D12MTL_A64_EARLYZ") || getenv("D3D12MTL_A64_EARLYZ")[0] != '0';
  static const std::regex label_re(R"(^; <label>:(\d+).*)");
  std::string cur_orig = "0";
  std::map<std::string, std::string> last_block; // original block number -> block ending with its terminator
  auto offset = [&](const std::string &p, const std::string &x, const std::string &y) {
    out.push_back("  " + p + "row = shl i32 " + y + ", " + std::to_string(pitch_shift()));
    out.push_back("  " + p + "col = shl i32 " + x + ", 3");
    out.push_back("  " + p + "lo = add i32 " + p + "row, " + p + "col");
  };
  for (const std::string &l : L) {
    std::smatch m;
    if (l.compare(0, 7, "define ") == 0) cur_orig = "0";
    else if (l.compare(0, 10, "; <label>:") == 0 && std::regex_match(l, m, label_re)) cur_orig = m[1];
    if (std::regex_match(l, m, annot_re) && bases.count(m[2])) {
      // RawBuffer (11) | UAV (bit 12)
      out.push_back("  " + m[1].str() + " = call %dx.types.Handle @dx.op.annotateHandle(i32 216, %dx.types.Handle " + m[2].str() +
                    ", %dx.types.ResourceProperties { i32 4107, i32 0 })");
      continue;
    }
    if (std::regex_match(l, m, load_re) && handles.count(m[2])) {
      std::string p = "%a64e." + std::to_string(k++) + ".";
      offset(p, m[4], m[5]);
      out.push_back("  " + m[1].str() + " = call %dx.types.ResRet.i32 @dx.op.rawBufferLoad.i32(i32 139, %dx.types.Handle " +
                    m[2].str() + ", i32 " + p + "lo, i32 undef, i8 3, i32 8)");
      continue;
    }
    if (std::regex_match(l, m, atomic_re) && handles.count(m[2])) {
      std::string p = "%a64e." + std::to_string(k++) + ".", h = m[2], v = m[7];
      offset(p, m[4], m[5]);
      out.push_back("  " + p + "hi = add i32 " + p + "lo, 4");
      out.push_back("  " + p + "vh64 = lshr i64 " + v + ", 32");
      out.push_back("  " + p + "vh = trunc i64 " + p + "vh64 to i32");
      out.push_back("  " + p + "vl = trunc i64 " + v + " to i32");
      std::string blk = p.substr(1); // "a64e.N."
      // D3D12MTL_A64_EARLYZ=1: a plain load of the depth word first; a surface strictly farther than
      // what it reads skips all three atomics. The word only grows, so a stale read is lower than the
      // truth and can only fail to skip, never skip wrongly. Equal depth still goes on (ties: the larger id).
      if (earlyz) {
        out.push_back("  " + p + "ld = call %dx.types.ResRet.i32 @dx.op.rawBufferLoad.i32(i32 139, %dx.types.Handle " + h +
                      ", i32 " + p + "hi, i32 undef, i8 1, i32 4)");
        out.push_back("  " + p + "cur = extractvalue %dx.types.ResRet.i32 " + p + "ld, 0");
        out.push_back("  " + p + "far = icmp ult i32 " + p + "vh, " + p + "cur");
        out.push_back("  br i1 " + p + "far, label %" + blk + "z, label %" + blk + "a");
        out.push_back(blk + "a:");
      }
      out.push_back("  " + p + "oh = call i32 @dx.op.atomicBinOp.i32(i32 78, %dx.types.Handle " + h + ", i32 7, i32 " + p +
                    "hi, i32 undef, i32 undef, i32 " + p + "vh)");
      out.push_back("  " + p + "gt = icmp ugt i32 " + p + "vh, " + p + "oh");
      out.push_back("  " + p + "ge = icmp uge i32 " + p + "vh, " + p + "oh");
      out.push_back("  " + p + "mask = select i1 " + p + "gt, i32 0, i32 -1");
      out.push_back("  " + p + "and = call i32 @dx.op.atomicBinOp.i32(i32 78, %dx.types.Handle " + h + ", i32 1, i32 " + p +
                    "lo, i32 undef, i32 undef, i32 " + p + "mask)");
      out.push_back("  " + p + "nl = select i1 " + p + "ge, i32 " + p + "vl, i32 0");
      out.push_back("  " + p + "max = call i32 @dx.op.atomicBinOp.i32(i32 78, %dx.types.Handle " + h + ", i32 7, i32 " + p +
                    "lo, i32 undef, i32 undef, i32 " + p + "nl)");
      if (earlyz) {
        out.push_back("  br label %" + blk + "z");
        out.push_back(blk + "z:");
        last_block[cur_orig] = blk + "z";
      }
      // The original numbered value stays defined (LLVM IR text numbers unnamed values in order).
      out.push_back("  " + m[1].str() + " = add i64 " + v + ", 0");
      continue;
    }
    out.push_back(l);
  }
  // Phis: an edge from a split block now comes from its last part.
  if (!last_block.empty())
    for (std::string &l : out) {
      if (l.find(" = phi ") == std::string::npos) continue;
      for (auto &[orig, last] : last_block) {
        std::string from = ", %" + orig + " ]", to = ", %" + last + " ]";
        for (size_t at = 0; (at = l.find(from, at)) != std::string::npos; at += to.size()) l.replace(at, from.size(), to);
      }
    }
  // Any other use of the converted handles is not handled.
  for (const std::string &l : out) {
    if (l.find("@dx.op.") == std::string::npos || l.find("annotateHandle") != std::string::npos) continue;
    for (const std::string &h : handles)
      if (l.find(h + ",") != std::string::npos || l.find(h + ")") != std::string::npos) {
        bool ok = l.find("@dx.op.atomicBinOp.i32(") != std::string::npos || l.find("@dx.op.rawBufferLoad.i32(") != std::string::npos ||
                  l.find("@dx.op.rawBufferStore.i32(") != std::string::npos ||
                  l.find("@dx.op.atomicCompareExchange.i32(") != std::string::npos;
        if (!ok) { err = "64-bit UAV texture used by: " + l.substr(0, 160); return -1; }
      }
  }

  // !dx.resources = !{srvs, uavs, cbvs, samplers}: the UAV records of the converted bindings.
  std::map<std::string, size_t> node; // "!N" -> line
  for (size_t i = 0; i < out.size(); i++)
    if (out[i].size() > 1 && out[i][0] == '!' && isdigit((unsigned char)out[i][1])) node[out[i].substr(0, out[i].find(' '))] = i;
  std::smatch rm;
  std::string uav_list;
  for (const std::string &l : out)
    if (std::regex_match(l, rm, std::regex(R"(^!dx\.resources = !\{(![\d]+)\}.*)"))) {
      auto it = node.find(rm[1]);
      if (it != node.end() && std::regex_match(out[it->second], rm, std::regex(R"(^![\d]+ = !\{[^,]+, (![\d]+|null), .*)")))
        uav_list = rm[1];
    }
  if (uav_list.empty() || !node.count(uav_list)) { err = "no UAV list in !dx.resources"; return -1; }
  int patched = 0;
  {
    const std::string &ul = out[node[uav_list]];
    static const std::regex ref_re(R"(![\d]+)");
    for (auto it = std::sregex_iterator(ul.begin() + ul.find('{'), ul.end(), ref_re); it != std::sregex_iterator(); ++it) {
      auto rec = node.find(it->str());
      if (rec == node.end()) continue;
      std::string &r = out[rec->second];
      size_t open = r.find("!{"), close = r.rfind('}');
      if (open == std::string::npos || close == std::string::npos) continue;
      std::vector<std::string> f;
      std::string body = r.substr(open + 2, close - open - 2);
      for (size_t a = 0;;) {
        size_t b = body.find(", ", a);
        f.push_back(body.substr(a, b == std::string::npos ? std::string::npos : b - a));
        if (b == std::string::npos) break;
        a = b + 2;
      }
      if (f.size() < 11) continue;
      for (auto &[b, bind] : base_bind) {
        if (!bases.count(b) || f[3] != "i32 " + bind.first || f[4] != "i32 " + bind.second) continue;
        f[6] = "i32 11"; // ResourceKind::RawBuffer
        f[10] = "null";  // no element type
        std::string nb;
        for (size_t i = 0; i < f.size(); i++) nb += (i ? ", " : "") + f[i];
        r = r.substr(0, open + 2) + nb + r.substr(close);
        patched++;
        break;
      }
    }
  }
  if (patched != (int)bases.size()) { err = "UAV record of the 64-bit texture not found"; return -1; }

  // Declarations the new code needs.
  std::string attr_rw = "#1", attr_ro = "#2";
  for (const std::string &l : out) {
    if (std::regex_match(l, rm, std::regex(R"(^declare i64 @dx\.op\.atomicBinOp\.i64\(.*\) (#\d+))"))) attr_rw = rm[1];
    if (std::regex_match(l, rm, std::regex(R"(^declare %dx\.types\.ResRet\.i32 @dx\.op\.textureLoad\.i32\(.*\) (#\d+))"))) attr_ro = rm[1];
  }
  bool have_ro = false;
  for (const std::string &l : out)
    if (std::regex_match(l, rm, std::regex(R"(^declare %dx\.types\.ResRet\.i32 @dx\.op\.textureLoad\.i32\(.*\) (#\d+))"))) have_ro = true;
  if (!have_ro) attr_ro = attr_rw;
  std::string text;
  for (const std::string &l : out) text += l + "\n";
  std::string decls;
  if (text.find("declare i32 @dx.op.atomicBinOp.i32(") == std::string::npos)
    decls += "declare i32 @dx.op.atomicBinOp.i32(i32, %dx.types.Handle, i32, i32, i32, i32, i32) " + attr_rw + "\n";
  if (text.find("declare i32 @dx.op.atomicCompareExchange.i32(") == std::string::npos &&
      text.find("@dx.op.atomicCompareExchange.i32(i32 79") != std::string::npos)
    decls += "declare i32 @dx.op.atomicCompareExchange.i32(i32, %dx.types.Handle, i32, i32, i32, i32, i32) " + attr_rw + "\n";
  if (text.find("declare %dx.types.ResRet.i32 @dx.op.rawBufferLoad.i32(") == std::string::npos &&
      text.find("@dx.op.rawBufferLoad.i32(i32 139") != std::string::npos)
    decls += "declare %dx.types.ResRet.i32 @dx.op.rawBufferLoad.i32(i32, %dx.types.Handle, i32, i32, i8, i32) " + attr_ro + "\n";
  if (text.find("declare void @dx.op.rawBufferStore.i32(") == std::string::npos &&
      text.find("@dx.op.rawBufferStore.i32(i32 140") != std::string::npos)
    decls += "declare void @dx.op.rawBufferStore.i32(i32, %dx.types.Handle, i32, i32, i32, i32, i32, i32, i8, i32) " + attr_rw + "\n";
  size_t at = text.find("\ndeclare ");
  if (at == std::string::npos) { err = "no declarations in the module"; return -1; }
  text.insert(at + 1, decls);
  // A shader with no texture or buffer loads of its own lacks the result type of rawBufferLoad
  // (D3D12MTL_A64_EARLYZ loads the depth word).
  if (text.find("@dx.op.rawBufferLoad.i32(i32 139") != std::string::npos && text.find("%dx.types.ResRet.i32 = type") == std::string::npos) {
    size_t t = text.find("%dx.types.Handle = type");
    if (t == std::string::npos) { err = "no %dx.types.Handle type to put ResRet.i32 next to"; return -1; }
    text.insert(t, "%dx.types.ResRet.i32 = type { i32, i32, i32, i32, i32 }\n");
  }
  ir.swap(text);
  return atomics;
}


// ---- Typed buffer views that do not start on a 16-byte boundary ----
// Metal texture-buffer views must start 16-byte aligned. MSC ignores the element offset that
// IRDescriptorTableGetBufferMetadata stores for the rest, so a Buffer<T> view whose first element
// is not aligned reads (and writes) shifted data. UE's skin cache sub-allocates such views; its
// recompute-tangents pass then loops over a garbage count (200+ ms per frame, the "slow mode").
// Fix: the backend creates the view at the aligned start with a width of 16 * k + offset, and
// every typed-buffer access here adds (GetDimensions().width & 15) to its index.
int rewrite_typed(std::string &ir, std::string &err) {
  std::vector<std::string> lines = split_lines(ir);
  std::unordered_map<std::string, int> kind; // handle value -> DXIL resource kind
  // SM < 6.6: createHandle(class, range ID) -> kind from !dx.resources.
  std::unordered_map<std::string, size_t> node;
  for (size_t i = 0; i < lines.size(); i++)
    if (lines[i].size() > 1 && lines[i][0] == '!' && isdigit((unsigned char)lines[i][1])) node[lines[i].substr(0, lines[i].find(' '))] = i;
  std::map<std::pair<int, int>, int> range_kind; // (class, range id) -> kind
  std::smatch m;
  const std::regex ref_re(R"(!\d+|null)");
  for (const std::string &l : lines) {
    if (l.rfind("!dx.resources = ", 0) != 0) continue;
    std::string body = l.substr(l.find('{'));
    // !dx.resources = !{!N}, !N = !{SRVs, UAVs, CBVs, samplers}
    std::smatch one;
    if (std::regex_match(body, one, std::regex(R"(\{(!\d+)\})"))) {
      auto it = node.find(one[1]);
      if (it == node.end()) break;
      body = lines[it->second].substr(lines[it->second].find('{'));
    }
    int cls = 0;
    for (auto it = std::sregex_iterator(body.begin(), body.end(), ref_re); it != std::sregex_iterator(); ++it, ++cls) {
      if (it->str() == "null" || cls > 1) continue; // SRVs (0) and UAVs (1) only
      auto list = node.find(it->str());
      if (list == node.end()) continue;
      const std::string &ll = lines[list->second];
      std::string lb = ll.substr(ll.find('{'));
      for (auto jt = std::sregex_iterator(lb.begin(), lb.end(), ref_re); jt != std::sregex_iterator(); ++jt) {
        auto rec = node.find(jt->str());
        if (rec == node.end()) continue;
        // !{i32 ID, type, name, i32 space, i32 lower, i32 size, i32 kind, ...}
        static const std::regex rec_re(R"(!\{i32 (\d+), .*?\* undef, !"[^"]*", i32 -?\d+, i32 -?\d+, i32 -?\d+, i32 (\d+))");
        std::smatch rm2;
        if (std::regex_search(lines[rec->second], rm2, rec_re)) range_kind[{cls, std::stoi(rm2[1])}] = std::stoi(rm2[2]);
      }
    }
  }
  static const std::regex annot_re(R"(^\s*(%[\w.]+) = call %dx\.types\.Handle @dx\.op\.annotateHandle\(i32 216, %dx\.types\.Handle [^,]+, %dx\.types\.ResourceProperties \{ i32 (-?\d+), i32 -?\d+ \}\))");
  static const std::regex create_re(R"(^\s*(%[\w.]+) = call %dx\.types\.Handle @dx\.op\.createHandle\(i32 57, i8 (\d+), i32 (\d+),)");
  static const std::regex op_re(R"(@dx\.op\.(bufferLoad|bufferStore|atomicBinOp|atomicCompareExchange)\.\w+\(i32 (?:68|69|78|79), %dx\.types\.Handle (%[\w.]+), )");
  std::vector<std::string> out;
  out.reserve(lines.size() + 64);
  int n = 0;
  for (const std::string &l : lines) {
    if (std::regex_search(l, m, annot_re)) kind[m[1]] = std::stoi(m[2]) & 0xff;
    else if (std::regex_search(l, m, create_re)) {
      auto it = range_kind.find({std::stoi(m[2]), std::stoi(m[3])});
      if (it != range_kind.end()) kind[m[1]] = it->second;
    }
    if (!std::regex_search(l, m, op_re)) { out.push_back(l); continue; }
    auto k = kind.find(m[2]);
    if (k == kind.end() || k->second != 10) { out.push_back(l); continue; } // 10: TypedBuffer
    // The index operand: after the handle (atomicBinOp: after the atomic op too).
    size_t at = m.position(0) + m.length(0);
    if (m[1] == "atomicBinOp") at = l.find(", ", at) + 2;
    if (l.compare(at, 4, "i32 ") != 0) { err = "unexpected typed buffer access: " + l.substr(0, 200); return -1; }
    size_t end = l.find_first_of(",)", at);
    std::string idx = l.substr(at + 4, end - at - 4);
    std::string p = "%tbo" + std::to_string(n);
    out.push_back("  " + p + "d = call %dx.types.Dimensions @dx.op.getDimensions(i32 72, %dx.types.Handle " + m[2].str() + ", i32 undef)");
    out.push_back("  " + p + "w = extractvalue %dx.types.Dimensions " + p + "d, 0");
    out.push_back("  " + p + "o = and i32 " + p + "w, 15");
    out.push_back("  " + p + "i = add i32 " + idx + ", " + p + "o");
    out.push_back(l.substr(0, at + 4) + p + "i" + l.substr(end));
    n++;
  }
  if (getenv("D3D12MTL_TBO_DEBUG")) {
    fprintf(stderr, "tbo: %zu lines, %zu range kinds, %zu handle kinds, %d rewritten\n", lines.size(), range_kind.size(), kind.size(), n);
    for (auto &k : kind) fprintf(stderr, "tbo:   %s kind %d\n", k.first.c_str(), k.second);
  }
  if (!n) return 0;
  std::string attr_ro;
  for (const std::string &l : out) {
    std::smatch rm;
    if (std::regex_match(l, rm, std::regex(R"(^declare [^@]*@dx\.op\.(?:bufferLoad|getDimensions|textureLoad)\.?\w*\(.*\) (#\d+))"))) { attr_ro = rm[1]; break; }
  }
  std::string text;
  for (const std::string &l : out) text += l + "\n";
  if (text.find("%dx.types.Dimensions = type") == std::string::npos) {
    size_t t = text.find("%dx.types.Handle = type");
    if (t == std::string::npos) { err = "no %dx.types.Handle type"; return -1; }
    text.insert(t, "%dx.types.Dimensions = type { i32, i32, i32, i32 }\n");
  }
  if (text.find("declare %dx.types.Dimensions @dx.op.getDimensions(") == std::string::npos) {
    size_t d = text.find("\ndeclare ");
    if (d == std::string::npos) { err = "no declarations in the module"; return -1; }
    text.insert(d + 1, "declare %dx.types.Dimensions @dx.op.getDimensions(i32, %dx.types.Handle, i32) " + attr_ro + "\n");
  }
  ir.swap(text);
  return n;
}

// D3D12 logic ops (integer render targets; Metal has none): every SV_Target store to a render
// target with a logic op reads the target through Metal Shader Converter's framebuffer fetch (a
// Texture2D<uint> SRV in register space kLogicOpSpace, register = render target index) and stores
// op(value, target) instead. SM 6.0-6.5 only (createHandle); i32 stores only.
constexpr uint32_t kLogicOpSpace = 0x4C4F50; // same value as backend.hpp (not included here)
thread_local const uint32_t *g_logic_ops; // per render target: 0x100 | D3D12_LOGIC_OP, or 0

std::string logic_expr(std::vector<std::string> &out, const std::string &p, uint32_t op, const std::string &s,
                       const std::string &d) {
  auto emit = [&](const std::string &name, const std::string &rhs) { out.push_back("  " + p + name + " = " + rhs); return p + name; };
  switch (op) {
  case 0: return "0";
  case 1: return "-1";
  case 2: return s;
  case 3: return emit("n", "xor i32 " + s + ", -1");
  case 4: return d;
  case 5: return emit("n", "xor i32 " + d + ", -1");
  case 6: return emit("o", "and i32 " + s + ", " + d);
  case 7: return emit("n", "xor i32 " + emit("o", "and i32 " + s + ", " + d) + ", -1");
  case 8: return emit("o", "or i32 " + s + ", " + d);
  case 9: return emit("n", "xor i32 " + emit("o", "or i32 " + s + ", " + d) + ", -1");
  case 10: return emit("o", "xor i32 " + s + ", " + d);
  case 11: return emit("n", "xor i32 " + emit("o", "xor i32 " + s + ", " + d) + ", -1");
  case 12: return emit("o", "and i32 " + s + ", " + emit("i", "xor i32 " + d + ", -1"));
  case 13: return emit("o", "and i32 " + emit("i", "xor i32 " + s + ", -1") + ", " + d);
  case 14: return emit("o", "or i32 " + s + ", " + emit("i", "xor i32 " + d + ", -1"));
  default: return emit("o", "or i32 " + emit("i", "xor i32 " + s + ", -1") + ", " + d);
  }
}

int rewrite_logic(std::string &ir, std::string &err) {
  const uint32_t *ops = g_logic_ops;
  if (!ops) return 0;
  std::vector<std::string> lines = split_lines(ir);
  std::smatch m;
  // Shader model: createHandle only before 6.6.
  for (const std::string &l : lines)
    if (std::regex_search(l, m, std::regex(R"(^!\d+ = !\{!"ps", i32 6, i32 (\d+)\})")) && std::stoi(m[1]) >= 6) {
      err = "logic ops: SM 6.6+ pixel shaders are not rewritten";
      return -1;
    }
  std::unordered_map<std::string, size_t> node;
  int max_node = -1;
  for (size_t i = 0; i < lines.size(); i++)
    if (lines[i].size() > 1 && lines[i][0] == '!' && isdigit((unsigned char)lines[i][1])) {
      node[lines[i].substr(0, lines[i].find(' '))] = i;
      max_node = std::max(max_node, std::stoi(lines[i].substr(1)));
    }
  // Output signature: SV_Target elements (only outputs carry that semantic) -> render target.
  std::map<int, int> sig_rt; // output signature id -> render target index
  static const std::regex sig_re(R"(^!\d+ = !\{i32 (\d+), !"SV_Target", i8 (\d+), i8 16, (!\d+),)");
  for (const std::string &l : lines)
    if (std::regex_search(l, m, sig_re)) {
      int ct = std::stoi(m[2]);
      if (ct != 4 && ct != 5) continue; // i32 / u32 only (D3D12 logic ops need UINT formats)
      auto it = node.find(m[3]);
      std::smatch im;
      if (it == node.end() || !std::regex_search(lines[it->second], im, std::regex(R"(\{i32 (\d+))"))) continue;
      int rt = std::stoi(im[1]);
      if (rt >= 0 && rt < 8 && (ops[rt] & 0x100) && (ops[rt] & 0xff) != 2) sig_rt[std::stoi(m[1])] = rt;
    }
  if (sig_rt.empty()) return 0;
  // Resource records: one framebuffer-fetch SRV per render target used.
  std::string res_line_name; // "!N" of the !{SRVs, UAVs, CBVs, samplers} node, or empty
  for (const std::string &l : lines)
    if (l.rfind("!dx.resources = !{", 0) == 0 && std::regex_search(l, m, std::regex(R"(\{(!\d+)\})"))) res_line_name = m[1];
  int srv_count = 0;
  std::string srv_list; // "!N" of the SRV list, or empty
  if (!res_line_name.empty()) {
    auto it = node.find(res_line_name);
    if (it == node.end()) { err = "logic ops: no resources node"; return -1; }
    if (std::regex_search(lines[it->second], m, std::regex(R"(= !\{(!\d+|null),)")) && m[1] != "null") {
      srv_list = m[1];
      auto jt = node.find(srv_list);
      if (jt == node.end()) { err = "logic ops: no SRV list"; return -1; }
      const std::string &sl = lines[jt->second];
      for (size_t k = sl.find('{'); (k = sl.find('!', k + 1)) != std::string::npos;) srv_count++;
    }
  }
  const std::string tex_type = "%\"class.Texture2D<unsigned int>\"";
  std::map<int, int> rt_range; // render target -> SRV range id
  std::vector<std::string> new_nodes;
  std::string new_recs;
  int next = max_node + 1;
  const std::string extra = "!" + std::to_string(next++);
  new_nodes.push_back(extra + " = !{i32 0, i32 5}");
  for (auto &[sig, rt] : sig_rt) {
    if (rt_range.count(rt)) continue;
    int id = srv_count + (int)rt_range.size();
    rt_range[rt] = id;
    std::string rec = "!" + std::to_string(next++);
    new_nodes.push_back(rec + " = !{i32 " + std::to_string(id) + ", " + tex_type + "* undef, !\"\", i32 " +
                        std::to_string(kLogicOpSpace) + ", i32 " + std::to_string(rt) + ", i32 1, i32 2, i32 0, " + extra + "}");
    new_recs += (new_recs.empty() ? "" : ", ") + rec;
  }
  std::string entry_res; // what the entry point's resource slot must become (when none existed)
  // Metadata: append the records to the SRV list, or make the list / the resources node.
  if (!srv_list.empty()) {
    std::string &sl = lines[node[srv_list]];
    sl.insert(sl.rfind('}'), ", " + new_recs);
  } else {
    std::string list = "!" + std::to_string(next++);
    new_nodes.push_back(list + " = !{" + new_recs + "}");
    if (!res_line_name.empty()) {
      std::string &rl = lines[node[res_line_name]];
      size_t b = rl.find("!{null");
      if (b == std::string::npos) { err = "logic ops: unexpected resources node"; return -1; }
      rl.replace(b, 6, "!{" + list);
    } else {
      std::string res = "!" + std::to_string(next++);
      new_nodes.push_back(res + " = !{" + list + ", null, null, null}");
      res_line_name = res;
      entry_res = res;
    }
  }
  bool have_res_line = false;
  for (std::string &l : lines) {
    if (l.rfind("!dx.resources = ", 0) == 0) have_res_line = true;
    if (!entry_res.empty() && l.rfind("!dx.entryPoints = !{", 0) == 0 && std::regex_search(l, m, std::regex(R"(\{(!\d+)\})"))) {
      std::string &e = lines[node[m[1]]];
      std::smatch em;
      // !{fn, !"name", signatures, resources, properties}
      if (std::regex_search(e, em, std::regex(R"(^(!\d+ = !\{[^,]+, ![^,]+, (?:!\d+|null), )null)"))) e.replace(0, em.length(0), em[1].str() + entry_res);
      else { err = "logic ops: unexpected entry point: " + e.substr(0, 120); return -1; }
    }
  }
  std::vector<std::string> out;
  out.reserve(lines.size() + 64);
  static const std::regex store_re(R"(^(\s*)call void @dx\.op\.storeOutput\.i32\(i32 5, i32 (\d+), i32 (\S+), i8 (\d+), i32 ([^)]+)\))");
  int n = 0;
  for (std::string l : lines) {
    if (std::regex_search(l, m, store_re)) {
      auto it = sig_rt.find(std::stoi(m[2]));
      if (it != sig_rt.end()) {
        int rt = it->second, col = std::stoi(m[4]);
        std::string p = "%lop" + std::to_string(n);
        out.push_back("  " + p + "h = call %dx.types.Handle @dx.op.createHandle(i32 57, i8 0, i32 " + std::to_string(rt_range[rt]) +
                      ", i32 " + std::to_string(rt) + ", i1 false)");
        out.push_back("  " + p + "r = call %dx.types.ResRet.i32 @dx.op.textureLoad.i32(i32 66, %dx.types.Handle " + p +
                      "h, i32 0, i32 0, i32 0, i32 undef, i32 undef, i32 undef, i32 undef)");
        out.push_back("  " + p + "d = extractvalue %dx.types.ResRet.i32 " + p + "r, " + std::to_string(col));
        std::string v = logic_expr(out, p, ops[rt] & 0xff, m[5].str(), p + "d");
        out.push_back(m[1].str() + "call void @dx.op.storeOutput.i32(i32 5, i32 " + m[2].str() + ", i32 " + m[3].str() + ", i8 " +
                      m[4].str() + ", i32 " + v + ")");
        n++;
        continue;
      }
    }
    out.push_back(l);
  }
  if (!n) return 0;
  std::string text;
  for (const std::string &l : out) text += l + "\n";
  if (!have_res_line) {
    size_t at = text.find("!dx.entryPoints = ");
    if (at == std::string::npos) { err = "logic ops: no entry points"; return -1; }
    text.insert(at, "!dx.resources = !{" + res_line_name + "}\n");
  }
  for (const std::string &nn : new_nodes) text += nn + "\n";
  // Types and declarations.
  auto add_type = [&](const std::string &decl, const std::string &name) {
    if (text.find(name + " = type") != std::string::npos) return true;
    size_t at = text.find("\n%");
    if (at == std::string::npos) at = text.find("\ndefine ");
    if (at == std::string::npos) return false;
    text.insert(at + 1, decl + "\n");
    return true;
  };
  if (!add_type("%dx.types.Handle = type { i8* }", "%dx.types.Handle") ||
      !add_type("%dx.types.ResRet.i32 = type { i32, i32, i32, i32, i32 }", "%dx.types.ResRet.i32") ||
      !add_type(tex_type + " = type { i32, %\"class.Texture2D<unsigned int>::mips_type\" }", tex_type) ||
      !add_type("%\"class.Texture2D<unsigned int>::mips_type\" = type { i32 }", "%\"class.Texture2D<unsigned int>::mips_type\"")) {
    err = "logic ops: no place for types";
    return -1;
  }
  std::string decls;
  if (text.find("@dx.op.createHandle(i32, i8, i32, i32, i1)") == std::string::npos)
    decls += "declare %dx.types.Handle @dx.op.createHandle(i32, i8, i32, i32, i1) #97\n";
  if (text.find("@dx.op.textureLoad.i32(i32, %dx.types.Handle") == std::string::npos)
    decls += "declare %dx.types.ResRet.i32 @dx.op.textureLoad.i32(i32, %dx.types.Handle, i32, i32, i32, i32, i32, i32, i32) #97\n";
  if (!decls.empty()) {
    size_t at = text.find("\nattributes ");
    if (at == std::string::npos) at = text.find("\n!");
    if (at == std::string::npos) { err = "logic ops: no place for declarations"; return -1; }
    text.insert(at + 1, decls + "attributes #97 = { nounwind readonly }\n");
  }
  ir.swap(text);
  return n;
}

} // namespace

// ---- SV_CullDistance ----
// Metal Shader Converter drops cull distances ("Unsupported: culldistance"), so primitives meant to be culled are drawn
// (Elden Ring hides the LOD not in use this way: both LODs drew and fought, buildings flickered and grey LOD boxes
// floated). Each cull distance output becomes a clip distance (semantic kind 7 -> 6 in the signature metadata). For a
// primitive whose vertices are all negative the two agree; one with mixed signs is clipped where cull would keep it
// whole (shortcut: exact for per-object values like a LOD mask; emulate in the GS/mesh path if a game needs mixed).
int rewrite_cull(std::string &ir, std::string &) {
  // Semantic names keep the author's case (SV_CULLDISTANCE, SV_CullDistance, ...).
  std::string low(ir);
  std::transform(low.begin(), low.end(), low.begin(), [](unsigned char c) { return (char)tolower(c); });
  int n = 0;
  for (size_t at = 0; (at = low.find("!\"sv_culldistance\", i8 ", at)) != std::string::npos; at += 18) {
    size_t kind = low.find(", i8 7,", at + 24);
    if (kind == std::string::npos || kind > at + 32) continue;
    ir.replace(kind, 7, ", i8 6,"); // same lengths: `low` stays aligned with `ir`
    ir.replace(at, 18, "!\"SV_ClipDistance\"");
    n++;
  }
  return n;
}

// ---- Early returns in pixel shaders of PSOs that write no attachment ----
// On Apple GPUs a lane that returned no longer feeds its quad's derivatives: implicit-LOD samples after a
// divergent return pick coarse mips (in Nanite's VSM rasteriser UE's masked foliage then alpha-tests against
// a 1x1 mip, every leaf card turns opaque and the whole scene falls in shadow). When the PSO writes no render
// target, depth or stencil, a returning lane has no effect left but its UAV writes, so each conditional branch
// to the `ret` block becomes discard(cond) and falls through: the lane stays a helper (Metal discards demote),
// derivatives are right, and its later UAV writes are dropped. Only for shaders that take implicit derivatives
// and have no loops but constant-count ones (a helper running a loop on data it was meant to skip could spin).
int rewrite_ps_returns(std::string &ir, std::string &) {
  size_t def = ir.find("\ndefine void @");
  if (def == std::string::npos) return 0;
  size_t end = ir.find("\n}\n", def);
  if (end == std::string::npos) return 0;
  std::string body = ir.substr(def, end - def);
  static const char *const deriv[] = {"@dx.op.sample.", "@dx.op.sampleBias.", "@dx.op.sampleCmp.", "@dx.op.sampleCmpBias.",
                                      "@dx.op.calculateLOD.", "@dx.op.unary.f32(i32 83,", "@dx.op.unary.f32(i32 84,",
                                      "@dx.op.unary.f32(i32 85,", "@dx.op.unary.f32(i32 86,", "@dx.op.unary.f16(i32 8"};
  bool any = false;
  for (const char *p : deriv) any |= body.find(p) != std::string::npos;
  if (!any) return 0;
  std::vector<std::string> lines = split_lines(body);
  // block numbers: "; <label>:N" (older DXC) or "N:" lines
  auto label_of = [](const std::string &l) -> long {
    if (!l.compare(0, 10, "; <label>:")) return strtol(l.c_str() + 10, nullptr, 10);
    if (!l.empty() && isdigit((unsigned char)l[0])) {
      char *e = nullptr;
      long n = strtol(l.c_str(), &e, 10);
      if (*e == ':') return n;
    }
    return -1;
  };
  // Loops are fine when the back edge counts to a constant: "%c = icmp eq i32 %i1, K" with "%i1 = add ... %i, 1".
  std::map<std::string, std::string> defs; // "%N" -> its instruction
  for (const std::string &l : lines)
    if (l.size() > 4 && l[2] == '%') {
      size_t eq = l.find(" = ");
      if (eq != std::string::npos) defs[l.substr(2, eq - 2)] = l.substr(eq + 3);
    }
  auto counted = [&](const std::string &br) {
    char c[64] = {}, v[64] = {};
    long k;
    if (sscanf(br.c_str(), "  br i1 %63[^,]", c) != 1 || !defs.count(c)) return false;
    if (sscanf(defs[c].c_str(), "icmp eq i32 %63[^,], %ld", v, &k) != 2 || !defs.count(v)) return false;
    const std::string &inc = defs[v];
    return !inc.compare(0, 4, "add ") && inc.size() > 3 && !inc.compare(inc.size() - 3, 3, ", 1");
  };
  std::set<long> rets;
  long cur = 0;
  for (const std::string &l : lines) {
    long n = label_of(l);
    if (n >= 0) cur = n;
    if (l == "  ret void") rets.insert(cur);
    if (l.compare(0, 5, "  br ")) continue;
    std::string br = l.substr(0, l.find(", !")); // without metadata
    for (size_t at = 0; (at = br.find("label %", at)) != std::string::npos; at += 7)
      if (strtol(br.c_str() + at + 7, nullptr, 10) <= cur && !counted(br)) return 0; // a loop of unknown length
  }
  int n = 0;
  std::string out;
  for (const std::string &l : lines) {
    long a = -1, b = -1;
    char cond[64] = {};
    if (!l.compare(0, 8, "  br i1 ") && sscanf(l.c_str(), "  br i1 %63[^,], label %%%ld, label %%%ld", cond, &a, &b) == 3 &&
        rets.count(a) != rets.count(b)) {
      if (rets.count(b)) {
        out += "  %rtd." + std::to_string(n) + " = xor i1 " + cond + ", true\n";
        out += "  call void @dx.op.discard(i32 82, i1 %rtd." + std::to_string(n) + ")\n";
        out += "  br label %" + std::to_string(a) + "\n";
      } else {
        out += std::string("  call void @dx.op.discard(i32 82, i1 ") + cond + ")\n";
        out += "  br label %" + std::to_string(b) + "\n";
      }
      n++;
      continue;
    }
    out += l + "\n";
  }
  if (!n) return 0;
  out.pop_back();
  std::string text = ir.substr(0, def) + out + ir.substr(end);
  if (text.find("declare void @dx.op.discard(") == std::string::npos) {
    size_t at = text.find("\nattributes ");
    if (at == std::string::npos) at = text.find("\n!");
    if (at == std::string::npos) return 0;
    text.insert(at + 1, "declare void @dx.op.discard(i32, i1) #95\n\nattributes #95 = { nounwind }\n");
  }
  ir.swap(text);
  return n;
}

bool dxil_uses_cull_distance(const void *code, size_t size) {
  static const char name[] = "sv_culldistance"; // the signature parts keep semantic names as text, in any case
  const char *b = (const char *)code;
  for (size_t i = 0; i + sizeof(name) - 1 <= size; i++)
    if ((b[i] | 0x20) == 's' && !strncasecmp(b + i, name, sizeof(name) - 1)) return true;
  return false;
}

// True when the container's feature flags (SFI0) ask for 64-bit atomics on typed resources,
// group shared memory or heap resources.
bool dxil_uses_i64_atomics(const void *code, size_t size) {
  const uint8_t *b = (const uint8_t *)code;
  if (size < 32 || memcmp(b, "DXBC", 4)) return false;
  uint32_t n;
  memcpy(&n, b + 28, 4);
  for (uint32_t i = 0; i < n && 32 + 4 * i + 4 <= size; i++) {
    uint32_t off;
    memcpy(&off, b + 32 + 4 * i, 4);
    if (off + 16 > size || memcmp(b + off, "SFI0", 4)) continue;
    uint64_t flags;
    memcpy(&flags, b + off + 8, 8);
    return flags & (0x400000ull | 0x800000ull | 0x10000000ull); // ShaderFeatureInfo_AtomicInt64On{TypedResource,GroupShared,HeapResource}
  }
  return false;
}

// D3D12MTL_ATOMIC64_EMU=1: see the top of this file. Returns false with `err` when the shader
// cannot be rewritten; *replaced = number of atomics emulated (0: nothing to do, out untouched).
static bool transform(const void *code, size_t size, std::vector<uint8_t> *out, int *replaced, std::string &err,
                      int (*rw)(std::string &, std::string &), const char *dump_env);

bool dxil_emulate_i64_atomics(const void *code, size_t size, std::vector<uint8_t> *out, int *replaced, std::string &err) {
  return transform(code, size, out, replaced, err, rewrite, "D3D12MTL_DUMP_A64_IR");
}

bool dxil_fix_typed_offsets(const void *code, size_t size, std::vector<uint8_t> *out, int *replaced, std::string &err) {
  return transform(code, size, out, replaced, err, rewrite_typed, "D3D12MTL_DUMP_TBO_IR");
}

bool dxil_emulate_logic_ops(const void *code, size_t size, const uint32_t *ops, std::vector<uint8_t> *out, int *replaced, std::string &err) {
  g_logic_ops = ops;
  bool ok = transform(code, size, out, replaced, err, rewrite_logic, "D3D12MTL_DUMP_LOP_IR");
  g_logic_ops = nullptr;
  return ok;
}

// D3D12MTL_CULL_TO_CLIP=0 turns it off; it needs libdxcompiler.dylib.
bool cull_distance_fix() {
  static const bool on = !(getenv("D3D12MTL_CULL_TO_CLIP") && *getenv("D3D12MTL_CULL_TO_CLIP") == '0') && dxc().library;
  return on;
}

bool dxil_cull_to_clip(const void *code, size_t size, std::vector<uint8_t> *out, int *replaced, std::string &err) {
  return transform(code, size, out, replaced, err, rewrite_cull, "D3D12MTL_DUMP_CULL_IR");
}

// D3D12MTL_PS_RETURN_DISCARD=0 turns it off; it needs libdxcompiler.dylib.
bool ps_return_fix() {
  static const bool on = !(getenv("D3D12MTL_PS_RETURN_DISCARD") && *getenv("D3D12MTL_PS_RETURN_DISCARD") == '0') && dxc().library;
  return on;
}

bool dxil_ps_returns_to_discards(const void *code, size_t size, std::vector<uint8_t> *out, int *replaced, std::string &err) {
  return transform(code, size, out, replaced, err, rewrite_ps_returns, "D3D12MTL_DUMP_RET_IR");
}

bool logic_op_emulation() {
  static const bool on = !(getenv("D3D12MTL_LOGIC_OPS") && *getenv("D3D12MTL_LOGIC_OPS") == '0') && dxc().library;
  return on;
}

// D3D12MTL_TYPED_OFFSET=0 turns the fix off; it also needs libdxcompiler.dylib (without it the
// shaders cannot be rewritten, and the shader cache must not record them as rewritten).
bool typed_offset_fix() {
  static const bool on = !(getenv("D3D12MTL_TYPED_OFFSET") && *getenv("D3D12MTL_TYPED_OFFSET") == '0') && dxc().library;
  return on;
}

// True when the container may access a typed buffer (PSV0 resource kinds; conservative when the
// container does not record kinds, and for SM 5.x bytecode).
bool dxil_uses_typed_buffers(const void *code, size_t size) {
  const uint8_t *b = (const uint8_t *)code;
  if (size < 32 || memcmp(b, "DXBC", 4)) return false;
  uint32_t n;
  memcpy(&n, b + 28, 4);
  bool has_dxil = false;
  for (uint32_t i = 0; i < n && 32 + 4 * i + 4 <= size; i++) {
    uint32_t off, psize;
    memcpy(&off, b + 32 + 4 * i, 4);
    if (off + 8 > size) continue;
    memcpy(&psize, b + off + 4, 4);
    if (!memcmp(b + off, "DXIL", 4)) has_dxil = true;
    if (memcmp(b + off, "PSV0", 4) || off + 8 + psize > size) continue;
    const uint8_t *p = b + off + 8, *e = p + psize;
    uint32_t info, count, rec;
    if (p + 4 > e) return true;
    memcpy(&info, p, 4);
    p += 4 + info;
    if (p + 4 > e) return true;
    memcpy(&count, p, 4);
    p += 4;
    if (!count) return false;
    if (p + 4 > e) return true;
    memcpy(&rec, p, 4);
    p += 4;
    for (uint32_t r = 0; r < count && p + rec <= e; r++, p += rec) {
      uint32_t type, kind = 0;
      memcpy(&type, p, 4);
      if (rec >= 24) memcpy(&kind, p + 16, 4);
      if (rec >= 24 ? kind == 10 : (type == 3 || type == 6)) return true; // TypedBuffer / SRV or UAV typed
    }
    return false;
  }
  return !has_dxil; // SM 5.x: decided after conversion
}

static bool transform(const void *code, size_t size, std::vector<uint8_t> *out, int *replaced, std::string &err,
                      int (*rw)(std::string &, std::string &), const char *dump_env) {
  *replaced = 0;
  Dxc &d = dxc();
  if (!d.library) { err = d.error; return false; }
  void *src = nullptr, *text = nullptr, *src_text = nullptr, *result = nullptr, *container = nullptr;
  bool ok = false;
  do {
    // CreateBlobWithEncodingFromPinned(pText, size, codePage, IDxcBlobEncoding**)
    if (slot<int32_t (*)(void *, const void *, uint32_t, uint32_t, void **)>(d.library, 6)(d.library, code, (uint32_t)size, 0, &src) < 0) {
      err = "blob";
      break;
    }
    // IDxcCompiler::Disassemble(IDxcBlob*, IDxcBlobEncoding**)
    if (slot<int32_t (*)(void *, void *, void **)>(d.compiler, 5)(d.compiler, src, &text) < 0 || !text) {
      err = "disassembly failed";
      break;
    }
    std::string ir((const char *)blob_ptr(text), blob_size(text));
    while (!ir.empty() && ir.back() == 0) ir.pop_back();
    int n = rw(ir, err);
    if (n < 0) break;
    if (n == 0) { ok = true; break; }
    if (const char *dump = getenv(dump_env)) { // debugging: the rewritten IR text
      if (FILE *f = fopen(dump, "w")) { fwrite(ir.data(), 1, ir.size(), f); fclose(f); }
    }
    if (slot<int32_t (*)(void *, const void *, uint32_t, uint32_t, void **)>(d.library, 6)(d.library, ir.data(), (uint32_t)ir.size(), 65001, &src_text) < 0) {
      err = "blob";
      break;
    }
    // IDxcAssembler::AssembleToContainer(IDxcBlob*, IDxcOperationResult**)
    if (slot<int32_t (*)(void *, void *, void **)>(d.assembler, 3)(d.assembler, src_text, &result) < 0 || !result) {
      err = "assembler call failed";
      break;
    }
    int32_t status = -1;
    slot<int32_t (*)(void *, int32_t *)>(result, 3)(result, &status);
    if (status < 0) {
      void *eb = nullptr;
      slot<int32_t (*)(void *, void **)>(result, 5)(result, &eb);
      err = "assembly failed: " + (eb ? std::string((const char *)blob_ptr(eb), blob_size(eb)).substr(0, 300) : std::string("?"));
      release(eb);
      break;
    }
    slot<int32_t (*)(void *, void **)>(result, 4)(result, &container);
    if (!container) { err = "no container"; break; }
    out->assign(blob_ptr(container), blob_ptr(container) + blob_size(container));
    *replaced = n;
    ok = true;
  } while (false);
  release(container);
  release(result);
  release(src_text);
  release(text);
  release(src);
  return ok;
}

// D3D12MTL_ATOMIC64_EMU=1 (default off).
// DXIL -> its disassembly text (used to recognise passes by their resource names).
bool dxil_disassemble(const void *code, size_t size, std::string *out) {
  Dxc &d = dxc();
  if (!d.library) return false;
  void *src = nullptr, *text = nullptr;
  bool ok = false;
  if (slot<int32_t (*)(void *, const void *, uint32_t, uint32_t, void **)>(d.library, 6)(d.library, code, (uint32_t)size, 0, &src) >= 0 &&
      slot<int32_t (*)(void *, void *, void **)>(d.compiler, 5)(d.compiler, src, &text) >= 0 && text) {
    out->assign((const char *)blob_ptr(text), blob_size(text));
    ok = true;
  }
  release(text);
  release(src);
  return ok;
}

uint32_t a64_pitch() { return 1u << pitch_shift(); }
bool atomic64_emulation() {
  static const bool on = [] {
    const char *v = getenv("D3D12MTL_ATOMIC64_EMU");
    return v && (*v == '1' || *v == '2');
  }();
  return on;
}

} // namespace d3d12mtl::backend
