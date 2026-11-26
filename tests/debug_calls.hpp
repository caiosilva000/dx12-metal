// The d3d12mtl-only export that counts PE->unix transitions. Windows builds look it up at run
// time, so tests link against any d3d12 import library (x86-64 programs use mingw's).
#pragma once
#include <cstdint>
#ifdef _WIN32
static inline uint64_t d3d12mtl_debug_backend_calls(void) {
  static uint64_t (*fn)(void) =
      (uint64_t(*)(void))(void *)GetProcAddress(LoadLibraryA("d3d12.dll"), "d3d12mtl_debug_backend_calls");
  return fn ? fn() : 0;
}
#else
extern "C" uint64_t d3d12mtl_debug_backend_calls(void);
#endif
