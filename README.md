<div align="center">

# Tessera-macos

**Native Direct3D 12 & Direct3D 11/10 → Metal 4 translation stack for Windows games on Apple Silicon.**

<p align="center">
  <a href="#2-core-subsystems"><img src="docs/img/badges/d3d12.svg" alt="Direct3D 12: Metal 4" height="22"></a>
  <a href="#2-core-subsystems"><img src="docs/img/badges/d3d11.svg" alt="Direct3D 11/10: Metal 4" height="22"></a>
  <a href="#1-system-architecture"><img src="docs/img/badges/abi.svg" alt="ABI: ARM64X + FEX" height="22"></a>
  <a href="#2-core-subsystems"><img src="docs/img/badges/upscaler.svg" alt="Upscaler: DXM-SR Next" height="22"></a>
  <a href="#2-core-subsystems"><img src="docs/img/badges/framegen.svg" alt="Frame Gen: ANR 2x / 3x" height="22"></a>
  <a href="LICENSE"><img src="docs/img/badges/license.svg" alt="License: LGPL-2.1+" height="22"></a>
</p>

[Architecture](#1-system-architecture) · [Core Subsystems](#2-core-subsystems) · [Benchmarks](#4-compatibility-and-benchmarks) · [Quick Start](#5-quick-start-and-build) · [Launch Flags](#6-controls-and-launch-flags) · [Layout & Tests](#7-repository-layout-and-tests)

🇻🇳 [Hướng dẫn tiếng Việt](docs/HUONG-DAN.md) · 📓 [Lab Notebook](docs/NOTES.md) · 🏛️ [Initial Architecture](ARCHITECTURE.md) · 🔌 [D3D11/D3D10 Layer](src/d3d11-d3d10/README.md) · 🩹 [Wine Patches](patches/README.md)

</div>

---

> [!IMPORTANT]
> **One standalone Steam Play tool — zero extra apps needed at play time.**
> `Install Tessera.command` installs Wine 11 (`ARM64EC + FEX` with hardware TSO & macOS `fsync`), the bundled Steam Play launcher, and our two native **Metal 4** backends (**`d3d12mtl`** for Direct3D 12 and **`d3d11-d3d10`** for Direct3D 11/10) — replacing `vkd3d-proton → Vulkan → MoltenVK` and Metal 3 DXMT. `Uninstall Tessera.command` cleanly removes it while keeping your saves. Built on [Protium](https://github.com/0xLeathery/protium). Experimental research project; not affiliated with Apple, Microsoft, AMD, NVIDIA, Valve, or Epic Games.

## At a Glance: Unified API Auto-Routing

Select **`Tessera-macos (D3D12 / D3D11 / Vulkan -> Metal)`** once in Steam. At launch, [`detect_api.py`](tools/steam-tool/detect_api.py) inspects the game's PE imports and dynamically loaded DLLs and picks the optimal path automatically:

| Game Graphics API | Runtime Path in Tessera-macos | Key Capabilities |
|---|---|---|
| **Direct3D 12** | Native **`d3d12mtl`** → **Metal 4** (`d3d12.dll` + `d3d12core.dll` 619 + `dxgi.dll` + `d3d12.so`) | Agility SDK 619, persistent `.mtlar` `MTL4Archive`, Enhanced Barriers, Tiled Tier 4, real `MTL4CounterHeap` GPU timestamps, opt-in DXR 1.1 Inline RayQuery, Apple7 64-bit atomic emulation, BT.2390 Display P3 HDR10, `DXM-SR Next`, `MTL4FX` RR, `DXM-FG Next v3.2` `2x/3x` |
| **Direct3D 10 / 11** | Native **`d3d11-d3d10`** → **Metal 4** (`winemetal.so`, derived from [3Shain/dxmt](https://github.com/3Shain/dxmt)) | `MTL4CommandQueue`, MRU pooled `MTL4CommandAllocator`s, shared `MTL4Compiler`, zero-stall 3-slot snap ring + GPU `waitForEvent` post-chain, stage-scoped hazard barriers (`~3.1×` faster CPU draw encode vs Metal 3); instant Metal 3 fallback (`-dxm-d3d11-metal3`) |
| **Vulkan** | **KosmicKrisp** + **`VK_LAYER_TESSERA_metal4`** | Metal 4 post-chain (`DXM-SR`, `DXM-FG Next`, BT.2390 P3 HDR10), async pipeline cache flush, P-core QoS |
| **Direct3D 8 / 9** | **WineD3D-Vulkan → KosmicKrisp → Metal 4** + **`VK_LAYER_TESSERA_metal4`** | Routes DX8/DX9 off legacy OpenGL 4.1 onto Vulkan Metal 4 by default (`-dxm-no-dx9-vulkan` / `-dxm-no-dx8-vulkan` for OpenGL) |

- **Override or auto-recover:** pass `-dxm-api=dx12|dx11|vulkan|dx9|auto` (or `-dxm-dx11`) to force a path. If a D3D12 launch crashes within `30 s`, the next launch automatically falls back to D3D11 (`<prefix>/tessera-api`).
- **Apple Silicon scaling:** detects GPU families from **Apple7 (M1)** through **Apple12**; 64-bit texture atomics are automatically emulated below Apple9 (`M1`/`M2`) and native from `M3+`. Developed and measured on **MacBook Pro 16" M1 Pro (16-core GPU, 16 GB RAM, macOS 26/27+)**.

---

## 1. System Architecture

Tessera-macos splits work cleanly across Wine's PE/Unix boundary: `ARM64X` Windows DLLs execute natively alongside `x86-64` game code running under FEX, crossing into macOS `arm64` Metal 4 unix libraries (`d3d12.so` and `winemetal.so`) with minimal per-submit overhead.

<p align="center">
  <img src="docs/img/architecture.svg" alt="Tessera-macos System Architecture" width="780">
</p>

---

## 2. Core Subsystems

### Native Metal 4 Graphics Backends

| Subsystem | Technical Design | Measured Impact / Status |
|---|---|---|
| **Direct3D 12 → Metal 4 Core** (`src/frontend/`, `src/backend/`) | Records `ID3D12GraphicsCommandList` calls into a compact binary stream on the PE side and replays into `MTL4CommandBuffer`s (`OpenBatch` cross-submit merging with `4 ms` flush cap, `D3D12_FEATURE_D3D12_OPTIONS3`). Bindless descriptor heaps map 1:1 to MSC `IRDescriptorTableEntry` buffers. Supports **Enhanced Barriers (`Barrier()`)**, **Tiled Resources Tier 4** (`MTLHeap` sparse mapping + `UpdateTileMappings`), **opt-in DXR 1.1 Inline RayQuery** (BLAS/TLAS + `-dxm-rt`), batched `resolve_queries_batch` + `D3DMTL_BARRIER_BUFFER` deferred occlusion resolves, zero-read compute UAV clears (`D3D12MTL_CLEAR_UAV_CS=2`), deferred TBDR clears, and cross-queue `zero_event` synchronization. | `0.47 µs` CPU per `ExecuteIndirect` draw (batched GPU pre-pass); `+44%` FPS after aligning `QueryVideoMemoryInfo`; `+29%` FPS from batched indirect compute runs; **`-53.6%`** CPU submit time in *Black Myth: Wukong*. |
| **Shader Pipeline & Apple7 Emulation** (`shader.mm`, `dxil_patch.cpp`) | Converts legacy `SM5` (`DXBC`) via macOS-ported `dxilconv`. Before Apple's **Metal Shader Converter (MSC)** runs, `dxil_patch.cpp` rewrites DXIL via per-thread DXC instances to: **(1)** emulate missing M1/M2 64-bit `InterlockedMax` using compact cache-staggered linear buffers (`D3D12MTL_A64_COMPACT`, `EarlyZ`, `A64_HSR`, `A64_FBF`, `A64_V2`, `VSM_EARLYZ` default on; `=0` opt-out, saving `343–391 MB` VRAM) and `3 × 32-bit` atomics; **(2)** encode sub-16B `Buffer<T>` offsets and emulated `DXGI_FORMAT_R32G32B32_{FLOAT,UINT,SINT}` (`3× R32`) views into width (`32k + (rgb32 ? 16 : 0) + off`) with hoisted `getDimensions`, branchless 1-component loads/stores, and coalesced multi-loads; **(3)** collapse SM 5 & SM 6.x pass-through Geometry Shaders (`SV_RenderTargetArrayIndex`) and 6-face cubemap projection Geometry Shaders (`OnePassPointShadowProjection`, `6×` instanced) directly into native Metal 4 Vertex Shaders; and **(4)** emulate **Stream Output** (`VS-only` & `VS + GS` with 64-bit `BufferFilledSizeLocation` writeback). Promoted fragment-only read-only bounds-check elision (`D3D12MTL_RO_NOBOUNDS=1`, `=2` all read-only stages, `=0` off) and `D3D12MTL_NO_SAMPLE_NAN0=1` (`=0` off). Real geometry-amplifying GS, tessellation, combined **`VS + HS + DS + GS + PS`** pipelines (with Metal 4 mesh/object threadgroup size hints), and D3D12 Mesh/Amplification Shaders (Tier 1) run on Metal 4 **Mesh Pipelines**. Async `PsoPool` (`8 ms` grace, `8 MB` demand-paged worker stack) + LMDB-safe `PsoArchiveState` plain-compiler split + disk cache. | Enables **UE5 Nanite** on M1 GPUs (`13 → 17.5 fps` in heavy geometry with full foliage) and full **NVIDIA HairWorks** in *The Witcher 3*, delivers **`+22.8%`** on *Expedition 33* Native AA (`-13.57 ms/f`), **`+69–73%`** on *Stellar Blade*, **`+85.8%`** on *Lies of P* Native (`17.92 → 33.3 fps` uncapped / locked `30.0 fps` paced at `sd 0.00 ms`), and **`-34.8%`** mean frame time (`HWRasterizePS -30%`, `VSMProjection -18%`) on *Black Myth: Wukong* Native Low. |
| **Direct3D 11 / 10 → Metal 4** (`src/d3d11-d3d10/`, `d3d11.mk`) | Drop-in `winemetal.so` (146 `__wine_unix_call` thunks, derived from [3Shain/dxmt](https://github.com/3Shain/dxmt), LGPL-2.1+). Implements `MTL4CommandQueue`, pooled `MTL4CommandAllocator`s, `MTL4Compiler`, `MTL4ArgumentTable` + bump buffer for `setBytes`, **stage-scoped hazard barriers** (`0` `MTLStageAll` barriers), global + transient `MTLResidencySet`s, `MTL4CounterHeap`, `MTL4PipelineDataSetSerializer`, and `MTL4FX`. [`airconv_dlopen.c`](src/d3d11-d3d10/airconv_dlopen.c) forwards all 12 `SM50*` shader-conversion calls to `winemetal.so.protium` (no LLVM 15 rebuild). Installed into both `runtime-d3d12mtl` and `runtime-stock`. | **`~3.1×` faster CPU draw encoding** at 2000 draws/frame (`1.45 ms` vs `4.58 ms` CPU encode+commit; `2.66 ms` vs `5.95 ms` wall). Instant Metal 3 fallback via `-dxm-d3d11-metal3` (`DXMT_METAL4=0`). |

### Upscaling, Ray Reconstruction & Neural Frame Generation

| Subsystem | Technical Design | Measured Impact / Status |
|---|---|---|
| **`DXM-SR Next` Hybrid Super-Resolution** (`nvngx.cpp`, `metalfx.mm`, `metalfx_cnn.inc`) | Drop-in `nvngx.dll` routes game **DLSS Super Resolution** (`Color`, `Depth`, `MotionVectors`, `Jitter`, and `DLSS.Input.Bias.Current.Color.Mask` reactive mask) to `MTL4FXTemporalScaler` followed by **`DXM-SR Next` (`V2 DeepReuse 1:2`, default)**: a 16-ch quarter-res context mini-UNet reused `1:2` across frames + full-res `MS2L-C8` temporal neural refiner with decoupled `RG11B10Float` history, free SRAM 4-direction inverse-gradient edge-AA, and 5-tap dilated reactive-mask anti-ghosting. Legacy `v5` and `v4` remain selectable live (`-dxm-sr-next=`). **Native AMD FSR and Intel XeSS DLLs run completely untouched.** | **`0.95–0.97 ms`** GPU latency at `1728×1117` (`~1.31×` faster than `v5`); **`+75%` sharper** and **`-15%` to `-29%` lower grain** than raw MetalFX across *Expedition 33* and *Cyberpunk 2077*; zero ghosting on animated holograms/chevrons. |
| **DLSS Ray Reconstruction** (`nvngx.cpp`, `metalfx.mm`) | Routes NGX `SuperSamplingDenoising` calls through Apple's **`MTL4FXTemporalDenoisedScaler`** (albedo, normals, roughness, specular/diffuse inputs). | Validated end-to-end in `m4_denoiser` with `MTL_DEBUG_LAYER=1`. |
| **`ANR FG-V.B20` `2x / 3x` Frame Gen** (`framegen.mm`, `anr_runtime.mm`, `nvapi.cpp`) | 33-dispatch packed FP16 optical-flow + frame-synthesis network running in-order on `q->mtl` (zero dual-queue contention on M1), paired with an async `USER_INTERACTIVE` presenter (`CAMetalLayer` 3-drawable cap). Driven natively by the game's **DLSS Frame Generation** (`sl.dlss_g`, `2x` & `3x` MFG via `nvngx.dll` + `nvapi64.dll`), or via `-dxm-fg` (block-matched optical flow + static-HUD preservation) for games without FG. Reversed-Z camera guard, HUD-less compositing, and live **`Option + G` / `F9`** `2x ↔ 3x` toggle with top-left Metal OSD badge. | *Expedition 33*: `~35 fps` base → **`~57 fps` (`2x`)** → **`77–99 fps` (`3x`)**; *ELDEN RING* (`-dxm-fg`): `32 fps` → **`56.8` (`2x`)** / **`79.6 fps` (`3x`)**; `0.0 ms` game-thread stall. |

### Display, Scheduling & Telemetry

| Subsystem | Technical Design | Measured Impact / Status |
|---|---|---|
| **HDR10 EDR (BT.2390 P3), Post-FX & Power/IME** (`present.mm`, `pacing.mm`, `ags.cpp`) | Decodes HDR10 PQ via **ITU-R BT.2390 Hermite EETF** directly into `kCGColorSpaceExtendedLinearDisplayP3` using real `SetHDRMetaData` MaxCLL/Mastering nits; fuses TPDF dithering, gamma/contrast/vibrance, LMS colorblind Daltonization, 33³ `.cube` 3D LUT, and aspect/integer scaling with 0 extra passes. Includes `IOPMAssertion` display sleep guard, battery EDR cap (`~1.85×`), thermal/low-battery/low-wattage USB-C charger drain guard, OBS/Moonlight `-dxm-stream-safe`, and Carbon TIS auto-ABC Vietnamese/CJK IME guard. | Wide-gamut XDR HDR with pure 0-nit blacks, 0-pass visual tuning, freeze-free `Cmd+Tab` (`BG_FPS=15` + P-core demotion), and no IME key hijacking. |
| **P-Core QoS, E-Core Compiler, UMA MRU & HUD** (`backend.mm`, `shader.mm`, `resources.mm`, `hud.mm`) | Two-tier Mach/pthread QoS steering with dead-TID pruning pins Game/Present/Submit threads to P-cores while pinning background `PsoPool` compilation (`<=4` workers on `<=16 GB`, `8 MB` stack) to E-cores (`QOS_CLASS_UTILITY`) and blacklisting shader/audio threads from P-core sweeps. Dedicated **`d3d12mtl.pso_jobs`** malloc zone + in-flight DXIL `SharedShaderBlob` interning + async `reclaim_pso_memory()` keep startup compile bursts from fragmenting `DefaultMallocZone`; reverse-MRU staging/upload pools, `128 MB` idle `MTL4CommandAllocator` cap on `<=16 GB` Macs (`256 MB` on `>16 GB`), `a64_buf`/`heap_pads` destroy burial, and macOS memory-pressure queue trimming bound 16 GB UMA usage. Unprivileged HUD adds live **1% Low FPS** and **Thermal/Power** status alongside CPU/GPU telemetry. | **`96%` P-core residency**, **`>51.5%`** queued DXIL copies eliminated (`41,579` intern hits on Wukong's `33,117`-PSO burst), `131 MB` idle allocator pool, stutter-free background shader compiles, and zero-`sudo` diagnostics (`tools/doctor.py`, `tools/cache_gc.py`). |

### Wine 11 Platform, DualSense, Modding & Optional Linux Engine

| Subsystem | Technical Design | Key Capabilities |
|---|---|---|
| **DualSense / Edge Full Stack** (`patches/dualsense/`, 16 patches + `pad_config.sh`) | Ported from [MacGameFix](https://github.com/MathiasKowoll/MacGameFix) + Tessera integration (`0017`). Shows Bluetooth DualSense/Edge as a wired USB pad (`-dxm-pad-bt-wired`, default on) with virtual 4-channel audio endpoint and **3 kHz Bluetooth haptics** (`257-tap` windowed-sinc filter), adaptive trigger presets (`-dxm-trigger-l2`/`r2`), DualShock 4 emulation (`-dxm-pad-ds4`), rumble-to-haptics synth, XInput bridge modes, quiet stick deadzone, and `in^N` rumble gamma (`-dxm-rumble`). | Native PlayStation prompts, 3 kHz haptics, and adaptive triggers over both USB and Bluetooth; live `pad.conf` reload. |
| **24 Wine Engine Patches + Recall Mouselook** (`patches/wine-engine/`, `build_wine_patches.sh`) | Ported from [Recall](https://github.com/AsherJN/recall), [MacGameFix](https://github.com/MathiasKowoll/MacGameFix), and [MetalSharp-Wine](https://github.com/metalsharp/MetalSharp-Wine) plus Tessera's **DXMsync v3.3** (`0019`–`0021`), **CoreAudio HQ/BT-HFP/BS.775/async hot-plug** (`0022`), **BSD Socket QoS `SO_NET_SERVICE_TYPE`** (`0023`), and **ARM64 Stack-Guard Trim & ASLR Slide Retry** (`0024`, fixing `0xc0000018` on `>600 MB` fixed-base PEs like *Black Myth: Wukong*): raw `GCMouse` mouselook, HAGS, notch safe area, `posix_spawn`, unaligned `IO_STATUS_BLOCK`, dual-stack IPv4 & `TCP_NOOPT`, 8.3 short-name skip, USB vendor HID passthrough. | Single-command dry-run verify (`--check`) and rebuild via `tools/build_wine_patches.sh` (42 patches total). |
| **Auto Proxy-DLL Mod Loader & HW Identity** (`mods_hw.sh`, `ue_config.sh`, `apple_hw.py`) | Automatically scans game directories for drop-in proxy mods (`dinput8.dll`, `winmm.dll`, `version.dll`, `dwmapi.dll`, etc. — e.g. translations, CET, REFramework) and registers Wine `n,b` overrides (`-dxm-dll=` to add more, `-dxm-no-mods` to disable), auto-enables `mscoree.dll` via seek-only PE header inspection for USharp/.NET games (*Black Myth: Wukong*), and detects Denuvo-encrypted UE5 games via Agility SDK / config layout. Auto-reports real Apple Silicon GPU/CPU names and clocks in DXGI and Wine Registry/WMI (`-dxm-gpu-name`, `-dxm-cpu-name`, `-dxm-no-hw-id`). | Zero-config mod loading, automatic USharp/.NET & Denuvo UE5 support, and accurate system info out of the box. |
| **Optional Linux Engine** (`src/linux_engine/`, `tools/linux-engine/`, `-dxm-linux`) | Runs `x86-64` Linux Wine on `voile-lkd`/FEX with our D3D12 backend as a FEX thunk plugin (`libtessera_bridge.dylib`), presenting through `wsd` memfd frames and Valve's Linux `steamclient.so` bridged to Mac Steam. | Enables games whose **Easy Anti-Cheat** ships a Linux module (*ELDEN RING* reaches title screen at 60 fps with EAC on). |

---

## 3. Deep-Dive Pipelines

<details>
<summary><b>🔬 Click to expand Frame Execution, Shader Translation &amp; HDR10 EDR pipelines</b></summary>

<p align="center">
  <img src="docs/img/pipelines.svg" alt="Frame Execution, DXM-SR Next, ANR 2x/3x, and Shader Pipelines" width="780">
</p>

### Color Management & HDR10 → macOS Extended Linear EDR

| Game Swapchain Input | Present Shader | `CAMetalLayer` Output | XDR Display Result |
|---|---|---|---|
| **8-bit SDR** (`RGBA8` / `BGRA8`) | `present_fs` (1:1) | `BGRA8Unorm` + `kCGColorSpaceSRGB` | Accurate sRGB SDR, pure `0-nit` blacks |
| **10-bit SDR** (`RGB10A2`, `G22_P709`) | `present_fs` (1:1, no FP16 double-gamma) | `BGR10A2Unorm` + `kCGColorSpaceSRGB` | 10-bit SDR without washed-out gamma lift |
| **10-bit HDR10** (`RGB10A2`, `ST.2084 PQ` + `BT.2020`) | `present_pq_edr_fs` (`PQ → nits/203`, `BT.2020 → 709`) | `RGBA16Float` + `ExtendedLinearSRGB` (EDR) | True `1000-nit` HDR10 highlights + `0-nit` mini-LED blacks |
| **16-bit scRGB** (`RGBA16Float` Linear) | `present_fs` (Linear pass-through) | `RGBA16Float` + `ExtendedLinearSRGB` (EDR) | Native linear EDR output |

</details>

---

## 4. Compatibility and Benchmarks

Measured on **MacBook Pro 16" M1 Pro (16-core GPU, 16 GB RAM, macOS 27.3)** at `1728×1117`, `0` GPU errors across all runs.

### Tested AAA Titles (Direct3D 12 → Metal 4)

| Game | Engine | Key Features Exercised | Performance (M1 Pro) | Status |
|---|---|---|---|---|
| **Clair Obscur: Expedition 33** (`1903340`) | Unreal Engine 5.4 | Emulated 64-bit Nanite (+ page-request guard), VSM SMRT, SM 6.x pass-through GS → native VS collapse (`WriteToSliceMainVS`, all 11 PSOs), `late_pass_` mid-pass barrier keeping (`D3D12MTL_KEEP_LATE_PASS`), `DXM-SR Next`, `ANR 2x/3x` FG, Direct Display Capture, P-Core QoS, raw DualSense | **`16.80 fps`** Native AA (`1728×1117` Spring Meadows cave, `59.69 ms` GPU, **`+22.8%` / `-13.57 ms`** vs `13.68 fps` / `73.26 ms` baseline) · **`32–38 fps`** base (`DXM-SR Next`, Quality–Ultra Perf) · **`~57 fps`** (`ANR 2x`) · **`77–99 fps`** (`ANR 3x`); heavy Nanite greenhouse `17.5 fps` (vs `13 fps` fallback) | **Playable** *(100% pixel-exact visuals, `0` GPU errors)* |
| **Lies of P** (`1627720`) | Unreal Engine 4.27 | `SM5` (`dxilconv`), layered 3D/2DArray `clear_rtv`, pass-through & 6-face cubemap projection GS → `6×` instanced native VS collapse (all `355` `OnePassPointShadowProjection` shaders), `gsInstanceCount` `N²` overdraw fix, cross-list UAV render-pass continuation, `SubsurfaceProfile` skin LUTs, HDR10 PQ → XDR EDR, `DXM-SR` + FG | **`33.3 fps`** uncapped / locked **`30.0 fps`** paced (`sd 0.00 ms`, `min_dur 27.97 ms`) native `1728×1080` High (`DLSS/FSR` off, Hotel Krat Lobby, **`+85.8%` / `-25.7 ms`** vs `17.92 fps` / `55.8 ms` baseline; `206 → 113–117` passes) · **`48–58+ fps`** with Frame Generation | **Playable** *(100% pixel-identical visuals, `0` GPU errors)* |
| **Cyberpunk 2077** (`1091500`) | REDengine 4 | `WriteBufferImmediate`, pipeline libraries, missing-input zero VB, MSAA resolve, dual-source blend (mirror glass), logic ops (XOR via framebuffer fetch), DLSS SR + Reactive Mask + `2x/3x` MFG (`nvngx.dll` + `nvapi64.dll`), raw DualSense | **`~30–40 fps`** base (`1728×1117`, DLSS Quality `40.3 fps` with `DXM-SR Next` `-28.6%` lower grain vs raw MetalFX) · **`~56+ fps`** (`ANR 2x`) · **`75+ fps`** (`ANR 3x`); native FSR/XeSS run untouched | **Playable** |
| **ELDEN RING** (`1245620`) | FromSoftware Engine | Cross-submit `OpenBatch` + multi-plane `D32_FLOAT_S8X24_UINT` TBDR pass merging (18 G-Buffer passes → 1 on-chip pass, 8K shadow atlas loads `8× → 2×/f`), adaptive hardware frame pacing, GS embers via `ExecuteIndirect`, `SV_CullDistance`, real occlusion queries, HDR10 via `amd_ags_x64.dll`, `-dxm-fg` & `-dxm-upscale`, optional `-dxm-linux` EAC engine | **`33.5–33.8 fps`** native (`1728×1117` Limgrave outdoor, `+25%` vs pre-optimization `26.8 fps`, `30.6–30.8 ms` GPU; `33.9–34.4 fps` with opt-in `RO_NOBOUNDS=1` + `NO_SAMPLE_NAN0=1`; `60 fps` menu locked at `sd 0.00 ms`) · **`36.8+ fps`** (`-dxm-upscale`) · **`56.8` (`2x`) / `79.6+ fps` (`3x`)** (`-dxm-fg`) | **Playable** *(clean visuals, paced frametimes; offline / optional `-dxm-linux` for EAC)* |
| **Stellar Blade** (`3489700`) | Unreal Engine 4.26 (Denuvo) | Auto `MallocSpaceEfficient=1` (avoids macOS ARM64 XZone `0xc0000018` fixed-base collision), `128 KB` chunked hardware occlusion `QueryHeap` (zero distant-scenery flicker), pass-through triangle GS → native VS collapse (`WriteToSliceMainVS` `8.6×` faster, `InjectMainPS` `26.2×` faster), direct `ExecuteIndirect` continuation, Compute→Render `frag_only` barrier overlap, `DXM-SR Next` + DLSS/MetalFX + `ANR` FG | **`23.1–23.6 fps`** (`42.4–43.3 ms` GPU, `+69–73%` vs initial `13.4–13.7 fps` / `73.3 ms`) at heavy Eidos 7 Beach **`1728×1117` Native AA** (`DXM-SR Next`, `DXM-FG` off; `11.6 ms` GPU at title screen) — scales smoothly with in-game DLSS/MetalFX Quality/Balanced or `ANR 2x` FG | **Playable** *(100% clean visuals, zero distant pop-in/flicker, boots out of the box)* |
| **Black Myth: Wukong** (`2358720`) | Unreal Engine 5.0 (Denuvo + USharp) | ARM64 stack-guard trim & ASLR slide retry (`0024` fixes `707.8 MB` fixed-base `0xc0000018`), auto `mscoree.dll` CLR detection, Denuvo UE5 probe, `8 MB` `PsoPool` worker stack, LMDB-safe `PsoArchiveState` plain-compiler split (`65,237` PSOs), `A64_FBF`/`A64_V2`/`VSM_EARLYZ`/fragment `RO_NOBOUNDS`/`NO_SAMPLE_NAN0`, `resolve_queries_batch`, dedicated `d3d12mtl.pso_jobs` zone + DXIL interning (`>51.5%` dupes cut) | **`17.7–18.3 fps`** Native `1728×1117` Low, FG Off (Keeper's Shrine, **`16 fps`** 1% Low; mean frame time **`-34.8%`** `129.3 → 84.3 ms`, `HWRasterizePS` **`-30%`**, `VSMProjection` **`-18%`**, `CPU in submits` **`-53.6%`** `10.92 → 5.07 ms/f`; `76 fps` Main Menu); scales smoothly with in-game DLSS/MetalFX + `ANR` FG | **Playable** *(100% clean visuals, `0` GPU errors, boots out of the box)* |
| **The Witcher 3: Wild Hunt (Next-Gen)** (`292030`) | REDengine 3 (DX12 only on Patch 5.0) | Combined `VS + HS + DS + GS + PS` tessellation+GS Mesh Pipelines, `DXGI_FORMAT_R32G32B32_*` RGB32 typed buffers (hoisted/coalesced), `VS + GS` Stream Output (`SOSetTargets` + filled-size writeback) for full **NVIDIA HairWorks**, TBDR `DontCare`, heap aliasing, HDR10 PQ → XDR EDR, MetalFX DLAA/DLSS | **`16.8 fps`** (`58.4 ms` GPU, `3.56 GB` VRAM) at `1728×1117` **Ultra+ Native DLAA** with HairWorks **Off** · **`8.6 fps`** (`113.3 ms` GPU) with HairWorks **All** (scales smoothly higher with DLSS Quality/Balanced or Medium/High) | **Playable** *(full HairWorks works with `0` GPU errors; **keeping NVIDIA HairWorks Off is strongly recommended**)* |

### Game Notes: Expedition 33, Lies of P, ELDEN RING, Stellar Blade, Black Myth: Wukong & The Witcher 3

- **Clair Obscur: Expedition 33 (`1903340`):**
  - **Performance (M1 Pro, `1728×1117` Native AA, Spring Meadows cave):** Improved **`+22.8%`** from **`13.68 fps` (`73.26 ms` GPU)** to **`16.80 fps` (`59.69 ms` GPU, `-13.57 ms/frame`, `5.89 GB` Metal 4 VRAM)** with 100% pixel-exact visual parity (`0` GPU errors, `0` implausible across 3,501 Nanite scans) by extending pass-through Geometry Shader → native Vertex Shader collapse to **SM 6.x** (`kDxilAutoBindingSpaceTag == 5`, collapsing all `11` `WriteToSliceMainVS` Volumetric Fog / Light Grid PSOs directly onto native `SV_RenderTargetArrayIndex` vertex shaders), keeping `late_pass_` open across mid-pass non-target barriers (`D3D12MTL_KEEP_LATE_PASS=1`, cutting UAV-draw barrier pass splits `-44%` and `~2` render passes/frame), and expanding `hoist_ei_dispatches` look-ahead.
  - **Scaling & Hardware Ceiling:** Runs at `99%` GPU busy (`~4.5 ms/frame` CPU replay, `0.0 ms` throttle waits — fully GPU-bound in Lumen/Nanite/VSM shaders); pair with in-game **DLSS / `DXM-SR Next` Quality–Ultra Perf** (`32–38 fps` base) and **`ANR 2x / 3x` FG** (`~57` / `77–99 fps`).
- **Lies of P (`1627720`):**
  - **Performance (M1 Pro, `1728×1080` Native, all `sg.*Quality=3`, DLSS/FSR/MetalFX Off, Hotel Krat Lobby):** Improved **`+85.8%`** from **`17.92 fps` (`55.8 ms` avg, `62.43 ms/f` pass profile, `206` HUD passes)** to **`33.3 fps` (`30.1 ms` avg uncapped, `30.84 ms/f` pass profile, `113–117` HUD passes)** — locking cleanly to **`30.0 fps` (`33.33 ms`, `sd 0.00 ms`, `min_dur 27.97 ms`)** under default adaptive hardware frame pacing (`mode 1`), with 100% pixel-identical visuals (`0` Metal GPU errors, `0.02–0.03 s` clean exit).
  - **Key Optimizations:** **(1)** Layered 3D/2DArray `clear_rtv` (`D3D12MTL_LAYERED_CLEAR=1`, `206 → 129` passes, `+9.0%`); **(2)** fixed the emulated GS `gsInstanceCount` `N²` dispatch bug (eliminating 79× fog and 16–64× translucency overdraw, `→ 22.5 fps`); **(3)** extended SM5 `dxbc2dxil` pass-through GS→VS collapse (`→ 23.5 fps`); **(4)** enabled cross-list UAV render-pass continuations (`D3D12MTL_RENDER_LIST_UAV=1`), `queue_wait` met/self-wait fast path, and `PsoPool::shutdown()` via `std::atexit` (`→ 25.6 fps`); and **(5)** collapsed UE4's 6-face cubemap point-shadow Geometry Shaders (`OnePassPointShadowProjection`, all `355/355` shaders including `TEXCOORD6→7` `pos_copies` and existing `SV_InstanceID` `udiv 6` remapping) into native `6×` instanced Metal 4 Vertex Shaders (`D3D12MTL_GS_CUBEMAP_COLLAPSE=1`, `-9.43 ms/f`, `25.6 → 33.3 fps`). Runs at `100–105%` GPU busy (`4.5 ms/f` CPU submits); scales smoothly higher with in-game DLSS/`DXM-SR` or Frame Generation.
- **ELDEN RING (`1245620`):**
  - **Runtime & Performance (M1 Pro, `1728×1117`, Native AA, Limgrave outdoor):** Runs out of the box with `0` GPU errors and 100% clean visuals. Native performance improved **`+25%`** from **`26.8 fps`** (`35.7 ms` GPU, `263` HUD passes, `16.7 ms/f` CPU submits) to **`33.5–33.8 fps`** (`30.7 ms` GPU, `219` HUD passes, `5.2 ms/f` CPU submits) via cross-submit `OpenBatch` command-buffer merging, multi-plane `D32_FLOAT_S8X24_UINT` symmetric barrier pass merging (fusing all `18` G-Buffer passes into `1` on-chip TBDR pass, cutting attachment stores `-33%` and 8K shadow atlas loads `8× → 2×/f`), and allocator pooling.
  - **Frame Pacing & Optional Tuning:** Adaptive hardware frame pacing (`D3D12MTL_FRAME_PACE=1`, on by default) eliminates `<33.3 ms` burst / `>41.7 ms` spike pairs (`sd 1.75 ms` in-game, `sd 0.00 ms` at `60 fps` menu). Use `-dxm-fg` for **`56.8 fps (2x)` / `79.6+ fps (3x)`** or `-dxm-upscale` for lower internal resolution (`D3D12MTL_RO_NOBOUNDS=1` fragment-only and `D3D12MTL_NO_SAMPLE_NAN0=1` are now enabled by default, adding `+0.5 fps` → `33.9–34.4 fps`; pass `=0` to opt out). Play offline or pass `-dxm-linux` for Linux Easy Anti-Cheat.
- **Stellar Blade (`3489700`):**
  - **Runtime & Stability (macOS ARM64):** Boots cleanly out of the box — `-dxm-malloc-compact` (auto-enabled) sets `MallocSpaceEfficient=1` so macOS ARM64 XZone Malloc does not collide with Denuvo's fixed `0x140000000` image base (`STATUS_CONFLICTING_ADDRESSES / 0xc0000018`). Splitting large occlusion `ID3D12QueryHeap`s into `128 KB` Metal visibility chunks eliminates distant-scenery pop-in/flickering while keeping real hardware occlusion queries active.
  - **Performance & Optional Tuning (M1 Pro, `1728×1117` Native AA, Eidos 7 Beach):** Improved **`+69–73%`** from **`13.4–13.7 fps` (`73.3 ms`) → `23.1–23.6 fps` (`42.4–43.3 ms`)** with 100% visual parity (`11.6 ms` GPU at title screen) by collapsing UE4 pass-through triangle Geometry Shaders (`WriteToSliceMainVS`) directly into native Metal 4 vertex shaders (`-24.1 ms/frame`, `26.2×` faster on `InjectMainPS`), unblocking cross-list render-pass continuations (`199 → 176` passes), removing `10.3/f` hoisted `ExecuteIndirect` pre-passes, and unlocking Compute→Render `frag_only` barrier overlap (`0 → 945/2s`). Enabling in-game **DLSS/MetalFX Quality or Balanced** and/or **Frame Generation (`ANR 2x`)** scales cleanly on top of this native baseline (`D3D12MTL_NO_SAMPLE_NAN0=1` is now on by default, saving an extra `0.6–1.0 ms/frame`).
- **Black Myth: Wukong (`2358720`):**
  - **Runtime & Stability (macOS ARM64):** Boots and enters gameplay cleanly out of the box via: **(1)** Wine patch `0024-ntdll-arm64-stack-guard-and-slide.patch` (trims XNU's `56 MB` `PROT_NONE` Stack Guard down to `64 KB` and retries 4K-page `POSIX_SPAWN_SETEXEC` ASLR slide so the `707.8 MB` fixed-base `b1-Win64-Shipping.exe` at `0x140000000..0x16c3d0000` never hits `0xc0000018`); **(2)** seek-only PE import scan in `mods_hw.sh` keeping `mscoree.dll` enabled for USharp/.NET (`0xc0000135` fix); **(3)** Denuvo-safe UE5 detection + `r.RDG.TransientAllocator=0` in `ue_config.sh`; **(4)** `8 MB` demand-paged `PsoPool` worker stacks (preventing LLVM/MSC stack overflows on `~50 KB` SM 6.6 shaders) and `PsoArchiveState` plain-compiler split (immune to Apple `gpuarchiver` LMDB caps across `65,237` PSOs).
  - **Performance & Memory (M1 Pro, `1728×1117` Native Low, No FG, Keeper's Shrine):** Warm-cache steady FPS improved to **`17.7–18.3 fps`** (`1% Low` `15 → 16 fps`, `67.3 → 64.2 ms`), 50 s mean frame time cut **`-34.8%`** (`129.32 → 84.30 ms`), `HWRasterizePS` **`-30%`** (`1.34 → 0.94 ms`), `VSMProjection` **`-18%`** (`1.25 → 1.03 ms`), `ReflectionEnvironmentSkyLighting` **`-15%`** (`1.12 → 0.95 ms`), `CPU in submits` **`-53.6%`** (`10.92 → 5.07 ms/f`), `throttle waits` `39.9 → 0.0 ms`, and pre-GC `App Memory` `17.67 → 16.70 GB` (`-970 MB`) with `0` GPU errors and 100% clean visuals. Dedicated `d3d12mtl.pso_jobs` malloc zone + in-flight DXIL `SharedShaderBlob` interning eliminated **`41,579` duplicate shader copies (`>51.5%`)** across the `33,117`-PSO startup burst and cut idle allocators to **`131 MB`** (`14` allocators, `128 MB` pool cap on `<=16 GB` Macs).
- **The Witcher 3: Wild Hunt — Next-Gen (`292030`):**
  - **NVIDIA HairWorks Support (and Why We Recommend Keeping It Off):** Tessera-macos fully implements the three D3D12 features required by `GfSDK_HairWorks` — combined `VS + HS + DS + GS + PS` tessellation+GS Metal 4 Mesh Pipelines, `DXGI_FORMAT_R32G32B32_{FLOAT,UINT,SINT}` typed buffer views (`3× R32` with hoisted `getDimensions` and coalesced multi-loads), and `VS`/`GS` Stream Output with 64-bit `BufferFilledSizeLocation` writeback — so Geralt's HairWorks hair renders cleanly with `0` GPU errors and `0` missing strands. **However, we strongly recommend keeping NVIDIA HairWorks OFF even though you can enable it:** Apple Silicon has no fixed-function hardware tessellator or geometry shader, so emulating HairWorks's 64× tessellation + GS ribbon expansion and 4,700-line overdrawn hair pixel shaders adds **`~54 ms/frame`** on M1 Pro (nearly halving FPS from **`16.8 fps` (`58.4 ms`) → `8.6 fps` (`113.3 ms`)** at `1728×1117` Ultra+ Native DLAA).
  - **Recommended Settings & DX11 Note:** For smooth performance on M1 Pro, leave **NVIDIA HairWorks Off**, switch **DLSS** from Native DLAA to **Quality or Balanced** (accelerating both the `~17.2 ms` Ultra+ SSR/post compute chain and `~6.0 ms` GTAO pass), and lower **GTAO/SSR** if targeting higher FPS. Note that Steam's Next-Gen Patch 5.0 installation only ships the DirectX 12 executable (`bin/x64_dx12/witcher3.exe`; there is no DX11 binary).

### `d3d11-d3d10` Micro-Benchmark (`m4_d3d11`, 2000 draws/frame, `MTL_DEBUG_LAYER=1`)

| Backend Mode | CPU Encode + Commit / Frame | Wall Time / Frame | Stage-Scoped Barriers / `MTLStageAll` |
|---|---|---|---|
| **Metal 4 (`DXMT_METAL4=1`, default)** | **`1.450 ms`** (`~3.1×` faster) | **`2.658 ms`** | `4` stage-scoped / **`0`** `MTLStageAll` (`11` Metal 4 PSOs) |
| **Metal 3 (`DXMT_METAL4=0`, `-dxm-d3d11-metal3`)** | `4.577 ms` | `5.951 ms` | Metal 3 implicit tracking |

<details>
<summary><b>📸 Visual Comparisons & GPU Frame-Time Breakdown (click to expand)</b></summary>

### `DXM-SR Next` (`V2 DeepReuse 1:2`) vs Raw MetalFX — *Expedition 33* (`1728×1120`)
`+75%` sharper detail and `-15%` lower grain at `0.95–0.97 ms` GPU cost (`~1.31×` faster than `v5`).
![MetalFX Raw vs DXM-SR Next V2 DeepReuse 1:2](docs/img/cmp_sr_next_vs_metalfx.png)

### `DXM-SR Next` (`V2.2 Decoupled` + Reactive Mask) vs Raw MetalFX — *Cyberpunk 2077* (`1728×1117`, DLSS Quality)
`-28.6%` lower flat grain, smoother 45° diagonal wire mesh/chevrons, zero ghosting, zero color shift.
![MetalFX Raw vs DXM-SR Next V2.2 (Cyberpunk 2077)](docs/img/cmp_cp2077_v22_vs_metalfx.png)

### Legacy Progression: Raw MetalFX vs `v4` vs `v5` (2× crops, *Expedition 33*)
Held-out PSNR vs native: MetalFX `31.73 dB`, `v4` `+2.94 dB`, `v5` **`+6.06 dB`**.
![MetalFX vs v4 vs v5, flowers](docs/img/cmp_sr_v5_flowers.jpg)
![MetalFX vs v4 vs v5, railing](docs/img/cmp_sr_v5_rail.jpg)

### Upscaling Overview (`1728×1117`) & ANR Network Scale (`-dxm-anr-scale`, 3×)
Generated frames left to right: full size `77.6 shown / 25.9 real` · **`0.8` (default) `83.2 / 27.7`** · `2/3` `87.9 / 29.3`.
![Upscaling comparison](docs/img/cmp_upscale.jpg)
![ANR network size](docs/img/cmp_anr_scale.jpg)

### Nanite on Apple7 (M1): Fallback Meshes vs 64-Bit Atomic Emulation
![Nanite comparison](docs/img/cmp_nanite.jpg)
![Expedition 33 emulated Nanite](docs/img/e33_nanite_emulated.png)

### Global Illumination, Virtual Shadow Maps, UE4 GS Shadows & Linux Engine EAC
![GI comparison](docs/img/cmp_gi.jpg)
![Shadows comparison](docs/img/cmp_shadows.jpg)
![Lies of P GS shadows](docs/img/lies_of_p_gs_shadows.png)
![ELDEN RING Linux engine EAC title screen](docs/img/eldenring_linux_engine_title.jpg)

### Per-Frame GPU Pass Breakdown (*Expedition 33*, M1 Pro)
![GPU time per frame](docs/img/gpu_time.svg)

</details>

---

## 5. Quick Start and Build

### Install for Players (One Click)

1. Install **Steam for Mac** and sign in once.
2. Place the runtime archive (`tessera-runtime-*.tar.xz`, built with `tools/package.sh`) next to **`Install Tessera.command`** and double-click it (or run `tools/install.sh --runtime <archive>`).
3. Restart Steam. Windows games default to **`Tessera-macos`** (or choose it per game under **Properties → Compatibility**).

The installer stores everything cleanly under its root (`~/Library/Application Support/Tessera`, or `~/projects/protium-release` on a developer Mac):

| Directory in Root | Contents |
|---|---|
| `runtime-d3d12mtl` | Wine 11 (`ARM64EC + FEX`) with our `d3d12.dll`/`dxgi.dll`/`d3d12.so`, `d3d11-d3d10` `winemetal.so`, NGX/NVAPI/AGS shims, and 42 DualSense/Wine patches |
| `runtime-stock` | APFS clone (zero extra space) with stock `d3d12.dll`/`dxgi.dll` + our `d3d11-d3d10` Metal 4 `winemetal.so`, KosmicKrisp (Vulkan), and `wined3d` |
| `steamplay` | Bundled Steam Play launcher (`third_party/protium-steamplay`, GPL-3) |
| `python` | Standalone `arm64` Python for `detect_api.py` and `apple_hw.py` |
| `compatdata/<appid>` | Per-game Wine prefix (saves & settings) |

Steam Play is enabled via [NotProton](https://github.com/NotProtonNot/NotProton)'s Steam hook (GPL-3; no CrossOver license required). With `--no-notproton` (or if the hook isn't installed within 10 min), the installer falls back to Steam's `@sSteamCmdForcePlatformType linux` switch and pins `steam.cfg` (`--allow-steam-updates` reverts that).

**Uninstall:** Double-click **`Uninstall Tessera.command`** (or run `tools/uninstall.sh`). Restores Steam and removes the tools/runtime while preserving game prefixes & saves (`--all` deletes everything after prompting).

### Build from Source (Developers)

**Prerequisites:**
- **Mac & OS:** Apple Silicon (`M1` or newer), **macOS 26+** (developed on `macOS 27.3`), Xcode Command Line Tools, CMake, Ninja, Python 3.
- **[Apple Metal Shader Converter](https://developer.apple.com/metal/shader-converter/):** `/usr/local/lib/libmetalirconverter.dylib` and `/usr/local/include/metal_irconverter`.
- **[llvm-mingw](https://github.com/mstorsjo/llvm-mingw)** (`20261020` `ucrt` `macos-universal`) & an `ARM64EC` Wine import-lib tree (`winecrt0`, `ntdll`).
- **Base signed Wine runtime:** an existing `runtime-d3d12mtl` or `Protium.app` (`PROTIUM_APP=<Protium.app>`, Protium 0.7.0) providing Apple's `cross-architecture-support` entitlement for FEX hardware TSO.
- *(Optional)* External `ANR FG-V.B20` weights at `<root>/anr_runtime_v20` for neural `2x/3x` Frame Generation (auto-detected).

```bash
# 1. Fetch pinned DirectX-Headers and DirectXShaderCompiler sources
tools/fetch_deps.sh

# 2. Build DXC + macOS-ported dxilconv once (~4 min)
git -C third_party/dxc-src apply ../../patches/dxc-dxilconv-macos.patch
cmake -S third_party/dxc-src -B build/dxc -G Ninja \
  -C third_party/dxc-src/cmake/caches/PredefinedParams.cmake -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DENABLE_SPIRV_CODEGEN=OFF -DHLSL_INCLUDE_TESTS=OFF \
  -DLLVM_INCLUDE_TESTS=OFF -DCLANG_INCLUDE_TESTS=OFF -DHLSL_BUILD_DXILCONV=ON
ninja -C build/dxc dxc dxcompiler dxilconv

# 3. Build & verify native Metal 4 libraries (53 validation runs: D3D12 + d3d11-d3d10 Metal 4 & Metal 3)
make -j8 && make test

# 4. Build & install ARM64X DLLs, NGX/NVAPI/AGS shims, d3d12.so & d3d11-d3d10 winemetal.so, then test under Wine/FEX
make -f x64.mk -j8 install && make -f x64.mk test

# 5. (Optional) Build & install the 42 Wine/DualSense patches into the runtime
tools/build_wine_patches.sh

# 6. Install into Steam or package the runtime for other Macs
tools/install_steam_tool.sh    # developer fast install (or tools/install.sh for full standalone setup)
tools/package.sh
```

> [!TIP]
> Run `tools/update_upstream.sh --check` to check new upstream pins (Protium launcher, DirectX-Headers, DXC, DXMT). Without `--check`, it bumps pins, rebuilds, runs both test suites, and commits only if everything passes.

---

## 6. Controls and Launch Flags

### Live In-Game Hotkeys

| Shortcut | Action |
|---|---|
| **`Option + G`** or **`F9`** | Toggles Frame Generation live between **`ANR 2x` ↔ `ANR 3x`** (with top-left Metal OSD badge) whenever Frame Generation is enabled in-game (or `-dxm-fg`). Persists per game across launches. |

### Steam Launch Options (`%command% -dxm-…`)

Steam on macOS blocks `VAR=val %command%` ("OS Error 260"). Place `-dxm-…` flags **after** `%command%` (or save defaults in `~/Library/Application Support/Steam/compatibilitytools.d/tessera-macos/d3d12-metal.conf`).

#### Graphics API, D3D11/D3D10 & Engine

| Flag | Effect |
|---|---|
| *(empty)* | **Defaults:** auto API routing, `d3d11-d3d10` Metal 4, `DXM-SR Next` (`V2 DeepReuse 1:2`), `ANR 2x` FG (when in-game FG is on), emulated Nanite, VSM, game's own GI, P-core QoS, Direct Display Capture, HDR10 EDR, auto proxy-DLL mods, DualSense BT wired emulation. |
| `-dxm-api=dx12\|dx11\|vulkan\|dx9\|auto` | Forces a specific graphics path (`auto` clears any remembered 30 s crash fallback). |
| `-dxm-dx11` | Runs on our **`d3d11-d3d10`** (`Direct3D 11 / 10 → Metal 4`) path instead of D3D12. |
| `-dxm-d3d11-metal3` / `-dxm-d3d11-metal4` | For D3D11/D3D10 games: falls back to Metal 3 (`DXMT_METAL4=0`) / forces Metal 4 (`DXMT_METAL4=1`, default). |
| `-dxm-rt` / `-dxm-no-rt` | Opt-in DXR 1.1 inline RayQuery (`D3D12MTL_RAYTRACING=1`; default off). |
| `-dxm-linux` / `-dxm-no-linux` | Runs on the experimental Linux engine (for games with Linux Easy Anti-Cheat) / usual Wine path (default). |
| `-dxm-malloc-compact` / `-dxm-no-malloc-compact` | Sets `MallocSpaceEfficient=1` so macOS ARM64 XZone Malloc does not collide with large fixed-base / Denuvo x64 executables such as *Stellar Blade* (default `auto`). |

#### Upscaling (`DXM-SR Next`) & Frame Generation (`ANR`)

| Flag | Effect |
|---|---|
| `-dxm-dlss` / `-dxm-no-dlss` | Enables (default for games shipping `nvngx_dlss.dll`) / disables our `nvngx.dll` DLSS → MetalFX + `DXM-SR Next` + ANR FG hook. Native FSR and XeSS DLLs are never hooked. |
| `-dxm-no-nvapi` | Leaves out `nvapi64.dll` (Streamline DLSS FG / Reflex) while keeping DLSS SR. |
| `-dxm-sr-next=3\|2\|1\|0` | Selects `DXM-SR` model: `3` = V2 DeepReuse `1:2` (default), `2` = V2 Exact, `1` = `MS2L-C8`, `0` = legacy `v5` (same as `-dxm-sr-v5`). |
| `-dxm-sr-temporal=<0..0.85>` | Sets V2 temporal accumulation blend weight (default `0.65`). |
| `-dxm-no-sr` / `-dxm-sr-crisp=N` / `-dxm-no-nn` | Disables `DXM-SR` (raw MetalFX) / sets detail gain (`0.5`) / `v4` analytical only (no CNN). |
| `-dxm-anr-fg=2x\|3x` / `-dxm-no-anr-fg` | Starts ANR FG in `2x` or `3x` / bypasses ANR (`1x` native). |
| `-dxm-anr-scale=<0.25..1>` | ANR network resolution fraction (default `0.8`; `1` = full resolution, sharpest). |
| `-dxm-fg` | Enables ANR `2x/3x` FG for games without DLSS FG (e.g., *ELDEN RING*) using frame-to-frame optical flow + static-HUD preservation. |
| `-dxm-upscale` / `-dxm-aa[=0..1]` | Spatial MetalFX + `DXM-SR` upscale for games without an upscaler (set lower in-game res) / optional FXAA 3.11 pre-pass. |

#### Display, Presentation & HUD

| Flag | Effect |
|---|---|
| `-dxm-hud` / `-dxm-no-hud` | Minimal Metal HUD: API (`D3D12`/`D3D11`/`Vulkan`/`D3D9`/`D3D8`), `CPU % + W`, `GPU % + W`, plus conditional `DXM-SR` (input res), `DXM-FG` (`2x`/`3x`), and `HDR` (only when active). |
| `-dxm-hud-opt` / `-dxm-hud-full` | Full optimization Metal HUD (`D3D12MTL_HUD_DETAIL=1`): adds shader tasks, FEX, CPU/GPU `MHz`, passes/render/barriers, draws/dispatches, `Submit CPU ms/f`, `1% Low`, `VRAM/Lib` memory, upscale `in -> out`, FG `Base -> Output fps`, EDR headroom, and `Thermal / Power`. |
| `-dxm-no-hdr` | Forces SDR sRGB output even on XDR displays (also restores stock AMD AGS DLL). |
| `-dxm-retina` | Exposes native 2× Retina resolutions (e.g., `3456×2234`) to the game. |
| `-dxm-low-latency` | Caps GPU queue to 1 unfinished presented frame (`D3D12MTL_MAX_FRAME_LATENCY=1`). |
| `-dxm-allow-tearing` | Follows the game's VSync off (display-synced by default). |
| `-dxm-no-capture` | Keeps fullscreen windows composited by WindowServer instead of Direct-to-Display capture. |

#### Unreal Engine 5 Tuning

| Flag | Effect |
|---|---|
| `-dxm-no-nanite` / `-dxm-nanite` | Disables / enables UE5 Nanite (default on; emulated 64-bit atomics on M1/M2). |
| `-dxm-nanite-edge=N` | Sets `r.Nanite.MaxPixelsPerEdge` (default `2` on M1; `1` = UE default). |
| `-dxm-fast-shadows` / `-dxm-no-fast-shadows` | Cascaded Shadow Maps (`CSM`) / Virtual Shadow Maps (`VSM`, default). |
| `-dxm-gi=game` / `-dxm-lumen` / `-dxm-no-lumen` | Game's own GI (default) / lightweight Lumen / SSGI + SSR. |
| `-dxm-foliage=<0..1>` | Overrides UE5 grass/foliage density scale (default `0.75` on M1). |
| `-dxm-no-sharpen` / `-dxm-sharpen=N` | Overrides `r.Tonemapper.Sharpen` (`0` with `DXM-SR`, `0.5` without). |
| `-dxm-skincache` / `-dxm-transient` | Re-enables UE5 GPU skin cache / UE transient `MTLHeap` aliasing. |
| `-dxm-cvar:NAME=value` | Injects any Unreal console variable into `Engine.ini` on every launch. |

#### Controllers (DualSense), Input, Mods & Hardware Identity

| Flag | Effect |
|---|---|
| `-dxm-pad-raw` / `-dxm-pad-xinput` | Raw Sony HID (PS prompts + haptics; auto for games mentioning DualSense) / XInput Xbox mapping. |
| `-dxm-pad-bt-wired` / `-dxm-pad-no-bt-wired` | Exposes Bluetooth DualSense/Edge as wired USB with 3 kHz haptics (default on). |
| `-dxm-pad-ds4` / `-dxm-pad-edge-as-ds` | Spoofs DualSense as USB DualShock 4 (older `libScePad` games) / Edge as standard DualSense. |
| `-dxm-pad-haptics-gain=<1..4>` / `-dxm-rumble-haptics` | Haptics gain multiplier / plays motor rumble on Bluetooth haptic actuators (65/160 Hz). |
| `-dxm-trigger-l2=<fx>` / `-dxm-trigger-r2=<fx>` | Adaptive trigger presets: `resist`, `weapon`, `slope`, `vibrate`, `rumble`, `recoil`. |
| `-dxm-rumble=N` | Rumble curve `out = in^N` (default `0.6`; `1` = linear). |
| `-dxm-no-mouselook` | Disables Recall raw `GCMouse` mouselook (reverts to Wine pointer warping). |
| `-dxm-dll=<name>=n,b` / `-dxm-no-mods` | Adds a repeatable Wine DLL override / disables automatic proxy-DLL mod detection. |
| `-dxm-gpu-name=…` / `-dxm-cpu-name=…` / `-dxm-no-hw-id` | Overrides reported GPU/CPU names (and `-dxm-device-id`, `-dxm-cpu-mhz`) / disables Apple Silicon HW ID. |
| `-dxm-vendor-amd` / `-dxm-tcp-noopt` | Reports AMD vendor (`0x1002`) / enables macOS `TCP_NOOPT` (Red Dead Online). |

#### Profiling & Debugging

| Flag | Effect |
|---|---|
| `-dxm-profile` / `-dxm-profile-ms=<ms>` | Logs GPU utilization every `2 s` and submits slower than `<ms>` with shader names. |
| `-dxm-no-shader-cache` / `-dxm-skip=<names>` | Recompiles all shaders / skips passes matching shader entry names. |
| `-dxm-no-fsync` / `-dxm-fsync-stats[=s]` | Disables Wine `fsync`/`dxmsync` / logs thread wake statistics every `s` seconds. |
| `-dxm-fps=<N>` / `-dxm-bg-fps=<N>` / `-dxm-chill` | Unified tearing-safe FPS limiter (`mach_wait_until`) / background FPS cap (default 15) / 40 fps eco preset. |
| `-dxm-power=<eco\|balanced\|perf\|auto>` / `-dxm-battery-hdr=<cap\|sdr\|off>` | Battery/thermal power profile / mini-LED EDR cap on battery (default `cap` ~1.85×). |
| `-dxm-af=<1..16>` / `-dxm-lod-bias=<N>` / `-dxm-lossy-rt` | Driver-level anisotropic filtering override (D3D12 & D3D11) / LOD clamp bias / opt-in lossy RT compression (M2+/Apple8+ only). |
| `-dxm-gamma`/`-contrast`/`-vibrance=<N>`, `-dxm-colorblind=<mode>`, `-dxm-lut=<file.cube>` | Zero-pass fused color grading, LMS Daltonization (`protan`/`deutan`/`tritan`), and 33³ 3D `.cube` LUT (`-dxm-no-dither` disables TPDF dither). |
| `-dxm-scale-mode=<fit\|fill\|integer\|stretch>` / `-dxm-stream-safe` | Aspect-preserving / pixel-perfect integer scaling / disables display capture for OBS/Moonlight/Sunshine (also auto-detected). |
| `-dxm-ime-abc` / `-dxm-no-ime-abc` / `-dxm-dx9` | Auto-switches Vietnamese/CJK IME to ABC in-game (default on) / routes DX9 via WineD3D-Vulkan Metal 4. |
| `-dxm-audio-quality`, `-dxm-no-bt-hfp`, `-dxm-audio-downmix`, `-dxm-net-qos` | Controls CoreAudio Mastering SRC + limiter, BT HFP mic guard, BS.775 stereo downmix, and `SO_NET_SERVICE_TYPE` socket QoS (all default on; `-dxm-no-*` disables). |
| `-dxm-cache-max-gb=<N>` | Automatically trims shader/PSO caches LRU after exit via `tools/cache_gc.py` (default `4` GB; `0` disables). |
| `-dxm-env:KEY=VALUE` | Passes any `D3D12MTL_*`, `D3D12METAL_*`, `DXMT_*`, `FSR4_*`, `MTL_*`, `WINE_*`, `WINEBUS_*`, `TESSERA_PAD_*`, or `FEX_*` variable. |
| `-dxm-print` | Dry-run: writes resolved launch environment to `logs/steam-tool.log` without starting the game. |

<details>
<summary><b>🔧 Developer & Profiling Environment Variables (click to expand)</b></summary>

| Variable | Purpose |
|---|---|
| `D3D12MTL_PASS_PROFILE=1` | Per-encoder Metal 4 GPU timestamp profiler (logs top 25 passes every `5 s`). |
| `D3D12MTL_LIVE_FILE=<path>` | Hot-reloads `NAME=value` pairs twice per second for single-session A/B benchmarking. |
| `D3D12MTL_TRACE_FILE=<path>` / `D3D12MTL_TRACE=<s>` | Records submit/commit/GPU/fence timelines for GPU idle-gap analysis. |
| `D3D12MTL_MFX_NEXT=3\|2\|1\|0` / `D3D12MTL_MFX_SR=0` | Live switch between `DXM-SR Next` modes (`V2 DeepReuse`, `V2 Exact`, `MS2L-C8`, `v5`) or raw MetalFX. |
| `DXMT_METAL4=1\|0` / `DXMT_AIRCONV_PATH=<path>` | Toggle Metal 4 vs Metal 3 inside `d3d11-d3d10` (`winemetal.so`) / custom `SM50*` library path. |
| `D3D12MTL_QOS=0` / `D3D12MTL_PCORE_QOS=0` | Disables Tier-1/Tier-2 P-core QoS thread steering. |
| `D3D12MTL_SCREENSHOT_DIR=<dir>` | Touch `<dir>/shot` to dump full-resolution `PPM` frames (real + ANR generated phases). |
| `D3D12MTL_PEEK_DIR=<dir>` | Dumps per-render-pass intermediate thumbnails to bisect rendering bugs. |
| `D3D12MTL_SKIP=<substr\|=exact>` | Skips draws/dispatches matching shader entry names to isolate visual/perf issues. |
| `D3D12MTL_NO_SHADER_CACHE=1` | Forces fresh DXIL → MSC shader conversion instead of reading `~/Library/Caches/d3d12mtl/msc`. |

</details>

---

## 7. Repository Layout and Tests

```text
tessera-macos/
├── include/                    # d3d12mtl_abi.h (PE <-> Unix stream ABI) & d3d12mtl_metalfx.h (private GUIDs)
├── src/
│   ├── frontend/               # ARM64X d3d12.dll: COM devices, heaps, PSOs, command stream, swapchain hotkey
│   ├── dxgi/                   # ARM64X dxgi.dll: factory, adapter, BT.2020/SDR modes, NGX trust, crash info
│   ├── backend/                # Native macOS arm64 d3d12.so (Metal 4, modular):
│   │   ├── backend.mm          #   Stream replay, Enhanced Barriers, batched ExecuteIndirect, P-core QoS
│   │   ├── resources.mm        #   Heaps, buffers, textures, Tiled Resources Tier 4 (sparse), views, graveyard
│   │   ├── metalfx.mm          #   MTL4FXTemporalScaler, DXM-SR Next/v5/v4, MTL4FXTemporalDenoisedScaler, FXAA
│   │   ├── metalfx_cnn.inc     #   DXM-SR Next V2 DeepReuse / MS2L-C8 + v5/v4 Metal kernels (+ *_weights.inc)
│   │   ├── raytracing.mm       #   DXR 1.1 Inline RayQuery BLAS/TLAS descriptors & acceleration-structure graveyard
│   │   ├── shader.mm           #   Apple MSC root signatures, GS/Tess->Mesh pipelines, async PSOs, disk cache
│   │   ├── dxil_patch.cpp      #   DXC-based DXIL rewrites (Apple7 64-bit UMax emulation & typed-buffer offsets)
│   │   ├── present.mm          #   CAMetalLayer, HDR10 PQ->EDR shader, FG OSD, capture/Cmd+Tab guards, watchdog
│   │   ├── pacing.mm           #   Window/Space visibility, display sync, frame-latency pacing
│   │   ├── framegen.mm         #   ANR FG-V.B20 2x/3x orchestrator & async drawable presenter (+ anr_runtime.mm)
│   │   ├── hud.mm              #   MTLHUDService overlay + unprivileged pmgr/IOReport/AppleSMC MHz & W telemetry
│   │   └── nanite.mm, peek.mm  #   UE5 Nanite page-request filter & per-pass intermediate render-target debugger
│   ├── d3d11-d3d10/            # Native macOS arm64 winemetal.so (Direct3D 11 / 10 -> Metal 4, derived from DXMT)
│   │   ├── unix/               #   winemetal_metal4.{h,m} (MRC Metal 4 backend), winemetal_unix.c (Metal 3), cache.c
│   │   └── airconv_dlopen.c    #   Dynamic SM50* shader-converter forwarder -> winemetal.so.protium
│   ├── ngx_metalfx/            # Drop-in nvngx.dll -> MetalFX / DXM-SR Next / Ray Reconstruction / ANR FG
│   ├── nvapi/                  # Drop-in nvapi64.dll for NVIDIA Streamline / Reflex / DLSS 2x & 3x MFG
│   ├── ags_metal/              # Drop-in amd_ags_x64.dll (AGS 5.0.x HDR detection for ELDEN RING)
│   ├── wine/                   # Wine PE entry points & __wine_unix_call dispatch tables
│   └── linux_engine/           # Optional Linux engine bridge (guest d3d12.so + host FEX thunk plugin)
├── patches/                    # 16 DualSense patches, 24 Wine engine patches, Recall mouselook, DXC dxilconv port
├── tests/                      # 45+ native/Wine Metal 4 validation tests (m1..m4_*, m4_hairworks, m4_constdiv, m4_p2_checks, m4_d3d11.c)
├── tools/
│   ├── steam-tool/             # Modular Steam Play tool (run, ue_config.sh, pad_config.sh, mods_hw.sh, detect_api.py, apple_hw.py)
│   ├── linux-engine/           # Build & run scripts for the optional Linux EAC engine
│   ├── doctor.py, cache_gc.py  # Zero-sudo environment health checker & LRU/OS-build shader/PSO cache GC
│   └── *.sh                    # install.sh, uninstall.sh, package.sh, build_wine_patches.sh, update_upstream.sh
├── Makefile, d3d11.mk, wine.mk, x64.mk
└── docs/                       # HUONG-DAN.md (Vietnamese guide), NOTES.md (lab notebook), comparison captures
```

### Verification Suites

| Test Suite | Command | Coverage |
|---|---|---|
| **Native Metal 4 (All)** | `make -j8 && make test` | **54+** `MTL_DEBUG_LAYER=1` validation runs across **43+** programs: D3D12 runs (clears, bindless, `ExecuteIndirect`, GS/Tess/Mesh shaders, `m4_hairworks` combined `VS+HS+DS+GS+PS` + RGB32 typed buffers + `VS`/`GS` Stream Output, Apple7 64-bit atomics, Enhanced Barriers, Tiled Resources Tier 4, DXR 1.1 RayQuery, `MTL4FX` Denoiser, unaligned typed views, wave ops, heap aliasing, async PSOs, FP16, late-vertex fences) + `d3d11-d3d10` (`DXMT_METAL4=1` and `DXMT_METAL4=0`) + Vulkan `m4_vk_test`. |
| **D3D11/D3D10 Standalone** | `make -f d3d11.mk test` | `tests/m4_d3d11.c` exercising lifecycle, blit, compute, all 4 draw kinds, events, fences, `MTL4FX` spatial scaling, specialized pipelines, binary archives, tracked/untracked barriers, and 2000-draw micro-benchmark in both Metal 4 and Metal 3 modes. |
| **Wine x86-64 + FEX** | `make -f x64.mk test` | **15** production-path runs across **13** `x86-64` PE tests under FEX → `ARM64X` DLLs → `d3d12.so` (`MTL_DEBUG_LAYER=1`), including windowed swapchain, present watchdog stall recovery, spatial upscale, `m4_meshshader`, `m4_dualsrc`, `m4_nvapi`, and `m4_ngx`. |
| **Wine ARM64** | `make -f wine.mk test` | Native `aarch64` Windows PE suite under Wine. |
| **Linux Engine** *(optional)* | `tools/linux-engine/run.sh -t 120 -- <exe>` | Runs the x64 tests and EAC titles inside Linux Wine on `voile-lkd`/FEX presenting via `wsd`. |

---

## 8. Credits and License

Tessera-macos stands on the shoulders of extraordinary open-source and platform engineering across the Wine, Proton, macOS graphics, controller, and upscaling communities. Deepest gratitude to the authors and maintainers of:

- **Runtime, Wine & Emulation:** [Protium](https://github.com/0xLeathery/protium) (*Ethan Hurst*), [Valve Proton](https://github.com/ValveSoftware/Proton), [Wine](https://gitlab.winehq.org/wine/wine) & CrossOver `winemac.drv`, [FEX-Emu](https://github.com/FEX-Emu/FEX) (*Ryan Houdek* & team), [llvm-mingw](https://github.com/mstorsjo/llvm-mingw) (*Martin Storsjö*), [NotProton](https://github.com/NotProtonNot/NotProton) (GPL-3 Steam Play hook).
- **Graphics Translation & Inspiration:** [DXMT](https://github.com/3Shain/dxmt) (*Zhenbo Li / `3Shain`*, LGPL-2.1+ — foundation of `src/d3d11-d3d10/` and inspiration for our PE/Unix bridge & hazard tracking), [Mullion](https://github.com/dttdrv/mullion) (*`dttdrv`*), [vkd3d-proton](https://github.com/HansKristian-Work/vkd3d-proton) (*Hans-Kristian Arntzen* & contributors), [DXVK](https://github.com/doitsujin/dxvk) (*Philip Rebohle*, *Joshua Ashton* & contributors), [MoltenVK](https://github.com/KhronosGroup/MoltenVK) (*Bill Hollings*), [apple-silicon-port-factory](https://github.com/mweinbach/apple-silicon-port-factory) (*`mweinbach`*), [wine-msync](https://github.com/marzent/wine-msync) (*`marzent`*).
- **Wine, Controller & Input Patches:** [MacGameFix](https://github.com/MathiasKowoll/MacGameFix) (*Mathias Kowoll*, LGPL-2.1+ — DualSense USB/BT haptics & adaptive triggers stack and ARM64 Wine engine fixes), [MetalSharp-Wine](https://github.com/metalsharp/MetalSharp-Wine) (LGPL-2.1+ — macOS Wine engine fixes), [Recall](https://github.com/AsherJN/recall) (*`AsherJN`*, Apache-2.0 — raw `GCMouse` mouselook).
- **Compilers, SDKs, Upscaling & Frame Generation:** [Apple Metal 4, MetalFX & Metal Shader Converter](https://developer.apple.com/metal/shader-converter/), [DirectXShaderCompiler (DXC)](https://github.com/microsoft/DirectXShaderCompiler) & [DirectX-Headers](https://github.com/microsoft/DirectX-Headers), [AMD FidelityFX SDK](https://github.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK), [fsr4-native-macos](https://github.com/UzenUPoZiTiV4ik/fsr4-native-macos) (*`UzenUPoZiTiV4ik`*), [OptiScaler](https://github.com/optiscaler/OptiScaler) (*`cdozdil`* & community), HelixSR & Epic Games UE macOS engineering.

### License

Tessera-macos is free software licensed under the **GNU Lesser General Public License v2.1 or later** ([LICENSE](LICENSE)).
Upstream components in the runtime and build tree (Protium, Wine, FEX-Emu, DXMT, MacGameFix, MetalSharp-Wine, Recall, Microsoft DirectX-Headers / DXC, AMD FidelityFX headers, and Apple Metal Shader Converter) retain their respective licenses and copyrights. Game titles and diagnostic screenshots in `docs/` belong to their respective owners and are used strictly to document interoperability.
