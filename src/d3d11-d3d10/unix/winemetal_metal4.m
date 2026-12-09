#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <os/lock.h>
#include <dispatch/dispatch.h>
#include <stdlib.h>
#include <string.h>

#define WINEMETAL_API
#include "../winemetal_thunks.h"
#include "../airconv_thunks.h"
#include "winemetal_metal4.h"
#include "tessera_post.h"
#include "../../common/metal4_safety.h"

#define DXMT_M4_BUMP_SIZE (4u << 20)
#define DXMT_M4_ALL_BARRIER_STAGES MTLStageAll
#define DXMT_M4_HAZARD_CAP 512
#define DXMT_M4_PENDING_CAP 64

extern MTLPixelFormat to_metal_pixel_format(enum WMTPixelFormat format);

static _Atomic uint64_t g_stat_barriers, g_stat_all_barriers, g_stat_psos;

void
dxmt_m4_get_stats(uint64_t *queue_barriers, uint64_t *stage_all_barriers, uint64_t *m4_psos_compiled) {
  if (queue_barriers)
    *queue_barriers = g_stat_barriers;
  if (stage_all_barriers)
    *stage_all_barriers = g_stat_all_barriers;
  if (m4_psos_compiled)
    *m4_psos_compiled = g_stat_psos;
}

void
dxmt_m4_reset_stats(void) {
  g_stat_barriers = 0;
  g_stat_all_barriers = 0;
  g_stat_psos = 0;
}

/* ------------------------------------------------------------------------------------------------------------- */
/* per device state and residency                                                                                  */
/* ------------------------------------------------------------------------------------------------------------- */

@interface DXMTM4State : NSObject {
@public
  id<MTLDevice> device;
  id<MTL4Compiler> compiler;
  id<MTLResidencySet> residency;
  os_unfair_lock lock;
  BOOL dirty;
  id queues[64]; /* live queues of this device (not retained) */
  unsigned nqueues;
}
@end

@implementation DXMTM4State
- (void)dealloc {
  [compiler release];
  [residency release];
  [device release];
  [super dealloc];
}
@end

static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;
static void dxmt_m4_forget_in_queue(id queue, const void *key);
static NSMapTable *g_states;     /* device -> DXMTM4State */
static NSMapTable *g_registered; /* allocation -> DXMTM4State (not retained) */

static DXMTM4State *
dxmt_m4_state(id<MTLDevice> device) {
  os_unfair_lock_lock(&g_lock);
  if (!g_states) {
    g_states = [[NSMapTable alloc] initWithKeyOptions:NSPointerFunctionsOpaquePersonality | NSPointerFunctionsOpaqueMemory
                                         valueOptions:NSPointerFunctionsStrongMemory
                                             capacity:4];
    g_registered = [[NSMapTable alloc] initWithKeyOptions:NSPointerFunctionsOpaquePersonality | NSPointerFunctionsOpaqueMemory
                                             valueOptions:NSPointerFunctionsOpaquePersonality | NSPointerFunctionsOpaqueMemory
                                                 capacity:1024];
  }
  DXMTM4State *s = [g_states objectForKey:(id)device];
  if (!s) {
    tessera_cleanup_metal_archive_usage_db();
    s = [[DXMTM4State alloc] init];
    s->device = [device retain];
    s->lock = OS_UNFAIR_LOCK_INIT;
    MTL4CompilerDescriptor *cd = [[MTL4CompilerDescriptor alloc] init];
    NSError *err = nil;
    s->compiler = [device newCompilerWithDescriptor:cd error:&err];
    [cd release];
    MTLResidencySetDescriptor *rd = [[MTLResidencySetDescriptor alloc] init];
    rd.initialCapacity = 1024;
    s->residency = [device newResidencySetWithDescriptor:rd error:&err];
    [rd release];
    [g_states setObject:s forKey:(id)device];
    [s release];
  }
  os_unfair_lock_unlock(&g_lock);
  return s;
}

bool
dxmt_m4_enabled(id<MTLDevice> device) {
  static int env = -1;
  if (env < 0) {
    const char *v = getenv("DXMT_METAL4");
    env = !(v && v[0] == '0');
  }
  if (!env || !device)
    return false;
  if (@available(macOS 26.0, *)) {
    return [device supportsFamily:MTLGPUFamilyMetal4];
  }
  return false;
}

bool
dxmt_m4_post_wanted(void) {
  static int wanted = -1;
  if (wanted < 0) {
    const char *vars[] = {
      "TESSERA_D3D11_POST", "TESSERA_POST_UPSCALE", "D3D12MTL_UPSCALE",
      "TESSERA_POST_FG", "D3D12MTL_FG_FORCE", "TESSERA_POST_AA", "D3D12MTL_AA",
      "TESSERA_POST_HDR", "TESSERA_POST_PROBE",
    };
    wanted = 0;
    for (unsigned i = 0; i < sizeof(vars) / sizeof(vars[0]); i++) {
      const char *v = getenv(vars[i]);
      if (v && atof(v) > 0.0) {
        wanted = 1;
        break;
      }
    }
  }
  return wanted != 0;
}

@interface DXMTM4PostEntry : NSObject {
@public
  TesseraPost *post;
  id<MTLTexture> snap[3];
  unsigned snap_idx;
}
@end

@implementation DXMTM4PostEntry
- (void)dealloc {
  if (post) {
    tessera_post_destroy(post);
    post = NULL;
  }
  for (int i = 0; i < 3; i++)
    [snap[i] release];
  [super dealloc];
}
@end

static os_unfair_lock g_post_lock = OS_UNFAIR_LOCK_INIT;
static NSMapTable *g_post_entries;

static DXMTM4PostEntry *
dxmt_m4_post_entry_for(id<MTLDevice> device, CAMetalLayer *layer) {
  if (!device || !layer)
    return nil;
  os_unfair_lock_lock(&g_post_lock);
  if (!g_post_entries) {
    g_post_entries = [[NSMapTable alloc]
        initWithKeyOptions:NSPointerFunctionsOpaquePersonality | NSPointerFunctionsOpaqueMemory
              valueOptions:NSPointerFunctionsStrongMemory
                  capacity:4];
  }
  DXMTM4PostEntry *e = [g_post_entries objectForKey:layer];
  if (!e) {
    e = [[DXMTM4PostEntry alloc] init];
    TesseraPostConfig cfg;
    tessera_post_config_from_env(&cfg);
    cfg.api_label = "D3D11";
    cfg.shared_compiler = (void *)dxmt_m4_state(device)->compiler;
    e->post = tessera_post_create(device, layer, &cfg);
    if (e->post) {
      [g_post_entries setObject:e forKey:layer];
    }
    [e release];
    e = [g_post_entries objectForKey:layer];
  }
  [e retain];
  os_unfair_lock_unlock(&g_post_lock);
  return [e autorelease];
}

void
dxmt_m4_register(id<MTLDevice> device, id allocation) {
  if (!allocation || !dxmt_m4_enabled(device))
    return;
  DXMTM4State *s = dxmt_m4_state(device);
  os_unfair_lock_lock(&g_lock);
  BOOL already = [g_registered objectForKey:allocation] != nil;
  if (!already)
    [g_registered setObject:(id)s forKey:allocation];
  os_unfair_lock_unlock(&g_lock);
  if (already)
    return;
  os_unfair_lock_lock(&s->lock);
  [s->residency addAllocation:(id<MTLAllocation>)allocation];
  s->dirty = YES;
  os_unfair_lock_unlock(&s->lock);
}

void
dxmt_m4_before_release(id obj) {
  if (!g_registered || !obj)
    return;
  os_unfair_lock_lock(&g_lock);
  DXMTM4State *s = [g_registered objectForKey:obj];
  /* the residency set holds one reference and the caller holds the last other one */
  BOOL last = s && [obj retainCount] <= 2;
  if (last)
    [g_registered removeObjectForKey:obj];
  os_unfair_lock_unlock(&g_lock);
  if (!last)
    return;
  os_unfair_lock_lock(&s->lock);
  [s->residency removeAllocation:(id<MTLAllocation>)obj];
  s->dirty = YES;
  for (unsigned i = 0; i < s->nqueues; i++)
    dxmt_m4_forget_in_queue(s->queues[i], (const void *)obj);
  os_unfair_lock_unlock(&s->lock);
}

static void
dxmt_m4_commit_residency(DXMTM4State *s) {
  os_unfair_lock_lock(&s->lock);
  if (s->dirty) {
    [s->residency commit];
    s->dirty = NO;
  }
  os_unfair_lock_unlock(&s->lock);
}

/* ------------------------------------------------------------------------------------------------------------- */
/* queue                                                                                                           */
/* ------------------------------------------------------------------------------------------------------------- */

@interface DXMTM4Slot : NSObject {
@public
  id<MTL4CommandAllocator> allocator;
  id<MTLBuffer> bump;
  uint8_t *bump_ptr;
  uint64_t done_value;
  double last_used_t;
  NSMutableArray *extra; /* overflow bump buffers */
  id<MTL4ArgumentTable> vertex_table, fragment_table, object_table, mesh_table, compute_table;
}
@end

@implementation DXMTM4Slot
- (void)dealloc {
  [allocator release];
  [bump release];
  [extra release];
  [vertex_table release];
  [fragment_table release];
  [object_table release];
  [mesh_table release];
  [compute_table release];
  [super dealloc];
}
@end

struct dxmt_m4_hazard {
  const void *key;
  MTLStages ws, rs;
};

/* what one encoder has waited for and touched so far */
struct dxmt_m4_track {
  struct {
    const void *key;
    MTLStages ws, rs;
  } a[DXMT_M4_PENDING_CAP];
  unsigned n;
  MTLStages ovf_w, ovf_r;
  struct {
    MTLStages before, waited;
  } w[8];
  unsigned nw;
  /* accesses this encoder already accounted for, so repeated binds cost nothing */
  struct {
    id res;
    MTLStages before;
    BOOL write;
  } seen[32];
};

@interface DXMTM4Queue : NSObject {
@public
  id<MTLDevice> device;
  id<MTL4CommandQueue> queue;
  DXMTM4State *state;
  id<MTLSharedEvent> recycle;
  id<MTLSharedEvent> order; /* orders MetalFX passes (which encode their own encoders) against surrounding work */
  uint64_t order_value;
  uint64_t next_value;
  os_unfair_lock lock;
  NSMutableArray *pool;
  /* Metal 4 tracks no hazards: this table remembers, per hazard-tracked resource, which stages wrote / read it */
  os_unfair_lock hazard_lock;
  struct dxmt_m4_hazard hz[DXMT_M4_HAZARD_CAP];
  unsigned hz_count;
  MTLStages ovf_w, ovf_r;
  _Atomic int inflight;  /* committed segments the GPU has not finished */
  _Atomic int open_cbs;  /* command buffers created and not yet committed */
}
- (DXMTM4Slot *)acquireSlot;
- (void)returnSlot:(DXMTM4Slot *)slot value:(uint64_t)value;
- (MTLStages)hazardStagesForKey:(const void *)key write:(BOOL)write;
- (void)commitPending:(struct dxmt_m4_track *)t;
- (void)clearHazards;
- (void)forgetKey:(const void *)key;
@end

@implementation DXMTM4Queue
- (void)dealloc {
  os_unfair_lock_lock(&state->lock);
  for (unsigned i = 0; i < state->nqueues; i++)
    if (state->queues[i] == self) {
      state->queues[i] = state->queues[--state->nqueues];
      break;
    }
  os_unfair_lock_unlock(&state->lock);
  [pool release];
  [recycle release];
  [order release];
  [queue release];
  [state release];
  [device release];
  [super dealloc];
}

/* open addressing, no deletion; must be called with hazard_lock held */
static struct dxmt_m4_hazard *
hz_find(DXMTM4Queue *q, const void *key, BOOL insert) {
  unsigned i = (unsigned)(((uintptr_t)key >> 4) * 2654435761u) & (DXMT_M4_HAZARD_CAP - 1);
  for (unsigned n = 0; n < DXMT_M4_HAZARD_CAP; n++, i = (i + 1) & (DXMT_M4_HAZARD_CAP - 1)) {
    if (q->hz[i].key == key)
      return &q->hz[i];
    if (!q->hz[i].key) {
      if (!insert)
        return NULL;
      q->hz[i].key = key;
      q->hz_count++;
      return &q->hz[i];
    }
  }
  return NULL;
}

- (MTLStages)hazardStagesForKey:(const void *)key write:(BOOL)write {
  os_unfair_lock_lock(&hazard_lock);
  MTLStages s = ovf_w | (write ? ovf_r : 0);
  struct dxmt_m4_hazard *h = hz_count ? hz_find(self, key, NO) : NULL;
  if (h)
    s |= h->ws | (write ? h->rs : 0);
  os_unfair_lock_unlock(&hazard_lock);
  return s;
}

/* the encoder is finished: its accesses become the new hazard state. A write is ordered after everything that came
   before it (the encoder waited), so it replaces the older stages; a pure read only adds to them. */
