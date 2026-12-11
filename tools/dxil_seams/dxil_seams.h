// Pure C11 reference seams for dxil_patch container inspectors & core LLVM IR passes.
// SPDX-License-Identifier: LGPL-2.1-or-later
#ifndef DXIL_SEAMS_H
#define DXIL_SEAMS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

int dxil_seam_uses_cull_distance(const uint8_t *code, size_t code_len);
int dxil_seam_uses_i64_atomics(const uint8_t *code, size_t code_len);
int dxil_seam_uses_tex_uav(const uint8_t *code, size_t code_len);
int dxil_seam_uses_typed_buffers(const uint8_t *code, size_t code_len);

int dxil_seam_rewrite_cull(const uint8_t *ir, size_t ir_len,
                           uint8_t *out, size_t out_len,
                           size_t *written);

int dxil_seam_rewrite_const_div(const uint8_t *ir, size_t ir_len,
                                uint8_t *out, size_t out_len,
                                size_t *written);

int dxil_seam_rewrite_ps_returns(const uint8_t *ir, size_t ir_len,
                                 uint8_t *out, size_t out_len,
                                 size_t *written);

#ifdef __cplusplus
}
#endif

#endif // DXIL_SEAMS_H
