# Experimental: a neural refiner after MetalFX, run on the Neural Engine

Not wired into the game. Pieces (2026-12-02):
- `capture.sh` / `capture_hook.sh`: Expedition 33 at native resolution, ~40 frames from different camera angles
  (needs the test kit's `e33shot.sh` in `~/projects/protium-release/testkit`).
- `train.py` (MLX, `pip install mlx numpy` in a venv): a 29.5k-parameter residual conv net (3->32, 3x 32->32,
  32->3, 3x3, LeakyReLU) trained on (degraded native -> native) patches.
- `export.py`: trained weights -> Core ML NeuralNetwork `.mlmodel` (no coremltools needed).
- `anerun.swift`: runs the model on one PPM frame on the ANE / GPU / CPU and times it (ANE: ~21 ms at 1728x1117).
- `mfxpairs.mm`: meant to give real MetalFX outputs for training (jittered low-res renders of a native frame
  through `MTLFXTemporalScaler`); its output is still too dark and blurry (work in progress).
Status: the first models, trained on synthetic degradations, over-sharpen real MetalFX frames.