- (void)commitPending:(struct dxmt_m4_track *)t {
  os_unfair_lock_lock(&hazard_lock);
  ovf_w |= t->ovf_w;
  ovf_r |= t->ovf_r;
  for (unsigned i = 0; i < t->n; i++) {
    struct dxmt_m4_hazard *h = hz_find(self, t->a[i].key, YES);
    if (!h) {
      ovf_w |= t->a[i].ws;
      ovf_r |= t->a[i].rs;
      continue;
    }
    if (t->a[i].ws) {
      h->ws = t->a[i].ws;
      h->rs = t->a[i].rs;
    } else {
      h->rs |= t->a[i].rs;
    }
  }
  if (hz_count > DXMT_M4_HAZARD_CAP * 3 / 4) {
    for (unsigned i = 0; i < DXMT_M4_HAZARD_CAP; i++) {
      ovf_w |= hz[i].ws;
      ovf_r |= hz[i].rs;
    }
    memset(hz, 0, sizeof(hz));
    hz_count = 0;
  }
  os_unfair_lock_unlock(&hazard_lock);
}

- (void)clearHazards {
  os_unfair_lock_lock(&hazard_lock);
  memset(hz, 0, sizeof(hz));
  hz_count = 0;
  ovf_w = ovf_r = 0;
  os_unfair_lock_unlock(&hazard_lock);
}

- (void)forgetKey:(const void *)key {
  os_unfair_lock_lock(&hazard_lock);
  struct dxmt_m4_hazard *h = hz_count ? hz_find(self, key, NO) : NULL;
  if (h)
    h->ws = h->rs = 0;
  os_unfair_lock_unlock(&hazard_lock);
}

- (DXMTM4Slot *)acquireSlot {
  DXMTM4Slot *slot = nil;
  os_unfair_lock_lock(&lock);
  uint64_t signaled = recycle.signaledValue;
  /* UMA-01: reverse MRU scan keeps 1-2 hot slots reused while loading-burst slots age out. */
  for (NSUInteger i = pool.count; i-- > 0;) {
    DXMTM4Slot *s = pool[i];
    if (s->done_value <= signaled) {
      slot = [s retain];
      [pool removeObjectAtIndex:i];
      break;
    }
  }
  os_unfair_lock_unlock(&lock);
  if (slot) {
    if (slot->allocator.allocatedSize > (16u << 20)) {
      [slot->allocator release];
      slot->allocator = [device newCommandAllocator];
    } else {
      [slot->allocator reset];
    }
    [slot->extra removeAllObjects];
    return [slot autorelease];
  }
  slot = [[DXMTM4Slot alloc] init];
  slot->allocator = [device newCommandAllocator];
  slot->bump = [device newBufferWithLength:DXMT_M4_BUMP_SIZE options:MTLResourceStorageModeShared];
  slot->bump_ptr = [slot->bump contents];
  slot->extra = [[NSMutableArray alloc] init];
  os_unfair_lock_lock(&state->lock);
  [state->residency addAllocation:slot->bump];
  state->dirty = YES;
  os_unfair_lock_unlock(&state->lock);
  return [slot autorelease];
}

- (void)returnSlot:(DXMTM4Slot *)slot value:(uint64_t)value {
  const double now = CACurrentMediaTime();
  slot->done_value = value;
  slot->last_used_t = now;
  NSMutableArray *evict = nil;
  os_unfair_lock_lock(&lock);
  [pool addObject:slot];
  /* UMA-01: reclaim finished cold slots (>10 s idle, keeping >=2 warm) to return 4 MB bumps + allocators to OS. */
  if (pool.count > 2) {
    uint64_t signaled = recycle.signaledValue;
    NSUInteger keep = 0;
    for (NSUInteger i = pool.count; i-- > 0;) {
      DXMTM4Slot *s = pool[i];
      if (s->done_value > signaled)
        continue;
      if (keep < 2 || (now - s->last_used_t) < 10.0) {
        keep++;
      } else {
        if (!evict)
          evict = [[NSMutableArray alloc] init];
        [evict addObject:s];
        [pool removeObjectAtIndex:i];
      }
    }
  }
  os_unfair_lock_unlock(&lock);
  if (evict) {
    os_unfair_lock_lock(&state->lock);
    for (DXMTM4Slot *s in evict) {
      if (s->bump) {
        [state->residency removeAllocation:s->bump];
        state->dirty = YES;
      }
    }
    os_unfair_lock_unlock(&state->lock);
    [evict release];
  }
}
@end

/* ------------------------------------------------------------------------------------------------------------- */
/* command buffer                                                                                                  */
/* ------------------------------------------------------------------------------------------------------------- */

static void
dxmt_m4_forget_in_queue(id queue, const void *key) {
  [(DXMTM4Queue *)queue forgetKey:key];
}

/* the resource whose hazards an access to `res` falls under; NULL for resources DXMT synchronizes with fences */
static const void *
tracked_root(id res) {
  if (!res)
    return NULL;
  id<MTLResource> r = (id<MTLResource>)res;
  if ([r hazardTrackingMode] == MTLHazardTrackingModeUntracked || [r heap])
    return NULL;
  if ([res conformsToProtocol:@protocol(MTLTexture)]) {
    id<MTLTexture> t = (id<MTLTexture>)res;
    while ([t parentTexture])
      t = [t parentTexture];
    if ([t buffer])
      return (const void *)[t buffer];
    return (const void *)t;
  }
  return (const void *)res;
}

static MTLStages *
track_waited(struct dxmt_m4_track *t, MTLStages before) {
  for (unsigned i = 0; i < t->nw; i++)
    if (t->w[i].before == before)
      return &t->w[i].waited;
  if (t->nw == 8)
    return &t->w[7].waited; /* cannot happen: there are fewer than 8 stages we use */
  t->w[t->nw].before = before;
  t->w[t->nw].waited = 0;
  return &t->w[t->nw++].waited;
}

/* an access to `res` at stage `before` by the encoder: wait only for the stages that touched it, only if not yet waited */
static void
track_access(DXMTM4Queue *q, id<MTL4CommandEncoder> enc, struct dxmt_m4_track *t, id res, MTLStages before,
             BOOL write) {
  if (!before)
    return;
  unsigned slot = (unsigned)(((uintptr_t)res >> 4) ^ before) & 31;
  if (t->seen[slot].res == res && t->seen[slot].before == before && t->seen[slot].write >= write)
    return;
  t->seen[slot].res = res;
  t->seen[slot].before = before;
  t->seen[slot].write = write;
  const void *key = tracked_root(res);
  if (!key)
    return;
  MTLStages needed = [q hazardStagesForKey:key write:write];
  MTLStages *waited = track_waited(t, before);
  MTLStages missing = needed & ~*waited;
  if (missing) {
    [enc barrierAfterQueueStages:missing beforeStages:before visibilityOptions:MTL4VisibilityOptionDevice];
    *waited |= missing;
    g_stat_barriers++;
    if (missing == MTLStageAll || before == MTLStageAll)
      g_stat_all_barriers++;
  }
  for (unsigned i = 0; i < t->n; i++)
    if (t->a[i].key == key) {
      if (write)
        t->a[i].ws |= before;
      else
        t->a[i].rs |= before;
      return;
    }
  if (t->n < DXMT_M4_PENDING_CAP) {
    t->a[t->n].key = key;
    t->a[t->n].ws = write ? before : 0;
    t->a[t->n].rs = write ? 0 : before;
    t->n++;
  } else {
    if (write)
      t->ovf_w |= before;
    else
      t->ovf_r |= before;
  }
}

/* ------------------------------------------------------------------------------------------------------------- */
/* command buffer                                                                                                  */
/* ------------------------------------------------------------------------------------------------------------- */

struct dxmt_event_op {
  id<MTLEvent> event;
  uint64_t value;
};

struct dxmt_present_op {
  id<MTLDrawable> drawable;
  double after;
  bool has_after;
};

@interface DXMTM4CommandBuffer : NSObject {
@public
  DXMTM4Queue *queue;
  DXMTM4Slot *slot;
  id<MTL4CommandBuffer> cb;
  size_t bump_offset;
  BOOL had_segment;
  BOOL idle_checked;
  BOOL segment_has_work;
  BOOL committed;
  BOOL open;
  id<MTLResidencySet> transient;
  NSMutableArray *waits;   /* NSArray of {event,value} boxed as NSValue */
  NSMutableArray *signals;
  NSMutableArray *presents;
  dispatch_group_t group;
  os_unfair_lock lock;
  MTLCommandBufferStatus status;
  double gpu_start, gpu_end;
  NSError *error;
  int outstanding;
}
- (void)releaseTransientLocked;
- (instancetype)initWithQueue:(DXMTM4Queue *)q;
- (void)beginSegment;
- (void)closeSegment:(BOOL)final;
- (void)prepareEncoder;
- (MTLGPUAddress)bumpAllocate:(const void *)bytes length:(size_t)length;
- (void)makeResident:(id)allocation;
@end

@implementation DXMTM4CommandBuffer
- (instancetype)initWithQueue:(DXMTM4Queue *)q {
  self = [super init];
  queue = [q retain];
  slot = [[q acquireSlot] retain];
  cb = [q->device newCommandBuffer];
  waits = [[NSMutableArray alloc] init];
  signals = [[NSMutableArray alloc] init];
  presents = [[NSMutableArray alloc] init];
  group = dispatch_group_create();
  lock = OS_UNFAIR_LOCK_INIT;
  status = MTLCommandBufferStatusNotEnqueued;
  atomic_fetch_add(&queue->open_cbs, 1);
  [self beginSegment];
  return self;
}

- (void)dealloc {
  if (open)
    [cb endCommandBuffer];
  if (!committed) {
    [queue returnSlot:slot value:0];
    atomic_fetch_sub(&queue->open_cbs, 1);
  }
  [transient release];
  [waits release];
  [signals release];
  [presents release];
  [error release];
  [cb release];
  [slot release];
  [queue release];
  dispatch_release(group);
  [super dealloc];
}

/* the transient residency set (drawables) dies with the last segment, never later: swapchains must get their drawables back */
- (void)releaseTransientLocked {
  if (committed && outstanding == 0 && transient) {
    [transient release];
    transient = nil;
  }
}

- (void)beginSegment {
  [cb beginCommandBufferWithAllocator:slot->allocator];
  open = YES;
  segment_has_work = NO;
}

- (void)makeResident:(id)allocation {
  if (!allocation)
    return;
  if (!transient) {
    MTLResidencySetDescriptor *rd = [[MTLResidencySetDescriptor alloc] init];
    rd.initialCapacity = 16;
    NSError *err = nil;
    transient = [queue->device newResidencySetWithDescriptor:rd error:&err];
    [rd release];
  }
  [transient addAllocation:(id<MTLAllocation>)allocation];
}

- (MTLGPUAddress)bumpAllocate:(const void *)bytes length:(size_t)length {
  size_t aligned = (bump_offset + 15) & ~(size_t)15;
  if (aligned + length <= DXMT_M4_BUMP_SIZE) {
    memcpy(slot->bump_ptr + aligned, bytes, length);
    bump_offset = aligned + length;
    return [slot->bump gpuAddress] + aligned;
  }
  size_t size = length < DXMT_M4_BUMP_SIZE ? DXMT_M4_BUMP_SIZE : length;
  id<MTLBuffer> extra = [queue->device newBufferWithLength:size options:MTLResourceStorageModeShared];
  memcpy([extra contents], bytes, length);
  [slot->extra addObject:extra];
  [self makeResident:extra];
  [extra release];
  return [extra gpuAddress];
}

/* Metal 4 does not track hazards between passes: encoders wait for exactly what they touch (see track_access) */
- (void)prepareEncoder {
  if (!open)
    [self beginSegment];
  if (signals.count)
    [self closeSegment:NO]; /* a signal must not be followed by more work in the same segment */
  if (!open)
    [self beginSegment];
  segment_has_work = YES;
  /* nothing in flight and nobody else encoding on this queue: every old hazard has resolved */
  if (!idle_checked) {
    idle_checked = YES;
    if (!had_segment && atomic_load(&queue->inflight) == 0 && atomic_load(&queue->open_cbs) == 1)
      [queue clearHazards];
  }
}

