/* d3d12mtl: MetalFX temporal upscaling for D3D12 programs (SPDX-License-Identifier: LGPL-2.1-or-later).
 *
 * A program-side DLL (src/ngx_metalfx: a drop-in nvngx.dll) records a
 * MetalFX upscale into a d3d12mtl command list by calling
 *     list->SetPrivateData(D3DMTL_METALFX_GUID, sizeof(struct d3dmtl_metalfx_params), &params);
 * d3d12mtl's command lists treat that GUID as a command, not as data. On another D3D12
 * implementation the call just stores private data and returns S_OK, so the DLL first checks
 * D3DMTL_METALFX_PROBE: SetPrivateData with it returns D3DMTL_METALFX_PROBE_OK only on d3d12mtl. */
#pragma once
#include <stdint.h>

/* {6d4e2f91-3b7a-4c55-9e1d-0a8f3c2b7d10} */
#define D3DMTL_METALFX_GUID_INIT {0x6d4e2f91, 0x3b7a, 0x4c55, {0x9e, 0x1d, 0x0a, 0x8f, 0x3c, 0x2b, 0x7d, 0x10}}
/* {6d4e2f92-3b7a-4c55-9e1d-0a8f3c2b7d10} */
#define D3DMTL_METALFX_PROBE_INIT {0x6d4e2f92, 0x3b7a, 0x4c55, {0x9e, 0x1d, 0x0a, 0x8f, 0x3c, 0x2b, 0x7d, 0x10}}
#define D3DMTL_METALFX_PROBE_OK ((long)0x00000042)

#define D3DMTL_METALFX_VERSION 1
#define D3DMTL_METALFX_VERSION_2 2
struct ID3D12Resource;
struct d3dmtl_metalfx_params {
  uint32_t version;              /* D3DMTL_METALFX_VERSION (1) or D3DMTL_METALFX_VERSION_2 (2, with subrect offsets) */
  uint32_t flags;                /* D3DMTL_MFX_* (d3d12mtl_abi.h): reset, reversed depth, auto exposure */
  struct ID3D12Resource *color, *depth, *motion, *exposure, *reactive, *output; /* exposure/reactive optional */
  uint32_t render_w, render_h;   /* input content size (may be below the color texture size) */
  uint32_t out_w, out_h;
  float jitter_x, jitter_y;      /* pixels, as FSR takes them */
  float mv_scale_x, mv_scale_y;  /* motion vectors -> pixels */
  float pre_exposure;
  /* Added in D3DMTL_METALFX_VERSION_2 (macOS 27.0+ MetalFX zero-copy subrect offsets). */
  uint32_t color_off_x, color_off_y;
  uint32_t depth_off_x, depth_off_y;
  uint32_t mv_off_x, mv_off_y;
  uint32_t reactive_off_x, reactive_off_y;
  uint32_t out_off_x, out_off_y;
};
#define D3DMTL_METALFX_PARAMS_V1_SIZE __builtin_offsetof(struct d3dmtl_metalfx_params, color_off_x)

/* Frame generation: list->SetPrivateData(D3DMTL_METALFX_FG_GUID, sizeof(struct d3dmtl_metalfx_fg_params), &params)
 * once per frame (the DLSS-G prepare dispatch). */
/* {6d4e2f93-3b7a-4c55-9e1d-0a8f3c2b7d10} */
#define D3DMTL_METALFX_FG_GUID_INIT {0x6d4e2f93, 0x3b7a, 0x4c55, {0x9e, 0x1d, 0x0a, 0x8f, 0x3c, 0x2b, 0x7d, 0x10}}
struct d3dmtl_metalfx_fg_params {
  uint32_t version;              /* D3DMTL_METALFX_VERSION */
  uint32_t flags;                /* D3DMTL_MFX_RESET, D3DMTL_MFX_DEPTH_REVERSED, D3DMTL_MFX_FG_ENABLED */
  struct ID3D12Resource *depth, *motion, *hudless;
  uint32_t render_w, render_h;
  float jitter_x, jitter_y, mv_scale_x, mv_scale_y;
  float frame_time_ms, near_plane, far_plane, fov_y; /* fov in radians */
};

/* DLSS ray reconstruction: list->SetPrivateData(D3DMTL_METALFX_DENOISE_GUID, sizeof(struct d3dmtl_metalfx_denoise_params), &params)
 * records a MetalFX temporal denoised scale (MTL4FXTemporalDenoisedScaler). */
/* {6d4e2f95-3b7a-4c55-9e1d-0a8f3c2b7d10} */
#define D3DMTL_METALFX_DENOISE_GUID_INIT {0x6d4e2f95, 0x3b7a, 0x4c55, {0x9e, 0x1d, 0x0a, 0x8f, 0x3c, 0x2b, 0x7d, 0x10}}
struct d3dmtl_metalfx_denoise_params {
  uint32_t version;              /* D3DMTL_METALFX_VERSION */
  uint32_t flags;                /* D3DMTL_MFX_* */
  struct ID3D12Resource *color, *depth, *motion, *diffuse_albedo, *specular_albedo, *normal, *roughness, *exposure,
      *reactive, *output;        /* exposure / reactive optional */
  uint32_t render_w, render_h, out_w, out_h;
  float jitter_x, jitter_y, mv_scale_x, mv_scale_y, pre_exposure;
  float world_to_view[16], view_to_clip[16]; /* column-major */
  /* Optional MetalFX 4 Temporal Denoised Scaler masks (all nullable). */
  struct ID3D12Resource *specular_hit_distance, *denoise_strength_mask, *transparency_overlay;
};
