# DXM-SR training tools (the learned CNN after MetalFX)

The shipped nets are `dxm_clean_sr_v5` / `dxm_clean_sr_v6` in `src/backend/metalfx_cnn.inc`, with weights generated
into `src/backend/metalfx_v{5,6}_weights.inc`. The data and the venv live in `~/projects/protium-release/testkit`.

1. `capture.sh` / `capture_hook.sh`: Expedition 33 at native resolution (DXM-SR off), frames from different views.
2. Pairs (what MetalFX outputs for a native frame, rendered point-sampled at 58.8 % with Halton jitter):
   - `mkpairs.sh` + `mfxpairs.mm`: static camera (N accumulated frames).
   - `mkmotion.py` + `mfxpairs2.mm`: moving camera (random pans 1–16 px/frame, zooms, 30 % static), exact motion vectors
     into MetalFX; writes `NNN.{mfx,gt}.ppm`, `NNN.mv.f16` (motion, output px), `NNN.lr.ppm` + `.jit` (last low-res frame).
3. `cleansr_eval.mm`: PSNR of MetalFX and of a kernel against native, GPU time, `DUMPDIR` dumps outputs
   (`KERNEL=dxm_clean_sr_v4 DUMPDIR=...` gives the v4 base images the CNN is trained on top of).
4. `train5.py ARCH STEPS out.npz` (MLX; `TRAIN="pairs:v4dumps,..." VAL="a:b;c:d"`): `sep8` = v5, `sep8m` = v6
   (motion input); also `sepCxL[d][m][l]` variants used in the experiments.
5. `export5.py` (v5) / `export6.py` (v6) → `.bin`, then `gen_v5_weights.py [--v6] w.bin > src/backend/metalfx_v6_weights.inc`.

`span_sisr.py`: SPAN as a single-frame 2x upscaler against MetalFX at 50 % (rejected, NOTES 2026-12-03);
`train5.py spanCxL`: SPAN blocks as the residual net.

Older pieces: `train.py` / `export.py` / `anerun.swift` (a Core ML refiner on the Neural Engine, ~21 ms a frame: rejected).