- (void)closeSegment:(BOOL)final {
  if (!open)
    return;
  tessera_qos_promote_thread("d3d11-submit");
  DXMTM4State *state = queue->state;

  struct dxmt_post_pending {
    DXMTM4PostEntry *entry;
    id<MTLTexture> snap;
    id<MTLDrawable> drawable;
    CAMetalLayer *layer;
    TesseraColorSpace cs;
    CGSize orig_size;
  };
  struct dxmt_post_pending post_ops[4];
  unsigned post_count = 0;
  BOOL post_handled[4] = {NO, NO, NO, NO};
  if (final && presents.count > 0 && dxmt_m4_post_wanted()) {
    NSUInteger n = presents.count < 4 ? presents.count : 4;
    for (NSUInteger i = 0; i < n; i++) {
      struct dxmt_present_op op;
      [presents[i] getValue:&op];
      if (![op.drawable conformsToProtocol:@protocol(CAMetalDrawable)])
        continue;
      id<CAMetalDrawable> cd = (id<CAMetalDrawable>)op.drawable;
      CAMetalLayer *layer = cd.layer;
      id<MTLTexture> dtex = cd.texture;
      if (!layer || !dtex || layer.framebufferOnly)
        continue;
      DXMTM4PostEntry *entry = dxmt_m4_post_entry_for(queue->device, layer);
      if (!entry || !entry->post)
        continue;
      unsigned slot_i = entry->snap_idx++ % 3u;
      if (!entry->snap[slot_i] || entry->snap[slot_i].width != dtex.width ||
          entry->snap[slot_i].height != dtex.height ||
          entry->snap[slot_i].pixelFormat != dtex.pixelFormat) {
        [entry->snap[slot_i] release];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:dtex.pixelFormat
                                                                                      width:dtex.width
                                                                                     height:dtex.height
                                                                                  mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        entry->snap[slot_i] = [queue->device newTextureWithDescriptor:td];
      }
      id<MTLTexture> snap = entry->snap[slot_i];
      if (!snap)
        continue;
      [self makeResident:snap];
      id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
      [ce barrierAfterQueueStages:MTLStageFragment | MTLStageDispatch | MTLStageBlit
                      beforeStages:MTLStageBlit
                 visibilityOptions:MTL4VisibilityOptionDevice];
      [ce copyFromTexture:dtex
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(dtex.width, dtex.height, 1)
                toTexture:snap
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
      [ce endEncoding];

      TesseraColorSpace cs = (dtex.pixelFormat == MTLPixelFormatRGBA16Float) ? TESSERA_CS_SCRGB_LINEAR
                           : (dtex.pixelFormat == MTLPixelFormatRGB10A2Unorm && layer.wantsExtendedDynamicRangeContent)
                                 ? TESSERA_CS_HDR10_PQ
                                 : TESSERA_CS_SDR_SRGB;
      post_ops[post_count].entry = [entry retain];
      post_ops[post_count].snap = [snap retain];
      post_ops[post_count].drawable = op.drawable; /* ownership transfers from presents */
      post_ops[post_count].layer = [layer retain];
      post_ops[post_count].cs = cs;
      post_ops[post_count].orig_size = layer.drawableSize;
      post_count++;
      post_handled[i] = YES;
    }
  }

  dxmt_m4_commit_residency(state);
  if (transient) {
    [transient commit];
    [cb useResidencySet:transient];
  }
  [cb endCommandBuffer];
  open = NO;

  for (NSValue *v in waits) {
    struct dxmt_event_op op;
    [v getValue:&op];
    [queue->queue waitForEvent:op.event value:op.value];
    [op.event release];
  }
  [waits removeAllObjects];
  if (final) {
    for (NSValue *v in presents) {
      struct dxmt_present_op op;
      [v getValue:&op];
      [queue->queue waitForDrawable:op.drawable];
    }
  }

  MTL4CommitOptions *opts = [[MTL4CommitOptions alloc] init];
  dispatch_group_enter(group);
  os_unfair_lock_lock(&lock);
  outstanding++;
  os_unfair_lock_unlock(&lock);
  atomic_fetch_add(&queue->inflight, 1);
  had_segment = YES;
  DXMTM4CommandBuffer *me = [self retain];
  [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
    atomic_fetch_sub(&me->queue->inflight, 1);
    os_unfair_lock_lock(&me->lock);
    if (fb.error) {
      [me->error release];
      me->error = [fb.error retain];
      me->status = MTLCommandBufferStatusError;
    } else if (me->status != MTLCommandBufferStatusError) {
      me->status = MTLCommandBufferStatusCompleted;
    }
    if (me->gpu_start == 0 || fb.GPUStartTime < me->gpu_start)
      me->gpu_start = fb.GPUStartTime;
    if (fb.GPUEndTime > me->gpu_end)
      me->gpu_end = fb.GPUEndTime;
    me->outstanding--;
    [me releaseTransientLocked];
    os_unfair_lock_unlock(&me->lock);
    dispatch_group_leave(me->group);
    [me release];
  }];
  id<MTL4CommandBuffer> bufs[1] = {cb};
  [queue->queue commit:bufs count:1 options:opts];
  [opts release];

  if (final) {
    for (NSUInteger i = 0; i < presents.count; i++) {
      if (i < 4 && post_handled[i])
        continue;
      struct dxmt_present_op op;
      [presents[i] getValue:&op];
      [queue->queue signalDrawable:op.drawable];
      if (op.has_after)
        [op.drawable presentAfterMinimumDuration:op.after];
      else
        [op.drawable present];
      if ([op.drawable conformsToProtocol:@protocol(CAMetalDrawable)]) {
        id<CAMetalDrawable> cd = (id<CAMetalDrawable>)op.drawable;
        id<MTLTexture> dtex = cd.texture;
        CAMetalLayer *layer = cd.layer;
        TesseraColorSpace cs = (dtex && dtex.pixelFormat == MTLPixelFormatRGBA16Float) ? TESSERA_CS_SCRGB_LINEAR
                             : (dtex && dtex.pixelFormat == MTLPixelFormatRGB10A2Unorm && layer && layer.wantsExtendedDynamicRangeContent)
                                   ? TESSERA_CS_HDR10_PQ
                                   : TESSERA_CS_SDR_SRGB;
        tessera_post_hud_tick_simple("D3D11", "Metal 4", cs);
      }
      [op.drawable release];
    }
    [presents removeAllObjects];
  }
  for (NSValue *v in signals) {
    struct dxmt_event_op op;
    [v getValue:&op];
    [queue->queue signalEvent:op.event value:op.value];
    [op.event release];
  }
  [signals removeAllObjects];

  if (final) {
    uint64_t value;
    os_unfair_lock_lock(&queue->lock);
    value = ++queue->next_value;
    os_unfair_lock_unlock(&queue->lock);
    [queue->queue signalEvent:queue->recycle value:value];
    [queue returnSlot:slot value:value];
    os_unfair_lock_lock(&lock);
    committed = YES;
    atomic_fetch_sub(&queue->open_cbs, 1);
    if (status == MTLCommandBufferStatusNotEnqueued)
      status = MTLCommandBufferStatusCommitted;
    [self releaseTransientLocked];
    os_unfair_lock_unlock(&lock);

    if (post_count > 0) {
      // GAP-C-21: GPU-side queue wait instead of CPU waitUntilSignaledValue pipeline flush;
      // 3-slot snap ring guarantees zero cross-frame hazard while keeping CPU & GPU overlapped.
      for (unsigned i = 0; i < post_count; i++) {
        /* Release DXMT's source drawable first so the layer pool has drawables for post_present */
        [post_ops[i].drawable release];
        tessera_post_wait_event(post_ops[i].entry->post, queue->recycle, value);
        tessera_post_present(post_ops[i].entry->post, post_ops[i].snap, nil, post_ops[i].cs, NULL);
        CGSize cur = post_ops[i].layer.drawableSize;
        if (cur.width != post_ops[i].orig_size.width || cur.height != post_ops[i].orig_size.height)
          post_ops[i].layer.drawableSize = post_ops[i].orig_size;
        [post_ops[i].snap release];
        [post_ops[i].layer release];
        [post_ops[i].entry release];
      }
    }
  }
}
@end

/* ------------------------------------------------------------------------------------------------------------- */
/* queue and command buffer entry points                                                                           */
/* ------------------------------------------------------------------------------------------------------------- */

bool
dxmt_m4_is_queue(id obj) {
  return [obj isKindOfClass:[DXMTM4Queue class]];
}

bool
dxmt_m4_is_cmdbuf(id obj) {
  return [obj isKindOfClass:[DXMTM4CommandBuffer class]];
}

id
dxmt_m4_new_queue(id<MTLDevice> device) {
  tessera_qos_enable();
  tessera_qos_promote_thread("d3d11-init");
  DXMTM4State *state = dxmt_m4_state(device);
  DXMTM4Queue *q = [[DXMTM4Queue alloc] init];
  q->device = [device retain];
  q->state = [state retain];
  q->queue = [device newMTL4CommandQueue];
  q->recycle = [device newSharedEvent];
  q->lock = OS_UNFAIR_LOCK_INIT;
  q->hazard_lock = OS_UNFAIR_LOCK_INIT;
  q->pool = [[NSMutableArray alloc] init];
  [q->queue addResidencySet:state->residency];
  os_unfair_lock_lock(&state->lock);
  if (state->nqueues < 64)
    state->queues[state->nqueues++] = q;
  os_unfair_lock_unlock(&state->lock);
  return q; /* +1, like newCommandQueue */
}

void
dxmt_m4_queue_add_residency_set(id queue, id set) {
  [((DXMTM4Queue *)queue)->queue addResidencySet:(id<MTLResidencySet>)set];
}

id
dxmt_m4_queue_command_buffer(id queue) {
  /* commandBuffer is autoreleased in Metal 3; the callers retain what they keep */
  return [[[DXMTM4CommandBuffer alloc] initWithQueue:(DXMTM4Queue *)queue] autorelease];
}

void
dxmt_m4_cb_commit(id obj) {
  DXMTM4CommandBuffer *c = (DXMTM4CommandBuffer *)obj;
  [c closeSegment:YES];
}

void
dxmt_m4_cb_wait_until_completed(id obj) {
  DXMTM4CommandBuffer *c = (DXMTM4CommandBuffer *)obj;
  dispatch_group_wait(c->group, DISPATCH_TIME_FOREVER);
}

uint64_t
dxmt_m4_cb_status(id obj) {
  DXMTM4CommandBuffer *c = (DXMTM4CommandBuffer *)obj;
  os_unfair_lock_lock(&c->lock);
  uint64_t s = c->status;
  os_unfair_lock_unlock(&c->lock);
  return s;
}

id
dxmt_m4_cb_error(id obj) {
  DXMTM4CommandBuffer *c = (DXMTM4CommandBuffer *)obj;
  os_unfair_lock_lock(&c->lock);
  NSError *e = [c->error retain];
  os_unfair_lock_unlock(&c->lock);
  return [e autorelease];
}

uint64_t
dxmt_m4_cb_property(id obj, uint64_t which) {
  DXMTM4CommandBuffer *c = (DXMTM4CommandBuffer *)obj;
  double ns = 1000000000;
  switch (which) {
  case WMTCommandBufferPropertyGPUStartTime:
  case WMTCommandBufferPropertyKernelStartTime:
    return (uint64_t)(c->gpu_start * ns);
  case WMTCommandBufferPropertyGPUEndTime:
  case WMTCommandBufferPropertyKernelEndTime:
    return (uint64_t)(c->gpu_end * ns);
  }
  return 0;
}

void
dxmt_m4_cb_encode_signal(id obj, id event, uint64_t value) {
  DXMTM4CommandBuffer *c = (DXMTM4CommandBuffer *)obj;
  struct dxmt_event_op op = {[(id<MTLEvent>)event retain], value};
  [c->signals addObject:[NSValue valueWithBytes:&op objCType:@encode(struct dxmt_event_op)]];
}

void
dxmt_m4_cb_encode_wait(id obj, id event, uint64_t value) {
  DXMTM4CommandBuffer *c = (DXMTM4CommandBuffer *)obj;
  if (c->segment_has_work)
    [c closeSegment:NO]; /* commit what was encoded, then wait before the rest */
  if (!c->open)
    [c beginSegment];
  struct dxmt_event_op op = {[(id<MTLEvent>)event retain], value};
  [c->waits addObject:[NSValue valueWithBytes:&op objCType:@encode(struct dxmt_event_op)]];
}

void
dxmt_m4_cb_present(id obj, id drawable, double after, bool has_after) {
  DXMTM4CommandBuffer *c = (DXMTM4CommandBuffer *)obj;
  struct dxmt_present_op op = {[(id<MTLDrawable>)drawable retain], after, has_after};
  [c->presents addObject:[NSValue valueWithBytes:&op objCType:@encode(struct dxmt_present_op)]];
}

/* ------------------------------------------------------------------------------------------------------------- */
/* helpers                                                                                                         */
/* ------------------------------------------------------------------------------------------------------------- */

static inline MTLStages
render_stages_to_mtl(uint32_t s) {
  MTLStages r = 0;
  if (s & WMTRenderStageVertex)
    r |= MTLStageVertex;
  if (s & WMTRenderStageFragment)
    r |= MTLStageFragment;
  if (s & WMTRenderStageTile)
    r |= MTLStageTile;
  if (s & WMTRenderStageObject)
    r |= MTLStageObject;
  if (s & WMTRenderStageMesh)
    r |= MTLStageMesh;
  return r;
}

static id<MTL4ArgumentTable>
make_table(id<MTLDevice> device, NSUInteger buffers, NSUInteger textures) {
  MTL4ArgumentTableDescriptor *d = [[MTL4ArgumentTableDescriptor alloc] init];
  d.maxBufferBindCount = buffers;
  d.maxTextureBindCount = textures;
  d.maxSamplerStateBindCount = 16;
  NSError *err = nil;
  id<MTL4ArgumentTable> t = [device newArgumentTableWithDescriptor:d error:&err];
  [d release];
  return t;
}

