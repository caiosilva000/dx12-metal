# Progress notes and decisions

Newest first. Each entry says what was verified (and how) versus what is still assumed.

---

## 2026-11-28 — Experimental voxel-cone GI + bitmask shadows (not wired into the layer)

`experimental/lighting_override/`, written at the user's request as a Lumen/VSM replacement:
- `VoxelInject.metal`: 64^3 grid injected from depth + lit colour every 4th frame. One packed word
  per voxel (stamp | luminance | RGB565) merged with `atomic_fetch_max` (1 MB), plus decay.
  `voxel_resolve` expands it to an RGBA16F 3D texture (averaged mips, for cones) and an R8 occupancy
  texture (max mips, for shadow rays).
- `LightingKernels.metal`: `bitmask_shadow` (8 cone rays x 6 steps, one bit each,
  `popcount` → penumbra) and `voxel_cone_gi` (4 screen-space steps reusing last frame, else
  4 diffuse cones + 1 specular cone).
- `LightingHook.mm`: classifies compute dispatches by entry-point prefix and thread-group size,
  cached per pipeline id:
  - `VirtualShadowMapProjection` → shadow kernel into its UAV;
  - `ScreenProbeIntegrate` → GI kernel into its UAV;
  - other VSM / Lumen passes → dropped;
  - everything else → runs normally.
  Objective-C++ because Metal 4 is Objective-C only here. No allocation per dispatch.
- `test_lighting.mm`: a synthetic top-down scene at 1130x636 run through the hook. Results:
  - classification correct (VSM / ScreenProbe replaced, Lumen scene dropped, TSR passed through);
  - shadow band where expected (visibility 0.27 next to the box, 1.0 on the far floor);
  - GI finite;
  - **~1.2-1.5 ms GPU per frame** on the M1 Pro once warm (2.9 ms in the first frames).

Bugs found while testing:
- Writing each mip through its own texture view, then reading the next level through another
  view, was not ordered by a Dispatch→Dispatch barrier, with or without `ResourceAlias`: mip 1
  came out a quarter written, mip 2 empty. Writing and reading the whole texture with a level
  argument fixed it.
- Averaged mips thin a one-voxel surface to 1/2^mip, so shadow rays need max-mipped occupancy.
- The far samples must be lifted by one coarse cell, or the start surface shadows itself.

**Why it is not wired in:**
- UE's lighting reads these passes' outputs in engine-specific formats. The VSM projection writes
  packed shadow-mask bits, and Lumen's integrate pass feeds later Lumen passes. Writing our float
  results into those UAVs is only an approximation.
- The camera matrices must be read from UE's View uniform buffer at per-version offsets.
- Screen-injected voxels only know surfaces the camera saw: occluders behind or beside the view
  cast no shadow, unlike VSM.
- Expedition 33 already runs with SSGI instead of Lumen, and with `D3D12METAL_FAST_SHADOWS=1`
  without VSM. That leaves little to replace there.

---

## 2026-11-28 — Memory trimmed for 16 GB Macs; the Nanite quit is a crash in Nanite streaming

**Memory.**
- `D3D12MTL_MEMDUMP=1` and `footprint` in gameplay show no growth over time (no leak).
- The process uses ~9.3-10 GB: ~3.5 GB is the game's own memory under Wine ("Untagged"), and
  Metal is 2.7-4.1 GB.
- The largest Metal items:
  - Nanite's streaming pool, 576 MB, which exists even with `r.Nanite=0`;
  - virtual texture pools (BC textures 8-16K wide), ~490 MB;
  - ~20 32 MB buffers of Unreal's own;
  - our upload ring 36 MB.
- Steam tool, 16 GB Macs, UE5:
  - `r.Nanite.Streaming.StreamingPoolSize=256` with `D3D12METAL_NANITE=1`, else 64;
  - `r.VT.PoolSizeScale=0.5`.
- Expedition 33 with Nanite: Metal 3.7-4.1 → 3.2 GB, same fps (~23 with fast shadows), no visible
  texture blur. Without Nanite: 2.8 GB, picture and fps unchanged, no quit.

**The quit with Nanite is a game crash.** It was caught with `WINEDEBUG=+seh` in 3 runs.
- An access violation in `SandFall-Win64-Shipping.exe` at +0x3B80821 / +0x3B8078E.
- The function takes a page index, then reads and writes `table[index]` (8-byte entries).
- Its caller (+0x3B7F2D0) walks a page's dependency list (`0x68`: 20-byte page entries with a
  16-bit count at +0x10; `0x78`: dependency indices). This is Nanite streaming, handling the page
  requests the GPU wrote and the CPU read back.
- The faulting addresses are garbage (`0xFFFFFFFD…`, from a negative index), so a request names a
  page that does not exist.
- The address is not in any buffer the layer maps (`D3D12MTL_LOG_MAPS=1` logs them all).
- `r.Nanite.Streaming.Async=0` still quit once in 4.
- `D3D12MTL_SYNC_SUBMIT` (CPU waits for every submit) killed the game at start-up. Some submits
  wait on events the blocked thread signals later. Removed.
- Leading guess: the GPU produces a bad request now and then. Candidates are a race in how
  installed pages reach the GPU (Nanite's `ScatterCopyCS` page uploads), or in the emulated
  visibility buffer feeding feedback. Not resolved; Nanite stays opt-in.

---

## 2026-11-28 — Fast shadows (CSM + PCF) option; the checkerboard was shadow acne

**Symptom.** `r.Shadow.Virtual.Enable=0` (cascaded shadow maps instead of virtual shadow maps)
showed square tiles of light and shade on the ivy wall, the ground and the character's jacket.
It happens without Nanite too, and also with deferred clears off.

**Cause.**
- At the game's Low shadow quality the projection shader (`ShadowProjectionNoTransformVS` / `Main`,
  dumped with `D3D12MTL_DUMP_DIR` + `D3D12MTL_DUMP_MATCH`, which now matches "vs/ps") takes **one
  point sample** of `ShadowDepthTexture` (`sampleLevel`) and compares it by hand. That is
  classic shadow acne: a world-aligned checkerboard the size of a shadow-map texel.
- `r.Shadow.CSMDepthBias=100 r.Shadow.CSMSlopeScaleDepthBias=30` removes it, and so does PCF
  (`r.ShadowQuality=5`). Shadows stay correct in both (`docs`: ground crops of VSM, CSM, CSM+bias,
  CSM+PCF were compared).
- Why D3D needs no extra bias here is not known: same D16 path, same comparison.

**Option.** `D3D12METAL_FAST_SHADOWS=1` in `d3d12-metal.conf` makes the Steam tool write
`r.Shadow.Virtual.Enable=0 r.ShadowQuality=5`. Without the option it writes
`r.Shadow.Virtual.Enable=1` and removes `r.ShadowQuality=5`. `r.Nanite`, `r.Shadow.Virtual.Enable`
and `r.ShadowQuality` are now rewritten on every launch, so options can be turned off again. The
merge was dry-run with bash: an earlier zsh test failed only because zsh does not split words.

**Results**, Expedition 33, emulated Nanite plus fast shadows:

| view | VSM (default) | fast shadows |
|---|---|---|
| greenhouse | 17.9 fps | 23 fps |
| other views | 12.4 fps | 16 fps |

- No acne, soft shadows.
- 0 GPU errors.

**Open: the game sometimes quits with Nanite on.**
- 3 of 5 Nanite runs without `WINEDEBUG=+seh` quit 10-60 s into gameplay. All 3 runs with
  `+seh` played through.
- A quit shows as `RtlQueryProcessDebugInformation` from the game's crash handler (Sentry) at
  the end of the log. Neither Sentry nor Unreal writes a report or minidump under Wine.
- `+seh` logs no access violation in good runs; it only slows exception dispatch, which points
  to a timing race.
- Candidates:
  - a Nanite streaming readback read too early;
  - a race in the game's own threads under FEX;
  - memory pressure (game footprint ~9.7 GB, swap 4.5 of 6 GB used).
- Never seen with Nanite off.

---

## 2026-11-28 — Review of a proposed "UE5 on Apple silicon" optimization plan

A plan the user forwarded, checked item by item against this project and its measurements:

- **CPU translation**
  - *AOT cache of translated blocks*: already there. FEX's disk cache (`RWCacheDB_*.foz` in the
    prefix) is active.
  - *Thunking PhysX/math/SIMD to native*: not applicable. UE5 uses Chaos, linked into the game
    executable; FEX thunks exist for host libraries (GL/Vulkan on Linux), not for code inside a
    Windows .exe.
  - *Hardware TSO*: already on (`FEX_HARDWARE_TSO`, `thread_set_x86_64_compat`).
  - *Zero copy / everything Shared*: upload and readback heaps are already shared memory.
    GPU-only resources stay Private on purpose: that allows lossless compression and is faster on
    the GPU.
- **Shaders and threads**
  - *Precompiled binary archive*: MSC output is cached on disk, and Metal caches its GPU
    binaries. A warm start compiles 4703 pipelines in ~4 s, so an MTL4Archive gains little.
  - *Pin to P-cores / QoS user-interactive*: tried. Wine threads refuse the QoS change (EPERM);
    raising the sched priority instead gave no fps change. macOS has no core pinning.
- **Nanite**
  - *M2+ native 64-bit atomics*: now done. The emulation applies only to Apple7
    (`emulate_atomic64`). Apple8+ keeps the shaders' own atomics, and `D3D12MTL_ATOMIC64_EMU=2`
    forces the emulation. Not testable here (M1).
  - *SIMD-group pre-reduction, "85 % fewer atomics"*: it helps only when lanes of one SIMD group
    hit the same pixel at the same time. In Nanite's rasterizers lanes mostly write different
    pixels. The whole emulation costs ~8.5 ms per frame (17.9 fps vs 21.2 with atomics removed),
    so no reduction can gain more than that.
  - *Separate 32-bit depth and id buffers, lock-free*: this is what the emulation already does
    (high and low words). Two buffers do not remove the race between the depth winner and its id
    write.
- **Lumen**
  - *Software RT*: M1 has no ray-tracing hardware, so Lumen is already software. We use SSGI
    instead (Lumen 6-27 ms per frame).
  - *Imageblocks between Nanite and Lumen passes*: not possible from a translation layer. These
    are separate compute passes; tile memory lives only inside one render pass.
- **"1-2 ms target"**: not realistic. This view's frame is ~56 ms of GPU work with Nanite and
  ~30 ms without; the translation layer's own CPU cost is ~4-6 ms per frame on another thread.

---

## 2026-11-28 — Speeding up the Nanite emulation: what the time is, what helped, what cannot

All runs: Expedition 33, same save and greenhouse view, FSR Quality, `D3D12MTL_ATOMIC64_EMU=1`
`r.Nanite=1`, watchdog on, 0 GPU errors.

| variant | fps |
|---|---|
| no Nanite (reference) | ~33 |
| emulation, straight-line (three atomics, now the default) | 17.9 |
| emulation, branchy (`D3D12MTL_A64_BRANCH=1`: losers skip two atomics) | 17.3 |
| atomics removed (`D3D12MTL_A64_NOOP=1`, measurement only, wrong picture) | 21.2 |
| `r.Nanite.MaxPixelsPerEdge=2` / `=4` | 12.6 / 11.6 (slower) |
| `r.Nanite.MinPixelsPerEdgeHW=1000` (more compute raster) | 17.3 |
| `r.Shadow.Virtual.ResolutionLodBias{Directional,Local}=1.5` | 17.3 |
| `r.Shadow.Virtual.Enable=0` | 23.3, but shadows break into square blocks (CSM path bug) |

- The emulated atomics cost ~8.5 ms per frame (55.7 → 47.1 ms with them removed). Hardware
  atomics would cost part of that too.
- Most of the drop from 33 fps is Nanite's own work on this GPU, per frame
  (`D3D12MTL_PROFILE_MS=1`):
  - culling and raster ~10 ms;
  - compute material passes with ~590 indirect dispatches ~8 ms, replacing the 11.5 ms base pass;
  - streaming / shadow work ~6 ms;
  - more lighting-channel copies.
- **Ceiling for this view with Nanite on M1: ~21 fps** even with free atomics.
- Branching inside the rasterizers costs more than the atomics it saves (SIMD divergence), so
  the straight-line form is the default (cache key `a64emu 3 br 0`).
- The CSM shadow artifact (square tiles of light and shade) is a separate bug that is worth
  fixing: it would make `r.Shadow.Virtual.Enable=0` a +30 % option.

**CPU or Neural Engine instead of the GPU: not workable.**
- The atomics are executed tens of millions of times per frame inside the GPU's rasterizers.
  Their inputs (triangles after GPU culling) are produced by the GPU in the same frame, and their
  output (the visibility buffer) is read by the next GPU passes.
- Moving them to the CPU means a GPU → CPU → GPU round trip in the middle of every frame. The
  memory is shared, but the GPU would wait for the CPU (and the CPU for the GPU) every frame, which
  is several ms of stall before any work. 8 CPU cores also cannot do a per-pixel scatter at GPU
  rates.
- The Neural Engine runs only Core ML tensor graphs (matrix maths). It has no atomics and no
  random memory writes, and is reachable only through Core ML with ms-scale dispatch latency.
- Faster atomics only come from using fewer of them (done where measurable) or from hardware
  that has them (M2/Apple8 adds 64-bit min/max on buffers and textures).

---

## 2026-11-28 — Nanite on M1 through emulated 64-bit atomics (option, off by default)

**Why.** Expedition 33's ground cover, ivy and floating islands are Nanite meshes. Without Nanite
(M1/Apple7 has no 64-bit atomics) the game draws fallback meshes: single-triangle leaves, flat
triangle islands, no ground cover. A MacBook Air M3 with D3DMetal shows them in full.

**What the refused shaders do.**
- The pipelines Metal refuses ("Unsupported i64 atomic operation") are written out with
  `D3D12MTL_DUMP_I64_DIR`; 199 were caught, in 131 of which DXC's disassembler shows the 64-bit
  atomics:
  - the rasterizers `HWRasterizeVS/PS` and `MicropolyRasterize`;
  - all 266 64-bit atomics are `InterlockedMax` (UMax) on one `RWTexture2D<uint64>` (u0, the
    visibility buffer: depth in the high word, ids in the low word);
  - no atomic result is used;
  - the only other access to that resource is `textureLoad` (77).
- MSC itself converts them; Metal's back end refuses them for Apple7.

**The emulation** (`src/backend/dxil_patch.cpp`, `D3D12MTL_ATOMIC64_EMU=1`):
- Shaders whose SFI0 flags ask for 64-bit atomics go container → DXC disassembler → edited IR text
  → DXC assembler (`libdxcompiler.dylib`, now installed next to `d3d12.so`) → MSC.
- In those shaders the 64-bit UAV becomes a **raw buffer**: the `!dx.resources` kind is set to
  RawBuffer and the `annotateHandle` properties to those of a RWByteAddressBuffer.
  - MSC picks the access kind from the declaration. With only the handle re-annotated it still
    emitted texture atomics, and the test read zeros.
- `textureLoad` → `rawBufferLoad` at byte offset `y*32768 + x*8`.
- Each UMax becomes three 32-bit atomics, with no loops, so it cannot hang:
  `old = max(hi, vh)`; `and(lo, vh > old ? 0 : ~0)`; `max(lo, vh >= old ? vl : 0)`.
- The texture side: an RG32Uint single-level 2D UAV texture up to 4096 wide is created **in a
  buffer** (linear, bytesPerRow 32768). Its UAV descriptors carry the buffer's address and size
  next to the texture view. Shaders that were not rewritten see the texture, rewritten ones the
  buffer, through the same descriptor.
- Cache key `a64emu 2`.
- Offline checker `tools/i64emu_check.mm` (rewrite → MSC → Metal pipeline, nothing runs): 63/63
  dumped compute pipelines build on the M1 Pro. Rewrite time ~0.15 s per shader (cached after).
- Steam tool: `D3D12METAL_NANITE=1` in `d3d12-metal.conf` sets the emulation and `r.Nanite=1`.

**Limits.**
- The two words are not updated together. A slower loser can leave its ids next to the
  winner's depth.
- Test `m4_atomic64` (4096 threads, 32 writers per pixel at once): depth always exact; 11 % of
  pixels end with another writer's ids. Rasterizers contend far less; in the game this would show
  as rare wrong-triangle pixels, and none were noticed in the screenshots.

**Results** (Expedition 33, same save and views, FSR Quality, watchdog on, 0 GPU errors).
`docs/img/e33_nanite_emulated.png`: left without Nanite, right emulated; it now matches the
reference shot (ground cover, ivy wall with flowers, shaped islands).

| | without Nanite | Nanite emulated |
|---|---|---|
| greenhouse / sea views | ~33 fps | 17.4-17.5 fps |
| city-facing views | 11.6-12.3 fps | 12.4-12.7 fps |
| Metal memory | ~3.0 GB | ~4.1 GB |

- In 2 of 4 runs the game quit shortly after loading, with Sentry's handler starting and no Unreal
  crash report. One of them got extra Enter presses from the test script; the other did not.
- The clean run, with `+seh` logging, played through all views with no exception. Still open, not
  understood.
- Not on by default: the frame rate halves where the scene is light. Where the scene is heavy, it
  costs nothing and looks right.

---

## 2026-11-28 — Expedition 33 "missing details": ground cover restored; floating islands and the city view explained

The user compared a PC screenshot (terrace above the harbour) with ours and saw details missing.
New tools for this:
- `keysend.exe mouse:DX:DY[:STEPS]` turns the camera;
- touching `<D3D12MTL_SCREENSHOT_DIR>/shot` writes one **full-size** screenshot (`frameN_full.ppm`);
  the periodic ones are quarter size.

**Findings, same save, several camera angles:**
1. **Ground cover (ivy, flowers, ferns) was thin.**
   - The game ignores the `sg.*` levels in `GameUserSettings.ini`: Low (0) and High (2) gave
     identical frames.
   - Engine.ini `[SystemSettings]` cvars do apply: `grass.DensityScale=1 foliage.DensityScale=1`
     brings the plants back (`docs/img/e33_foliage_ab.png`: top before, bottom after) at no
     measurable cost (34 fps at the same spot).
   - The Steam tool now sets both for UE5 games on M1.
1b. **The dense leafy ground cover of the reference shot is still missing.**
   - `grass.CullDistanceScale=4 foliage.LODDistanceScale=4` changed nothing.
   - A wider set made the whole frame unlit (silhouettes only) at 8 fps: `r.ViewDistanceScale=3`,
     `r.StaticMeshLODDistanceScale=0.25`, `r.SkeletalMeshLODBias=-2`, `foliage.MinimumScreenSize`.
     Do not use it.
   - Only Nanite-specific placeholders exist (i64 atomics).
   - The greenhouse ivy leaves are single triangles, the same as the islands below. So the ground
     cover is most likely Nanite foliage whose fallback mesh has (almost) no triangles. Same cause
     as item 2.
   - Cross-check: MacPlanet's video (youtu.be/9i8j2u0049E, Jan 2026):
     - MacBook Air **M3** 24 GB, CrossOver 26 Preview + D3DMetal + MSync;
     - Low preset, DLSS Performance (50 %), frame generation Auto, borderless.
     - The same terrace (intro cutscene, 1:55-2:15) shows lush hanging plants and a full
       greenhouse.
     - The M3 (Apple9) has the 64-bit atomics Nanite needs.
     - Numbers: 26 fps in that cutscene, 24.7 fps in Lumière gameplay; Metal memory 7.9-9.1 GB.
2. **Floating islands drawn as big flat triangles.** These are the Nanite **fallback meshes**:
   `r.Nanite=0`, because M1 (Apple7) has no 64-bit atomics. The fallback's detail is baked into
   the game's data, so this is not a layer bug, and it cannot be fixed without Nanite.
3. **Looking toward the city behind the greenhouse: 34 → 12 fps.**
   - Draws per frame go from ~950 to ~14,800, plus ~17,000 indirect.
   - Base-pass submits take ~50 ms of GPU per frame, the depth pre-pass ~5 ms; GPU 99 % busy.
   - Without Nanite, every city mesh is a separate fallback draw.
   - `r.ViewDistanceScale=0.5` changed nothing (same draw count).
   - The CPU replay (~21 ms per frame) is below the GPU time, so the GPU is the limit.
   - Same cause as item 2. Possible mitigations, not tried yet: HLOD or World Partition
     settings, shadow-map draw settings.

---

## 2026-11-28 — Expedition 33: where the GPU time goes now; deferred clears; what did not help

All runs use the same save and spot, FSR Quality + SSGI, a watchdog, and had 0 GPU errors.
Baseline: 33.1-33.3 fps. The GPU is 98 % busy, so the game is GPU-bound. CPU in submits is
6.5 ms per frame.

**Per frame** (`D3D12MTL_PROFILE=1`, 2 s windows):
- ~145 encoders (45 render passes), ~290 barriers;
- ~950 draws, ~190 dispatches;
- ~5400 ExecuteIndirect draws. Each is one real draw: UE5's GPU-culled mesh draws, 1 command
  per ExecuteIndirect.

**Slowest submits** (`D3D12MTL_PROFILE_MS=1.5`), per frame:
- base pass ~11.5 ms (8 render passes, ~1700 indirect draws);
- depth pre-pass ~3.5 ms;
- translucency / scene-colour copies ~3.8 ms;
- translucency lighting volume (now with its GS) ~3 ms;
- lighting channels / stencil copies ~2.5 ms;
- the rest is small submits.
- The time is shading work, not translation overhead.

**Changes and experiments:**

| | fps |
|---|---|
| Baseline | 33.1-33.3 |
| Deferred clears (new, on by default) | 33.2 |
| `D3D12MTL_PASS_MERGE=1` | 33.3 |
| `D3D12MTL_COMPAT=d` | 33.7-33.9 |
| `r.EarlyZPass=0` | 33.3 |

- **Deferred clears** (new, on): ~6 clears per frame became the load action of the next pass, and
  encoders went 9566 → 9168 per 2 s. The fps change is within noise. Off with
  `D3D12MTL_NO_DEFER_CLEAR=1`. New test `m4_clears`: clear then partial draw, clear then copy,
  depth clear then depth test, double clear.
- **`D3D12MTL_PASS_MERGE=1`**: render passes 3005 → 2894 per 2 s. Not enabled. The passes "ended by
  ExecuteIndirect" are mostly natural pass changes: the first EI of a new pass ends the old one.
- **`D3D12MTL_COMPAT=d`** keeps only bounds checks, min-LOD clamp and LOD bias, and drops
  position invariance, NaN-to-zero sampling and Inf-to-NaN positions. That is +1.5 %, not
  enabled: position invariance keeps UE's depth pre-pass and base pass identical (EQUAL depth
  test), and the NaN rule matters for TSR/FSR history.
- **`r.EarlyZPass=0`**: no effect; the game seems to keep its own value.
- Next real step, not started:
  - finer barriers, so encoders can overlap. That needs per-resource hazard tracking: the earlier
    loose-barrier attempt hung the GPU.
  - Or game settings (FSR Balanced, lower shadow or effects quality).

---

## 2026-11-28 — UAV clears without CPU fills: frame generation's CPU cost gone (16.1 → 1.7 ms per present)

**Symptom.** Lies of P with FSR 3 frame generation showed 45.1 fps, but only ~22.5 of those
frames were rendered (29.0 with FG off). The replay thread spent 3.5 s of every 5 s encoding.

**Cause** (`sample` of the game process): 208 of 300 samples in the submit thread were in
`clear_uav_impl` → `pattern_block`. The function filled the clear pattern into upload memory
4-16 bytes at a time, one `memcpy` each, per depth plane. FSR 3's frame interpolation clears
full-screen RGBA32 textures every frame: 1920x1200x16 bytes is 2.3 M `memcpy` calls and a 36 MB
upload per clear.

**Fix** (`backend.mm`):
- **Zero clears of textures** (most clears) copy from a device-wide all-zero buffer
  (`Device::zeros`). It only grows, and old copies stay alive. There is no upload and no CPU fill.
- **Other patterns** are written once and then doubled (log2 n `memcpy` calls).
- Buffers keep `fillBuffer` (one-byte patterns) or the copy loop.
- Tried and dropped: clearing RT-capable textures with a render pass (`MTLLoadActionClear`). It
  passed the new unit test, but with frame generation on, every displayed frame lost its
  textures (flat, blurry walls, a green cast). The cause was not found. The code is kept behind
  `D3D12MTL_PASS_CLEAR=1`.

**Measured** (Lies of P, same save and spot, 1920x1200, FSR 3 Quality, watchdog on, 0 GPU errors):

| | presented fps | CPU in submits per present | replay CPU per 5 s |
|---|---|---|---|
| FG on, before | 45.1 | 16.1 ms | 3546 ms |
| FG on, after | 45.3 | 1.7 ms | 347 ms |
| FG off, after | 28.9 | 3.4 ms (was 9.3) | — |

- Frame generation is now limited by the GPU. Its interpolation and optical flow cost about 8 ms
  per rendered frame on the M1 Pro (rendered rate 28.9 → ~22.6), so 45 fps are shown.
- The CPU saving also helps without FG: 9.3 → 3.4 ms of submit CPU per frame, which leaves room
  for the game thread.
- New test: `m3_formats` part 3b, a zero UAV clear of a 2-slice RGBA32F texture after a
  non-zero clear.
- Also: the per-call "typed buffer view" log line is now limited to the first 50 (UE creates
  ~110 per second).
- Expedition 33 (FSR Quality + SSGI, same save): 32.4-32.7 fps, GPU-bound as before. CPU in
  submits went from 10.1 to 6.4 ms per frame. One of the two runs fell into the known slow mode
  (4.3 fps, GPU 233 ms per frame), which was already seen before this change.
- Lies of P's own settings now say borderless (`FullscreenMode=1`) at 1728x1117: the size the user
  wanted, which the game's list does not offer. A copy of the original file is in the session
  scratchpad. Same spot:
  - FG off: **30.8 fps**, with GS shadows and fog.
  - FG on: **50.3 fps** presented.
  - 0 GPU errors.
  - D3DMetal: see the next item.
- The D3DMetal video (Ghostkwebb, youtu.be/Zsv36cVxXo4, July 2023, CrossOver + GPTK 1.0 on
  macOS Ventura, M1 Pro 16 GB):
  - Settings, from its menu at 0:08-0:12:
    - borderless, VSync on, no frame limit;
    - FSR 2 Quality (sharpness 0.5), CACAO on, preset "Best".
    - It is the **demo**: the night city streets, not our snowy save.
  - Metal HUD at 0:45:
    - 1728x1117, 120 Hz, composited;
    - **31.9 fps** (range 24-40), GPU 31.2 ms (21.7-41.2);
    - 5.02 GB memory;
    - 87 render and 30 compute encoders, 38 command buffers per frame.
  - Ours at 1728x1117 with FSR 3 Quality: 30.8 fps, in a different scene. We are now about level.
    A same-scene comparison would need the demo's area.

---

## 2026-11-28 — Geometry shaders run (MSC emulation on mesh pipelines): Lies of P's lights cast shadows

**Why some objects looked too bright in Lies of P.** It was not shader precision. About 380 of its
pipelines use a geometry shader: UE4 renders one-pass point-light (cube) shadows, the
translucency lighting volume and volumetric fog through one. All of them were placeholders, so
no lantern or lamp cast a shadow. The pillar and floor next to a lantern were lit as if nothing
blocked the light.

**What we do now** (`compile_gs` in `shader.mm`, `draw_gs` in `backend.mm`):
- The VS and GS are compiled with `IRCompilerEnableGeometryAndTessellationEmulation` and
  `IRStageInCodeGenerationModeUseSeparateStageInFunction`.
- The VS's `<entry>.dxil_irconverter_object_shader` becomes the **object** function, specialized
  with `tessellationEnabled = false`. It is statically linked with a stage-in function made by
  `IRMetalLibSynthesizeStageInFunction` from the input layout (DXGI formats now cross the ABI).
- The GS becomes the **mesh** function, specialized with `vertex_shader_output_size_fc` = the
  VS output size from the reflection. The PS is unchanged.
- Everything goes into an `MTL4MeshRenderPipelineDescriptor`. This is the Metal 4 port of
  `IRRuntimeNewGeometryEmulationPipeline`.
