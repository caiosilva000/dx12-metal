#!/bin/bash
# Native-resolution E33 frames from many camera angles (training data). usage: QM=0 N=40 capture.sh tag
K=$HOME/projects/protium-release/testkit
VARIANTS="cap:" WIN=5 SECS=1500 INI_ADD="" EXTRA="D3D12METAL_METALFX_FG=0 D3D12MTL_MFX_CNN=0" UPS=FFXFSR4TemporalUpscaling QM=${QM:-0} FG=0 \
  CAPTURE_HOOK=$K/capture_hook.sh $K/e33shot.sh "$1"
