// d3d12mtl — Wine PE side glue (d3d12.dll). SPDX-License-Identifier: LGPL-2.1-or-later
//
// Connects the front end's backend_call() to the unix library (d3d12.so) through Wine's
// unix-call mechanism: __wine_init_unix_call() (winecrt0) looks up the .so that belongs to
// this builtin DLL, and every call goes through ntdll's dispatcher. Declarations match Wine's
// include/wine/unixlib.h at the Protium-pinned commit (989127a2).
#include <windows.h>
#include <winternl.h>

#include <cstdint>
#include <cstdio>

#include "d3d12mtl_abi.h"

typedef UINT64 unixlib_handle_t;
extern "C" {
extern unixlib_handle_t __wine_unixlib_handle;                                          // winecrt0
extern NTSTATUS(WINAPI *__wine_unix_call_dispatcher)(unixlib_handle_t, unsigned int, void *); // ntdll
NTSTATUS WINAPI __wine_init_unix_call(void);                                            // winecrt0
}

#ifdef __arm64ec__
// ARM64EC code (the DLL half that x86-64 processes load) must not call the native dispatcher
// directly; winecrt0's helper switches to the native calling convention first
// (include/wine/unixlib.h).
extern "C" NTSTATUS __wine_unix_call_arm64ec(unixlib_handle_t handle, unsigned int code, void *args);
#endif

namespace d3d12mtl {
uint32_t wine_unix_call(uint32_t code, void *params) {
#ifdef __arm64ec__
  return (uint32_t)__wine_unix_call_arm64ec(__wine_unixlib_handle, code, params);
#else
  return (uint32_t)__wine_unix_call_dispatcher(__wine_unixlib_handle, code, params);
#endif
}
} // namespace d3d12mtl

namespace d3d12mtl {
void log_line(const char *text) {
  d3dmtl_log a;
  snprintf(a.text, sizeof(a.text), "%s", text);
  wine_unix_call(D3DMTL_CALL_LOG, &a);
}
} // namespace d3d12mtl

// For dxgi.dll, which has no unix library of its own.
extern "C" void WINAPI d3d12mtl_log_line(const char *text) { d3d12mtl::log_line(text); }

extern "C" BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, LPVOID reserved) {
  if (reason != DLL_PROCESS_ATTACH) return TRUE;
  DisableThreadLibraryCalls(instance);
  // Fails when the DLL is not loaded as a Wine builtin or d3d12.so is missing next to Wine's
  // other unix libraries.
  return __wine_init_unix_call() == 0;
}
