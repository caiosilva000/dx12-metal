#!/bin/bash
# mkpairs.sh <capture dir> <out dir> <frames> : MetalFX pairs (point-sampled, jitter sign -1) for every *_full.ppm
K=$HOME/projects/protium-release/testkit; mkdir -p $2; i=0
for f in $(ls $(cd $1 && pwd)/*_full.ppm | sort); do b=$(printf %03d $i); ln -sf $f $2/$b.gt.ppm
  NEAREST=1 JS=-1 $K/sr/mfxpairs $f $2/$b.mfx.ppm ${SCALE:-0.588} $3; i=$((i+1)); done