static inline MTLResourceID
resource_id(id<MTLTexture> t) {
  if (t)
    return [t gpuResourceID];
  MTLResourceID zero = {0};
  return zero;
}

/* ------------------------------------------------------------------------------------------------------------- */
/* render encoder                                                                                                  */
/* ------------------------------------------------------------------------------------------------------------- */

@interface DXMTM4RenderEncoder : NSObject {
@public
  DXMTM4CommandBuffer *cb;
  id<MTL4RenderCommandEncoder> enc;
  MTLGPUAddress vtx_base[32], frag_base[32], obj_base[32], mesh_base[32];
  BOOL obj_bound, mesh_bound;
  struct dxmt_m4_track trk;
}
@end

@implementation DXMTM4RenderEncoder
- (void)dealloc {
  [enc release];
  [cb release];
  [super dealloc];
}
- (void)setLabel:(NSString *)label {
  enc.label = label;
}
@end

static void
rp_color(MTL4RenderPassDescriptor *rpd, DXMTM4CommandBuffer *cb, unsigned i, const struct WMTColorAttachmentInfo *c) {
  MTLRenderPassColorAttachmentDescriptor *a = rpd.colorAttachments[i];
  a.clearColor = MTLClearColorMake(c->clear_color.r, c->clear_color.g, c->clear_color.b, c->clear_color.a);
  a.level = c->level;
  a.slice = c->slice;
  a.depthPlane = c->depth_plane;
  a.texture = (id<MTLTexture>)c->texture;
  a.loadAction = (MTLLoadAction)c->load_action;
  a.storeAction = (MTLStoreAction)c->store_action;
  a.resolveTexture = (id<MTLTexture>)c->resolve_texture;
  a.resolveLevel = c->resolve_level;
  a.resolveSlice = c->resolve_slice;
  a.resolveDepthPlane = c->resolve_depth_plane;
  [cb makeResident:(id)c->texture];
  [cb makeResident:(id)c->resolve_texture];
}

static void
render_consume(DXMTM4RenderEncoder *e, id res, MTLStages before, BOOL write) {
  if (res)
    track_access(e->cb->queue, (id<MTL4CommandEncoder>)e->enc, &e->trk, res, before, write);
}

static void
render_attachment(DXMTM4RenderEncoder *e, id tex, id resolve, enum WMTLoadAction load, enum WMTStoreAction store) {
  /* attachments are loaded before and stored after the draws: wait before the first stage of the pass */
  const MTLStages pass = MTLStageVertex | MTLStageFragment;
  if (tex) {
    if (load == WMTLoadActionLoad)
      render_consume(e, tex, pass, NO);
    if (store != WMTStoreActionDontCare || load == WMTLoadActionClear)
      render_consume(e, tex, pass, YES);
  }
  if (resolve)
    render_consume(e, resolve, pass, YES);
}

id
dxmt_m4_cb_render_encoder(id obj, const struct WMTRenderPassInfo *info) {
  DXMTM4CommandBuffer *cb = (DXMTM4CommandBuffer *)obj;
  [cb prepareEncoder];
  MTL4RenderPassDescriptor *rpd = [[MTL4RenderPassDescriptor alloc] init];
  for (unsigned i = 0; i < 8; i++)
    rp_color(rpd, cb, i, &info->colors[i]);
  if (info->depth.texture) {
    MTLRenderPassDepthAttachmentDescriptor *d = rpd.depthAttachment;
    d.clearDepth = info->depth.clear_depth;
    d.depthPlane = info->depth.depth_plane;
    d.level = info->depth.level;
    d.slice = info->depth.slice;
    d.texture = (id<MTLTexture>)info->depth.texture;
    d.loadAction = (MTLLoadAction)info->depth.load_action;
    d.storeAction = (MTLStoreAction)info->depth.store_action;
    [cb makeResident:(id)info->depth.texture];
  }
  if (info->stencil.texture) {
    MTLRenderPassStencilAttachmentDescriptor *s = rpd.stencilAttachment;
    s.clearStencil = info->stencil.clear_stencil;
    s.depthPlane = info->stencil.depth_plane;
    s.level = info->stencil.level;
    s.slice = info->stencil.slice;
    s.texture = (id<MTLTexture>)info->stencil.texture;
    s.loadAction = (MTLLoadAction)info->stencil.load_action;
    s.storeAction = (MTLStoreAction)info->stencil.store_action;
    [cb makeResident:(id)info->stencil.texture];
  }
  rpd.defaultRasterSampleCount = info->default_raster_sample_count;
  rpd.renderTargetArrayLength = info->render_target_array_length;
  rpd.renderTargetHeight = info->render_target_height;
  rpd.renderTargetWidth = info->render_target_width;
  rpd.visibilityResultBuffer = (id<MTLBuffer>)info->visibility_buffer;
  if (info->tile_width && info->tile_height) {
    rpd.tileWidth = info->tile_width;
    rpd.tileHeight = info->tile_height;
  }

  DXMTM4RenderEncoder *e = [[DXMTM4RenderEncoder alloc] init];
  e->cb = [cb retain];
  e->enc = [[cb->cb renderCommandEncoderWithDescriptor:rpd] retain];
  [rpd release];
  for (unsigned i = 0; i < 8; i++)
    render_attachment(e, (id)info->colors[i].texture, (id)info->colors[i].resolve_texture, info->colors[i].load_action,
                      info->colors[i].store_action);
  render_attachment(e, (id)info->depth.texture, nil, info->depth.load_action, info->depth.store_action);
  render_attachment(e, (id)info->stencil.texture, nil, info->stencil.load_action, info->stencil.store_action);
  render_consume(e, (id)info->visibility_buffer, MTLStageVertex | MTLStageFragment, YES);

  DXMTM4Slot *slot = cb->slot;
  id<MTLDevice> dev = cb->queue->device;
  if (!slot->vertex_table)
    slot->vertex_table = make_table(dev, 31, 16);
  if (!slot->fragment_table)
    slot->fragment_table = make_table(dev, 31, 128);
  [e->enc setArgumentTable:slot->vertex_table atStages:MTLRenderStageVertex];
  [e->enc setArgumentTable:slot->fragment_table atStages:MTLRenderStageFragment | MTLRenderStageTile];
  return e; /* +1 */
}

static id<MTL4ArgumentTable>
render_object_table(DXMTM4RenderEncoder *e) {
  DXMTM4Slot *slot = e->cb->slot;
  if (!slot->object_table)
    slot->object_table = make_table(e->cb->queue->device, 31, 16);
  if (!e->obj_bound) {
    [e->enc setArgumentTable:slot->object_table atStages:MTLRenderStageObject];
    e->obj_bound = YES;
  }
  return slot->object_table;
}

static id<MTL4ArgumentTable>
render_mesh_table(DXMTM4RenderEncoder *e) {
  DXMTM4Slot *slot = e->cb->slot;
  if (!slot->mesh_table)
    slot->mesh_table = make_table(e->cb->queue->device, 31, 16);
  if (!e->mesh_bound) {
    [e->enc setArgumentTable:slot->mesh_table atStages:MTLRenderStageMesh];
    e->mesh_bound = YES;
  }
  return slot->mesh_table;
}

static inline void
set_obj(DXMTM4RenderEncoder *e, id<MTL4ArgumentTable> t, unsigned index, MTLGPUAddress base, uint64_t offset) {
  e->obj_base[index] = base;
  [t setAddress:base ? base + offset : 0 atIndex:index];
}

static inline MTLGPUAddress
addr_of(obj_handle_t buffer, uint64_t offset) {
  return buffer ? [(id<MTLBuffer>)buffer gpuAddress] + offset : 0;
}

static inline NSUInteger
len_after(obj_handle_t buffer, uint64_t offset) {
  return buffer ? [(id<MTLBuffer>)buffer length] - offset : 0;
}

