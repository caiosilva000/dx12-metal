#!/bin/bash
# Apply, build, sign, and install Tessera's Wine 11.0 (Protium 0.7.0) patch stack:
#   - Recall mouselook (patches/wine-winemac-mouselook-protium-0.6.1.patch)
#   - Tessera winebus relations fix (patches/wine-winebus-pad-relations-protium-0.6.1.patch)
#   - MacGameFix DualSense USB + Bluetooth haptics/triggers/XInput/DS4 + Tessera quiet/rumble (patches/dualsense/)
#   - MacGameFix + MetalSharp-Wine ARM64 engine fixes (patches/wine-engine/)
#
# Usage:
#   tools/build_wine_patches.sh [options]
#
# Options:
#   --wine-src <dir>      Protium Wine git checkout (default: ~/projects/wine-protium-061)
#   --build-root <dir>    Protium Wine build root (default: ~/projects/proton-macos-build-061)
#   --runtime <dir>       Target Tessera runtime (default: ~/projects/protium-release/runtime-d3d12mtl)
#   --toolchain <dir>     llvm-mingw dir (default: ~/projects/proton-macos-toolchain/llvm-mingw-20261020-ucrt-macos-universal)
#   --dualsense-only      Apply & build only mouselook + DualSense USB/BT patches
#   --engine-only         Apply & build only wine-engine patches
#   --apply-only          Only apply patches to --wine-src (no build or install)
#   --no-install          Build modules, skip copying into --runtime
#   --check               Dry-run git apply --check on --wine-src without modifying it
#   -j <N>                Parallel make jobs (default: 10)
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
WINE_SRC=${WINE_SRC:-$HOME/projects/wine-protium-061}
BUILD_ROOT=${BUILD_ROOT:-$HOME/projects/proton-macos-build-061}
RUNTIME=${RUNTIME:-$HOME/projects/protium-release/runtime-d3d12mtl}
TOOLCHAIN=${TOOLCHAIN:-$HOME/projects/proton-macos-toolchain/llvm-mingw-20261020-ucrt-macos-universal}
JOBS=${JOBS:-10}

DO_DUALSENSE=1
DO_ENGINE=1
APPLY_ONLY=0
DO_INSTALL=1
CHECK_ONLY=0

while [ $# -gt 0 ]; do
    case $1 in
        --wine-src) WINE_SRC=$2; shift ;;
        --build-root) BUILD_ROOT=$2; shift ;;
        --runtime) RUNTIME=$2; shift ;;
        --toolchain) TOOLCHAIN=$2; shift ;;
        --dualsense-only) DO_ENGINE=0 ;;
        --engine-only) DO_DUALSENSE=0 ;;
        --apply-only) APPLY_ONLY=1 ;;
        --no-install) DO_INSTALL=0 ;;
        --check) CHECK_ONLY=1 ;;
        -j) JOBS=$2; shift ;;
        -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[ -d "$WINE_SRC" ] || die "Wine source tree not found: $WINE_SRC"