- Draws are `drawMeshThreadgroups`, with the threadgroup math of
  `IRRuntimeDrawPrimitivesGeometryEmulation` and its indexed variant. The draw bindings are:
  - `IRRuntimeDrawParams` at index 4;
  - `IRRuntimeDrawInfo` (24 bytes, index buffer by GPU address) at index 5;
  - an `IRRuntimeVertexBuffers` table ({addr, length, stride} × 31) at index 6 (verified by the
    test: index 6, not 0 as the runtime header's comment suggests).
- The argument table is bound to the object and mesh stages too, and the queue barrier at the
  start of each encoder now includes `MTLStageObject | MTLStageMesh`.
- These pipelines skip the disk cache: the stage-in synthesis needs the live reflection, and there
  are only a few hundred of them.
- Not done yet:
  - ExecuteIndirect draws with a GS pipeline are skipped (logged).
  - Hull/domain shaders are still placeholders.
  - `D3D12MTL_NO_GS=1` turns the emulation off.

**Verified:**
- New test `tests/m4_gs.cpp`. A vertex buffer (with an offset) feeds a VS. A GS copies each
  triangle into slices 0 and 1 of a 2-slice target, with colours from root constants. Both
  `DrawInstanced` and `DrawIndexedInstanced` (base vertex 4, start index 2) pass under
  `MTL_DEBUG_LAYER=1`. All other tests still pass.
- Lies of P, same save and spot (see `docs/img/lies_of_p_gs_shadows.png`; left before, right
  after):
  - 0 placeholders (was at least 20 logged) and 0 GPU errors.
  - The lantern now shadows the character and the pillar.
  - Light shafts and haze appear around the lantern.
  - 31.7 → 29.0 fps at 1920x1200 (the game's full-screen setting), for the shadows and fog D3DMetal also renders.
- Run under a watchdog: the game is killed at the first GPU error, or after 45 s with no present.
- Expedition 33 (FSR Quality + SSGI, same save): 9 GS pipelines, 0 GPU errors, 33.0-33.2 fps
  (33.2 before).

**Also in this change:**
- dxilconv runs DXBC min-precision (`min16float`/`min16int`) at 32 bits. Desktop NVIDIA drivers
  do the same, while real half precision on Apple GPUs can overflow HDR values.
  `D3D12MTL_DXBC_MINPREC=1` keeps the 16-bit types.
  - The change is in `ShaderBinary.cpp` (operand decode), the signatures in
    `DxbcConverter.cpp`, and the LowPrecisionPresent flag (patch updated).
  - The cache key of SM 5.x shaders now names the converter generation.
  - No visible difference at the test spot: this was not the brightness cause, but it is kept as
    the safer default.
- The Steam tool applies its UE5-only settings only to UE5 games:
  - UE5-only settings: `r.Nanite`, `r.DynamicGlobalIlluminationMethod`, `r.SSGI.Quality`,
    `r.ReflectionMethod` and the virtual shadow map pages.
  - A UE5 game is one whose shipping executable contains "ArchiveVersionUE5"; Lies of P (UE4)
    does not.
  - Those lines were removed from Lies of P's `Engine.ini`.
- UE4 reads `Saved/Config/WindowsNoEditor`, not `.../Windows`. Lies of P also keeps `Saved/` in
  its install folder (`LiesofP/Saved/Config/WindowsNoEditor/GameUserSettings.ini`). So the Steam
  tool's Engine.ini settings never reached it. The tool now writes there for UE4 games.
- Lies of P's own settings (that file):
  - `FSR3Mode=Quality`, `FSR3FrameInterpolation=False`;
  - full screen (`FullscreenMode=0`) at `ResolutionSizeX/Y=1920x1200`. The measurements above are
    at that size, not 1728x1117.

---

## 2026-11-28 — Retina: games now see the screen in points; Lies of P vs D3DMetal

**Display size.** Protium's launcher sets `WINE_MAC_RETINA=1` on HiDPI screens, so Wine reports the
pixels: 3456x2234 on this 16" MacBook Pro.
- Borderless full screen therefore rendered 4× the pixels of the 1728x1117 the user expects.
- The Steam tool (and `tools/run_game.sh`) now export `WINE_MAC_RETINA=0` unless
  `D3D12METAL_RETINA=1` is in `d3d12-metal.conf`. Wine then reports a 1728x1117 desktop and
  macOS scales the picture.
- Wine's mode list with that setting (checked with a small `modes.exe` from llvm-mingw) runs from
  640x480 up to 1728x1080 and **1728x1117**, at 60/120 Hz.
- Lies of P never calls `IDXGIOutput::GetDisplayModeList`; its resolution menu is its own list,
  where it picked 1920x1200. Its borderless mode follows the desktop.
- DXGI logs the mode list the first time a game asks.
- `IDXGISwapChain::ResizeTarget` is still a stub, and Lies of P calls it.

**Performance, Lies of P gameplay** (from the user's save, a snowy indoor area):
- Ours: 26.7 fps at 1920x1200. The GPU is 99-100 % busy (tiler and renderer). Replay costs
  8.6 ms of CPU per frame.
- D3DMetal on an M1 Pro (Ghostkwebb video, 2023 demo, settings unknown): 32-40 fps at 1728x1117,
  GPU 23-31 ms. Per frame that is ~80 render encoders, 29 compute, 43 command buffers, about 2600
  draws and 190 dispatches.
- Scaled to the same pixel count, ours is about 32 fps, which is within the range. Most of the gap
  the user saw came from rendering at 3456x2234 (Retina on) or at 1920x1200.
- Same-scene, same-settings numbers are still to be taken.

**Still open:** some objects look brighter than they should (a reference picture is needed), and
frame generation costs too much.

## 2026-11-28 — Lies of P: shader model 5 (DXBC) through a macOS port of DXC's dxilconv

**Lies of P (Steam 1627720, UE 4.27, `-dx12`):**
- First run: MSC failed with error 14 (`IRErrorCodeUnrecognizedDXILHeader`).
  - The bytecode is DXBC from FXC (parts `ISGN OSGN SHEX`). D3D12 accepts it; MSC reads only
    DXIL.
  - **Nearly all of the game's ~21,700 shaders are SM 5.x.**
- The engine treated the failed PSO as fatal. It then deadlocked while exiting: a msvcrt
  lock-table critical section against one of the game's own.

**Converter:**
- DXC ships a DXBC → DXIL converter (`projects/dxilconv`, NCSA licence), but builds it on Windows
  only, and the DXC release zip does not include it.
- **Ported to macOS** in `third_party/dxc-src` (the changes are in
  `patches/dxc-dxilconv-macos.patch`):
  - the CMake `WIN32` guards are lifted;
  - the DirectX-Headers copy stands in for the SDK, with `dxc/Support/D3DReflection.h` for
    `d3dcommon`;
  - `Support/NonWinCompat.h` supplies `INT64`, `CONST`, `min`/`max`, a few D3D10/11 limits,
    `QueryPerformanceCounter`, `StringCchCopyA` and empty SAL macros;
  - a no-op ETW header;
  - `CROSS_PLATFORM_UUIDOF(IDxbcConverter)`;
  - constructor/destructor hooks instead of `DllMain`;
  - an exported `DxcCreateInstance`.
- Build: `ninja -C build/dxc dxilconv` gives `build/dxc/lib/libdxilconv.dylib` (2 MB).
  `make -f x64.mk install` copies it next to `d3d12.so`.

**Layer (`shader.mm`):**
- `is_dxbc_sm5()` spots SHEX/SHDR containers without a DXIL part.
- `dxbc_to_dxil()` runs `IDxbcConverter::Convert` (one converter object, under a mutex) before
  MSC.
- The shader-cache key stays the original bytes.
- Without the dylib, such pipelines become placeholders (logged) instead of failing.
- MSC failures now log the container parts and, with `D3D12MTL_DUMP_DIR`, save the bytecode.

**Result:**
- 0 MSC failures. The title screen renders correctly: "Press any button", aurora, the heart
  locket, AMD FidelityFX and UE logos.
- The first launch converted 15,024 shaders (232 s of MSC CPU time). Metal compiled 23,185
  pipelines (834 s CPU across threads). Later launches use the caches.

**Open:**
- 20 pipelines are placeholders because Metal reports "Fragment input(s) `user(texcoordN)`
  mismatching vertex shader output type(s) or not written by vertex shader".
  - D3D allows a pixel shader to read inputs the vertex shader does not write, and links SM 5
    registers by component. Metal needs an exact match.
  - The fix would patch the vertex shader's DXIL output signature, or turn the unmatched pixel
    shader inputs into zeros.
- No unit test for DXBC yet: there is no FXC on macOS to make a fixture, and game bytecode must
  not be committed.

## 2026-11-27 — steamac (SteamOS in a VM on Apple silicon) and Metal pipeline compile time

`fxgl/steamac` runs Valve's ARM64 SteamOS in a libkrun VM. Graphics go Venus → KosmicKrisp
(Mesa on Metal 4) or MoltenVK; D3D12 goes through vkd3d-proton.
- Its DX12 path stops at SM 6.0 and feature level 12_0. vkd3d-proton needs FP32 denormal
  preservation for SM 6.2+, which Metal lacks. Expedition 33 needs SM 6.6, so our direct
  D3D12 → Metal 4 layer, using MSC, is the right route for it.
- FEX runs inside the guest with **Apple TSO through kernel patches** (ACTLR_EL1 IMPDEF bit,
  `PR_SET_MEM_MODEL`). Our runtime's FEX gets the same from the macOS side through
  `thread_set_x86_64_compat`.
- Robustness patterns worth keeping in mind:
  - a descriptor the shader uses but the layout lacks reads zero and drops writes (we have bounds
    checks now);
  - float atomics on threadgroup memory are emulated;
  - a damaged pipeline-cache entry is a miss, not a crash;
  - pipelines that fail compile into placeholders whose draws are dropped (we do the same for
    64-bit atomics).
- It checks that Metal's runtime-compiler cache (`DARWIN_USER_CACHE_DIR/<id>/com.apple.metalfe`)
  is writable and redirects it if not.
- The steamac authors measure first-pass stutter at 50-100 ms per new pipeline and ~1 ms after.

**Our numbers:** the fps log's `shaders:` line now includes Metal's pipeline compile time. A warm
launch of Expedition 33 compiles 4703 pipelines in 3.8-4.4 s of total CPU, about 0.9 ms each:
Metal's own cache of GPU binaries is working. An `MTL4Archive` of our own would save at most
~4 s, so it is not worth it now.

## 2026-11-27 — GI without Lumen, morph targets, FEX, and the slow modes

**Measurement bug (fixed):** the measure script wrote
`r.DynamicGlobalIlluminationMethod=${DGI:-0}` literally (single quotes), so earlier "Lumen on/off"
runs all used the game's own default. That default is Lumen *off* at Low with this Engine.ini
set; the 33-34 fps runs had no Lumen.

**Corrected GI comparison** (FSR Quality, Low, 1080p output). GPU ms/frame = GPU busy time over
2 s divided by the frames in it, which is independent of CPU-side slowness:

| GI | fps | GPU ms/frame |
|---|---|---|
| none (`r.DynamicGlobalIlluminationMethod=0`) | 34.2 | 28.7 |
| SSGI (`=2`, `r.SSGI.Quality=3`) | 22.6 (a slow-mode run) | 31.5 |
| Lumen (`=1`) | 17.9 / 18.4 | 55.7 / 35.2 |

SSGI costs about 2.5 ms; Lumen 6-27 ms, and 18 fps either way. Screenshots are in `docs/img/`:
with Lumen the scene is darker and has more depth; with none it is flatter. The user wants
something nicer than no GI, so the **Steam tool now sets SSGI on M1** (`=2`, quality 3, SSR
reflections). A player's own Engine.ini value still wins.

**`r.MorphTarget.Mode=0`** (morph targets blended on the CPU), 4 runs each:
- default: 30-31 fps;
- CPU morph: 34.4 fps in 3 of 4 runs; CPU time in submits 7.4 ms vs 7.9.

Now set on M1 by the Steam tool.

**FEX:**
- The runtime runs x86-64 code through `libarm64ecfex.dll` (ARM64EC FEX). Its unix side
  (`libarm64ecfex.so`) enables **hardware TSO** through the private
  `thread_set_x86_64_compat()`, after checking that the function is a syscall stub. That function
  exists on this macOS 27.3. `FEX_HARDWARE_TSO=0` and `FEX_HARDWARE_TSO_OFF` control it.
- The FEX code cache on disk is active (`AppData/Local/fex-emu/DiskCache`).
- There is no `Config.json`, so FEX runs with its defaults.
- The FEX wiki lists Expedition 33 as Playable with no special settings.
- The game is GPU-bound in normal runs (GPU 93-98 % busy). FEX tuning only matters in CPU-bound
  moments.
- Building our own FEX means porting this macOS glue onto upstream (latest FEX-2611.1). The JIT's
  output, not FEX's own compile flags, dominates run time. Not done.

**The slow modes, still open:**
- *25 fps, CPU-bound:* CPU time in submits doubles (17 vs 7.5 ms/frame) and the GPU is 60 % busy.
  It is not CPU throttling: a single-core benchmark stayed at 610-630 ms throughout. It is not
  vsync: the new `sync` field in the fps line is 0. It is not thread priority: the submit thread
  now gets max sched priority, because Wine threads refuse a QoS change (EPERM).
  - Replay (D3D12 commands to Metal) is ~7 ms/frame of the RHI thread in normal runs. The new
    `cpu: replay … end+commit …` split will show which part doubles next time.
- *30.0 fps exactly* in some runs, with sync 0: unexplained.
- *3.9 fps, skin cache:* none in the last 10 runs (some with CPU morph). It may be GPU morph
  related, which is now off on M1.
- Third-party load: `xrdd` (X-Rite colour-calibration daemon, root) uses a full core all the
  time. Disabling it needs sudo.

**Other changes:**
- `SetEventOnCompletion` uses one waiter thread per fence (was one thread per call).
- The submit thread's QoS and priority are logged.

## 2026-11-27 — Survey: Cemu Metal, Nanite on macOS, FP64 emulation, NX2Apple, UE forum

**Cemu** (Wii U emulator; its Metal backend by SamoZ256 is merged into `cemu-project/cemu`,
`src/Cafe/HW/Latte/Renderer/Metal`):
- **Render passes stay open across render-target changes.** A pipeline is built for the
  attachments of the *last used* pass (`lastUsedAttachmentsInfo`) and gets write mask None on
  the attachments the active framebuffer does not use. A draw to a subset of the open pass's
  targets therefore needs no new encoder.
  - GPTK's Metal 4 guide suggests the same thing with logical-to-physical colour attachment
    mapping.
  - Ours, per frame at 34 fps: about 45 render passes. About 18 are ended by a draw whose
    targets differ (`draw_idx`), about 13 by barriers, about 4 by clears.
  - **The best candidate for a GPU-side gain** (fewer tile stores and loads). It needs pipeline
    variants per attachment superset.
- Shaders compile on 2 background threads with an AIR cache. A binary archive for pipelines
  exists but is commented out.
- Buffer cache modes: private, device shared, host. Shared or host helps particle-heavy games on
  unified memory.
- Frame captures through `MTL_CAPTURE_ENABLED=1` and an in-app trigger. We now have the same
  (`D3D12MTL_CAPTURE_DIR`).

**Nanite on macOS** (philipturner/ue5-nanite-macos, gladhu/UE5NanitePort, UE forum thread
508411):
- Nanite needs 64-bit image atomics (`InterlockedMax` on the 64-bit visibility buffer).
- Apple7 GPUs (M1 family) do not have them. Metal 2.4's 64-bit min/max exists from A15/M2.
- A 32-bit lock-based workaround costs 2.5-5× on atomic-heavy passes, unbounded in the worst
  case. While testing it, the author froze the iGPU and had to reboot.
- The older UE5NanitePort used non-atomic writes: about 15 fps and depth glitches.
- Epic since requires 64-bit atomics.
- **Decision: Nanite stays off on M1** (`r.Nanite=0`, which the Steam tool already sets). Do not
  try emulated 64-bit atomics in the game; that is the same GPU-hang risk as the barrier
  experiment.

**FP64** (philipturner/metal-float64, zapccu/Metal64): software doubles at 1/32-1/64 of FP32
speed. Unreal's shaders do not need FP64 (Large World Coordinates use float pairs), so there is
nothing to take.

**Nano** (Vulkan Nanite-like virtual geometry): a teaching project. Not applicable.

**NX2Apple** (Switch → iOS/macOS): static recompilation plus *offline* shader translation
(Maxwell → SPIR-V → MSL through SPIRV-Cross), with build seeds reused across updates. It confirms
the direction of our on-disk MSC cache.
- Possible follow-up: convert every DXIL of a game once, ahead of play, from the cache of a
  previous run.

**UE forum on Lumen and Nanite on Mac** (users, 2022-2023):
- Lumen runs with software ray tracing on M1. No fps numbers are given.
- Reported: dark shadows and black spots in reflections (5.1).
- One M1 Max user switched GI to Screen Space.
- No Nanite on any M1.

## 2026-11-27 — Open: FSR runs that slide to 3.9 fps; Lumen with FSR

**Slowdown that builds up over time** (seen in about 1 run in 4 with FSR, even after the
converter flags):
- Gameplay starts at 34 fps, then falls over ~30 s: 31 → 28 → 26 → 12 → 3.9 fps, and stays there.
- The slowest submit is then always the GPU skin cache: SkinCacheUpdateBatchCS ×5 plus 2 MainCS
  (recompute tangents), about 229 ms of GPU time.
- No GPU errors. The picture is correct.

**What was checked:**
- One-frame GPU capture: `D3D12MTL_CAPTURE_DIR` plus `MTL_CAPTURE_ENABLED=1`, then touch
  `<dir>/capture`. External `gpucapture` cannot attach, because Wine's binary is not debuggable.
  `gpudebug` opens the 2.9 GB trace.
- The capture shows those dispatches are tiny: 22, 5, 2, 2, 2, 40 and 22 threadgroups of 64. So
  the time is per-thread work or waiting, not dispatch size.
- `gpudebug` profiling needs an M3 or later, so there is no per-dispatch timing on the M1 Pro.
- Not a memory leak. The slow run's footprint stays at 8.9 GB like a fast run's. The 13.8 GB seen
  in the capture run came from the capture itself.
- Not thread growth: 76 threads, flat. Residency commits cost about 5 ms/s and the throttle never
  waits (new `cpu:` log line).

**Another slow mode:** 21-22 fps with the GPU only 60-63 % busy and CPU time in submits doubled
(16.8 vs 8.1 ms/frame), while ~13 new textures per 5 s are created and zeroed. It shows with
Lumen off and with Lumen on alike.

So the three-way Lumen comparison (off 21.8 / lite 33.0 / full 21.7 fps) is not conclusive.
Each fast run was ~33 fps whatever the Lumen setting, which suggests that Lumen with FSR costs
little here. That needs repeated runs.

## 2026-11-27 — What D3DMetal does by default; GPTK docs; WWDC26 session 357

**D3DMetal** (`.../apple_gptk/external/D3DMetal.framework`, x86_64, symbols not stripped;
`otool -tV`):
- `D3DMDetectApplication()` matches the exe name against `ApplicationOverrides`, a per-game table:
  Cyberpunk2077, HorizonZeroDawn, the TLOU games, Starfield, MonsterHunterWorld and others.
  It also checks `re_chunk_000.pak`, `UnityPlayer.dll` and `ShaderDataDX12.bin`.
- Every `*Win64-Shipping.exe`, i.e. every Unreal game, gets vendor 0x106B "Apple" plus a few
  flags. We already report 0x106B.
- Its option parser defaults are `D3DM_BOUNDS_CHECK=1`, `D3DM_FLUSH_POS_INF_TO_NAN=1`,
  `D3DM_MIN_LOD_CLAMP=1`, `D3DM_LOD_BIAS=1`, `D3DM_POSITION_INVARIANCE=1` and
  `D3DM_SAMPLE_NAN_TO_ZERO=1`. These are the MSC compatibility flags of the same names.

**We now set the same MSC flags** (BoundsCheck, VertexPositionInfToNan, TextureMinLODClamp,
SamplerLODBias, PositionInvariance, SampleNanToZero) plus ForceTextureArray:
- Shader cache version 3. `D3D12MTL_COMPAT=<hex>` overrides the set.
- The descriptors already carried min LOD and LOD bias in their metadata. The SRV min-LOD clamp
  is now taken relative to the view's first mip.

Results, FSR Quality, 4 runs:
- 0 GPU errors.
- No skin-cache "3.9 fps" state (it had shown in 2 of 5 runs before).
- Slowest submit 11-18 ms.
- 33-34 fps, or 21-22 fps when the game had rewritten `sg.ResolutionQuality=85`.
- Correct picture.

Warm launch: all 7650 shaders come from the cache.

**apple/game-porting-toolkit** (docs and agent skills):
- MSC `performance.md`: use the minimum compatibility flags a shader needs. Root signature
  validation can be switched off after bring-up (compile time). Newer minimum GPU family and OS
  give better code.
- `managing-metal4-synchronization`:
  - It carries a D3D12 state to producer/consumer stage table and the deferred-barrier pattern.
  - "Metal 4 has no hazard tracking; encoders in one command buffer need barriers." We had
    missed the first encoder of each list, now fixed.
  - Performance ideas: pipeline reflection, to skip barriers for resources a PSO does not
    touch, and **logical-to-physical colour attachment mapping**, to merge render passes that
    write different subsets of the same attachments. Those are the base-pass splits we
    measured; a candidate for later.
- `residency.md`: a resource that is not in the residency set reads wrong with no error.

**WWDC26 session 357, "Speedrun your game port with agentic coding":**
- It covers the GPTK 4 Claude Code plugin
  (`/plugin marketplace add apple/game-porting-toolkit`,
  `/plugin install game-porting-skills@game-porting-toolkit`).
- Metal Shader Converter: take argument-buffer offsets from
  `IRRootSignatureGetResourceLocations`, which we do.
- MetalFX: jitter in pixels, motion vector scale and sign, a starting mip bias.
- macOS 27 has command-line GPU tools: `/usr/bin/gpucapture` (start/stop a capture of a
  process) and `/usr/bin/gpudebug` (inspect a .gputrace: bindings, constants, resources,
  dispatch sizes). Both are present on this Mac. They are the next tool for frame-level bugs.

## 2026-11-27 — Robust buffer access (MSC bounds checks) and wider zero-init

Deferred destruction did not end the FSR-only trouble. Later runs still showed:
- GPU timeouts in the VSM/water submit and the 635-draw shadow submit;
- the dark, noisy sky in 1 of 3 runs, with no GPU error at all;
- a "3.9 fps" state, where the GPU skin cache (SkinCacheUpdateBatchCS + 2 MainCS) takes 230 ms
  every frame.

Each run is either good or bad from the start.

Fixes:
1. **`IRCompatibilityFlagBoundsCheck` is now on.**
   - D3D12 buffer views are robust: reads past the view return 0 and writes are dropped. Games
     rely on that.
   - Without the flag, `tests/m3_null` part 2 (new) reads 0x10a and 0x10c past raw and
     structured views: neighbouring memory.
   - With the flag, everything reads 0, and writes past a view are dropped.
   - Shader cache version 2. `D3D12MTL_NO_BOUNDS_CHECK=1` turns the flag off, for experiments.
   - D3DMetal has the same switch (`D3DM_BOUNDS_CHECK`).
2. **UAV textures of every uncompressed format** (Metal format below 130) get render-target usage
   and the zeroing clear, as D3D12 committed resources start zeroed.
   - Before, only a list of ~25 common formats was cleared.
   - If Metal refuses render-target usage for a format, the texture is created without it and is
     not cleared.

**Result with FSR Quality, 5 runs:**
- 0 GPU errors in every run; before the fix, nearly every FSR run had them.
- 3 runs at 33-35 fps with a correct picture (one at 20 fps after the game rewrote
  `sg.ResolutionQuality=85`).
- 2 runs still in the 3.9 fps skin-cache state: correct picture, no errors. **Open:** FSR-only,
  intermittent, cause not found yet. Six TSR runs never showed it.

## 2026-11-27 — Memory on unified RAM: where the 8.7 GB goes

`footprint` of the game process in gameplay (FSR, Low):

| category | size |
|---|---|
| Untagged (the game's and Wine's own CPU heap, 268k regions) | 3.9 GB |
| Graphics, owned and unmapped (private textures and buffers) | 2.85 GB |
| IOAccelerator, mapped (shared buffers: UE upload rings, our upload chunks, descriptor heaps) | 1.1 GB |
| Page tables | 0.24 GB |

On Apple silicon, "VRAM" is the same RAM. Private versus shared storage changes access and
compression, not the footprint.

There is no second copy to remove. An upload buffer feeds a private texture once and is then
reused, and D3D12 default-heap memory is used directly.

What remains under our control is small: upload chunk trimming and descriptor heaps. The big
items are the game's own heap and its texture/render-target set: the streaming pool (1500 MB on
16 GB Macs) and the VSM page pool (2048 pages).

New Metal buffers are zero-filled. `bufzero` check: 0 of 200 reused allocations kept old data.

## 2026-11-27 — GPU timeouts fixed: deferred resource destruction (FSR now works)

**Symptoms:**
- With FSR selected, every run failed submit 22 at startup with `MTL4CommandQueueErrorTimeout`.
  That submit held the first FSR upscale, and its GPU start time was 0, so it never ran.
- Later frames then hit cascading timeouts: the Virtual Shadow Map / water submit took 1-7 s and
  the skin cache took 229 ms per frame.
- The picture was garbage: dark sky, noise, green dots.
- Some TSR runs showed the same stalls while loading.
- All of it went away under Metal shader validation, which slows the GPU and keeps things alive.

**What it was not:**
- Not indirect arguments. A new per-command workload record, printed on GPU errors and stalls,
  showed the largest at 35k vertices.
- Not null descriptors. The new test `tests/m3_null` checks that they read 0 without a fault.
- Not long GPU waits on fences. A new log of unsatisfied waits showed none.

**Cause:** `resource_destroy` removed the allocation from the residency set and released it at
once. Windows (WDDM) keeps an allocation alive until the GPU has finished the work submitted
before the release. Games and middleware rely on that: here, FidelityFX released resources right
after ExecuteCommandLists. The GPU then touched memory that was gone.

**Fix:** a destroyed resource goes to `Device::graves`, along with each queue's submit count at
that moment (+1 for a submit being encoded on another thread). It is freed once every queue's
timeline passes that point. The check runs on every destroy and every submit.

**Result:**
- FSR startup errors: 0 of 3 runs (they had been in every run).
- FSR gameplay: 0 GPU errors, 33 fps, correct picture.

**Also changed:**
- The first encoder of every command list now waits for earlier queue work as well. Metal 4 does
  not order command buffers, while D3D12 finishes one ExecuteCommandLists before the next.
- `D3D12MTL_SKIP=<names>` skips pipelines by name, for bisecting.
- GPU error reports list the queue's recent signals and waits.

**Upscalers in Expedition 33** (Low, output 1920x1080, same save):

| upscaler | mode | fps |
|---|---|---|
| TSR | native 100% | 21.1 |
| TSR | Quality (the game uses 85%) | 23.7 |
| FSR 3.1 | Quality (`CurrentSelectedUpscaler=FFXFSR4TemporalUpscaling`, mode 2, renders 1130x636) | 33-35 |

XeSS was not tested, as the user asked. DLSS needs NVIDIA.

## 2026-11-27 — On-disk cache of Metal Shader Converter output

Other ports point to the same fix:
- shadPS4 (Bloodborne) stutters while it compiles shaders at runtime.
- UE's own [PSO cache article](https://www.unrealengine.com/en-US/tech-blog/game-engines-and-shader-stuttering-unreal-engines-solution-to-the-problem)
  makes the same point.
- The usual fix is to cache translated shaders and keep compiles off the frame.

We converted every DXIL with MSC on every launch.

`shader.mm` now stores MSC output under `~/Library/Caches/d3d12mtl/msc/<sha256>.bin`:
- Each entry holds the metallib, the entry point name, the compute threadgroup size and the vertex
  inputs.
- The key covers the cache version, the MSC dylib (path, size and mtime), the GPU family, the TG
  coherency flag, the stage, the root signature (parameters and static sampler registers) and the
  DXIL bytes.
- Writes go to a temp file and are then renamed, so a reader sees a whole file or none.
- Metal's own shader cache then skips the back-end compile for the same metallib.
- `D3D12MTL_NO_SHADER_CACHE=1` turns it off; `D3D12MTL_CACHE_DIR` moves it.
- The fps log gains a `shaders:` line with the converted count, the MSC CPU time and the cache hits.

Expedition 33, title screen to gameplay:

| run | converted by MSC | from cache |
|---|---|---|
| cold | 4243 (32.6 s of MSC CPU time) | 3337, repeats within the run |
| warm | 0 | 7598 |

The cache takes 64 MB on disk. Gameplay fps is unchanged (21.1) and the picture is correct.

The cold run hit a GPU stall during loading: a submit with water tile classification and 404
indirect commands never finished, and the game quit. The warm run did not. A stall during heavy
loading was seen before this change, so it is noted as an intermittent issue still to find.

## 2026-11-27 — Pass overlap through a fence: tried, no gain, removed

Community layers point the same way:
- DXMT [#51](https://github.com/3Shain/dxmt/pull/51) and [#73](https://github.com/3Shain/dxmt/pull/73)
  track hazards per resource and use one fence per encoder.
- apple-silicon-port-factory [#41](https://github.com/mweinbach/apple-silicon-port-factory/pull/41)
  narrows barrier stages and drops full barriers around occlusion queries (about 9 fewer passes per
  frame in Alan Wake 2).
- Apple's TBDR guidance (WWDC20 10632): the next pass's vertex stage should overlap the current
  pass's fragment stage.

Our implicit barrier between encoders (after and before V|F|D|B) prevents that overlap.

Measured on the M1 Pro (tests/m3_formats part 13 with `TIME13=1 A13=1500 B13=400000 NO_CLEARB=1
NO_B13=1`): pass A is fragment-heavy, about 12.5 ms alone; pass B is vertex-heavy, about 18.5 ms
alone. They do not depend on each other.

| implicit barrier between them | A + B |
|---|---|
| current (one queue barrier, all stages) | 30.5 ms |
| two queue barriers, V\|D\|B -> all and F -> F\|D\|B | 30.5 ms |
| none (probe only, unsafe) | 21 ms |
| V\|D\|B queue barrier + **fence** F -> F (render) / D\|B (compute) | **22.7 ms** |

On M1 a queue barrier that names Fragment in `beforeStages` holds back the whole next encoder,
vertex stage included. A `waitForFence:beforeEncoderStages:Fragment` waits only in the named stage.

`D3D12MTL_OVERLAP=1` implements the fence version:
- Every render encoder signals `Queue::frag_fence` after its fragment stage. This includes the
  clear-only passes.
- Later encoders wait for it before Fragment (render) or Dispatch|Blit (compute).
- Non-fragment producers still order everything through a queue barrier, so the internal encoders
  (ExecuteIndirect pre-pass and others) keep their ordering.
- Application barriers are unchanged.

Safety: a watchdog exits the process on any GPU error or a submit over 2.5 s of GPU time.

Test results:
- All unit tests pass with it on and off, under the Metal debug layer.
- Part 13 (a vertex shader reads the previous pass's target after a RENDER_TARGET ->
  NON_PIXEL_SHADER_RESOURCE barrier) stays correct.
- With every barrier removed, the same test reads black, so it does detect a missing barrier.

In the game (same save point, measured back to back):
- **Variant 1** (compute and copy encoders also wait on the fence) **hung the GPU** on the first
  gameplay frame: a submit with 635 draws and 142 indirect, which never completed and raised no
  GPU error. The CPU watchdog (fence wait over 5 s exits) caught it, and the Mac was unaffected.
  Ping-ponging two fences, since one encoder must never wait on and update the same fence, did not
  help.
- **Variant 2** (only render passes wait on the fence): no hang, but 21.2 fps against 21.1 fps
  baseline. No gain.

The game's own barriers (render target -> SRV, UAV) separate almost every pass, so there is
nothing left to overlap. **The code was removed.** Part 13 of the test stays.

Measure script: scratchpad `measure.sh`. It retries the load keys until "Metal allocated" goes over
2.5 GB, then samples fps for 60 s.

## 2026-11-27 — Reference run: Apple D3DMetal (GPTK) through NotProton/CrossOver 26.3

Same save, same settings (Low, 100% resolution, Nanite 0, Lumen off, ReflectionMethod 2, VSM 2048,
PoolSize 1500), forced to 1920x1080 windowed with `r.setres=1920x1080w`. Without that line the game
picked the desktop size, 1920x1200.

**How to launch it** (scratchpad `np_load.sh`):
- Call the NotProton tool's `run waitforexitandrun` with `CX_GRAPHICS_BACKEND=d3dmetal`.
- Set `STEAM_COMPAT_CLIENT_INSTALL_PATH` to `.../Steam.AppBundle/Steam/Contents/MacOS`. lsteamclient
  looks for `steamclient.dylib` there; pointing it at the Steam root makes it assert and the game exits.
- The prefix lives in `~/projects/np-test`. The user's own NotProton prefix was not touched.
- `vmmap` confirms D3DMetal.framework and libmetalirconverter are loaded.

**How it was measured:**
- `MTL_HUD_LOG_ENABLED=1` writes one `metal-HUD:` line per second to the launcher's
  `notproton-wine.log`. The line holds frame#, two memory figures, then a (frame interval ms,
  GPU ms) pair for each frame.
- `D3DM_SHOW_HUD_STATS=1` adds per-frame counters to the on-screen HUD only, not to the log. The
  user read them off the screen.

Results, at the spot where the save loads:

| | ours (Metal 4 + MSC) | D3DMetal |
|---|---|---|
| fps | 21–24 | ~22 (stats run), 25–28 (other run); ~38 for the first minute while streaming |
| GPU ms / frame | 42–48 | 41–43 (stats run), 33–41 (other run) |

D3DMetal per-frame counters in gameplay:

| counter | per frame |
|---|---|
| Draw | 2260–2300 |
| Draw (GS) | 24 |
| Dispatch | 250 |
| ExecuteIndirect | 490–530 |
| Clear resource | 43 |
| Copy resource | 93 |

Conclusions:
- Apple's own layer is at most about 10–20% faster than ours here. It is not 2× faster. The M1 Pro
  GPU really is the limit at Low 1080p native. The 30–40 fps target needs less GPU work (lower
  resolution or upscaling), not translation tricks.
- D3DMetal uses the same converter (libmetalirconverter).
- D3DMetal is a Metal 3 design: encoders with `memoryBarrierWithScope`, MTLFence, `useResource`/`useHeap`.
  It only touches `MTL4CommandQueue`.
- It counts global barriers and *skipped* global barriers. So it drops some redundant UAV/global
  barriers, which is the same lever we tried, but it can tell which ones are safe.
- It reports `ID3D12GraphicsCommandList7::Barrier` (enhanced barriers) as unsupported.
- It runs geometry shaders (24 GS draws per frame). We still do not, so a few effects may be missing.
- Env knobs found in the binary, for future reference: D3DM_ENABLE_ASYNC_COMMIT,
  D3DM_IGNORE_D3D11_RENDER_BARRIERS, D3DM_FLUSH_POS_INF_TO_NAN, D3DM_SAMPLE_NAN_TO_ZERO,
  D3DM_FORCE_RTZ_TEXWRITE, D3DM_POSITION_INVARIANCE, D3DM_SUPPORT_DXR, D3DM_ENABLE_METALFX.

Takeaway for us:
- Next is a safe barrier skip that proves an image or buffer barrier is redundant, for example no
  write since the last barrier. It must be validated in unit tests first.
- GS emulation, for correctness.
- MetalFX upscaling, since D3DMetal ships it as an option, for fps.

## 2026-11-27 — Low preset, 1080p native: 13.9 -> ~24 fps with Lumen off

- The game ignores scalability values written to GameUserSettings.ini; set through its own menu
  (driven with tools/keysend: Settings, tab E/Q, rows up/down, values left/right, Esc, confirm)
  they stick: all sg.* = 0, ResolutionQuality 100, upscaler mode 3 (= 100%).
- Low, 1080p native: 13.9 fps, GPU 76%; Lumen still runs at Low (screen probes ~14.5 ms).
  + r.DynamicGlobalIlluminationMethod=0, r.ReflectionMethod=2: 23.7 fps, GPU 99% (~42 ms):
  base pass ~14 ms, translucency/post ~10, shadows ~7, depth ~3. Now set on M1 by the Steam tool.
- **r.AntiAliasingMethod (FXAA or off) hangs the GPU while loading** (5 of 5 runs; the stuck
  submit holds the SSS chain, eye-adaptation histogram and FXAA). Never set it.
- DOF/motion blur/volumetric fog/SSR off on top: no measurable gain (20.8 fps in that run).
- Render-pass merging across barriers that cannot touch the pass's output (frontend flags
  `D3DMTL_BARRIER_PASS_HAZARD`; backend `D3D12MTL_PASS_MERGE=1`, off by default): no gain, the
  base pass splits are real render-target changes (new profile line: what ended each pass).
- Submit throttle waits at most 100 ms (a 20 s wait could deadlock a queue waiting for a fence
  the same CPU thread signals later). A CPU fence wait over 10 s now logs every queue's submitted
  and completed counts, recent signals/waits and the stuck submits' pipelines.

## 2026-11-27 — Experiments that failed (do not repeat)

- Big Unreal cvar set (r.ScreenPercentage=50, TSR history 100, Lumen off via
  r.DynamicGlobalIlluminationMethod=2 / r.ReflectionMethod=2, r.Shadow.Virtual.Enable=0): no fps
  gain (~9 fps, GPU 84%), the game apparently overrides some of them, and the CSM path produced
  GPU timeouts. It also exposed a pipeline with dual-source blend factors whose pixel shader
  writes no second output: Metal refused it and UE died. Fixed: such pipelines are rebuilt with
  the Source0 factors (D3D12 leaves the result undefined anyway).
- **Relaxing the implicit barrier between encoders** (only render->render ordered) hung the GPU
  hard enough to restart WindowServer on the user's Mac. Removed. The coarse rule stays until there
  is per-resource hazard tracking; never test barrier removal in a full game again without a
  watchdog.
- `sg.*` scalability cvars in Engine.ini are ignored by Expedition 33.
- Upscaler "Performance" + sg.ResolutionQuality=50 in GameUserSettings.ini: the scene colour got
  *bigger* (1920x1080) and fps fell to ~8; `r.TSR.History.ScreenPercentage=100` does apply (history
  1920x1080x4 instead of 3840x2160x4). That run hit GPU timeouts and the tiled pattern: the tiled
  pattern follows GPU errors (aborted command buffers), not only async compute.
- Baseline after all fixes: 11.3 fps, GPU 81% busy (~72 ms GPU per frame); d3d12mtl's CPU time in
  submits ~4.9 ms per frame on the RHI thread; no zero-init waits in gameplay (new `fps:` line
  fields). Lossless compression back on for all but render-target-for-clear UAV textures
  (`D3D12MTL_GPU_OPT=2`): 11.5 fps, i.e. noise; not enabled.
- Why the loose-barrier experiment hung the GPU: the hoisted ExecuteIndirect pre-pass encoder (and
  the other internal encoders) relied on the implicit encoder barrier; without it a render pass
  read indirect arguments before they were written. Any future barrier work must give internal
  encoders explicit pending barriers first.
- The indirect-argument filter now also drops draws whose vertex x instance count exceeds 2^28.
- FSR: `CurrentSelectedUpscaler=FSR` gave 13.9 fps with a green cast and tiled pattern; the game
  then rewrote the value as `FFXFSR4TemporalUpscaling` (QualityMode 2), and starting with that the
  game quits right after its first frame (twice, no crash report). The 13.9 fps run may not have
  used FSR at all. Back to TSR. XeSS not tried.
- Official minimum spec (GTX 1660 / RX 5600 XT) is 1080p Low 30 fps; recommended RTX 3070 for
  1080p High 60. The M1 Pro's 16-core GPU is about a GTX 1660 in raw compute, so 1080p native
  Medium-High 30-40 fps is beyond the hardware even with zero translation cost.
- **msync: not used (decision with the user: keep fsync).** marzent/wine-msync targets Wine 9 /
  CrossOver 22-23 and does not apply to the runtime's Wine 11 (66-98 rejected hunks; Wine 11
  reworked synchronisation). The runtime's fsync already waits in user space through macOS's
  `os_sync_wait_on_address` (the API msync worked around before macOS 14.4), and samples show the
  game's threads idle-waiting, not spending time in synchronisation.

## 2026-11-27 — 1.5 -> 10.6 fps: ExecuteIndirect pre-passes hoisted out of render passes

New `fps:` log line (every 5 s). Gameplay was 1.5 fps (660 ms frames); one submit took 520 ms:
1327 encoders, 660 render passes, 666 indirect draws (UE's instance-culled shadow draws). Every
indirect draw ended its render pass to run the argument pre-pass in a compute encoder, then
reopened the pass, each step behind a full queue barrier. Now, when a render pass begins, the
replayer scans ahead to the first command that would end the pass and runs the pre-passes of all
indirect draws in it in one compute encoder before the pass (root arguments set in between are
uploaded during the scan). Same image; 10.6 fps (95 ms frames), GPU 78% busy.

Where the rest goes (`D3D12MTL_PROFILE_MS=3` logs every submit slower than 3 ms): Lumen screen
probes ~22 ms, DOF/translucency/post ~16 ms, base pass ~14 ms, shadows ~7 ms per frame. In busier
views (~9,400 indirect + 4,000 direct draws a frame, from Nanite's fallback meshes) the game is
CPU-bound at ~3.6 fps with the GPU 41% busy; `sample` shows the time in the game's own x86 code
under FEX, not in d3d12mtl. `sg.*` in Engine.ini has no effect (the game applies its own settings);
`r.ViewDistanceScale=0.6` did not reduce draws; cheaper Lumen probes saved ~4 ms GPU but no fps.
With UE's async compute on, 2 of 4 runs showed a tiled pattern and colour cast (Lumen); with
`r.RDG.AsyncCompute=0` (now set by the Steam tool) none did, same fps.

## 2026-11-27 — Speckled characters: stencil SRVs read depth

Characters were black/white noise. Pass-by-pass peeks showed scene colour, TSR and the tonemapper
right; the noise came from a post-process material after tonemapping that reads
`SceneTexturesStruct_CustomStencilTexture` (Texture2D<uint>). `view_format` returned the depth
texture's own format for every view of it, so the stencil SRV (`X24_TYPELESS_G8_UINT` /
`X32_TYPELESS_G8X24_UINT`) read depth bits. Now it is an `X32_Stencil8` view swizzled (0, R, 0, 1)
because D3D returns stencil in G; depth-stencil textures that shaders may read get
pixel-format-view usage. Test: m3_formats part 12. Verified in game (Gustave renders normally).

Bloom: the FFT kernel constants are computed once and cached; one run had a washed-out frame and
another (0,0,NaN) apply factors. The Steam tool now also sets `r.Bloom.CacheKernel=0` and
`r.Bloom.AsyncCompute=0` (constants then identical to good runs, GPU load unchanged).
Note: the game rewrites its Engine.ini on exit and drops our lines; the tool re-adds them on
every launch.

## 2026-11-27 — Expedition 33 gameplay: black frame fixed (five separate causes)

The title screen was right but gameplay was black (before the zero-init fix: pink). Found with
new tools that look at what the GPU really sees (below); each cause was confirmed in the game.

1. **Texture view type vs. shader declaration.** UE's TSR history is a 3840x2160x4 R11G11B10
   array; it reads one slice through a one-slice `Texture2DArray` SRV bound to a `Texture2D`
   declaration (D3D12's only way to pick a slice; real GPUs accept it) and writes it through a
   `RWTexture2DArray`. Metal returns garbage when the view type does not match the shader (a GPU
   probe kernel read a flat colour through the descriptor while a blit of the same texture showed
   the right image). Fix, as the MSC manual recommends for this case:
   `IRCompatibilityFlagForceTextureArray` on every shader and every 1D/2D view created as a 2D
   array (cubes as cube arrays, MS as MS arrays); 1D textures are allocated 2D (MSC reads HLSL 1D
   as 2D). Tests: m3_formats parts 9–10.
2. **No colour-grading LUT.** UE builds its 32^3 LUT with `WriteToSliceMainVS` + a **geometry
   shader** (it does not take the vertex-shader layer path here). d3d12mtl rejects GS pipelines,
   so the LUT pass never ran and the LUT stayed zero: tonemapper output 0 everywhere. Workaround
   until GS emulation exists: `r.PostProcessing.PreferCompute=1` (LUT built by a compute shader,
   which works: m3_formats part 11) and `r.LUT.UpdateEveryFrame=1` (the cached LUT was sometimes
   built wrong once and stayed black; rebuilding every frame is cheap). The Steam tool writes both
   into the game's Engine.ini in our prefix (values the player set win).
3. **Encoder barriers did not order later encoders.** A D3D12 barrier inside a compute encoder
   became an in-encoder barrier only; the next encoder (a render pass sampling the result)
   started without a queue barrier and ran concurrently. Now it also leaves a pending queue barrier.
4. **Zero-initialisation raced with other queues.** New render-target textures were cleared in
   the next submit on any queue; when that was the async-compute queue the clear could land after
   the graphics queue had drawn into the texture. Now cleared on a private queue, CPU waits.

5. **Lossless compression of shader-writable textures.** With everything above in place,
   `allowGPUOptimizedContents = NO` on textures with shader-write usage is still needed: two runs
   with compression (`D3D12MTL_GPU_OPT=1`) were black, five without it were right. Not yet
   understood (likely compression state vs. UAV writes under untracked hazards in Metal 4).

Memory (gameplay, measured with `D3D12MTL_MEMDUMP=1`, a dump of the largest Metal allocations):
6.5 GB Metal (2.3 GB buffers: one 576 MB Nanite streaming pool; 4 GB textures: 512 MB virtual
shadow map pages, ~500 MB virtual texture pools, ~600 MB Lumen atlases) of a 12.8 GB footprint;
the rest is the game's own CPU memory under Wine/FEX. The Steam tool now sets for Unreal games on
M1 `r.Nanite=0` (Nanite cannot rasterise without 64-bit atomics; with it on, Nanite meshes were
simply missing) and, with 16 GB or less, `r.Shadow.Virtual.MaxPhysicalPages=2048` and
`r.Streaming.PoolSize=1500`: Metal 5.2 GB. `r.VT.PoolSizeScale=0.5` caused a tiled pattern over
the frame: not used. The game ignored lowered scalability values written to GameUserSettings.ini.

Still wrong: characters are speckled black/white (not SSS checkerboard); FFT bloom's kernel
constants are sometimes broken (its FindKernelCenter uses a threadgroup spin lock; the bloom
"SceneColorApply" factor became (0,0,NaN)); GS pipelines are rejected (LUT, volumetric fog
injection, translucency volume filter use them).

### Debugging tools added (all off unless the variable is set)

- `D3D12MTL_PEEK_DIR=<dir>`: `echo '<filter>' > <dir>/trigger` while the game runs; the next frame
  logs, per render pass / dispatch / draw input, the texture's format, size, NaN/Inf count, mean and
  max (`peekN.txt`) plus thumbnails. Filter: `|`-separated substrings of `#<pso id> <names>`,
  `@full` = full-size passes. `D3D12MTL_PEEK_DRAWS=1` also peeks draw inputs,
  `D3D12MTL_PEEK_VIEWS=1` copies through the view objects, `D3D12MTL_PEEK_ONLY` filters at start.
- `D3D12MTL_TRACE_PS=h:<FNV-1a of the DXIL>` selects one pipeline (names like MainCS repeat);
  traces now cover dispatches, print descriptor bytes, buffer contents (with
  `D3D12MTL_SHARED_BUFFERS=1`), extra cbuffer rows (`D3D12MTL_TRACE_ROWS=135,238`), any count
  (`D3D12MTL_TRACE_MAX`), and the root signature layout of a hashed compute shader.
- `D3D12MTL_PROBE_PSO=h:<hash>`: a kernel reads descriptor 0 of root tables 0/1 after each dispatch
  of that pipeline, exactly as a shader would, and reports size and texels.
- `D3D12MTL_DUMP_DIR` now dumps compute shaders too; `D3D12MTL_SYNC_ALL=1` serialises everything
  (rules synchronisation in or out); `tests/m4_tsr` replays a dumped compute shader on synthetic
  input; `tools/keysend` presses keys in a game under the same Wine prefix (menus without hands).
- The log now prints Metal-allocated memory and process footprint every 300 presents.

## 2026-11-26 — Expedition 33 (UE 5.4) on d3d12mtl; Steam Play tool

- **UE 5.4 picks Direct3D 12 only with**: export ordinal 102 (`D3D12GetDebugInterface` etc. by
  ordinal, 101–108), shader model 6.6, resource binding tier 3, feature level 12_0, and
  **64-bit atomics** (OPTIONS9/11). Otherwise it falls back to D3D11. Apple7 (M1) has no 64-bit
  atomics at all, so `D3D12MTL_ATOMIC64=1` (experiment) claims them anyway.
- **Placeholder pipelines**: a shader MSC or Metal rejects for a missing hardware feature
  ("Unsupported i64 atomic operation for given target": Nanite, virtual shadow maps) now gets a
  PSO object whose draws/dispatches are skipped, instead of `E_INVALIDARG`. UE dereferenced the
  failed PSO and crashed its render thread (null+8 read at `SandFall-Win64-Shipping.exe+2B56EE6`),
  then hung in its crash handler (`RtlpWaitForCriticalSection` timeouts in the log were that
  hang, not our bug). `D3D12MTL_STRICT_PSO=1` restores failing.
- **GPU error reporting**: every commit carries `MTL4CommitOptions` with a feedback handler that
  logs GPU errors (an aborted command buffer otherwise just leaves fences unsignaled).
  `D3D12MTL_TRACE_SYNC=1` logs submits, queue Signal/Wait and CPU fence signals; a CPU fence
  wait taking ≥10 s is always logged.
- **ClearUnorderedAccessViewUint/Float** implemented (buffer + texture UAVs; a side table maps
  each UAV's CPU descriptor address to its view). It was a stub: UE's virtual texture feedback
  hash table (`BuildFeedbackHashTableCS`) was never cleared, its insert loop spun, and the GPU
  timed out (MTL4CommandQueueError 1) every few frames. Fixed; test in `m3_formats`.
- **Crash found: UE's RDG transient allocator.** A crash inspector (`D3D12MTL_CRASHDUMP=1`,
  vectored handler in `src/wine/pe_main.cpp`: registers, memory, and the UTF-16 name RDG keeps
  at `[rbx+8]`) showed the null comes from the transient allocator's CreateBuffer for
  `Nanite.MainAndPostCandididateClustersBuffer` (4 B × 33,554,432 = 128 MB raw UAV); none of our
  D3D12 calls was made or failed. With `-rdgtransientallocator=0` (UE command-line switch) the
  game runs on our D3D12 at 3456×2234: 1200+ presents in 150 s, no GPU errors, no crash.
  **`-dpcvars=` does not exist in this build** (an earlier "fixed" run with it was luck; the
  crash is intermittent). The DX12 Steam tool passes `-rdgtransientallocator=0` to Unreal games
  (executable under `Binaries/Win64`). Our placed resources do not alias heap memory anyway, so
  the transient allocator buys nothing on d3d12mtl yet. Why UE's allocator refuses a 128 MB
  buffer (exactly the 128 MB default minimum heap size) is not known; real fix together with
  MTLHeap-backed placed resources.
- (Earlier analysis of the crash, kept for reference:) the render thread reads null+8 at
  `SandFall-Win64-Shipping.exe+2B56EE6`, a few frames in. Disassembly: a virtual call (slot 3) on
  an allocator at `this+0x598` of a stack object (most likely FRDGBuilder allocating a pooled
  buffer, desc fields 0x50/0x54/0x58 = bytes per element, count, usage) returns null. None of
  our D3D12 calls fail before it (allocation failures and missing QI interfaces are logged now).
  Not affected by `r.VT.EnableFeedback=0`, resolution, or GPU timeouts. Suspect: a buffer sized
  from GPU results that placeholder pipelines (64-bit atomics) never produce. Next step: get
  the buffer desc at the crash (debugger under FEX), or test with Nanite off.
- **DX11 path works**: Protium's own runtime (DXMT d3d11 + its dxgi) with `-dx11` runs the game
  without crashing: 1236 frames in 120 s (~9–10 fps, 1728×1117, Low), with ~115k query flushes
  per frame in DXMT's stats (occlusion queries; likely the bottleneck). Our dxgi.dll cannot
  serve DXMT's d3d11 (it wants DXMT's private adapter interface), so DX11 mode uses Protium's
  runtime instead of runtime-d3d12mtl.
- **Steam Play tool** `d3d12-metal` (`tools/steam-tool`, installed by
  `tools/install_steam_tool.sh` into `~/Library/Application Support/Steam/compatibilitytools.d`,
  no admin rights): `to_oslist "macos"` like NotProton (whose Steam hook lists such tools);
  runs Protium's `steamplay-launch` with `WINE_INSTALL=runtime-d3d12mtl`, its own prefix under
  `~/projects/protium-release/compatdata/<appid>`, `D3D12MTL_ATOMIC64=1` by default. Log:
  `~/projects/protium-release/logs/<appid>.log`. Steam reads the folder at start-up: restart
  Steam, then Properties → Compatibility. Two tools are installed: "D3D12 -> Metal 4
  (dx12-metal, experimental)" (`D3D12METAL_MODE=dx12`) and "Metal via Direct3D 11 (DXMT,
  stable)" (`dx11`: Protium's runtime, `-dx11` appended to the game's arguments).
- **New Game quit** (user report): after the menu, UE built tessellation PSOs (hull/domain
  shaders, not implemented: ignored) whose vertex shader then returns void, and Metal refused
  them ("RasterizationEnabled is true but the vertex shader's return type is void") →
  `E_INVALIDARG` → UE quits. Now retried with `rasterizationEnabled = NO` (their draws produce
  nothing until tessellation exists). Also UAV-only draws (no RTV, no DSV) were dropped ("draw
  without render targets or depth", 142 times right before the exit): now an attachment-less
  render pass sized by the viewports (`renderTargetWidth/Height`, `defaultRasterSampleCount`).
  Not yet verified in game (needs someone to press New Game).
- **Gameplay (user screenshots)**: GPU timeouts gone after clamping ExecuteIndirect arguments;
  RAM was 19 GB on a 16 GB Mac (swapping). DXGI now reports a third of Metal's working set as
  VRAM/budget (`D3D12MTL_VRAM_MB` overrides) and real CurrentUsage; upload chunks are trimmed.
  Metal memory fell 8.9 → 7.3 GB, app total still ~16.8 GB. Speed ~4–6 fps at 1080p–1440p.
  **Cutscene videos are magenta**: Protium's FFmpeg (libavcodec 58) has no H.264 decoder and
  Proton's winedmo substitutes a placeholder without `STEAM_COMPAT_TRANSCODED_MEDIA_PATH`;
  not a D3D12 issue (same in DX11 mode). Fix = FFmpeg with H.264 + winedmo change (separate).
- **Pink image, real cause**: D3D12 committed resources start **zeroed**, Metal textures start
  with leftover memory. UE displays render targets it has not written yet (the video output on
  the title screen, likely more in game); on d3d12mtl that showed old GPU memory, which
  flickered between black and magenta from frame to frame (measured on back-buffer dumps).
  New render-target/depth textures are now cleared to zero at the start of the next submit
  (`zero_new_textures`). The layered-RT change below is kept (correct, tested) but did not
  fix the colour by itself; the "fixed" screenshot then was a lucky dark frame.
- **Pink image (first, partial) investigation**: the "video" theory was wrong (Proton's placeholder sends black YUY2
  frames, `10 80 10 80`, verified by tracing the uploads). UE built its colour-grading LUT (a
  volume texture) through a geometry shader, which we skip; the whole frame went through a
  garbage LUT. Fix: report `VPAndRTArrayIndexFromAnyShaderFeedingRasterizerSupportedWithoutGSEmulation`
  and support layered RTV/DSVs (renderTargetArrayLength; clears per slice). Verified with
  back-buffer screenshots (`D3D12MTL_SCREENSHOT_DIR`): the title screen is correct now.
  Debug aids added: `D3D12MTL_TRACE_PS=<PS name part>` (root CBVs, sampler/texture tables of
  matching draws, video uploads), `D3D12MTL_DUMP_DIR` (DXIL of matching PSOs, disassemble
  with build/dxc/bin/dxc -dumpbin), `D3D12MTL_PROFILE` (per-submit GPU time, encoders, barriers).
- **Performance**: a D3D12 barrier no longer ends a compute encoder (in-encoder barrier);
  ExecuteIndirect dispatch pre-pass runs in the same encoder. Menu throughput ~1.5–2×.
  msync not needed: Protium's Wine runs fsync on os_sync_wait_on_address ("fsync: up and
  running"); the game is GPU-bound anyway.
- **RAM**: DXGI budget = min(working set / 3, 80% of RAM − the process's non-GPU memory),
  recomputed per QueryVideoMemoryInfo (`D3D12MTL_RAM_PERCENT`, `D3D12MTL_VRAM_MB`). Menu ≈ 6.6 GB.
- **"OS Error 260" from Steam**: the game's Launch Options were `MTL_HUD_ENABLED=1 WINEMSYNC=1
  %command%`; Mac Steam then spawns argv[0] = "MTL_HUD_ENABLED=1" ("Failed to spawn process",
  console_log.txt). NotProton's hook rewrites such commands through `/bin/sh -c` only for its own
  tool. Launch Options must be empty (or `%command% args`) for our tools; the HUD is
  `D3D12METAL_HUD=1` in the tool's conf. Steam starts `Expedition33_Steam.exe` (UE bootstrap,
  forwards its arguments), so Unreal is detected by `Engine/Binaries` next to the executable too.
- Game settings in our prefix lowered to Low, windowed 1728×1117 (backup:
  `GameUserSettings.ini.bak`): Epic at 3456×2234 is far beyond an M1 Pro.

## 2026-11-26 — M3 compatibility pass: what engines call on start-up and every frame

- **Interfaces**: Device up to `ID3D12Device9`, `ID3D12GraphicsCommandList6`, `ID3D12Resource2`,
  `ID3D12Fence1`, `ID3D12Heap1` (the newest without the Agility SDK); stubs regenerated, QI
  answers every level. Implemented: `CreatePipelineState` (pipeline state streams, d3dx12
  layout incl. DEPTH_STENCIL1/2, RASTERIZER1/2), `CreateCommandList1`, `CreateCommittedResource1/2`,
  `CreatePlacedResource(1)`, `CreateHeap(1)`, `GetResourceAllocationInfo(1)` (footprint estimate,
  64 KB aligned), `GetCopyableFootprints1`, residency calls (no-ops: one residency set),
  `SetEventOnMultipleFenceCompletion`, `BeginRenderPass`/`EndRenderPass` (clears + bind; no
  resolves yet), `GetDesc1`.
- **Placed resources get their own memory** (no aliasing yet; TODO MTLHeap placement).
- **`SetEventOnCompletion` with a Win32 event** (what every game does): a waiter thread blocks
  in the backend on the MTLSharedEvent, then `SetEvent`. One thread per call for now (TODO: one
  waiter per fence).
- **CheckFeatureSupport** (`src/frontend/features.cpp`): root signature 1.1, wave ops (32 lanes),
  architecture/architecture1 (UMA, tile-based), format support/info, MSAA 1/2/4, GPU VA bits,
  queue priorities; OPTIONS2–21 and other unsupported blocks answered "zeroed = not supported".
  Shader model still capped at 6.0.
- **RTS0 root signatures**: parser for versions 1.0/1.1/1.2 from a DXBC/DXIL container (DXC
  `-T rootsig_1_1` output, or `[RootSignature]` compiled into a shader); PSOs without
  `pRootSignature` take the one embedded in their shaders.
- **IDXGIOutput6** in our dxgi.dll from Wine's user32 (`EnumDisplayMonitors`,
  `EnumDisplaySettingsExW`): real monitor name/rect and display modes, closest-mode search.

Test `m3_compat` (native, ARM64 Wine, x86-64 FEX — all pass): Device9/CommandList6/Resource2/
Fence1, feature queries, RTS0 blob in a pipeline state stream, embedded root signature PSO,
placed RT + readback, render pass clear, Win32 event wait, DXGI output
(`\\.\DISPLAY1`, 3456×2234, 80 modes on this MacBook Pro). **All suites: native 6/6, ARM64
Wine 7/7, x86-64 FEX 7/7.**

Still missing for many games: **DXBC (SM 5.x) shaders** (MSC takes only DXIL — needs DXMT's
airconv or a DXBC→DXIL step), typed buffer views, UAV counters, ClearUnorderedAccessView*,
queries/timestamps, ExecuteIndirect, resolves, Agility SDK (`D3D12SDKVersion`/`D3D12GetInterface`),
mesh/geometry/tessellation, a real Steam game end to end.

## 2026-11-26 — x86-64 programs run through FEX on our D3D12 (no paid signing)

User asked to get past the signing requirement. **Not done by weakening macOS security** (no
SIP/AMFI changes). Instead: Protium's *released* runtime is notarized and its Wine loader is
signed by Protium's developer (team 922Z3D8FB9) with — verified with `codesign -d
--entitlements` — `com.apple.developer.cross-architecture-support`, `allow-jit`,
`disable-executable-page-protection`, **`disable-library-validation`**, `custom-x18-abi-toggle`.
The last-but-one lets it load our ad hoc-signed `d3d12.so`.

- Downloaded `Protium-0.4.1.dmg` (213 MB, sha256 `25e0d57c…07ac` = GitHub digest) into
  `~/projects/protium-release/`, copied `Protium.app` out (not installed in /Applications,
  user's system untouched). An x86-64 hello program ran in it at once (4K pages, FEX).
- `x64.mk`: `d3d12.dll` and `dxgi.dll` built **ARM64X** (`arm64ec-w64-mingw32-clang++ -marm64x`,
  machine 0xA64E with an ARM64EC hybrid half), linked against winecrt0/ntdll of a second Wine
  build with ARM64EC (`PE_MODE=msvc WINE_ARCHS=arm64ec,aarch64`, `wine-arm64ec`). Under
  ARM64EC, unix calls go through winecrt0's `__wine_unix_call_arm64ec` (`src/wine/pe_main.cpp`).
- Installed into a **copy** of the runtime (`runtime-d3d12mtl`), Protium's d3d12/dxgi kept as
  `*.dll.protium`; same arm64 `d3d12.so` as the Wine build.
- x86-64 tests are built with `x86_64-w64-mingw32-clang++` against mingw's own d3d12/dxgi
  import libraries (like a game); our private counter is found with GetProcAddress.

**Result: all 6 tests pass as x86-64 programs through FEX** (clear/copy, triangle, window at
~90–110 fps with vsync and the present probe exact, compute, textures, 3D mesh), same backend
call counts as native. Test loops now wait for `wineserver -w` between programs (back-to-back
starts were killed while the previous process tree shut down).

Test status: native 5/5, ARM64 Wine 6/6, x86-64 via FEX 6/6.

## 2026-11-26 — M2 done: vertex/index buffers, depth/stencil, blending

- **Vertex input** = MSC's default "Metal vertex fetch" (manual §"Metal vertex fetch"): shader
  input *i* from MSC's vertex reflection (`IRShaderReflectionCopyVertexInfo`; names are the
  lower-cased semantic + index, e.g. `position0`, `texcoord3`) is Metal attribute 11 + *i*;
  D3D12 input slot *s* is Metal buffer 6 + *s* with `MTLBufferLayoutStrideDynamic`, bound per
  draw with `-[MTL4ArgumentTable setAddress:attributeStride:atIndex:]` (table created with
  `supportAttributeStrides = YES`). APPEND_ALIGNED offsets resolved in the front end.
- **Index buffers**: Metal 4's `drawIndexedPrimitives:…indexBuffer:(MTLGPUAddress)` takes the
  address D3D12 gives (`D3D12_INDEX_BUFFER_VIEW.BufferLocation`) — no lookup. MSC draw params:
  `IRRuntimeDrawIndexedArgument` at index 4, `MTLIndexType + 1` at index 5.
- **Depth/stencil**: DSVs reuse the RTV descriptor struct; render passes get depth (+ stencil
  for D32S8) attachments; `ClearDepthStencilView` = own pass with clear load actions; PSO's
  `D3D12_DEPTH_STENCIL_DESC` → `MTLDepthStencilState` built at PSO creation; depth bias, blend
  factor and stencil reference set on the encoder. Typeless depth resources (R32_TYPELESS with
  ALLOW_DEPTH_STENCIL) become `Depth32Float`; their SRVs read the depth texture as is.
  Metal 4 render pipelines carry no depth format — nothing to match there.
- **Blending**: per-RT `blendingState` + factors/ops (D3D12_BLEND → MTLBlendFactor incl. dual
  source and blend factor), alpha-to-coverage. Logic ops are unsupported on Metal (logged).
- Makefile: generated shader headers marked `.SECONDARY` (make deleted them as intermediates,
  which broke parallel builds).

Test `m2_mesh` (native + Wine, validation on): two vertex buffers (per-vertex + per-instance),
16-bit index buffer with `BaseVertexLocation`, root CBV transform, D32 depth clear/test/write,
an occluded quad, and a 50% alpha-blended quad — left half (0,128,128,255), right half
(0,255,0,255), every pixel exact.

**Status: all 5 native tests and 6 Wine tests pass.** Not yet: typed buffer views, UAV
counters, `ClearUnorderedAccessView*`, clears with rects, RTS0 root-signature blobs, resolve,
queries, ExecuteIndirect, geometry/tessellation (MSC has Metal 4 emulation helpers), placed
resources/heaps, IDXGIOutput, x86-64 programs through FEX.

## 2026-11-26 — M2 core done: bindless descriptors, textures + samplers, compute

**User preference:** fully autonomous from here ("auto làm tất cả"); no confirmations. Git set up
locally (`main`, no remote); `tools/fetch_deps.sh` re-fetches the pinned third-party sources
that `.gitignore` leaves out.

Descriptors = Metal Shader Converter's `IRDescriptorTableEntry` (24 bytes, layout read from
`metal_irconverter_runtime.h` 4.0.3: buffer `{va, 0, size}`, texture `{0, MTLResourceID, minLOD
bits}`, sampler `{MTLResourceID, 0, LOD bias bits}`), so
`GetDescriptorHandleIncrementSize(CBV_SRV_UAV|SAMPLER) = 24`:
- Shader-visible CBV/SRV/UAV and sampler heaps are one shared `MTLBuffer` each (in the device
  residency set); GPU descriptor handle = its `gpuAddress` + index·24, which is exactly what a
  root descriptor table entry holds. CPU-only heaps are malloc'd; `CopyDescriptors*` = memcpy.
- CBVs, buffer SRV/UAVs (structured, raw) and whole-texture SRV/UAVs are written by the PE side
  with **no backend call** (test checks it). Texture views that differ (format, type, mip/array
  range, cube) are created once per distinct view (`newTextureViewWithPixelFormat:…`) and kept
  with the resource. Textures that are typeless or have an sRGB twin get
  `MTLTextureUsagePixelFormatView` (may cost lossless compression; only for those formats).
- Samplers: backend `MTLSamplerState` with `supportArgumentBuffers`, cached by description;
  D3D12 filter bits decoded (min/mag/mip, anisotropic, comparison); Metal has only 3 border
  colours (nearest chosen); min/max reduction filters unsupported.
- `SetDescriptorHeaps` binds the heaps at MSC bind points 0/1 (SM 6.6 direct heap indexing).
- **Static samplers** (MSC manual + a probe program): MSC adds **one** extra descriptor
  table after the root parameters for all static samplers (1 or 3 samplers → 1 entry, at an
  offset MSC chooses, e.g. 24 after 12 bytes of constants). The backend builds that table at
  `CreateRootSignature`; its address is pre-filled into every top-level argument buffer
  (`RootSignature::root_template`). Assumed order: declaration order.
- Root signature offsets: MSC aligns entries (12 bytes of constants → next entry at 16), so we
  always use MSC's reported offsets, never our own sums.

Compute: `CreateComputePipelineState` → MSC (numthreads from `IRShaderReflectionCopyComputeInfo`)
→ `MTL4ComputePipelineDescriptor` with `requiredThreadsPerThreadgroup`; compute root
signature/arguments kept separately from graphics; `Dispatch` = `dispatchThreadgroups` on the
compute encoder that copies also use.

Tests (native and Wine, all pass, Metal validation on): `m2_compute` (root constants + table
{StructuredBuffer SRV, RWStructuredBuffer UAV} in a shader-visible heap + root UAV; 4096/4096
values exact), `m2_texture` (4×4 texture uploaded with CopyTextureRegion, SRV created in a CPU
heap and copied into the shader-visible heap, point sampling; left half via sampler heap,
right half via static sampler — every pixel exact). Earlier M1 tests unchanged and passing.

Not yet (M2 rest / M3): vertex + index buffers (`IASetVertexBuffers`, `DrawIndexedInstanced`),
depth/stencil, blending, typed buffer views, UAV counters, `ClearUnorderedAccessView*`,
RTS0 root-signature blobs from shipped shaders, IDXGIOutput.

## 2026-11-26 — M1c done: D3D12 renders into a real window (DXGI swap chain → CAMetalLayer)

**User preference from now on:** pick technical options myself, keep going; still ask for
sudo, paid items, Apple-ID steps.

**Decision (mine): own minimal `dxgi.dll`, not DXMT's.** DXMT's dxgi needs Xcode's `metal`
compiler (its meson runs `xcrun metal` on `.metal` files) plus a LLVM 15 build, and its
`IMTLSwapChainFactory` is DXMT-internal. Ours: `src/dxgi/dxgi.cpp`, PE only (no unixlib) —
factory (IDXGIFactory6 chain) and one adapter (IDXGIAdapter4: "Apple M1 Pro", vendor 0x106B,
working set as dedicated memory, budget event signalled at registration); swap chains are
delegated to `d3d12.dll`'s export `d3d12mtl_create_swapchain`, adapter facts to
`d3d12mtl_adapter_info`. It replaces Wine's dxgi in our test install (Wine's d3d11 won't work
there). Interop with DXMT's dxgi (`IMTLSwapChainFactory`) can be added when bundling with
Protium (M3).

Swap chain (`src/frontend/swapchain.cpp`, IDXGISwapChain4): back buffers are committed RT
textures; `Present` = **1 backend call**; ResizeBuffers, GetCurrentBackBufferIndex, latency
waitable event, colour space (sRGB only), fullscreen = borderless no-op.

Backend (`src/backend/present.mm`), verified against Protium's winemac.drv source:
- `dlsym(RTLD_DEFAULT, "macdrv_functions")` → `get_win_data(hwnd)` → 4th pointer = client view →
  `macdrv_view_create_metal_view(view, MTLDevice)` → `macdrv_view_get_metal_layer` → CAMetalLayer.
- Present: `nextDrawable` → render pass copying the back buffer texel-exact (MSL compiled at
  runtime by MTL4Compiler; RGBA→BGRA) → `waitForDrawable:` → commit → `signalDrawable:` →
  `[drawable present]` on the app's MTL4 queue, after a queue barrier on its earlier work.
- **Metal 4 needs `CAMetalLayer.residencySet`** (macOS 26+) used on any command buffer that
  renders into a drawable (`useResidencySet:`).
- `displaySyncEnabled` follows the sync interval. Layer formats: BGRA8 (for RGBA8/BGRA8),
  RGBA16F, RGB10A2.

**Result** (`tests/m1c_window.cpp`, Win32 window 640×480, FLIP_DISCARD ×2, 300 frames of a
moving rectangle over a cycling background): 0 Present failures, back-buffer index alternates,
all frames complete, **~120 fps with Present(1)** (the M1 Pro's 120 Hz ProMotion display),
Metal validation silent. **Window contents verified**: with `D3D12MTL_PRESENT_PROBE=1` the
backend copies drawable pixel (4,4) out of the real drawable each present; last frame =
B58 G31 R1 A255, exactly the expected background. (`screencapture` and computer-use need
Screen Recording / Accessibility permissions, not granted — the probe avoids them.)

**Wine gotcha:** without `WINEDLLOVERRIDES="mscoree=;mshtml="`, wineboot waits ~5 min on the
Mono/Gecko install prompt and later runs get killed (exit 137) while it is still updating the
prefix. `wine.mk test` now sets it (as Protium does).

Run everything: `make test` (native) and `make -f wine.mk test` (Wine: M1a, M1, M1c).

## 2026-11-26 — M1b done: Windows ARM64 programs draw through our d3d12.dll under Wine

**Result:** `build/wine/tests/m1a_clear_readback.exe` and `m1_triangle.exe` (aarch64 Windows
PE, built with llvm-mingw) pass under Protium's Wine, also with `MTL_DEBUG_LAYER=1
MTL_SHADER_VALIDATION=1`. Same numbers as native: 0 unix calls while recording, 1 per
ExecuteCommandLists, 1 per PSO. They import `d3d12mtl_debug_backend_calls`, which only our DLL
exports, so Wine's own d3d12 cannot have stood in. Run: `make -f wine.mk test`.

Toolchain and installs (user-approved):
- Homebrew: `bison autoconf gnutls libgcrypt`, then `pkgconf freetype` (configure needs them).
- llvm-mingw **20261020** ucrt-macos-universal (124 MB), sha256 `e9c13e4e…c17e` = GitHub's
  digest, in `~/projects/proton-macos-toolchain/` (clang 23.1.4).
- Wine = Protium's submodule `0xLeathery/protium-wine` @ `989127a2` (branch macos-arm64,
  shallow, 342 MB) in `refs/protium/wine`; built by `refs/protium/macos/build-wine.sh`
  (aarch64 PE side, mingw mode, ad hoc signed with the x18 entitlement) into
  `~/projects/proton-macos-build/wine-aarch64`, installed to `…/install-aarch64`.
- **Needs the macOS 27 SDK**: Wine calls `posix_spawnattr_set_4k_page_size_np` (loader/main.c,
  dlls/ntdll/unix/loader.c), absent from CLT 26.2. The user installed **Command Line Tools 27.2**
  (SDK `MacOSX27.2.sdk`, Apple clang 21.0.0). Our native build and tests pass on it too.

How our d3d12 plugs into Wine (verified in `dlls/ntdll/unix/loader.c`):
- A builtin is searched in Wine's own `dlls/` / `lib/wine` **before** `WINEDLLPATH`, so ours must
  replace Wine's `lib/wine/aarch64-windows/d3d12.dll` (Wine's kept as `d3d12.dll.wine`); its
  unixlib is the same name with `.so` in `aarch64-unix/` → `d3d12.so`.
- PE side (`src/wine/pe_main.cpp`): `DllMain` → `__wine_init_unix_call()` (winecrt0); calls go
  through `__wine_unix_call_dispatcher(__wine_unixlib_handle, code, args)`. Linked with
  `-static` (libc++ inside the DLL), `-lwinecrt0 -lntdll`, exports from `src/wine/d3d12.def`,
  marked builtin with `winebuild --builtin`.
- Unix side (`src/wine/unixlib.cpp`): `__wine_unix_call_funcs[]`, one entry per ABI call code,
  each forwarding to `d3d12mtl_backend_call`. Links only Metal/Foundation (not ntdll.so).
- **ABI note:** with mingw, `d3d12.h` declares struct-returning methods (`GetDesc`,
  `GetCPUDescriptorHandleForHeapStart`, …) in their hidden-`RetVal` form, which is how MSVC-built
  games call them. Our DLL implements that form under `_WIN32` (generated stubs keep both
  `#if` branches), so it is ABI-compatible with real games. Tests use a helper for it.
- `__uuidof` under mingw needs `dxguids.h` too; `ID3D10Blob`'s IID is declared by us.

Known: Wine prints a FreeType warning at run time (Homebrew's freetype is not on Wine's library
path; Protium bundles it in `lib/external`). Harmless for these tests.

Next: M1c (windowed present through DXMT's dxgi), and/or x86-64 test programs through FEX —
those need the loader signed with the cross-architecture entitlement (paid Apple Developer
Program) or a Protium release's signed loader.

## 2026-11-26 — M1a done: a D3D12 program draws on Metal 4 (native macOS)

`tests/m1_triangle.cpp` — plain D3D12 code: `D3D12SerializeRootSignature` (4 root constants
at b0) → `CreateRootSignature` → `CreateGraphicsPipelineState` from DXIL (built by our DXC at
`make` time, embedded) → one command list: clear, **two draws in one render pass** with
different scissors and different `SetGraphicsRoot32BitConstants`, barrier, copy to readback.
**Passed under `MTL_DEBUG_LAYER=1` and `MTL_SHADER_VALIDATION=1`**: both halves exact,
0 backend calls while recording, PSO creation = 1 backend call. M1a test still passes.

What was added:
- ABI: `ROOTSIG_CREATE/DESTROY`, `PSO_CREATE_GRAPHICS/DESTROY`; commands `SET_PSO` (+ raster
  state Metal sets on the encoder), `SET_RENDER_TARGETS` (RTV contents copied at record time,
  as D3D12 reads CPU descriptors at the call), `SET_VIEWPORTS`, `SET_SCISSORS`,
  `SET_ROOT_ARGS` (variable-length copy of the top-level argument buffer), `DRAW`.
- `src/backend/shader.mm`: **MSC loaded with `dlopen`** (`$D3D12MTL_MSC_PATH` or
  `/usr/local/lib/libmetalirconverter.dylib`), so a missing MSC fails PSO creation with an
  install hint instead of failing the DLL load. Root signature → `IRRootSignature`; per-parameter
  top-level offsets taken from MSC (refuses if its entry count ≠ parameter count). DXIL →
  metallib → `newLibraryWithData:` → `MTL4Compiler` render PSO; entry name from MSC reflection.
- `src/backend/backend.mm`: per-queue **upload ring** (1 MB shared chunks, recycled on the queue
  timeline) for root arguments and MSC draw params; one `MTL4ArgumentTable` per queue bound at
  each render encoder; indices 2 (top-level AB), 4 (draw args), 5 (non-indexed flag) set per draw.
  Render passes open on the first draw after a target change (load/store), close on
  barrier/copy/clear. Scissors clamped to the target (Metal requires it).
- `src/frontend/pipeline.cpp`: serialized root signature = private flat "D3MR" blob (1.0 and
  1.1 descs); `RootSignature`, `PipelineState`, `Blob`. Command list keeps a CPU copy of the
  top-level AB and emits it once per draw only when changed.
- Enum values crossing the ABI are `static_assert`ed on both sides (D3D12 side in the front
  end, MSC/Metal side in the backend).

Not yet (next steps in M1/M2): DXBC/RTS0 root-signature blobs from shipped games, root
signatures embedded in shaders, input layouts / vertex buffers (MSC stage-in), index buffers
(`DrawIndexedInstanced`), blending, depth/stencil, static samplers, shader-visible descriptor
heaps, compute PSOs. Then M1b (Wine build) and M1c (present through DXMT's dxgi).

## 2026-11-26 — DXC built; DXIL → MSC → Metal 4 draw verified

- With user approval: `brew install cmake ninja` (cmake 4.5.1, ninja 1.13.2).
- DXC **v1.9.2609** (commit `01b62ad4`, matches the release) cloned to `third_party/dxc-src`,
  built to `build/dxc/bin/dxc` in **3 min 20 s** (target `dxc` only; SPIR-V, tests, docs off;
  `-DCMAKE_POLICY_VERSION_MINIMUM=3.5` needed with CMake 4). Configure/build logs in `build/`.
  Produces signed-looking DXIL containers with a shader hash on macOS.
- `tests/shaders/triangle.hlsl` → `vs_6_0`/`ps_6_0` DXIL → `metal-shaderconverter
  --minimum-gpu-family=Apple7 --deployment-os=macOS --minimum-os-build-version=26.0.0` → metallibs.
- MSC reflection without a root signature: `b0` = one 24-byte `IRDescriptorTableEntry` at
  top-level AB offset 0 (`{gpuVA, textureViewID, metadata=size}`).
- **`tools/m0/msc_metal4_draw.m` — passed under `MTL_DEBUG_LAYER=1`:** metallibs loaded,
  `MTL4Compiler` builds the render PSO, full-screen triangle drawn with every pixel exactly the
  tint (64,128,255,255). Binding model proven for the backend:
  - top-level argument buffer → `MTL4ArgumentTable setAddress:atIndex:2`;
  - MSC draw params (`IRRuntimeDrawArgument`) → index 4 and the non-indexed flag (`uint16 0`)
    → index 5, written into a GPU buffer, since Metal 4 has no `setVertexBytes`. The backend will
    keep a per-submit upload ring for these and for root-parameter blocks.
  - `setArgumentTable:atStages:` with `MTLRenderStageVertex | MTLRenderStageFragment`.

**Next:** put this into d3d12mtl — `D3D12SerializeRootSignature`/`CreateRootSignature` →
`IRRootSignature`, `CreateGraphicsPipelineState` → DXIL conversion through `libmetalirconverter`
in the backend + `MTL4Compiler` PSO, and `SetGraphicsRoot*`/`DrawInstanced` in the command stream.

## 2026-11-26 — Metal Shader Converter installed and checked

Installed by the user (pkg `com.apple.metal` 1.0.1): **metal-irconverter 4.0.3**
(`ir_version.h` 4.0.3, default triple `air64-apple-macosx15.0.0`).

| Item | Where |
|---|---|
| CLI | `/usr/local/bin/metal-shaderconverter` |
| Library | `/usr/local/lib/libmetalirconverter.dylib` (universal x86_64 + arm64, `@rpath` install name) |
| Headers | `/usr/local/include/metal_irconverter{,_runtime,_ext}/` |
| Manual | `/opt/metal-shaderconverter/docs/UserManual.md` |

**License (read on disk):** `LICENSE.txt` next to both header folders is **Apache-2.0**
(© 2023-2025 Apple). That covers the headers / runtime header. **No file on disk states the terms
for the binary `libmetalirconverter.dylib`**; those were in the installer's license screen, which
is not kept. Until we have that text, plan **not to bundle the dylib**: the runtime loads it
from `/usr/local/lib` and the user installs MSC themselves (like Protium's mtld3d download).

**Facts from the manual / headers (verified):**
- Requires Argument Buffers Tier 2 (M1 Pro: yes). Supports SM 6.0–6.4 and 6.6 partially
  (64-bit atomics limited); SV_ViewID (6.1) and Sampler Feedback (6.5) unsupported; pre-6.0 limited.
- Fixed bind points: descriptor heap 0, sampler heap 1, **top-level argument buffer 2**,
  hull/domain 3, draw arguments 4, uniforms 5.
- `IRDescriptorTableEntry` = `{gpuVA, textureViewID, metadata}`, 24 bytes → our CBV/SRV/UAV heap
  entry format for M1/M2.
- Root signature structs (`IRRootParameter1`, `IRDescriptorRange1`, …) mirror D3D12's 1:1.
- **Metal 4 support:** runtime header has `mtl4argumenttable_t` / `mtl4renderencoder_t` and
  `IRRuntime4Draw*GeometryEmulation`, `IRRuntime4Draw*TessellationEmulation`,
  `IRRuntime4BindScratchBuffer` — Metal 4 paths for GS/tessellation emulation exist.
- `IRGPUFamily` includes Apple7 (M1) → `IRCompilerSetMinimumGPUFamily(…, IRGPUFamilyApple7)`.

**Smoke test** `tools/m0/msc_smoke.c` (links `-lmetalirconverter`, CLT only) — passed:
root signature {4 root constants b0, root CBV b1, SRV table t0–t3} →
top-level AB offsets 0 (16 B inline constants), 16 (8 B CBV address), 24 (8 B table pointer).

**Blocker for draws: no DXC on macOS.** Latest DXC release v1.9.2609 (2026-09-29) ships only a
Windows zip and a Linux x86-64 tarball; not in Homebrew. Options: build DXC from source
(needs `brew install cmake ninja`, user approval) — recommended; or wait for Wine and run the
Windows dxc.exe.

## 2026-11-26 — Packaging as a Steam Play tool; NotProton (researched, nothing built)

- **Mac Steam already contains Steam Play** (Linux's), switched off. Protium switches it on with one
  line in `steam_dev.cfg` (`@sSteamCmdForcePlatformType linux`) and installs tools into
  `/usr/local/share/steam/compatibilitytools.d/<tool>/` — `compatibilitytool.vdf`
  (`from_oslist windows`, `to_oslist linux`), `toolmanifest.vdf` (`commandline "/run %verb%"`-style),
  and a `run` script that gets `waitforexitandrun <game.exe>` from Steam. Each game picks its
  tool in Steam → Properties → Compatibility. (Read in `refs/protium/compatibilitytool.vdf.template`,
  `macos/steamplay-tools/`, `macos/steamplay`.)
- Protium puts D3D12 in by copying `d3d12.dll`/`d3d12core.dll` over Wine's in its bundle
  (`bundle-wine.sh`, `VKD3D_DIST`). Our `d3d12.dll` + `d3d12mtl.so` would go in the same way.
- **NotProton** (github.com/NotProtonNot/NotProton, public README read 2026-11-26; the repo could not be
  cloned non-interactively): installed with `brew install --cask notprotonnot/notproton/notproton`;
  requires paid **CrossOver** (26.3 or Preview 20260821/20261006/20261015); turns Steam Play on by
  injecting its own dylib; copies CrossOver into `~/Library/Application Support/notproton/runners/`
  and patches its ntdll. README: support for alternatives to CrossOver is "not planned"; custom
  DXMT/D3DMetal builds are only "a future update". GPL-3.0 plus other licenses.
- ⇒ "Sharing" with NotProton realistically means **side by side in Steam's tool list, chosen per
  game**, not our DLL inside NotProton's CrossOver runner (different Wine build/ABI, unsupported,
  and possibly blocked by code-signing library validation — unverified).
- Unverified: whether Protium's `steam_dev.cfg` switch and NotProton's injected dylib conflict
  when both are installed.

## 2026-11-26 — M1a part 1: no-shader D3D12 path runs on Metal 4 (native macOS)

**Decisions approved by user:** own D3D12 front end on Metal 4 (DXMT's d3d12 is reference
only), project license **LGPL-2.1-or-later** (`LICENSE`).

**Built** (`make`, CLT only): `build/libd3d12mtl.dylib` exporting `D3D12CreateDevice`.

| Piece | File |
|---|---|
| PE↔unix ABI: call codes, param structs, command stream records | `include/d3d12mtl_abi.h` |
| Metal 4 backend: device + residency set, MTL4 queue with allocator pool, stream replayer, shared events | `src/backend/backend.mm` |
| D3D12 front end: Device, CommandQueue, CommandAllocator, GraphicsCommandList, Resource, DescriptorHeap (RTV), Fence | `src/frontend/*.cpp` |
| Stub bases for every unimplemented method, generated from `d3d12.h` | `tools/gen_stubs.py` → `src/frontend/d3d12_stubs.hpp` |
| MTLPixelFormat / MTLStages numbers for the PE side, `static_assert`ed against the SDK in the backend | `src/common/*.hpp` |
| D3D12 headers for native builds | `third_party/DirectX-Headers` (Microsoft, MIT, commit `61c77189`) |

**Test** `tests/m1a_clear_readback.cpp` (`make test`, runs with `MTL_DEBUG_LAYER=1`), all passed,
validation layer silent, 0 compiler warnings:
- clear RTV → barrier → CopyTextureRegion to a GetCopyableFootprints layout → map readback: exact colour, all 64×64 pixels, two frames with allocator/list reuse;
- UPLOAD → DEFAULT → READBACK buffer copies: 4096/4096 bytes;
- **0 backend calls while recording a command list; exactly 1 per ExecuteCommandLists** (the transition-budget rule, now enforced by a test).

**Implementation notes / known simplifications (to revisit):**
- Barriers: every barrier ends the current encoder and the next encoder begins with
  `barrierAfterQueueStages:beforeStages:visibilityOptions:`; each command list starts with a full
  barrier (D3D12 state decay at ECL boundaries). Correct but coarse — refine in M5.
- Copies use `MTL4ComputeCommandEncoder` (Metal 4 has no separate blit encoder).
- One `MTL4CommandBuffer` per ExecuteCommandLists; `MTL4CommandAllocator`s recycled from a
  per-queue pool keyed on an internal `MTLSharedEvent` timeline.
- All resources use `MTLHazardTrackingModeUntracked` and live in one device residency set,
  committed lazily once per submit.
- `ID3D12Fence::GetCompletedValue` still crosses (1 call per poll) — TODO before games.
- `SetEventOnCompletion` with a Win32 event handle is not implemented (M1b needs it).
- Textures in CPU-visible heaps stay private (no texture Map); D24S8 → Depth32Float_Stencil8.
- Feature level capped at 11_1 / SM 6.0 until M2 proves bindless.

**Next (M1a part 2):** root signatures, PSOs and draws — needs Metal Shader Converter installed,
plus precompiled DXIL test shaders (DXC).

## 2026-11-26 — Decision: Metal Shader Converter for M1

- **Chosen by user:** Apple Metal Shader Converter (MSC, `libmetalirconverter`) is the DXIL → metallib
  backend for M1–M3, behind a `ShaderBackend` interface. DXMT airconv stays the fallback.
- State: **not installed yet** (checked: no `metal-shaderconverter` on PATH, no
  `/opt/metal-shaderconverter`, no pkg receipt, nothing in `~/Downloads`).
- Waiting on the user to download it (Apple ID). After install, verify before coding against it:
  1. License text in the package: may the dylib be redistributed in our bundle?
  2. Version, supported shader models / stages, minimum macOS.
  3. Header names for the root-signature API and the top-level argument buffer bind point,
     and whether its runtime header (`metal_irconverter_runtime.h`) has Metal 4 helpers or
     only Metal 3 (`useResource`) ones.
  4. Whether it links from CLT-only builds (it should: plain C API + dylib).

- Still open from ARCHITECTURE.md §8: project license, own front end vs. DXMT fork, toolchain
  installs (Xcode, `brew install meson ninja`, llvm-mingw).

---

## 2026-11-26 — M0 done, reference repos studied

### M0: environment (verified)

| Item | State |
|---|---|
| Machine | Apple M1 Pro, macOS 27.3 (build 26C5047e) |
| Developer tools | **Command Line Tools only**, `xcode-select -p` = `/Library/Developer/CommandLineTools` (CLT 26.2) |
| SDKs | `MacOSX26.2.sdk` (default), 26, 15.4, 15. **No macOS 27 SDK** — the OS is newer than the SDK; fine for Metal 4 (API_AVAILABLE macos 26.0) |
| Swift / clang | Swift 6.2.3, Apple clang 17 (clang-1700.6.3.2) |
| `metal` / `metallib` offline shader compiler | **missing** (`xcrun: unable to find utility "metal"`) — comes with Xcode + its Metal toolchain component |
| Metal Shader Converter | **not installed** (no `metal-shaderconverter`, no `/opt/metal-shaderconverter`) |
| Homebrew | present (`/opt/homebrew/bin/brew`); no meson/ninja/llvm-mingw/wine yet |
| Wine | none |
| Metal 4 headers | present in CLT SDK 26.2: `MTL4CommandQueue.h`, `MTL4CommandBuffer.h`, `MTL4ArgumentTable.h`, `MTL4Compiler.h`, `MTL4RenderPass.h`, `MTL4MeshRenderPipeline.h`, `MTL4Counters.h`, ... |

`probe_metal4.swift` (build output in `build/probe_metal4.out`):

```
name: Apple M1 Pro, unified memory yes, recommended working set 12124 MiB,
max buffer 9093 MiB, max threadgroup memory 32768 B
apple7 yes | apple8 no | apple9 no | mac2 yes | metal3 yes | metal4 yes
argument buffers tier 1 (= Tier 2) | raytracing yes | function pointers yes | dynamic libraries yes
newMTL4CommandQueue / newCommandAllocator / newArgumentTableWithDescriptor:error: /
newResidencySetWithDescriptor:error: / newCompilerWithDescriptor:error:   all yes
```

Note: `supportsRaytracing = yes` on M1 — the Metal RT API exists on Apple7 but is not
hardware accelerated. DXR stays out of scope as decided; it would be possible but slow.

**Extra M0 check, `tools/m0/mtl4_smoke.m`** (ObjC, CLT only) — exercises the exact Metal 4
path the D3D12 backend will use. All passed:

```
MSL runtime compile via MTL4Compiler: ok (42.4 ms)
MTL4 queue submit + shared-event wait: ok (1.63 ms)
compute via argument table: ok (65536/65536 correct)
render triangle: ok (center rgba=124,62,70,255 corner=0,0,0)
```

Conclusion: **Metal 4 runtime is fully usable without Xcode.** Xcode is only needed for
(a) the offline `metal` compiler (we can avoid it: runtime compile or Metal Shader Converter
emit metallibs directly), (b) building DXMT/Protium as their scripts expect, (c) Instruments /
GPU frame capture, which we will want for M4 benchmarking.

Metal 4 API names used in the smoke test, checked against the SDK headers (not memory):
`-[MTLDevice newMTL4CommandQueue]`, `newCommandAllocator`, `newCommandBuffer`,
`newArgumentTableWithDescriptor:error:`, `newCompilerWithDescriptor:error:`,
`newResidencySetWithDescriptor:error:`; `-[MTL4Compiler newLibraryWithDescriptor:error:]`,
`newComputePipelineStateWithDescriptor:compilerTaskOptions:error:`,
`newRenderPipelineStateWithDescriptor:compilerTaskOptions:error:`;
`-[MTL4CommandBuffer beginCommandBufferWithAllocator:]`, `computeCommandEncoder`,
`renderCommandEncoderWithDescriptor:`, `endCommandBuffer`, `useResidencySet:`;
`-[MTL4CommandQueue commit:count:]`, `signalEvent:value:`, `addResidencySet:`;
`-[MTL4ArgumentTable setAddress:atIndex:]`, `setTexture:atIndex:` (takes `MTLResourceID`);
encoder barriers `barrierAfterQueueStages:beforeStages:visibilityOptions:`,
`barrierAfterStages:...`, `barrierAfterEncoderStages:...` with `MTLStages` and
`MTL4VisibilityOptions {None, Device, ResourceAlias}`.

### Reference repos (in `refs/`, shallow clones)

| Repo | Commit | Date |
|---|---|---|
| 0xLeathery/protium | `84dd384a` | 2026-11-25 (Protium 0.4.2) |
| 3Shain/dxmt | `faa73e4a` | 2026-11-24 |

#### Protium — the baseline (verified by reading README, `.github/README.md`, `macos/`)

- Proton 11 Wine built as **native arm64 Mach-O**; game x86 code runs through **FEX as Wine's
  ARM64EC emulator** (x86-64) and WoW64 (32-bit). No Rosetta.
- D3D9 → mtld3d (Metal), D3D10/11 → **DXMT** (Metal), **D3D12 → vkd3d-proton → winevulkan →
  KosmicKrisp (Mesa Vulkan on Metal 4)**. That last chain is what we replace.
- All translation DLLs are built **ARM64X** with llvm-mingw: an x86-64 game is an ARM64EC
  process, so the DLL's ARM64EC half runs natively; only game code is emulated. Our d3d12.dll
  must be built the same way.
- D3D12 status in Protium: **partial** — one game (IRON NEST) runs; heavy titles untested/slow
  to load (`macos/PARITY.md`). This is a realistic benchmark target for M4 (it runs on both).
- `macos/tests/d3d12_test.c` (offscreen triangle + readback) and `d3d12_window_test.c` are
  ready-made M1 acceptance tests we can reuse (GPL-3.0, Protium's own files).
- `macos/tests/cpu_tax.c` measured transition costs (2026-11-24): FEX toggles hardware TSO
  around every syscall — `QueryPerformanceCounter` 220 ns from x86-64 vs 16 ns native. Protium's
  FEX patch 0002 lets the host exempt calls. ⇒ Every PE→unix transition is costly from an x86
  thread; our design must make **no unix call per D3D12 API call**, only per submit/present.
- **Signing constraint:** x86-64 and 32-bit programs need the loader signed with
  `com.apple.developer.cross-architecture-support` (4K pages, memory below 4 GB, HW TSO). That
  needs a **paid Apple Developer Program** membership + provisioning profile. Ad-hoc signing
  works only for native **aarch64 Windows** programs ("without it ... x86-64 ones crash",
  `bundle-wine.sh`). ⇒ M1/M2 test programs will be built as **aarch64 Windows PE** so they run
  under an ad-hoc Wine with no FEX.
- Build stack: Xcode + Metal toolchain, Homebrew, llvm-mingw 20261020 (ucrt-macos-universal),
  meson, ninja, LLVM 15 (for DXMT). Builds go to `~/projects/proton-macos-build`.

#### DXMT — studied for bridge and shaders (details in `ARCHITECTURE.md`)

- **DXMT already has an experimental D3D12 front end** (`src/d3d12`, ~11k lines, built only with
  `-Denable_d3d12=true`; Protium builds it with `false`). It reports FL 11_1, SM 6.0, binding
  tier 2, heap tier 2. It is on **Metal 3** (no `MTL4` symbol anywhere in the tree).
- **DXMT forbids AI-generated contributions** (`AGENTS.md`, `CONTRIBUTING.md`). So this project
  cannot be developed as patches to send upstream to DXMT; we may study it and report findings.
- License LGPL-2.1+. Reusing DXMT code makes that code LGPL in our tree (fine if we choose a
  compatible license — see open decisions).
- Shader path: own converter **airconv** (DXBC and DXIL → AIR/LLVM bitcode via LLVM 15 →
  metallib written by `metallib_writer.cpp`), no Apple Metal Shader Converter.

### Metal Shader Converter (MSC) — status: **unverified**

- Not installed. Download needs an Apple ID at developer.apple.com/metal/shader-converter.
- Its redistribution license is **not published on the web**; the terms ship in the package.
  A developer-forum thread asking exactly this is unanswered. Must read the license in the
  download before deciding to bundle `libmetalirconverter.dylib`.
- Version / SM coverage / Metal 4 argument-table support also to be checked from its headers
  after download, not assumed.

### Decisions so far

1. **Write our own D3D12 front end with a Metal 4 backend, not a fork of DXMT's d3d12.**
   Reasons: DXMT's d3d12 targets Metal 3, cannot accept our changes upstream, and would diverge.
   We reuse DXMT's **dxgi.dll** (swap chain / present, already shipped by Protium) and treat its
   d3d12 as a design reference. (Pending your confirmation — see ARCHITECTURE.md §7.)
2. M1 test programs are **aarch64 Windows** binaries, to avoid the FEX signing requirement until M3.
3. Command recording in PE (ARM64EC/ARM64) user mode into a flat command stream; **one unix call
   per `ExecuteCommandLists` / `Present`**, where the unix side encodes Metal 4.

### Open questions / to verify

- [ ] MSC license, version, supported shader models, how its root-signature layout maps to a
      Metal 4 argument table (needs download).
- [ ] Whether a hardened-runtime, team-signed loader (Protium's notarized release) will load
      our ad-hoc-signed `*.so` (library validation). Determines whether we can test x86 games
      by dropping DLLs into a Protium release instead of building our own signed Wine.
- [ ] DXC (to compile HLSL test shaders to DXIL) on macOS: official release binaries or build.
- [ ] How DXMT's dxgi expects a D3D12 device/queue for swap chain creation (interface it
      queries) — needed for M1 windowed present.

## 2026-11-28 — Experimental voxel GI in place of UE's SSGI pass (`D3D12MTL_SSGI_VOXEL=1`)

The experimental lighting override (experimental/lighting_override) now runs in Expedition 33 as
a replacement for UE5's screen-space GI pass. It is off by default; the Steam tool option is
`D3D12METAL_SSGI_VOXEL=1`.

**How it works:**
- At compute PSO creation, a `MainCS` with numthreads 4,4,16 whose DXIL disassembly names
  `IndirectDiffuseOutput` and `AmbientOcclusionOutput` is UE's SSGI pass
  (SSRTDiffuseIndirect.usf). Its bindings t0..t4, u0, u1, b0 and b1 are looked up in the root
  signature (`RootSignature::binds`).
- At its dispatch, `Replayer::dispatch_ssgi` runs the kernels of `src/backend/ssgi_voxel.inc`
  instead. They read the pass's own resources through its root arguments.
  - inject: every 2x2 pixels, last frame's colour goes into a toroidal 64^3 grid, one atomic max
    per pixel (stamp | luminance | RGB565, HDR stored as c/(1+max)).
  - resolve, then 6 mip levels.
  - gather: 5 cones of 4 taps each, writing indirect diffuse and AO.
- Defaults: voxel 30 cm, so the grid covers 19 m around the camera. Env overrides:
  `D3D12MTL_SSGI_VOXEL_SIZE`, `D3D12MTL_SSGI_VOXEL_SCALE` (a negative value writes a constant
  red, as a test), `D3D12MTL_SSGI_VOXEL_AO` (0.5), `D3D12MTL_SSGI_VOXEL_AGE` (120 frames).
  `D3D12MTL_SSGI_VOXEL_DEBUG=1` logs counters every 300 dispatches.

**Finding: kernel writes to the game's UAV textures are lost.**
- The SSGI outputs are RGBA16Float and R16Float, private, usage read|write|RT, resident.
- A kernel compiled from MSL source reads them fine through the resource ID in the descriptor
  (the stock pass's results read back correctly).
- But its writes are dropped, even a write, `fence()`, read in the same thread, and even through
  the ID copied into our own memory.
- Writes to our own textures work in the same encoder. A stand-alone Metal 4 test (private
  510x330 RGBA16F, usage 7, untracked, GPU-optimised contents off, view or not) also writes fine.
- The cause is not found. Workaround: gather writes our own textures, and a blit in the compute
  encoder copies them into the pass's UAVs. The textures are found through a weak map from
  resource ID to texture view, filled at `texture_view_create` when the option is on.
- Worth remembering for any future Metal-side replacement of a game pass.

**Results** (greenhouse save, FSR Quality, Low, 4 camera views, watchdog, 0 GPU errors):

| run | view 0 | view 1 | view 2 | view 3 |
|---|---|---|---|---|
| stock SSGI (base1) | 27.0 | 11.0 | 29.8 | 11.1 |
| stock SSGI (vox4: the kernels failed to compile, so the stock pass ran) | 31.4 | 12.2 | 34.8 | 12.3 |
| voxel GI (vox19) | 32.2 | 12.4 | 35.4 | 12.4 |

- Run-to-run noise is about 10 %, so the voxel GI costs about the same as stock SSGI. Stock SSGI
  costs ~2.5 ms; the voxel passes cost ~1-1.5 ms in the unit test.
- The picture is close to stock SSGI. Bounce light is weak: under 1 % of pixels get more than
  0.01, because surfaces are one-voxel shells seen by the camera only.
- Not a visible win yet. Possible next steps: a stronger bounce (scale, more cones), keeping
  off-screen surfaces longer, or using the grid for shadows (bitmask_shadow) where the real
  savings are (virtual shadow maps).

## 2026-11-28 — Fixed: the "slow mode" (3.5-4 fps) was typed buffer views not 16-byte aligned

**Symptom** (since 2026-11-27, about 1 run in 4): Expedition 33 slides to 3.5-4 fps. The slowest
submit is always the GPU skin cache, ~206-217 ms: SkinCacheUpdateBatchCS plus 2 MainCS
(recompute tangents).

**Cause:**
- Recompute tangents loops `for (j < count)`, with the count read from the typed buffer
  `DuplicatedIndicesIndices`.
- Metal texture-buffer views must start 16-byte aligned (`minimumTextureBufferAlignmentForPixelFormat`
  is 16 for every format on the M1 Pro). The backend created unaligned views at the aligned start
  and stored the element offset in the descriptor metadata (`IRDescriptorTableGetBufferMetadata`),
  but MSC never applies it.
- So the shader read shifted data. UE sub-allocates these buffers, so the pair (count, start)
  shifted and the count became a start index: thousands of iterations per thread.
- `tests/m3_formats` with `FORMATS_FIRST=1, 2, 3 or 5` reproduced it: 256 of 256 values wrong.

**Fix** (on by default; `D3D12MTL_TYPED_OFFSET=0` turns it off; needs libdxcompiler.dylib):
- `buffer_view_create`: the view starts aligned, and its width is `16 k + offset` (the smallest
  k that covers the view and stays inside the buffer). The offset is thus stored in the width's
  low 4 bits.
- `dxil_patch.cpp rewrite_typed`: every bufferLoad, bufferStore, atomicBinOp and
  atomicCompareExchange on a TypedBuffer handle adds `getDimensions().width & 15` to its index.
  - Handles come from annotateHandle (SM 6.6) or from createHandle plus `!dx.resources`.
  - Only containers whose PSV0 lists a typed buffer are rewritten (SM 5.x: after conversion).
  - Shader cache key "tbo 4".
- Side effects:
  - Reads up to 15 elements past the view's end return neighbouring data instead of 0.
  - GetDimensions on a typed buffer returns the encoded width.
- Tests: `make test` now runs m3_formats with FIRST=4 and FIRST=3 (unaligned); all pass.
- Game: the config that hit slow mode before (`r.ViewDistanceScale=0.5`, run vdB: 3.5 fps)
  now runs at 31.8 / 12.1 / 35.1 / 12.2 fps, with no submit over 40 ms in the skin cache,
  0 GPU errors and a correct picture.

**Also found:**
- `r.SkinCache.Mode=0` / `RecomputeTangents=0` were workarounds, no longer needed.
- `sg.ResolutionQuality` has no effect (Expedition 33 ignores `sg.*`). The render scale comes
  from `CurrentSelectedUpscaler` / `CurrentSelectedUpscalerQualityMode` in
  GameUserSettings.ini (FFXFSR4TemporalUpscaling, mode 2).
- `CurrentSelectedFrameGenerationMode=1` loads amd_fidelityfx_framegeneration_dx12.dll, but fps
  is unchanged (FG not active). With `r.FidelityFX.FI.Enabled=1` forced, that run hit the slow
  mode (before this fix). Still open.
- The heavy view (looking into the greenhouse, 12 fps) is GPU-bound on the number of draws:
  ~16,600 ExecuteIndirect plus direct draws per frame, against ~5,400 in the light view. The
  base-pass submits take 17.5 + 10.9 + 8.3 + 9.7 ms.

**fsr4-native-macos** (github.com/UzenUPoZiTiV4ik/fsr4-native-macos):
- It runs FSR 4.1.2 INT8 Lite in Metal and replaces the MetalFX temporal scaler that D3DMetal
  (CrossOver/GPTK) uses for DLSS. It also has an "ANR" frame-generation runtime.
- The model weights must be imported from AMD's `amdvkffx64.dll`.
- On M1-M4 it runs a SIMD half path. Measured only on an M5 forced to SIMD: Lite ~5 ms at
  1080p. An M1 Pro is several times slower, so expect well over 10 ms per frame: more than it
  saves.
- It hooks D3DMetal's MetalFX, not D3D12, so it does not apply to d3d12-metal as is.
- Not pursued.

## 2026-11-28 — MetalFX upscaling, ExecuteIndirect CPU cost, per-thread DXC, where the busy view's time goes

**MetalFX in place of FSR 3.1** (`D3D12METAL_METALFX=1`, now on in this Mac's Steam tool config):
- Expedition 33 loads `amd_fidelityfx_upscaler_dx12.dll` from its Binaries folder. The DLL has
  five exports (`ffxCreateContext`, `ffxDestroyContext`, `ffxConfigure`, `ffxQuery`,
  `ffxDispatch`).
- `src/ffx_metalfx/upscaler.cpp` is an x86-64 drop-in built by `x64.mk`. It answers the
  render-size and jitter queries as FSR does (Halton 2/3, phase count 8·ratio²). It records the
  upscale with `SetPrivateData(D3DMTL_METALFX_GUID)` on the game's command list
  (`include/d3d12mtl_metalfx.h`).
- The backend (`metalfx_upscale`):
  - keeps one `MTL4FXTemporalScaler` per format and size, with input-content scaling on;
  - an empty compute encoder waits for all earlier work and updates an `MTLFence`; the scaler's
    `fence` property makes MetalFX's own encoders wait for it;
  - our next encoder's queue barrier orders what follows.
- The Steam tool copies the DLL into the game folder (the original becomes `.orig`, and is put
  back when the option is off).
- Expedition 33, same save: 35.4 / 12.7 / 39.6 / 12.9 fps against FSR's 32 / 12.3 / 35.3 / 12.4.
  Colour format 92, depth 260, motion 65 (RG16Float), output 115. The picture is sharp, with no
  smearing.

**ExecuteIndirect CPU cost** (`build/m5_drawbench`, 20,000 one-pixel draws):

| | before | after |
|---|---|---|
| direct draws | 0.44 µs | 0.44 µs |
| ExecuteIndirect draws | 4.09 µs | 0.47 µs |
| native Metal 4 (direct or indirect) | 0.14 µs | |

- The GPU cost per ExecuteIndirect draw was always ~0.25 µs. The rest was CPU:
  `execute_indirect` searched `hoisted_` linearly for every command, so a pass with n
  ExecuteIndirect calls cost O(n²). It is now a cursor.
- All hoisted pre-passes of a pass also run as one 2D dispatch (`ei_prepare_batch`: row = one
  ExecuteIndirect) instead of one dispatch each.
- Expedition 33: CPU in submits 21.4 → 15.1 ms per frame. The fps is unchanged, because the
  game is GPU-bound.

**DXC per thread:**
- The typed-offset rewrite made every shader with a typed buffer go through DXC, behind one
  mutex. Lies of P's first launch after the cache key changed spent 971 s of CPU on 5,233
  shaders and did not reach the menu within the test.
- `dxc()` now gives each thread its own library, compiler and assembler (`DxcCreateInstance`
  found once). Next run: 9,646 shaders in 614 s of CPU (64 ms each instead of 186 ms), spread
  over all cores.
- The third run took everything from the cache: 26.8 fps at the test spot, 0 GPU errors.

**Where the busy view's time goes** (Expedition 33 looking into the greenhouse, ~77 ms per frame,
GPU-bound):
- Render scale 59 % → 33 % (Ultra Performance): +6 %.
- Cascaded shadows instead of virtual shadow maps: +2 % (+6 % in the light views), but the
  glass-house shadows on the floor are lost. Not enabled.
- Per-draw GPU overhead is small (benchmark above), so the time is real geometry: Nanite fallback
  meshes.
- Nanite (emulated) plus cascaded shadows: 17.5 fps here and 24 in the light views.
- Nanite A/B with and without the typed-offset fix, 2 runs each:
  - with the fix: one run fine, one froze after the first view;
  - without it: one run fine apart from a slow-mode view, one froze.
  - So Nanite freezes or quits about half the time either way. The typed fix is not the cause.
    Some Nanite frames also show garbage triangles in the sky. Still open.

**Also:**
- `D3D12MTL_SKIP==NAME` matches an entry name exactly ("CS" would otherwise skip every "MainCS").
- `tests/m5_drawbench.cpp` is the draw-cost benchmark. It is not part of `make test`.
- README.md is rewritten for publishing, and docs/HUONG-DAN.md is brought up to date.
- Retested after all of this:
  - `make test`, `make -f wine.mk test` and `make -f x64.mk test` all pass;
  - Expedition 33 runs with MetalFX;
  - Lies of P runs (after its shader recompile).

## 2026-11-28 — msync (github.com/marzent/wine-msync) evaluated: not ported

- Protium's Wine is **11.0**, with Proton-style fsync and ntsync's `inproc_sync`. Its
  `dlls/ntdll/unix/fsync.c` (1,560 lines) has a macOS back end:
  - single waits sleep on the object's own address with `os_sync_wait_on_address` /
    `__ulock_wait2` (shared);
  - multi-object waits sleep on a per-process "channel" word;
  - wineserver takes no part in waits.
  - It is on by default (`WINEFSYNC=1`; "fsync: up and running" in the game log).
- msync's patches target Wine 9.15-staging, Wine devel of that time, and CrossOver 22/23. They
  are about 5,000 lines over 54 files, built on esync (server objects, protocol, ntdll), and
  Wine 11 does not have that esync base.
- msync's fast path for single waits is the same `__ulock_wait2`. For multi-object waits it
  registers Mach semaphores with wineserver through Mach messages: 2-3 system calls and a
  server hop, where Protium's fsync stays in user space.
- Its README measures against esync (pipe file descriptors), not against an fsync like this one.
- Porting it would mean replacing a working fsync with a big rewrite of the server's
  synchronisation, with the risk of deadlocks, for no expected gain. Not done.
- What decides whether synchronisation matters at all: fsync off (`-dxm-no-fsync`) against on,
  queued as a measurement, plus `-dxm-fsync-stats` for how often threads sleep.

## 2026-11-28 — MoltenVK's techniques against this layer (Vulkan → Metal lessons for D3D12 → Metal 4)

| MoltenVK | Here | Verdict |
|---|---|---|
| `MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION` (`MTLDevice.shouldMaximizeConcurrentCompilation`) | now set at device creation (`D3D12MTL_MAX_COMPILE=0` turns it off) | On this M1 Pro, `maximumConcurrentCompilationTaskCount` is 10 with or without it. Harmless; may help on other Macs. |
| Descriptor sets → Metal argument buffers (`MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS`) | MSC's descriptor tables in shared `MTLBuffer`s, Metal 4 argument tables, residency sets | Already the same model (tier-2 argument buffers, bindless). |
| Render-pass load/store ops → Metal load/store actions (TBDR bandwidth) | Clears become load actions (deferred clears). `DiscardResource` was a no-op. `BeginRenderPass` honours CLEAR but not DISCARD. Every pass stores. | D3D12 games give fewer hints than Vulkan render passes. Counters added (`hint: DiscardResource / BeginRenderPass / … called N times`) to see whether Expedition 33 gives any before implementing DontCare loads and stores. UE5's D3D12 RHI is expected to use neither (no render-pass API, and the transient allocator, which would discard, is off). |
| `MVK_CONFIG_PREFILL_METAL_COMMAND_BUFFERS`: encode Metal commands while the app records, on the app's threads | The command stream is replayed into Metal at `ExecuteCommandLists`, on the submit thread (13-15 ms per frame in Expedition 33) | **Biggest CPU lever left.** Metal 4 command buffers can be encoded on any thread and committed later. Needed: replay at `Close()` into a per-list `MTL4CommandBuffer`, with a per-list argument table and upload allocator, and with queue barriers as now. The game is GPU-bound in the measured scenes, so no fps now; it matters in CPU-bound scenes and with frame generation. Not started. |
| `MVK_CONFIG_USE_MTLHEAP`: Vulkan memory aliasing on `MTLHeap` (placement heaps) | Placed resources get memory of their own, so UE needs `-rdgtransientallocator=0` | **Memory lever.** Placement heaps (`MTLHeapTypePlacement`) would let placed resources alias. Then UE's transient allocator could stay on: less Metal memory, and fewer textures created and zeroed per frame. Not started. |
| Fast math (`MVK_CONFIG_FAST_MATH_ENABLED`) | Metal libraries come from MSC as metallib. Fast math is a front-end flag (`MTLCompileOptions.mathMode`) for MSL source, and MSC has no such option. | Not applicable. |
| Indirect draws: compute pre-pass into Metal indirect layouts | Same design. Now one batched dispatch per render pass, with a cursor instead of a search (0.47 µs per ExecuteIndirect, CPU). | Done. |
| Swapchain: `maximumDrawableCount`, `displaySyncEnabled` | present.mm | Unchanged. |

## 2026-11-28 — Lies of P 16-bit min precision; skin cache off by default; MetalFX frame generation works

- **`D3D12MTL_DXBC_MINPREC=1`** (DXBC `min16float` at 16 bits), Lies of P, alternating runs:
  - 16-bit: 27.2 and 22.8 fps; 32-bit: 21.9 and 22.6 fps.
  - The picture is identical, but there is no gain. An earlier "35 fps" 16-bit run never left the
    title screen. Stays off.
- These runs used our MetalFX DLL in place of Lies of P's FSR 3 and gave 22-29 fps, against 27-31
  in earlier runs. To check with an A/B (`-dxm-no-metalfx`); the Mac had been under test load for
  hours.
- **Skin cache slow mode:**
  - `SkinCacheUpdateBatchCS` loops `InputWeightLookupStream[v] & 255` times (normally 4-8 bone
    influences). Garbage there gives up to 255 iterations per vertex, which is the 210 ms frames.
  - Metal 4 buffer copies with odd offsets and sizes are exact (standalone test), so the copy path
    is not it.
  - The Steam tool now sets `r.SkinCache.Mode=0` for UE5 (`-dxm-skincache` keeps the skin cache).
    An earlier run with Mode=0: 32.0 / 12.3 / 35.2 / 12.0 fps, normal picture.
- **MetalFX frame generation:**
  - Lies of P: 45-49 fps shown, 23-25 rendered; 0 GPU errors; the generated frames look right
    (`docs/img/cmp_framegen.jpg`).
  - Expedition 33 creates no frame-generation context, with AMD's DLL or ours. It did not with
    `CurrentSelectedFrameGenerationMode=1`, borderless mode, or `r.FidelityFX.FI.Enabled=1` either.
- **Hint counters:** Expedition 33 never calls `DiscardResource`, and has no render passes with
  discard ending accesses.
- **FEX multiblock + `FEX_SMCCHECKS=0`:** 35.2 / 12.9 / 39.6 / 13.0 fps, unchanged (GPU-bound).
- **Live sample in gameplay:** GPU 100 % busy; the game uses about 3.4 of 10 CPU cores.

**Lies of P, MetalFX against its own FSR 3** (Quality, no frame generation, alternating runs on a
warm Mac):
- MetalFX: 22.6 and 22.9 fps. FSR 3: 21.1 and 21.0 fps. So MetalFX is about 8 % faster.
- The lower level than earlier (27-31) affects both, so it comes from the Mac's state.
- MetalFX stays the default for every game (the user's decision).

## 2026-11-28 (evening): user bug list: black scene, Cyberpunk, Wine leftovers, HDR

- **Lies of P black scene under the UI** after switching apps or modes:
  - the MetalFX scaler was sized from the upscale command's output size (1728x1120) rather than
    the output texture (1728x1117). After a window change the scaler wrote nothing.
  - Sizes now come from the textures; at most 4 scalers are kept.
  - Expedition 33 showed the same 1120 size.
- **Exit crash** `mutex lock failed: Invalid argument`: static mutexes were destroyed at exit while
  game threads still presented. Every shared mutex and container in the back end is now allocated
  once and never destroyed.
- **Cyberpunk 2077** (REDengine, not UE) hit a 120 s engine watchdog in `AsyncMaterialCompiler`
  with no PSO created. Fixes, all generic:
  - `WriteBufferImmediate`: a one-thread kernel writes the values to GPU addresses in order.
  - `ID3D12PipelineLibrary1`: pipelines stored by name for the run. The serialized form is an
    8-byte header (Metal caches pipelines itself); foreign blobs return
    `D3D12_ERROR_DRIVER_VERSION_MISMATCH`.
  - MSAA 8x (Apple7 has 1/2/4) becomes 4x for textures and pipelines alike.
  - Dual-source blending with several render targets made Metal abort the process. Source1
    factors become Source0 when more than one attachment is bound, and on attachments > 0 always.
  - `ClearRenderTargetView` with rects (6,770 per run): a draw per rect with a scissor (float,
    uint and sint pipelines). A pending deferred clear is flushed first; before this fix it could
    land after the rect clear.
  - Result: it reaches the CD PROJEKT RED user agreement (~117 fps in menus), 5 minutes without
    errors. The agreement is the user's to accept.
- **Wine leftovers:** the Steam tool no longer `exec`s the launcher. It waits for it, then runs
  `wineserver -k` for the game's prefix, on exit and on Steam's Stop (TERM/INT/HUP trap).
- **GPU tools services** are macOS's, started by the Metal HUD and Xcode, not by the layer.
- **CoreAudio:** Protium's Wine already uses `winecoreaudio.drv` (CoreAudio); nothing to add.
- **HDR:**
  - `IDXGIOutput6::GetDesc1` reports HDR10 (P3 primaries, 1600 nits peak, 1000 full frame) when
    the main screen has EDR headroom. It is read through `NSScreen` via the runtime, because
    AppKit is only loaded inside Wine.
  - Swap chains take HDR10 (10-bit or FP16) and scRGB (FP16). `SetColorSpace1` sets the
    CAMetalLayer colour space (ITU-R 2100 PQ or extended linear sRGB) and turns EDR on.
  - `D3D12MTL_HDR=0` / `-dxm-no-hdr` turns it off. Tested in `m1c_window` under Wine.
- **Expedition 33 frame generation greyed out:**
  - The game never queries frame generation (our DLL now logs to `<game log>.ffx`).
  - Its settings name FG per vendor (`Setting_FrameGeneration_AMD/NVIDIA/INTEL`). With
    `D3D12MTL_VENDOR_ID=0x1002` (`-dxm-vendor-amd`) it creates the FG swap chain through our DLL.
  - FFX swap-chain contexts now hold a reference to the swap chain, as AMD's do. Without it,
    `ResizeBuffers` reached a dying swap chain.
  - After that the main thread hangs after loading (the UE hang detector fires). Still open; the
    flag stays experimental.
- **Testing note:** `tools/run_game.sh` must get `D3D12MTL_ATOMIC64=1 D3D12MTL_ATOMIC64_EMU=1`
  for UE5, as the Steam tool sets them. Without them Expedition 33 rejects D3D12, falls back to
  DXMT's D3D11 and stops at a dialog.


## 2026-11-29: MetalFX behind the DLSS setting (NGX core)

The user asked for the OptiScaler-style route: let games that ship DLSS turn it on, and do the
upscale with MetalFX.

- **What the games ship:** Lies of P (UE 4.27 DLSS plugin, NGX direct), Expedition 33 (UE 5.4 DLSS
  plugin plus Streamline for DLSS-G), Cyberpunk (Streamline). All three have `nvngx_dlss.dll`.
- **How the DLSS SDK finds the driver side** (from the game's own `nvsdk_ngx.log`,
  `-NGXLogFileEnable`): `_nvngx.dll`, then `nvngx.dll` next to the exe; then a DXGI
  QueryAdapterInfo path; then `HKLM\SOFTWARE\NVIDIA Corporation\Global\NGXCore\FullPath` +
  `_nvngx.dll` / `nvngx.dll`. Every candidate goes through a signature check.
- **The signature check** resolves its functions with `GetProcAddress` (not imports):
  `CryptQueryObject`, `CryptMsgGetParam`, `CertFindCertificateInStore`, `CertGetNameStringA`,
  `CertGetCertificateChain`, `WinVerifyTrust` and more. Our unsigned DLL first failed with
  `CRYPT_E_NO_MATCH` (0x80092009) from `CryptQueryObject`, then with "error 0" until
  `WinVerifyTrust` also ran on a real signed file.
  - Patching at `D3D12CreateDevice` was too late: the loader had already resolved its pointers.
    dxgi.dll (imported by the exe) now patches the exe's `GetProcAddress` and `CryptQueryObject`
    imports in its `DllMain`, and all game modules (not `\windows\`) at every factory creation.
  - For our file only (named `nvngx.dll`/`_nvngx.dll` and containing the `ngx-metalfx: ` marker):
    `CryptQueryObject` reads the game's own NVIDIA-signed `nvngx_dlss.dll`
    (`D3D12MTL_NGX_SIGNED_FILE`), and `WinVerifyTrust` verifies that file and returns success.
    Wine verified NVIDIA's signature itself (verdict 0). Other files go to the real functions
    (`m4_ngx`: another unsigned file still gets 0x800B0100).
- **The NGX core** (`src/ngx_metalfx/nvngx.cpp`, written from the public SDK headers' names and
  values, no NVIDIA or OptiScaler code):
  - Exports: `NVSDK_NGX_D3D12_{Init,Init_Ext,Init_ProjectID,Shutdown,Shutdown1,GetParameters,
    AllocateParameters,GetCapabilityParameters,DestroyParameters,GetScratchBufferSize,
    GetFeatureRequirements,CreateFeature,ReleaseFeature,EvaluateFeature,EvaluateFeature_C}`,
    `NVSDK_NGX_UpdateFeature`, the 16 `NVSDK_NGX_Parameter_{Set,Get}*` accessors.
  - `NVSDK_NGX_Parameter` is called through its vtable by the game (MSVC layout). MSVC reverses
    each overload group: slots 0–7 `Set(void*, D3D12, D3D11, int, uint, double, float, ull)`,
    8–15 the same `Get`s, 16 `Reset`. Confirmed by tracing Lies of P (`NGX_METALFX_TRACE=1`):
    `SetUI(Width, 1000)`, `SetI(PerfQualityValue, 3)` arrive in the right slots.
  - UE 4.27's plugin asks availability with the old two-byte names (`"#\x01"` =
    `SuperSampling.Available`); a table maps them to the long names.
  - Optimal settings: 0.5 / 0.58 / 0.667 / 0.333 / 0.77 / 1.0 (Performance, Balanced, Quality,
    Ultra Performance, Ultra Quality, DLAA). `D3D12MTL_DLSS_SCALE` overrides.
  - Feature requirements: DLSS supported; frame generation (11) and ray reconstruction not.
- **Motion vectors:** both UE plugins create DLSS with flags 0x49 (HDR, inverted depth, auto
  exposure; no `MVLowRes`): the plugin dilates the motion vectors to output size (1728×1117 for a
  1156×748 colour). Read as render-size vectors the picture smeared while turning. MetalFX on
  macOS 27 has `outputResolutionMotionVectorsEnabled` (and `jitteredMotionVectorsEnabled`): new
  ABI flags `D3DMTL_MFX_DISPLAY_RES_MV` / `D3DMTL_MFX_JITTERED_MV` select them; the FFX DLL maps
  `ENABLE_DISPLAY_RES_MV` / `ENABLE_MV_JITTER_CANCELLATION` too. `r.NGX.DLSS.DilateMotionVectors=0`
  in Engine.ini changed nothing in Lies of P.
- **Lies of P** (`-dxm-dlss`, DLSS Quality): title 31.6 → 37 fps (it rendered native before, as
  `DLSSMode` was reset to Off when DLSS was unavailable); in game ~27 fps (26.0, 27.6, 26.8 in three
  runs), 1153×746 → 1728×1117. Camera turns stay sharp with output-size vectors. One shot of three
  runs, taken as the mouse turn started, showed blocky ghosting; not seen again.
- **Expedition 33:** with vendor 0x10DE, `CurrentSelectedUpscaler=DLSS` is kept and DLSS
  evaluates through MetalFX in menus (75 fps at the menu). The game keys its settings on a
  hardware profile that includes the vendor: it re-ran its benchmark and chose Epic + 1280×800
  exclusive full screen. With Low restored, "Load game?" → Confirm did nothing (renderer alive,
  Escape ignored too) — the same with FSR under the NVIDIA vendor, so not DLSS. An Apple-vendor
  control run quit during startup (the known Nanite loading problem), so the comparison is open.
  The earlier "hang after loading" with `-dxm-vendor-amd` may be the same thing.
- **A bug the new test found:** the MetalFX upscale and the FG prepare ended their empty compute
  encoder with `updateFence:afterEncoderStages:MTLStageAll`; Metal's debug layer aborts on that
  (only `Dispatch | Blit` are valid there). Games run without the debug layer, so it never showed.
- **Steam tool:** `-dxm-dlss` / `D3D12METAL_DLSS=1` (off by default): copies `nvngx.dll` next to
  the game exe (UE: `Binaries/Win64`), finds the game's `nvngx_dlss.dll` for the signer, sets
  `D3D12MTL_VENDOR_ID=0x10DE`. Without the flag our file is removed again (only if it is ours).
- **Test:** `tests/m4_ngx.cpp` (x86-64 suite): the signature filter, capability parameters through
  the C accessors, the MSVC vtable slot and the short name, the optimal-settings callback (1728×1117
  Quality → 1152×745), and 4 evaluates of a flat colour 64×64 → 128×128 with output-size motion
  vectors (MetalFX returns 0.250 0.500 0.750).
- **Not done:** DLSS frame generation (Streamline's `sl.dlss_g` is loaded and dropped, since we say
  FG is unsupported), ray reconstruction, Cyberpunk (Streamline also needs NVAPI).

## 2026-11-29: the "stuck Load game?" was the test script; FG swap-chain command list

- **Expedition 33 under a spoofed vendor loads saves.** The "Load game?" dialog needs one Enter more
  than the old key script sent (it opens on the second press, Confirm is preselected). With Low
  settings re-keyed to the vendor's hardware profile (`UserConfigHardwareProfile=UnknownARMCPU6569930`
  + vendor ID in decimal: 4203 Apple, 4318 NVIDIA, 4098 AMD), the game loads into gameplay with:
  - vendor NVIDIA + FSR setting: greenhouse 12.4 fps, no GPU error;
  - vendor NVIDIA + **DLSS → MetalFX** (`nvngx.dll`): 988×616 → 1280×800, greenhouse 11.0 fps,
    correct picture, no GPU error;
  - vendor AMD + frame generation on: gameplay reached, no hang (11.7 fps rendered).
- One DLSS start (of two) hit a GPU timeout on submit 40-41, right after the first MetalFX scaler
  was made (a 4.2 s submit of eye adaptation and velocity passes). The rerun was clean; it looks
  like the intermittent start-up stall seen before, not DLSS. Watch for it.
- Test script: scratchpad `e33nv.sh` (`VENDOR`, `DLSS`, `UPSCALER`, `FG`, `PLAY`), with a watchdog
  that also stops Wine; `keysend.exe list` prints every top-level window (to look for hidden
  dialogs: there were none).
- **Why E33 frame generation never generated:** with FG on, Unreal's FFX plugin asks the FG swap
  chain for its interpolation command list (`QueryDescFrameGenerationSwapChainInterpolationCommandListDX12`)
  every frame and does nothing more when that fails: no prepare, no FG dispatch. Our DLL now hands
  out a real command list on the game queue (3 allocators, a fence) and runs it at the FG
  dispatch that names it, or at the next query.

## 2026-11-29: Nanite quits: a Steam-tool cvar, not the layer (bisecting)

Runs: same save, Apple vendor, Nanite emulated, load + 2 min of camera turns (`keysend mouse`).
- With the Steam tool's Engine.ini (Nanite pool 256 MB): 1 of 3 quit.
- Same ini, game-default Nanite pool: 2 of 2 quit. So the 256 MB pool is not the cause.
- **No Engine.ini at all** (Nanite still on, the game's own defaults): 0 quits in 6 runs (2 of them
  with camera turns, 4 earlier ones without).
- The crash site, disassembled (`SandFall-Win64-Shipping.exe`):
  - `+0x3B81420` walks the pending page requests (12-byte entries at `this+0x4B0`).
  - It looks each resource up by `RuntimeResourceID & 0x1FFFF` and an exact ID check.
  - It passes the resource's page base (`+0xC`) to `+0x3B7F2D0`. That function walks the
    page's dependencies and calls `+0x3B80770` with `index = dependency + base`.
  - That function reads `table[index]` (8-byte entries at `this+0x3F0`). It faults when the
    base is invalid, for example a resource that is registered but whose root pages are not
    installed yet.
- **Counting correctly matters.** Some crashes leave the process alive: the game's crash handler
  (`RtlQueryProcessDebugInformation` in the log) hangs, which looks like a freeze. A run counts as a
  crash when it quits, runs the crash handler, or overflows its stack. Results so far (2 min of
  camera turns each):

  | configuration | crashed |
  |---|---|
  | Steam tool Engine.ini (pool 256 or default), or its GI/shadow/pool half | 7 of 9 |
  | no Engine.ini | 0 of 3 |
  | Steam tool Engine.ini + `D3D12MTL_NANITE_CHECK=1` | 0 of 4 |

- **`D3D12MTL_CRASH_INFO=1`** (new, dxgi.dll) caught the crash:
  - an access violation at `+0x3B8078E`, on the streaming thread;
  - the dependency index read from the page's dependency list was `0x7C369C80`. That is a heap
    pointer: the memory at it begins with a vtable (`0x146E6CF98`). So the list being read was
    already freed and reused;
  - the `FResources` behind it (`rsi`) was mostly zeros.
- **The bad request, caught** (`D3D12MTL_NANITE_CHECK=1 D3D12MTL_NANITE_MGR=1494d3968`: the
  streaming manager's address from the crash registers; the exe has no ASLR). Each request is checked
  against the game's resource table, read with `vm_read_overwrite`. In 2 of 8 runs exactly one
  request in a readback was out of range, and both runs crashed right after:
  - `{id 0x2f, page 120, 6 pages}` for a resource of 16 pages;
  - `{id 0xf0, page 45, 6 pages}` for a resource of 2 pages. Its neighbour is a valid
    `{0xf0, page 1}`, and no other request in the buffer has the same page field, so this is not
    two lanes sharing a slot.
- How Unreal makes IDs (disassembly at `+0x3B7ED21`): `RuntimeResourceID = generation8 << 17 | slot`.
  The 8-bit generation is bumped on every allocation of the slot. Both bad requests have
  generation 0, so the resource is new and its ID is not a recycled one.
- So the GPU computed page ranges for a freshly added resource from hierarchy data that is not
  its own. That points to the range's previous owner, or to an upload that had not landed yet.
- `tests/m4_waveappend`: Unreal's wave-aggregated append (`WaveInterlockedAddScalar_`) in
  divergent loops gives every record its own slot here (8 frames × ~600k records), so the
  translation of the wave ops is not the cause.
- **The fix (on by default for this build of the game):** d3d12.so filters Nanite's request
  readbacks before the game may read them. Requests whose page range is outside their resource
  get the ID `~0`, which Unreal itself skips.
  - It turns on only when the game's code matches: 22 bytes at `0x143B7FE08` (the start of the
    request processing). The manager is then at `0x1494D3968`. Any other build leaves it off.
  - Ordering: each copy into a CPU-visible buffer is noted. While such a copy is unfiltered, the
    queue's fence signals go through a private event: the queue signals it after all earlier work,
    and a listener (QoS user-interactive) filters the finished readbacks, then sets the game's
    fence from the CPU. Later signals follow the same path until it drains, so none overtakes it.
  - Cost: the first version read the game's table with ~4 `vm_read` calls per request
    (~9000 requests a frame), which took the busy view from 13.9 to 10.4 fps. One read of the
    table per scan plus a per-resource cache brought it back (14.0 fps).
  - `D3D12MTL_NANITE_FIX=0` turns it off. `D3D12MTL_NANITE_MGR=<hex>` names a manager by hand for
    another build.

## 2026-11-29: DLSS -> MetalFX is the default for Unreal games that ship DLSS (user's decision)

- Steam tool:
  - `D3D12METAL_DLSS` now defaults to on when the game is an Unreal game (`ue_exe` found) and
    ships `nvngx_dlss.dll`, unless `-dxm-vendor-amd` is given.
  - When DLSS -> MetalFX is active, the FSR DLL swap is not used: the game's own FFX DLLs come
    back from `.orig`.
  - The saved hardware profile is renamed to the reported vendor, so the game keeps its settings.
  - A saved `CurrentSelectedUpscaler=FFX…` (Expedition 33) becomes `DLSS`, so MetalFX stays the
    upscaler.
- Kept on purpose:
  - the FSR path for games without DLSS;
  - `-dxm-vendor-amd`, because Expedition 33's frame generation runs through FFX (MetalFX
    interpolation) and the game offers it only to AMD/NVIDIA/Intel, and NVIDIA's own frame
    generation (DLSS-G through Streamline) is not provided.
- Other engines (Cyberpunk: REDengine, Streamline + NVAPI) are not switched by default: `-dxm-dlss`
  forces it.
- Faster Nanite verification: one save load, then 15 min of camera turns in one session, instead
  of many 7-minute runs that each spent ~3 min starting. The filter logs every request it drops.
  Before the filter, nearly every such request crashed the game, so the dropped count is direct
  evidence.

## 2026-11-29: roadmap check (barriers, store actions, encoders), measured before building

Expedition 33, busy greenhouse, DLSS → MetalFX, `D3D12MTL_PROFILE=1` (new counters), per 2 s
(about 24 frames):
- **Encoders:** 4739 (about 197 a frame, 70 of them render passes). GPU busy 87 %.
- **What began each encoder:**

  | reason | count |
  |---|---|
  | first of a command list | 1198 |
  | after an application barrier | 1858 |
  | no application barrier: render → render | 240 |
  | no application barrier: render → compute | 313 |
  | no application barrier: compute → render | 830 (mostly our hoisted ExecuteIndirect pre-passes) |
  | no application barrier: compute → compute | 277 |

- **Store actions:**
  - 2499 attachments stored.
  - 0 of them cleared later in the same list with no work in between.
  - 23 cleared with work in between. That work could have read them through descriptors, which
    the command stream does not show.
  - Unreal sends no `DiscardResource`. **A store → DontCare look-ahead has nothing safe to
    remove: not built.**
- **Microbenchmark** (`tests/bench/encoder_bench.mm`), 200 small compute dispatches:

  | | per dispatch |
  |---|---|
  | separate encoders, no barrier | 27–41 µs |
  | separate encoders, full queue barrier | 33–54 µs |
  | separate encoders, dispatch→dispatch queue barrier | 36–54 µs |
  | **one encoder, in-encoder barriers** | **7–31 µs** |

  - A queue barrier adds only 6–16 µs.
  - The encoder itself is the cost: on M1 each encoder start costs about 20–25 µs more than a
    dispatch inside one encoder.
  - So **narrow barriers (roadmap task 1) can win at most ~70 × 10 µs ≈ 0.7 ms of an 82 ms frame**,
    with the GPU-hang risk seen before. Not built.
  - The lever is fewer compute encoders. For example, continue a compute encoder across command
    lists of one submit (about 50 lists a frame start one), with an in-encoder barrier for the
    list boundary.
- **Bug found while measuring:** the Nanite request filter decided once, at the first queue signal,
  whether the game is known. In one run that check failed and the filter stayed off for the whole
  session (the game crashed in the old way). It now checks again every 0.5 s, for up to 5 minutes,
  until the game matches.
- **Continuing a compute encoder across command lists (on by default, `D3D12MTL_LIST_MERGE=0` turns it off).**
  - One Replayer now serves a whole submit. A compute encoder open at the end of a list stays
    open for the next list. The list boundary becomes an in-encoder barrier
    (Dispatch|Blit → Dispatch|Blit): everything before that encoder was already ordered by the
    queue barrier the encoder began with.
  - `tests/m4_listmerge`: 8 lists in one ExecuteCommandLists, each reading the other buffer in
    reverse. With the in-encoder barrier removed, 10 of 10 runs are wrong (~200k of 1M elements),
    so the test does catch a missing order. With it, 0 of 10.
  - Expedition 33, busy view, 2-minute sessions: about 470 lists per 2 s continue an encoder (~20 a
    frame). GPU time per frame was 66.8 and 69.4 ms with it, 71.0 ms without; 12.74 and 12.38 fps
    with it, 12.12 without. That is a 2–6 % gain, the size the microbenchmark predicts.
- **Exact 64-bit max emulation (roadmap task 5):** `D3D12MTL_A64_EXACT=1` makes the high-word
  winner exchange its ids in, read the depth again, and compare-exchange the old ids back if a
  nearer surface won meanwhile.
  - `tests/m4_atomic64` now counts ids that came from a farther surface. Those fell from 267 to
    193 of 2560 pixels at 32 writers per pixel. Lost ties (harmless) rose, and chains of three
    winners still go wrong.
  - Exact results need a lock or a loop, which risks a GPU hang. Kept as an option, off by default.
- **Placed resources in MTLHeaps (roadmap task 3), `D3D12MTL_HEAP_ALIAS=1`:**
  - An ID3D12Heap becomes an `MTLHeapTypePlacement` heap (untracked, resident as a whole).
  - Buffers and textures go to their D3D12 offsets.
  - `GetResourceAllocationInfo` reports Metal's size and alignment for textures
    (`heapTextureSizeAndAlignWithDescriptor`, through the new `D3DMTL_CALL_TEXTURE_SIZE`).
  - Placed textures are not zeroed, because a zeroing clear would wipe aliases.
  - `tests/m4_heapalias`: buffers and textures at the same offset share memory, and a neighbour
    placed at the reported offset does not overlap.
  - Expedition 33 with aliasing and the transient allocator off: loads and plays (12 fps).
  - **With the transient allocator on** (`-dxm-transient`, no `-rdgtransientallocator=0`):
    - Unreal calls DiscardResource 10,000+ times, so discard hints (task 2) would matter then.
    - The game crashes while loading: Unreal's transient allocation (`+0x29F6C00` → `+0x20A74A0`,
      64 KB alignment) returns null, and `+0x2B56EE6` reads it.
    - Not solved. The Steam tool flag stays experimental and is off by default.
- **The Nanite filter could miss the game:** Wine maps the executable at its preferred
  0x140000000 only when that range is free. In some runs it was elsewhere, the absolute addresses
  missed, and the game crashed in the old way. The device now reports `GetModuleHandle(nullptr)`
  (`d3dmtl_device_create.exe_base`), and the profile holds RVAs.

## 2026-11-29: pipelines compiled in the background (roadmap module 2); review of the other proposals

**Async PSO creation (on by default, mode 1).**
- `Create*PipelineState` copies the shader bytecode and input layout (the game may free them
  when the call returns) and runs MSC + the Metal pipeline compile on a pool of worker threads
  (QoS user-initiated; half the cores, 2–6, `D3D12MTL_PSO_THREADS`).
- The call waits up to 8 ms (`D3D12MTL_PSO_GRACE_MS`). A pipeline ready by then is returned as is,
  which covers a warm shader cache. Otherwise the game gets a proxy.
- In replay, a proxy is resolved at SetPipelineState: the command list waits for it. Results are
  the same as with synchronous creation; only the compile overlaps the game's own work.
- **Mode 2** (`D3D12MTL_ASYNC_PSO=2`) instead skips draws of a still-compiling graphics pipeline
  that writes no UAV. It is not the default: one-off draws (Unreal drew its colour-grading LUT
  once; a skipped draw there stays black) would be lost.
- `D3D12MTL_SYNC_PSO=1` (or `D3D12MTL_ASYNC_PSO=0`) is the old synchronous path. The trace/skip
  debug options force it too.
- A proxy released while it compiles waits for its job in `pso_destroy`. The frontend releases the
  root signature only after that.
- Tests:
  - `tests/m4_asyncpso`: 8 pipelines used right after creation give exact results; pipelines
    released while compiling do not crash.
  - The whole native suite also passes with `D3D12MTL_PSO_GRACE_MS=0`, so every pipeline goes
    through the background path.
- Expedition 33, **cold shader cache** (fresh `D3D12MTL_CACHE_DIR`), launch to title:

  | | synchronous | background |
  |---|---|---|
  | longest frame | 13.6 s | 11.7 s |
  | MSC CPU time | 145 s | 107 s |
  | not ready in 8 ms | — | 3171 of 3736 |
  | command lists that waited | — | 23 (3.3 s) |

  Unreal itself waits for its PSO precache on the loading screens, so the gain is modest.
- **Warm cache**, gameplay: 10 of 4668 not ready in 8 ms, 0 waits, 12.3 fps (as before), correct
  picture.

**Review of the other proposals against the code and measurements:**
- *Memoryless render targets (module 1).*
  - A memoryless texture must be created memoryless, and lives only inside one render pass (load
    and store DontCare/Clear).
  - D3D12 resources are created before their use is known, and Unreal does not use D3D12 render
    passes. The look-ahead found 0 stored attachments that could be dropped safely.
  - Only feasible together with the transient allocator and its DiscardResource calls, which
    still crash (see above). Not built.
- *ExecuteIndirect empty-draw compaction.*
  - Unreal's ExecuteIndirect has one command per call (40,536 calls = 40,536 commands per 2 s).
  - The CPU encodes `max_count` indirect draws anyway. Dropping empty ones would need indirect
    command buffers encoded on the GPU. Nothing to gain here.
- *Residency.* One `MTLResidencySet` per device is attached to every queue already; nothing is made
  resident per encoder.
- *MetalFX output straight into the drawable.*
  - The upscale output is a game texture: the game draws its UI over it and copies it to the back
    buffer itself.
  - Our present copy (back buffer → drawable) is ~15 MB a frame, about 0.1 ms on an M1 Pro.
  - The motion vectors are the game's own RG16Float.
- *UPLOAD → DEFAULT copies as aliases.* This changes D3D12 semantics: the copy reads the upload
  memory when the GPU runs it, and the game may refill its ring after that. The copies are small.
  Not built.
- *FP16 promotion in pixel shaders.* Lies of P with DXBC min16 precision at 16 bits (2026-11-28):
  no gain (22.8 vs 22.6 fps). A forced FP16 rewrite would also change HDR lighting and depth
  reconstruction. Not built.
- *Dropping mip 0 of 4K textures in the layer.* This breaks subresource numbering for copies, views
  and UAVs. Unreal's texture streaming pool (`r.Streaming.PoolSize`, already 1500 MB on 16 GB Macs)
  is the right lever.
- *Buffer sub-allocation.* Unreal's D3D12 RHI already pools its buffers (few creations during play).

## 2026-11-29: H.264 cutscenes already decode; VideoToolbox plugin built and not needed (roadmap module 4)

- **The premise was wrong.** The old note "Protium's FFmpeg has no H.264 decoder" (2026-11-26) is
  not true for the current runtime:
  - Wine 11 plays Media Foundation video through **winedmo**, which links the runtime's
    `libavcodec.58`. That library has the H.264 decoder: `avdec_h264` decodes Expedition 33's
    `LoadingScreen_Loop_Petals.mp4` (H.264 1920×1080) at 300 frames in 0.08 s.
  - winedmo only substitutes a placeholder video when `avcodec_find_decoder` fails. In 452 saved
    game logs it only ever logged the `h264-used` tag, never `placeholder-video-used` or
    `Failed to find decoder`. The `STEAM_COMPAT_TRANSCODED_MEDIA_PATH not set` error is about that
    tag file only.
  - The magenta frames were uninitialised render targets, fixed by `zero_new_textures`. The
    "known problem" line in the README and the guide is removed.
- **VideoToolbox through GStreamer, built anyway:**
  - gstreamer, gst-plugins-base and gst-plugins-bad 1.22.5, the runtime's version, from the
    tarballs on gstreamer.freedesktop.org.
  - Built with meson in a venv, Homebrew glib 2.90 (= the runtime's), bison and flex.
  - `-Dapplemedia=enabled`, with CFLAGS adding `lib/gstreamer-1.0/include` and LDFLAGS adding
    `-lgstgl-1.0`.
  - Install names rewritten to `@loader_path/../lib*.dylib` of the runtime.
  - `vtdec` decodes the same file (300 frames in 0.19 s) when loaded in-process
    (`GST_REGISTRY_FORK=no`).
  - Not shipped:
    - games use winedmo, not GStreamer;
    - the runtime's `gst-plugin-scanner` is signed with another Team ID and refuses an ad-hoc
      signed plugin;
    - CPU decoding of a 1080p cutscene is cheap here.
  - Sources and build: `~/projects/gst-src`.

## 2026-11-29: UAV counters (append/consume) implemented; large bindless tables verified (roadmap module 3)

- **UAV counters.**
  - Until now `CreateUnorderedAccessView` ignored `pCounterResource` and logged "not implemented".
  - Metal Shader Converter reads a UAV's counter as element `textureViewOffsetInElements` of an
    R32Uint texture buffer bound as the descriptor's texture view
    (`IRRuntimeCreateAppendBufferView` in `metal_irconverter_runtime.h`).
  - D3D12 keeps the counter in another buffer at `CounterOffsetInBytes` (4096-aligned). The UAV
    descriptor now gets a one-element R32Uint view of that buffer (`Resource::typed_view`): its
    resource id as the texture view, its element offset in the metadata, typed bit clear.
  - `tests/m4_uavcounter`: 65,536 threads, AppendStructuredBuffer and IncrementCounter on two
    UAVs whose counters share one buffer (offsets 0 and 4096). Counters 21846 and 13108 as
    expected, every record present once, over 3 runs with the counters reset by a copy.
    Passes under the Metal debug layer.
- **Large and unbounded descriptor tables need no change.**
  - Heaps are shared buffers sized by `NumDescriptors`, and MSC takes unbounded ranges.
  - `tests/m4_bindless`: 300,001 descriptors. 65,536 threads read one-element SRVs spread over the
    whole heap, through an unbounded range with `NonUniformResourceIndex` and through SM 6.6
    `ResourceDescriptorHeap[]`: 0 wrong in both.

## 2026-11-29: the transient allocator crash, narrowed (not fixed)

`D3D12MTL_TRACE_PLACED=1` (new) logs every CreateHeap, CreatePlacedResource and
GetResourceAllocationInfo. Expedition 33 with aliasing and the transient allocator on:
- 13 heaps (2 × 128 MB with flags 0x1000 = all resource types, 2 × 32 MB buffers-only,
  9 × 64 MB non-RT textures), and 561 placed resources. **Every placed resource succeeded**,
  including the 128 MB placed buffer Unreal puts over a whole heap.
- No fallback to separate memory. Metal's texture sizes match D3D12's (1728×1120 RGBA16F UAV:
  15,532,032 bytes, alignment 64 KB).
- The null comes from Unreal's own transient heap allocator:
  - `+0x20A74A0` tries each heap with room (first fit, `+0x20A70D0`).
  - Otherwise it gets a new heap from `+0x20A6B70`, sized max(minimum, next power of two of the
    request), and allocates there.
  - That allocation fails too, so the caller (`+0x29F6C00`, size rounded to 64 KB, alignment
    64 KB) returns null and `+0x2B56EE6` reads it.
- Not the layer's calls, then. Most likely an alignment or heap-type condition inside that
  first-fit. Next step: break on `+0x20A70D0` with the request in the registers (a breakpoint
  through the crash handler's vectored exception, or `int3` patching) to see which request fails.

## 2026-11-29: the transient allocator crash found and fixed: MTLHeaps were not 64 KB-aligned

- **Probe** (`D3D12MTL_PROBE_E33_TRANSIENT=1`, `src/dxgi/probe_transient.hpp`, Expedition 33's build
  only, checked byte for byte):
  - The call at `+0x29F6CF4` is redirected to a 135-byte x86-64 wrapper. dxgi.dll is ARM64X, so
    the wrapper is machine code copied next to the game, and FEX runs it.
  - The wrapper records the arguments, calls Unreal's transient heap allocator, and on null calls
    an ARM64EC logger through its entry thunk.
- **The failing request**: 128 MB with 64 KB alignment, into an *empty* 128 MB heap.
  - Unreal's first fit aligns the absolute address (heap base + offset).
  - The heap's base, the whole-heap placed buffer, was `0x161D918000`, which is 32 KB past a
    64 KB boundary.
  - 32 KB of padding plus 128 MB did not fit, so the allocator returned null.
  - In a fresh test process MTLHeaps happened to start 64 KB-aligned (`0x1500000000`); in the game
    they did not.
- **Fix** (backend `heap_create`): each MTLHeap is 64 KB larger. A probe buffer reads its base,
  and every placed buffer or texture goes `pad = (-base) mod 64 KB` further in, so D3D12 offset 0
  is 64 KB-aligned as on Windows. `tests/m4_heapalias` part 4: whole-heap buffers in 6 heaps,
  created between odd-sized buffers, are all 64 KB-aligned.
- **Expedition 33** with `D3D12MTL_HEAP_ALIAS=1` and the transient allocator on, busy view, 2 min of
  turns:
  - **plays, correct picture, no crash**;
  - 12.08 fps and GPU 84 % busy, the same as without;
  - Metal 4.55 GB against 4.06 GB, footprint 11.3 GB against 9.7 GB (Unreal keeps 128 MB heaps
    cached);
  - 40,620 pages swapped out during the run.
  - A run with the probe installed showed 7.8 fps (the wrapper on every allocation): ignore it.
- So the transient allocator works now but gains nothing here and costs memory on a 16 GB Mac.
  `-dxm-transient` stays opt-in.

## 2026-11-29: render passes continuing across command lists: built, tested, ~no opportunity in our games

- `D3D12MTL_LIST_MERGE=1` (default) now also keeps a render pass open into the next list of the
  same submit when that list only sets state, binds the same targets and draws first: no barrier,
  clear, copy, dispatch or ExecuteIndirect before its first draw. The previous pass must also
  write no UAV. `=2` merges compute encoders only.
- `tests/m4_listmerge_render`: 4 lists draw into one target with different viewports, scissors and
  pipelines (one additive) and no barriers. The middle third is overwritten by a later list, so the
  order across lists shows. Correct under the Metal debug layer, with the merge on and off.
- **Measured opportunity** (`D3D12MTL_PROFILE=1`, new counters):
  - Expedition 33: 325 lists per 2 s end in a render pass. 0 times does the next list draw into
    the same targets first.
  - Lies of P: 364 lists per 2 s end in a render pass. 272 of those passes write UAVs (they must
    end), 24 were kept open but the next list begins with a barrier, and the rest have no targets.
    **0 merges.** The first counter (204–459 "candidates") ignored UAVs and barriers.
  - A/B in Lies of P is within noise (22–31 fps both ways, GPU 99 % busy).
- **Fixed along the way: UAV detection for shader model 5 (DXBC) pipelines.**
  - `dxil_declares_uav` read only DXIL's PSV0 part and said "yes" for every DXBC shader.
  - Shipping DXBC is often stripped to ISGN/OSGN/SHEX, so it now reads RDEF when present, else the
    SHEX token stream's `dcl_uav_typed/raw/structured` (opcodes 156–158).
  - Lies of P: of 2001 shaders, 291 declare UAVs and 1710 do not, 0 unknown.
  - This matters for pass merging and for async-PSO mode 2.

## 2026-11-29: Cyberpunk pipelines: vertex inputs missing from the input layout read 0; ResolveSubresource

- Cyberpunk's vehicle shaders declare `VEHICLE_DMG_NORMAL0`, which their input layout lacks. D3D12
  reads 0 for such an input; we made the pipeline a placeholder (those draws vanished).
  - Now every missing input is a vertex attribute that reads one constant element
    (`MTLVertexStepFunctionConstant`) of a 64-byte zero buffer bound at buffer index 6 + 16, after
    the 16 vertex buffer slots (argument table now 23 buffers).
  - Its format follows the input signature's component type (ISG1 for DXIL, ISGN for DXBC):
    `UInt4`, `Int4` or `Float4`. Metal refuses a float format on an integer attribute.
  - `tests/m4_missinginput`: a float and a uint input missing; the picture is exactly 0.5 grey.
- `ResolveSubresource` and `ResolveSubresourceRegion` (AVERAGE, MIN, MAX) were stubs; Cyberpunk calls
  the first.
  - New command `D3DMTL_CMD_RESOLVE`: a render pass that loads the multisampled source and stores
    it with `MTLStoreActionMultisampleResolve`. Depth uses the resolve filter (Sample0, Min, Max).
  - The pass resolves into the destination when it is a render target of the same format, covering
    the whole pass. Otherwise it resolves into a cached scratch texture and a blit copies the region.
  - `tests/m4_resolve`: 4x MSAA with a diagonal edge, resolved into a render target, into a texture
    without render-target use, and a 16x16 region into (8, 8). Edge pixels are averaged.
- DLSS by default for Cyberpunk: not possible yet. Cyberpunk reaches DLSS through Streamline
  (`sl.interposer.dll`, `sl.dlss.dll`, `sl.common.dll`). Streamline asks NVAPI for the adapter, the
  driver version and the architecture before it loads any NGX feature. Wine has no NVAPI on this
  path, so Streamline never gets to our `nvngx.dll`. The same NVAPI layer is what DLSS-G
  (`nvngx_dlssg.dll` → `MTL4FXFrameInterpolator`) needs. Both are left as one larger job: an NVAPI
  emulation (`nvapi64.dll`) reporting an Ada GPU, HAGS on and Reflex.

## 2026-11-29: Lies of P frame generation crashed since the interpolation list; fixed (interpolation texture)

- Symptom: with FSR 3 frame generation on, Lies of P crashed the moment gameplay began (an access
  violation reading 0x88; UE's crash reporter blamed our `d3d12.dll`). Four A/B runs in a row
  never reached gameplay.
- `D3D12MTL_CRASH_INFO=1` gave the exact place: `CommandList::CopyTextureRegion`, a texture copy
  whose destination resource is null.
- Cause: since the FFX swap chain hands out a real interpolation command list (for Expedition 33,
  2026-11-28), Lies of P's FSR 3 plugin also asks for the **interpolation texture** (query 0x30004)
  and copies into it. We answered "OK" with a null resource.
- Fix (`src/ffx_metalfx/upscaler.cpp`): the query returns a real texture like the back buffer
  (sRGB formats as UNORM, UAV and render-target use, reported in the unordered-access state). It is
  made again when the back buffer's size or format changes. Its content is not used: our frame
  generation happens at present (`MTL4FXFrameInterpolator`).
- `tests/m4_ffx_fg` part 4: the texture has the back buffer's size, a copy into it recorded in the
  interpolation list runs, and the next query returns the same texture.
- Note: `tools/run_game.sh` does not refresh the swapped FFX DLL in the game folder; the Steam
  tool does. After `make -f x64.mk install`, copy it by hand for `run_game.sh` tests.
- Result: Lies of P FG plays again: ~40 fps shown, ~20 rendered (warm Mac after hours of tests),
  correct picture, no crash.

## 2026-11-29: frame generation: previous frame without a copy; a minimum-fps guard

- `present.mm`: the interpolator's previous colour is now the previous frame's own texture when
  it is still a different texture of the same size and format (the game's swap chain rotates its
  buffers), not a copy of it made each frame. `D3D12MTL_FG_PREV_COPY=1` brings the copy back.
  - Lies of P, FSR 3 FG through MetalFX, alternating runs: without the copy 39.7 / 39.5 fps shown
    (20.7 / 20.0 rendered), with it 39.3 / 39.5 (20.0 / 20.0). GPU 2245–2251 ms busy per 2 s in
    all four. Within noise: one 1728×1117 copy is too small to show. Kept (it costs nothing).
- `D3D12MTL_FG_MIN_FPS=N` (off by default): frame generation pauses while fewer than N real frames
  a second are rendered and resumes above 1.15 N. Generated frames from a slow base look worse
  than none (bigger motion between frames). The log says when it pauses and resumes.

## 2026-11-29: NVAPI (nvapi64.dll) for NVIDIA Streamline; HAGS reported through D3DKMT

- Reference: the fsr4-native-macos project gets DLSS in CrossOver from Apple's D3DMetal, which has
  NVAPI and NGX built in (closed source). We do the same in the open: our NGX core (already) plus
  an NVAPI.
- `src/nvapi/nvapi.cpp` → `nvapi64.dll` (x86-64). One export, `nvapi_QueryInterface(id)`, with the
  ids of NVIDIA's public `nvapi_interface.h` (MIT).
  - It reports one GPU: driver 576.02, architecture Ada (0x190), and the DXGI adapter's LUID
    ("MTL4"). Streamline matches the LUIDs.
  - Reflex calls are accepted (sleep mode, sleep, markers, latency).
  - NVIDIA D3D12 extensions are unsupported (shader extension opcodes, raytracing caps, SLI).
  - Unknown ids are null; each id is logged once to `<log>.nvapi`.
  - `D3D12MTL_NVAPI_ARCH` and `D3D12MTL_NVAPI_DRIVER` change what is reported.
- NVIDIA's NVAPI library loads `nvapi64.dll` **from system32 only**: next to the exe it is never
  loaded. The Steam tool copies it into the prefix's `system32` while DLSS → MetalFX is active
  (the GPU is reported as NVIDIA), and removes it otherwise. `-dxm-no-nvapi` leaves it out.
- Streamline also wants hardware GPU scheduling (HAGS). It reads it from D3DKMT: it calls
  `D3DKMTEnumAdapters2` + `D3DKMTQueryAdapterInfo(KMTQAITYPE_WDDM_2_7_CAPS)` and matches the adapter
  by LUID.
  - Wine answers that only for NVIDIA's Vulkan driver, and its D3DKMT LUID is not ours.
  - `dxgi.dll` now filters both functions when they are looked up with `GetProcAddress` and the
    GPU is reported as NVIDIA: the first adapter gets our LUID, and its caps say "supported,
    enabled".
  - Modules are now patched as they load (`LdrRegisterDllNotification`), so Streamline's plugins
    get the filters before they initialise.
- `tests/m4_nvapi` (x86-64): GPU, driver, architecture, LUIDs equal, Reflex calls, unknown ids, the
  D3DKMT filter.
- **Expedition 33:**
  - Streamline initialises over our NVAPI and Reflex turns on ("low latency on"). The game plays
    as before (20 fps in the test view).
  - `sl.dlss_g` now loads and asks our NGX core for feature 11 (DLSS frame generation). We answer
    "unsupported", so it unloads again.
  - Next: DLSS-G in the NGX core, driving `MTL4FXFrameInterpolator`. NVIDIA does not publish its
    parameter names; `NGX_METALFX_TRACE=1` will show what `sl.dlss_g` sets.

## 2026-11-29: DLSS frame generation (Streamline) made by MetalFX: works, experimental (`-dxm-dlssg`)

- With NVAPI in place, E33's `sl.dlss_g` asks our NGX core for feature 11. We now report it and
  create it; each frame it calls Evaluate with ~146 parameters (`DLSSG.*`):
  - inputs: `Backbuffer`, `HUDLess`, `UI`, `Depth`, `MVecs`, and their subrects;
  - camera matrices, near/far/FOV, jitter, `MvecScale`, `DepthInverted`, `Reset`;
  - outputs: `OutputReal` and `OutputInterpolated`.
- What sl.dlss_g presents: `OutputInterpolated`, then `OutputReal`. Writing neither gave black
  frames.
- `OutputReal` is a copy of the back buffer.
- `OutputInterpolated` comes from a new private MetalFX command
  (`D3DMTL_METALFX_INTERP_GUID` → `D3DMTL_CMD_METALFX_INTERPOLATE`): `MTL4FXFrameInterpolator` with
  our own copy of the previous `HUDLess`, the current `HUDLess`, depth, motion and `UI` (overlay,
  not composited).
  - Motion vectors are run through a small kernel first: non-finite values become 0. Streamline
    marks invalid ones with FLT_MAX.
- **Tuning by screenshots.** `D3D12MTL_DLSSG_MARK=1` puts a magenta square on generated frames, so
  they can be told apart from real ones.
  - Streamline's motion vectors must be **negated** for MetalFX. With the sign kept: black holes
    everywhere and the background shows through the character.
  - Jitter must be **0**: the colour inputs are upscaled frames. Compared 0 / +1 / −1; 0 was the
    cleanest.
  - The FLT_MAX filter did not change the holes (kept; it is cheap).
- **Measured** (E33, 1280×800, DLSS Performance, warm Mac): ~39 fps shown, ~19.5 rendered. Without
  frame generation: 20. No GPU errors.
- **Still wrong:** some generated frames show holes and smearing. One showed the character white
  and full of holes, while another run with the same settings looked clean. So it is
  **experimental and off by default**: `-dxm-dlssg` (`D3D12MTL_DLSSG=1`); then turn frame
  generation on in the game. Suspects to check next:
  - inputs overwritten by the next frame before the interpolation runs (sl.dlss_g evaluates on its
    own queue at present time);
  - depth linearisation (near 0.01, far 75000);
  - the UI overlay.
- Tests:
  - `m4_mfx_interp` (native): the interpolation command writes its output.
  - `m4_ngx` part 5 (x64): feature 11 evaluated twice as sl.dlss_g does; the interpolated output
    has the input colour.
- Frame pacing of the two presents is left to sl.dlss_g; not measured.

## 2026-11-29: DLSS frame generation moved to the present-time MetalFX path; Streamline's motion vectors decoded

- **FSR FG path checked with screenshots** (E33, `-dxm-vendor-amd`): generated frames at the same
  place while turning were clean. That path interpolates at present (`present.mm`) from FFX
  "prepare" data.
- **DLSS-G now uses the same path** (default; `D3D12MTL_DLSSG_MODE=list` keeps the old in-list
  interpolation).
  - The NGX evaluate copies the back buffer to both outputs.
  - It records a frame generation prepare with `D3DMTL_MFX_FG_SKIP_ONE`. The frontend sees that
    flag at record time (CPU) and drops the next Present, which is Streamline's present of its
    generated frame.
  - The real frame's present then shows a MetalFX frame, and the real one half a frame later.
  - Checked with `D3D12MTL_DLSSG_MARK=1`: no displayed frame carried the mark of Streamline's
    generated frame.
- **Streamline's motion vectors** (× `DLSSG.MvecScale`) behave as clip-space deltas: to pixels,
  ×(−0.5·width, +0.5·height). Turning generated frames, factor (x, y):
  - (−0.5, +0.5): clean;
  - (+0.5, −0.5) and (+1, −1): holes everywhere;
  - (−1, +1): a white, see-through character;
  - (−1, −1) and (+1, +1): smeared.
  - Override: `D3D12MTL_DLSSG_MV_SX` / `_SY`.
- Near/far as the FSR plugin gives them (FLT_MAX / 1, inverted infinite depth); jitter 0 (the
  colour is upscaled).
- **Depth and motion are copied at evaluate time** (two sets, in turn). Some generated frames had
  used the next frame's depth or motion. `D3D12MTL_DLSSG_NO_COPY=1` turns the copy off.
- **Result:** most generated frames while turning are clean or show light ghosting at flower edges.
  An occasional frame still loses the character's head to the vines behind it (1 of 6 sampled).
  31–33 fps shown, 16 rendered on a Mac warm from hours of runs (38/19 earlier in the day).
  Still opt-in (`-dxm-dlssg`).
- Next suspect: the motion of the character itself (skinned mesh velocity, `r.SkinCache.Mode=0`)
  in Streamline's vectors. The DLSS upscaler's output-size vectors are good (sharp real frames) and
  could feed frame generation instead.

## 2026-11-29: DLSS frame generation with the DLSS upscaler's motion vectors: clean; offered by default

- The remaining bad generated frames (the character replaced by the background) came from
  Streamline's motion vectors, also with DLSS upscaling on. They lack the character's own motion.
  The DLSS upscaler's inputs of the same frame are good: its real frames are sharp.
- Now the NGX core keeps the latest DLSS evaluate's depth and motion (and its MV scale, sizes,
  output-size flag). Frame generation uses them when there was a DLSS evaluate since the last one.
  `D3D12MTL_DLSSG_MV=sl` forces Streamline's vectors.
  - The vectors are output-size pixels. MetalFX's interpolator wants motion at depth's size. With
    `D3DMTL_MFX_FG_MOTION_RESAMPLE`, the back end resamples them at record time into one of two
    textures of its own (kernel `resample_motion`, nearest; non-finite → 0).
  - The scale becomes MV scale × render/output (0.77 at 986×616 → 1280×800). Sign as given
    (`D3D12MTL_DLSSG_SR_MV_SIGN` to try).
- **E33** (DLSS upscaling, turning in the greenhouse view): 6 of 6 generated frames clean,
  including the character, like the FSR FG path. 30–33 fps shown, 15–16 rendered (warm Mac).
  With TSR there is no DLSS evaluate, so Streamline's vectors are used (most frames clean, some
  lose the character).
- So DLSS frame generation is **offered by default** with DLSS → MetalFX. The player turns it on in
  the game's menu. `-dxm-no-dlssg` (`D3D12MTL_DLSSG=0`) hides it.

## 2026-11-29: our own lines in the Metal HUD

- DXMT shows its own lines in Apple's Metal performance HUD through a private class. We do the
  same, in our own code (`present.mm`, `hud_tick`):
  - on macOS 27, `MTLHUDService.instance` with
    `insertMetric:after:name:unit:nameColor:valueColor:visualType:options:`, `updateLabel:value:`
    and `remove:`;
  - before that, `_CADeveloperHUDProperties` with `addLabel:after:`.
  - The first line goes after `com.apple.hud-graph.default`. Each selector is checked with
    `respondsToSelector:`; if one is missing, nothing is added.
- Six lines, refreshed twice a second, only with `MTL_HUD_ENABLED=1` (`-dxm-hud`):
  1. dx12-metal and the vendor the game is shown;
  2. fps: real, and MetalFX-generated when frame generation runs;
  3. the MetalFX upscale's input → output size and its percentage;
  4. frame generation: on, off or paused;
  5. shaders and pipelines compiled in the last half second;
  6. Metal's allocated GPU memory.
- `D3D12MTL_HUD_LINES=0` hides them.
- Lies of P: the HUD service accepted all lines ("added: yes" in the log). Not seen on screen by
  us: `screencapture` has no screen-recording permission here.
- Layout reworked after a look at the real screen (2026-11-29). Lines with one string had it split
  across the HUD's two columns. Each line now has a name (left) and a value (right):
  - `D3D12 -> Metal 4`: the fps shown;
  - `MetalFX`: Temporal or Off;
  - `Resolution`: input -> output, or native;
  - `MetalFX Frame Gen`: Active (green), Inactive or Paused (red);
  - `Base -> Output`: real -> shown fps, only while frame generation runs.
- API, from `libMTLHud.dylib`'s method list: names are set with
  `insertMetric:after:name:...`, values with `updateLabelMetric:label:`, colours with
  `updateMetricColor:nameColor:valueColor:`.
- Colours are `0xAABBGGRR`: the HUD's shader unpacks them with `unpack_unorm4x8_to_float`
  (a string in the dylib). `~0` keeps the default colour.
- Second pass at the user's request:
  - The fps value is gone; the HUD's own FPS line has it. `D3D12 -> Metal 4` now shows the
    pipelines queued or compiling in the background (`pso_in_flight()`, orange) or "Ready".
  - The resolution line is named after the upscale mode, from the render scale:
    - Native (no upscale), Native AA (≥ 0.99), Ultra Quality (≥ 0.72), Quality (≥ 0.62);
    - Balanced (≥ 0.54), Performance (≥ 0.42), else Ultra Performance.
    - Its value is the input size only. The name is changed with `updateMetricName:name:`.
- Third pass (user's layout):
  - The lines are now anchored after the HUD's own "Frame Interval" metric
    (`com.apple.hud-stat.present-interval`). DXMT's anchor `com.apple.hud-graph.default` is no
    metric of the HUD, and anchored there the lines got a "Custom Metrics" header.
    `D3D12MTL_HUD_AFTER` picks another anchor. Not yet seen on screen.
  - Lines:
    - `D3D12 -> Metal 4` | shader tasks;
    - `FEX` | ms/s spent translating x86 to ARM;
    - `CPU` | the process's CPU use in % of all cores (`getrusage`);
    - `Per frame` | draws, then a second row with dispatches;
    - `GPU` | passes per frame and % busy;
    - then MetalFX, the upscale mode, frame generation, base -> output.
  - FEX statistics come from FEX's shared-memory stats (`fex-<pid>-stats`, `FEX_PROFILESTATS=1`).
    The Steam tool sets it with `-dxm-hud`. Lies of P, with and without it: the same fps (no
    measurable cost).
  - The GPU % sums commit feedback GPU time (`MTL4CommitFeedback`) per second.
- Fourth pass (from the user's photo):
  - The "Custom Metrics" header stays even with the Frame Interval anchor. It is the HUD's title
    for client metrics (element `client`). No setting renames it; left as it is.
  - Apple's own MetalFX section (input/target resolution, exposure, jitter...) is hidden with
    `MTL_HUD_HIDE_METALFX_METRICS=1`. The Steam tool sets it with `-dxm-hud`; our lines already
    show the MetalFX mode and sizes.
  - Other HUD environment switches found in `libMTLHud.dylib`:
    - `MTL_HUD_ELEMENTS` (e.g. `device,memory,fps,gputime,frameinterval,frameintervalgraph,thermal,client`);
    - `MTL_HUD_HIDE_GPTK_METRICS`, `MTL_HUD_ALIGNMENT`, `MTL_HUD_SCALE`, `MTL_HUD_OPACITY`.
  - "CPU usage" and "GPU usage" are now next to each other; draws/dispatches follow.
- Bug from the user's photo: GPU usage, Per frame, MetalFX and the upscale mode lines were missing.
  - Cause: on the first refresh FEX and CPU had no value yet, so their lines did not exist. When
    they appeared in the middle, the later lines were removed and inserted again under the same
    identifiers, and the HUD refuses an identifier it had before.
  - Fix: FEX and CPU are there from the first refresh ("-"). A re-inserted line gets a fresh
    identifier (`key#n`).
  - The same E33 log shows DLSS frame generation at 23 -> 46 fps.
- TSR + DLSS frame generation (user's photo: character replaced by grass, holes). Without a DLSS
  upscale there are no good motion vectors: Streamline's lack the characters' own motion.
  - Now, after 3 frame generation evaluations in a row without a DLSS evaluate, the prepare
    carries `D3DMTL_MFX_FG_BLOCKED` instead of `FG_ENABLED`. Only real frames are shown
    (Streamline's generated present is still dropped).
  - The HUD shows "MetalFX Frame Gen: Needs DLSS" in orange.
  - `D3D12MTL_DLSSG_MV=sl` generates from Streamline's vectors anyway.

## 2026-11-29: shimmer, sharpening, GPU idle time (Expedition 33, DLSS Native AA 1728×1117)

- **Measuring shimmer.** Standing still, full screenshots in pairs about 0.15 s apart.
  `ppmstat` (scratch tool) reports two numbers over the centre 60 %:
  - sharpness: variance of the Laplacian of luma;
  - shimmer: mean |Δluma| between the two shots.
- **MetalFX jitter sign** (`D3D12MTL_MFX_JITTER_SIGN`):
  - +1 (as is): sharpness 3345–3811 and 2878–3053 (two runs), shimmer 8.6–11.7;
  - −1: sharpness 2620–2874, shimmer 10.1–14.8.
  - The sign is right. The remaining softness of hair is MetalFX's own (dithered hair needs the
    temporal resolve).
- **Sharpening after the upscale** (`r.Tonemapper.Sharpen`):
  - off: sharpness ~3500, shimmer 3.4–5.1;
  - 0.5: ~6150, shimmer 3.6–4.6;
  - 1.0: ~8100–9600, shimmer 5.0–6.7.
  - The Steam tool now sets 0.5 for Unreal games (`D3D12METAL_SHARPEN`, `-dxm-sharpen=N`,
    `-dxm-no-sharpen`). The value is rewritten on each launch.
- **Why the GPU is not at 100 %.** HUD: GPU 70.6 ms in an 84 ms frame. New profile lines
  (`D3D12MTL_PROFILE=1`):
  - `gpu idle`: gaps between the end of the latest submit and the start of the next. ~14.5 ms a
    frame in ~26 gaps; ~70 % of it the next work was committed after the GPU had gone idle.
  - `fence waits` (frontend): the game waits on the CPU for the GPU ~240 times a second (~19 a
    frame), 3.5 ms each.
  - Per thread, the busiest game thread is at 30–49 % of a core, so this is not a CPU limit. It is
    the game's own GPU→CPU→GPU round trips, plus our encoding of the next submit after each.
- **Chunked commits.** `queue_submit` now commits the command buffer at every encoder boundary while
  it encodes the rest (`D3D12MTL_CHUNK_US`, default 0).
  - E33, alternating A/B: 13.32 / 13.28 fps against 13.03 / 12.97 off, GPU idle 13.6 against 14.6 ms.
  - 100 µs: 13.15 / 12.93. 500 µs: 12.98 / 12.95.
  - All unit tests pass with chunks at every boundary, with it off, and at 500 µs.
- The rest of the idle time is the game's waits (UE's fence round trips). Left: faster wake-ups
  (signal the game's event from the GPU notification instead of the waiter thread).
- DLSS-G with TSR stays blocked ("Needs DLSS"). No other source of motion vectors with the
  characters' motion was found; Streamline's lack it.

## 2026-11-30: frame generation and the GPU (Expedition 33, DLSS Performance + DLSS-G, M1 Pro)
- User report: GPU not at 100 % with frame generation (HUD 89 %). Measured with the same settings:
  without FG 19.2 fps and the game queue idle 25 %; with FG 16.0 real fps and idle 27 %. FG does not
  add idle; it adds GPU work.
- The MetalFX interpolator alone (`fgbench`, 1728x1117 output, 864x559 depth/motion): 7.5 ms on
  M1 Pro (RGBA16F; 8.0 ms RGB10A2; 8.3 ms with full-size inputs; 5.1 ms at 864x559 output).
- Removed the copy of the back buffer into DLSSG.OutputInterpolated: Streamline's present of it is
  dropped (SKIP_ONE), so it is now written only when the prepare is refused. m4_ngx checks OutputReal.
- Tried: frame generation on its own Metal queue (`D3D12MTL_FG_QUEUE=1`): the game queue copies colour,
  depth and motion into a 3-slot ring; interpolation, drawable blits and presents run on the FG queue,
  which waits for the copy with an event (never the other way round; ring reuse is checked on the CPU).
  Optionally on a worker thread (`D3D12MTL_FG_ASYNC`, default 1 within queue mode), as the game's
  present thread waited ~11 ms per real frame for drawables. A/B, 2 runs each (real fps):
  own queue 17.4 / 17.4 vs game queue 17.7 / 18.0; own queue + worker 16.2 / 17.4 vs 16.3 / 17.9.
  No gain: the FG queue's GPU time went 7.9 ms -> 14-15 ms when it overlaps the game's work (the GPU
  is shared, not idle), and removing the drawable wait changed nothing (one game-queue run had no
  wait either at the same fps). Kept as opt-in, off by default; m1c_window now runs 100 frames with FG.
- The remaining GPU idle is the game's fence round trips (roadmap: faster fence wake-ups).

## 2026-11-30: fence wake-ups are not the bottleneck
- `tests/bench/fence_bench.cpp` (x86-64, Wine): ExecuteCommandLists + Signal + wait, idle GPU.
  Event + WaitForSingleObject 99-136 us per round trip (worst 0.5-0.8 ms), SetEventOnCompletion(null)
  154 us, GetCompletedValue spin 234-273 us. Native Metal (commit + waitUntilSignaledValue) 354 us on
  the same Mac, so our path adds little.
- In game (`D3D12MTL_PROFILE=1`, new "fence wake-ups" line: GPU end time of the last command buffer
  before each queue signal vs. the time a blocked CPU wait returned): Expedition 33, DLSS Performance,
  no FG, 19 fps: ~340 blocking waits a second (18 a frame), seen 106-109 us after the GPU reached
  them (worst 1.4-1.7 ms). That is ~2 ms of a 52 ms frame; even a zero-latency wake-up could give
  at most ~4 %, below the run-to-run noise (~10 %). Not pursued.
- The GPU idle (13 ms/frame, 7.4 ms of it "committed late") is the game's own CPU work between its
  waits and our encoding at ExecuteCommandLists ("CPU in submits" 6.9 ms/frame, on the game's submit
  thread). The lever left is encoding at Close() on the game's recording threads.

## 2026-11-30: one-session A/B ("live" settings) and batched indirect dispatch pre-passes (+29 %)
- Testing: `D3D12MTL_LIVE_FILE=<file>` makes settings switchable while the game runs (`live_value()`;
  `tag=<name>` is shown in the fps log). The scratchpad scripts `e33live.sh` / `liveab.sh` load the save
  once and alternate variants every 25 s, standing still, 3 rounds. 6.5 min instead of ~30 min for an
  A/B, and windows agree within ±0.1 fps (separate launches varied ~10 %). Chunked commits measured
  this way: 19.35 vs 17.92 fps (+8 %, the launch A/B had said +2.3 %).
- GPU idle split (D3D12MTL_PROFILE): of ~13 ms/frame, 2.7 ms while we encoded the work, 4.8 ms of the
  game's CPU before it submitted, ~5.6 ms with work already committed (25 GPU event waits a frame,
  almost all already reached; skipping those, `D3D12MTL_SKIP_MET_WAITS=1`, changed nothing: the idle
  just moved; a queued command buffer boundary costs ~40 us on M1, bench in the scratchpad).
  Adaptive chunks (`D3D12MTL_CHUNK_ADAPT`): +0.6 % at most. m4_queuewait tests cross-queue waits.
- The find: each indirect dispatch had its own pre-pass between two full in-encoder barriers. UE
  issues ~600 in a row (one submit took 7.7 ms). Now the pre-passes of a run of indirect dispatches
  (up to the next barrier or non-dispatch command) are one batched dispatch with one barrier pair
  (`D3D12MTL_EI_COMPUTE_BATCH`, default 1; D3D12 needs a barrier between writing indirect arguments
  and using them, so the run's arguments are final). Expedition 33 (DLSS Performance, no FG):
  **19.31 -> 25.00 fps**, picture unchanged, no GPU errors. m3_indirect covers a run with changing
  root constants.
- With frame generation on (DLSS-G, same live A/B): 17.93 -> 22.04 real fps (+23 %).
- Pass profile (`D3D12MTL_PASS_PROFILE=1`, live; ~3 % cost): a GPU timestamp (cb level, counter heap
  of at most 4096 entries on M1) after every encoder, labelled with its pipeline (#id, entry points)
  and copies, MetalFX upscale separately; the top 25 by GPU time a frame go to the log every 5 s.
  E33 now (DLSS Performance): ~25.5 ms of encoders a frame, flat: base pass 2.7 ms, encoders without a
  pipeline 2.7 ms (17), ReflectionTemporalReprojection 2.3, MetalFX upscale 1.5, buffer copies 1.3 (9),
  Nanite RasterBinBuild 0.9-2.3, Lumen scene lighting 0.9.
- An indirect draw that begins a render pass now begins it first, its pre-pass hoisted with the
  pass's others (`D3D12MTL_EI_HOIST_FIRST`, default 1; it had an encoder of its own, ~100 a frame in
  some views): 24.99 -> 25.24 fps (+1 %, every window higher).
- Pass profile with op tags (E33, after the batching, 24 fps with the profile on): HWRasterize 2.8 ms
  (x2), base pass 2.7, ReflectionTemporalReprojection 2.3, MetalFX upscale 1.7, the batched indirect
  dispatch run 1.7 (was 7.7), Lumen scene lighting 0.8, Nanite RasterBinBuild 0.8, FILL_U64 alone
  0.6 ms in 12 encoders. Flat: no single pass left worth a large fix on our side.

## 2026-11-30: the memory budget made Unreal wait for the GPU at every submit (+44 %)
- Timeline trace (`D3D12MTL_TRACE_FILE` + live `D3D12MTL_TRACE=<s>`: CPU submits/commits, GPU command
  buffer times, CPU fence waits, queue signals; `gaps.py`/`tl.py` in the scratchpad): 68 % of submits came
  within 0.3 ms of a fence wait returning, each wait for the newest submitted value: Unreal submitted,
  waited for that work to finish, then submitted the next (~15-20 times a frame). Idle split before the
  fix (12 ms/frame): commit -> GPU start on an idle GPU 3.5 ms (~190 us each, 18 a frame), game CPU
  3.4, encoding 1.8, queued start 1.6, wake-ups 1.5.
- Who waited (new D3D12MTL_PROFILE line "fence waits asked by thread", Unreal's thread names):
  RHISubmissionThread, ~1900 in 5 s. Cvars tried, one launch each: low latency off, GPUTimeFromTimestamps=0,
  AllowPayloadMerge=1, OneFrameThreadLag/GTSyncType/MaximumFrameLatency: no change;
  InsertOuterOcclusionQuery=0 +0.6 %; RHIThread.Enable=0 did not start. **D3D12.ResidencyManagement=0:
  25.2 -> 36.3 fps.**
- Cause: QueryVideoMemoryInfo's Budget was capped at a third of Metal's recommended working set
  (~4 GB) while E33 uses 5.3 GB, so Unreal's residency manager evicted and waited for the GPU at every
  submit (our Evict does not lower CurrentUsage). Now the budget is the room left of
  D3D12MTL_RAM_PERCENT (80 %) of the Mac's RAM after the process's other memory (D3D12MTL_STATIC_BUDGET=1:
  old cap). DedicatedVideoMemory (texture pool sizing) unchanged. E33: **36.1 fps** (was 25.2),
  memory unchanged (5.3 GB Metal, 9.9 GB footprint); with DLSS-G **30.5 real (~61 shown)**, was 22.0.
- Also measured: the audio mixer thread runs at ~97 % of a core under FEX (not on the GPU path).
- Metal commit -> start latency on an idle GPU (kick.mm bench): 550-850 us cold; parking the queue on
  an event the CPU signals after the commit saves only ~25 %. Not pursued.
- Lies of P with the budget fix: 25.6/25.7 fps vs 25.7/25.6 with the old cap (no change; its RHIThread
  waits ~once a frame).
- E33 at 36 fps: trace says the GPU is busy 95.9 %; idle 1.1 ms a frame (queued command buffer
  starts). Now GPU-bound: pass profile top: Nanite HWRasterize 4.2 ms (VS/PS), base pass 2.6,
  MetalFX 1.4, FILL_U64 1.2 ms in 12 encoders.
- Query resolves (ResolveQueryData = FILL_U64, our values are constants / CPU-clock timestamps): ~53 a
  frame, 1 KB in all, but each got a compute encoder and a full queue barrier between render passes.
  Into a CPU-visible (readback) buffer they are now written by the CPU at replay (`D3D12MTL_FILL_CPU`,
  live, default 1; all 53 in E33): 36.16 -> 36.45 fps (+0.8 %). m4_queries tests both paths.
- The user asked to drop the RAM cap: the budget is now Metal's recommended working set (or the static
  third if larger); `D3D12MTL_RAM_PERCENT=<30-95>` brings the cap back. `D3D12MTL_STATIC_BUDGET` is gone.
  README, HUONG-DAN and CLAUDE.md carry the new numbers (E33 36.5 fps, DLSS-G 30.5 real / ~61 shown).
- Nanite atomics at 36 fps (one launch each): emulation 36.48 fps, atomics removed (measurement only)
  37.97, so they cost ~4 % now. `D3D12MTL_A64_EARLYZ=1` (unit test passes, same error rate): 36.85 in one
  run, 30.8 in another (that whole run was slow: 18 ms of CPU in submits a frame instead of ~7). Not
  turned on: at most ~1 %.

## 2026-11-30: voxel GI removed (the user's decision)
- The experimental voxel GI in place of UE's SSGI pass (`D3D12MTL_SSGI_VOXEL`, `-dxm-ssgi-voxel`,
  `src/backend/ssgi_voxel.inc`, `experimental/lighting_override/`) is gone from the code, the Steam
  tool and the docs. It cost about the same as SSGI, whose share is small at DLSS Performance (not in
  the top 25 passes), so it could not gain fps. The README's GI picture keeps SSGI and Lumen only.
- What it taught stays here: kernel writes from our own MSL to the game's UAV textures were lost
  (we wrote our own textures and blitted them in); the history above keeps the details.

## 2026-11-30: the "slow state", Protium 0.6.1, tile load/store ceilings
- Some sessions ran at ~31 fps instead of 36.5, with the same picture (screenshots identical), the GPU
  at its top performance state P6 in both (new IOReport reader `gpufreq` in the scratchpad: GPU Stats /
  GPU Performance States, no root) and the same replay CPU time. In the slow state the GPU work itself
  took ~10 % longer and idle rose 1.1 -> 5.6 ms a frame (long gaps before already-queued command
  buffers). It came and went within a session.
- Present on its own queue (`D3D12MTL_PRESENT_QUEUE=1`, live; the game queue waits only for the
  present before last): fast state 36.26 vs 36.24, slow state 30.78 vs 30.00. Kept, off by default.
- Runtime rebuilt from **Protium 0.6.1** (was 0.4.1; downloaded with the user's OK, SHA-256 and
  notarization checked; the old app and runtime are kept as Protium-0.4.1.app and
  runtime-d3d12mtl-0.4.1). Its wineserver now runs ahead of a game's threads when all cores are busy.
  E33 on it: 32 windows over ~13 min all 36.0-36.7 fps, no slow state. x64 tests 12/12.
- Tile ceilings (`D3D12MTL_TILE_TEST`, live, wrong picture, measurement only), fast state: stencil
  or depth not stored 31.5 (slower!), nothing stored 31.5, **nothing loaded 52.9**, both 40.3 (base
  36.5). Loading attachments is the expensive part on M1; stores are not.
- Codecs: our runtime is Protium's (same GStreamer/FFmpeg 4.3 set: H.264, HEVC, VP8/VP9, WMV...).
  AV1 is missing in Protium too (its PARITY.md: the dav1d wrapper did not build).
- Tile loads, split (fast state): colour loads off 35.3 (no change), depth/stencil loads off 53, the
  same in depth-only passes only (53). But those are only 6 small passes a frame (4 of 864x560, 2 of
  512x512): the "gain" is garbage depth culling later draws, not load bandwidth. Not an opportunity.
- Full-screen passes (`D3D12MTL_FS_NOLOAD`, live, off by default): a pass whose first draw is a
  full-screen triangle (no input layout, full viewport/scissor, no blend, all channels, no depth or
  stencil test, no discard by MSC's fragment reflection, cached as "fsinfo 1") does not load its
  targets. ~9 targets a frame in E33, no fps change (35.80 vs 35.82). m4_fullscreen tests it
  (overwrite, blend keeps, half viewport keeps).
- **The slow state is WindowServer compositing the game's window.** Per-process GPU time from
  IORegistry (AGXDeviceUserClient AppUsage accumulatedGPUTime; scratchpad `gpuusers.py`): slow
  windows had WindowServer at ~220 ms of GPU a second and the game at ~770; fast ones WindowServer 0
  and the game ~1000. The user's own HUD screenshot said "Composited". Wine's
  `CaptureDisplaysForFullscreen` (HKCU\Software\Wine\Mac Driver) captures the displays for full-screen
  windows: 24+24 windows over ~14 min, WindowServer never used the GPU; 36.5 fps for the first 2/3,
  then ~33 with nothing else on the GPU (the Mac had been running tests for ~1.5 h; heat suspected,
  not checked). The Steam tool now writes it into the prefix on every launch (`-dxm-no-capture`).

## 2026-11-30: native resolution (DLSS Native / DLAA) with the Steam tool's cvars
- The test scripts now use the Engine.ini the Steam tool writes (dry run with `-dxm-print`, kept as
  `engine_tool.ini` in the scratchpad): SSGI, SSR, full foliage and grass density, Nanite on. The
  earlier runs wrote no Engine.ini, so they had the game's own Lumen reflections.
- E33 at DLSS Native (1728x1117, DLAA) with those: **18.0 fps** (~55 ms). Pass profile: Nanite
  HWRasterize ~18 ms (15.3 + 2.0 + 0.9), base pass and objects ~10, water 2.5, MetalFX DLAA 2.4.
  RasterBinBuild varies between launches (0.7-11 ms).
- Atomics at native: EARLYZ 19.1 (+6 %), atomics removed (measurement) 24.0: the emulation costs
  ~13 ms here. Even free atomics would not reach 30.
- Raster-ordered views (`D3D12MTL_A64_ROV=1`, pixel shaders only): Metal Shader Converter maps a
  DXIL ROV to a Metal raster order group (`air.raster_order_group` in its output). The visibility
  buffer is marked ROV (annotateHandle properties bit 13, !dx.resources field 9) and the 64-bit max
  becomes load, selects, store: exact (m4_atomic64ps: 0 of 2560 pixels wrong; the three-atomic
  emulation 5). In E33 at native: 17.4 vs 18.05 fps (the ordering costs more). Off by default.
- Native trade-offs (one launch each, base 18.05): EARLYZ 19.15 (again; now **default**,
  `D3D12MTL_A64_EARLYZ=0` turns it off; shader cache key " earlyz"), foliage+grass 0.5 19.98,
  Nanite MaxPixelsPerEdge=2 17.88, CSM shadows 19.15. With EARLYZ: native + foliage 0.5 + CSM 22.7;
  DLSS mode 3 (1332x864) 25.6; DLSS Quality, mode 4 (1156x748) 28.3; **Quality + foliage 0.5 + CSM
  33.2**. No GPU errors. New Steam tool flag `-dxm-foliage=<0..1>` (rewritten every launch).
- Two more ideas for the emulation, measured at native with the tool's cvars (one launch each, EARLYZ
  on): base 19.10 fps; losers skip atomics 2 and 3 behind a branch (`D3D12MTL_A64_BRANCH=1`, the
  existing option) 19.02; a 16 KB row pitch instead of 32 KB 19.10. Neither helps: EARLYZ already
  drops most losers before the first atomic, and each row is contiguous whatever the pitch (no
  cache lines wasted; only memory, 37 vs 15 MB for a 1728x1120 visibility buffer). A dynamic pitch
  read from a header in the buffer was therefore not built.
- `D3D12MTL_A64_PITCH=<8192..65536>` (power of two; shader cache key " pitch N" when not 32768) stays:
  65536 lets textures up to 8192 texels wide be emulated. Unit tests pass with 16384 and with BRANCH.

## 2026-11-30: where the encoders come from (and why there are not many left to merge)
- New D3D12MTL_PROFILE line "encoders a frame by site". E33 at native (19 fps, the tool's cvars):
  render passes 39, compute 35.5, hoisted indirect-draw pre-passes 14, clear RTV 7, clear DSV 2,
  MetalFX 1 (~99 a frame; ~20 us of GPU each, ~2 ms of a 52 ms frame). Starts: first of a list 7/frame,
  after an app barrier 14, render->render 2, render->compute 2.5, compute->render 4.5,
  compute->compute 0.
- Tried: the indirect-draw pre-passes inside the compute encoder still open at the pass's start
  instead of an encoder of their own. In E33 it never applied (every such pass follows another render
  pass or a barrier; 14 pre-pass encoders a frame either way), 19.13 vs 19.10 fps. Removed again.
- What is left is structural: a render pass must end at every D3D12 barrier on a tile GPU, compute
  encoders already continue across lists and barriers (in-encoder barriers), and clears not folded
  into a load action need a pass of their own. Merging encoders cannot give more than ~1 % here.

## 2026-11-30: HelixSR's FSR 4 under our layer; native 16-bit ops now reported
- HelixSR 3.4.1 (closed source, freeware; downloaded with the user's OK, SHA-256 checked) ships "HLX
  FSR 4", AMD's FSR 4 network as plain compute shaders, as a drop-in amd_fidelityfx_upscaler_dx12.dll.
  Used as is (its license forbids modification and reverse engineering; we only looked at what our
  own driver receives: pipeline declarations, our timings, its own log).
- E33 as an AMD GPU (FSR, the game then picks Epic + native; same settings for all three): AMD FSR 3.1
  10.2 fps, MetalFX 10.0, **HLX FSR 4 5.75** (~74 ms of GPU a frame). Picture correct and sharp.
- Why: our OPTIONS4 said "no native 16-bit ops", so HLX picked its "pascal" path (int8 dot products,
  SM 6.4 `dot4add_i8packed`). Our own bench through the layer (scratchpad dotbench): int8 packed dot
  176 G multiply-adds/s, fp32 617, fp16 915; unpacking by hand is no faster (MSC's lowering is already
  that). M1 has no packed int8 dot and slow integer multiplies.
- OPTIONS4 Native16BitShaderOpsSupported is now reported (default; `D3D12MTL_NATIVE16=0` off): HLX picks
  its fp16 path (`fastp68`, tier 8): **9.3 fps, ~13 ms a frame** (MetalFX ~2 ms). E33 itself: 19.15 vs
  19.12 fps (its shaders use no 16-bit types). m4_native16 checks half and uint16_t math (0 wrong).
- New logs: compute PSO lines give shader model, SFI0 flags (native16, wave-ops, int64, ...), PSV0 wave
  size and Metal's SIMD width / threadgroup memory; `D3D12MTL_DISPATCH_PROFILE=1` (with the pass
  profile) times every dispatch by pipeline.
- Caution: running E33 as another GPU vendor makes it rerun its settings benchmark and write Epic into
  SaveGames/<id>/SharedGameUserSettings.sav (OverallScalabilityLevel and ten more IntProperty
  levels), not GameUserSettings.ini. The user's levels (0) were restored by patching those ints; the
  Epic copy is kept in the scratchpad. Back that file up before any vendor test.
- HLX FSR 4 Performance vs MetalFX Quality (E33, the tool's cvars, Low levels kept: the GUS hardware
  profile was renamed to the AMD vendor 4098 so the game did not rerun its benchmark): HLX FSR 4
  Performance 22.9 fps (its upscaler ~12.6 ms), MetalFX Quality through DLSS 28.2 fps (render
  1156x748, MetalFX ~1.7 ms). In stills HLX FSR 4 at Performance looks sharper than MetalFX at Quality
  (ivy, dome bricks, flowers). Pictures: docs/img/cmp_hlx_fsr4_vs_metalfx_{crop,full}.jpg.
- Why HLX FSR 4 costs ~12.6 ms even at Performance: the network runs at the output size (1728x1117,
  ~1.9 MP), whatever the render size. HelixSR's BC-250 figure for 1080p (~2.1 MP) is 1.1 ms (Lite) /
  2.1 ms (Full), so M1 is ~6-11x slower. Checked on our side (one launch each, dispatch profile):
  typed-buffer offset fix off 12.7 ms (no change); bounds checks off for native-16-bit shaders only
  (`D3D12MTL_NO_BOUNDS_NATIVE16=1`, measurement switch; with all bounds checks off E33 hit GPU errors
  while loading) 12.4 ms (no change). The kernels' Metal pipelines get their full threadgroup sizes,
  threadgroup memory <= 8 KB. Left: the hardware (BC-250: GDDR6 ~448 GB/s and double-rate packed FP16;
  M1 Pro: ~200 GB/s and FP16 at about the FP32 rate) and the shader compiler's code, which we cannot
  read without disassembling HelixSR's shaders (its license forbids it). Not a translation-layer cost
  we could find.

## 2026-11-30: fast math (after reading Mullion, github.com/dttdrv/mullion)
- Mullion (DXMT-based D3D10/11/12 -> Metal, its own DXIL -> AIR converter) does not add fast math: it takes
  DXC's per-instruction flags and *removes* some (nnan/ninf everywhere, everything in stages before the
  rasterizer except what the position does not depend on), for D3D's NaN rules and identical depths across
  passes.
- We already get the same speed: DXC marks every non-`precise` float op `fast`, dxilconv does the same for
  DXBC (`setUnsafeAlgebra` unless the shader sets "refactoring not allowed"), and MSC carries the flags into
  Metal. Measured through the layer (a shading-like kernel: normalize, pow, exp2, divides, rsqrt; 1 M
  threads, 128 iterations): DXC default 4.1 ms, `-Gis` (no fast flags) 12.6 ms. So "MSC has no fast-math
  option" did not matter; games' shaders are already compiled fast. Nothing to copy.

## 2026-11-30: late vertex stages (from Mullion), measured: no gain
- Mullion lets a render pass's vertex stage start while the pass before still shades fragments when
  the barriers between them only order pixel work ("late" passes). Ours: `D3D12MTL_LATE_VERTEX=1`
  (live, opt-in). The pass before updates `queue->late_fence` after its vertex/object/mesh stages (it
  waited for all earlier work); the late pass waits for that fence before its vertex stages, and its
  queue barrier only blocks fragment/tile. Only right after a render pass that drew, wrote no UAV and
  was not late itself, with no encoder between, and never at a command list start.
- `tests/m4_latevertex`: 16 x (slow compute writes a triangle's positions -> pass P -> fragment-only
  barrier -> pass N whose vertex shader reads them). Correct with it on; the whole suite also passes
  with it forced on. Without the fence wait (`=2`) it still passes: M1 starts render passes in order,
  so N's vertices cannot start before P began.
- Expedition 33 (DLSS Performance, tool cvars, FG off, 4 alternating 25 s rounds, one session):
  ~6 late passes a frame; on 22.40 fps, off 22.24 (round by round: -1.0, -0.4, +0.8, +1.2: noise).
  0 GPU errors. Left opt-in. What is left of Mullion's ideas we have already (compute encoders
  across lists and barriers, render passes across lists, shader cache, fast math through DXC/MSC) or
  does not apply (serial compute encoders: Metal 4 has no dispatch type; parallel encoding: E33 is
  GPU-bound).
- On by default since 2026-11-30 (the user's choice); `D3D12MTL_LATE_VERTEX=0` turns it off.

## 2026-11-30: composited again after Cmd+Tab (the user's report); capture guard
- The user saw "Composited" in the Metal HUD after Cmd+Tab out of Expedition 33 and back (27.9 fps,
  GPU 96 %). Wine's Mac driver releases the captured displays at Cmd+Tab (handleCommandTab) and
  recaptures in applicationDidBecomeActive -> updateFullscreenWindows, which only counts visible
  full-screen windows at that moment.
- New: `D3D12MTL_CAPTURE_GUARD=1` (the Steam tool sets it with display capture). Twice a second on the
  main thread, from the swap chain's layer: app active, window visible, not minimized, frame equal to
  its screen's, and Wine's `displaysCapturedForFullscreen` false for 1 s -> call Wine's own
  `updateFullscreenWindows` + `adjustWindowLevels`. Each state change is logged ("display capture:
  ..." with active/visible/minimized/frames). (CGDisplayIsCaptured is deprecated and unsupported, so
  Wine's flag is read through KVC.)
- `D3D12MTL_TEST_CMDTAB` (live, tests only): 1 = Wine's Cmd+Tab handler, 3 = the same after
  minimizing the window, 2 = activate the app again. E33, one session each:
  - 1 then 2: 33.9 fps captured -> 27.9 away (composited) -> 34.0 back, recaptured by Wine itself.
  - 3 then 2: back at 34.0, recaptured by Wine itself.
  - A game that starts while another app is active stays uncaptured until it is activated: 24.4 fps,
    34.0 after activation.
  Neither reproduced the user's case, where Wine did not recapture; the guard now covers it and its
  log lines will say which condition failed if it happens again.

## 2026-11-30: MetalFX picture vs TSR and FSR 3 (the user finds MetalFX blurry and blocky)
- Scratchpad was wiped; scripts rebuilt (`e33shot.sh`: per live variant, two full screenshots 0.2 s apart;
  `ppmstat`: Laplacian-variance sharpness and frame-to-frame shimmer over the centre 60 %).
- Per-axis jitter (`D3D12MTL_MFX_JX` / `_JY`, live, measurement): base 1900, X flipped 1969, Y flipped 1970
  (the character sways, so +-5 % is noise). Nothing wrong with the axes; the overall sign was settled before.
- E33's quality mode 6 is not the same size for each upscaler: DLSS mode 6 renders 864x559 (50 %), FFX
  mode 6 renders 576x373 (33 %). Standing in the greenhouse, tool cvars:
  | upscaler | input | fps |
  |---|---|---|
  | MetalFX via DLSS | 864x559 | 31.5 |
  | TSR | (mode 6) | 23.5 |
  | FSR 3.1 (game's own AMD DLL) | 576x373 | 37.5 |
  | MetalFX via our FFX DLL | 576x373 | 38.3 |
  At the same 576x373 input MetalFX and FSR 3.1 cost the same; pictures are close: FSR 3.1 keeps a little more
  hair and leaf detail, MetalFX is a little softer on foliage. TSR is the cleanest on noisy shading (the
  suit's grain) but costs ~8 fps. No input bug found (jitter, motion scale/sign, depth, exposure all as
  documented); the grain on materials is stochastic shading that MetalFX does not denoise.
- XeSS (E33's `CurrentSelectedUpscaler=XeSS`, mode 6, Intel's `libxess.dll` DP4a path): **2.3–2.5 fps**,
  even at the title (TSR/MetalFX: ~90 there). Dispatch profile: ~460 ms a frame in 14 XeSS kernels (SM 6.4,
  `dot4add_i8packed`), the largest 139 ms. M1 has no packed int8 dot product (3.5x slower than fp32, measured
  before), and XeSS's DP4a network is several times HelixSR's int8 FSR 4 path (74 ms). Not usable on M1.

## 2026-11-30: DLSS -> MetalFX removed; MetalFX through FSR + AMD's own frame generation are the defaults
- The user's decision after the comparisons below. Removed: `src/ngx_metalfx` (NGX core), `src/nvapi`,
  `src/dxgi/ngx_trust.hpp` and its hooks, `m4_ngx`, `m4_nvapi`, the Streamline-only frame generation pieces
  (`D3DMTL_CMD_METALFX_INTERPOLATE` and `m4_mfx_interp`, `D3DMTL_MFX_FG_SKIP_ONE`, `_FG_MOTION_RESAMPLE`,
  `_FG_BLOCKED`, the motion sanitize/resample kernels, the HUD's "Needs DLSS"). Native suite: 32 runs.
- Steam tool: deletes our old `nvngx.dll` (game folder) and `nvapi64.dll` (prefix) when it finds them; a saved
  `CurrentSelectedUpscaler=DLSS` becomes `FFXFSR4TemporalUpscaling`; only the upscaler DLL is swapped for ours,
  AMD's `amd_fidelityfx_framegeneration_dx12.dll` stays (`-dxm-metalfx-fg` swaps it as before); games that ship
  it get vendor 0x1002 by default. The hardware-profile rename regex now allows any characters before the
  vendor digits (the Steam-library prefix had `VirtualApple@2.50GHz13280004203`, which `\w*?` never matched).
- Measurements (E33 greenhouse, standing, the user's prefix with backups, `e33shot.sh`, vendor AMD with the
  profile renamed, `.sav` levels checked unchanged after each run):
  | configuration | fps (shown) |
  |---|---|
  | FSR 3.1 + AMD frame generation (original DLLs), 576x373 | 62.3 |
  | MetalFX upscale (ours) + AMD frame generation | 64.1 |
  | FSR 4.1.2 exact (fsr4-shader-performance-overrides, igpu-rdna3 build 2026-11-22) | game quit |
  | FSR 4.1.2 lossy | GPU error (watchdog) |
  | FSR 4.1.2 Lite exact | 10.8 (pass1 33 ms, postpass 17 ms, pass3 9 ms: `fsr4_model_v07_fp8_no_scale`) |
  | FSR 4.1.2 Lite lossy | 12.7 (pass1 22 ms, postpass 19 ms) |
  The FSR 4 network runs at output size and its fp8/int8 maths has no hardware on M1, so it would cost the same
  behind the DLSS setting (OptiScaler-style) as behind FSR. AMD's FG screenshots standing still are clean; not yet
  checked while turning.

## 2026-12-02: ANR frame generation at a smaller network size (`D3D12MTL_ANR_SCALE`, default 0.8)
- `tests/bench/anr_bench.mm`: the ANR runtime alone on synthetic 1728x1117 SRGB8 frames, one `encode_frame` per
  real frame as framegen.mm does, GPU time from commit feedback. Per real frame: 2x 6.2 ms, 3x 7.8 ms (the pair
  pass ~3.1 ms, each phase ~2.4 ms); at 1296x838 4.2 / 5.8; at 1152x745 3.4 / 4.7; at 864x559 3.5 / 4.6 (fixed
  costs dominate below 2/3). The frame-generation cost comes straight off the real frame rate (same GPU queue).
- Implemented: the network runs at `scale x` the output size; `anr_import` downsamples the colour (bilinear) and
  maps depth/motion from render size to the network grid; `anr_export` upsamples the generated frame with a
  5-tap contrast-adaptive sharpen (`D3D12MTL_ANR_SHARP`) and composites the HUD at full size; the direct
  import/export shortcuts are off while scaled; frame constants use the network size.
- Expedition 33 (FSR Balanced 58.8 %, FG on, greenhouse, live A/B, 0 GPU errors):
  | ANR | shown / real fps | generated-frame sharpness |
  |---|---|---|
  | 2x full | 58.3-60.9 / 29.1-30.4 | |
  | 2x 0.8, sharp 2 | 62.4-63.8 / 31.2-31.9 | |
  | 2x 2/3, sharp 1 | 61.6-61.8 / 30.8-30.9 | |
  | 3x full | 75.6-78.5 / 25.2-26.2 | 1576 |
  | 3x 0.8, sharp 2 | 82.9-83.5 / 27.6-27.8 | 960 |
  | 3x 2/3, sharp 4 | 87.2-88.5 / 29.1-29.5 | 457 (visibly soft; sharpening cannot recover it) |
  Default 0.8 (+7 % real fps in 3x, +5 % in 2x); `-dxm-anr-scale=1` for full size.
- The uncommitted DAG barrier change (byte-range overlap on the packed scratch arena instead of one "arena" id)
  gives byte-identical output to full barriers (`FSR4_ANR_DAG_BARRIER=0`) in the bench, deterministic run to run;
  it saves ~2 % (7.90 vs 8.08 ms). Committed with it: `MTLMathModeFast` for the JIT-compiled ANR kernels.
- The unused fused present shader (`present_anr_gen_fs`, WIP) was dropped: the export pass does the upsample.
- Test kit moved out of the session scratchpad (wiped twice): `~/projects/protium-release/testkit` (`e33shot.sh`,
  `anr_ab.sh`, image tools, settings backups). Runs turn display capture off while testing (killing a captured
  full-screen game can leave the screen locked) and restore it after.

## 2026-12-02: mouselook from Recall (raw mouse, no pointer warps), ported to Protium 0.6.1's Wine
- Recall (github.com/AsherJN/recall, Apache-2.0, Overwatch on Mac) patches winemac.drv: while a listed game
  (`WINEMAC_MOUSELOOK`) hides and confines or re-centres the cursor, the Mac pointer is frozen
  (`CGAssociateMouseAndMouseCursorPosition(false)`), the game's warps only record a position, and motion comes
  from `GCMouse` at the mouse's report rate on its own queue. Their numbers: main-thread work per mouse update
  4.1-4.3 ms -> 0.03 ms, slowest re-centre 2.5 -> 0.2 ms, up to 8,000 updates/s instead of ~120.
- `refs/protium` was at 0.4.2; the runtime is 0.6.1 (Wine 4b27e958). Fetched the tags, made a worktree of that
  Wine (`~/projects/wine-protium-061`, branch mouselook). The patch is for a CrossOver-style winemac with Recall's
  `cocoa_v1` canvas: 18 of 23 cocoa_app.m hunks applied; the other 5 and one macdrv_main.c hunk were ported by
  hand (Protium keeps raw movement after warps already; its CGAssociate goes through the Steam-overlay shim);
  `macdrv_v1_canvas_point/scale` are identity here. `-framework GameController` added to the link.
  Saved as `patches/wine-winemac-mouselook-protium-0.6.1.patch`.
- Built with a copy of Protium 0.6.1's `macos/build-wine.sh` (`MAKE_TARGETS=dlls/winemac.drv/winemac.so`, a new
  BUILD_ROOT, no Vulkan dist). Same exported symbols as Protium's winemac.so. Installed in our runtime with
  Protium's kept as `winemac.so.protium`.
- E33 smoke test with it: 34.7-35.6 fps, no errors, normal picture. The input stats show `"allowed":true` but
  `"app_active":false` all along (a game started from a script never becomes the active app), so mouselook itself
  was not entered: it needs a test with a real mouse by the player. Recall asks for Input Monitoring for GCMouse.
- The Steam tool sets `WINEMAC_MOUSELOOK=<game exe>` by default (`-dxm-no-mouselook` off) and now prints
  `D3D12METAL_*`, `WINEMAC_*` and `FSR4_*` variables in its log line.
- README: comparison pictures added (plain MetalFX vs DXM-CleanSR v3, ANR network size) with the upscaler table.

## 2026-12-02: optimisation pass, where the GPU goes now (E33 greenhouse, FSR Balanced, CleanSR, no FG)
- 35.5 fps (28.1 ms). GPU idle on the game queue only 0.8 ms a frame: GPU-bound.
- `D3D12MTL_DISPATCH_PROFILE` (timestamps around every dispatch) costs ~7 ms a frame itself (34.2 -> 30.2 fps):
  its "(before a dispatch)" 9.6 ms is mostly the measurement's own serialisation. Use the pass profile alone.
- Pass profile (23.2 ms of encoders a frame): HWRasterize (Nanite HW raster, atomic64 emulation) 5.9 ms,
  base pass Main/MainPS 2.8, Main/Main 2.2 + 2.0 + 1.1, water 1.2, MetalFX 1.1, CleanSR 0.6 (+0.25 reuse).
- Engine.ini A/B, one launch each (`testkit/ini_ab.sh`):
  | cvar | fps (launches) |
  |---|---|
  | none | 35.3, 35.5, 34.9 (mean 35.2) |
  | r.Nanite.MaxPixelsPerEdge=2 | 37.5, 35.8, 35.6 (mean 36.3, +3 %; the 37.5 looks like an outlier) |
  | r.Shadow.NaniteLODBias=2 | 35.0 (no gain) |
  MaxPixelsPerEdge=2 moves more clusters from HW raster (our emulated pixel shader) to the compute raster; the
  pictures look the same in the standing view. Not made a default yet: +1-3 % in this view; the busy greenhouse
  view (Nanite-bound, ~13-17 fps) is where it should matter and is still to be measured.
- Made a default on the user's request: the Steam tool writes `r.Nanite.MaxPixelsPerEdge=2` with Nanite on (rewritten
  each launch; `-dxm-nanite-edge=N`, 1 = UE's own).

## 2026-12-02: can the Neural Engine take the upscaler's neural pass? (probe, `tests/bench/ane/`)
- CleanSR runs on the GPU (Metal compute after MetalFX, 0.6 ms / 0.25 ms on reuse frames), not on AMX. AMX
  (CPU matrix unit) does not suit per-pixel image work and would add GPU<->CPU round trips.
- No coremltools here: `mkmodel.py` writes legacy NeuralNetwork .mlmodel protobufs by hand (residual conv nets,
  fp16 weights, [3,1117,1728] in/out); `anebench.swift` compiles them at run time and times `prediction` per
  compute-unit setting. Random weights (speed only).
  | net | CPU | GPU (Core ML) | Neural Engine |
  |---|---|---|---|
  | small (1,555 params, CleanSR-sized) | 84 ms | 9.1 ms | 8.6 ms |
  | big (29,507 params, 4x 32-channel 3x3) | 376 ms | 33.9 ms | 20.5 ms |
  fp16 inputs/outputs: the same (fixed costs: ANE layout copies, bandwidth).
- With a heavy GPU load running (ANR bench loop): the ANE times do not change (20.5-21.2 ms) while Core ML's GPU
  path slows to 44 ms; the GPU load slowed ~10 % (9.5 -> 10.5 ms median, noisy) from shared memory bandwidth.
- Verdict: moving CleanSR (0.6 ms of GPU) to the ANE loses (9 ms latency + sync, bandwidth). A larger network
  (~30k params) could run beside the GPU at ~20 ms with one frame of extra latency, but needs trained weights
  (a dataset of native/upscaled E33 frames and a training setup) to be better than CleanSR; not started.

## 2026-12-02: Nanite HW/SW split and the game's FSR cvars (one launch each, greenhouse standing)
- `r.Nanite.MinPixelsPerEdgeHW` (with MaxPixelsPerEdge=2): 32 (UE default) 37.1 / 35.6, 64 37.1, 256 36.7 / 35.9,
  100000 (all compute raster) 35.2. No gain over the default; left alone.
- E33's FSR plugin cvars (our FFX DLL answers with MetalFX): baseline 36.4 fps; `r.FidelityFX.FSR4.CreateReactiveMask=1`
  35.4; `DeDither=1` 35.1; both + `AdjustMipBias=1` 35.6. The upscale dispatch still carries no reactive texture
  (`reactive 0`) with CreateReactiveMask=1, so MetalFX gets nothing new; DeDither shows no clear change in the hair
  and foliage at this scale. Nothing adopted.
- VRS was dropped: Metal has no per-pixel shading-rate API (only rasterization rate maps, which shrink the physical
  render target and need a separate resolve), so D3D12 VRS cannot be mapped faithfully.
- Parallel encoding with frame generation (open work 5) checked first: with ANR 2x (63.2 shown / 31.6 real) and 3x
  (88.1 / 29.4) the game's threads wait for the GPU ~980 ms of every second (fence waits, 2.05 ms each), and the
  game never waits for the frame generation thread (0.0-0.1 ms). GPU-bound with FG too: parallel encoding would
  not raise fps here. Not built.

## 2026-12-02: experimental ANE refiner (option 4), first round
- MLX 0.29.3 + numpy in `~/projects/protium-release/testkit/venv` (user approved the download).
- Data: 41 native 1728x1117 E33 frames from different camera angles (keysend `mouse:` turns, `w` walks).
- Net: the 29.5k-param "big" layout from the ANE probe. Training 3,000 steps (96x96 patches, batch 16): 4.3 min.
  Held-out L1 vs bilinear-from-58.8 %: 0.0193 vs 0.0268 (first degradation), 0.0211 vs 0.0280 (sharpened + grain).
- On a real MetalFX Balanced frame (ANE, 20.5-21.5 ms): both models over-sharpen (oil-paint look on foliage and
  cloth); at 30-50 % strength still not better than CleanSR. The synthetic inputs are much softer than MetalFX's
  output, so the net learns to add far too much detail.
- Next: real (MetalFX output, native) pairs. `tools/sr/mfxpairs.mm` feeds jittered low-res renders of a native frame
  through `MTLFXTemporalScaler` with zero motion; its output is still too dark and blurry (wrong inputs to fix).
  Tools in `tools/sr/` (no weights in git).

## 2026-12-02: tearing, Mission Control freeze, frame latency, pacing.mm
- Tearing with the game's VSync off (native and 2x/3x at ~30 fps, user report): the present set
  `displaySyncEnabled = (sync_interval > 0)`, so VSync off tore in direct-to-display. Now always display-synced
  (`D3D12MTL_ALLOW_TEARING=1` / `-dxm-allow-tearing` for the old behaviour).
- 5-6 s freeze after Mission Control (swipe up) and choosing the game again (user report; the session's log was
  overwritten by test runs, so not reproduced). Likely CAMetalLayer waiting for drawables of an invisible window
  (`nextDrawable` times out after 1 s, frame generation asks for 2-3 a frame). Now an
  `NSWindowDidChangeOcclusionStateNotification` observer marks the window hidden, presents skip drawables like an
  inactive app's, and every `nextDrawable` over 200 ms is logged with the app/window state. To confirm by the player.
- Frame latency limit `D3D12MTL_MAX_FRAME_LATENCY` (live): E33 fps 34.8 (off) / 35.6 (1) / 35.8 (2), i.e. no cost.
  Measured queue: ~1.8 presented frames unfinished at each present (the current one included) with or without the
  limit: Unreal's RHI already keeps only ~0.8 frame ahead; limit 1 waits ~2 ms a frame. Opt-in `-dxm-low-latency`.
- Shader warm-up (option 3) not built: a session has ~5,000 pipelines, all from the disk cache, Metal compiles them
  in 7.1 s total in the background and only ~19 are not ready in time; the long frames are loading screens.
- `src/backend/pacing.mm` (new): app/window state, display sync, the latency limit and the capture guard moved out
  of present.mm (889 lines now).

## 2026-12-02: Tessera-macos: one Steam tool for every API; M2-M6; HUD
- Renamed to Tessera-macos (the user's choice). One tool `tessera-macos` (mode `auto`): `detect_api.py` reads the PE
  import table of the game's executables plus the DLL names in their bytes (UE loads its RHI modules at run time);
  E33, Lies of P and Cyberpunk come out `dx12`, their small launchers `unknown` (the tool also scans the four largest
  .exe in the game folder). dx12 -> runtime-d3d12mtl (ours); dx11/vulkan/dx9/unknown -> Protium's runtime (DXMT,
  KosmicKrisp, wined3d) with `-dx11` only for Unreal games. UE4 games on D3D12 get `-dx12` (Lies of P needed it by
  hand). A D3D12 start that exits non-zero within 30 s writes `dx11` to `<prefix>/tessera-api`. Our patched winemac.so
  (mouselook, no Vulkan) stays in our runtime only, so Vulkan games use Protium's own.
- GPU families: detection loop up to Apple12 (M6 and later); 64-bit atomic emulation now below Apple9 (M2 has 64-bit
  atomics on buffers only; Nanite's are on a 64-bit texture). Not testable here (M1 Pro only).
- HUD: CPU/GPU clock and power lines hidden (the user's choice); `D3D12MTL_HUD_POWER=1` brings them back; HUD line ids
  `io.github.tessera-macos.*`.

## 2026-12-02: DXM-CleanSR-v4 (no CNN) is the default

Offline kit: `~/projects/protium-release/testkit/sr` (`mfxpairs` makes 32-frame Halton-jittered, point-sampled
MetalFX outputs plus native ground truth in `runs/pairsN`; `cleansr_eval <dir> <strength> <metal> ` with env
`KERNEL`, `CRISP`, `EDGE` gives PSNR in linear light). MetalFX alone: 31.73 dB.

| variant | ΔPSNR |
|---|---|
| v3 as shipped (CNN 0.8, tanh soft clamp, edge AA, crisp 0.24) | −0.86 |
| v3 at 0.4 / 0.2 | −0.38 / −0.36 |
| no tanh clamp, no edge AA, crisp 0.24, CNN 0.2 | +1.10 |
| same, crisp 1.0, CNN 0 | +2.95 |
| crisp 0.8 / 1.3 | +2.63 / +2.93 |
| crisp 1.0 + hard clamp ±0 / ±0.25 / ±0.5 range | +1.35 / +2.76 / +2.94 |
| crisp 1.0, no stipple denoise | +3.02 (static pairs have no VSM stipple; kept) |
| edge AA 1.0 on top | +2.89 |
| CNN 0.8 with the new landing | −2.73 |

So the tanh clamp towards the range midpoint and the tangent AA flattened detail, and the CNN residual never helped.
New default `dxm_clean_sr_v4`: tile + tent, landing only, `CRISP=1.0`, clamp ±0.5 range, edge AA 0; 0.84 ms vs
1.68 ms offline. Live switches: `D3D12MTL_MFX_SR`, `D3D12MTL_MFX_CRISP`, `D3D12MTL_MFX_EDGE_AA`, `D3D12MTL_MFX_CNN`
(default now 0; >0 runs v3 with reuse). Tool: `-dxm-no-sr` (old `-dxm-no-cnn`), `-dxm-sr-crisp=N`; UE
`r.Tonemapper.Sharpen` default 0 with DXM-SR (the pass runs before the tonemapper, so the two sharpenings stacked).

E33 greenhouse, one session, live A/B 25 s each, Sharpen 0: off 35.0 / 34.7, v4 34.5 / 34.5, v3 (CNN 0.8, crisp 0.24,
edge AA 1, new clamp) 33.9. 0 GPU errors. Crops (`docs/img/cmp_sr_v4_*.jpg`): v4 crisper than off without halos;
the v3 CNN looks crunchy with jagged edges. Caveat: offline pairs are static LDR; watch for shimmer in motion.

## 2026-12-02: DXM-SR v5, our own trained CNN (default)

Data: 121 native-resolution E33 frames from a new capture (`tools/sr/capture.sh`, QM=0, DXM-SR off, turns and walks),
each made into MetalFX pairs at 58.8 % with 32 and 8 accumulated Halton frames (`mkpairs.sh`, point-sampled, jitter
sign −1). v4 outputs dumped as fp16 (`cleansr_eval` `DUMPDIR`) and used as the base. `train5.py`: MLX, residual dv on the
v4 output's mu-law luma, loss MSE in sRGB vs native, 32×64² crops, Adam 2e-3 cosine, 6000 steps (~3 min).
Validation: the earlier capture session (pairsN, 41 frames), never trained on.

| model (MAC/px) | held-out ΔPSNR vs v4 |
|---|---|
| sep8, head zero-init | +0.005 (no gradient into the body: zero head; fixed with 0.05× init) |
| full8 (~1400) | +3.86 (trained on pairsN split, optimistic) |
| sep8 (~430) | +3.92 (same split) |
| sep16 | +4.22 (same split) |
| full16 (~5000) | +4.14 (same split) |
| **sep8 on the new capture → pairsN** | **+3.04** (shader: 37.79 dB vs MetalFX 31.73, v4 34.67) |

A global affine fit in mu-law gains +0.005 dB, so the gain is spatial detail, not a brightness bias. On 4-frame
(unconverged) pairs v5 is still above v4 (+0.99 vs +0.65 over MetalFX). The Metal kernel matches MLX to 0.02 dB.
E33 live A/B (25 s each, heat drift during the run): off 34.8/32.5, v4 34.1/34.5, v5 33.6/32.7, 0 GPU errors.
Crops: v5 clearly resolves the railing pattern, rock texture and far boats with no halos.
Next: cheaper kernel (1.78 ms offline vs 0.81 for v4; threadgroup memory 13 KB), temporal-stability loss, data from
more scenes and Lies of P.

## 2026-12-02 — DXM-SR v6: motion-aware CNN (study after reading how PSSR 2 / FSR 4 work)

PSSR 2 (PS5 Pro, 2026) is FSR 4's network re-implemented in INT8 (FSR 4 uses FP8); Sony's aim is a "fully fused"
net that stays on chip. INT8 is no help on M1 (no int8 dot products), so the study stayed with our fp16 net that already
runs fused in threadgroup memory, and asked what limits it.

- Error budget (41 held-out still frames, v4 output): replacing luma with native's → 45.8 dB (v4 34.3); replacing
  chroma → +0.5 dB. Luma-only output is right.
- Capacity, still frames, 3000 steps, same split (seed noise ~0.4 dB): sep8 +3.5/+3.9, sep8x3 +4.0, sep16 +4.2,
  dilated sep8x3d +3.4, sep8x4d did not train, sep12x3d +3.7, sep16x3d +3.8. Little left from size alone.
- **Moving camera.** New pair generator `tools/sr/mfxpairs2.mm` (+ `mkmotion.py`): the native frame seen through an
  analytic camera pan (1–16 native px/frame, mostly horizontal) or zoom (0.5–2 %/frame), with exact motion vectors
  (prev − cur, render px; the other sign costs MetalFX 4 dB) into `MTLFXTemporalScaler`; crops to the region valid in
  every frame. On these, MetalFX drops from 31.7 to 27.7 dB and **v5 only adds +1.2 dB** (vs +6.1 still): v5 learned
  still-frame detail.
- Training on static + moving pairs (`train5.py`, val = held-out still | held-out moving, gain over v4):
  sep8 +1.86 | +0.70; **sep8m** (motion magnitude input) +2.76 | +0.82; sep8x3m +2.19 | +0.85. With the last low-res
  frame as input as well (as FSR 4 / PSSR see the current samples): sep8ml — | +0.95, sep16m +3.18 | +1.00,
  sep16ml — | +1.32. The last frame and width help in motion, but the 16-channel net costs ~3× the CNN (~−7 % fps).
- Shipped **v6 = sep8m**, 12k steps on 2×121 moving + 40 static pairs. Shader `dxm_clean_sr_v6`, matches MLX exactly
  (30.274 dB both). Held-out: still +6.23 dB over MetalFX (v5 +6.06), moving +1.93 (v5 +1.55); 26 moving frames
  +1.57 (v5 +1.17), v6 better on 24 of 26. Offline 1.93 ms vs v5 1.61 (motion read once per 2×2 px; per pixel it was
  +0.4 ms in game). E33 live A/B, one session: v5 33.4 / 32.6, v6 33.3 / 33.1, v4 34.2, off 32.5 fps (heat drift);
  pass profile 1.55 (v6) vs 1.14 ms (v5). 0 GPU errors. Default; `D3D12MTL_MFX_NN_VER=5` / `-dxm-nn-ver=5` for v5.
- Side note: `m4_atomic64` failed 2 of 3 runs while MLX training loaded the GPU, passed when idle (pre-existing timing
  sensitivity of the emulated 64-bit max test, not this change).
- Next steps if more quality is wanted: real game motion data (disocclusions; the synthetic pans have none), a
  16-channel net once the GPU has headroom, a temporal-stability loss.

## 2026-12-02 — E33 "does not start": Protium.app had vanished

Steam launches ended at once with status 127 (`steam-tool.log`): `~/projects/protium-release/Protium.app` (0.6.1)
was gone, removed between 19:58 and 20:11 by nothing in our scripts (`Protium-0.4.1.app` too; /Applications still
has the untouched 0.4.1). Restored with `ditto` from `dl/0.6.1/Protium-0.6.1.dmg`; E33 presents again in 10 s.
The Steam tool now logs an ERROR line and shows an alert when Protium.app is missing, instead of a silent 127.

## 2026-12-02 — Frozen after Cmd+Tab (the user's report): present watchdog, presents on their own queue

- The user's log (Steam, ANR 2x FG, display captured): Cmd+Tab away ~9.6 s and back, the game paused itself (8 draws a
  frame, FG "Inactive"), `ANR frame generation: present queue did not finish in 0.5 s`, then
  `GPU error ... MTL4CommandQueueErrorTimeout (1) ... GPU time 3.998 s` on a game command buffer and every later one
  failed (0.000 s each): frozen for good. With FG off the normal present path did `waitForDrawable` on the **game**
  queue; a drawable macOS did not hand back stalled it past Metal's timeout.
- Not reproduced with the test hooks (`D3D12MTL_TEST_CMDTAB` 1/2/3, display captured or not, Finder activated by
  AppleScript, Esc menu): none makes Wine/the game lose focus as a real Cmd+Tab does (FG kept running). System
  Events key presses timed out (no automation permission).
- Fix: presents on their own queue by default (`D3D12MTL_PRESENT_QUEUE`, now default 1; measured equal before:
  36.26 vs 36.24, today with ANR 2x 61.5 vs 60.9 fps). The game queue only waits on the present queue's shared
  event, and a **present watchdog** thread (`d3d12mtl.present_watchdog`, 4 Hz) signals that event from the CPU
  when the present queue makes no progress for 1 s, then the next present starts a new queue (the stuck one is
  kept alive in `pq_graveyard`). A stuck drawable can now cost a second of display, not the game.
- Test: `D3D12MTL_TEST_PQ_STALL=N` makes present N wait for an event nobody signals; `make -f x64.mk test` runs
  `m1c_window` with it (watchdog fires after 1.0 s, 300/300 frames complete, 0 GPU errors). E33 with ANR 2x,
  display captured, simulated Cmd+Tab: 0 GPU errors.

## 2026-12-02: grain on hair while walking (the user's video) → DXM-SR back to v5
- Symptom: walking in E33 (50 % render scale, MetalFX + DXM-SR v6), many 1-px horizontal dashes on hair and the face.
- Metric (`streak`, scratch tool): over a 200×160 crop of hair + face, the ratio of the mean |vertical 2nd difference| to the
  mean |horizontal 2nd difference| of luma, plus mean max(0, |d2y| − |d2x|). One screenshot per live variant while
  strafing (`e33shot.sh` with `SH_<variant>='KS hold:a|d:13000 &'`, `WIN=10`). Single frames vary with the walk phase,
  so each variant was taken 2–4 times and compared with the same view.

| variant | streak ratio |
|---|---|
| AMD FSR 3.1 (game's own DLL) | 1.18 |
| DXM-SR off / v4 (no CNN) | 1.24–1.53 / 1.29–1.43 |
| **v5** | **1.14–1.36** |
| v6 (was default) | 1.48–1.99 |

- In one session with the same view: CRISP=0 NN=1 (v6) streak energy 20.0 against 8.1 with DXM-SR off. The detail gain alone
  adds little (7.9). v6's motion input is the cause: its moving training pairs are analytic pans of native frames, where
  MetalFX is only blurrier, so it learned "moving → sharpen harder"; in the game the moving MetalFX output also carries the
  dither noise of hair cards, which it sharpened into dashes. **Default `D3D12MTL_MFX_NN_VER` is 5 again**; v6 stays
  behind `-dxm-nn-ver=6`. Making v6 safe needs moving pairs captured in the game (with the dither noise).
- Tried and rejected on the way (not kept):
  - Motion-vector dilation before MetalFX (each pixel takes the motion of the nearest depth in 3×3, as FSR does): ratio
    the same with and without (v5: 1.22/1.27 on, 1.14/1.36 off).
  - A destreak step in the landing: damp the detail gain / CNN residual where a moving pixel is a vertical but not a
    horizontal extremum. −0.28 dB on moving pairs, no visible gain; detecting it without the motion gate cost 1.9–4 dB on
    still frames (it hits every thin horizontal line).
  - Jitter Y sign (`D3D12MTL_MFX_JY=-1`): no change; X flipped made it worse (2.11), so the axes are right.
- `docs/img/cmp_sr_hair_walk.jpg`: v6 vs v5 vs FSR 3.1 while strafing.

## 2026-12-02 (night): less grain with FSR 4.1.2 as the yardstick; ANR ghosting check
- Yardstick: FSR 4.1.2 Lite exact (`fsr4-cyboman` build) in E33, ~11 fps, same save and views. Metrics on screenshots
  (scratch `imgcmp`): sharpness (Laplacian variance), grain (mean |luma − 3×3 median|), streak ratio.
- Native E33 frames are themselves gritty and offline v5 reproduces native well; FSR 4 is much smoother than native.
  In game at 50 % scale (864×559 → 1728×1117) the frames carry per-pixel render noise (dithered foliage and hair,
  stochastic shadows/GI) that the training pairs never had, and v5 sharpened it. Still foliage crop, grain: FSR 4 3.61,
  MetalFX alone 4.25, v5 (CRISP 1) 9–10; with the CNN alone (CRISP 0) 7.3, so most of it is the CNN.
- Fix: `tools/sr/mfxpairs.mm NOISE=a` multiplies each low-res pixel by (1 + a·u), u uniform in [−1, 1], new per pixel
  and frame. Pairs at a = 0.15/0.2/0.25/0.3, scale 0.588 and 0.5, 8–32 accumulated frames; `train5.py sep8` (12k steps).
  Held-out noisy pairs (a = 0.2, scale 0.5): 33.73 dB vs v4 31.72 (+2.0).
- In game (grid of live variants, same view):

| variant | still crop grain | full-frame grain / sharpness / streak |
|---|---|---|
| FSR 4.1.2 | 3.61 | 2.82 / 761 / 1.39 |
| MetalFX alone | 4.25 | |
| old v5, CRISP 1 | 9.3–10.0 | |
| v5n (noise), CRISP 1 | 7.05 | 5.47 / 3554 / 1.43 |
| v5n2 (2nd noise run), CRISP 1 | 6.88 | 5.34 / 3328 / 1.53 |
| **v5n, CRISP 0.5 (new default)** | **6.03** | 4.56 / 2595 / 1.45 |
| v5n2, CRISP 0.5 | 5.41 | 4.29 / 2279 / 1.56 |

  Walking (strafe) face crop: v5 5.07, v5n 3.80, FSR 4 3.19. Walking full frame streak: v5n 1.45, v5n2 1.60, FSR 4
  1.40, so v5n2 was dropped. New defaults: noise-trained weights (`D3D12MTL_MFX_NN_W`, default 1; 0 = old weights) and
  `D3D12MTL_MFX_CRISP` 0.5. Still sharper than FSR 4 (which is softer than native), with about half the extra grain of
  old v5. `docs/img/cmp_sr_v5n_fsr4.jpg`: top FSR 4.1.2 / v5n / v5n2, bottom MetalFX alone / v5n CRISP 0.5 / v5n2 CRISP 0.5.
- Rejected: a checker (Nyquist) remover after the CNN (`D3D12MTL_MFX_CLEAN=k`, kept, default 0): removes the checker
  but leaves row streaks and costs PSNR; a coherence-gated variant had no effect.
- ANR ghosting (`anr_ab.sh`, ANR 2x, camera turn by `keysend mouse:6000:0:750` and strafing): generated frames match
  the real frames around the character's silhouette and foliage, no trails seen; network scale 0.8 vs 1 looks the same
  (turning: 27.4 vs 23.7 rendered fps). The blotchy jacket highlights while turning are in the real frames too
  (MetalFX in fast motion), not frame generation. 0 GPU errors.

## 2026-12-03: Cyberpunk 2077 in game (black frame fixed, markers batched)
- **Black frame:** every frame of Cyberpunk was black (menus and game). Its post-process tiling: a classifier CS
  (`h:87e161f9ebf460e9`, 8×8 threads over a 108×70 R8 tile mask) counts tiles with `InterlockedAdd` into a 24-byte
  `RWBuffer<uint>` (R32_UINT view, 6 elements), which two ExecuteIndirect tile shaders use as their dispatch
  arguments; they write the final RGBA8 target. A typed view is a Metal texture buffer of width `16k + elem_off`
  and the DXIL patch (`dxil_fix_typed_offsets`, only with libdxcompiler) adds `width & 15` to every index. A buffer
  smaller than 16 elements got k = 0, width = 6: every index moved by 6, the counts went past the end, the indirect
  dispatches were empty. Fix: every buffer gets a 256-byte tail (`kTypedViewTail`, room for the 15 extra elements of
  a 16-byte format), so the view is always `16 + elem_off` wide; views that still do not fit are logged.
  Test: `m3_indirect` "tile counts through a typed UAV of the argument buffer", now also run with
  `D3D12MTL_DXCOMPILER_PATH` (without DXC the patch is off, and the test passed before the fix).
  Ruled out on the way (cpbisect): sync-all, late vertex, sync PSO, no deferred clears, list merge, EI batching.
- Debug switches added (all env-gated): `D3D12MTL_LOG_EI` (ExecuteIndirect args/count buffers, WriteBufferImmediate,
  small CopyBufferRegion, buffer UAV clears), `D3D12MTL_TRACE_TEX=<substring>` (draws/dispatches binding a texture),
  `D3D12MTL_LOG_TEXTURES` (render targets, creation/destruction), `D3D12MTL_PEEK_TEX` (peek only some textures,
  `_` = space), `D3D12MTL_TRACE_ROWS` (constant buffer rows for `D3D12MTL_TRACE_PS`), `D3D12MTL_EI_STATS` dumps the
  last 30 EI records per queue in the profile report.
- **Markers:** Cyberpunk writes ~460 `WriteBufferImmediate` markers a frame (crash breadcrumbs). Each ended the open
  encoder (splitting render passes) and made its own compute encoder. Now they are collected and written by one
  `write_immediate` dispatch inside the open compute encoder, the next compute encoder, or at the end of the submit
  (a render pass that continues into the next list keeps them pending). Bar of the first Streetkid scene, same view:
  **19–20 → 30.5 fps** (FSR 2 Performance, Low, 1728×1117, not through the Steam tool); markers 465 encoders → 122
  flushes a frame. `m3_compat` checks markers around a copy.
- New Game: title → New Game → Regular Start → Normal → Streetkid → body → appearance → attributes → confirm reaches
  the first scene and gameplay (`testkit/cpnew.sh`; with a save the first menu item is Continue). `keysend` now finds
  Cyberpunk's window (`W2ViewportClass`) and has `click:X:Y` (client pixels; it also sends small relative moves, the
  game's menus ignore a bare `SetCursorPos`).
- Open: the bathroom mirror of the first scene shows no reflection (dark glass with streaks). `D3D12MTL_PEEK_DIR`
  hung the game there (render thread stuck on a queue lock while the peeked frame was written; Cyberpunk's own
  watchdog/error reporter is running) — use screenshots / traces instead for it.
- Remaining encoders a frame in the bar: render passes ~140, clear RTV ~60, compute ~80. GPU ~85–89 % busy.
- **Cyberpunk upscalers / frame generation (2026-12-03):** the game offers only Off / FSR 2.1 / XeSS 2.0 upscaling here,
  also as vendor AMD and also with AMD's own FFX DLLs back in place, so MetalFX upscaling through the FFX DLL never
  runs (the game only asks versions, never creates an upscale context). Its "AMD FSR 3.1 Frame Generation" (game
  restart needed) goes through `amd_fidelityfx_loader_dx12.dll` to our framegeneration DLL: ANR 2x in the bar
  55.6–57.5 fps shown (27.8–28.8 rendered, 30.5 without FG); walking + turning 49.6 shown, no visible artefacts
  apart from a slight double image of the quest text. The Steam tool now finds the game exe for non-Unreal games
  (largest .exe next to the FFX DLLs: `bin/x64/Cyberpunk2077.exe`) for mouselook and the DLL swap; the AMD vendor ID
  stays Unreal-only (Cyberpunk ships `amd_ags_x64.dll` and offers FSR FG on any vendor).
- **XeSS → MetalFX (`src/xess_metalfx`, 2026-12-03):** Cyberpunk has no FSR 3.1 *upscaling* (FSR 2.1 is compiled into
  the exe; FSR 3.1 is frame generation only; reports for patch 2.3 say the same), so the FFX DLL never upscales there.
  It imports 9 functions from `libxess.dll` (CreateContext, Init, Execute, GetInputResolution, GetVersion,
  IsOptimalDriver, SetVelocityScale, SetContextParameterF, DestroyContext). Our `libxess.dll` records the same
  d3d12mtl MetalFX command as the FFX DLL (MetalFX + DXM-SR); the Steam tool swaps it in (original kept as `.orig`).
  Cyberpunk inits with flags 0x1e (inverted depth, exposure texture, responsive mask, NDC velocity) and velocity
  scale (2, −2); NDC → pixels is ×(w/2, −h/2). XeSS Balanced = 864×559 → 1728×1117 (same input as FSR 2.1
  Performance). Still frames sharp and clean; while turning fast, characters just uncovered show blocky patches
  for a frame (MetalFX history rejection). With ANR 2x: 56.9 fps shown (28.4 rendered), as with FSR 2.1.
  `xessSetContextParameterF` gets odd parameter ids (values 0.4, 380, 0.88): ignored.
- Debug tools: `D3D12MTL_CAPTURE_DIR` and `D3D12MTL_PEEK_DIR` now run before the frame-generation branch of present
  (they never triggered with FG on). Peek no longer waits for passes of unsubmitted work while holding the queue
  lock (that was the hang), and reads back on its own thread (a long present stall made Cyberpunk break into its
  debugger, `int 3` in its watchdog); `D3D12MTL_PEEK_MINW` sets the thumbnail width threshold (full-size below 640).
  `D3D12MTL_LOG_TEXTURES=N` logs textures at least N wide. A full Metal capture (3 GB) of the mirror scene also
  tripped that watchdog.
- Mirror (open): new textures appear with the bathroom scene: 604×391 R11G11B10 (RT) and a 302×195 set (R8_UINT,
  R16_FLOAT RTs, R32_FLOAT and R16G16_FLOAT UAVs), ≈0.35/0.7 of the render size — likely the mirror's view. Next:
  peek the scene (now safe) to see whether these passes render anything.
- Automated runs stop working when the Mac locks its screen (`loginwindow` frontmost): the game is never active and
  presents are skipped by the Cmd+Tab guard (no fps lines).
- **Peek hang, real cause (2026-12-03):** with `D3D12MTL_PEEK_DIR` the game froze, then its watchdog broke into the
  debugger. `D3D12MTL_FAULT_LOG=1` (new: logs SIGSEGV/SIGBUS/SIGTRAP/SIGILL with d3d12.so on the stack) showed
  `objc_retain` faulting in `peek_uav`: the frontend's peek tables (`dbg_srvs` / `dbg_uavs`, view id → texture
  handle) kept handles of destroyed textures, and reused view ids pointed peek at freed objects. Wine turns a fault
  inside a unix call into an error returned to the PE side, so `queue_submit` returned **holding the queue lock**
  and the next signal waited forever (no crash, no trace). Fixed: `dbg_forget_texture` at resource destruction.
  The queue lock is now a `QueueMutex` that logs its holder (thread, call site) after 3 s of waiting
  ("queue lock ... held for 3.0 s by thread ... from d3d12.so+0x...") — that line is what found it.
  Peek also takes `@w=LO-HI` in the trigger file / `D3D12MTL_PEEK_ONLY` (passes LO..HI wide).
- **Cyberpunk mirror (still open):** the mirror's own view renders correctly: a ~383×273 (393×273 in another run)
  scene view with G-buffer, lighting and post, whose final HDR target shows V (thumbnails in the peek runs). The
  main view never shows it: the mirror area of the main HDR target is dark, and a later full-screen-ish pass draws
  black there. Not the cause: placed-resource aliasing (`D3D12MTL_HEAP_ALIAS=1`: still black), missing barriers
  (`D3D12MTL_SYNC_ALL=1`: still black, 0 GPU errors). Next: find the main-view draw that samples the mirror view
  (PSO ids change between runs; needs a stable shader hash in peek names) and check its shader translation.
- **Cyberpunk mirror fixed (2026-12-03): dual-source blending with no second output.** The reflection was there all
  along; the mirror's glass/dirt layer drawn over it (PS `h:62fdf17aff901ffa`, found by skipping each main-view
  pixel shader in turn with the new live `D3D12MTL_SKIP_FILE` and measuring the mirror area) blends
  `src + dst * SRC1_COLOR` (alpha: `ONE / INV_SRC_ALPHA`) with three render targets (RT1 null) and a pixel shader
  that declares SV_Target1 but never writes it. Metal cannot do dual-source blending with several attachments, nor
  with a function lacking the second output ("required for blending"); our fallback replaced the Source1 factors by
  their Source0 twins, so the reflection was multiplied by the dark glass colour. Missing source 1 now reads as 1
  (Source1 → One, OneMinusSource1 → Zero, `fallback_source1` in `shader.mm`; `D3D12MTL_DUAL_SRC1_MISSING=src0`
  restores the twins). 88 Cyberpunk pipelines take this path. `m4_dualsrc` tests it (0.75 grey; the twins give 0.375).
- **D3D12 logic ops emulated (same hunt, not the mirror's cause):** Cyberpunk XORs a flat uint into an R8_UINT mask
  (`LogicOp XOR`, write mask R) in both the mirror view and the main view; Metal has no logic ops and wrote the value
  as is. The pixel shader's SV_Target stores (i32/u32 elements, SM 6.0–6.5) are now rewritten through DXC
  (`dxil_emulate_logic_ops`, `dxil_patch.cpp`): the target is read with a `Texture2D<uint>` SRV in register space
  `kLogicOpSpace` that MSC turns into framebuffer fetch (`IRCompilerSetFramebufferFetchResourceSpace`), and
  `op(value, target)` is stored (all 16 D3D12 ops). `m4_logicop`: two overlapping rectangles XOR 4 and 6 → 4, 2, 6
  (was 4, 6, 6). `D3D12MTL_LOGIC_OPS=0` turns it off; the shader cache key carries the ops.
- New debug tools from this hunt: graphics PSO names end in ` h:<FNV-1a of the PS>` (stable across runs, unlike
  `#ids`; usable in `D3D12MTL_DUMP_MATCH`, `D3D12MTL_SKIP`, peek filters); `D3D12MTL_SKIP_FILE=<file>` (the skip list
  read live); `D3D12MTL_DUMP_DIR` also logs each dumped PSO's blend state; `D3D12MTL_TRACE_TEX_N` (descriptors scanned
  per table) and `D3D12MTL_TRACE_TEX_ARM=<Windows path>` (scan only while the file exists; deep scans run at 0.2 fps);
  `D3D12MTL_TRACE_TEX` also logs texture copies; peek reads R8_UINT targets. A deep descriptor scan is useless on
  Cyberpunk: its bindless tables hold every texture, so presence in a table says nothing about use.
- **E33 not slowed by the Cyberpunk work (2026-12-03):** greenhouse save, standing, 3 × 30 s windows each, same
  settings: build `a894b7d` (before Cyberpunk) 33.5 / 33.5 / 33.3 fps, current build 33.7 / 33.6 / 33.5 fps (same within
  noise). The queue lock from the peek fix polled every 200 µs when contended; it is now a `std::timed_mutex` (waiters
  wake at once, the holder is still logged after 3 s).

## 2026-12-03: SPAN (Swift Parameter-free Attention Network) tried, not adopted
The user's spec: replace MetalFX with SPAN (Wan et al. 2024: conv3x3 head, SPAB blocks of 3 conv3x3 with
`(out3 + x) * (sigmoid(out3) - 0.5)` parameter-free attention, conv + PixelShuffle, bilinear global skip), fp16 on the
Neural Engine through Core ML. Measured both ways it could fit.
- **(A) SPAN instead of MetalFX** (`tools/sr/span_sisr.py`): single-frame 2x from the native frame point-sampled at 50 %
  (121 frames of cap2 for training, the 41 held-out pairsN frames for scoring, MetalFX 50 % output of the same frames).
  | | PSNR vs native |
  |---|---|
  | bilinear | 24.92 dB |
  | SPAN C=16, 4 blocks (30k params), 6000 steps | 26.22 dB |
  | SPAN C=48, 6 blocks (381k params, the spec's size), 4000 steps | 26.21 dB |
  | **MetalFX temporal, 50 %** | **30.88 dB** |
  A 12x bigger net gains nothing: one frame does not hold the detail; MetalFX gathers it from many jittered frames
  (and anti-aliases). A spatial upscaler cannot replace a temporal one in a game, whatever its size.
- **Neural Engine** (`tests/bench/ane`, `mkmodel.py H W span C L`, input 864x558, body only, no copies/PixelShuffle):
  SPAN C=16 L=4 14.0 ms, C=48 L=6 81 ms (Core ML GPU 61 / 172 ms while MLX training ran; CPU 183 / 789 ms). Plus the
  ANE costs found before (layout copies, sync, one frame of latency).
- **(B) SPAN body as the DXM-SR residual after MetalFX + v4** (`train5.py spanCxL`, same data/steps as sep8 = v5's net,
  pC32+pC8 → pairsN, 4000 steps):
  | net | MAC/px | held-out | vs v4 |
  |---|---|---|---|
  | sep8 (v5) | ~390 | 37.21 dB | +2.55 |
  | span8x1 | ~1840 | 37.32 dB | +2.66 |
  | span16x1 | ~7140 | 37.63 dB | +2.97 |
  | span8x2 | ~3590 | 37.68 dB | +3.03 |
  +0.1 to +0.5 dB for 5-18x the arithmetic, plus a wider halo (7 px for 2 blocks against 3) in the 16x16-tile
  kernel. Estimated from v5's fused kernel (1.1-1.8 ms): ~5-15 ms a frame on M1 Pro, i.e. -15 to -30 % fps at 30 fps.
  (MLX timings of these small nets are bandwidth-bound and do not rank them; no Metal kernel written.) Same finding as
  the earlier 16-channel / 3-block runs, and bigger nets sharpened dithered noise into grain in game.
- Verdict: not adopted. MetalFX stays the upscaler and v5 the residual; the open levers are temporal (moving pairs from
  the game, stability loss), not a bigger spatial net.