void
dxmt_m4_render_encode(id obj, const struct wmtcmd_base *next) {
  DXMTM4RenderEncoder *e = (DXMTM4RenderEncoder *)obj;
  id<MTL4RenderCommandEncoder> encoder = e->enc;
  DXMTM4Slot *slot = e->cb->slot;
  while (next) {
    switch ((enum WMTRenderCommandType)next->type) {
    default:
      break;
    case WMTRenderCommandNop:
      break;
    case WMTRenderCommandUseResource: {
      const struct wmtcmd_render_useresource *u = (const void *)next;
      render_consume(e, (id)u->resource, render_stages_to_mtl(u->stages), (u->usage & WMTResourceUsageWrite) != 0);
      break;
    }
    case WMTRenderCommandSetVertexBuffer: {
      const struct wmtcmd_render_setbuffer *b = (const void *)next;
      render_consume(e, (id)b->buffer, MTLStageVertex, NO);
      e->vtx_base[b->index] = b->buffer ? [(id<MTLBuffer>)b->buffer gpuAddress] : 0;
      [slot->vertex_table setAddress:b->buffer ? e->vtx_base[b->index] + b->offset : 0 atIndex:b->index];
      break;
    }
    case WMTRenderCommandSetVertexBufferOffset: {
      const struct wmtcmd_render_setbufferoffset *b = (const void *)next;
      [slot->vertex_table setAddress:e->vtx_base[b->index] + b->offset atIndex:b->index];
      break;
    }
    case WMTRenderCommandSetFragmentBuffer: {
      const struct wmtcmd_render_setbuffer *b = (const void *)next;
      render_consume(e, (id)b->buffer, MTLStageFragment, NO);
      e->frag_base[b->index] = b->buffer ? [(id<MTLBuffer>)b->buffer gpuAddress] : 0;
      [slot->fragment_table setAddress:b->buffer ? e->frag_base[b->index] + b->offset : 0 atIndex:b->index];
      break;
    }
    case WMTRenderCommandSetFragmentBufferOffset: {
      const struct wmtcmd_render_setbufferoffset *b = (const void *)next;
      [slot->fragment_table setAddress:e->frag_base[b->index] + b->offset atIndex:b->index];
      break;
    }
    case WMTRenderCommandSetMeshBuffer: {
      const struct wmtcmd_render_setbuffer *b = (const void *)next;
      id<MTL4ArgumentTable> t = render_mesh_table(e);
      render_consume(e, (id)b->buffer, MTLStageMesh, NO);
      e->mesh_base[b->index] = b->buffer ? [(id<MTLBuffer>)b->buffer gpuAddress] : 0;
      [t setAddress:b->buffer ? e->mesh_base[b->index] + b->offset : 0 atIndex:b->index];
      break;
    }
    case WMTRenderCommandSetMeshBufferOffset: {
      const struct wmtcmd_render_setbufferoffset *b = (const void *)next;
      [render_mesh_table(e) setAddress:e->mesh_base[b->index] + b->offset atIndex:b->index];
      break;
    }
    case WMTRenderCommandSetObjectBuffer: {
      const struct wmtcmd_render_setbuffer *b = (const void *)next;
      id<MTL4ArgumentTable> t = render_object_table(e);
      render_consume(e, (id)b->buffer, MTLStageObject, NO);
      e->obj_base[b->index] = b->buffer ? [(id<MTLBuffer>)b->buffer gpuAddress] : 0;
      [t setAddress:b->buffer ? e->obj_base[b->index] + b->offset : 0 atIndex:b->index];
      break;
    }
    case WMTRenderCommandSetObjectBufferOffset: {
      const struct wmtcmd_render_setbufferoffset *b = (const void *)next;
      [render_object_table(e) setAddress:e->obj_base[b->index] + b->offset atIndex:b->index];
      break;
    }
    case WMTRenderCommandSetFragmentBytes: {
      const struct wmtcmd_render_setbytes *b = (const void *)next;
      MTLGPUAddress a = [e->cb bumpAllocate:b->bytes.ptr length:b->length];
      [slot->fragment_table setAddress:a atIndex:b->index];
      break;
    }
    case WMTRenderCommandSetFragmentTexture: {
      const struct wmtcmd_render_settexture *t = (const void *)next;
      render_consume(e, (id)t->texture, MTLStageFragment, NO);
      [slot->fragment_table setTexture:resource_id((id<MTLTexture>)t->texture) atIndex:t->index];
      break;
    }
    case WMTRenderCommandSetRasterizerState: {
      const struct wmtcmd_render_setrasterizerstate *r = (const void *)next;
      [encoder setTriangleFillMode:(MTLTriangleFillMode)r->fill_mode];
      [encoder setCullMode:(MTLCullMode)r->cull_mode];
      [encoder setDepthClipMode:(MTLDepthClipMode)r->depth_clip_mode];
      [encoder setDepthBias:r->depth_bias slopeScale:r->scole_scale clamp:r->depth_bias_clamp];
      [encoder setFrontFacingWinding:(MTLWinding)r->winding];
      break;
    }
    case WMTRenderCommandSetViewports: {
      const struct wmtcmd_render_setviewports *v = (const void *)next;
      [encoder setViewports:(const MTLViewport *)v->viewports.ptr count:v->viewport_count];
      break;
    }
    case WMTRenderCommandSetScissorRects: {
      const struct wmtcmd_render_setscissorrects *s = (const void *)next;
      [encoder setScissorRects:(const MTLScissorRect *)s->scissor_rects.ptr count:s->rect_count];
      break;
    }
    case WMTRenderCommandSetPSO: {
      const struct wmtcmd_render_setpso *p = (const void *)next;
      [encoder setRenderPipelineState:(id<MTLRenderPipelineState>)p->pso];
      break;
    }
    case WMTRenderCommandSetDSSO: {
      const struct wmtcmd_render_setdsso *d = (const void *)next;
      [encoder setDepthStencilState:(id<MTLDepthStencilState>)d->dsso];
      [encoder setStencilReferenceValue:d->stencil_ref];
      break;
    }
    case WMTRenderCommandSetDepthStencilState: {
      const struct wmtcmd_render_setdepthstencilstate *d = (const void *)next;
      [encoder setDepthStencilState:(id<MTLDepthStencilState>)d->depth_stencil_state];
      break;
    }
    case WMTRenderCommandSetBlendFactorAndStencilRef: {
      const struct wmtcmd_render_setblendcolor *c = (const void *)next;
      [encoder setBlendColorRed:c->red green:c->green blue:c->blue alpha:c->alpha];
      [encoder setStencilReferenceValue:c->stencil_ref];
      break;
    }
    case WMTRenderCommandSetBlendFactor: {
      const struct wmtcmd_render_setblendcolor *c = (const void *)next;
      [encoder setBlendColorRed:c->red green:c->green blue:c->blue alpha:c->alpha];
      break;
    }
    case WMTRenderCommandSetStencilRef: {
      const struct wmtcmd_render_setstencilref *s = (const void *)next;
      [encoder setStencilReferenceValue:s->stencil_ref];
      break;
    }
    case WMTRenderCommandSetVisibilityMode: {
      const struct wmtcmd_render_setvisibilitymode *v = (const void *)next;
      [encoder setVisibilityResultMode:(MTLVisibilityResultMode)v->mode offset:v->offset];
      break;
    }
    case WMTRenderCommandDraw: {
      const struct wmtcmd_render_draw *d = (const void *)next;
      [encoder drawPrimitives:(MTLPrimitiveType)d->primitive_type
                  vertexStart:d->vertex_start
                  vertexCount:d->vertex_count
                instanceCount:d->instance_count
                 baseInstance:d->base_instance];
      break;
    }
    case WMTRenderCommandDrawIndexed: {
      const struct wmtcmd_render_draw_indexed *d = (const void *)next;
      render_consume(e, (id)d->index_buffer, MTLStageVertex, NO);
      [encoder drawIndexedPrimitives:(MTLPrimitiveType)d->primitive_type
                          indexCount:d->index_count
                           indexType:(MTLIndexType)d->index_type
                         indexBuffer:addr_of(d->index_buffer, d->index_buffer_offset)
                   indexBufferLength:len_after(d->index_buffer, d->index_buffer_offset)
                       instanceCount:d->instance_count
                          baseVertex:d->base_vertex
                        baseInstance:d->base_instance];
      break;
    }
    case WMTRenderCommandDrawIndirect: {
      const struct wmtcmd_render_draw_indirect *d = (const void *)next;
      render_consume(e, (id)d->indirect_args_buffer, MTLStageVertex, NO);
      [encoder drawPrimitives:(MTLPrimitiveType)d->primitive_type
               indirectBuffer:addr_of(d->indirect_args_buffer, d->indirect_args_offset)];
      break;
    }
    case WMTRenderCommandDrawIndexedIndirect: {
      const struct wmtcmd_render_draw_indexed_indirect *d = (const void *)next;
      render_consume(e, (id)d->index_buffer, MTLStageVertex, NO);
      render_consume(e, (id)d->indirect_args_buffer, MTLStageVertex, NO);
      [encoder drawIndexedPrimitives:(MTLPrimitiveType)d->primitive_type
                           indexType:(MTLIndexType)d->index_type
                         indexBuffer:addr_of(d->index_buffer, d->index_buffer_offset)
                   indexBufferLength:len_after(d->index_buffer, d->index_buffer_offset)
                      indirectBuffer:addr_of(d->indirect_args_buffer, d->indirect_args_offset)];
      break;
    }
    case WMTRenderCommandDrawMeshThreadgroups: {
      const struct wmtcmd_render_draw_meshthreadgroups *d = (const void *)next;
      [encoder drawMeshThreadgroups:MTLSizeMake(d->threadgroup_per_grid.width, d->threadgroup_per_grid.height,
                                                d->threadgroup_per_grid.depth)
          threadsPerObjectThreadgroup:MTLSizeMake(d->object_threadgroup_size.width, d->object_threadgroup_size.height,
                                                  d->object_threadgroup_size.depth)
            threadsPerMeshThreadgroup:MTLSizeMake(d->mesh_threadgroup_size.width, d->mesh_threadgroup_size.height,
                                                  d->mesh_threadgroup_size.depth)];
      break;
    }
    case WMTRenderCommandDrawMeshThreadgroupsIndirect: {
      const struct wmtcmd_render_draw_meshthreadgroups_indirect *d = (const void *)next;
      render_consume(e, (id)d->indirect_args_buffer, MTLStageObject, NO);
      [encoder drawMeshThreadgroupsWithIndirectBuffer:addr_of(d->indirect_args_buffer, d->indirect_args_offset)
                          threadsPerObjectThreadgroup:MTLSizeMake(d->object_threadgroup_size.width,
                                                                  d->object_threadgroup_size.height,
                                                                  d->object_threadgroup_size.depth)
                            threadsPerMeshThreadgroup:MTLSizeMake(d->mesh_threadgroup_size.width,
                                                                  d->mesh_threadgroup_size.height,
                                                                  d->mesh_threadgroup_size.depth)];
      break;
    }
    case WMTRenderCommandMemoryBarrier: {
      const struct wmtcmd_render_memory_barrier *b = (const void *)next;
      [encoder barrierAfterEncoderStages:render_stages_to_mtl(b->stages_after)
                     beforeEncoderStages:render_stages_to_mtl(b->stages_before)
                       visibilityOptions:MTL4VisibilityOptionDevice];
      break;
    }
    case WMTRenderCommandDXMTGeometryDraw: {
      const struct wmtcmd_render_dxmt_geometry_draw *d = (const void *)next;
      id<MTL4ArgumentTable> t = render_object_table(e);
      set_obj(e, t, SM50_BINDING_INDEX_DRAW_ARGUMENTS, e->obj_base[SM50_BINDING_INDEX_DRAW_ARGUMENTS], d->draw_arguments_offset);
      [encoder drawMeshThreadgroups:MTLSizeMake(d->warp_count, d->instance_count, 1)
          threadsPerObjectThreadgroup:MTLSizeMake(d->vertex_per_warp, 1, 1)
            threadsPerMeshThreadgroup:MTLSizeMake(1, 1, 1)];
      break;
    }
    case WMTRenderCommandDXMTGeometryDrawIndexed: {
      const struct wmtcmd_render_dxmt_geometry_draw_indexed *d = (const void *)next;
      render_consume(e, (id)d->index_buffer, MTLStageObject, NO);
      id<MTL4ArgumentTable> t = render_object_table(e);
      set_obj(e, t, SM50_BINDING_INDEX_INDEX_BUFFER, addr_of(d->index_buffer, 0), d->index_buffer_offset);
      set_obj(e, t, SM50_BINDING_INDEX_DRAW_ARGUMENTS, e->obj_base[SM50_BINDING_INDEX_DRAW_ARGUMENTS], d->draw_arguments_offset);
      [encoder drawMeshThreadgroups:MTLSizeMake(d->warp_count, d->instance_count, 1)
          threadsPerObjectThreadgroup:MTLSizeMake(d->vertex_per_warp, 1, 1)
            threadsPerMeshThreadgroup:MTLSizeMake(1, 1, 1)];
      break;
    }
    case WMTRenderCommandDXMTGeometryDrawIndirect: {
      const struct wmtcmd_render_dxmt_geometry_draw_indirect *d = (const void *)next;
      render_consume(e, (id)d->indirect_args_buffer, MTLStageObject, NO);
      render_consume(e, (id)d->dispatch_args_buffer, MTLStageObject, NO);
      render_consume(e, (id)d->imm_draw_arguments, MTLStageObject, NO);
      id<MTL4ArgumentTable> t = render_object_table(e);
      set_obj(e, t, SM50_BINDING_INDEX_INDIRECT_ARGUMENTS, addr_of(d->indirect_args_buffer, 0), d->indirect_args_offset);
      [encoder drawMeshThreadgroupsWithIndirectBuffer:addr_of(d->dispatch_args_buffer, d->dispatch_args_offset)
                          threadsPerObjectThreadgroup:MTLSizeMake(d->vertex_per_warp, 1, 1)
                            threadsPerMeshThreadgroup:MTLSizeMake(1, 1, 1)];
      set_obj(e, t, SM50_BINDING_INDEX_DRAW_ARGUMENTS, addr_of(d->imm_draw_arguments, 0), 0);
      break;
    }
    case WMTRenderCommandDXMTGeometryDrawIndexedIndirect: {
      const struct wmtcmd_render_dxmt_geometry_draw_indexed_indirect *d = (const void *)next;
      render_consume(e, (id)d->index_buffer, MTLStageObject, NO);
      render_consume(e, (id)d->indirect_args_buffer, MTLStageObject, NO);
      render_consume(e, (id)d->dispatch_args_buffer, MTLStageObject, NO);
      render_consume(e, (id)d->imm_draw_arguments, MTLStageObject, NO);
      id<MTL4ArgumentTable> t = render_object_table(e);
      set_obj(e, t, SM50_BINDING_INDEX_INDEX_BUFFER, addr_of(d->index_buffer, 0), d->index_buffer_offset);
      set_obj(e, t, SM50_BINDING_INDEX_INDIRECT_ARGUMENTS, addr_of(d->indirect_args_buffer, 0), d->indirect_args_offset);
      [encoder drawMeshThreadgroupsWithIndirectBuffer:addr_of(d->dispatch_args_buffer, d->dispatch_args_offset)
                          threadsPerObjectThreadgroup:MTLSizeMake(d->vertex_per_warp, 1, 1)
                            threadsPerMeshThreadgroup:MTLSizeMake(1, 1, 1)];
      set_obj(e, t, SM50_BINDING_INDEX_DRAW_ARGUMENTS, addr_of(d->imm_draw_arguments, 0), 0);
      break;
    }
    case WMTRenderCommandDXMTTessellationMeshDraw: {
      const struct wmtcmd_render_dxmt_tessellation_mesh_draw *d = (const void *)next;
      id<MTL4ArgumentTable> t = render_object_table(e);
      set_obj(e, t, SM50_BINDING_INDEX_DRAW_ARGUMENTS, e->obj_base[SM50_BINDING_INDEX_DRAW_ARGUMENTS], d->draw_arguments_offset);
      [encoder drawMeshThreadgroups:MTLSizeMake(d->patch_per_mesh_instance, d->instance_count, 1)
          threadsPerObjectThreadgroup:MTLSizeMake(d->threads_per_patch, d->patch_per_group, 1)
            threadsPerMeshThreadgroup:MTLSizeMake(32, 1, 1)];
      break;
    }
    case WMTRenderCommandDXMTTessellationMeshDrawIndexed: {
      const struct wmtcmd_render_dxmt_tessellation_mesh_draw_indexed *d = (const void *)next;
      render_consume(e, (id)d->index_buffer, MTLStageObject, NO);
      id<MTL4ArgumentTable> t = render_object_table(e);
      set_obj(e, t, SM50_BINDING_INDEX_INDEX_BUFFER, addr_of(d->index_buffer, 0), d->index_buffer_offset);
      set_obj(e, t, SM50_BINDING_INDEX_DRAW_ARGUMENTS, e->obj_base[SM50_BINDING_INDEX_DRAW_ARGUMENTS], d->draw_arguments_offset);
      [encoder drawMeshThreadgroups:MTLSizeMake(d->patch_per_mesh_instance, d->instance_count, 1)
          threadsPerObjectThreadgroup:MTLSizeMake(d->threads_per_patch, d->patch_per_group, 1)
            threadsPerMeshThreadgroup:MTLSizeMake(32, 1, 1)];
      break;
    }
    case WMTRenderCommandDXMTTessellationMeshDrawIndirect: {
      const struct wmtcmd_render_dxmt_tessellation_mesh_draw_indirect *d = (const void *)next;
      render_consume(e, (id)d->indirect_args_buffer, MTLStageObject, NO);
      render_consume(e, (id)d->dispatch_args_buffer, MTLStageObject, NO);
      render_consume(e, (id)d->imm_draw_arguments, MTLStageObject, NO);
      id<MTL4ArgumentTable> t = render_object_table(e);
      set_obj(e, t, SM50_BINDING_INDEX_INDIRECT_ARGUMENTS, addr_of(d->indirect_args_buffer, 0), d->indirect_args_offset);
      [encoder drawMeshThreadgroupsWithIndirectBuffer:addr_of(d->dispatch_args_buffer, d->dispatch_args_offset)
                          threadsPerObjectThreadgroup:MTLSizeMake(d->threads_per_patch, d->patch_per_group, 1)
                            threadsPerMeshThreadgroup:MTLSizeMake(32, 1, 1)];
      set_obj(e, t, SM50_BINDING_INDEX_DRAW_ARGUMENTS, addr_of(d->imm_draw_arguments, 0), 0);
      break;
    }
    case WMTRenderCommandDXMTTessellationMeshDrawIndexedIndirect: {
      const struct wmtcmd_render_dxmt_tessellation_mesh_draw_indexed_indirect *d = (const void *)next;
      render_consume(e, (id)d->index_buffer, MTLStageObject, NO);
      render_consume(e, (id)d->indirect_args_buffer, MTLStageObject, NO);
      render_consume(e, (id)d->dispatch_args_buffer, MTLStageObject, NO);
      render_consume(e, (id)d->imm_draw_arguments, MTLStageObject, NO);
      id<MTL4ArgumentTable> t = render_object_table(e);
      set_obj(e, t, SM50_BINDING_INDEX_INDEX_BUFFER, addr_of(d->index_buffer, 0), d->index_buffer_offset);
      set_obj(e, t, SM50_BINDING_INDEX_INDIRECT_ARGUMENTS, addr_of(d->indirect_args_buffer, 0), d->indirect_args_offset);
      [encoder drawMeshThreadgroupsWithIndirectBuffer:addr_of(d->dispatch_args_buffer, d->dispatch_args_offset)
                          threadsPerObjectThreadgroup:MTLSizeMake(d->threads_per_patch, d->patch_per_group, 1)
                            threadsPerMeshThreadgroup:MTLSizeMake(32, 1, 1)];
      set_obj(e, t, SM50_BINDING_INDEX_DRAW_ARGUMENTS, addr_of(d->imm_draw_arguments, 0), 0);
      break;
    }
    case WMTRenderCommandUpdateFence: {
      const struct wmtcmd_render_fence_op *f = (const void *)next;
      [encoder updateFence:(id<MTLFence>)f->fence afterEncoderStages:render_stages_to_mtl(f->stages)];
      break;
    }
    case WMTRenderCommandWaitForFence: {
      const struct wmtcmd_render_fence_op *f = (const void *)next;
      [encoder waitForFence:(id<MTLFence>)f->fence beforeEncoderStages:render_stages_to_mtl(f->stages)];
      break;
    }
    case WMTRenderCommandSetViewport: {
      const struct wmtcmd_render_setviewport *v = (const void *)next;
      union {
        struct WMTViewport src;
        MTLViewport dst;
      } u = {.src = v->viewport};
      [encoder setViewport:u.dst];
      break;
    }
    case WMTRenderCommandSetScissorRect: {
      const struct wmtcmd_render_setscissorrect *s = (const void *)next;
      union {
        struct WMTScissorRect src;
        MTLScissorRect dst;
      } u = {.src = s->scissor_rect};
      [encoder setScissorRect:u.dst];
      break;
    }
    case WMTRenderCommandDispatchThreadsPerTile: {
      const struct wmtcmd_render_dispatch_threads_per_tile *t = (const void *)next;
      [encoder dispatchThreadsPerTile:MTLSizeMake(t->width, t->height, 1)];
      break;
    }
    case WMTRenderCommandExecuteCommandsInBuffer: {
      const struct wmtcmd_render_executecommands *x = (const void *)next;
      render_consume(e, (id)x->indirect_command_buffer, MTLStageVertex, NO);
      [encoder executeCommandsInBuffer:(id<MTLIndirectCommandBuffer>)x->indirect_command_buffer
                             withRange:NSMakeRange(x->location, x->length)];
      break;
    }
    }
    next = next->next.ptr;
  }
}

