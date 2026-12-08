# d3d11-d3d10 (Direct3D 11 / 10 -> Metal 4)

Metal 4 unix library (`winemetal.so`) for Direct3D 11 and Direct3D 10 games running under Wine/Protium, derived from [3Shain/dxmt](https://github.com/3Shain/dxmt) (`winemetal`, LGPL-2.1+).

## Architecture

All of DXMT's Metal calls pass through 146 `__wine_unix_call` thunks in `unix/winemetal_unix.c`. `d3d11-d3d10` keeps the exact same thunk ABI as Protium's `winemetal.so`, making it a drop-in replacement for both D3D11 and D3D10:

- `unix/winemetal_metal4.{h,m}` (Objective-C MRC): native Metal 4 backend (`MTL4CommandQueue`, pooled `MTL4CommandAllocator`s, `MTL4Compiler`, `MTL4ArgumentTable`s with bump buffer for `setBytes`, stage-scoped hazard barriers, global + transient `MTLResidencySet`s, `MTL4CounterHeap`, `MTL4PipelineDataSetSerializer` / `MTL4Archive`, `MTL4FX` scalers).
- `unix/winemetal_unix.c`: original Metal 3 path preserved and selected whenever `DXMT_METAL4=0` (or on hardware/OS without Metal 4 support); Metal 4 is enabled by default (`DXMT_METAL4=1`).
- `airconv_dlopen.c`: dynamically loads `winemetal.so.protium` next to `winemetal.so` (or the path in `DXMT_AIRCONV_PATH`) and forwards the 12 `SM50*` shader-conversion symbols (`airconv`) so no separate LLVM 15 build is needed.

## Build & Test

```bash
make -f d3d11.mk          # native build/d3d11-d3d10/libd3d11_m4.dylib + m4_d3d11 test
make -f d3d11.mk test     # run tests/m4_d3d11.c with DXMT_METAL4=1 and DXMT_METAL4=0 (MTL_DEBUG_LAYER=1)
make -f d3d11.mk wine     # build/d3d11-d3d10/winemetal.so (ad-hoc signed drop-in for Wine/Protium)
make -f d3d11.mk clean
```

`Makefile` builds and tests `d3d11-d3d10` as part of `make` / `make test`. `make -f x64.mk install` builds `build/d3d11-d3d10/winemetal.so`, backs up Protium's stock library once as `winemetal.so.protium`, and installs our `winemetal.so` into both `runtime-d3d12mtl` and `runtime-stock`.

## Runtime Controls

- `DXMT_METAL4=1` (default): use the Metal 4 backend on macOS 26+ Metal 4 GPUs.
- `DXMT_METAL4=0` (or Steam flag `-dxm-d3d11-metal3`): fall back to the original Metal 3 path inside `winemetal.so`.
- `DXMT_AIRCONV_PATH=/path/to/winemetal.so.protium`: override where `airconv_dlopen.c` resolves the `SM50*` shader-conversion symbols.

## License & Attribution

Derived from [3Shain/dxmt](https://github.com/3Shain/dxmt) (commit `0060b56`), licensed under **LGPL-2.1+**.
