# dx12-metal

**Play Windows DirectX 12 games on an Apple Silicon Mac, translated straight to Metal 4.**

Built and tuned on a **MacBook Pro M1 Pro (16-core GPU, 16 GB)**, the hardware this project is
optimised for. 🇻🇳 Hướng dẫn tiếng Việt: [docs/HUONG-DAN.md](docs/HUONG-DAN.md)

> **Built on [Protium](https://github.com/0xLeathery/protium)**, the native macOS port of Valve's
> Proton. dx12-metal uses Protium's Wine, FEX and Steam launcher, and replaces one piece: the
> Direct3D 12 → GPU path. See [Origins and references](#origins-and-references).

> **Experimental research project.** Two Unreal Engine games are playable today: Clair Obscur:
> Expedition 33 and Lies of P. Not affiliated with Apple, Microsoft, AMD, Valve, Epic or any
> publisher.

---

## Contents

- [Quick start: install into Steam, launch options](#quick-start)
- [How it works, in one minute](#how-it-works-in-one-minute)
- [Why an M1 needs special care](#why-an-m1-needs-special-care)
- [What we built](#what-we-built)
- [See the difference: picture vs speed](#see-the-difference-picture-vs-speed)
- [Status and numbers](#status-and-numbers)
- [Where the GPU time goes](#where-the-gpu-time-goes)
- [Requirements](#requirements) · [Building](#building) · [Playing a Steam game](#playing-a-steam-game)
- [Options](#options-d3d12-metalconf) · [Launch flags](#launch-flags-steam-launch-options) · [Environment variables](#environment-variables)
- [Tests](#tests) · [Debugging](#debugging-and-measuring) · [Layout](#repository-layout) · [Known problems](#known-problems)
- [For experts: architecture in detail](#for-experts-architecture-in-detail)
- [Origins and references](#origins-and-references) · [Licence](#licence-and-credits)

---

## Quick start

### ① Install into Steam (once)

> You need the build prerequisites first: Protium, Apple's Metal Shader Converter and llvm-mingw
> (see [Requirements](#requirements)). Then, in Terminal:

```bash
git clone https://github.com/suservu123/dx12-metal.git ~/dx12-metal && cd ~/dx12-metal
tools/fetch_deps.sh                 # DirectX-Headers + DirectXShaderCompiler sources
# build DXC once (about 4 minutes): see "Building" below, step 2
make -f x64.mk install              # build dx12-metal and put it into a copy of Protium's runtime
tools/install_steam_tool.sh         # add the tool to Steam (no admin rights needed)
```

Then in **Steam**:

1. **Quit Steam completely** and open it again, so it sees the new tool.
2. In your Library, right-click the game → **Properties…** → **Compatibility**.
3. Tick **Force the use of a specific Steam Play compatibility tool**.
4. Choose **`D3D12 -> Metal 4 (dx12-metal, experimental)`**.
5. Press **Play**. The first launch converts the game's shaders: expect several minutes of loading.

### ② Steam Launch Options (copy and paste)

In the game's **Properties… → General → Launch Options** box. Steam on macOS rejects
`NAME=value %command%`, so dx12-metal uses its own `-dxm-…` flags after `%command%`:

| You want… | Paste this into Launch Options |
|---|---|
| **The defaults:** Nanite on (emulated on M1) and MetalFX upscaling on | *(leave empty)* |
| More fps with Nanite (cascaded shadows) | `%command% -dxm-fast-shadows` |
| **The game freezes while loading** (the Nanite emulation is still experimental) | `%command% -dxm-no-nanite` |
| An fps / GPU overlay | `%command% -dxm-hud` |
| The game's own FSR instead of MetalFX (games without DLSS) | `%command% -dxm-no-metalfx` |
| The game's DLSS setting is MetalFX **by default** (Unreal games that ship DLSS; pick DLSS in the game). Turn it off | `%command% -dxm-no-dlss` |
| Softer, more natural light (Lumen in light settings: about −10 % fps) | `%command% -dxm-lumen` |
| Performance log for bug reports | `%command% -dxm-hud -dxm-profile` |
| Keep UE5's GPU skin cache (off by default, see Known problems) | `%command% -dxm-skincache` |
| Check what a set of flags does, without starting the game | `%command% -dxm-nanite -dxm-print` → see `~/projects/protium-release/logs/steam-tool.log` |

**Frame generation:** turn on the game's own **FSR / AMD frame generation** in its graphics menu.
dx12-metal performs it with MetalFX.

The full flag list is in [Launch flags](#launch-flags-steam-launch-options). Flags can be combined
in any order, and the game's own arguments (such as `-windowed`) can be mixed in.

---

## How it works, in one minute

A Windows game speaks two languages a Mac does not: **x86-64 CPU code** and **DirectX 12 graphics
commands**. Two translators sit between the game and the Mac:

```mermaid
flowchart LR
  G["🎮 Windows game<br/>(.exe)"]:::game --> C["🧠 CPU translator<br/><b>FEX</b><br/>x86-64 → ARM"]:::cpu
  G --> D["🎨 Graphics translator<br/><b>dx12-metal</b><br/>DirectX 12 → Metal 4"]:::ours
  C --> M["💻 Apple M1 Pro"]:::mac
  D --> M
  classDef game fill:#2d3748,stroke:#a0aec0,color:#fff
  classDef cpu fill:#2c5282,stroke:#90cdf4,color:#fff
  classDef ours fill:#276749,stroke:#9ae6b4,color:#fff
  classDef mac fill:#4a5568,stroke:#e2e8f0,color:#fff
```

**FEX** comes with Protium. **dx12-metal** is this project. One frame of the game goes through it
like this:

```mermaid
flowchart TB
  A["1️⃣ Game records drawing commands<br/>(DirectX 12)"]:::s --> B["2️⃣ dx12-metal writes them down<br/>in a compact list"]:::s
  B --> C["3️⃣ Shaders are converted once<br/>to Metal and cached on disk"]:::s
  C --> D["4️⃣ The list is replayed as<br/>Metal 4 GPU work"]:::s
  D --> E["5️⃣ MetalFX sharpens the image<br/>and adds in-between frames"]:::fx
  E --> F["🖥️ Your screen"]:::out
  classDef s fill:#2a4365,stroke:#90cdf4,color:#fff
  classDef fx fill:#553c9a,stroke:#d6bcfa,color:#fff
  classDef out fill:#22543d,stroke:#9ae6b4,color:#fff
```

---

## Why an M1 needs special care

| The M1 Pro has… | …which means for games | What dx12-metal does |
|---|---|---|
| **No 64-bit GPU atomics** (Apple7 GPU family; M2 and later have them) | Unreal Engine 5's **Nanite** cannot run as is. Games fall back to heavy "fallback meshes". | Rewrites Nanite's shaders to use **three 32-bit atomics** instead of one 64-bit one. **On by default**; `-dxm-no-nanite` turns it off. |
| **No ray-tracing hardware** (from M3 on) | No DirectX Raytracing. Lumen only in software. | Screen-space GI by default; **Lumen in light settings** works (~10 % slower). |
| **A tile-based GPU (TBDR)** with fast on-chip tile memory | Every render pass loads and stores its targets; full barriers and many encoders waste it | Clears become free *load actions*, ExecuteIndirect work is batched per pass, and narrower barriers are next. |
| **A 16-core GPU** shared with the display | Games are GPU-bound (GPU busy 100 %, CPU ~3.4 of 10 cores). | Render fewer pixels and let **MetalFX** rebuild them; **MetalFX frame generation** doubles the frames shown. |
| **16 GB unified memory** shared by CPU and GPU | A big UE5 game can push the Mac into swapping. | Smaller Nanite-streaming and virtual-texture pools; optional RAM cap on the reported budget (`D3D12MTL_RAM_PERCENT`, off by default). |
| **8 performance + 2 efficiency cores** | x86-64 code is emulated by FEX (hardware TSO helps). Clocks are **not** lowered by translation. | Command translation cut from 21 to 15 ms per frame. Limiting the game to 8 cores was measured and made things worse. |
| **Metal 4** (macOS 26+) | Modern explicit API close to DirectX 12 | dx12-metal targets **Metal 4 only**: argument tables, residency sets, `MTL4Compiler`. |

---

## What we built

Each feature below is our own work. The format is: problem → idea → how it works → result.

### 1. DirectX 12 → Metal 4 translation layer
- **Problem:** Metal is not DirectX. Root signatures, descriptor heaps, barriers and ExecuteIndirect
  have no 1:1 equivalent.
- **Idea:** record DirectX 12 commands cheaply on the Windows side, then replay them as Metal 4 on
  the Mac side in one call per submit.
- **How:**
  - Descriptor heaps become shared GPU buffers in the layout of Apple's
    [Metal Shader Converter](https://developer.apple.com/metal/shader-converter/).
  - Barriers become Metal 4 queue barriers.
  - ExecuteIndirect runs a tiny GPU pre-pass that rewrites the game's arguments for Metal.
- **Result:** Expedition 33 and Lies of P run complete. The CPU cost of translation is 15 ms per
  frame (from 21), and 0.47 µs per ExecuteIndirect draw (from 3.7).

### 2. Shader fixes by rewriting DXIL
- **Problem 1:** Metal requires typed buffers to start on a 16-byte boundary. Unreal's skin cache
  reads unaligned ones and got shifted data: a 200 ms GPU loop, so the game sometimes dropped to
  **3.5 fps**.
- **Problem 2:** M1 has no 64-bit atomics, which Nanite needs.
- **How:** before conversion, the shader is disassembled with Microsoft's DXC, patched as text and
  re-assembled.
  - **(1):** the real offset is hidden in the view's size (`16·k + offset`), and every access adds
    `size & 15`.
  - **(2):** every 64-bit `max` becomes three 32-bit atomics (high word, then low word).
- **Result:**
  - Fix (1) repaired the unaligned reads; the 3.5 fps drop now happens far more rarely (still under
    investigation).
  - Nanite renders on M1, with the right picture, at 17.5 fps instead of 13 in the busiest view.

### 3. MetalFX upscaling for FSR games
- **Problem:** FSR 3.1 is generic compute, while MetalFX is Apple's own temporal upscaler tuned for
  its GPUs.
- **Idea:** many games load AMD's FidelityFX DLL from their own folder, so a look-alike DLL can take
  its place.
- **How:**
  - `src/ffx_metalfx` implements AMD's FidelityFX API (5 functions).
  - It sends the game's colour, depth and motion textures to `MTL4FXTemporalScaler` through a
    private command.
  - The Steam tool swaps the DLLs in and keeps the originals as `.orig`.
- **Result:** **+10 % fps** and a cleaner image ([comparison](#upscaling-fsr-31-vs-metalfx)).

### 3b. MetalFX behind the DLSS setting
- **Problem:** many games ship NVIDIA DLSS but offer it only on NVIDIA GPUs; on a Mac the DLSS
  option is greyed out.
- **Idea (as OptiScaler does on Windows):** report an NVIDIA GPU and answer DLSS with MetalFX.
- **How:**
  - `src/ngx_metalfx` is an "NGX core" (`nvngx.dll`, the driver side of DLSS). It reports DLSS
    Super Resolution as available, answers the DLSS render-size query, and sends each DLSS evaluate
    to `MTL4FXTemporalScaler` through the same private command as the FSR replacement.
  - The DLSS SDK only loads an NGX core signed by NVIDIA. Our `dxgi.dll` filters that check for our
    file alone: `WinVerifyTrust` accepts it, and the signer is read from the game's own
    NVIDIA-signed `nvngx_dlss.dll`.
  - Unreal's DLSS plugin sends motion vectors at output resolution; MetalFX on macOS 27 takes them
    as they are (`outputResolutionMotionVectorsEnabled`).
  - The Steam tool (by default for Unreal games that ship DLSS; `-dxm-dlss` for others) puts `nvngx.dll` next to the game, reports vendor 0x10DE, and
    removes the file again without the flag.
- **Result:** Lies of P and Expedition 33 offer DLSS and play with it. Lies of P: 31 → 37 fps at
  the title, ~27 fps in game, a sharp picture while the camera turns. Expedition 33: loads saves and
  plays (988×616 → 1280×800 in the busy greenhouse view, 11 fps there, as with FSR). DLSS frame generation and ray
  reconstruction are not provided.

### 4. MetalFX frame generation
- **Problem:** around 25–36 rendered frames per second feels choppy.
- **How:**
  - The game's FSR frame-generation "prepare" call gives depth, motion vectors and camera data.
  - At present, `MTL4FXFrameInterpolator` builds a frame between the previous and the current one.
  - It shows the generated frame, then the real one half a frame later.
- **Result:** **Lies of P: 49 fps shown, 24.5 rendered**, against 45–50 shown and 22.5 rendered with
  AMD's own frame generation. MetalFX costs less GPU, so more real frames get rendered.

```mermaid
flowchart LR
  P["Frame N-1<br/>(real)"]:::r --> I["✨ MetalFX builds<br/>frame N-½"]:::g --> N["Frame N<br/>(real)"]:::r
  classDef r fill:#2a4365,stroke:#90cdf4,color:#fff
  classDef g fill:#553c9a,stroke:#d6bcfa,color:#fff
```

### 5. Geometry shaders on a GPU without them
- **Problem:** Lies of P (Unreal Engine 4) draws its shadows and fog with geometry shaders, which
  Metal does not have.
- **How:** Metal Shader Converter's geometry emulation is wired into Metal 4 *mesh pipelines*.
- **Result:** the shadows and fog appear ([picture](docs/img/lies_of_p_gs_shadows.png)).

### 6. Smarter defaults, written for you
- The Steam tool writes Mac-friendly Unreal settings into the game's `Engine.ini` at every launch:
  - foliage density and morph targets on the CPU;
  - SSGI with screen-space reflections;
  - smaller streaming pools on 16 GB Macs;
  - `-rdgtransientallocator=0`.
- **`-dxm-…` launch flags** switch any feature from Steam's Launch Options without editing files.

---

## See the difference: picture vs speed

All shots: Expedition 33, the same save on a greenhouse terrace, Low preset, MacBook Pro M1 Pro.
The fps values are for this spot.

### Shadows: why virtual shadow maps stay on
![Shadows comparison](docs/img/cmp_shadows.jpg)

Unreal's *virtual shadow maps* draw the glass-house frame's shadow on the floor. Cascaded shadow
maps (`D3D12METAL_FAST_SHADOWS=1`) lose it, for only +2 % here.
- **Default:** virtual shadow maps.
- **Fast shadows:** useful only together with Nanite, where they gain much more.

### Global illumination: what each option costs
![GI comparison](docs/img/cmp_gi.jpg)

- **Screen-space GI (default):** the fastest.
- **Lumen with light settings:** softer, more natural light for ~10 % fps.
- **Lumen full:** drops to 8 fps in the busy view. Not worth it on M1.

### Nanite: why we emulate 64-bit atomics
![Nanite comparison](docs/img/cmp_nanite.jpg)

- **Without Nanite**, Expedition 33 falls back to meshes made for non-Nanite hardware: plants are
  sparse and the view looks bare.
- **With emulated Nanite**, the greenhouse is full of foliage and the busy view is *faster* (17.5
  instead of 13 fps), because Nanite culls triangles on the GPU.
- The cost: occasional garbage triangles and freezes on load. Still experimental.

### Upscaling: FSR 3.1 vs MetalFX
![Upscaling comparison](docs/img/cmp_upscale.jpg)

The same 59 % render resolution, upscaled to 1728×1117 (pixel crop). MetalFX is less noisy on foliage
and stone, and faster.

### Frame generation: a frame MetalFX made between two real ones
![Frame generation](docs/img/cmp_framegen.jpg)

- **Left:** a frame generated by MetalFX's frame interpolator. **Right:** the next real frame. The
  character is caught mid-movement, and the HUD stays sharp.
- Lies of P goes from ~23 to **45–49 frames shown per second**. Quarter-size captures.

### Geometry-shader shadows in Lies of P
![Lies of P GS shadows](docs/img/lies_of_p_gs_shadows.png)

---

## Status and numbers

Measured on a **MacBook Pro 16" M1 Pro, 16 GB, macOS 27.3**. The window is 1728×1117 (points),
the game's Low preset and its temporal upscaler are used, and 0 GPU errors were seen in every
run below.

### Clair Obscur: Expedition 33 (Steam 1903340, Unreal Engine 5.4)

**2026-11-30, after three fixes found by tracing the GPU's idle time** (DLSS Performance through
MetalFX, 864×559 → 1728×1117, emulated Nanite, virtual shadow maps; greenhouse save, standing;
one-session A/B, windows agree within ±0.1 fps):

| Step | fps | DLSS frame generation (real / shown) |
|---|---|---|
| Before (morning) | 19.3 | 17.9 / ~36 |
| Indirect dispatch pre-passes batched (one barrier pair per run instead of ~1,200 full barriers) | 25.2 (+30 %) | 22.0 / ~44 |
| Memory budget no longer below the game's usage (Unreal's residency manager waited for the GPU at every submit) | **36.1 (+44 %)** | **30.5 / ~61** |
| Query results into readback buffers written by the CPU | **36.5** | |

Full-screen windows capture the displays (default since 2026-11-30): before, macOS often composited
the game's window and WindowServer used ~22 % of the GPU (30 instead of 36.5 fps; the Metal HUD said
"Composited"). **Native resolution** (DLSS Native/DLAA, the tool's cvars, EARLYZ): 18 -> 19.2 fps; DLSS Quality (1156x748)
28.3; **DLSS Quality + `-dxm-foliage=0.5` + `-dxm-fast-shadows`: 33.2 fps**. The GPU is now busy ~96 % of the time; what is left is GPU work itself (Nanite's hardware raster
~4 ms, base pass ~2.6 ms, MetalFX ~1.4 ms a frame).

Older measurements (before those fixes, the game's Low preset, FSR/MetalFX Quality):

Same save (the greenhouse terrace), four camera directions. The "busy" direction looks into the
greenhouse with thousands of plant meshes.

| Configuration | Light views (fps) | Busy view (fps) |
|---|---|---|
| FSR 3.1 (game's upscaler), screen-space GI | 32 – 35 | 12 – 13 |
| **MetalFX upscaler** (`D3D12METAL_METALFX=1`, default in the Steam tool) | **35.5 – 39.6** | **13** |
| Nanite on through 64-bit atomic emulation + cascaded shadows (`D3D12METAL_NANITE=1`, `D3D12METAL_FAST_SHADOWS=1`) | 24 | 17.5 |

- **Picture:** complete, including foliage and ground cover. With Nanite off, Nanite-only assets
  draw their fallback meshes (flatter islands, simpler plants). With Nanite on they look as
  intended, but some runs show garbage triangles and the game freezes or quits in about half the
  runs (see [Known problems](#known-problems)).
- **The busy view is GPU-bound on geometry:** going from 59 % to 33 % render scale only gained 6 %.

### Lies of P (Steam 1627720, Unreal Engine 4.27)

- 2026-11-30: 25.6–25.7 fps at the test spot with the new memory budget, as before (Lies of P did not
  have the residency waits).
- 27–31 fps at the test spot on a cool Mac. MetalFX upscaling is about **8 % faster than the game's FSR 3** (22.6
  and 22.9 against 21.1 and 21.0 fps, alternating runs on a warm Mac).
- Shader model 5 (DXBC) shaders go through a macOS port of DXC's `dxilconv`.
- Geometry-shader shadows and fog work (emulated with mesh shaders).
- FSR 3 frame generation works: about 45–50 fps presented, about 23 rendered.
- DLSS works through MetalFX with `-dxm-dlss` (Quality: 1153×746 → 1728×1117, ~27 fps in game).

### Cyberpunk 2077 (Steam 1091500, REDengine 4)

Starts and reaches its user agreement screen (~117 fps in menus), with no patch for the game.
It needed `WriteBufferImmediate`, a pipeline library, rect clears, MSAA 8x mapped to 4x, and
dual-source blending limited to one render target. Since then: vertex shader inputs missing from
the input layout read 0 (its vehicle pipelines were dropped before), and `ResolveSubresource`
works. Gameplay is not tested yet. Its DLSS goes through NVIDIA Streamline, which needs NVAPI
first, so DLSS → MetalFX does not reach Cyberpunk yet.

### Other D3D12 games

Untested. Anything that needs DirectX Raytracing, sampler feedback or a real 64-bit atomic
instruction on M1 (Apple7 GPU family) will not work. M2 and later have native 64-bit atomics.

---


---

## Where the GPU time goes

All numbers are from Expedition 33 on the M1 Pro (16 GB), Low preset, 1728×1117 output, MetalFX
upscaling from 59 %. They come from `D3D12MTL_PROFILE_MS` (GPU time per submit), the Metal HUD and
`ioreg` GPU utilisation.

Each bar is one frame of GPU time; the colours are the passes, with their milliseconds and share
(chart: `tools/gpu_time_chart.py`). The GPU is 100 % busy and the CPU uses ~3.4 of 10 cores. The
busy view is bound by geometry.

![GPU time per frame](docs/img/gpu_time.svg)

### Bottlenecks

| # | Bottleneck | Evidence | Why it costs on Apple GPUs | Direction | Status |
|---|---|---|---|---|---|
| 1 | **Geometry in busy scenes** | Render scale 59 % → 33 % gives only +6 % in the busy view; ~16,600 indirect plus 2,000+ direct draws per frame; GPU 100 % | With Nanite off (M1 has no 64-bit atomics), UE draws Nanite assets' dense *fallback meshes*. TBDR binning cost grows with triangles, not pixels. | Make emulated Nanite stable: 17.5 fps instead of 13 there, with the right picture. A per-draw GPU cost of only ~0.25 µs (benchmark) rules out draw overhead. | Nanite emulation works but freezes about half the runs: open |
| 2 | **Synchronisation between passes** | Every encoder waits for all earlier work (one queue barrier per encoder, ~145 encoders per frame) | A TBDR GPU overlaps one pass's vertex work with the previous pass's fragment work, and full barriers forbid it. Apple's Metal HUD for D3DMetal flags "too many encoders"; D3DMetal users report over-synchronisation too. | Turn D3D12's own `ResourceBarrier`s into narrow Metal barriers within a command list, and merge render passes where no barrier separates them. | Planned: high risk (an earlier attempt hung the GPU) |
| 3 | **Tile memory traffic** | Every pass ends with `Store`. Clears already become `Clear` load actions (deferred clears). | Load/store actions run per tile; storing attachments nobody reads back wastes bandwidth. | `DontCare` stores and loads where D3D12 hints allow (DiscardResource, render-pass discard) or where look-ahead in the stream proves no read. | Hint counters in place; measuring |
| 4 | **Upscaling cost** | FSR 3.1 compute passes | Generic compute; MetalFX is tuned for Apple GPUs | MetalFX temporal scaler through a drop-in FFX DLL | **Done**: +10 % |
| 5 | **Perceived frame rate** | ~36 fps rendered | | MetalFX frame interpolation at present (paced) | Implemented, testing |
| 6 | **Shader precision** | DXBC `min16float` runs at 32 bits | Apple GPUs run FP16 at twice the FP32 rate | `D3D12MTL_DXBC_MINPREC=1` | Measured in Lies of P: no gain (22.8 vs 22.6 fps), same picture. Stays at 32-bit |
| 1a | **GPU waits on the CPU** | Timeline trace: Unreal submitted, waited for the GPU, then submitted again, ~15-20 times a frame | Every idle GPU start costs ~190 µs on M1 | Budget in `QueryVideoMemoryInfo` = Metal's working set (was a third, below the game's usage) | **Done**: +44 % in E33 |
| 1b | **Indirect dispatch runs** | ~600 indirect dispatches in a row, each pre-pass between two full barriers (7.7 ms) | Full barriers drain the GPU | One batched pre-pass per run (`D3D12MTL_EI_COMPUTE_BATCH`) | **Done**: +29 % in E33 |
| 7 | **CPU: translation of commands** | 13-15 ms per frame on the submit thread (was 21; ExecuteIndirect 3.7 → 0.47 µs per command) | Not the limit while the GPU is at 100 % | Encode Metal command buffers in parallel at `Close()` (like MoltenVK's prefill); Metal 4 allows it | Planned |
| 8 | **CPU: x86-64 emulation** | Game threads under FEX; ~3.4 cores busy | FEX already uses hardware TSO; clocks are not lowered by the layers | FEX multiblock, SMC checks (`-dxm-env:FEX_…`) | Measuring |
| 9 | **Memory and hitches** | Placed resources get their own memory, so UE's transient allocator is off; textures are created and zeroed during play | | Placement heaps (`MTLHeap`, like MoltenVK's `MVK_CONFIG_USE_MTLHEAP`) to alias memory | Planned |
| 10 | **Stability: skin-cache slow mode** | Rarely, 210 ms per frame in UE's GPU skin cache | A loop count read from bad data | Unaligned typed-buffer fix (done, fewer hits); remaining cause under investigation, `r.SkinCache.Mode=0` as fallback | Open |

### How to think about it

1. **Measure where the frame goes before changing anything.**
   - `D3D12MTL_PASS_PROFILE=1`: GPU time per encoder (Metal 4 timestamps), top 25 every 5 s.
   - `D3D12MTL_TRACE_FILE` + `D3D12MTL_TRACE=<s>`: a timeline of submits, commits, GPU work and
     fence waits, to see why the GPU is idle.
   - `D3D12MTL_LIVE_FILE`: switch settings while the game runs, for A/B tests in one session.
   - Also `D3D12MTL_PROFILE_MS=<ms>` and the Metal HUD.
2. **Know which resource is the limit.**
   - GPU at 100 % with CPU to spare means CPU work does not show in fps. The CPU fixes above
     matter only in CPU-bound scenes and for frame generation's headroom.
   - If lowering the resolution barely helps, the limit is geometry, not pixels.
3. **Respect the tile architecture.**
   - Fewer, longer render passes.
   - The right load and store actions.
   - No needless full barriers.
4. **Let Apple's fixed-function and tuned paths do the work:** MetalFX for upscaling and frame
   generation, mesh pipelines for geometry shaders.
5. **Never trade stability for speed in a running game.**
   - Synchronisation experiments run first in unit tests.
   - In the game they run under a watchdog that kills the process on the first GPU error.

---

## Requirements

| What | Why |
|---|---|
| Apple Silicon Mac, **macOS 26 or newer** (developed on 27.3) | Metal 4 |
| Xcode Command Line Tools (clang, Metal framework headers) | build the macOS side |
| **Metal Shader Converter** (`/usr/local/include/metal_irconverter`, `/usr/local/lib/libmetalirconverter.dylib`) | DXIL → Metal. A free download from developer.apple.com (Apple ID needed). |
| **llvm-mingw** (tested: 20261020, ucrt, macos-universal) | build the ARM64X / x86-64 Windows DLLs |
| A **Wine build with ARM64EC** (`PE_MODE=msvc WINE_ARCHS=arm64ec,aarch64`) | only for `winecrt0`/`ntdll` import libraries when linking the DLLs |
| **Protium** release (its notarized Wine runtime and `steamplay-launch`) | runs x86-64 games through FEX with hardware TSO; dx12-metal installs its DLLs into a *copy* of that runtime |
| Steam for macOS | to play Steam games |
| CMake + Ninja, Python 3 | build DXC (dxilconv, libdxcompiler) once |

Default paths (override them on the `make` command line):

- `PROTIUM_APP` = `~/projects/protium-release/Protium.app`
- `RUNTIME` = `~/projects/protium-release/runtime-d3d12mtl` (created by `make -f x64.mk install`)
- `WINE_BUILD` = `~/projects/proton-macos-build/wine-arm64ec`
- `TOOLCHAIN` = `~/projects/proton-macos-toolchain/llvm-mingw-20261020-ucrt-macos-universal`

---

## Building

```bash
# 1. third-party sources (DirectX-Headers, DirectXShaderCompiler) at pinned commits
tools/fetch_deps.sh

# 2. DXC (once, about 4 minutes): the disassembler/assembler library used for shader rewrites,
#    and dxilconv (DXBC -> DXIL) for shader-model-5 games
git -C third_party/dxc-src apply ../../patches/dxc-dxilconv-macos.patch
cmake -S third_party/dxc-src -B build/dxc -G Ninja \
  -C third_party/dxc-src/cmake/caches/PredefinedParams.cmake -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DENABLE_SPIRV_CODEGEN=OFF -DHLSL_INCLUDE_TESTS=OFF \
  -DLLVM_INCLUDE_TESTS=OFF -DCLANG_INCLUDE_TESTS=OFF -DHLSL_BUILD_DXILCONV=ON
ninja -C build/dxc dxc dxcompiler dxilconv

# 3. native macOS build + tests (no Wine): libd3d12mtl.dylib and test programs in build/
make && make test

# 4. Windows DLLs (ARM64X d3d12.dll/dxgi.dll, the x86-64 MetalFX FFX DLL), the macOS d3d12.so,
#    and installation into a copy of Protium's runtime
make -f x64.mk install

# 5. x86-64 Windows tests inside that runtime (FEX)
make -f x64.mk test
```

`make -f wine.mk` builds and tests the arm64 Windows variant (no FEX) the same way.

---

## Playing a Steam game

1. Build and `make -f x64.mk install` (above).
2. Install the Steam Play tools (no admin rights needed):
   ```bash
   tools/install_steam_tool.sh
   ```
   This adds two compatibility tools to `~/Library/Application Support/Steam/compatibilitytools.d`:
   - **D3D12 -> Metal 4 (dx12-metal, experimental)**: this project.
   - **Metal via Direct3D 11 (DXMT, stable)**: Protium's own runtime, with the game started in
     Direct3D 11 mode. Use it as a fallback for games that need D3D11.
3. Quit and restart Steam. Then open the game's **Properties → Compatibility**, tick *Force the use
   of a specific Steam Play compatibility tool* and choose **D3D12 -> Metal 4**.
4. Press **Play**. The first launch converts thousands of shaders (minutes, all CPU cores busy).
   Later launches load them from the cache.

Notes:

- Steam on macOS cannot pass `NAME=value … %command%` launch options to a compatibility tool
  ("OS Error 260"). Use `d3d12-metal.conf` ([Options](#options-d3d12-metalconf)) or the tool's
  `-dxm-…` flags after `%command%` ([Launch flags](#launch-flags-steam-launch-options)) instead.
- Each game gets its own Wine prefix in `~/projects/protium-release/compatdata/<appid>`. It never
  shares one with other tools.
- Logs:
  - `~/projects/protium-release/logs/<appid>.log` (the layer logs `d3d12mtl…` lines; the frame
    rate every few seconds);
  - `~/projects/protium-release/logs/steam-tool.log`.
- Without pressing Play (Steam must be running): `tools/run_game.sh <appid> [seconds]`.

---

## Options (`d3d12-metal.conf`)

File: `~/Library/Application Support/Steam/compatibilitytools.d/d3d12-metal/d3d12-metal.conf`.
It holds one `NAME=value` per line and is kept when the tools are reinstalled.

| Option | Default | Effect |
|---|---|---|
| `D3D12METAL_METALFX=1` | **on** for games **without** DLSS → MetalFX (`=0` or `-dxm-no-metalfx`: off) | Puts dx12-metal's `amd_fidelityfx_upscaler_dx12.dll` into the game folder, for games on AMD's FidelityFX API such as Expedition 33. The game's "FSR" then upscales with **MetalFX's temporal scaler**, which is faster on Apple GPUs. The original file is kept as `.orig` and restored when the option is off. |
| `D3D12METAL_DLSS=1` | **on** for Unreal games that ship `nvngx_dlss.dll` (`=0` or `-dxm-no-dlss`: off; `-dxm-dlss`: also other engines) | Puts dx12-metal's `nvngx.dll` (an NGX core) next to the game and reports an NVIDIA GPU, so the game's **DLSS** setting upscales with **MetalFX**. The FSR swap below is then not used (the game's own FSR files come back), and a saved FSR choice in Expedition 33 becomes DLSS. `-dxm-vendor-amd` (frame generation) keeps the FSR path. |
| `D3D12METAL_NANITE=1` | **on** (`=0` or `-dxm-no-nanite`: off) | UE5: Nanite on, with 64-bit atomics emulated by a DXIL rewrite on M1 (M2 and later use their own). Fuller picture and faster busy scenes, but it can freeze while loading (see Known problems). |
| `D3D12METAL_FAST_SHADOWS=1` | off | UE5: cascaded shadow maps with PCF instead of virtual shadow maps. Pairs with Nanite; a small gain without it, but some shadows are lost. |
| `D3D12METAL_LUMEN=1` | off | UE5: Lumen in light settings (global distance field, sparser probes, SSR) instead of screen-space GI. Softer light for ~10 % fps. |
| `D3D12METAL_HUD=1` | off | Metal performance HUD (fps, GPU time, memory). |
| `D3D12METAL_RETINA=1` | off | Gives the game real Retina pixels (for example 3456×2234) instead of points. Four times the pixels. |
| `D3D12METAL_MODE=dx11` | per tool | Use Protium's DXMT (Direct3D 11) runtime instead. |
| `export D3D12MTL_FG_MIN_FPS=20` | off | MetalFX frame generation pauses while fewer than this many real frames a second are rendered (resumes above 1.15×). |
| `export D3D12MTL_RAM_PERCENT=70` | off | Caps the GPU memory budget the game sees at what is left of that % of the Mac's RAM. Off by default: a budget below what the game already uses made Unreal wait for the GPU at every submit (Expedition 33: 25 vs 36 fps). |

For Unreal Engine games, the tool also writes Mac-friendly cvars into the game's `Engine.ini`
(`[SystemSettings]`) on every launch. Among them:

- grass and foliage density;
- `r.MorphTarget.Mode=0`;
- screen-space GI and reflections;
- smaller Nanite streaming and virtual texture pools on 16 GB Macs;
- `-rdgtransientallocator=0`.

Values the player set themselves are kept.

---

## Launch flags (Steam Launch Options)

Steam on macOS cannot start a compatibility tool with `NAME=value %command%` launch options
("OS Error 260"). Plain arguments **after** `%command%` do work, so the Steam tool understands
its own `-dxm-…` flags. They switch a feature for that launch only: they win over
`d3d12-metal.conf` and are removed before the game sees its arguments.

Example. Open the game's **Properties → General → Launch Options** and enter:

```
%command% -dxm-nanite -dxm-fast-shadows -dxm-hud
```

| Flag | Effect |
|---|---|
| `-dxm-metalfx` / `-dxm-no-metalfx` | MetalFX upscaler on or off (FFX API games such as Expedition 33) |
| `-dxm-dlss` / `-dxm-no-dlss` | MetalFX behind the game's DLSS setting (default for Unreal games that ship `nvngx_dlss.dll`): reports an NVIDIA GPU and answers DLSS with MetalFX. The tool keeps the game's graphics settings across the vendor change. |
| `-dxm-nanite` / `-dxm-no-nanite` | UE5 Nanite through 64-bit atomic emulation |
| `-dxm-fast-shadows` / `-dxm-no-fast-shadows` | UE5 cascaded shadow maps instead of virtual shadow maps |
| `-dxm-lumen` / `-dxm-no-lumen` | UE5 Lumen in light settings instead of screen-space GI (about −10 % fps) |
| `-dxm-no-sharpen` / `-dxm-sharpen=N` | Unreal games: sharpening after the upscale, default 0.5 (MetalFX is softer than DLSS; 0.5 sharpens without more shimmer) |
| `-dxm-no-dlssg` | hide **DLSS frame generation**. With DLSS → MetalFX, games on NVIDIA Streamline (Expedition 33) offer it by default; the generated frames are made by MetalFX's frame interpolator, at present, from the DLSS upscaler's depth and motion vectors |
| `-dxm-no-nvapi` | with DLSS → MetalFX: leave out dx12-metal's `nvapi64.dll` (NVIDIA Streamline: Reflex, DLSS frame generation) |
| `-dxm-foliage=<0..1>` | UE5 grass and foliage density (default 1). Expedition 33 at native: 0.5 gives +11 % |
| `-dxm-no-capture` | full-screen game windows no longer capture the displays (on by default: macOS shows the frames directly; without it WindowServer composites them, ~22 % of the GPU, Expedition 33 30 vs 36.5 fps) |
| `-dxm-hud` / `-dxm-no-hud` | Metal performance HUD (Apple's own MetalFX section hidden, `MTL_HUD_HIDE_METALFX_METRICS=1`), with dx12-metal's own lines under its graph: shader tasks compiling, FEX's x86 -> ARM translation time, CPU use, draws and dispatches per frame, GPU passes and % busy, MetalFX mode (Temporal/Off), the upscale mode (Native, Quality, Balanced, Performance, ...) with its input size, MetalFX frame generation Active (green) / Inactive (red), and base -> output fps while it runs (`D3D12MTL_HUD_LINES=0` hides them) |
| `-dxm-retina` | real Retina pixels |
| `-dxm-no-hdr` | SDR only. On an HDR screen (MacBook Pro XDR) games are offered HDR10 and scRGB, shown with macOS EDR |
| `-dxm-vendor-amd` | report an AMD GPU, for games that offer frame generation by GPU vendor (Expedition 33: FSR frame generation through MetalFX, ~2× frames shown). The game may reset its graphics settings once |
| `-dxm-dx11` | Protium's DXMT (Direct3D 11) runtime instead of dx12-metal |
| `-dxm-profile` | GPU profile line in the log every 2 s (`D3D12MTL_PROFILE=1`) |
| `-dxm-profile-ms=<ms>` | also log every submit slower than `<ms>`, with its shaders |
| `-dxm-no-shader-cache` | convert every shader again (slow; for testing shader changes) |
| `-dxm-no-typed-offset` | turn off the unaligned typed-buffer fix (for comparisons) |
| `-dxm-skip=<a>\|<b>\|=<exact>` | skip passes by shader entry name (`D3D12MTL_SKIP`) |
| `-dxm-no-fsync` | turn off Wine's fsync for this launch (see below) |
| `-dxm-fsync-stats[=<s>]` | log how the game's threads sleep and wake, every `<s>` seconds (default 10) |
| `-dxm-env:NAME=value` | set any `D3D12MTL_*`, `D3D12METAL_*`, `MTL_*` or `WINE_FSYNC_*` variable, e.g. `-dxm-env:D3D12MTL_PASS_PROFILE=1`. Other names are refused. |
| `-dxm-print` | do not start the game: write the resulting options and the game command to `steam-tool.log` (to check a set of flags) |

**fsync (the macOS counterpart of msync) is already on.**
- Protium's Wine keeps Windows events, semaphores and mutexes in shared memory (`WINEFSYNC=1`,
  "fsync: up and running" in the log), so waits do not round-trip through wineserver. That is
  the job msync does in CrossOver-style builds.
- msync itself would need a different Wine build. Protium's notarized runtime cannot be rebuilt
  without losing the entitlement FEX needs.

The game's own arguments (for example `-windowed`) can be mixed in freely. Unknown `-dxm-` flags
are reported in the log and ignored.

---

## Environment variables

For development, set them in the shell before `tools/run_game.sh`, as `export NAME=value` in
`d3d12-metal.conf`, or for one launch from Steam with `-dxm-env:NAME=value`. The full list is in the source (`grep -r 'getenv("D3D12MTL_' src`). The useful
ones:

| Variable | Meaning |
|---|---|
| `D3D12MTL_LOG=1` | Informational log lines (the Steam tool sets it). Errors are always logged. |
| `D3D12MTL_PASS_PROFILE=1` | GPU time per encoder from Metal 4 timestamps (pipeline, copies, MetalFX), top 25 every 5 s; ~3 % cost. Can be switched live. |
| `D3D12MTL_LIVE_FILE=<file>` | NAME=value lines re-read while the game runs (`tag=x` labels the fps log): A/B tests in one session. |
| `D3D12MTL_TRACE_FILE=<file>`, `D3D12MTL_TRACE=<s>` (live) | Writes a timeline (submits, commits, GPU command buffers, fence waits, signals) for `<s>` seconds. |
| `D3D12MTL_NATIVE16=0` | Stop reporting native 16-bit shader ops (on by default since 2026-11-30; HelixSR's FSR 4 then takes a slow int8 path, 74 instead of 13 ms a frame on M1). |
| `D3D12MTL_DISPATCH_PROFILE=1` | With `D3D12MTL_PASS_PROFILE=1`: GPU time of every dispatch by pipeline. |
| `D3D12MTL_A64_PITCH=<bytes>` | Row pitch of 64-bit textures kept in buffers for the atomic emulation (power of two, default 32768 = up to 4096 texels; 65536 for up to 8192). Same speed at 16384 in Expedition 33. |
| `D3D12MTL_EI_COMPUTE_BATCH=0`, `D3D12MTL_EI_HOIST_FIRST=0`, `D3D12MTL_FILL_CPU=0` | Turn off the 2026-11-30 speed-ups (batched indirect dispatch pre-passes, hoisted pass-opening indirect draws, CPU-written query results). |
| `D3D12MTL_PROFILE=1`, `D3D12MTL_PROFILE_MS=<ms>` | Every 2 s: GPU busy time, encoders, barriers, draws, ExecuteIndirect counts. With `_MS`, also every submit slower than that, with the pipelines it used. |
| `D3D12MTL_SYNC_PSO=1` | Pipelines compile synchronously in Create*PipelineState. By default they compile on worker threads (`D3D12MTL_PSO_THREADS`); the call waits up to `D3D12MTL_PSO_GRACE_MS` (8), and a command list that needs one still compiling waits for it. `D3D12MTL_ASYNC_PSO=2` skips such draws instead (no UAV writes only; one-off draws can be lost). |
| `D3D12MTL_LIST_MERGE=0` | Every command list ends its encoders (by default a compute encoder goes on into the next list of the same submit: 2–6 % less GPU time in Expedition 33). |
| `D3D12MTL_HEAP_ALIAS=1` | Placed resources alias in MTLHeaps (opt-in; `-dxm-transient` in the Steam tool also turns Unreal's transient allocator on: works in Expedition 33 since 2026-11-29, same fps, ~0.5 GB more memory). |
| `D3D12MTL_A64_EXACT=1` | 64-bit max emulation with an exchange and a fix-up: fewer ids from farther surfaces under contention, more lost ties. Off by default. |
| `D3D12MTL_CRASH_INFO=1` | On a hardware fault (access violation and the like), write registers, module+offset, code bytes, memory at each register and return addresses to `<game log>.crash`. Costs nothing until a fault, unlike `WINEDEBUG=+seh`. |
| `D3D12MTL_NANITE_CHECK=1` | Scan Unreal 5's Nanite page-request readbacks (CPU-visible copies of 64 KB and more) once the GPU has finished them, and log implausible page indices. |
| `D3D12MTL_SCREENSHOT_DIR=<dir>` | Touch `<dir>/shot` to write the next presented frame as `frameN_full.ppm`. |
| `D3D12MTL_SKIP=<a>\|<b>\|=<exact>` | Skip draws and dispatches whose shader entry name contains `a` or `b`, or is exactly `exact`. Use it to bisect visual bugs or measure a pass's cost. |
| `D3D12MTL_DUMP_DIR=<dir>`, `D3D12MTL_DUMP_MATCH=<name>` | Write the DXIL of matching shaders (`<pso>_<entry>.<stage>.dxil`). |
| `D3D12MTL_NO_SHADER_CACHE=1`, `D3D12MTL_CACHE_DIR=<dir>` | Shader cache off, or elsewhere. |
| `D3D12MTL_ATOMIC64=1` | Report 64-bit atomics support. UE5 needs it for its D3D12 path; the Steam tool sets it. |
| `D3D12MTL_ATOMIC64_EMU=1` | Emulate 64-bit atomics (Nanite on M1). `=2` forces it on M2+ too. |
| `D3D12MTL_TYPED_OFFSET=0` | Turn off the unaligned typed-buffer fix (for comparisons). |
| `D3D12MTL_COMPAT=d` | MSC compatibility flags: keep only bounds checks, min-LOD clamp and LOD bias. About +1.5 %, but risky. |
| `D3D12MTL_DXCOMPILER_PATH`, `D3D12MTL_DXILCONV_PATH`, `D3D12MTL_MSC_PATH` | Where to find the DXC / dxilconv / MSC libraries. By default they are looked for next to `d3d12.so`, then in `/usr/local/lib`. |

---

## Tests

| Suite | Command | Runs |
|---|---|---|
| Native macOS | `make test` | 21 programs (22 runs) against `libd3d12mtl.dylib` with `MTL_DEBUG_LAYER=1`: clears and readback, triangle, compute, textures, mesh, compatibility, ExecuteIndirect, formats (typed buffers incl. unaligned views, BC1, layered rendering, UAV clears), null descriptors, geometry shaders, deferred clears, 64-bit atomic emulation, wave ops, encoders continued across lists, heap aliasing, background pipelines, UAV counters, bindless, vertex inputs missing from the layout, MSAA resolve. |
| Windows arm64 in Wine | `make -f wine.mk test` | the same programs as Windows executables, plus windowed presentation (300 frames) |
| Windows x86-64 in Wine + FEX | `make -f x64.mk test` | as above, the way real games run, plus the DLSS → MetalFX core (`m4_ngx`), the FFX frame generation swap chain (`m4_ffx_fg`) and NVAPI for Streamline (`m4_nvapi`) |
| Draw-cost benchmark | `build/m5_drawbench [N]` | N tiny direct draws, then N ExecuteIndirect draws. Prints wall time per draw; with `D3D12MTL_LOG=1 D3D12MTL_PROFILE=1 D3D12MTL_PROFILE_MS=0.01` also GPU time. |

A shader compiler is not needed to run the tests: their HLSL (`tests/shaders`) is compiled ahead of
time into `build/shaders/*.h` with the DXC built above.

---

## Debugging and measuring

- **GPU errors** (page faults, timeouts) are logged as `GPU error` with the pipelines of the failed
  submit.
  - When testing a game, run a watchdog that kills it on the first one: a hung GPU can freeze the
    Mac's WindowServer.
  - Never remove barriers or synchronisation in a running game without one.
- **Slow frames:** `D3D12MTL_PROFILE_MS=5` lists the expensive submits and their shaders.
- **Wrong pixels:**
  - `D3D12MTL_SKIP` removes passes;
  - `D3D12MTL_PEEK_DIR` (see `docs/NOTES.md`) writes intermediate render targets;
  - `D3D12MTL_DUMP_DIR`, then `build/dxc/bin/dxc -dumpbin <file>`, shows a shader.
- `tools/game_status.sh <appid>` summarises the layer's log lines and the newest Unreal crash
  report.
- `tools/keysend` (a tiny Windows program) sends keys and mouse moves inside the prefix. The
  author's scripts use it to load a save and turn the camera for repeatable measurements.
- Metal frame capture: `MTL_CAPTURE_ENABLED=1 D3D12MTL_CAPTURE_DIR=<dir>`, then touch
  `<dir>/capture`.

---

## Repository layout

```
include/            d3d12mtl_abi.h (frontend <-> backend command stream and calls),
                    d3d12mtl_metalfx.h (MetalFX upscale request)
src/frontend/       D3D12 COM objects: device, resources, heaps, root signatures, PSOs,
                    command lists (recording), ExecuteIndirect signatures, swap chain glue
src/dxgi/           DXGI factory/adapter/output/swap chain
src/backend/        macOS side: backend.mm (replay, encoders, barriers, ExecuteIndirect, resources),
                    shader.mm (MSC, root signatures, pipelines, shader cache), present.mm,
                    dxil_patch.cpp (DXIL rewrites through DXC)
src/ffx_metalfx/    amd_fidelityfx_upscaler_dx12.dll replacement (FFX API -> MetalFX)
src/wine/           Wine glue: PE entry and unix-call tables
src/common/         shared helpers (formats, stage masks)
tests/              test programs and their HLSL
tools/              Steam tool, game runner, dependency fetcher, small helpers
patches/            local patch for DXC (build dxilconv on macOS)
docs/NOTES.md       lab notebook; docs/HUONG-DAN.md user guide (Vietnamese); docs/img/ screenshots
```

---

## Known problems

- **Nanite on M1 (emulated).** Nanite is on by default.
  - Expedition 33 used to quit in most sessions with camera turns. Now it plays for 15 min of
    turning without a quit.
  - The cause: Unreal's streaming sometimes gets a page request that is out of range for a new
    mesh, and the shipping build does not range-check it.
  - d3d12.so drops such requests before the game reads them. This is on only for the known game
    build; `D3D12MTL_NANITE_FIX=0` turns it off.
  - Use `-dxm-no-nanite` if a game still freezes while loading.
- **Busy scenes are geometry-bound.** In Expedition 33, with Nanite off, the fallback meshes and
  thousands of draws keep the GPU busy whatever the resolution.
- **First launch is slow:** every shader goes through MSC (and DXC for rewrites). Expedition 33 and
  Lies of P convert 10,000–35,000 shaders. They are cached afterwards. The cache key changes when
  the layer's shader rewrites change, so updates can trigger a recompile.
- **Frame generation** goes through MetalFX for FidelityFX API games.
  - It works in Lies of P.
  - Expedition 33 offers frame generation only to AMD, NVIDIA and Intel GPUs (we report Apple).
    With `-dxm-vendor-amd` it offers FSR frame generation, and it works: greenhouse 20.5 fps shown,
    10.2 rendered. (Its FFX plugin records frame generation only into a command list it asks the
    FG swap chain for; our DLL now provides one.) A changed vendor makes the game redo its settings
    benchmark once (it picked Epic and 1280×800 full screen): set Low again in the menu.
  - MetalFX interpolation costs ~4 ms of GPU per generated frame on an M1 Pro (Lies of P: 60 → 48
    rendered, 90 shown). That is MetalFX's own cost; lower settings leave it more room.
- **UE5 GPU skin cache** is off by default (`r.SkinCache.Mode=0`). In Expedition 33 it sometimes
  read a garbage bone-influence count (up to 255 per vertex) and took ~210 ms per frame.
  - Unaligned typed-buffer views were one cause, now fixed.
  - Buffer copies were tested and are correct. The rest is not found yet.
  - Skinning in the vertex shader looks the same. `-dxm-skincache` brings the skin cache back.
- **Leftover Wine processes:** the Steam tool now stops the game's `wineserver` (and Wine's helper
  processes) when the game exits or Steam stops it.
- **GPU tools services** (`GPUToolsReplayService`, `gputoolsserviced`) belong to macOS: the Metal
  HUD and Xcode start them. They are not part of the game; turn the HUD off if their memory matters.
- **Sound** already goes through CoreAudio natively (Wine's `winecoreaudio.drv`).
- **Not implemented:** DirectX Raytracing, sampler feedback, tiled resources, video encode/decode,
  UAV counters (append/consume), and real 64-bit atomics on M1.

---

## What was hard (and how it was solved)

A few of the bugs from the lab notebook that took the longest:

- **"Slow mode" at 3.5 fps.**
  - Symptom: about 1 run in 4 of Expedition 33 slid to 3.5 fps, with a 200 ms GPU skin-cache
    pass.
  - Cause: Metal texture-buffer views must start 16-byte aligned. MSC ignores the element offset
    in the descriptor, so UE's sub-allocated `Buffer<uint>` views read shifted data, and a loop
    count became a start index.
  - Fix: the view width encodes the offset (`16k + offset`), and a DXIL rewrite adds
    `GetDimensions() & 15` to every typed-buffer index.
- **ExecuteIndirect at 4 µs of CPU per draw.** A linear search per command made each render pass
  quadratic. A cursor and one batched GPU pre-pass dispatch per pass brought it to 0.47 µs, the
  same as a direct draw. Expedition 33's submit CPU went from 21 to 15 ms per frame.
- **Nanite on a GPU without 64-bit atomics.**
  - All 266 of Nanite's atomics are `InterlockedMax` on a 64-bit visibility buffer, and their
    results are unused.
  - The rewrite turns each one into a 32-bit max on the high word, an and, and a max on the low
    word, on a buffer-backed copy of the texture.
- **UE4 geometry shaders** (Lies of P shadows and fog) run as MSC's mesh-shader emulation.
- **Frame generation's CPU cost** (Lies of P) was 16 ms per present: UAV clears filled patterns on
  the CPU. They are GPU fills now, at 1.7 ms.
- **MetalFX instead of FSR:**
  - A 500-line DLL implements AMD's FidelityFX API (`ffxCreateContext`/`Query`/`Dispatch`).
  - It hands the game's colour, depth and motion textures to `MTL4FXTemporalScaler` through a
    private command.
  - A Metal fence orders MetalFX's own encoders after the game's work.

---

## For experts: architecture in detail

<details>
<summary>Click to expand: components, frame sequence, MetalFX path and shader path (detailed diagrams)</summary>

### Design points

```
 Windows game (x86-64, runs under FEX/ARM64EC in Protium's Wine)
        │  ID3D12Device / ID3D12GraphicsCommandList / IDXGISwapChain …
        ▼
 d3d12.dll + dxgi.dll  (ARM64X PE, src/frontend, src/dxgi)
   • COM objects, descriptor heaps, root signatures, resource state tracking
   • every command list is recorded into a compact binary command stream
        │  __wine_unix_call (one call per ExecuteCommandLists / object creation)
        ▼
 d3d12.so  (arm64 macOS, src/backend)
   • replays the stream into MTL4CommandBuffers (render / compute / blit encoders)
   • DXIL → metallib with Metal Shader Converter (+ DXBC → DXIL with dxilconv)
   • residency sets, argument tables, barriers, ExecuteIndirect pre-passes, presentation
        ▼
 Metal 4 on the Apple GPU
```

Key design points:

- **Metal 4 only** (`MTL4CommandQueue`, `MTL4ArgumentTable`, `MTL4Compiler`, residency sets).
  D3D12's explicit model (descriptor heaps, root signatures, barriers) maps onto it with little
  translation.
- **Shaders:** Metal Shader Converter (MSC) turns DXIL into Metal IR using the game's root
  signature. Results are cached on disk in `~/Library/Caches/d3d12mtl/msc`. Before MSC, dx12-metal
  can rewrite a shader's DXIL (through DXC's disassembler and assembler):
  - typed-buffer offsets, so unaligned `Buffer<T>` views read the right data;
  - 64-bit atomics turned into 32-bit ones, so Nanite runs on M1.
- **Descriptors** are MSC's `IRDescriptorTableEntry` (GPU address, `MTLResourceID`, metadata)
  written straight into a shared `MTLBuffer` per descriptor heap.
- **ExecuteIndirect:** a GPU pre-pass copies the game's argument buffers into Metal's indirect
  layouts and builds per-command root arguments. All pre-passes of a render pass run as **one**
  dispatch ahead of the pass.
- **Geometry shaders** run as Metal mesh pipelines, through MSC's geometry emulation.
- **Presentation** goes through a `CAMetalLayer` in Wine's macOS window. Optional full-resolution
  screenshots can be written for testing.
- **Game-specific helpers live in the Steam tool, not in the layer.** For example, it writes
  Unreal Engine cvars into the game's `Engine.ini`.

More detail:

- [ARCHITECTURE.md](ARCHITECTURE.md): the original design.
- [docs/NOTES.md](docs/NOTES.md): the lab notebook. Every bug, measurement and decision, newest at
  the bottom (about 2,000 lines).

---

### Diagrams

### Components

```mermaid
flowchart TB
  subgraph Mac["macOS (Apple Silicon)"]
    Steam["Steam for macOS"] --> Tool["Steam Play tool<br/>tools/steam-tool/run<br/>(options, -dxm- flags, Engine.ini cvars)"]
    Tool --> Launch["Protium steamplay-launch<br/>(prefix, Steam bridge)"]
    Launch --> Wine["Protium Wine 11<br/>fsync · winemac.drv"]
    subgraph Process["Game process (ARM64EC)"]
      Game["Game .exe (x86-64)"] -- "FEX JIT<br/>hardware TSO" --> FEX["FEX"]
      Game -- "COM calls" --> FE["d3d12.dll / dxgi.dll<br/>(ARM64X PE, src/frontend, src/dxgi)"]
      Game -- "ffxCreateContext/<br/>ffxDispatch" --> FFX["amd_fidelityfx_*_dx12.dll<br/>replacement (src/ffx_metalfx)"]
      FFX -- "SetPrivateData<br/>(private command)" --> FE
    end
    Wine --> Process
    FE -- "__wine_unix_call<br/>command stream" --> BE["d3d12.so (arm64 macOS)<br/>src/backend: replay · shaders · present"]
    BE --> MSC["Metal Shader Converter<br/>DXIL → metallib (+ DXC rewrites,<br/>dxilconv for DXBC)"]
    BE --> M4["Metal 4<br/>MTL4CommandQueue · argument tables ·<br/>residency sets"]
    BE --> MFX["MetalFX<br/>temporal scaler · frame interpolator"]
    M4 --> GPU["Apple GPU (TBDR)"]
    MFX --> GPU
  end
```

### One frame, from the game's commands to the screen

```mermaid
sequenceDiagram
  participant G as Game threads (x86-64 via FEX)
  participant F as Frontend (d3d12.dll)
  participant B as Backend replay (d3d12.so)
  participant S as Shader path (MSC / DXC)
  participant Q as Metal 4 queue / GPU
  G->>F: CreateGraphicsPipelineState / CreateComputePipelineState
  F->>B: DXIL + root signature
  B->>S: rewrite DXIL if needed (typed-buffer offsets, 64-bit atomics), MSC → metallib (disk cache)
  S-->>B: MTLRenderPipelineState / MTLComputePipelineState
  G->>F: record command lists (draws, dispatches, ExecuteIndirect, barriers, root args)
  F->>F: encode into a compact command stream (no Metal yet)
  G->>F: ExecuteCommandLists
  F->>B: one unix call per submit
  B->>B: replay: render passes, deferred clears as load actions, batched ExecuteIndirect pre-pass
  B->>Q: commit MTL4CommandBuffer (queue barrier per encoder)
  G->>F: Present
  F->>B: swapchain_present
  B->>Q: [FG] MetalFX interpolates prev ↔ current → generated frame shown
  B->>Q: blit back buffer → CAMetalDrawable (real frame, paced half a frame later with FG)
```

### Upscaling and frame generation with MetalFX

```mermaid
flowchart LR
  subgraph Game["Game (FSR 3.1 / FSR 4 through the FidelityFX API)"]
    R["Render at 59 % / 50 % / 33 %"] --> U["ffxDispatch(upscale)<br/>colour · depth · motion · jitter"]
    U --> P["UI, post"] --> FP["ffxDispatch(FG prepare)<br/>depth · motion · camera"] --> PR["Present"]
  end
  U -- "private command" --> TS["MTL4FXTemporalScaler<br/>render size → display size"]
  FP -- "private command" --> ST["Swap chain state:<br/>this frame's depth + motion"]
  PR --> FI["MTL4FXFrameInterpolator<br/>previous + current colour"]
  ST --> FI
  FI --> D1["Drawable 1: generated frame"]
  PR --> D2["Drawable 2: real frame<br/>(presentAfterMinimumDuration ½ frame)"]
```

### Shader path

```mermaid
flowchart LR
  A["Game shader bytecode"] --> B{"DXBC (SM 5)?"}
  B -- yes --> C["dxilconv (DXC, ported to macOS)<br/>DXBC → DXIL"]
  B -- no --> D["DXIL"]
  C --> D
  D --> E{"needs a rewrite?"}
  E -- "typed buffer access" --> F["index += GetDimensions() & 15<br/>(unaligned views)"]
  E -- "64-bit atomics on M1" --> G["UMax64 → 3 × 32-bit atomics<br/>on a buffer-backed texture"]
  E -- no --> H
  F --> H["Metal Shader Converter<br/>+ game's root signature"]
  G --> H
  H --> I["metallib → disk cache<br/>~/Library/Caches/d3d12mtl/msc"]
  I --> J["MTL4Compiler → GPU binary<br/>(Metal's own cache)"]
```



</details>

---

## Origins and references

**dx12-metal is a fork of the [Protium](https://github.com/0xLeathery/protium) idea and runs on its
runtime.**
- Protium (Ethan Hurst) ports Valve's [Proton](https://github.com/ValveSoftware/Proton) to macOS:
  Wine, FEX for x86-64 games on Apple Silicon, fsync for macOS, and a Steam Play launcher.
- dx12-metal took that base and replaced the Direct3D 12 path, which in Protium is vkd3d-proton →
  Vulkan → MoltenVK, with a layer that goes straight to Metal 4.
- `make -f x64.mk install` copies Protium's runtime and puts dx12-metal's DLLs into the copy. The
  Steam tool uses Protium's `steamplay-launch`.
- Protium's licence covers its own files; its Wine, FEX and Proton parts keep their upstream
  licences.

Projects read, used or learned from:

| Project | What it gave this project |
|---|---|
| [Protium](https://github.com/0xLeathery/protium) | The runtime: Wine 11 with ARM64EC, FEX with hardware TSO, macOS fsync, the Steam Play launcher and prefix handling. The starting point of this fork. |
| [Valve Proton](https://github.com/ValveSoftware/Proton) | What Protium ports: the Steam Play design, prefixes, `lsteamclient`. |
| [Wine](https://gitlab.winehq.org/wine/wine) | PE/Unix split (`__wine_unix_call`), the Mac driver whose Metal view dx12-metal presents into. |
| [FEX-Emu](https://github.com/FEX-Emu/FEX) | x86-64 → ARM64 JIT (ARM64EC) that runs the game's code; tuning knobs (`FEX_MULTIBLOCK`, `FEX_SMCCHECKS`). |
| [DXMT](https://github.com/3Shain/dxmt) | Direct3D 11 → Metal. Its Wine ↔ Metal bridge and design informed ARCHITECTURE.md; per-resource hazard tracking ([#51](https://github.com/3Shain/dxmt/pull/51), [#73](https://github.com/3Shain/dxmt/pull/73)) informs the barrier plan; it is the DX11 fallback tool. |
| [vkd3d-proton](https://github.com/HansKristian-Work/vkd3d-proton) | The reference D3D12 implementation on Vulkan: root signatures, descriptor heaps, ExecuteIndirect handling. |
| [MoltenVK](https://github.com/KhronosGroup/MoltenVK) | Vulkan → Metal lessons: argument buffers, concurrent pipeline compilation, prefill encoding, MTLHeap aliasing, load/store actions. |
| [DXVK](https://github.com/doitsujin/dxvk) | How a translation layer structures its command stream and its state caches. |
| [Apple Metal Shader Converter](https://developer.apple.com/metal/shader-converter/) | DXIL → Metal IR with D3D12 root signatures, descriptor tables, geometry-shader emulation. |
| [Microsoft DirectX-Headers](https://github.com/microsoft/DirectX-Headers) | D3D12/DXGI headers. |
| [Microsoft DirectXShaderCompiler](https://github.com/microsoft/DirectXShaderCompiler) | DXIL disassembler and assembler for the shader rewrites, and `dxilconv` (DXBC → DXIL, ported to macOS in `patches/`). |
| [AMD FidelityFX SDK](https://github.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK) | The FFX API (upscaler, frame generation, swap chain) that `src/ffx_metalfx` implements with MetalFX. |
| [fsr4-native-macos](https://github.com/UzenUPoZiTiV4ik/fsr4-native-macos) | Studied: FSR 4 in Metal and MetalFX interception in D3DMetal. Too costly on M1 Pro, so MetalFX was chosen. |
| [wine-msync](https://github.com/marzent/wine-msync) | Studied: Mach-semaphore synchronisation. Protium's fsync already covers it (see docs/NOTES.md). |
| [apple-silicon-port-factory](https://github.com/mweinbach/apple-silicon-port-factory) | Barrier-narrowing ideas for D3DMetal ([#41](https://github.com/mweinbach/apple-silicon-port-factory/pull/41)). |
| Apple: [TBDR guide](https://developer.apple.com/documentation/metal/tailor-your-apps-for-apple-gpus-and-tile-based-deferred-rendering), [load and store actions](https://developer.apple.com/documentation/metal/setting-load-and-store-actions), [Optimize Metal performance for Apple silicon Macs (WWDC20)](https://developer.apple.com/videos/play/wwdc2020/10632), [Game Porting Toolkit](https://developer.apple.com/games/game-porting-toolkit) | How the GPU wants to be fed; what D3DMetal does. |
| [Epic: Unreal Engine on macOS](https://www.unrealengine.com/en-US/tech-blog/bringing-unreal-engine-on-macos-up-to-feature-parity-with-windowsprogress-report) | How UE behaves on Apple GPUs (TSR cost, Lumen software tracing, Nanite limits). |

---

## Licence and credits

dx12-metal is licensed under the **GNU LGPL 2.1 or later** (see [LICENSE](LICENSE)).

It builds on, and is grateful to:

- **Apple** Metal, Metal 4, MetalFX and **Metal Shader Converter**. MSC is not redistributed; get it
  from Apple.
- **Microsoft DirectX-Headers** (MIT) and **DirectXShaderCompiler** (NCSA): DXIL disassembly,
  assembly and `dxilconv`. Fetched by `tools/fetch_deps.sh`, not vendored.
- **AMD FidelityFX SDK** (MIT): `src/ffx_metalfx` follows the structure layouts of its public FFX API
  headers.
- **Wine**, and **Protium**'s macOS Wine runtime with FEX (ARM64EC) for x86-64 games.
- **DXMT**: its design and Wine-Metal bridge informed the architecture. The DX11 fallback tool uses
  Protium's DXMT build.

Game names and screenshots in `docs/` belong to their owners and are used only to document
compatibility.
