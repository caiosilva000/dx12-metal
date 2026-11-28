# dx12-metal

**Direct3D 12 → Metal 4 for Windows games on Apple Silicon Macs.**

dx12-metal is a replacement `d3d12.dll` / `dxgi.dll` for Wine. A Windows game's Direct3D 12 calls are
recorded on the Windows side, replayed on the macOS side into **Metal 4** command buffers, and its
DXIL/DXBC shaders are converted to Metal with Apple's **Metal Shader Converter**. The goal is
"click Play in Steam and the game runs" on an M1-class Mac, with no Windows and no virtual machine.

> 🇻🇳 Hướng dẫn chơi bằng tiếng Việt: [docs/HUONG-DAN.md](docs/HUONG-DAN.md)

> **Status: experimental.** Two Unreal Engine games are playable on a 16 GB M1 Pro (see
> [Status](#status)). Expect bugs, first-launch shader compilation that takes minutes, and the
> occasional crash. This is a research project, not a product. It is not affiliated with Apple,
> Microsoft, AMD, Valve, Epic Games or any game publisher.

---

## Contents

- [Status](#status)
- [How it works](#how-it-works)
- [Requirements](#requirements)
- [Building](#building)
- [Playing a Steam game](#playing-a-steam-game)
- [Options (`d3d12-metal.conf`)](#options-d3d12-metalconf)
- [Launch flags (Steam Launch Options)](#launch-flags-steam-launch-options)
- [Environment variables](#environment-variables)
- [Tests](#tests)
- [Debugging and measuring](#debugging-and-measuring)
- [Repository layout](#repository-layout)
- [Known problems](#known-problems)
- [What was hard (and how it was solved)](#what-was-hard-and-how-it-was-solved)
- [Licence and credits](#licence-and-credits)

---

## Status

Measured on a **MacBook Pro 16" M1 Pro, 16 GB, macOS 27.3**. The window is 1728×1117 (points),
the game's Low preset and its temporal upscaler are used, and 0 GPU errors were seen in every
run below.

### Clair Obscur: Expedition 33 (Steam 1903340, Unreal Engine 5.4)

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

- 27–31 fps at the test spot with FSR 3 upscaling. Shader model 5 (DXBC) shaders go through a
  macOS port of DXC's `dxilconv`.
- Geometry-shader shadows and fog work (emulated with mesh shaders).
- FSR 3 frame generation works: about 45–50 fps presented, about 23 rendered.

### Other D3D12 games

Untested. Anything that needs DirectX Raytracing, sampler feedback or a real 64-bit atomic
instruction on M1 (Apple7 GPU family) will not work. M2 and later have native 64-bit atomics.

---

## How it works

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
| `D3D12METAL_METALFX=1` | on (set by the installer for this setup) | Puts dx12-metal's `amd_fidelityfx_upscaler_dx12.dll` into the game folder, for games on AMD's FidelityFX API such as Expedition 33. The game's "FSR" then upscales with **MetalFX's temporal scaler**, which is faster on Apple GPUs. The original file is kept as `.orig` and restored when the option is off. |
| `D3D12METAL_NANITE=1` | off | UE5: Nanite on, with 64-bit atomics emulated by a DXIL rewrite (M1 has none). Better picture in Nanite-heavy scenes, but unstable (see Known problems). |
| `D3D12METAL_FAST_SHADOWS=1` | off | UE5: cascaded shadow maps with PCF instead of virtual shadow maps. Pairs with Nanite; a small gain without it, but some shadows are lost. |
| `D3D12METAL_SSGI_VOXEL=1` | off | Experimental: UE5's screen-space GI pass is replaced by a voxel-cone GI computed by dx12-metal. Same cost, similar picture. |
| `D3D12METAL_HUD=1` | off | Metal performance HUD (fps, GPU time, memory). |
| `D3D12METAL_RETINA=1` | off | Gives the game real Retina pixels (for example 3456×2234) instead of points. Four times the pixels. |
| `D3D12METAL_MODE=dx11` | per tool | Use Protium's DXMT (Direct3D 11) runtime instead. |
| `export D3D12MTL_RAM_PERCENT=70` | 80 | How much of the Mac's RAM the game may keep in GPU allocations before the layer trims. |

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
| `-dxm-nanite` / `-dxm-no-nanite` | UE5 Nanite through 64-bit atomic emulation |
| `-dxm-fast-shadows` / `-dxm-no-fast-shadows` | UE5 cascaded shadow maps instead of virtual shadow maps |
| `-dxm-ssgi-voxel` / `-dxm-no-ssgi-voxel` | experimental voxel GI in place of UE5's screen-space GI |
| `-dxm-hud` / `-dxm-no-hud` | Metal performance HUD |
| `-dxm-retina` | real Retina pixels |
| `-dxm-dx11` | Protium's DXMT (Direct3D 11) runtime instead of dx12-metal |
| `-dxm-profile` | GPU profile line in the log every 2 s (`D3D12MTL_PROFILE=1`) |
| `-dxm-profile-ms=<ms>` | also log every submit slower than `<ms>`, with its shaders |
| `-dxm-no-shader-cache` | convert every shader again (slow; for testing shader changes) |
| `-dxm-no-typed-offset` | turn off the unaligned typed-buffer fix (for comparisons) |
| `-dxm-skip=<a>\|<b>\|=<exact>` | skip passes by shader entry name (`D3D12MTL_SKIP`) |
| `-dxm-no-fsync` | turn off Wine's fsync for this launch (see below) |
| `-dxm-fsync-stats[=<s>]` | log how the game's threads sleep and wake, every `<s>` seconds (default 10) |
| `-dxm-env:NAME=value` | set any `D3D12MTL_*`, `D3D12METAL_*`, `MTL_*` or `WINE_FSYNC_*` variable, e.g. `-dxm-env:D3D12MTL_SSGI_VOXEL_SIZE=40`. Other names are refused. |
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
| `D3D12MTL_PROFILE=1`, `D3D12MTL_PROFILE_MS=<ms>` | Every 2 s: GPU busy time, encoders, barriers, draws, ExecuteIndirect counts. With `_MS`, also every submit slower than that, with the pipelines it used. |
| `D3D12MTL_SCREENSHOT_DIR=<dir>` | Touch `<dir>/shot` to write the next presented frame as `frameN_full.ppm`. |
| `D3D12MTL_SKIP=<a>\|<b>\|=<exact>` | Skip draws and dispatches whose shader entry name contains `a` or `b`, or is exactly `exact`. Use it to bisect visual bugs or measure a pass's cost. |
| `D3D12MTL_DUMP_DIR=<dir>`, `D3D12MTL_DUMP_MATCH=<name>` | Write the DXIL of matching shaders (`<pso>_<entry>.<stage>.dxil`). |
| `D3D12MTL_NO_SHADER_CACHE=1`, `D3D12MTL_CACHE_DIR=<dir>` | Shader cache off, or elsewhere. |
| `D3D12MTL_ATOMIC64=1` | Report 64-bit atomics support. UE5 needs it for its D3D12 path; the Steam tool sets it. |
| `D3D12MTL_ATOMIC64_EMU=1` | Emulate 64-bit atomics (Nanite on M1). `=2` forces it on M2+ too. |
| `D3D12MTL_TYPED_OFFSET=0` | Turn off the unaligned typed-buffer fix (for comparisons). |
| `D3D12MTL_SSGI_VOXEL=1` (+`_SIZE`, `_SCALE`, `_AO`, `_AGE`, `_DEBUG`) | Voxel GI in place of UE's SSGI pass. |
| `D3D12MTL_COMPAT=d` | MSC compatibility flags: keep only bounds checks, min-LOD clamp and LOD bias. About +1.5 %, but risky. |
| `D3D12MTL_DXCOMPILER_PATH`, `D3D12MTL_DXILCONV_PATH`, `D3D12MTL_MSC_PATH` | Where to find the DXC / dxilconv / MSC libraries. By default they are looked for next to `d3d12.so`, then in `/usr/local/lib`. |

---

## Tests

| Suite | Command | Runs |
|---|---|---|
| Native macOS | `make test` | 12 programs (13 runs) against `libd3d12mtl.dylib` with `MTL_DEBUG_LAYER=1`: clears and readback, triangle, compute, textures, mesh, compatibility, ExecuteIndirect, formats (typed buffers incl. unaligned views, BC1, layered rendering, UAV clears), null descriptors, geometry shaders, deferred clears, 64-bit atomic emulation. |
| Windows arm64 in Wine | `make -f wine.mk test` | the same programs as Windows executables, plus windowed presentation (300 frames) |
| Windows x86-64 in Wine + FEX | `make -f x64.mk test` | as above, the way real games run |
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
                    dxil_patch.cpp (DXIL rewrites through DXC), ssgi_voxel.inc (voxel GI kernels)
src/ffx_metalfx/    amd_fidelityfx_upscaler_dx12.dll replacement (FFX API -> MetalFX)
src/wine/           Wine glue: PE entry and unix-call tables
src/common/         shared helpers (formats, stage masks)
tests/              test programs and their HLSL
tools/              Steam tool, game runner, dependency fetcher, small helpers
experimental/       stand-alone experiments (voxel lighting override and its GPU test)
patches/            local patch for DXC (build dxilconv on macOS)
docs/NOTES.md       lab notebook; docs/HUONG-DAN.md user guide (Vietnamese); docs/img/ screenshots
```

---

## Known problems

- **Nanite on M1 is unstable.** With `D3D12METAL_NANITE=1`, about half the runs freeze or quit
  while loading. Some runs also show garbage triangles in the sky. Nanite's streaming reads bad
  page data from the GPU; the root cause is still open.
- **Busy scenes are geometry-bound.** In Expedition 33, with Nanite off, the fallback meshes and
  thousands of draws keep the GPU busy whatever the resolution.
- **First launch is slow:** every shader goes through MSC (and DXC for rewrites). Expedition 33 and
  Lies of P convert 10,000–35,000 shaders. They are cached afterwards. The cache key changes when
  the layer's shader rewrites change, so updates can trigger a recompile.
- **Frame generation in Expedition 33** loads AMD's DLL but does not turn on yet. It works in
  Lies of P.
- Cutscene videos may show magenta: Protium's FFmpeg has no H.264 decoder.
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
