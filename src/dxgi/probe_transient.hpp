// D3D12MTL_PROBE_E33_TRANSIENT=1 (debugging, Expedition 33's Steam build of 2026-11 only): wraps the
// call from Unreal's transient resource creation (+0x29F6CF4) into its transient heap allocator
// (+0x20A74A0). When the allocator returns null (the crash with the transient allocator on), the
// request and the allocator's heaps are written to <STEAMPLAY_LOG>.crash. The call site is checked
// byte for byte first; on any other build nothing is patched. Included by dxgi.cpp.
//
// dxgi.dll is ARM64X (ARM64EC code), so the wrapper is x86-64 machine code copied next to the game
// (FEX runs it like the game's own): it records rcx, rdx, r8, r9 and stack arguments 5-9, calls the
// allocator with a copy of the frame, and on null calls probe_null (an ARM64EC function, entered
// through its x64 entry thunk). Source: assemble with x86_64-w64-mingw32-clang -c:
//   sub rsp,0x68; lea rax,[rip+args]; mov [rax],rcx; mov [rax+8],rdx; mov [rax+16],r8;
//   mov [rax+24],r9; for k in 0..4: mov r10,[rsp+0x90+8k]; mov [rsp+0x20+8k],r10; mov [rax+32+8k],r10;
//   call [rip+orig]; test rax,rax; jnz 1f; call [rip+nullfn]; xor eax,eax; 1: add rsp,0x68; ret
//   .org 0x1f0: orig .quad, nullfn .quad, args .space 72
#pragma once
#include <windows.h>

#include <cstdint>
#include <cstdio>
#include <cstring>

namespace probe_transient {

const uint8_t kWrapper[] = {0x48, 0x83, 0xec, 0x68, 0x48, 0x8d, 0x05, 0xf5, 0x01, 0x00, 0x00, 0x48, 0x89, 0x08, 0x48, 0x89, 0x50, 0x08, 0x4c, 0x89, 0x40, 0x10, 0x4c, 0x89, 0x48, 0x18, 0x4c, 0x8b, 0x94, 0x24, 0x90, 0x00, 0x00, 0x00, 0x4c, 0x89, 0x54, 0x24, 0x20, 0x4c, 0x89, 0x50, 0x20, 0x4c, 0x8b, 0x94, 0x24, 0x98, 0x00, 0x00, 0x00, 0x4c, 0x89, 0x54, 0x24, 0x28, 0x4c, 0x89, 0x50, 0x28, 0x4c, 0x8b, 0x94, 0x24, 0xa0, 0x00, 0x00, 0x00, 0x4c, 0x89, 0x54, 0x24, 0x30, 0x4c, 0x89, 0x50, 0x30, 0x4c, 0x8b, 0x94, 0x24, 0xa8, 0x00, 0x00, 0x00, 0x4c, 0x89, 0x54, 0x24, 0x38, 0x4c, 0x89, 0x50, 0x38, 0x4c, 0x8b, 0x94, 0x24, 0xb0, 0x00, 0x00, 0x00, 0x4c, 0x89, 0x54, 0x24, 0x40, 0x4c, 0x89, 0x50, 0x40, 0xff, 0x15, 0x7b, 0x01, 0x00, 0x00, 0x48, 0x85, 0xc0, 0x75, 0x08, 0xff, 0x15, 0x78, 0x01, 0x00, 0x00, 0x31, 0xc0, 0x48, 0x83, 0xc4, 0x68, 0xc3};
uint8_t *g_stub = nullptr;

inline void hexdump(const char *label, const void *p, size_t len) {
  if (crash_info::readable(p, len)) crash_info::hex(label, p, len);
}

extern "C" void probe_null() {
  static int n;
  if (n++ > 5) return;
  const uint64_t *a = (const uint64_t *)(g_stub + 0x200);
  char line[400];
  snprintf(line, sizeof(line), "transient probe: allocator returned null: this %llx desc %llx r8 %llx r9 %llx; stack %llx %llx %llx %llx %llx",
           (unsigned long long)a[0], (unsigned long long)a[1], (unsigned long long)a[2], (unsigned long long)a[3],
           (unsigned long long)a[4], (unsigned long long)a[5], (unsigned long long)a[6], (unsigned long long)a[7],
           (unsigned long long)a[8]);
  crash_info::log(line);
  const uint8_t *al = (const uint8_t *)a[0];
  hexdump("allocator", al, 192);
  if (crash_info::readable(al + 0x10, 16)) { // +0x10: the heaps (pointer array), +0x18: their count
    void *const *heaps = *(void *const **)(al + 0x10);
    int count = *(const int *)(al + 0x18);
    for (int i = 0; i < count && i < 12; i++)
      if (crash_info::readable(heaps + i, 8)) {
        snprintf(line, sizeof(line), "heap %d", i);
        hexdump(line, heaps[i], 160);
        const uint8_t *fr = (const uint8_t *)heaps[i] + 0x20; // free ranges: +0 base, +0x24 alignment, +0x40 ranges
        if (crash_info::readable(fr + 0x40, 8)) hexdump("  ranges", *(void *const *)(fr + 0x40), 96);
      }
  }
  hexdump("desc", (const void *)a[1], 96);
}

inline void install() {
  char v[8];
  if (!GetEnvironmentVariableA("D3D12MTL_PROBE_E33_TRANSIENT", v, sizeof(v)) || v[0] != '1') return;
  uint8_t *base = (uint8_t *)GetModuleHandleW(nullptr);
  uint8_t *site = base + 0x29F6CF4;
  if (!crash_info::readable(site, 5) || site[0] != 0xE8) return;
  uint8_t *target = site + 5 + *(int32_t *)(site + 1);
  if (target != base + 0x20A74A0) return;
  for (uintptr_t at = ((uintptr_t)site & ~0xFFFFull) - 0x10000; !g_stub && at > (uintptr_t)site - 0x70000000; at -= 0x10000)
    g_stub = (uint8_t *)VirtualAlloc((void *)at, 4096, MEM_RESERVE | MEM_COMMIT, PAGE_EXECUTE_READWRITE);
  if (!g_stub) return;
  memcpy(g_stub, kWrapper, sizeof(kWrapper));
  *(uint64_t *)(g_stub + 0x1f0) = (uint64_t)(uintptr_t)target;
  *(uint64_t *)(g_stub + 0x1f8) = (uint64_t)(uintptr_t)&probe_null;
  DWORD old;
  if (!VirtualProtect(site, 5, PAGE_EXECUTE_READWRITE, &old)) return;
  *(int32_t *)(site + 1) = (int32_t)(g_stub - (site + 5));
  VirtualProtect(site, 5, old, &old);
  FlushInstructionCache(GetCurrentProcess(), site, 5);
  crash_info::log("transient probe: installed");
}

} // namespace probe_transient
