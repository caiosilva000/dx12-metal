// SPDX-License-Identifier: LGPL-2.1-or-later
// DXM-FG Next v5.3 — Built-in Apple Silicon Metal 4 Neural Frame Generation Runtime.
// 11 Metal 4 compute kernels, 4,184 B distilled fp16 weights in constant cache, zero external files.
#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "anr_runtime.hpp"

#include <cstdint>
#include <functional>
#include <memory>
#include <string>

namespace d3d12mtl::backend {

struct DxmFgParams {
  uint32_t width;
  uint32_t height;
  uint32_t hw;
  uint32_t hh;
  uint32_t qw;
  uint32_t qh;
  uint32_t depth_rev;
  uint32_t flags;      // bit 0: static HUD lock, bit 1: GPU scene-cut guard, bit 2: Laplacian detail + real-frame blend
  float alpha;         // phase in (0, 1)
  float mv_scale_x;
  float mv_scale_y;
  float hud_thresh;
  uint32_t mv_w;       // active motion rect width (0 -> width)
  uint32_t mv_h;       // active motion rect height (0 -> height)
  uint32_t pad0;
  uint32_t pad1;
};
static_assert(sizeof(DxmFgParams) == 64, "DxmFgParams ABI");

class DxmFgRuntime {
public:
  DxmFgRuntime();
  ~DxmFgRuntime();
  DxmFgRuntime(const DxmFgRuntime &) = delete;
  DxmFgRuntime &operator=(const DxmFgRuntime &) = delete;

  // Initializes pipelines and private GPU textures/buffers for (w, h) and perceptual colorFmt.
  // Registers every allocation through onAdd and releases them through onRemove.
  bool initialize(id<MTLDevice> dev, id<MTL4Compiler> compiler, uint32_t w, uint32_t h,
                  MTLPixelFormat colorFmt,
                  std::function<void(id<MTLAllocation>)> onAdd,
                  std::function<void(id<MTLAllocation>)> onRemove,
                  std::string &error);

  void release();

  uint32_t width() const;
  uint32_t height() const;
  MTLPixelFormat color_format() const;

  void set_frame_slot(unsigned slot);
  void reset_history();
  void swap_history();

  // Current-frame history targets written by anr_import (zero extra history copy) and latest splatted phase motion.
  id<MTLTexture> current_color() const;
  id<MTLTexture> current_depth() const;
  id<MTLTexture> phase_motion() const;

  // Single-encoder pair + 0..3 phase interpolation (phaseCount == 0 primes history via extras.import).
  bool encode_frame(id<MTL4CommandBuffer> cb, id<MTLTexture> motion,
                    float mvScaleX, float mvScaleY, bool depthRev,
                    bool hudLock, float hudThresh,
                    const double *phases, id<MTLTexture> const *outputs, unsigned phaseCount,
                    std::string &error, const anr::FrameExtras &extras = {},
                    uint32_t mvW = 0, uint32_t mvH = 0, bool sceneCutGuard = true,
                    bool detailRestore = true);

  // 32x32-tile (10 stratified taps/tile) UI/Fullscreen-Menu coverage detector (~8 us on Apple Silicon).
  // Writes covered tile count [0..1024] into uint32_t outBuf[slotIndex].
  bool encode_menu_detect(id<MTL4CommandBuffer> cb, id<MTLTexture> uiBack, id<MTLTexture> hudLess,
                          float uiThresh, id<MTLBuffer> outBuf, uint32_t slotIndex,
                          std::string &error);

private:
  struct Impl;
  std::unique_ptr<Impl> impl;
};

} // namespace d3d12mtl::backend
