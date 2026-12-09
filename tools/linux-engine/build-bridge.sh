#!/bin/bash
# Builds Tessera for the Linux engine (see src/linux_engine/host.mm):
#   $OUT/x86_64-windows/d3d12.dll, dxgi.dll   our PE front end, x86-64, against the engine Wine's winecrt0
#   $OUT/x86_64-unix/d3d12.so                 the guest side: every unix call goes through one FEX thunk
#   $OUT/host/libtessera_bridge.dylib         the host plugin (FEXDARWIN_THUNKS): the Metal backend
# Needs build-wine.sh's Wine objects (winecrt0, ntdll import library) and zig.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
LE=${LE:-$HOME/projects/linux-engine}
OUT=${OUT:-$LE/build/tessera}
WOBJ=$LE/build/wine-obj
MINGW=$(ls -d "$LE"/toolchain/llvm-mingw-*-macos-universal | tail -1)
ZIG=${ZIG:-$(command -v zig)}
DXH=$ROOT/third_party/DirectX-Headers
mkdir -p "$OUT/gen" "$OUT/x86_64-unix" "$OUT/x86_64-windows" "$OUT/host"

# The thunk's bytes: 0F 3F + SHA-256 of its name (host.mm registers the same hash).
thunk() { echo "0x0f,0x3f$(printf '%s' "$1" | shasum -a 256 | cut -c1-64 | sed -E 's/(..)/,0x\1/g')"; }
{ printf '#define TESSERA_CALL_THUNK_BYTES "%s"\n' "$(thunk tessera_d3d12_call_v1)"
  printf '#define TESSERA_PRESENT_THUNK_BYTES "%s"\n' "$(thunk tessera_present_v1)"
  printf '#define TESSERA_RECLAIM_THUNK_BYTES "%s"\n' "$(thunk tessera_reclaim_v1)"; } > "$OUT/gen/tessera_thunk_bytes.h"

# Guest: d3d12.so, x86-64 Linux (glibc 2.36), each PT_LOAD on its own 16 KiB host page.
"$ZIG" cc -target x86_64-linux-gnu.2.36 -O2 -fPIC -shared -fvisibility=hidden -Wl,-z,max-page-size=16384 \
  -I"$OUT/gen" -I"$ROOT/include" -I"$LE/wine-src/dlls/wineobelisk.drv" "$ROOT/src/linux_engine/guest.c" \
  -o "$OUT/x86_64-unix/d3d12.so"

# Host: the plugin, the backend built in (as wine.mk's d3d12.so, without its Wine unixlib table).
BACKEND="backend.mm metalfx.mm raytracing.mm resources.mm shader.mm present.mm framegen.mm anr_runtime.mm dxm_fg_next.mm nanite.mm peek.mm hud.mm pacing.mm dxil_patch.cpp"
srcs=(); for s in $BACKEND; do srcs+=("$ROOT/src/backend/$s"); done
clang++ -std=c++20 -O2 -g -fobjc-arc -Wall -Wno-unused-parameter -fvisibility=hidden -mmacosx-version-min=27.0 \
  -I"$ROOT/include" -I/usr/local/include -dynamiclib -install_name @rpath/libtessera_bridge.dylib \
  "${srcs[@]}" "$ROOT/src/linux_engine/host.mm" -o "$OUT/host/libtessera_bridge.dylib" \
  -framework Metal -framework MetalFX -framework Foundation -framework QuartzCore -framework CoreGraphics -framework IOKit
codesign -f -s - "$OUT/host/libtessera_bridge.dylib" 2>/dev/null
# DXC's DXBC converter (SM 5 shaders) and compiler (DXIL rewrites), found beside the plugin as beside d3d12.so
for lib in libdxilconv.dylib libdxcompiler.dylib; do
  [ -f "$ROOT/build/dxc/lib/$lib" ] && cp "$ROOT/build/dxc/lib/$lib" "$OUT/host/"
done

[ -n "${BRIDGE_ONLY:-}" ] && { echo "built: $OUT (bridge only)"; exit 0; }
# PE: x86-64 d3d12.dll and dxgi.dll for the engine's Wine.
PEF=(-std=c++20 -O2 -g -Wall -Wno-unused-parameter -Wno-missing-field-initializers -I"$ROOT/include"
     -I"$ROOT/src/frontend" -I"$DXH/include" -I"$DXH/include/directx" -DWIN32_LEAN_AND_MEAN)
FRONTEND="device objects cmdlist pipeline descriptors device_ext features indirect swapchain"
fsrc=(); for s in $FRONTEND; do fsrc+=("$ROOT/src/frontend/$s.cpp"); done
"$MINGW/bin/x86_64-w64-mingw32-clang++" "${PEF[@]}" -shared -static -o "$OUT/x86_64-windows/d3d12.dll" \
  "${fsrc[@]}" "$ROOT/src/wine/pe_main.cpp" "$ROOT/src/wine/d3d12.def" \
  -L"$WOBJ/dlls/winecrt0/x86_64-windows" -L"$WOBJ/dlls/ntdll/x86_64-windows" -lwinecrt0 -lntdll
"$WOBJ/../wine-tools/tools/winebuild/winebuild" --builtin "$OUT/x86_64-windows/d3d12.dll"
"$MINGW/bin/x86_64-w64-mingw32-clang++" "${PEF[@]}" -shared -static -o "$OUT/x86_64-windows/d3d12core.dll" \
  "$ROOT/src/wine/d3d12core.cpp" "$ROOT/src/wine/d3d12core.def"
"$WOBJ/../wine-tools/tools/winebuild/winebuild" --builtin "$OUT/x86_64-windows/d3d12core.dll"
"$MINGW/bin/x86_64-w64-mingw32-clang++" "${PEF[@]}" -shared -static -o "$OUT/x86_64-windows/dxgi.dll" \
  "$ROOT/src/dxgi/dxgi.cpp" "$ROOT/src/dxgi/dxgi.def"
"$WOBJ/../wine-tools/tools/winebuild/winebuild" --builtin "$OUT/x86_64-windows/dxgi.dll"
echo "built: $OUT"
