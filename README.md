# Tessera-macos

**Windows games on Apple Silicon through Metal: our native Direct3D 12 → Metal 4 layer and `d3d11-d3d10` (Direct3D 10/11 → Metal 4, derived from DXMT), plus KosmicKrisp (Vulkan) and wined3d (Direct3D 8/9, OpenGL), behind one Steam Play tool that picks the path from the game.**

| The game uses | Tessera-macos runs it with |
|---|---|
| Direct3D 12 | our D3D12 → Metal 4 layer (MetalFX + DXM-SR upscaling, ANR frame generation) |
| Direct3D 10 / 11 | our `d3d11-d3d10` → Metal 4 layer (derived from DXMT; `-dxm-d3d11-metal3` / `DXMT_METAL4=0` falls back to Metal 3) |
| Vulkan | KosmicKrisp (Vulkan → Metal), in the bundled runtime |
| Direct3D 8 / 9, OpenGL | Wine's wined3d, in the bundled runtime |

The tool reads the game's executables (imports and the DLLs they load at run time, `tools/steam-tool/detect_api.py`);
`-dxm-api=dx12|dx11|vulkan|dx9` forces a path, and a D3D12 start that fails within 30 s falls back to D3D11 next time.
GPU families: Apple7 (M1) through Apple10+ (M5 and later) are detected at run time; 64-bit atomics (Nanite) are
emulated below Apple9 (M1, M2) and native from M3 (only M1 Pro is tested).

