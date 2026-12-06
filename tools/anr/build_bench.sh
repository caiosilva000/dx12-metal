#!/bin/sh
# Builds build/anr_bench (the runtime alone, tests/bench/anr_bench.mm); run `make` first for build/obj/anr_runtime.o
cd "$(dirname "$0")/../.." && clang++ -std=c++20 -O2 -fobjc-arc -Isrc tests/bench/anr_bench.mm build/obj/anr_runtime.o \
  -framework Metal -framework Foundation -framework CoreGraphics -o build/anr_bench
