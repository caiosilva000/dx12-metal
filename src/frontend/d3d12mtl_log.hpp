// d3d12mtl — SPDX-License-Identifier: LGPL-2.1-or-later
#pragma once
#include <cstdarg>
#include <cstdio>
#include <cstdlib>

namespace d3d12mtl {
inline bool log_enabled() {
  static const bool on = std::getenv("D3D12MTL_LOG") != nullptr;
  return on;
}
// Writes one line. Under Wine it goes through the unix side: a GUI game's stderr goes nowhere,
// the unix process's stderr reaches the launcher's log. Defined in pe_main.cpp / device.cpp,
// and in dxgi.dll by forwarding to d3d12.dll.
void log_line(const char *text);
inline void log_printf(const char *prefix, const char *fmt, ...) {
  char buf[1000];
  int n = snprintf(buf, sizeof(buf), "%s", prefix);
  va_list ap;
  va_start(ap, fmt);
  if (n >= 0 && n < (int)sizeof(buf)) vsnprintf(buf + n, sizeof(buf) - n, fmt, ap);
  va_end(ap);
  log_line(buf);
}
} // namespace d3d12mtl

#define D3D12MTL_LOG(...)                                                                          \
  do {                                                                                             \
    if (::d3d12mtl::log_enabled()) ::d3d12mtl::log_printf("d3d12mtl: ", __VA_ARGS__);            \
  } while (0)

#define D3D12MTL_ERR(...) ::d3d12mtl::log_printf("d3d12mtl error: ", __VA_ARGS__)

// Called by every generated stub: prints once per method, always (unimplemented calls are the
// first thing to look for when a game misbehaves).
#define D3D12MTL_STUB()                                                                            \
  do {                                                                                             \
    static bool once_;                                                                             \
    if (!once_) {                                                                                  \
      once_ = true;                                                                                \
      ::d3d12mtl::log_printf("d3d12mtl stub: ", "%s", __PRETTY_FUNCTION__);                      \
    }                                                                                              \
  } while (0)