/* ------------------------------------------------------------------------------------------------------------- */
/* compute / blit encoder (one MTL4ComputeCommandEncoder serves both)                                              */
/* ------------------------------------------------------------------------------------------------------------- */

struct dxmt_resolve_op {
  id<MTL4CounterHeap> heap;
  NSRange range;
  id<MTLBuffer> dst;
  uint64_t dst_offset;
};

@interface DXMTM4ComputeEncoder : NSObject {
@public
  DXMTM4CommandBuffer *cb;
  id<MTL4ComputeCommandEncoder> enc;
  MTLGPUAddress base[32];
  MTLSize tg;
  BOOL table_bound;
  id<MTL4CounterHeap> end_heap;
  uint64_t end_index;
  NSMutableArray *resolves;
  BOOL serial;     /* Metal 3 MTLDispatchTypeSerial: each dispatch finishes before the next starts */
  BOOL dispatched;
  id written[64];  /* blit destinations since the last barrier (Metal 3 tracked their hazards) */
  unsigned nwritten;
  id read[64];     /* blit sources since the last barrier (write-after-read) */
  unsigned nread;
  struct dxmt_m4_track trk;
}
@end

@implementation DXMTM4ComputeEncoder
- (void)dealloc {
  [enc release];
  [cb release];
  [end_heap release];
  [resolves release];
  [super dealloc];
}
- (void)setLabel:(NSString *)label {
  enc.label = label;
}
@end

static DXMTM4ComputeEncoder *
new_compute_encoder(DXMTM4CommandBuffer *cb, BOOL serial) {
  [cb prepareEncoder];
  DXMTM4ComputeEncoder *e = [[DXMTM4ComputeEncoder alloc] init];
  e->cb = [cb retain];
  e->serial = serial;
  e->enc = [[cb->cb computeCommandEncoder] retain];
  return e;
}

static void
compute_consume(DXMTM4ComputeEncoder *e, id res, MTLStages before, BOOL write) {
  if (res)
    track_access(e->cb->queue, (id<MTL4CommandEncoder>)e->enc, &e->trk, res, before, write);
}

static id<MTL4ArgumentTable>
compute_table(DXMTM4ComputeEncoder *e) {
  DXMTM4Slot *slot = e->cb->slot;
  if (!slot->compute_table)
    slot->compute_table = make_table(e->cb->queue->device, 31, 128);
  if (!e->table_bound) {
    [e->enc setArgumentTable:slot->compute_table];
    e->table_bound = YES;
  }
  return slot->compute_table;
}

id
dxmt_m4_cb_compute_encoder(id obj, bool concurrent) {
  return new_compute_encoder((DXMTM4CommandBuffer *)obj, !concurrent);
}

id
dxmt_m4_cb_blit_encoder_with_samples(id obj, const void *attachments, uint64_t count) {
  DXMTM4ComputeEncoder *e = new_compute_encoder((DXMTM4CommandBuffer *)obj, YES);
  const struct WMTSampleBufferAttachmentInfo *a = attachments;
  for (uint64_t i = 0; i < count; i++) {
    id<MTL4CounterHeap> heap = (id<MTL4CounterHeap>)a[i].sample_buffer;
    if (![heap conformsToProtocol:@protocol(MTL4CounterHeap)])
      continue;
    if (a[i].start_of_encoder_sample_index != ~0ull)
      [e->enc writeTimestampWithGranularity:MTL4TimestampGranularityPrecise
                                   intoHeap:heap
                                    atIndex:a[i].start_of_encoder_sample_index];
    if (a[i].end_of_encoder_sample_index != ~0ull && !e->end_heap) {
      e->end_heap = [heap retain];
      e->end_index = a[i].end_of_encoder_sample_index;
    }
  }
  return e;
}

void
dxmt_m4_compute_encode(id obj, const struct wmtcmd_base *next) {
  DXMTM4ComputeEncoder *e = (DXMTM4ComputeEncoder *)obj;
  id<MTL4ComputeCommandEncoder> encoder = e->enc;
  const MTLStages dispatch_stages = MTLStageDispatch;
  while (next) {
    switch ((enum WMTComputeCommandType)next->type) {
    case WMTComputeCommandDispatch:
    case WMTComputeCommandDispatchThreads:
    case WMTComputeCommandDispatchIndirect:
      if (e->serial && e->dispatched)
        [encoder barrierAfterEncoderStages:MTLStageDispatch
                       beforeEncoderStages:MTLStageDispatch
                         visibilityOptions:MTL4VisibilityOptionDevice];
      e->dispatched = YES;
      /* fall through to the real handler below */
    default:
      break;
    }
    switch ((enum WMTComputeCommandType)next->type) {
    default:
      break;
    case WMTComputeCommandNop:
      break;
    case WMTComputeCommandUseResource: {
      const struct wmtcmd_compute_useresource *u = (const void *)next;
      compute_consume(e, (id)u->resource, MTLStageDispatch, (u->usage & WMTResourceUsageWrite) != 0);
      break;
    }
    case WMTComputeCommandDispatch: {
      const struct wmtcmd_compute_dispatch *d = (const void *)next;
      [encoder dispatchThreadgroups:MTLSizeMake(d->size.width, d->size.height, d->size.depth) threadsPerThreadgroup:e->tg];
      break;
    }
    case WMTComputeCommandDispatchThreads: {
      const struct wmtcmd_compute_dispatch *d = (const void *)next;
      [encoder dispatchThreads:MTLSizeMake(d->size.width, d->size.height, d->size.depth) threadsPerThreadgroup:e->tg];
      break;
    }
    case WMTComputeCommandDispatchIndirect: {
      const struct wmtcmd_compute_dispatch_indirect *d = (const void *)next;
      compute_consume(e, (id)d->indirect_args_buffer, MTLStageDispatch, NO);
      [encoder dispatchThreadgroupsWithIndirectBuffer:addr_of(d->indirect_args_buffer, d->indirect_args_offset)
                                threadsPerThreadgroup:e->tg];
      break;
    }
    case WMTComputeCommandSetPSO: {
      const struct wmtcmd_compute_setpso *p = (const void *)next;
      [encoder setComputePipelineState:(id<MTLComputePipelineState>)p->pso];
      e->tg = MTLSizeMake(p->threadgroup_size.width, p->threadgroup_size.height, p->threadgroup_size.depth);
      break;
    }
    case WMTComputeCommandSetBuffer: {
      const struct wmtcmd_compute_setbuffer *b = (const void *)next;
      compute_consume(e, (id)b->buffer, MTLStageDispatch, YES);
      e->base[b->index] = b->buffer ? [(id<MTLBuffer>)b->buffer gpuAddress] : 0;
      [compute_table(e) setAddress:b->buffer ? e->base[b->index] + b->offset : 0 atIndex:b->index];
      break;
    }
    case WMTComputeCommandSetBufferOffset: {
      const struct wmtcmd_compute_setbufferoffset *b = (const void *)next;
      [compute_table(e) setAddress:e->base[b->index] + b->offset atIndex:b->index];
      break;
    }
    case WMTComputeCommandSetBytes: {
      const struct wmtcmd_compute_setbytes *b = (const void *)next;
      MTLGPUAddress a = [e->cb bumpAllocate:b->bytes.ptr length:b->length];
      [compute_table(e) setAddress:a atIndex:b->index];
      break;
    }
    case WMTComputeCommandSetTexture: {
      const struct wmtcmd_compute_settexture *t = (const void *)next;
      compute_consume(e, (id)t->texture, MTLStageDispatch, YES);
      [compute_table(e) setTexture:resource_id((id<MTLTexture>)t->texture) atIndex:t->index];
      break;
    }
    case WMTComputeCommandUpdateFence: {
      const struct wmtcmd_compute_fence_op *f = (const void *)next;
      [encoder updateFence:(id<MTLFence>)f->fence afterEncoderStages:dispatch_stages];
      break;
    }
    case WMTComputeCommandWaitForFence: {
      const struct wmtcmd_compute_fence_op *f = (const void *)next;
      [encoder waitForFence:(id<MTLFence>)f->fence beforeEncoderStages:dispatch_stages];
      break;
    }
    case WMTComputeCommandMemoryBarrier:
      [encoder barrierAfterEncoderStages:dispatch_stages
                     beforeEncoderStages:dispatch_stages
                       visibilityOptions:MTL4VisibilityOptionDevice];
      break;
    case WMTComputeCommandExecuteCommandsInBuffer: {
      const struct wmtcmd_compute_executecommands *x = (const void *)next;
      compute_consume(e, (id)x->indirect_command_buffer, MTLStageDispatch, NO);
      [encoder executeCommandsInBuffer:(id<MTLIndirectCommandBuffer>)x->indirect_command_buffer
                             withRange:NSMakeRange(x->location, x->length)];
      break;
    }
    }
    next = next->next.ptr;
  }
}

/* a blit waits for earlier work on what it touches: other encoders (queue barrier, blit stage only) and earlier blits of
   this encoder (read-after-write, write-after-write, write-after-read) */
