// d3d12mtl — SPDX-License-Identifier: LGPL-2.1-or-later
#pragma once
#include <cstdio>
#include <cstdlib>

namespace d3d12mtl {
inline bool log_enabled() {
  static const bool on = std::getenv("D3D12MTL_LOG") != nullptr;
  return on;
}
} // namespace d3d12mtl

#define D3D12MTL_LOG(...)                                                                          \
  do {                                                                                             \
    if (::d3d12mtl::log_enabled()) {                                                               \
      std::fprintf(stderr, "d3d12mtl: " __VA_ARGS__);                                              \
      std::fputc('\n', stderr);                                                                    \
    }                                                                                              \
  } while (0)

#define D3D12MTL_ERR(...)                                                                          \
  do {                                                                                             \
    std::fprintf(stderr, "d3d12mtl error: " __VA_ARGS__);                                          \
    std::fputc('\n', stderr);                                                                      \
  } while (0)

// Called by every generated stub: prints once per method, always (unimplemented calls are the
// first thing to look for when a game misbehaves).
#define D3D12MTL_STUB()                                                                            \
  do {                                                                                             \
    static bool once_;                                                                             \
    if (!once_) {                                                                                  \
      once_ = true;                                                                                \
      std::fprintf(stderr, "d3d12mtl stub: %s\n", __PRETTY_FUNCTION__);                            \
    }                                                                                              \
  } while (0)
