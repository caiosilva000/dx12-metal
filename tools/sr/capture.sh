#!/bin/bash
# Native-resolution E33 frames from many camera angles (training data). usage: QM=0 N=40 capture.sh tag
K=$HOME/projects/protium-release/testkit
VARIANTS="cap:" WIN=5 SECS=1500 INI_ADD="" EXTRA="D3D12MTL_ANR_FG=-1 D3D12MTL_MFX_SR=0" UPS=DLSS QM=${QM:-0} FG=0 \
  CAPTURE_HOOK=$K/capture_hook.sh $K/e33shot.sh "$1"
