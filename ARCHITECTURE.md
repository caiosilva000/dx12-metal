# Architecture: Direct3D 12 → Metal 4 for Wine on Apple Silicon

Status (2026-11-26): **M1 done** — M1a (native), M1b (Wine, aarch64 PE) and M1c (window via
DXGI) pass; see docs/NOTES.md. Originally written after studying DXMT `faa73e4a` and Protium
`84dd384a`. Deviation from the proposal: M1c uses **our own minimal dxgi.dll** instead of
DXMT's (DXMT's needs Xcode's metal compiler + LLVM 15; its swap-chain interface is internal). Statements marked
*(verified)* were checked in code, SDK headers or by running something; the rest is design.

## 1. What we replace

```
today (Protium):  game.exe (x86-64, FEX) → d3d12.dll (vkd3d-proton, ARM64EC)
                    → winevulkan → KosmicKrisp (Mesa Vulkan) → Metal 4
goal:             game.exe (x86-64, FEX) → d3d12.dll (ours, ARM64EC)
                    → one unix call per submit → d3d12mtl.so (arm64, Metal 4)
```

Removed layers: vkd3d-proton's D3D12→Vulkan translation, the DXIL→SPIR-V→MSL double shader
translation, winevulkan's PE↔unix thunk per Vulkan call, and Mesa's Vulkan→Metal translation.

## 2. What DXMT teaches us *(verified by reading the source)*

### 2.1 The Wine ↔ Metal bridge (`src/winemetal`)

- Two halves: **`winemetal.dll`** (PE, ARM64X/x86) and **`winemetal.so`** (Mach-O arm64 "unixlib",
  ObjC, links Metal). PE code calls `__wine_unix_call(handle, code, &params)`; each exported
  `MTLxxx_yyy()` thunk in `winemetal_thunks.c` packs a params struct and makes **one unix call**
  (`UNIX_CALL(n, &params)`), dispatched to `winemetal_unix.c`.
- Metal objects cross the boundary as opaque `obj_handle_t` (uint64 = retained ObjC pointer).
- **Batching:** encoders are not driven call by call. The PE side builds a **linked list of
  fixed-layout command structs** (`struct wmtcmd_base { uint16 type; ...; next }`,
  `WMTRenderCommandSetPSO`, `...Draw`, `...MemoryBarrier`, etc. in `winemetal.h`) in its own
  memory and passes the head in **one** call: `MTLRenderCommandEncoder_encodeCommands`,
  `MTLComputeCommandEncoder_encodeCommands`, `MTLBlitCommandEncoder_encodeCommands`. The unix
  side walks the list and calls Metal. Pointers are valid on both sides because PE and unix
  code share one address space in the new Wine WoW64/unixlib model.
- Shader conversion is also behind the bridge (`airconv_thunks.c`), and there is a disk cache
  on the unix side (`unix/cache.c`).
- dxgi ↔ device coupling: DXMT's `dxgi.dll` creates swap chains by
  `pDevice->QueryInterface(IMTLSwapChainFactory)` and delegating (`dxgi_factory.cpp:113`).
  Any device (D3D11 device or D3D12 queue) that implements that interface gets DXGI for free.

### 2.2 DXMT's own D3D12 (`src/d3d12`, experimental, off by default)

- ~11k lines, built only with `-Denable_d3d12=true` (Protium passes `false`).
- Reports FL 11_1, SM 6.0, resource binding tier 2, heap tier 2.
- **Metal 3** model: `MTLCommandBuffer`, `useResource`, argument buffers. No `MTL4*` symbols.
- Descriptor heaps: a shader-visible heap is one GPU-visible `MTLBuffer` of 32-byte
  `ShaderVisibleDescriptorGPUStorage` entries (union of SRV/UAV/CBV texture/buffer forms);
  `GetGPUDescriptorHandleForHeapStart` returns that buffer's `gpuAddress`. That is the same
  bindless shape we want.
- Shaders go through `SM50Initialize` (airconv), which takes DXBC and DXIL.

### 2.3 airconv (`src/airconv`)