[![API](https://img.shields.io/badge/Graphics-Direct3D_12_%E2%86%92_Metal_4-0A84FF?style=flat-square)](#1-system-architecture)
[![Arch](https://img.shields.io/badge/ABI-ARM64X_%2B_FEX_JIT-30D158?style=flat-square)](#1-system-architecture)
[![Upscaler](https://img.shields.io/badge/Upscaler-DXM--SR_(MetalFX_%2B_CNN)-BF5AF2?style=flat-square)](#2-core-subsystems)
[![FrameGen](https://img.shields.io/badge/Frame_Gen-ANR_2x_%2F_3x-FF9F0A?style=flat-square)](#2-core-subsystems)
[![License](https://img.shields.io/badge/License-LGPL--2.1-64D2FF?style=flat-square)](LICENSE)

Optimized on **MacBook Pro M1 Pro (16-core Apple7 GPU, 16 GB unified memory, macOS 26/27+)**.
🇻🇳 Hướng dẫn tiếng Việt: [docs/HUONG-DAN.md](docs/HUONG-DAN.md) · 📓 Lab notebook: [docs/NOTES.md](docs/NOTES.md) · 🏛️ Initial design: [ARCHITECTURE.md](ARCHITECTURE.md)

> [!IMPORTANT]
> **A standalone runtime:** one installer (`Install Tessera.command`) sets up Wine 11 (ARM64EC + FEX, hardware TSO, fsync), the Steam Play tool and its launcher, with no other app needed at play time, and `Uninstall Tessera.command` takes it all out again. The Wine runtime and the launcher come from [Protium](https://github.com/0xLeathery/protium) (Ethan Hurst's macOS port of Valve's Proton); Tessera replaces its graphics stack (`vkd3d-proton → Vulkan → MoltenVK`) with a direct **Direct3D 12 → Metal 4** implementation. Experimental research project; not affiliated with Apple, Microsoft, AMD, Valve, or Epic Games.

---

## Contents

1. [System Architecture](#1-system-architecture)
2. [Core Subsystems](#2-core-subsystems)
3. [Deep-Dive Pipelines](#3-deep-dive-pipelines)
4. [Compatibility & Benchmarks](#4-compatibility--benchmarks)
5. [Quick Start & Build](#5-quick-start--build)
6. [Controls, Launch Flags & Configuration](#6-controls-launch-flags--configuration)
7. [Repository Layout & Test Suites](#7-repository-layout--test-suites)
8. [Credits, Prior Art & References](#8-credits-prior-art--references)

---

## 1. System Architecture

Tessera-macos splits execution cleanly across the Windows PE boundary (`ARM64X` DLLs running natively alongside `x86-64` game code under FEX) and a native macOS `arm64` Metal 4 unix library (`d3d12.so`), crossing Wine's boundary only once per command-queue submission.

```mermaid
flowchart TB
  subgraph Host["1. Launcher & Wine Host (macOS)"]
    direction LR
    Steam["Steam for macOS"] --> Tool["Steam Play Tool (tools/steam-tool/run)"]
    Tool --> Launch["steamplay-launch (bundled launcher)"]
    Launch --> Wine["Wine 11 Runtime (ARM64EC + fsync + winemac.drv)"]
  end

  subgraph Guest["2. Windows Process Space (PE / ARM64X)"]
    direction TB
    Game["Windows DX12 Game (.exe, x86-64)"]
    FEX["FEX-Emu JIT (x86-64 -> ARM64 + Hardware TSO)"]
    NGX["Drop-in NGX Bridge (nvngx.dll + nvapi64.dll)"]
    FE["Frontend: d3d12.dll + dxgi.dll (COM, Heaps, Compact Stream)"]

    Game -->|"CPU Instructions"| FEX
    Game -->|"DLSS SR / FG (NGX)"| NGX
    Game -->|"ID3D12* / IDXGI* Calls"| FE
    NGX -->|"Private GUID Commands"| FE
  end

  subgraph Backend["3. Native Metal 4 Backend (d3d12.so, macOS arm64)"]
    direction TB
    Replay["Stream Replay & Sync (MTL4CommandQueue, Argument Tables, Batched EI)"]
    Shaders["Shader Engine (dxilconv -> DXC Patcher -> Apple MSC -> Async PSOs)"]
    SR["DXM-SR Upscaler (MTL4FXTemporalScaler + CleanSR-v4 + learned v5 CNN)"]
    FG["ANR Neural Frame Gen (2x / 3x Optical Flow + Async Presenter)"]
    Pres["Presentation & HUD (HDR10 PQ->EDR, Cmd+Tab Guard, Live MHz/W HUD)"]

    Replay --> Shaders
    Replay --> SR
    SR --> FG
    FG --> Pres
  end

  subgraph Silicon["4. Apple Silicon Hardware (M1 Pro / Apple7+ SoC)"]
    direction LR
    Pcore["8 Firestorm P-Cores (2-Tier QoS Pinned)"]
    TBDR["16-Core TBDR GPU (Unified Memory)"]
    XDR["Liquid Retina XDR Display (Direct / EDR)"]
  end

  Wine --> Guest
  FE ==>|"__wine_unix_call (1 call / submit)"| Replay
  FEX --> Pcore
  Shaders --> TBDR
  Replay --> TBDR
  Pres --> XDR

  classDef host fill:#1e293b,stroke:#64748b,color:#f8fafc
  classDef guest fill:#1e3a5f,stroke:#60a5fa,color:#f8fafc
  classDef back fill:#14532d,stroke:#4ade80,color:#f8fafc
  classDef hw fill:#3b0764,stroke:#c084fc,color:#f8fafc
  class Steam,Tool,Launch,Wine host
  class Game,FEX,NGX,FE guest
  class Replay,Shaders,SR,FG,Pres back
  class Pcore,TBDR,XDR hw
```

---

## 2. Core Subsystems

| Subsystem | Technical Design | Measured Impact |
|---|---|---|
| **Direct3D 12 → Metal 4 Core** | Records `ID3D12GraphicsCommandList` calls into a compact binary stream on the PE side and replays them into `MTL4CommandBuffer`s. Descriptor heaps map 1:1 to shared `MTLBuffer`s of MSC `IRDescriptorTableEntry` structs. Deferred RTV/DSV clears fold into TBDR `MTLLoadActionClear`. Cross-queue `zero_event` tracking orders new-resource zeroing across graphics/compute queues. | `0.47 µs` CPU per `ExecuteIndirect` draw (batched GPU pre-pass); `+44%` FPS after aligning `QueryVideoMemoryInfo` to Metal's working set; `+29%` FPS from batched indirect compute runs. |
| **Shader Pipeline & M1 Emulation** | Legacy `SM5` (`DXBC`) converts via macOS-ported `dxilconv`. Before Apple's **Metal Shader Converter (MSC)** runs, `dxil_patch.cpp` rewrites DXIL via DXC to: **(1)** emulate missing Apple7 64-bit `InterlockedMax` using `3 × 32-bit` atomics + early-Z load skip on buffer-backed textures; **(2)** encode sub-16B `Buffer<T>` offsets into view width (`16k + off`). Geometry shaders, tessellation and D3D12 mesh/amplification shaders (Tier 1) run on Metal 4 **Mesh Pipelines**. PSOs compile asynchronously on worker threads (`8 ms` grace window). | Enables **UE5 Nanite** on M1 GPUs (`13 → 17.5 fps` in heavy geometry with full foliage), fixes UE4 GS shadows/fog (*Lies of P*), and eliminates unaligned skin-cache stalls. |
| **`DXM-SR` Hybrid Super-Resolution** | Drop-in `nvngx.dll` (`src/ngx_metalfx`) routes game DLSS inputs (`Color`, `Depth`, `MotionVectors`, `Jitter`) to `MTL4FXTemporalScaler`, followed by **DXM-SR v5**: our own small CNN (trained with MLX on Expedition 33 MetalFX-vs-native frames) on top of **`DXM-CleanSR-v4`**'s gated detail restoration on mid-contrast texture with a hard halo clamp, plus targeted VSM shadow-stipple denoising. Native AMD FSR and Intel XeSS DLLs run untouched. | `+8–10%` higher FPS than native FSR 3.1 compute; **+6.1 dB PSNR** over plain MetalFX on held-out still frames, +1.2 dB while the camera moves (v4 alone +2.9); ~2–3 % fps below v4. |
| **`ANR FG-V.B20` `2x / 3x` Frame Gen** | 33-dispatch packed FP16 optical-flow + frame-synthesis network running in-order on `q->mtl` (zero dual-queue contention on M1), paired with an async `QOS_CLASS_USER_INTERACTIVE` presenter queue (`CAMetalLayer` 3-drawable ceiling). Includes Reversed-Z camera plane protection, adaptive HUD-less UI compositing, and live **`Option + G` / `F9`** `2x ↔ 3x` switching with an on-screen Metal OSD badge. | *Expedition 33*: `~35 fps` base → **`~57 fps` (`2x`)** → **`77–99 fps` (`3x`)** with `0.0 ms` game-thread stall. |
| **HDR10 EDR & Window Lifecycle** | Keeps 10-bit SDR (`R10G10B10A2_UNORM` + `G22_P709`) on integer `BGR10A2Unorm + sRGB` to prevent double-gamma gray washout. When HDR10 PQ (`G2084_P2020` or UE `RGBA16Float` HDR scene output) is active, `present_pq_edr_fs` decodes **ST.2084 PQ + BT.2020 → Extended Linear sRGB (`nits / 203`)** on an `RGBA16Float` EDR layer. Passive `NSNotificationCenter` observers release drawables during `Cmd+Tab` to prevent Wine/Cocoa deadlocks. | Pure `0-nit` mini-LED blacks and `1000-nit` XDR highlights in both Direct-to-Display and Composited modes; freeze-free `Cmd+Tab`. |
| **P-Core QoS & Hardware HUD** | Two-tier Mach/pthread QoS steering pins **Game/Present**, **Render/Fence**, **Submit**, and **ANR Presenter** threads to Tier-1 `USER_INTERACTIVE` (`prio 47`) and sweeps UE TaskGraph workers to Tier-2 `USER_INITIATED` (`prio >= 37`) on Firestorm P-cores off M1's 2 E-cores. Custom `MTLHUDService` metrics show live FEX JIT `ms/s`, unprivileged **CPU/GPU `MHz` & `Watts`** (`pmgr` + `IOReport` + `AppleSMC`), `DXM-SR`, and `ANR 2x/3x` status. | `96%` P-core residency in *Expedition 33*; full hardware telemetry without `sudo`. |

---

## 3. Deep-Dive Pipelines

### 3.1 Frame Execution, `DXM-SR` & `ANR 2x/3x` Async Presentation

```mermaid
sequenceDiagram
  autonumber
  participant Game as Game Thread (x86-64 / FEX)
  participant FE as Frontend (d3d12.dll + ngx_metalfx)
  participant GPUQ as Backend Replay (d3d12.so / q->mtl)
  participant ANRW as Async Presenter (A->worker / A->pq)
  participant Disp as CAMetalLayer (XDR Display)

  Game->>FE: Record CommandLists + DLSS Evaluate (Upscale)
  FE->>FE: Serialize D3D12 + private MetalFX commands into stream
  Game->>FE: ExecuteCommandLists()
  FE->>GPUQ: __wine_unix_call (single batch submit)
  GPUQ->>GPUQ: Sync zero_event -> Batched EI pre-pass -> Render/Compute passes
  GPUQ->>GPUQ: MTL4FXTemporalScaler -> DXM-SR (Full CNN on jitter>=0 / Reproject on jitter<0)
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
  PatchCheck -->|"64-bit UMax on M1"| A64["Rewrite to Early-Z Load + 3x 32-bit Atomics"]
  PatchCheck -->|"Clean DXIL"| MSC["Apple Metal Shader Converter (RootSig + GS->Mesh)"]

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

---

## 4. Compatibility & Benchmarks

Measured on **MacBook Pro 16" M1 Pro (16-core GPU, 16 GB RAM, macOS 27.3)** at `1728×1117`, `0` GPU errors across all runs.

| Game | Engine | Key Features Exercised | Performance (M1 Pro) | Status |
|---|---|---|---|---|
| **Clair Obscur: Expedition 33** (`1903340`) | Unreal Engine 5.4 | Emulated 64-bit Nanite (+ page-request guard), VSM SMRT, `DXM-SR`, `ANR 2x/3x` FG, Direct Display Capture, P-Core QoS | **`35–38 fps`** base (`DXM-SR`) · **`~57 fps`** (`ANR 2x`) · **`77–99 fps`** (`ANR 3x`); heavy Nanite greenhouse `17.5 fps` (vs `13 fps` fallback) | **Playable** |
| **Lies of P** (`1627720`) | Unreal Engine 4.27 | `SM5` (`dxilconv`), Geometry-Shader → Mesh shadows & fog, `SubsurfaceProfile` skin LUTs, HDR10 PQ → XDR EDR, `DXM-SR` + FG | **`27–31 fps`** base (`+8%` over native FSR 3) · **`48–58 fps`** with Frame Generation | **Playable** |
| **Cyberpunk 2077** (`1091500`) | REDengine 4 | `WriteBufferImmediate`, pipeline libraries, missing-input zero VB, MSAA resolve, dual-source blend without a second output (mirror glass), logic ops (XOR via framebuffer fetch) | **`~30 fps`** in the first bar (Low, 1728×1117); MetalFX + `DXM-SR` upscaling and **`ANR 2x / 3x`** frame generation through the game's *DLSS* settings (`nvngx.dll` + `nvapi64.dll`); native FSR and XeSS DLLs run untouched | **Playable** |
| **ELDEN RING** (`1245620`) | FromSoftware in-house engine | Geometry-shader embers through ExecuteIndirect (MSC mesh emulation), `SV_CullDistance` → clip distances, real occlusion queries, HDR10 through our AMD AGS DLL (the game offers HDR only via AGS), Easy Anti-Cheat with its Linux module on the optional Linux engine (`-dxm-linux`) | **`~30 fps`** in Limgrave / Stormhill (`27–35 fps`, 1728×1117; ~37 at the Stormveil save, High) | **Playable** (fog still denser than on Windows) |

<details>
<summary><b>📸 Visual Comparisons & GPU Frame-Time Breakdown (click to expand)</b></summary>

### Upscaling: FSR 3.1 vs MetalFX / DXM-SR (`1728×1117`)
![Upscaling comparison](docs/img/cmp_upscale.jpg)

### Plain MetalFX vs `v4` vs `v5` (learned CNN) (same session, standing, 2026-12-02)
Left: MetalFX only, **34.8 fps**. Middle: v4 (`-dxm-no-nn`), **34.1–34.5 fps**. Right: **v5**, **~33.6 fps**: railing pattern, rock texture and the far boats resolve. Crops at 2×.
Held-out frames, PSNR vs native: MetalFX 31.73 dB, v4 +2.94 dB, **v5 +6.06 dB**.
![MetalFX vs v4 vs v5, flowers](docs/img/cmp_sr_v5_flowers.jpg)
![MetalFX vs v4 vs v5, railing](docs/img/cmp_sr_v5_rail.jpg)

### Upscalers compared (*Expedition 33*, greenhouse, quality mode 6 = 576×373 for FSR, 2026-11-30)
| Upscaler / frame generation | fps (shown) | Picture |
|---|---|---|
| MetalFX through the game's FSR | 38.3 | close to FSR 3.1 |
| FSR 3.1 (AMD's DLL) | 37.5 | a little more hair and leaf detail |
| MetalFX + AMD FSR frame generation | 64.1 | clean standing |
| TSR | 23.5 | smoothest, softest |

### ANR network size (`-dxm-anr-scale`, *Expedition 33*, 3x, 2026-12-02)
Generated frames, left to right: full size **77.6 shown / 25.9 real fps** · **0.8 + sharpening (default) 83.2 / 27.7** · 2/3 87.9 / 29.3 (visibly soft). In 2x: full ~59.6 / 29.8, 0.8 63.1 / 31.5. The real frames are always full size; ghosting while turning is not measured yet.
![ANR network size](docs/img/cmp_anr_scale.jpg)

### Nanite on M1: Fallback Meshes vs 64-Bit Atomic Emulation
![Nanite comparison](docs/img/cmp_nanite.jpg)

### Global Illumination: SSGI (Default) vs Lumen Light vs Full Lumen
![GI comparison](docs/img/cmp_gi.jpg)

### Virtual Shadow Maps vs Cascaded Shadows
![Shadows comparison](docs/img/cmp_shadows.jpg)

### UE4 Geometry-Shader Shadows Emulated via Metal 4 Mesh Pipelines (*Lies of P*)
![Lies of P GS shadows](docs/img/lies_of_p_gs_shadows.png)

### Per-Frame GPU Pass Breakdown (*Expedition 33*, M1 Pro)
![GPU time per frame](docs/img/gpu_time.svg)

</details>

---

## 5. Quick Start & Build

### Install (players): one click
1. Install **Steam for Mac**, sign in once.
2. Put the runtime archive (`tessera-runtime-*.tar.xz`, made with `tools/package.sh`) next to
   **`Install Tessera.command`**, and double-click it (or run `tools/install.sh --runtime <archive>` in Terminal).
3. Start Steam. Windows games default to **Tessera-macos**; a game's **Properties → Compatibility** lets you pick it
   (or `Tessera-macos: D3D12 only` / `D3D11 / DXMT only`) per game.

The installer puts everything into its root (`~/Library/Application Support/Tessera`; `~/projects/protium-release` on
the development Mac, where the existing game prefixes live):

| In the root | What it is |
|---|---|
| `runtime-d3d12mtl` | Wine 11 (ARM64EC + FEX) with our D3D12/DXGI, NGX/NVAPI/AGS DLLs and the winemac/winebus patches |
| `runtime-stock` | the same Wine with the stock `d3d12.dll`/`dxgi.dll` (an APFS clone, no extra space): DXMT, Vulkan, wined3d games |
| `steamplay` | the Steam Play launcher (prefix setup, Valve's Windows client DLLs, `steam.exe`); `third_party/protium-steamplay`, GPL-3, a separate program |
| `python` | an arm64 Python for the launcher |
| `compatdata/<appid>` | each game's Wine prefix (saves, settings) |

It also installs the compatibility tools into Steam, turns Steam Play on through
[NotProton](https://github.com/NotProtonNot/NotProton)'s Steam hook (GPL-3; downloaded into `/Applications` when missing,
you click its Install button once: no CrossOver needed, it only gates NotProton's own CrossOver tool on a CrossOver
licence), and pick `Tessera-macos` per game or as the default in Steam's Compatibility settings. With
`--no-notproton` (or no hook after 10 minutes) it falls back to Steam's platform switch `@sSteamCmdForcePlatformType linux`,
with installed Windows games and the default mapped to `tessera-macos`, and blocks Steam client updates in `steam.cfg` (an update would drop
the switch; `tools/install.sh --allow-steam-updates` lets Steam update again).

### Uninstall
Double-click **`Uninstall Tessera.command`** (or `tools/uninstall.sh`). It quits Steam, sets the games mapped to our
tools back to Steam's own choice, removes the tools, the platform switch (only if the installer wrote it: Steam then
shows Mac games only and removes the Windows installs it made through the switch) and the `steam.cfg` lines it added,
and deletes `runtime-stock`, `steamplay` and `python`. Game prefixes and saves stay; `--all` deletes the whole root too,
after asking.

### Build from source (developers)
Prerequisites:
- **Hardware / OS:** Apple Silicon Mac (`M1` or newer), **macOS 26+** (developed on `macOS 27.3`), Xcode Command Line Tools, CMake, Ninja, Python 3.
- **[Apple Metal Shader Converter](https://developer.apple.com/metal/shader-converter/):** installed at `/usr/local/lib/libmetalirconverter.dylib` and `/usr/local/include/metal_irconverter`.
- **[llvm-mingw](https://github.com/mstorsjo/llvm-mingw)** (`20261020` `ucrt` `macos-universal`) & an `ARM64EC` Wine import-lib tree (`winecrt0`, `ntdll`).
- A base runtime: an existing `runtime-d3d12mtl` (or an archive from `tools/package.sh`); for the very first one,
  Protium 0.7.0's signed Wine runtime (`PROTIUM_APP=<Protium.app>` for `make -f x64.mk install`). Its Wine loader carries
  Apple's `cross-architecture-support` entitlement (FEX's hardware TSO), which only a Developer ID build can have.
- *(Optional)* External `ANR FG-V.B20` weights at `<root>/anr_runtime_v20` for neural `2x/3x` Frame Generation (auto-detected when present).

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

# 3. Build & verify native macOS Metal 4 libraries (D3D12 + d3d11-d3d10 validation runs)
make -j8 && make test

# 4. Build ARM64X d3d12.dll/dxgi.dll + NGX/NVAPI/AGS shims + d3d12.so + d3d11-d3d10 winemetal.so into the runtime & test under Wine/FEX
make -f x64.mk install && make -f x64.mk test

# 5. Install into Steam; pack the runtime for other Macs
tools/install.sh
tools/package.sh
```

### Updating the upstream parts
`tools/update_upstream.sh --check` lists new releases of what Tessera takes from others (Protium's launcher,
DirectX-Headers, DXC; DXMT is reported, it reaches us inside Protium's runtime). Without `--check` it moves the pins, rebuilds,
runs `make test` and `make -f x64.mk test`, and commits + pushes only when all
pass; otherwise the old pins come back. `--no-push`, or name sources: `tools/update_upstream.sh protium dxc`.

---

## 6. Controls, Launch Flags & Configuration

### Live In-Game Hotkeys
| Shortcut | Action |
|---|---|
| **`Option + G`** or **`F9`** | Toggles Frame Generation live between **`ANR 2x` ↔ `ANR 3x`** (with top-left Metal OSD badge) whenever Frame Generation is enabled in the game's graphics menu. Turning FG off in-game sets HUD status to `Inactive`. |

### Steam Launch Options (`%command% -dxm-…`)
Steam on macOS blocks `VAR=val %command%` ("OS Error 260"), so pass `-dxm-…` flags **after** `%command%` (or persist settings in `~/Library/Application Support/Steam/compatibilitytools.d/d3d12-metal/d3d12-metal.conf`):

| Launch Flag | Description |
|---|---|
| *(empty)* | **Recommended defaults:** `DXM-SR` upscaling, `ANR 2x` FG (when in-game FG is on), emulated Nanite, VSM, SSGI, P-core QoS, Direct Display Capture, HDR10 EDR. |
| `-dxm-hud` | Enables Metal Performance HUD + custom telemetry (`D3D12 -> Metal 4` shader tasks, FEX JIT `ms/s` (with `-dxm-env:FEX_PROFILESTATS=1`), **CPU/GPU `%`, `MHz` & `Watts`**, draws/dispatches, **`DXM-SR`** scale, **`ANR 2x/3x`** FPS). |
| `-dxm-nanite-edge=N` | UE5 `r.Nanite.MaxPixelsPerEdge` (default `2` on M1: more clusters go to Nanite's compute rasteriser instead of the emulated HW-raster pixel shader; +3 % in *Expedition 33*, same picture; `1` = UE's own). |
| `-dxm-low-latency` | At most 1 presented frame unfinished on the GPU (`D3D12MTL_MAX_FRAME_LATENCY=1`); Unreal already keeps the queue short, so it saves ~2 ms. |
| `-dxm-allow-tearing` | Follow the game's VSync off (tears in full screen). By default every present is display-synced. |
| `-dxm-pad-xinput` / `-dxm-pad-raw` | PlayStation pads (DualSense, DualShock 4) appear as Xbox (XInput) pads / reach the game as themselves (PlayStation prompts, the pad's own rumble; needs our patched `winebus.sys`). Default: as themselves only when the game's executables name the DualSense (Cyberpunk 2077, Expedition 33); otherwise as Xbox pads (Elden Ring: pick PlayStation prompts in its Display settings). |
| `-dxm-rumble=N` | Rumble strength curve `out = in^N`: default `0.6` makes low and mid rumble stronger (a DualSense felt weak); `1` = exactly what the game sends. |
| `-dxm-no-mouselook` | Turns off mouselook: by default the game gets the mouse's own motion (`GCMouse`, every report) while it hides the cursor, instead of Wine warping the Mac pointer (ported from [Recall](https://github.com/AsherJN/recall); needs our patched `winemac.so`). |
| `-dxm-anr-scale=N` | ANR network size as a fraction of the output (default `0.8`; `1` = full). |
| `-dxm-anr-fg=2x\|3x` | Starts ANR Frame Generation in `2x` or `3x` mode (`Option + G` / `F9` still switches live). Without it, a game starts in the mode last picked with the hotkey (saved per game; `2x` the first time). |
| `-dxm-fg` | ANR Frame Generation for games without DLSS frame generation (Elden Ring): motion is estimated from the frames themselves (block matching at 1/4 size), no depth. Softer generated frames than with the game's own motion; pixels that did not change between the real frames (a still HUD) are kept from the real frame (`D3D12MTL_FG_HUD=0` off), moving HUD text can smear. Elden Ring: 32 → 56.8 shown (2x) / 79.6 (3x). Not with `-dxm-upscale`. |
| `-dxm-upscale` | For games without an upscaler: set the game to a lower resolution than the screen; MetalFX's spatial scaler brings it to the window's size, then our `DXM-SR` (as after the temporal upscale; `-dxm-no-sr` off), with no display mode change. Elden Ring at 1168x755: 36.8 fps vs ~32 at 1728x1117. The mouse may not line up with menus in games that do not scale it. |
| `-dxm-no-dlss` | Disables the `nvngx.dll` DLSS → MetalFX / ANR FG hook (native FSR and XeSS always use the game's own DLLs). |
| `-dxm-no-nn` / `-dxm-nn=N` | `DXM-SR` v4 only (no learned CNN) / strength of the learned CNN residual (default `1`). |
| `-dxm-no-sr` / `-dxm-sr-crisp=N` | Disables `DXM-SR` / sets its detail gain (default `0.5`). |
| `-dxm-no-nanite` / `-dxm-nanite` | UE5 Nanite off / on (default; through 64-bit atomic emulation on M1/M2, all clusters through Nanite's compute rasteriser: its HW raster path shadowed the ground). |
| `-dxm-fast-shadows` / `-dxm-no-fast-shadows` | Cascaded shadow maps (`CSM`) / UE5 Virtual Shadow Maps (`VSM`, default). |
| `-dxm-gi=game` | UE5 GI and reflections as the game sets them (its own Lumen; default). |
| `-dxm-lumen` / `-dxm-no-lumen` | Lightweight UE5 Lumen GI / screen-space GI + SSR instead of the game's GI. |
| `-dxm-foliage=<0..1>` | Overrides UE5 grass/foliage density scale (default `0.75` on M1). |
| `-dxm-no-hdr` | Forces SDR sRGB output even on XDR displays. |
| `-dxm-no-capture` | Keeps fullscreen windows composited by macOS WindowServer instead of Direct-to-Display capture. |
| `-dxm-linux` / `-dxm-no-linux` | Forces the experimental Linux engine (Easy Anti-Cheat games, e.g. ELDEN RING) / keeps the usual Wine path. By default every game uses the usual Wine path; the Linux engine runs only with `-dxm-linux`. |
| `-dxm-retina` | Exposes native 2× Retina pixel resolutions (e.g. `3456×2234`) to the game. |
| `-dxm-dx11` | Runs the game on our `d3d11-d3d10` (`Direct3D 11 / 10 → Metal 4`) path instead. |
| `-dxm-d3d11-metal3` | For D3D11/D3D10 games: falls back to the Metal 3 path inside `d3d11-d3d10` (`DXMT_METAL4=0`). |
| `-dxm-profile[-ms=N]` | Logs GPU pass utilization every `2 s` (and submits slower than `N ms`). |
| `-dxm-env:KEY=VALUE` | Passes any `D3D12MTL_*`, `D3D12METAL_*`, `DXMT_*`, `FSR4_*`, `MTL_*`, `WINE_FSYNC_*`, or `FEX_*` variable. |

<details>
<summary><b>🔧 Developer & Profiling Environment Variables (click to expand)</b></summary>

| Variable | Purpose |
|---|---|
| `D3D12MTL_PASS_PROFILE=1` | Per-encoder Metal 4 GPU timestamp profiler (logs top 25 passes every `5 s`). |
| `D3D12MTL_LIVE_FILE=<path>` | Hot-reloads `NAME=value` pairs twice per second for single-session A/B benchmarking. |
| `D3D12MTL_TRACE_FILE=<path>` / `D3D12MTL_TRACE=<s>` | Records submit/commit/GPU/fence timelines for GPU idle-gap analysis. |
| `D3D12MTL_MFX_SR=0` / `D3D12MTL_MFX_CRISP=N` / `D3D12MTL_MFX_NN=N` | Live: `DXM-SR` off / detail gain (0.5) / learned CNN strength (1; 0 = v4 only). |
| `D3D12MTL_QOS=0` / `D3D12MTL_PCORE_QOS=0` | Disables Tier-1/Tier-2 Firestorm P-core QoS thread steering. |
| `D3D12MTL_SCREENSHOT_DIR=<dir>` | Touch `<dir>/shot` to dump full-resolution `PPM` frames (real + ANR generated phases). |
| `D3D12MTL_PEEK_DIR=<dir>` | Dumps per-render-pass intermediate thumbnails to bisect rendering bugs. |
| `D3D12MTL_SKIP=<substr\|=exact>` | Skips draws/dispatches matching shader entry names to isolate visual/perf issues. |
| `D3D12MTL_NO_SHADER_CACHE=1` | Forces fresh DXIL → MSC shader conversion instead of reading `~/Library/Caches/d3d12mtl/msc`. |

</details>

---

## 7. Repository Layout & Test Suites

```text
tessera-macos/
├── include/            # d3d12mtl_abi.h (PE <-> Unix stream ABI) & d3d12mtl_metalfx.h (private MetalFX GUIDs)
├── src/
│   ├── frontend/       # ARM64X d3d12.dll: COM devices, heaps, PSOs, command recording, swapchain hotkey
│   ├── dxgi/           # ARM64X dxgi.dll: factory, adapter, BT.2020/SDR output modes, swapchain glue
│   ├── ngx_metalfx/    # Drop-in nvngx.dll -> MetalFX / DXM-SR / ANR FG bridge for DLSS
│   ├── nvapi/          # Drop-in nvapi64.dll for NVIDIA Streamline / Reflex / DLSS Frame Generation
│   ├── ags_metal/      # Drop-in amd_ags_x64.dll (AGS 5.0.x HDR detection for Elden Ring)
│   ├── wine/           # Wine PE entry points & __wine_unix_call dispatch tables
│   ├── d3d11-d3d10/    # Direct3D 11 / 10 -> Metal 4 unix library (winemetal.so, derived from 3Shain/dxmt)
│   ├── linux_engine/   # Linux engine bridge (x86-64 Linux Wine on voile-lkd/FEX): guest d3d12.so + host thunk plugin
│   └── backend/        # Native macOS arm64 d3d12.so (Metal 4):
│       ├── backend.mm          # Stream replay, barriers, batched ExecuteIndirect, resources, P-core QoS
│       ├── metalfx_cnn.inc     # DXM-SR: CleanSR-v4 landing + v5 learned CNN, shadow denoiser
│       ├── shader.mm           # MSC root signatures, GS->Mesh pipelines, async PSO compiler, disk cache
│       ├── dxil_patch.cpp      # DXC-based DXIL rewrites (M1 64-bit UMax emulation & typed-buffer offsets)
│       ├── present.mm          # CAMetalLayer, HDR10 PQ->EDR shader, FG OSD, capture & Cmd+Tab guards
│       ├── framegen.mm         # ANR FG-V.B20 2x/3x orchestrator & async drawable presenter
│       ├── anr_runtime.mm      # Packed V2 neural graph loader & Metal compute dispatcher
│       ├── hud.mm              # MTLHUDService overlay + unprivileged pmgr/IOReport/AppleSMC MHz & W telemetry
│       ├── nanite.mm           # UE5 Nanite out-of-range streaming page filter
│       └── peek.mm             # Per-pass intermediate render-target debugger
├── d3d11.mk            # Build & test rules for src/d3d11-d3d10 (native lib + drop-in Wine winemetal.so)
├── patches/            # macOS port patch for Microsoft DXC's dxilconv (SM5 DXBC -> DXIL)
├── tests/              # D3D12/Metal validation tests (m1..m4_*), d3d11-d3d10 test (m4_d3d11.c) + microbenchmark
├── tools/              # Steam Play launcher (steam-tool/run), installer, runner, keysend, scripts
└── docs/               # HUONG-DAN.md (Vietnamese guide), NOTES.md (lab notebook), comparison captures
```

| Test Suite | Command | Coverage |
|---|---|---|
| **Native Metal 4** | `make test` | Native D3D12 validation runs with `MTL_DEBUG_LAYER=1` (clears, bindless, `ExecuteIndirect`, GS→Mesh, M1 64-bit atomics, unaligned typed views, wave ops, heap aliasing, async PSOs, FP16, late-vertex fences) plus `d3d11-d3d10` (`m4_d3d11`) in both Metal 4 (`DXMT_METAL4=1`) and Metal 3 (`DXMT_METAL4=0`) modes. |
| **Wine ARM64** | `make -f wine.mk test` | Full D3D12 + windowed swapchain presentation suite as `aarch64` Windows PE binaries under Wine. |
| **Wine x86-64 + FEX** | `make -f x64.mk test` | Production game path (`x86-64` PE under FEX → `ARM64X` `d3d12.dll`/`dxgi.dll` → `d3d12.so`), including `m4_ngx` and `m4_nvapi` DLSS / Streamline tests. |
| **Linux engine** (experimental) | `tools/linux-engine/run.sh -t 120 -- /home/user/tests/X.exe` | The same x64 tests in x86-64 Linux Wine on voile-lkd/FEX (for games with Linux Easy Anti-Cheat), backend as a FEX thunk plugin, presents through `wsd`, Steam through Proton's lsteamclient and Valve's Linux client talking to the Mac's Steam. ELDEN RING reaches its title screen with EAC on. Build: `tools/linux-engine/build-wine.sh`, `build-bridge.sh`, `build-steam.sh`. |

---

## 8. Credits, Prior Art & References

Tessera-macos stands on the shoulders of extraordinary open-source and platform engineering across the Wine, Proton, Linux/macOS graphics, and upscaling communities. Deepest gratitude and respect go to the authors and maintainers of:

### Runtime, Wine & CPU Emulation Foundation
- **[Protium](https://github.com/0xLeathery/protium)** — *Ethan Hurst (`0xLeathery`)*: The native macOS port of Valve's Proton providing the Wine 11 `ARM64EC` runtime, macOS `fsync`, `steamplay-launch`, and notarized FEX loader that host Tessera-macos.
- **[Valve Proton](https://github.com/ValveSoftware/Proton)** — *Valve Corporation & CodeWeavers*: Steam Play compatibility tool architecture, prefix lifecycle, and Steam client bridging.
- **[Wine](https://gitlab.winehq.org/wine/wine)** & **CrossOver `winemac.drv`** — *Alexandre Julliard, CodeWeavers & the Wine team*: The PE/Unix split (`__wine_unix_call`) and macOS Cocoa `CAMetalLayer` window integration (`macdrv_functions`).
- **[FEX-Emu](https://github.com/FEX-Emu/FEX)** — *Ryan Houdek (`Sonicadvance1`) & the FEX-Emu team*: Fast `x86-64 → ARM64EC` JIT leveraging Apple Silicon hardware TSO and shared-memory JIT telemetry.
- **[llvm-mingw](https://github.com/mstorsjo/llvm-mingw)** — *Martin Storsjö (`mstorsjo`)*: Clang/LLD `ARM64EC` & `ARM64X` cross-compilation toolchain on macOS.

### Graphics Translation Layers & Architectural Inspiration
- **[DXMT](https://github.com/3Shain/dxmt)** — *Zhenbo Li (`3Shain`)*: Direct3D 11 / 10 → Metal translation layer (LGPL-2.1+); inspired our PE/Unix bridge, `winemac.drv` drawable hookup, and hazard-tracking insights ([#51](https://github.com/3Shain/dxmt/pull/51), [#73](https://github.com/3Shain/dxmt/pull/73)), and forms the foundation of our Metal 4 `src/d3d11-d3d10/` unix library.
- **[Mullion](https://github.com/dttdrv/mullion)** — *`dttdrv`*: Direct3D → Metal research fork whose cross-pass vertex overlap design directly inspired our `D3D12MTL_LATE_VERTEX` fence optimization and fast-math investigation.
- **[vkd3d-proton](https://github.com/HansKristian-Work/vkd3d-proton)** — *Hans-Kristian Arntzen (`HansKristian-Work`) & contributors*: The gold-standard D3D12 specification reference for root signatures, bindless descriptor heaps, and `ExecuteIndirect` semantics.
- **[DXVK](https://github.com/doitsujin/dxvk)** — *Philip Rebohle (`doitsujin`), Joshua Ashton & contributors*: Compact command-stream recording and state-cache patterns.
- **[MoltenVK](https://github.com/KhronosGroup/MoltenVK)** — *Bill Hollings & The Khronos Group*: Apple TBDR lessons on `MTLHeap` placement aliasing, concurrent pipeline compilation, and load/store actions.
- **[apple-silicon-port-factory](https://github.com/mweinbach/apple-silicon-port-factory)** — *`mweinbach`*: D3DMetal encoder and barrier-narrowing analysis ([#41](https://github.com/mweinbach/apple-silicon-port-factory/pull/41)).
- **[wine-msync](https://github.com/marzent/wine-msync)** — *`marzent`*: Mach semaphore synchronization design studied alongside Protium's `fsync`.

### Compilers, SDKs, Upscaling & Neural Frame Generation
- **[Apple Metal 4, MetalFX & Metal Shader Converter](https://developer.apple.com/metal/shader-converter/)** — *Apple Inc.*: Explicit Metal 4 command queues/argument tables/residency sets, `MTL4FXTemporalScaler`, DXIL → Metal IR conversion with GS→Mesh emulation, and Apple's [TBDR](https://developer.apple.com/documentation/metal/tailor-your-apps-for-apple-gpus-and-tile-based-deferred-rendering) & EDR engineering guides.
- **[DirectXShaderCompiler (DXC)](https://github.com/microsoft/DirectXShaderCompiler)** & **[DirectX-Headers](https://github.com/microsoft/DirectX-Headers)** — *Microsoft*: DXIL disassembly/assembly for Apple7 shader patching, `dxilconv` (`SM5 DXBC → DXIL`), and D3D12/DXGI C++ headers.
- **[AMD FidelityFX SDK](https://github.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK)** & **FSR 4 Research** — *AMD GPUOpen*: Temporal jitter cadence principles (`jitter.x` 2-frame residual scheduling) and upscaling reference.
- **[NotProton](https://github.com/NotProtonNot/NotProton)** — *`NotProtonNot`*: Steam Play in Mac Steam through a Steam hook (GPL-3); `tools/install.sh` installs its app and runs Tessera as one of its compatibility tools.
- **[Recall](https://github.com/AsherJN/recall)** — *`AsherJN`*: Overwatch on Apple Silicon; its Wine mouselook patch (Apache-2.0, frozen pointer + raw `GCMouse` input) is ported in `patches/wine-winemac-mouselook-protium-0.6.1.patch`.
- **[fsr4-native-macos](https://github.com/UzenUPoZiTiV4ik/fsr4-native-macos)** — *`UzenUPoZiTiV4ik`*: Pioneering macOS Metal upscaling & ANR neural frame-generation runtime research that informed our external ANR V2 graph integration.
- **[OptiScaler](https://github.com/optiscaler/OptiScaler)** — *`cdozdil` & the OptiScaler community*: Middleware upscaler/FG interception patterns, HUD-less UI handling, and Reversed-Z camera insights across Unreal Engine titles.
- **HelixSR** & **[Epic Games Unreal Engine macOS Engineering Blog](https://www.unrealengine.com/en-US/tech-blog/bringing-unreal-engine-on-macos-up-to-feature-parity-with-windowsprogress-report)**: Studied during upscaler A/B benchmarking and UE5 Nanite/Lumen/VSM memory and performance tuning on Apple Silicon.

---

## License

Tessera-macos is free software licensed under the **GNU Lesser General Public License v2.1 or later** ([LICENSE](LICENSE)).
Upstream components in the runtime and build tree (Protium, Wine, FEX-Emu, DXMT, Microsoft DirectX-Headers / DXC, AMD FidelityFX API headers, and Apple Metal Shader Converter) retain their respective licenses and copyrights. Game titles and diagnostic screenshots in `docs/` belong to their respective owners and are used strictly to document interoperability.
