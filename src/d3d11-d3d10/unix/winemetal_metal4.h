/*
 * d3d11-d3d10: Metal 4 backend for winemetal.so (Direct3D 11 / 10 -> Metal 4, derived from 3Shain/dxmt, LGPL-2.1+).
 *
 * winemetal_unix.c keeps its Metal 3 code. When Metal 4 is enabled (macOS 26+, a GPU that supports it, and
 * DXMT_METAL4 not "0") the command queue, command buffer and encoder entry points of winemetal_unix.c hand over to the
 * functions below, which return wrapper objects (DXMTM4Queue, DXMTM4CommandBuffer, DXMTM4RenderEncoder,
 * DXMTM4ComputeEncoder). The wrappers are ordinary Objective-C objects, so the unixcalls that retain, release and set
 * labels on handles keep working on them unchanged.
 *
 * Design points (see README.md):
 *  - one global MTLResidencySet per device holds every long-lived buffer, texture, heap and indirect command buffer;
 *    drawables go into a transient per-command-buffer set, so they are never kept alive;
 *  - Metal 4 has no implicit hazard tracking: a barrier opens every encoder, and fences/barriers DXMT encodes are
 *    translated to encoder barriers and fences;
 *  - buffer/texture binds go through MTL4ArgumentTables, setBytes through a bump buffer owned by the command allocator.
 */
#ifndef DXMT_WINEMETAL_METAL4_H
#define DXMT_WINEMETAL_METAL4_H

#import <Metal/Metal.h>
#include <stdbool.h>
#include <stdint.h>

struct wmtcmd_base;
struct WMTRenderPassInfo;
struct WMTComputePipelineInfo;
struct WMTRenderPipelineInfo;
struct WMTMeshRenderPipelineInfo;
struct WMTTileRenderPipelineInfo;

#ifdef __cplusplus
extern "C" {
#endif

bool dxmt_m4_enabled(id<MTLDevice> device);
bool dxmt_m4_post_wanted(void);

/* classification of handles */
bool dxmt_m4_is_queue(id obj);
bool dxmt_m4_is_cmdbuf(id obj);
bool dxmt_m4_is_encoder(id obj);

/* residency */
void dxmt_m4_register(id<MTLDevice> device, id allocation);
/* call before releasing a handle: if it is a registered allocation about to die, it leaves the residency set first */
void dxmt_m4_before_release(id obj);
void dxmt_m4_queue_add_residency_set(id queue, id set);

/* queue + command buffer */
id dxmt_m4_new_queue(id<MTLDevice> device);
id dxmt_m4_queue_command_buffer(id queue);
void dxmt_m4_cb_commit(id cb);
void dxmt_m4_cb_wait_until_completed(id cb);
uint64_t dxmt_m4_cb_status(id cb);
id dxmt_m4_cb_error(id cb);
uint64_t dxmt_m4_cb_property(id cb, uint64_t which);
void dxmt_m4_cb_encode_signal(id cb, id event, uint64_t value);
void dxmt_m4_cb_encode_wait(id cb, id event, uint64_t value);
void dxmt_m4_cb_present(id cb, id drawable, double after, bool has_after);

/* encoders */
id dxmt_m4_cb_render_encoder(id cb, const struct WMTRenderPassInfo *info);
id dxmt_m4_cb_compute_encoder(id cb, bool concurrent);
id dxmt_m4_cb_blit_encoder_with_samples(id cb, const void *attachments, uint64_t count);
void dxmt_m4_encoder_end(id enc);
void dxmt_m4_render_encode(id enc, const struct wmtcmd_base *head);
void dxmt_m4_compute_encode(id enc, const struct wmtcmd_base *head);
void dxmt_m4_blit_encode(id enc, const struct wmtcmd_base *head);

/* MetalFX 4 */
id dxmt_m4_new_temporal_scaler(id<MTLDevice> device, id desc);
id dxmt_m4_new_spatial_scaler(id<MTLDevice> device, id desc);
void dxmt_m4_cb_encode_scaler(id cb, id scaler);

/* timestamps */
id dxmt_m4_new_timestamp_heap(id<MTLDevice> device, uint64_t count);

/* libraries, pipelines, archives: compiled by an MTL4Compiler; MTLFunctions remember where they came from */
void dxmt_m4_tag_function(id fn, id<MTLLibrary> library, NSString *name, MTLFunctionConstantValues *constants);
id dxmt_m4_new_library_with_source(id<MTLDevice> device, NSString *source, MTLCompileOptions *options, NSError **err);
id dxmt_m4_new_binary_archive(id<MTLDevice> device, NSURL *url, NSError **err);
bool dxmt_m4_is_archive(id obj);
bool dxmt_m4_archive_serialize(id archive, NSURL *url, NSError **err);
id dxmt_m4_new_compute_pso(id<MTLDevice> device, const struct WMTComputePipelineInfo *info, NSError **err);
/* *fallback_m3 is set when the pipeline needs something Metal 4 pipelines cannot express (caller then uses Metal 3) */
id dxmt_m4_new_render_pso(id<MTLDevice> device, const struct WMTRenderPipelineInfo *info, NSError **err, bool *fallback_m3);
id dxmt_m4_new_mesh_pso(id<MTLDevice> device, const struct WMTMeshRenderPipelineInfo *info, NSError **err, bool *fallback_m3);
id dxmt_m4_new_tile_pso(id<MTLDevice> device, const struct WMTTileRenderPipelineInfo *info, NSError **err);

/* diagnostics for the tests */
void dxmt_m4_get_stats(uint64_t *queue_barriers, uint64_t *stage_all_barriers, uint64_t *m4_psos_compiled);
void dxmt_m4_reset_stats(void);

#ifdef __cplusplus
}
#endif

#endif