static void
blit_hazard(DXMTM4ComputeEncoder *e, id src, id dst) {
  compute_consume(e, src, MTLStageBlit, NO);
  compute_consume(e, dst, MTLStageBlit, YES);
  BOOL hazard = NO;
  for (unsigned i = 0; i < e->nwritten && !hazard; i++)
    hazard = (src && e->written[i] == src) || (dst && e->written[i] == dst);
  for (unsigned i = 0; i < e->nread && !hazard; i++)
    hazard = dst && e->read[i] == dst;
  if (hazard || e->nwritten == 64 || e->nread == 64) {
    [e->enc barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
    e->nwritten = 0;
    e->nread = 0;
  }
  if (dst)
    e->written[e->nwritten++] = dst;
  if (src)
    e->read[e->nread++] = src;
}

void
dxmt_m4_blit_encode(id obj, const struct wmtcmd_base *next) {
  DXMTM4ComputeEncoder *e = (DXMTM4ComputeEncoder *)obj;
  id<MTL4ComputeCommandEncoder> encoder = e->enc;
  const MTLStages blit_stages = MTLStageBlit;
  while (next) {
    switch ((enum WMTBlitCommandType)next->type) {
    default:
      break;
    case WMTBlitCommandNop:
      break;
    case WMTBlitCommandCopyFromBufferToBuffer: {
      const struct wmtcmd_blit_copy_from_buffer_to_buffer *b = (const void *)next;
      blit_hazard(e, (id)b->src, (id)b->dst);
      [encoder copyFromBuffer:(id<MTLBuffer>)b->src
                 sourceOffset:b->src_offset
                     toBuffer:(id<MTLBuffer>)b->dst
            destinationOffset:b->dst_offset
                         size:b->copy_length];
      break;
    }
    case WMTBlitCommandCopyFromBufferToTexture: {
      const struct wmtcmd_blit_copy_from_buffer_to_texture *b = (const void *)next;
      blit_hazard(e, (id)b->src, (id)b->dst);
      [encoder copyFromBuffer:(id<MTLBuffer>)b->src
                 sourceOffset:b->src_offset
            sourceBytesPerRow:b->bytes_per_row
          sourceBytesPerImage:b->bytes_per_image
                   sourceSize:MTLSizeMake(b->size.width, b->size.height, b->size.depth)
                    toTexture:(id<MTLTexture>)b->dst
             destinationSlice:b->slice
             destinationLevel:b->level
            destinationOrigin:MTLOriginMake(b->origin.x, b->origin.y, b->origin.z)];
      break;
    }
    case WMTBlitCommandCopyFromBufferToTextureWithBlitOption: {
      const struct wmtcmd_blit_copy_from_buffer_to_texture_withblitoption *b = (const void *)next;
      blit_hazard(e, (id)b->src, (id)b->dst);
      [encoder copyFromBuffer:(id<MTLBuffer>)b->src
                 sourceOffset:b->src_offset
            sourceBytesPerRow:b->bytes_per_row
          sourceBytesPerImage:b->bytes_per_image
                   sourceSize:MTLSizeMake(b->size.width, b->size.height, b->size.depth)
                    toTexture:(id<MTLTexture>)b->dst
             destinationSlice:b->slice
             destinationLevel:b->level
            destinationOrigin:MTLOriginMake(b->origin.x, b->origin.y, b->origin.z)
                      options:(MTLBlitOption)b->options];
      break;
    }
    case WMTBlitCommandCopyFromTextureToBuffer: {
      const struct wmtcmd_blit_copy_from_texture_to_buffer *b = (const void *)next;
      blit_hazard(e, (id)b->src, (id)b->dst);
      [encoder copyFromTexture:(id<MTLTexture>)b->src
                   sourceSlice:b->slice
                   sourceLevel:b->level
                  sourceOrigin:MTLOriginMake(b->origin.x, b->origin.y, b->origin.z)
                    sourceSize:MTLSizeMake(b->size.width, b->size.height, b->size.depth)
                      toBuffer:(id<MTLBuffer>)b->dst
             destinationOffset:b->offset
        destinationBytesPerRow:b->bytes_per_row
      destinationBytesPerImage:b->bytes_per_image];
      break;
    }
    case WMTBlitCommandCopyFromTextureToBufferWithBlitOption: {
      const struct wmtcmd_blit_copy_from_texture_to_buffer_withblitoption *b = (const void *)next;
      blit_hazard(e, (id)b->src, (id)b->dst);
      [encoder copyFromTexture:(id<MTLTexture>)b->src
                   sourceSlice:b->slice
                   sourceLevel:b->level
                  sourceOrigin:MTLOriginMake(b->origin.x, b->origin.y, b->origin.z)
                    sourceSize:MTLSizeMake(b->size.width, b->size.height, b->size.depth)
                      toBuffer:(id<MTLBuffer>)b->dst
             destinationOffset:b->offset
        destinationBytesPerRow:b->bytes_per_row
      destinationBytesPerImage:b->bytes_per_image
                       options:(MTLBlitOption)b->options];
      break;
    }
    case WMTBlitCommandCopyFromTextureToTexture: {
      const struct wmtcmd_blit_copy_from_texture_to_texture *b = (const void *)next;
      blit_hazard(e, (id)b->src, (id)b->dst);
      [encoder copyFromTexture:(id<MTLTexture>)b->src
                   sourceSlice:b->src_slice
                   sourceLevel:b->src_level
                  sourceOrigin:MTLOriginMake(b->src_origin.x, b->src_origin.y, b->src_origin.z)
                    sourceSize:MTLSizeMake(b->src_size.width, b->src_size.height, b->src_size.depth)
                     toTexture:(id<MTLTexture>)b->dst
              destinationSlice:b->dst_slice
              destinationLevel:b->dst_level
             destinationOrigin:MTLOriginMake(b->dst_origin.x, b->dst_origin.y, b->dst_origin.z)];
      break;
    }
    case WMTBlitCommandCopyTexture: {
      const struct wmtcmd_blit_copy_texture *b = (const void *)next;
      blit_hazard(e, (id)b->src, (id)b->dst);
      [encoder copyFromTexture:(id<MTLTexture>)b->src toTexture:(id<MTLTexture>)b->dst];
      break;
    }
    case WMTBlitCommandGenerateMipmaps: {
      const struct wmtcmd_blit_generate_mipmaps *b = (const void *)next;
      blit_hazard(e, (id)b->texture, (id)b->texture);
      [encoder generateMipmapsForTexture:(id<MTLTexture>)b->texture];
      break;
    }
    case WMTBlitCommandUpdateFence: {
      const struct wmtcmd_blit_fence_op *f = (const void *)next;
      [encoder updateFence:(id<MTLFence>)f->fence afterEncoderStages:blit_stages];
      break;
    }
    case WMTBlitCommandWaitForFence: {
      const struct wmtcmd_blit_fence_op *f = (const void *)next;
      [encoder waitForFence:(id<MTLFence>)f->fence beforeEncoderStages:blit_stages];
      break;
    }
    case WMTBlitCommandFillBuffer: {
      const struct wmtcmd_blit_fillbuffer *b = (const void *)next;
      blit_hazard(e, 0, (id)b->buffer);
      [encoder fillBuffer:(id<MTLBuffer>)b->buffer range:NSMakeRange(b->offset, b->length) value:b->value];
      break;
    }
    case WMTBlitCommandResolveCounters: {
      /* resolved on the command buffer once this encoder has ended */
      const struct wmtcmd_blit_resolvecounters *r = (const void *)next;
      compute_consume(e, (id)r->dst_buffer, MTLStageBlit, YES);
      struct dxmt_resolve_op op = {[(id<MTL4CounterHeap>)r->sample_buffer retain], NSMakeRange(r->start, r->len),
                                   [(id<MTLBuffer>)r->dst_buffer retain], r->dst_offset};
      if (!e->resolves)
        e->resolves = [[NSMutableArray alloc] init];
      [e->resolves addObject:[NSValue valueWithBytes:&op objCType:@encode(struct dxmt_resolve_op)]];
      break;
    }
    case WMTBlitCommandResetCommandsInBuffer: {
      const struct wmtcmd_blit_resetcommands *r = (const void *)next;
      blit_hazard(e, nil, (id)r->indirect_command_buffer);
      [encoder resetCommandsInBuffer:(id<MTLIndirectCommandBuffer>)r->indirect_command_buffer
                           withRange:NSMakeRange(r->location, r->length)];
      break;
    }
    }
    next = next->next.ptr;
  }
}

/* ------------------------------------------------------------------------------------------------------------- */
/* end encoding                                                                                                    */
/* ------------------------------------------------------------------------------------------------------------- */

bool
dxmt_m4_is_encoder(id obj) {
  return [obj isKindOfClass:[DXMTM4RenderEncoder class]] || [obj isKindOfClass:[DXMTM4ComputeEncoder class]];
}

void
dxmt_m4_encoder_end(id obj) {
  if ([obj isKindOfClass:[DXMTM4RenderEncoder class]]) {
    DXMTM4RenderEncoder *e = (DXMTM4RenderEncoder *)obj;
    [e->enc endEncoding];
    [e->cb->queue commitPending:&e->trk];
    return;
  }
  DXMTM4ComputeEncoder *e = (DXMTM4ComputeEncoder *)obj;
  if (e->end_heap)
    [e->enc writeTimestampWithGranularity:MTL4TimestampGranularityPrecise intoHeap:e->end_heap atIndex:e->end_index];
  [e->enc endEncoding];
  [e->cb->queue commitPending:&e->trk];
  for (NSValue *v in e->resolves) {
    struct dxmt_resolve_op op;
    [v getValue:&op];
    MTL4BufferRange range = MTL4BufferRangeMake([op.dst gpuAddress] + op.dst_offset, [op.dst length] - op.dst_offset);
    [e->cb->cb resolveCounterHeap:op.heap withRange:op.range intoBuffer:range waitFence:nil updateFence:nil];
    [op.heap release];
    [op.dst release];
  }
  [e->resolves removeAllObjects];
}

/* ------------------------------------------------------------------------------------------------------------- */
/* MetalFX 4 and timestamps                                                                                         */
/* ------------------------------------------------------------------------------------------------------------- */

id
dxmt_m4_new_temporal_scaler(id<MTLDevice> device, id desc) {
  DXMTM4State *s = dxmt_m4_state(device);
  return (id)[(MTLFXTemporalScalerDescriptor *)desc newTemporalScalerWithDevice:device compiler:s->compiler];
}

id
dxmt_m4_new_spatial_scaler(id<MTLDevice> device, id desc) {
  DXMTM4State *s = dxmt_m4_state(device);
  return (id)[(MTLFXSpatialScalerDescriptor *)desc newSpatialScalerWithDevice:device compiler:s->compiler];
}

void
dxmt_m4_cb_encode_scaler(id obj, id scaler) {
  DXMTM4CommandBuffer *c = (DXMTM4CommandBuffer *)obj;
  DXMTM4Queue *q = c->queue;
  /* DXMT always gives the scaler an MTLFence and fences the passes around it: MetalFX orders itself with that fence */
  if ([(id<MTLFXSpatialScalerBase>)scaler fence]) {
    [c prepareEncoder];
    [(id<MTL4FXTemporalScaler>)scaler encodeToCommandBuffer:c->cb];
    return;
  }
  /* no fence: MetalFX records its own encoders and knows nothing of our barriers, so fence it on both sides with queue
     events; everything before the event has finished afterwards, so the hazard table can start again */
  if (!q->order)
    q->order = [q->device newSharedEvent];
  [c prepareEncoder];
  [c closeSegment:NO];
  uint64_t v = ++q->order_value;
  [q->queue signalEvent:q->order value:v];
  [q->queue waitForEvent:q->order value:v];
  [c beginSegment];
  c->segment_has_work = YES;
  [(id<MTL4FXTemporalScaler>)scaler encodeToCommandBuffer:c->cb];
  [c closeSegment:NO];
  v = ++q->order_value;
  [q->queue signalEvent:q->order value:v];
  [q->queue waitForEvent:q->order value:v];
  [c beginSegment];
  [q clearHazards];
}

id
dxmt_m4_new_timestamp_heap(id<MTLDevice> device, uint64_t count) {
  MTL4CounterHeapDescriptor *d = [[MTL4CounterHeapDescriptor alloc] init];
  d.type = MTL4CounterHeapTypeTimestamp;
  /* MUL-04: Metal 4 debug layer aborts if MTL4CounterHeap count exceeds 4096. */
  d.count = count > 4096 ? 4096 : (count ? count : 1);
  NSError *err = nil;
  id h = [device newCounterHeapWithDescriptor:d error:&err];
  [d release];
  return h;
}

/* ------------------------------------------------------------------------------------------------------------- */
/* libraries, functions, pipelines and archives, compiled by an MTL4Compiler                                       */
/* ------------------------------------------------------------------------------------------------------------- */

/* an MTLFunction does not say which library and constants it came from; MTL4 pipelines are described by exactly that */
@interface DXMTM4FunctionMeta : NSObject {
@public
  id<MTLLibrary> library;
  NSString *name;
  MTLFunctionConstantValues *constants;
}
@end

@implementation DXMTM4FunctionMeta
- (void)dealloc {
  [library release];
  [name release];
  [constants release];
  [super dealloc];
}
@end

static char kDXMTM4FnKey;

void
dxmt_m4_tag_function(id fn, id<MTLLibrary> library, NSString *name, MTLFunctionConstantValues *constants) {
  if (!fn || !dxmt_m4_enabled([library device]))
    return;
  DXMTM4FunctionMeta *m = [[DXMTM4FunctionMeta alloc] init];
  m->library = [library retain];
  m->name = [name copy];
  m->constants = [constants copy];
  objc_setAssociatedObject(fn, &kDXMTM4FnKey, m, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  [m release];
}

/* autoreleased; nil when the function was not created through winemetal */
static MTL4FunctionDescriptor *
m4_func_desc(obj_handle_t handle) {
  if (!handle)
    return nil;
  DXMTM4FunctionMeta *m = objc_getAssociatedObject((id)handle, &kDXMTM4FnKey);
  if (!m)
    return nil;
  MTL4LibraryFunctionDescriptor *lf = [[[MTL4LibraryFunctionDescriptor alloc] init] autorelease];
  lf.library = m->library;
  lf.name = m->name;
  if (!m->constants)
    return lf;
  MTL4SpecializedFunctionDescriptor *sf = [[[MTL4SpecializedFunctionDescriptor alloc] init] autorelease];
  sf.functionDescriptor = lf;
  sf.constantValues = m->constants;
  return sf;
}

id
dxmt_m4_new_library_with_source(id<MTLDevice> device, NSString *source, MTLCompileOptions *options, NSError **err) {
  MTL4LibraryDescriptor *ld = [[MTL4LibraryDescriptor alloc] init];
  ld.source = source;
  ld.options = options;
  id lib = [dxmt_m4_state(device)->compiler newLibraryWithDescriptor:ld error:err];
  [ld release];
  return lib;
}

/* winemetal's "binary archive": a pipeline serializer (with its own compiler) that records what gets compiled, and/or
   a read-only MTL4Archive opened from the same file */
@interface DXMTM4Archive : NSObject {
@public
  id<MTL4Archive> archive;
  id<MTL4PipelineDataSetSerializer> serializer;
  id<MTL4Compiler> compiler;
}
@end

@implementation DXMTM4Archive
- (void)dealloc {
  [archive release];
  [serializer release];
  [compiler release];
  [super dealloc];
}
@end

id
dxmt_m4_new_binary_archive(id<MTLDevice> device, NSURL *url, NSError **err) {
  DXMTM4Archive *a = [[DXMTM4Archive alloc] init];
  if (url && [[NSFileManager defaultManager] fileExistsAtPath:[url path]]) {
    NSError *ignore = nil;
    a->archive = [device newArchiveWithURL:url error:&ignore];
  }
  MTL4PipelineDataSetSerializerDescriptor *sd = [[MTL4PipelineDataSetSerializerDescriptor alloc] init];
  sd.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
  a->serializer = [device newPipelineDataSetSerializerWithDescriptor:sd];
  [sd release];
  MTL4CompilerDescriptor *cd = [[MTL4CompilerDescriptor alloc] init];
  cd.pipelineDataSetSerializer = a->serializer;
  a->compiler = [device newCompilerWithDescriptor:cd error:err];
  [cd release];
  if (!a->compiler) {
    [a release];
    return nil;
  }
  return a;
}

bool
dxmt_m4_is_archive(id obj) {
  return [obj isKindOfClass:[DXMTM4Archive class]];
}

bool
dxmt_m4_archive_serialize(id archive, NSURL *url, NSError **err) {
  return [((DXMTM4Archive *)archive)->serializer serializeAsArchiveAndFlushToURL:url error:err];
}

static NSError *
miss_error(void) {
  return [NSError errorWithDomain:@"DXMTM4Archive"
                             code:1
                         userInfo:@{NSLocalizedDescriptionKey : @"pipeline not found in the archive"}];
}

/* kind: 0 compute, 1 render (any render descriptor). Returns +1. */
static id
m4_compile(id<MTLDevice> device, obj_handle_t serialize_to, const void *lookups, uint8_t nlookups, bool fail_on_miss,
           MTL4PipelineDescriptor *desc, int kind, NSError **err) {
  DXMTM4State *state = dxmt_m4_state(device);
  id<MTL4Compiler> compiler = state->compiler;
  if (serialize_to && dxmt_m4_is_archive((id)serialize_to) && ((DXMTM4Archive *)serialize_to)->compiler)
    compiler = ((DXMTM4Archive *)serialize_to)->compiler;
  NSMutableArray *archives = nil;
  const obj_handle_t *handles = lookups;
  for (unsigned i = 0; handles && i < nlookups; i++) {
    if (!dxmt_m4_is_archive((id)handles[i]) || !((DXMTM4Archive *)handles[i])->archive)
      continue;
    if (!archives)
      archives = [NSMutableArray array];
    [archives addObject:((DXMTM4Archive *)handles[i])->archive];
  }
  id pso = nil;
  if (fail_on_miss) {
    for (id<MTL4Archive> a in archives) {
      NSError *local = nil;
      pso = kind == 0 ? (id)[a newComputePipelineStateWithDescriptor:(MTL4ComputePipelineDescriptor *)desc error:&local]
                      : (id)[a newRenderPipelineStateWithDescriptor:desc error:&local];
      if (pso)
        break;
    }
    if (!pso && err)
      *err = miss_error();
  } else {
    MTL4CompilerTaskOptions *opts = nil;
    if (archives.count) {
      opts = [[[MTL4CompilerTaskOptions alloc] init] autorelease];
      opts.lookupArchives = archives;
    }
    pso = kind == 0 ? (id)[compiler newComputePipelineStateWithDescriptor:(MTL4ComputePipelineDescriptor *)desc
                                                  compilerTaskOptions:opts
                                                                error:err]
                    : (id)[compiler newRenderPipelineStateWithDescriptor:desc compilerTaskOptions:opts error:err];
  }
  if (pso)
    g_stat_psos++;
  return pso;
}

static inline MTL4IndirectCommandBufferSupportState
m4_icb(bool v) {
  return v ? MTL4IndirectCommandBufferSupportStateEnabled : MTL4IndirectCommandBufferSupportStateDisabled;
}

static void
m4_colors(MTL4RenderPipelineColorAttachmentDescriptorArray *arr, const struct WMTColorAttachmentBlendInfo *c) {
  for (unsigned i = 0; i < 8; i++) {
    MTLPixelFormat pf = to_metal_pixel_format(c[i].pixel_format);
    if (pf == MTLPixelFormatInvalid)
      continue;
    MTL4RenderPipelineColorAttachmentDescriptor *a = arr[i];
    a.pixelFormat = pf;
    a.blendingState = c[i].blending_enabled ? MTL4BlendStateEnabled : MTL4BlendStateDisabled;
    a.writeMask = (MTLColorWriteMask)c[i].write_mask;
    a.alphaBlendOperation = (MTLBlendOperation)c[i].alpha_blend_operation;
    a.rgbBlendOperation = (MTLBlendOperation)c[i].rgb_blend_operation;
    a.sourceRGBBlendFactor = (MTLBlendFactor)c[i].src_rgb_blend_factor;
    a.sourceAlphaBlendFactor = (MTLBlendFactor)c[i].src_alpha_blend_factor;
    a.destinationRGBBlendFactor = (MTLBlendFactor)c[i].dst_rgb_blend_factor;
    a.destinationAlphaBlendFactor = (MTLBlendFactor)c[i].dst_alpha_blend_factor;
  }
}

id
dxmt_m4_new_compute_pso(id<MTLDevice> device, const struct WMTComputePipelineInfo *info, NSError **err) {
  MTL4FunctionDescriptor *fd = m4_func_desc(info->compute_function);
  if (!fd)
    return nil; /* not ours to build: the caller falls back to Metal 3 */
  MTL4ComputePipelineDescriptor *d = [[MTL4ComputePipelineDescriptor alloc] init];
  d.computeFunctionDescriptor = fd;
  d.threadGroupSizeIsMultipleOfThreadExecutionWidth = info->tgsize_is_multiple_of_sgwidth;
  d.supportIndirectCommandBuffers = m4_icb(info->support_indirect_command_buffers);
  id pso = m4_compile(device, info->binary_archive_for_serialization, info->binary_archives_for_lookup.ptr,
                      info->num_binary_archives_for_lookup, info->fail_on_binary_archive_miss, d, 0, err);
  [d release];
  return pso;
}

id
dxmt_m4_new_render_pso(id<MTLDevice> device, const struct WMTRenderPipelineInfo *info, NSError **err,
                       bool *fallback_m3) {
  /* Metal 4 pipelines have no logic operation (a private Metal 3 property) */
  MTL4FunctionDescriptor *vf = m4_func_desc(info->vertex_function);
  MTL4FunctionDescriptor *ff = m4_func_desc(info->fragment_function);
  if (info->logic_operation_enabled || !vf || (info->fragment_function && !ff)) {
    *fallback_m3 = true;
    return nil;
  }
  MTL4RenderPipelineDescriptor *d = [[MTL4RenderPipelineDescriptor alloc] init];
  d.vertexFunctionDescriptor = vf;
  d.fragmentFunctionDescriptor = ff;
  m4_colors(d.colorAttachments, info->colors);
  d.alphaToCoverageState = info->alpha_to_coverage_enabled ? MTL4AlphaToCoverageStateEnabled : MTL4AlphaToCoverageStateDisabled;
  d.rasterizationEnabled = info->rasterization_enabled;
  d.rasterSampleCount = info->raster_sample_count ? info->raster_sample_count : 1;
  d.inputPrimitiveTopology = (MTLPrimitiveTopologyClass)info->input_primitive_topology;
  d.supportIndirectCommandBuffers = m4_icb(info->support_indirect_command_buffers);
  id pso = m4_compile(device, info->binary_archive_for_serialization, info->binary_archives_for_lookup.ptr,
                      info->num_binary_archives_for_lookup, info->fail_on_binary_archive_miss, d, 1, err);
  [d release];
  return pso;
}

id
dxmt_m4_new_mesh_pso(id<MTLDevice> device, const struct WMTMeshRenderPipelineInfo *info, NSError **err,
                     bool *fallback_m3) {
  MTL4FunctionDescriptor *of = m4_func_desc(info->object_function);
  MTL4FunctionDescriptor *mf = m4_func_desc(info->mesh_function);
  MTL4FunctionDescriptor *ff = m4_func_desc(info->fragment_function);
  if (info->logic_operation_enabled || !mf || (info->object_function && !of) ||
      (info->fragment_function && !ff)) {
    *fallback_m3 = true;
    return nil;
  }
  MTL4MeshRenderPipelineDescriptor *d = [[MTL4MeshRenderPipelineDescriptor alloc] init];
  d.objectFunctionDescriptor = of;
  d.meshFunctionDescriptor = mf;
  d.fragmentFunctionDescriptor = ff;
  m4_colors(d.colorAttachments, info->colors);
  d.alphaToCoverageState = info->alpha_to_coverage_enabled ? MTL4AlphaToCoverageStateEnabled : MTL4AlphaToCoverageStateDisabled;
  d.rasterizationEnabled = info->rasterization_enabled;
  d.rasterSampleCount = info->raster_sample_count ? info->raster_sample_count : 1;
  d.payloadMemoryLength = info->payload_memory_length;
  d.meshThreadgroupSizeIsMultipleOfThreadExecutionWidth = info->mesh_tgsize_is_multiple_of_sgwidth;
  d.objectThreadgroupSizeIsMultipleOfThreadExecutionWidth = info->object_tgsize_is_multiple_of_sgwidth;
  d.supportIndirectCommandBuffers = m4_icb(info->support_indirect_command_buffers);
  id pso = m4_compile(device, info->binary_archive_for_serialization, info->binary_archives_for_lookup.ptr,
                      info->num_binary_archives_for_lookup, info->fail_on_binary_archive_miss, d, 1, err);
  [d release];
  return pso;
}

id
dxmt_m4_new_tile_pso(id<MTLDevice> device, const struct WMTTileRenderPipelineInfo *info, NSError **err) {
  MTL4FunctionDescriptor *tf = m4_func_desc(info->tile_function);
  if (!tf)
    return nil;
  MTL4TileRenderPipelineDescriptor *d = [[MTL4TileRenderPipelineDescriptor alloc] init];
  d.tileFunctionDescriptor = tf;
  for (unsigned i = 0; i < 8; i++) {
    MTLPixelFormat pf = to_metal_pixel_format(info->color_formats[i]);
    if (pf != MTLPixelFormatInvalid)
      d.colorAttachments[i].pixelFormat = pf;
  }
  d.rasterSampleCount = info->raster_sample_count ? info->raster_sample_count : 1;
  d.threadgroupSizeMatchesTileSize = info->tgsize_matches_tile_size;
  id pso = m4_compile(device, info->binary_archive_for_serialization, info->binary_archives_for_lookup.ptr,
                      info->num_binary_archives_for_lookup, info->fail_on_binary_archive_miss, d, 1, err);
  [d release];
  return pso;
}