PATCHES=()
if [ "$DO_DUALSENSE" = 1 ]; then
    PATCHES+=("$REPO/patches/wine-winemac-mouselook-protium-0.6.1.patch")
    PATCHES+=("$REPO/patches/wine-winebus-pad-relations-protium-0.6.1.patch")
    for p in "$REPO"/patches/dualsense/*.patch; do
        [ -f "$p" ] && PATCHES+=("$p")
    done
fi
if [ "$DO_ENGINE" = 1 ]; then
    for p in "$REPO"/patches/wine-engine/*.patch; do
        [ -f "$p" ] || continue
        # 0018 builds on DualSense bus_iohid.c; skip if --engine-only
        if [ "$DO_DUALSENSE" = 0 ] && [[ "$(basename "$p")" == 0018-* ]]; then
            continue
        fi
        PATCHES+=("$p")
    done
fi

if [ "$CHECK_ONLY" = 1 ]; then
    say "Dry-run checking ${#PATCHES[@]} patches in a temporary worktree of $WINE_SRC"
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    git -C "$WINE_SRC" worktree add --detach -q "$tmp/wine" HEAD
    trap 'git -C "$WINE_SRC" worktree remove --force "$tmp/wine" 2>/dev/null || true; rm -rf "$tmp"' EXIT
    for p in "${PATCHES[@]}"; do
        git -C "$tmp/wine" apply "$p" || die "Failed on $(basename "$p")"
        printf '  OK  %s\n' "$(basename "$p")"
    done
    say "All ${#PATCHES[@]} patches apply cleanly!"
    exit 0
fi

say "Applying ${#PATCHES[@]} patches to $WINE_SRC"
for p in "${PATCHES[@]}"; do
    if git -C "$WINE_SRC" apply --reverse --check "$p" >/dev/null 2>&1; then
        printf '  SKIP (already applied)  %s\n' "$(basename "$p")"
    else
        git -C "$WINE_SRC" apply "$p" || die "Failed applying $(basename "$p")"
        printf '  APPLIED                 %s\n' "$(basename "$p")"
    fi
done

[ "$APPLY_ONLY" = 1 ] && { say "Done (--apply-only)."; exit 0; }

BUILD_SRC="$BUILD_ROOT/wine-src"
BUILD_DIR="$BUILD_ROOT/wine-aarch64"
[ -d "$BUILD_DIR" ] || die "Wine build dir not found: $BUILD_DIR (run Protium's macos/build-wine.sh once first)"

say "Syncing modified files into $BUILD_SRC"
mkdir -p "$BUILD_SRC"
while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    [ -f "$WINE_SRC/$rel" ] || continue
    mkdir -p "$BUILD_SRC/$(dirname "$rel")"
    cp -f "$WINE_SRC/$rel" "$BUILD_SRC/$rel"
done < <(git -C "$WINE_SRC" status --porcelain -uall | awk '{print $NF}')

# Build targets
UNIX_TARGETS=()
PE_TARGETS=()
BIN_TARGETS=()
if [ "$DO_DUALSENSE" = 1 ]; then
    UNIX_TARGETS+=(
        dlls/winemac.drv/winemac.so
        dlls/winebus.sys/winebus.so
        dlls/winecoreaudio.drv/winecoreaudio.so
    )
    PE_TARGETS+=(
        dlls/winebus.sys/aarch64-windows/winebus.sys
        dlls/mmdevapi/aarch64-windows/mmdevapi.dll
        dlls/hidclass.sys/aarch64-windows/hidclass.sys
        dlls/xinput1_1/aarch64-windows/xinput1_1.dll
        dlls/xinput1_2/aarch64-windows/xinput1_2.dll
        dlls/xinput1_3/aarch64-windows/xinput1_3.dll
        dlls/xinput1_4/aarch64-windows/xinput1_4.dll
        dlls/xinput9_1_0/aarch64-windows/xinput9_1_0.dll
        dlls/xinputuap/aarch64-windows/xinputuap.dll
        dlls/setupapi/aarch64-windows/setupapi.dll
        dlls/xaudio2_9/aarch64-windows/xaudio2_9.dll
    )
fi
if [ "$DO_ENGINE" = 1 ]; then
    UNIX_TARGETS+=(
        dlls/ntdll/ntdll.so
        dlls/winemac.drv/winemac.so
    )
    BIN_TARGETS+=(
        server/wineserver
    )
    PE_TARGETS+=(
        dlls/kernelbase/aarch64-windows/kernelbase.dll
        dlls/kernel32/aarch64-windows/kernel32.dll
        dlls/dwrite/aarch64-windows/dwrite.dll
        dlls/directmanipulation/aarch64-windows/directmanipulation.dll
    )
fi

# Deduplicate target list
ALL_TARGETS=($(printf '%s\n' "${UNIX_TARGETS[@]}" "${PE_TARGETS[@]}" ${BIN_TARGETS[@]+"${BIN_TARGETS[@]}"} | awk '!seen[$0]++'))

export PATH="$TOOLCHAIN/bin:/opt/homebrew/opt/bison/bin:/opt/homebrew/opt/flex/bin:/opt/homebrew/bin:$PATH"
say "Building ${#ALL_TARGETS[@]} Wine modules in $BUILD_DIR (-j$JOBS)"
make -C "$BUILD_DIR" -j"$JOBS" "${ALL_TARGETS[@]}"

[ "$DO_INSTALL" = 1 ] || { say "Done (--no-install)."; exit 0; }

LIB="$RUNTIME/lib/wine"
[ -d "$LIB/aarch64-unix" ] || die "Runtime lib dir not found: $LIB/aarch64-unix"

install_mod() {
    local src="$BUILD_DIR/$1"
    local dst="$2"
    [ -f "$src" ] || die "Built module missing: $src"
    [ -f "$dst.protium" ] || [ ! -f "$dst" ] || cp -p "$dst" "$dst.protium"
    rm -f "$dst"
    cp "$src" "$dst"
    if [[ "$dst" == *.so ]] || [[ "$dst" == */bin/* ]]; then
        codesign -f -s - "$dst" >/dev/null 2>&1
    fi
    printf '  INSTALLED  %s\n' "${dst#$RUNTIME/}"
}

say "Installing built modules into $RUNTIME"
for t in "${UNIX_TARGETS[@]}"; do
    base=$(basename "$t")
    install_mod "$t" "$LIB/aarch64-unix/$base"
done
for t in "${PE_TARGETS[@]}"; do
    base=$(basename "$t")
    install_mod "$t" "$LIB/aarch64-windows/$base"
done
for t in ${BIN_TARGETS[@]+"${BIN_TARGETS[@]}"}; do
    base=$(basename "$t")
    install_mod "$t" "$RUNTIME/bin/$base"
done

# Refresh runtime-stock if sibling exists (keep stock d3d12/dxgi, share patched Wine modules)
STOCK="$(dirname "$RUNTIME")/runtime-stock"
if [ -d "$STOCK/lib/wine/aarch64-unix" ]; then
    say "Updating sibling $STOCK with patched Wine modules"
    for t in "${UNIX_TARGETS[@]}"; do
        base=$(basename "$t")
        install_mod "$t" "$STOCK/lib/wine/aarch64-unix/$base"
    done
    for t in "${PE_TARGETS[@]}"; do
        base=$(basename "$t")
        install_mod "$t" "$STOCK/lib/wine/aarch64-windows/$base"
    done
    for t in ${BIN_TARGETS[@]+"${BIN_TARGETS[@]}"}; do
        base=$(basename "$t")
        [ -d "$STOCK/bin" ] && install_mod "$t" "$STOCK/bin/$base"
    done
fi

say "All Wine patches built and installed cleanly."
