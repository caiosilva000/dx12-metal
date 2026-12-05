#!/bin/bash
# Builds a Tessera runtime on MetalSharp's Wine (github.com/metalsharp/MetalSharp-Wine, release v12.0:
# Wine 11.22 + FEX for macOS arm64, AGPL-3.0, by the MetalSharp project) instead of Protium's:
#   1. downloads and checks their release tarball, unpacks it to <out>;
#   2. `make -f x64.mk install`: our D3D12/DXGI/FFX/XeSS/AGS into lib/wine (their own kept as *.protium,
#      so install.sh's runtime-stock works as with Protium's runtime);
#   3. winemac.so rebuilt from their source with patches/wine-winemac-macdrv-functions-metalsharp-12.0.patch
#      (exports macdrv_functions in CrossOver's layout, which present.mm uses; theirs is kept as .metalsharp);
#   4. Proton's steam.exe (from Protium's runtime: MetalSharp ships none). Steam's client: their ntdll forwards the
#      exports of Valve's steamclient64.dll to lsteamclient as Proton's does (their WineForge Steam bridge) when
#      WINEFORGE_STEAM_BRIDGE=1, which the Steam tool sets when it sees <out>/.metalsharp; SteamStub-wrapped games
#      (Expedition 33's launcher: "Application load error 3") need Valve's own DLL image, so no steamclient64 links.
# Games then need GRAPHICS_BACKEND=wine (the Steam tool sets it): else their ntdll loads Mullion's D3D12.
# 64-bit games only: i386 programs need the signed MetalSharp.app (Apple's cross-architecture entitlement).
# Usage: tools/make_runtime_metalsharp.sh [out]   (default ~/projects/protium-release/runtime-metalsharp)
# Needs for step 3: Homebrew bison, flex, gettext and llvm-mingw (as for building Wine).
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
R=$HOME/projects/protium-release
out=${1:-$R/runtime-metalsharp}
cache=${METALSHARP_CACHE:-$HOME/projects/ext}
# pinned release (tools/update_upstream.sh moves these two lines)
tag=v12.0
sha=2ba855516a667b3ef467b7761a1b9579b8bb3ef871db04dbf21dd0399586fae4
name=metalsharp-wine-${tag#v}-arm64
url=https://github.com/metalsharp/MetalSharp-Wine/releases/download/$tag/$name.tar.xz
protium_rt=${PROTIUM_RUNTIME:-$R/Protium.app/Contents/SharedSupport/runtime}
[ -f "$protium_rt/lib/wine/aarch64-windows/steam.exe" ] || { echo "no Proton steam.exe in $protium_rt (PROTIUM_RUNTIME=...)"; exit 1; }
[ -e "$out" ] && { echo "$out exists: remove it first"; exit 1; }

# 1. release
dl=$cache/metalsharp-dl; mkdir -p "$dl"
tar=$dl/$(basename "$url")
[ -f "$tar" ] || curl -fL -o "$tar" "$url"
echo "$sha  $tar" | shasum -a 256 -c -
rm -rf "${dl:?}/x"; mkdir -p "$dl/x"; tar -xf "$tar" -C "$dl/x"
mv "$dl/x/$name" "$out"
touch "$out/.metalsharp"

# 2. our DLLs
make -C "$repo" -f x64.mk install RUNTIME="$out"

# 3. winemac.so with macdrv_functions
src=$cache/msw-wine; bld=$cache/msw-wine-build
# their Wine source for this release: "Wine for Linux <commit>" in lib/linuxhost/VERSION (the same tree builds the Mac Wine)
src_commit=$(sed -n 's/^Wine for Linux \([0-9a-f]*\).*/\1/p' "$out/lib/linuxhost/VERSION")
src_commit=$(gh api "repos/metalsharp/MetalSharp-Wine/commits/$src_commit" --jq .sha)
if [ "$(git -C "$src" rev-parse HEAD 2>/dev/null)" != "$src_commit" ]; then
    rm -rf "${src:?}" "${bld:?}"
    git init -q "$src"
    git -C "$src" fetch -q --depth 1 https://github.com/metalsharp/MetalSharp-Wine "$src_commit"
    git -C "$src" checkout -q FETCH_HEAD
fi
git -C "$src" apply --check "$repo/patches/wine-winemac-macdrv-functions-metalsharp-12.0.patch" 2>/dev/null &&
    git -C "$src" apply "$repo/patches/wine-winemac-macdrv-functions-metalsharp-12.0.patch"
export PATH=/opt/homebrew/opt/bison/bin:/opt/homebrew/opt/flex/bin:/opt/homebrew/opt/gettext/bin:$PATH
PATH=${TOOLCHAIN:-$HOME/projects/proton-macos-toolchain/llvm-mingw-20261020-ucrt-macos-universal}/bin:$PATH
mkdir -p "$bld"
[ -f "$bld/Makefile" ] || (cd "$bld" && "$src/configure" --enable-archs=aarch64 --with-mingw=llvm-mingw --without-x \
    --without-wayland --without-freetype --without-gnutls --without-gstreamer --without-ffmpeg --without-cups \
    --without-sdl --disable-tests >/dev/null)
make -C "$bld" -j8 dlls/winemac.drv/winemac.so >/dev/null
u=$out/lib/wine/aarch64-unix
cp "$u/winemac.so" "$u/winemac.so.metalsharp"
cp "$bld/dlls/winemac.drv/winemac.so" "$u/winemac.so"
codesign -f -s - "$u/winemac.so"
nm -gU "$u/winemac.so" | grep -q _macdrv_functions || { echo "winemac.so lacks macdrv_functions"; exit 1; }

# 4. Steam
for a in aarch64-windows i386-windows; do
    [ -f "$protium_rt/lib/wine/$a/steam.exe" ] && cp "$protium_rt/lib/wine/$a/steam.exe" "$out/lib/wine/$a/"
done
echo "done: $out (point runtime-d3d12mtl at it to use it)"
