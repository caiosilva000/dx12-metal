#!/bin/bash
# Packs the runtime tools/install.sh needs on a Mac without Protium: runtime-d3d12mtl (Wine with our D3D12, D3D11/D3D10,
# patched winemac/winebus; the stock DLLs kept as *.protium make runtime-stock) and python, from the root (default ~/projects/protium-release).
#   tools/package.sh [out.tar.xz]     then on another Mac: tools/install.sh --runtime out.tar.xz
# Its Wine, FEX, Python... come from Protium 0.7.0's runtime: ship their licences (in the runtime's share/)
# and SOURCE.txt with it.
set -euo pipefail
R=${D3D12METAL_ROOT:-$HOME/projects/protium-release}
out=${1:-$PWD/tessera-runtime-$(date +%Y%m%d).tar.xz}
[ -x "$R/runtime-d3d12mtl/bin/wine" ] || { echo "no runtime in $R/runtime-d3d12mtl (make -f x64.mk install)"; exit 1; }
py=python; [ -x "$R/python/bin/python3" ] || py=""
lic=""; [ -d "$R/Protium.app/Contents/SharedSupport/licenses" ] && lic=licenses
[ -n "$lic" ] && { rm -rf "${R:?}/licenses"; cp -R "$R/Protium.app/Contents/SharedSupport/licenses" "$R/licenses"; }
XZ_OPT=${XZ_OPT:--T0} tar -C "$R" -cJf "$out" --exclude '.DS_Store' runtime-d3d12mtl $py $lic
echo "$out ($(du -h "$out" | cut -f1))"
