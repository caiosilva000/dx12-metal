# Handoff (2026-12-04): short brief for a new Claude session

Read `CLAUDE.md` first: it has the project, layout, build, defaults and key mechanisms. This file adds the user's rules in brief and the latest state.

## User's rules (also in CLAUDE.md and memory)
- Reply in **simple Vietnamese**. Code, comments, NOTES and README are in English.
- Make technical choices yourself. Ask only for sudo, money or an Apple ID. Never type passwords.
- After each finished batch: commit and `git push` without asking. Every commit ends with
  `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
- `docs/NOTES.md` logs only work that is kept. A failed experiment is removed (code and notes).
- GPU safety: run a watchdog that kills the game on `GPU error`. Sync or barrier experiments go into unit tests first.
- Keep progress messages short. Make the smallest complete change, and say what was not checked.
- The user often works over Remote Control. End each turn with a Vietnamese summary and one clear question.
- Keep the user's email private. Use `"${VAR:?}"` with `rm`.

## Done on 2026-12-04 (all pushed)
- `c44f35e`: occlusion queries resolve to 2^24 samples, not 1. Elden Ring had faded out objects while the camera stood still.
- `bf9bc7a`: the Linux engine is used only with `-dxm-linux`. Every game, Elden Ring included, uses the usual Wine path by default.
- `13700dd`: README has an Elden Ring row in Compatibility & Benchmarks (~30 fps, playable).
- `792969e`: `FEX_PROFILESTATS` is no longer set with the HUD. It crashed Elden Ring in FEX
  `TryCompileBlock` (stats slot at 0x7000000040). The HUD's FEX line now needs `-dxm-env:FEX_PROFILESTATS=1`.
- `809995f`: mouselook moves now set `raw_x`/`raw_y`. Protium's winemac sends raw input only from those fields,
  and Elden Ring reads raw input. Mouselook is on by default again. The patched `winemac.so` is installed in
  `runtime-d3d12mtl/lib/wine/aarch64-unix/`. To rebuild it, see the "Mouselook" paragraph in CLAUDE.md.

- Real occlusion queries (Metal visibility results, `D3D12MTL_OCCLUSION_FAKE=1` = old constant). Elden Ring: ~28 a
  frame, the user saw a small fps gain; no clean A/B yet. Trackpad mouselook works with it (597 moves posted).

## Elden Ring on the usual Wine path
- The user swapped the files in `steamapps/common/ELDEN RING/Game`: the EAC launcher is now `start_protected_game1.exe`,
  and `start_protected_game.exe` is a copy of `eldenring.exe` (offline play). A Steam "Verify files" or update undoes this.
- Its prefix is `~/projects/protium-release/compatdata/1245620/pfx`. The newest save was copied in from the Linux engine
  prefix (`~/projects/linux-engine/home/prefix/.../EldenRing`).
- Log: `~/projects/protium-release/logs/1245620.log`. Launch with `open steam://rungameid/1245620`. To make the game
  active: `osascript -e 'tell application id "com.redshot.proton.wine" to activate'`.
- `keysend.exe` finds Elden Ring's window too. `~/projects/protium-release/testkit/er.sh` drives it headless (load, shot,
  live A/B, stop); `testkit/gpuusers.py` gives GPU ms/s per process.
- Mouse stats: add `export WINEMAC_INPUT_STATS=$HOME/projects/protium-release/logs/input` to
  `~/Library/Application Support/Steam/compatibilitytools.d/d3d12-metal/d3d12-metal.conf`. Restore the conf afterwards.

## Barrier/pass work (2026-12-04)
- Kept: render passes go on through barriers on other resources (`D3D12MTL_PASS_BARRIER_KEEP`, +0.7 % E33, +0.3 % ER).
- Not built, with reasons in NOTES: encoder barriers for UAV passes (0-1 a frame), narrower per-encoder queue barriers
  (unsafe with Metal 4 queue barrier semantics plus bindless heaps; ceiling < 1 ms a frame).
- Elden Ring's ~150 pass ends a frame are RT → SRV transitions it needs.

## Elden Ring HDR (2026-12-04)
- Works through our `amd_ags_x64.dll` (see NOTES). The user still has to look at it on the XDR screen.
- Its Display menu has "Device for On-Screen Prompts" (set to Keyboard and Mouse): relevant to the DualSense question.

## Open
- DualSense now reaches games as itself (winebus fixes, see NOTES); the user still has to check prompts and rumble in
  Cyberpunk / E33, and Bluetooth. Mouse lost in game (Elden Ring): needs the user. The conf has
  `WINEMAC_INPUT_STATS` and `WINEDEBUG=+loaddll,+hid` for that session; remove them after.
  Suspect: SDL uses its MFi/CoreHaptics path when HIDAPI cannot open the pad (Input Monitoring), unverified.
- `SV_VertexID` seems not to include `StartVertexLocation` for `DrawInstanced(…, start > 0)` (seen while writing
  `m4_queries`: a draw at start 12 drew vertices 0-5). Needs a unit test; D3D12 includes it.
- Elden Ring performance: ~39-40 fps in game, GPU-bound (100 %). Next: an A/B of `D3D12MTL_OCCLUSION_FAKE=1`, and the
  pass profile (`D3D12MTL_PASS_PROFILE=1`) to find heavy passes.
- Elden Ring: fog denser than on Windows (Clouds9 / PS_SceneComposite); controller prompts, rumble, startup whiteout
  and red flash, cave grain.
- Mouselook with a mouse that GCMouse reports (raw path): untested. E33 and Cyberpunk not re-tested after `809995f`.