- DXBC and DXIL → AIR (Apple's LLVM IR flavour) using **LLVM 15**, then a hand-written
  metallib container writer. Root-signature-aware binding (`dxbc_binding_rootsig.cpp`).
- Open-source alternative to Apple's Metal Shader Converter; LGPL-2.1+.
- Heavy dependency: static LLVM 15 (Protium builds it with `build-llvm15.sh`).

### 2.4 Constraints from DXMT's policy and license

- `AGENTS.md`/`CONTRIBUTING.md`: **no AI-generated or AI-co-authored contributions.** This
  project therefore cannot live as a branch meant for upstream DXMT, and nothing written here
  should be sent there as a PR.
- LGPL-2.1+: linking or copying DXMT components is fine if our derived code keeps LGPL terms.

## 3. Proposed component layout

```
d3d12.dll        PE, ARM64X (+ i386 later). D3D12 COM objects, validation, state tracking,
                 command recording into a flat command stream. No Metal calls.
d3d12mtl.so      Mach-O arm64 unixlib. ObjC++. Owns all Metal 4 objects. Replays command
                 streams into MTL4CommandBuffers, compiles pipelines, presents.
dxgi.dll         DXMT's, unchanged (already shipped by Protium). Our ID3D12CommandQueue
                 implements IMTLSwapChainFactory so DXGI swap chains route to us.
shader backend   behind an interface in d3d12mtl.so: (A) Apple MSC libmetalirconverter, or
                 (B) DXMT airconv. Chosen at M1 time (see §6).
```

Why our own `d3d12mtl.so` instead of extending `winemetal.so`: winemetal's thunk table is
DXMT-internal ABI that changes with DXMT, and it is Metal-3 shaped. Our unixlib can still be
loaded side by side with it.

## 4. Data flow and the transition budget

Measured by Protium (`cpu_tax.c`): a syscall-class transition from an x86-64 thread costs
~220 ns because FEX toggles hardware TSO; native is ~16 ns. Rule: **no unix call during command
list recording.**

| D3D12 call | Where | Unix calls |
|---|---|---|
| `ID3D12GraphicsCommandList::*` (draws, binds, barriers) | PE: append to command stream (arena owned by the `ID3D12CommandAllocator`) | 0 |
| `CreateDescriptorHeap`, `Create*View`, `CopyDescriptors*` | PE: write descriptor entries straight into the heap's shared-storage `MTLBuffer` contents (mapped into the PE address space) | 0 per descriptor; 1 per heap creation |
| `CreateCommittedResource`, `CreatePlacedResource`, `CreateHeap` | unix: `MTLHeap`/`MTLBuffer`/`MTLTexture` + residency set add | 1 |
| `CreateGraphicsPipelineState` | unix: convert DXIL, `MTL4Compiler` async compile | 1 (+ worker threads) |
| `ExecuteCommandLists(n)` | unix: replay n streams into `MTL4CommandBuffer`s, `commit:count:` once | **1** |
| `Signal`/`Wait`/fence | unix: `MTLSharedEvent` signal/wait on `MTL4CommandQueue` | 1 |
| `ID3D12Fence::GetCompletedValue` | PE: read `MTLSharedEvent.signaledValue` cached in shared memory | 0 (target) |
| `Present` | unix: drawable + `signalDrawable` / `present` | 1 |

Encoding happens at `ExecuteCommandLists` on the calling thread at first; once correct, move
encoding to `Close()` on a worker pool (Metal 4 command buffers encode on any thread with
their own allocator) so the game thread only appends to the stream.

## 5. D3D12 → Metal 4 mapping

All Metal names below were checked in the CLT 26.2 SDK headers *(verified)*.

| D3D12 | Metal 4 |
|---|---|
| `ID3D12CommandQueue` (direct/compute/copy) | `id<MTL4CommandQueue>` (`newMTL4CommandQueue`); one per D3D12 queue |
| `ID3D12CommandAllocator` | PE arena for streams **+** a pool of `id<MTL4CommandAllocator>` (`newCommandAllocator`, `reset`) reused when the fence for its last submit completes |
| `ID3D12GraphicsCommandList` | command stream; at submit → `id<MTL4CommandBuffer>` `beginCommandBufferWithAllocator:` … `endCommandBuffer` |
| render target / DSV bind + clear | `MTL4RenderPassDescriptor`, encoder per pass; D3D's "set RT then draw" is split into passes in the unix-side replayer (pass breaks on RT change, copy, dispatch) |
| root signature | layout of a **top-level argument buffer** (root constants inline, root CBV/SRV/UAV as GPU addresses, descriptor tables as GPU addresses into heap) |
| `SetGraphicsRoot*` | write into a per-draw ring slice of the top-level AB; bind with `MTL4ArgumentTable setAddress:atIndex:` (one argument table per stage per encoder, re-pointed per draw) |
| shader-visible CBV/SRV/UAV heap | one `MTLBuffer` of descriptor entries (GPU addresses / `MTLResourceID`s + metadata), written directly from PE |
| sampler heap | same, entries hold `MTLSamplerState` `gpuResourceID` |
| resource residency | `MTLResidencySet` per device (all committed/placed resources), attached with `-[MTL4CommandQueue addResidencySet:]`; heaps added whole. Replaces Metal 3 `useResource` per draw |
| `ResourceBarrier` (transition/UAV/aliasing) | `barrierAfterStages:beforeQueueStages:visibilityOptions:` / `barrierAfterEncoderStages:…` / `barrierAfterQueueStages:…` with `MTLStages` from the D3D sync scopes; aliasing → `MTL4VisibilityOptionResourceAlias`. Layout transitions are no-ops on Apple GPUs except compression decisions (see M5) |
| `ID3D12Fence` | `MTLSharedEvent`; `-[MTL4CommandQueue signalEvent:value:]` / `waitForEvent:value:` |
| `ExecuteIndirect` | M5: `MTLIndirectCommandBuffer` + compute pre-pass, or `drawPrimitives…indirectBuffer` for simple signatures |
| mesh / amplification shaders | M5: `MTL4MeshRenderPipeline`, `drawMeshThreadgroups:` |
| PSO cache / library | `MTL4Archive`, `MTL4PipelineDataSetSerializer`; disk cache keyed by DXIL hash + root sig |

## 6. Shader path: DXIL → Metal

| | (A) Apple Metal Shader Converter | (B) DXMT airconv |
|---|---|---|
| Input | DXIL (SM 6.x) | DXBC + DXIL (SM 6.0 in DXMT's d3d12) |
| Output | metallib + reflection JSON; root-signature-shaped top-level AB layout built in | AIR → metallib |
| Maturity | used by shipping games' Metal ports | built for D3D11; DXIL path young |
| Dependency | `libmetalirconverter.dylib`, closed source, **download needs Apple ID** | static LLVM 15 (~1 h build) |
| License | **unknown until downloaded; redistribution unverified** | LGPL-2.1+ |
| Metal 4 fit | top-level AB address → `MTL4ArgumentTable setAddress:` (to verify against its headers) | we control the binding model |

Proposal: **use (A) for M1–M3 to reach a working game fast, behind a `ShaderBackend`
interface, keep (B) as the open fallback.** If the MSC license forbids redistribution, we ship
with the user supplying the dylib (like Protium's mtld3d download) or switch to (B). DXBC
(SM 5.x) shaders in D3D12 games are uncommon but exist; MSC does not take DXBC, so (B) or
DXBC→DXIL is needed eventually regardless.

## 7. M1 design: hello triangle on Metal 4

Goal: an unmodified D3D12 program (Protium's `macos/tests/d3d12_test.c` shape: device, root
signature, PSO from DXIL, clear, draw, copy to readback, map) prints the right pixel, then
the windowed version presents through DXMT's dxgi.

### M1a — native harness (no Wine), ~fastest feedback
- Build `d3d12mtl` core as a normal macOS dylib plus the D3D12 front end compiled natively
  against the Windows headers (DXMT does the same with its "native build"; it ships
  `include/native` Windows-type shims). A macOS test calls `D3D12CreateDevice` directly.
- Proves: device/queue/allocator/command list/stream replay, root signature → argument table,
  committed resources + residency set, MSC (or airconv) DXIL → metallib, render pass split,
  readback, fence.
- Shader input: the test embeds precompiled DXIL blobs (built once with DXC), so M1a needs no
  DXC at runtime.

### M1b — under Wine, aarch64 Windows test
- Same code split into `d3d12.dll` (PE ARM64X via llvm-mingw) + `d3d12mtl.so` (unixlib).
- Wine: either build Protium's Wine (`build-wine.sh`, ad-hoc signed — fine for aarch64 PE) or,
  if library validation permits, use a Protium release's Wine with our DLLs dropped in.
- Test exe built **aarch64-w64-mingw32**, so no FEX and no Developer-Program profile.

### M1c — windowed present
- Our queue implements `IMTLSwapChainFactory`; swap chain gets a `CAMetalLayer` for the HWND
  via winemac (as DXMT does) and presents with `MTL4CommandQueue` drawable signalling.

### Acceptance
- M1a/M1b: pixel matches, `MTL_DEBUG_LAYER=1` clean, zero unix calls between `Reset` and
  `Close` (counted by an instrumentation counter in `d3d12.dll`).
- M1c: `d3d12_window_test` presents N frames.

## 8. Decisions needed from you
1. ~~Project license~~ **Decided 2026-11-26: LGPL-2.1-or-later** (compatible with DXMT/Wine;
   lets us borrow DXMT code).
2. ~~Own front end vs. fork~~ **Decided 2026-11-26: own front end on Metal 4**, DXMT's d3d12 as
   reference only.
3. ~~Shader backend for M1~~ **Decided 2026-11-26: Metal Shader Converter** (airconv fallback).
4. **Toolchain installs** (Xcode, Homebrew meson/ninja, llvm-mingw in `~/projects`) — listed in
   `docs/NOTES.md`; none done without your OK.
