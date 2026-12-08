<div align="center">

# Tessera-macos

**Native Direct3D 12 & Direct3D 11/10 → Metal 4 translation stack for Windows games on Apple Silicon.**

[![D3D12](https://img.shields.io/badge/Direct3D_12-Metal_4-0A84FF?style=flat-square)](#2-core-subsystems)
[![D3D11/10](https://img.shields.io/badge/Direct3D_11%2F10-Metal_4-32ADE6?style=flat-square)](#2-core-subsystems)
[![ABI](https://img.shields.io/badge/ABI-ARM64X_%2B_FEX_JIT-30D158?style=flat-square)](#1-system-architecture)
[![Upscaler](https://img.shields.io/badge/Upscaler-DXM--SR_Next_%28MetalFX_%2B_CNN%29-BF5AF2?style=flat-square)](#2-core-subsystems)
[![FrameGen](https://img.shields.io/badge/Frame_Gen-ANR_2x_%2F_3x-FF9F0A?style=flat-square)](#2-core-subsystems)
[![Platform](https://img.shields.io/badge/macOS_26%2B-Apple_Silicon-5E5CE6?style=flat-square)](#5-quick-start-and-build)
[![License](https://img.shields.io/badge/License-LGPL--2.1%2B-64D2FF?style=flat-square)](LICENSE)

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
| **Direct3D 12** | Native **`d3d12mtl`** → **Metal 4** (`d3d12.dll` + `dxgi.dll` + `d3d12.so`) | Enhanced Barriers, Tiled Resources Tier 4, opt-in DXR 1.1 Inline RayQuery, Mesh/GS/Tess pipelines, Apple7 64-bit atomic emulation (UE5 Nanite), `DXM-SR Next`, `MTL4FX` Ray Reconstruction, `ANR 2x/3x` FG |
| **Direct3D 10 / 11** | Native **`d3d11-d3d10`** → **Metal 4** (`winemetal.so`, derived from [3Shain/dxmt](https://github.com/3Shain/dxmt)) | `MTL4CommandQueue`, pooled `MTL4CommandAllocator`s, `MTL4Compiler`, `MTL4ArgumentTable`, stage-scoped hazard barriers (`~3.1×` faster CPU draw encode vs Metal 3); instant Metal 3 fallback (`-dxm-d3d11-metal3`) |
| **Vulkan** | **KosmicKrisp** (Vulkan → Metal, bundled runtime) | Automatic routing for Vulkan-native Windows titles |
| **Direct3D 8 / 9, OpenGL** | Wine **`wined3d`** (bundled runtime) | Legacy Direct3D & OpenGL compatibility |

- **Override or auto-recover:** pass `-dxm-api=dx12|dx11|vulkan|dx9|auto` (or `-dxm-dx11`) to force a path. If a D3D12 launch crashes within `30 s`, the next launch automatically falls back to D3D11 (`<prefix>/tessera-api`).
- **Apple Silicon scaling:** detects GPU families from **Apple7 (M1)** through **Apple12**; 64-bit texture atomics are automatically emulated below Apple9 (`M1`/`M2`) and native from `M3+`. Developed and measured on **MacBook Pro 16" M1 Pro (16-core GPU, 16 GB RAM, macOS 26/27+)**.

---

## 1. System Architecture

Tessera-macos splits work cleanly across Wine's PE/Unix boundary: `ARM64X` Windows DLLs execute natively alongside `x86-64` game code running under FEX, crossing into macOS `arm64` Metal 4 unix libraries (`d3d12.so` and `winemetal.so`) with minimal per-submit overhead.

```mermaid
flowchart TB
  subgraph Host["1. Launcher & Patched Wine Host (macOS arm64)"]
    direction LR
    Steam["Steam for macOS"] --> Tool["Steam Play Tool (run + ue/pad/mods modules)"]
    Tool --> Launch["steamplay-launch (bundled launcher)"]
    Launch --> Wine["Wine 11 Runtime (ARM64EC + fsync + 34 Wine/DualSense patches)"]
  end

  subgraph Guest["2. Windows Process Space (PE / ARM64X)"]
    direction TB
    Game["Windows Game (.exe, x86-64)"]
    FEX["FEX-Emu JIT (x86-64 -> ARM64 + Hardware TSO)"]
    Shims["Drop-in Shims (nvngx.dll + nvapi64.dll + amd_ags_x64.dll)"]
    FE12["D3D12 Frontend (d3d12.dll + dxgi.dll: COM & Compact Stream)"]
    FE11["D3D11 / D3D10 Frontend (d3d11.dll + d3d10*.dll + winemetal.dll)"]

    Game -->|"CPU Instructions"| FEX
    Game -->|"DLSS SR / RR / FG & AGS HDR"| Shims
    Game -->|"ID3D12* / IDXGI*"| FE12
    Game -->|"ID3D11* / ID3D10*"| FE11
    Shims -->|"Private GUID Commands"| FE12
  end

  subgraph Back12["3A. Native D3D12 -> Metal 4 Backend (d3d12.so)"]
    direction TB
    Replay["Stream Replay (MTL4CommandQueue, Enhanced Barriers, Sparse Tiles, RayQuery)"]
    Shaders["Shader Engine (dxilconv -> DXC Patcher -> Apple MSC -> Async MTL4Compiler)"]
    SR["DXM-SR Next (MTL4FXTemporalScaler + V2 DeepReuse CNN + MTL4FX Denoiser)"]
    FG["ANR Neural Frame Gen (2x / 3x Optical Flow + Async Presenter)"]
    Pres["Present & Telemetry (HDR10 PQ->EDR, Cmd+Tab Guard, Unprivileged MHz/W HUD)"]

    Replay --> Shaders
    Replay --> SR
    SR --> FG
    FG --> Pres
  end

  subgraph Back11["3B. Native D3D11 / D3D10 -> Metal 4 Backend (d3d11-d3d10 / winemetal.so)"]
    direction TB
    WM4["MTL4 Backend (MTL4CommandQueue, ArgumentTables, Stage-Scoped Barriers, MTL4FX)"]
    Airconv["SM50 Airconv Forwarder (airconv_dlopen -> winemetal.so.protium)"]
    WM4 --> Airconv
  end

  subgraph Silicon["4. Apple Silicon Hardware (Apple7 - Apple12 SoC)"]
    direction LR
    Pcore["Firestorm / Avalanche P-Cores (2-Tier QoS Pinned)"]
    TBDR["Apple TBDR GPU (Unified Memory)"]
    XDR["Liquid Retina XDR Display (Direct-to-Display / EDR)"]
  end

  Wine --> Guest
  FE12 ==>|"__wine_unix_call (1 call / submit)"| Replay
  FE11 ==>|"146 __wine_unix_call thunks"| WM4
  FEX --> Pcore
  Shaders --> TBDR
  Replay --> TBDR
  WM4 --> TBDR
  Pres --> XDR

  classDef host fill:#1e293b,stroke:#64748b,color:#f8fafc
  classDef guest fill:#1e3a5f,stroke:#60a5fa,color:#f8fafc
  classDef back12 fill:#14532d,stroke:#4ade80,color:#f8fafc
  classDef back11 fill:#164e63,stroke:#22d3ee,color:#f8fafc
  classDef hw fill:#3b0764,stroke:#c084fc,color:#f8fafc
  class Steam,Tool,Launch,Wine host
  class Game,FEX,Shims,FE12,FE11 guest
  class Replay,Shaders,SR,FG,Pres back12
  class WM4,Airconv back11
  class Pcore,TBDR,XDR hw
```

---

## 2. Core Subsystems

### Native Metal 4 Graphics Backends

| Subsystem | Technical Design | Measured Impact / Status |
|---|---|---|
| **Direct3D 12 → Metal 4 Core** (`src/frontend/`, `src/backend/`) | Records `ID3D12GraphicsCommandList` calls into a compact binary stream on the PE side and replays into `MTL4CommandBuffer`s. Bindless descriptor heaps map 1:1 to MSC `IRDescriptorTableEntry` buffers. Supports **Enhanced Barriers (`Barrier()`)**, **Tiled Resources Tier 4** (`MTLHeap` sparse mapping + `UpdateTileMappings`), **opt-in DXR 1.1 Inline RayQuery** (BLAS/TLAS + `-dxm-rt`), deferred TBDR clears, and cross-queue `zero_event` synchronization. | `0.47 µs` CPU per `ExecuteIndirect` draw (batched GPU pre-pass); `+44%` FPS after aligning `QueryVideoMemoryInfo`; `+29%` FPS from batched indirect compute runs. |
| **Shader Pipeline & Apple7 Emulation** (`shader.mm`, `dxil_patch.cpp`) | Converts legacy `SM5` (`DXBC`) via macOS-ported `dxilconv`. Before Apple's **Metal Shader Converter (MSC)** runs, `dxil_patch.cpp` rewrites DXIL via per-thread DXC instances to: **(1)** emulate missing M1/M2 64-bit `InterlockedMax` using compact cache-staggered linear buffers (`D3D12MTL_A64_COMPACT` + `EarlyZ`, saving `343–391 MB` VRAM) and `3 × 32-bit` atomics; **(2)** encode sub-16B `Buffer<T>` offsets into view width (`16k + off`). Geometry shaders, tessellation, and D3D12 Mesh/Amplification Shaders (Tier 1) run on Metal 4 **Mesh Pipelines**. Async PSO compilation (`8 ms` grace window) + disk cache. | Enables **UE5 Nanite** on M1 GPUs (`13 → 17.5 fps` in heavy geometry with full foliage), fixes UE4 GS shadows/fog (*Lies of P*), and eliminates unaligned skin-cache stalls. |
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
| **HDR10 EDR, AGS HDR & Lifecycle** (`present.mm`, `pacing.mm`, `ags.cpp`) | Keeps 10-bit SDR (`R10G10B10A2_UNORM` + `G22_P709`) on integer `BGR10A2Unorm + sRGB` (zero double-gamma washout). Decodes HDR10 PQ (`G2084_P2020`) via `present_pq_edr_fs` (`ST.2084 PQ + BT.2020 → Extended Linear sRGB`) on `RGBA16Float` EDR. Drop-in `amd_ags_x64.dll` unlocks HDR10 in AGS-only titles (*ELDEN RING*). Passive `NSNotificationCenter` observers + `1 s` present watchdog prevent `Cmd+Tab` hangs. | Pure `0-nit` mini-LED blacks and `1000-nit` XDR peaks in both Direct-to-Display and Composited modes; freeze-free `Cmd+Tab`. |
| **P-Core QoS & Unprivileged Hardware HUD** (`backend.mm`, `hud.mm`) | Two-tier Mach/pthread QoS steering pins Game/Present/Submit/ANR threads to Tier-1 `USER_INTERACTIVE` (`prio 47`) and sweeps Wine/FEX/UE TaskGraph workers to Tier-2 `USER_INITIATED` (`prio >= 37`) on P-cores off M1's 2 E-cores. Custom `MTLHUDService` metrics show live FEX JIT `ms/s`, unprivileged **CPU/GPU `%`, `MHz` & `Watts`** (`pmgr` + `IOReport` + `AppleSMC`), `DXM-SR`, and `ANR 2x/3x` base → output FPS. | **`96%` P-core residency** in *Expedition 33*; full hardware telemetry without `sudo`. |

### Wine 11 Platform, DualSense, Modding & Optional Linux Engine

| Subsystem | Technical Design | Key Capabilities |
|---|---|---|
| **DualSense / Edge Full Stack** (`patches/dualsense/`, 16 patches + `pad_config.sh`) | Ported from [MacGameFix](https://github.com/MathiasKowoll/MacGameFix) + Tessera integration (`0017`). Shows Bluetooth DualSense/Edge as a wired USB pad (`-dxm-pad-bt-wired`, default on) with virtual 4-channel audio endpoint and **3 kHz Bluetooth haptics** (`257-tap` windowed-sinc filter), adaptive trigger presets (`-dxm-trigger-l2`/`r2`), DualShock 4 emulation (`-dxm-pad-ds4`), rumble-to-haptics synth, XInput bridge modes, quiet stick deadzone, and `in^N` rumble gamma (`-dxm-rumble`). | Native PlayStation prompts, 3 kHz haptics, and adaptive triggers over both USB and Bluetooth; live `pad.conf` reload. |
| **18 Wine Engine Patches + Recall Mouselook** (`patches/wine-engine/`, `build_wine_patches.sh`) | Ported from [Recall](https://github.com/AsherJN/recall), [MacGameFix](https://github.com/MathiasKowoll/MacGameFix), and [MetalSharp-Wine](https://github.com/metalsharp/MetalSharp-Wine): raw `GCMouse` mouselook without cursor-warp stalls, HAGS (`HwSchMode=2`), MacBook notch safe area, `posix_spawn` (eliminating 4–14 s subprocess freezes), ARM64 unaligned `IO_STATUS_BLOCK` fix, dual-stack IPv4 socket options & `TCP_NOOPT` (`-dxm-tcp-noopt`), Apple Silicon display modes, 8.3 short-name skip, USB vendor HID passthrough. | Single-command rebuild & verify via `tools/build_wine_patches.sh`. |
| **Auto Proxy-DLL Mod Loader & HW Identity** (`mods_hw.sh`, `apple_hw.py`) | Automatically scans game directories for drop-in proxy mods (`dinput8.dll`, `winmm.dll`, `version.dll`, `dwmapi.dll`, etc. — e.g. translations, CET, REFramework) and registers Wine `n,b` overrides (`-dxm-dll=` to add more, `-dxm-no-mods` to disable). Auto-reports real Apple Silicon GPU/CPU names and clocks in DXGI and Wine Registry/WMI (`-dxm-gpu-name`, `-dxm-cpu-name`, `-dxm-no-hw-id`). | Zero-config mod loading and accurate system info out of the box. |
| **Optional Linux Engine** (`src/linux_engine/`, `tools/linux-engine/`, `-dxm-linux`) | Runs `x86-64` Linux Wine on `voile-lkd`/FEX with our D3D12 backend as a FEX thunk plugin (`libtessera_bridge.dylib`), presenting through `wsd` memfd frames and Valve's Linux `steamclient.so` bridged to Mac Steam. | Enables games whose **Easy Anti-Cheat** ships a Linux module (*ELDEN RING* reaches title screen at 60 fps with EAC on). |

---

## 3. Deep-Dive Pipelines

<details>
<summary><b>🔬 Click to expand architecture sequence & pipeline diagrams (Frame Gen, Shaders, HDR10 EDR)</b></summary>

### 3.1 Frame Execution, `DXM-SR Next` & `ANR 2x/3x` Async Presentation

```mermaid
sequenceDiagram
  autonumber
  participant Game as Game Thread (x86-64 / FEX)
  participant FE as Frontend (d3d12.dll + nvngx.dll)
  participant GPUQ as Backend Replay (d3d12.so / q->mtl)
  participant ANRW as Async Presenter (A->worker / A->pq)
  participant Disp as CAMetalLayer (XDR Display)

  Game->>FE: Record CommandLists + DLSS Evaluate (Color, Depth, MV, Reactive)
  FE->>FE: Serialize D3D12 + private MetalFX commands into stream
  Game->>FE: ExecuteCommandLists()
  FE->>GPUQ: __wine_unix_call (single batch submit)
  GPUQ->>GPUQ: Sync zero_event -> Batched EI pre-pass -> Render/Compute passes
  GPUQ->>GPUQ: MTL4FXTemporalScaler -> DXM-SR Next V2 (16-ch ctx 1:2 + MS2L-C8 TNR)
  Game->>FE: DLSS-G Evaluate (Depth, Motion, HUDLess) + Present()
  FE->>GPUQ: swapchain_present()
  GPUQ->>GPUQ: Encode ANR V.B20 in-order (1 phase for 2x, 2 phases for 3x) + HUD blend
  GPUQ-->>ANRW: Signal timeline event & hand off ping-pong output set (0.0 ms stall)
  ANRW->>Disp: Drawable 1: Gen Frame 1 (immediate)
  ANRW->>Disp: Drawable 2: Gen Frame 2 (paced +1/3 period in 3x mode)
  ANRW->>Disp: Drawable 3: Real Frame (paced +1/2 or +2/3 period)
```

### 3.2 Multi-Stage Shader Translation & Apple7 Patching

```mermaid
flowchart LR
  In["Game Bytecode"] --> CheckSM{"Shader Model?"}
  CheckSM -->|"SM 5.x (DXBC)"| Conv["dxilconv (macOS port)"]
  CheckSM -->|"SM 6.x (DXIL)"| PatchCheck{"Needs Apple7 / Metal Patch?"}
  Conv --> PatchCheck

  PatchCheck -->|"Unaligned Buffer<T>"| Typed["Encode width = 16k + off & add (dim & 15) in DXIL"]
  PatchCheck -->|"64-bit UMax on M1/M2"| A64["Rewrite to Compact Buffer + Early-Z Load + 3x 32-bit Atomics"]
  PatchCheck -->|"Clean DXIL"| MSC["Apple Metal Shader Converter (RootSig + GS/Tess -> Mesh)"]

  Typed --> MSC
  A64 --> MSC
  MSC --> Cache["Disk Cache (~/Library/Caches/d3d12mtl/msc)"]
  Cache --> Async["Async MTL4Compiler Pool (8 ms grace -> Proxy PSO)"]
  Async --> PSO["Native Apple GPU Pipeline State"]

  classDef st fill:#1e293b,stroke:#94a3b8,color:#f8fafc
  classDef patch fill:#7c2d12,stroke:#fb923c,color:#f8fafc
  classDef msc fill:#14532d,stroke:#4ade80,color:#f8fafc
  class In,CheckSM,Conv,PatchCheck,Cache,Async st
  class Typed,A64 patch
  class MSC,PSO msc
```

### 3.3 Color Management & HDR10 → macOS Extended Linear EDR

```mermaid
flowchart LR
  subgraph Swap["Game Swapchain Output"]
    SDR8["8-bit RGBA8 / BGRA8 (SDR)"]
    SDR10["10-bit RGB10A2 (SDR G22_P709)"]
    HDR10["10-bit RGB10A2 (HDR10 ST.2084 PQ + BT.2020)"]
    SCRGB["16-bit RGBA16Float (scRGB Linear)"]
  end

  SDR8 -->|"present_fs (1:1)"| L_SDR["CAMetalLayer: BGRA8Unorm + kCGColorSpaceSRGB"]
  SDR10 -->|"present_fs (1:1, no FP16 double-gamma)"| L_SDR10["CAMetalLayer: BGR10A2Unorm + kCGColorSpaceSRGB"]
  HDR10 -->|"present_pq_edr_fs (PQ -> nits/203 + BT.2020->709)"| L_EDR["CAMetalLayer: RGBA16Float + ExtendedLinearSRGB (EDR)"]
  SCRGB -->|"present_fs (Linear)"| L_EDR

  L_SDR --> Panel["MacBook Pro XDR Panel (Pure 0-nit Black)"]
  L_SDR10 --> Panel
  L_EDR --> Panel

  classDef sdr fill:#1e3a5f,stroke:#60a5fa,color:#f8fafc
  classDef hdr fill:#581c87,stroke:#c084fc,color:#f8fafc
  classDef out fill:#14532d,stroke:#4ade80,color:#f8fafc
  class SDR8,SDR10,L_SDR,L_SDR10 sdr
  class HDR10,SCRGB,L_EDR hdr
  class Panel out
```

</details>

---

## 4. Compatibility and Benchmarks

Measured on **MacBook Pro 16" M1 Pro (16-core GPU, 16 GB RAM, macOS 27.3)** at `1728×1117`, `0` GPU errors across all runs.

### Tested AAA Titles (Direct3D 12 → Metal 4)

| Game | Engine | Key Features Exercised | Performance (M1 Pro) | Status |
|---|---|---|---|---|
| **Clair Obscur: Expedition 33** (`1903340`) | Unreal Engine 5.4 | Emulated 64-bit Nanite (+ page-request guard), VSM SMRT, `DXM-SR Next`, `ANR 2x/3x` FG, Direct Display Capture, P-Core QoS, raw DualSense | **`32–38 fps`** base (`DXM-SR Next`, `+44%` Quality to `+86%` Ultra Perf vs Native `18.7 fps`) · **`~57 fps`** (`ANR 2x`) · **`77–99 fps`** (`ANR 3x`); heavy Nanite greenhouse `17.5 fps` (vs `13 fps` fallback) | **Playable** |
| **Lies of P** (`1627720`) | Unreal Engine 4.27 | `SM5` (`dxilconv`), Geometry-Shader → Mesh shadows & fog, `SubsurfaceProfile` skin LUTs, HDR10 PQ → XDR EDR, `DXM-SR` + FG | **`27–31 fps`** base (`+8%` over native FSR 3) · **`48–58 fps`** with Frame Generation | **Playable** |
| **Cyberpunk 2077** (`1091500`) | REDengine 4 | `WriteBufferImmediate`, pipeline libraries, missing-input zero VB, MSAA resolve, dual-source blend (mirror glass), logic ops (XOR via framebuffer fetch), DLSS SR + Reactive Mask + `2x/3x` MFG (`nvngx.dll` + `nvapi64.dll`), raw DualSense | **`~30–40 fps`** base (`1728×1117`, DLSS Quality `40.3 fps` with `DXM-SR Next` `-28.6%` lower grain vs raw MetalFX) · **`~56+ fps`** (`ANR 2x`) · **`75+ fps`** (`ANR 3x`); native FSR/XeSS run untouched | **Playable** |
| **ELDEN RING** (`1245620`) | FromSoftware Engine | Geometry-shader embers via `ExecuteIndirect` (MSC mesh emulation), `SV_CullDistance`, real occlusion queries, HDR10 via `amd_ags_x64.dll`, `-dxm-fg` & `-dxm-upscale`, optional `-dxm-linux` EAC engine | **`~30–37 fps`** native (`1728×1117`, High); **`36.8 fps`** with `-dxm-upscale`; **`56.8` (`2x`) / `79.6 fps` (`3x`)** with `-dxm-fg` | **Playable** *(fog denser than Windows)* |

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
| `runtime-d3d12mtl` | Wine 11 (`ARM64EC + FEX`) with our `d3d12.dll`/`dxgi.dll`/`d3d12.so`, `d3d11-d3d10` `winemetal.so`, NGX/NVAPI/AGS shims, and 34 DualSense/Wine patches |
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

# 5. (Optional) Build & install the 34 Wine/DualSense patches into the runtime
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
| `-dxm-hud` / `-dxm-no-hud` | Metal Performance HUD + live telemetry (FEX JIT, CPU/GPU `%`, `MHz`, `W`, draws/dispatches, `DXM-SR`, `ANR 2x/3x` FPS). |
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
| `-dxm-no-fsync` / `-dxm-fsync-stats[=s]` | Disables Wine `fsync` / logs thread wake statistics every `s` seconds. |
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
├── patches/                    # 16 DualSense patches, 18 Wine engine patches, Recall mouselook, DXC dxilconv port
├── tests/                      # 42+ native/Wine Metal 4 validation tests (m1..m4_*, m4_d3d11.c) + benchmarks
├── tools/
│   ├── steam-tool/             # Modular Steam Play tool (run, ue_config.sh, pad_config.sh, mods_hw.sh, detect_api.py, apple_hw.py)
│   ├── linux-engine/           # Build & run scripts for the optional Linux EAC engine
│   └── *.sh                    # install.sh, uninstall.sh, package.sh, build_wine_patches.sh, update_upstream.sh
├── Makefile, d3d11.mk, wine.mk, x64.mk
└── docs/                       # HUONG-DAN.md (Vietnamese guide), NOTES.md (lab notebook), comparison captures
```

### Verification Suites

| Test Suite | Command | Coverage |
|---|---|---|
| **Native Metal 4 (All)** | `make -j8 && make test` | **53** `MTL_DEBUG_LAYER=1` validation runs across **42** programs: 51 D3D12 runs (clears, bindless, `ExecuteIndirect`, GS/Tess/Mesh shaders, Apple7 64-bit atomics, Enhanced Barriers, Tiled Resources Tier 4, DXR 1.1 RayQuery, `MTL4FX` Denoiser, unaligned typed views, wave ops, heap aliasing, async PSOs, FP16, late-vertex fences) + 2 `d3d11-d3d10` runs (`DXMT_METAL4=1` and `DXMT_METAL4=0`). |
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
