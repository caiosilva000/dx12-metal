# Plan after 2026-12-07

## 0. Close what is open (days, do first)
1. Expedition 33 on the DLSS path: **fixed & verified (2026-12-07)** (`nvngx.cpp`: pixel-space `DLSSG.MvecScale = (1, 1)` kept instead of `(-501.5, +324.0)`, `MultiFrameIndex = 2` accepts `OutputReal == nullptr` in 3x MFG, `g_fg_real_seq` ping-pongs copy buffers per real frame; verified in-game with `0` GPU errors, symmetric interpolation `PSNR(prev,gen) ≈ PSNR(gen,real) ≈ +2 dB` over `PSNR(prev,real)`, crisp frames).
2. Cyberpunk: **hardware dual-source blending fixed (2026-12-07)** (`shader.mm` MSC `ForceEnabled`, `124 -> 0` warnings, `m4_dualsrc` passing) and startup `zero_new_textures` deferred-wait ordering fixed (`0` startup GPU errors across 7 launches); re-check x3 in play; the menu starting on 3X remains cosmetic (see CLAUDE.md).
3. Smoothness on the 120 Hz screen: **fixed self-throttle trap & uneven gen0/real pacing (2026-12-07)** (`framegen.mm` subtracts `fg_prev_backlog` from `fg_period`, paces `gen0` equally with `real`, and subtracts a 2.8 ms vblank margin so 60/120 fps land cleanly without 51.4/80.0 fps hysteresis locks).
4. Lies of P, Elden Ring: nothing ships `nvngx_dlss.dll`, they keep FSR / `-dxm-fg` (now with linear sRGB/PQ decoding in Spatial `DXM-SR` and real `kDispatchReactiveMask`). Confirm no regression.

## 1. Where the next big effort goes: D3D10/11 games (today: DXMT, stock, no upscaling or frame generation of ours)
Options, with a recommendation:
- A. **Keep DXMT, add our post chain to it** (smallest). DXMT presents D3D11 games; D3D11 games have no FSR/DLSS hooks, so the existing no-hook features apply: `-dxm-upscale` (MetalFX spatial + `DXM-SR`) and `-dxm-fg` (ANR with motion estimated from frames, `flow_frame`). Work: hook DXMT's swap chain present (patch DXMT, or capture its CAMetalLayer output) into our `present.mm` / `framegen.mm`. Days to 2 weeks. Quality of generated frames is limited by estimated motion (Elden Ring: 32 -> 57 shown).
- B. **Our own D3D11 -> Metal 4 front end on our back end** (rewrite on the existing `d3d12mtl_abi.h` command stream). Gains: our shader cache/PSO work, residency, ANR, MetalFX, HUD, pacing, D3D11 depth/motion could come from engine hooks (DLSS/FSR in D3D11 games through our NGX/FFX shims). Cost: months. D3D11's implicit state tracking and immediate/deferred contexts need a state machine on top of our coarse barrier model; DXMT already solved much of it. Only worth it if A shows DXMT is the bottleneck (CPU or GPU) in the games the user wants.
- C. **D3D11-on-D3D12** (a D3D11 layer that issues D3D12 calls into our existing layer, like d3d11on12): least new back-end code, but double translation costs CPU, and D3D11 resource states must be tracked to emit D3D12 barriers. Medium (weeks to months). Not better than B for performance.
- Fact check (2026-12-07): DXMT's `winemetal.so` in our runtime has no `MTL4` symbols (0 hits) and uses the classic API (`newCommandQueueWithMaxCommandBufferCount:`, `MTLCommandBuffer`, `computeCommandEncoderWithDispatchType:`). So DXMT is pre-Metal 4, as the user said. Whether Metal 4 itself would make DXMT faster is NOT measured: our D3D12 layer's gains came from our own work (batching, barriers, passes), not from the API version. Porting DXMT's encoder layer to Metal 4 is a big job (option D below); do it only after profiling shows API/CPU encode overhead is the limit in the chosen games.
- D. **Port DXMT (fork) to Metal 4** (argument tables, residency sets, MTL4 queues/encoders): months, a permanent fork to merge against upstream. Same effort class as B but keeps DXMT's shader compiler and D3D11 semantics; B reuses our back end instead. Choose between B and D after the profile.
- Recommendation: **A now, decide B after measuring** (which D3D11 games, what limits them: DXMT's CPU use, shader compile stutter, missing features). Ask the user for the D3D11 games they care about before starting.

## 2. Vulkan games (today: KosmicKrisp from Protium's runtime)
- Vulkan -> Metal 4 of our own is the largest job (months, a whole driver); KosmicKrisp already does it. Better value: put the same post chain on top of KosmicKrisp's present (same idea as A) and file/fix bugs upstream. Do not write a Vulkan driver.

## 3. D3D12 performance (ongoing, per game; see CLAUDE.md "Open work")
- Merge render passes / narrower barriers (GPU-bound everywhere: Cyberpunk 100 % GPU at ~37 base fps; ANR costs ~4.5 ms per real frame, four image kernels left), E33 Nanite shadowed-area darkness, encode Metal at `Close()` on CPU-bound scenes.

## 4. Product
- Install flow and docs stay current (`tools/install.sh`, `docs/HUONG-DAN.md`); test every default change (like "DLSS for all games") on each installed game before telling the user it is done.
