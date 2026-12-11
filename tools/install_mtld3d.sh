#!/bin/bash
# Download, verify (SHA-256), and install mtld3d (Direct3D 9 & Direct3D 8 straight on Metal,
# Zlib license, https://github.com/athei/mtld3d) into Protium/Tessera runtimes without
# overwriting Wine's builtin wined3d d3d9.dll/d3d8.dll (so -dxm-dx9-vulkan / -dxm-fg can
# still switch dynamically per launch to WineD3D -> Vulkan -> VK_LAYER_TESSERA_metal4).
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
R=${D3D12METAL_ROOT:-$HOME/projects/protium-release}
MTLD3D_VERSION="v0.18.0"
MTLD3D_URL="https://github.com/athei/mtld3d/releases/download/${MTLD3D_VERSION}/mtld3d.tar.xz"
MTLD3D_SHA256="6e1cfe1dba44e35d14d74a8179ac1b81f92553cce7c10d55d1c02d92b04cf828"
MTLD3D_M4_DYLIB="$REPO_ROOT/third_party/mtld3d/unix/target/aarch64-apple-darwin/production/libmtld3d_unix.dylib"

CACHE_DIR="$R/cache"
TARBALL="$CACHE_DIR/mtld3d-${MTLD3D_VERSION}.tar.xz"
STAGE_DIR="$R/mtld3d"

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

mkdir -p "$CACHE_DIR"

if [ -f /tmp/mtld3d.tar.xz ] && [ ! -f "$TARBALL" ]; then
    cp /tmp/mtld3d.tar.xz "$TARBALL"
fi

need_dl=1
if [ -f "$TARBALL" ]; then
    got=$(shasum -a 256 "$TARBALL" | awk '{print $1}')
    if [ "$got" = "$MTLD3D_SHA256" ]; then
        need_dl=0
        say "Using verified cached mtld3d ${MTLD3D_VERSION} ($TARBALL)"
    else
        rm -f "$TARBALL"
    fi
fi

if [ "$need_dl" = 1 ]; then
    say "Downloading mtld3d ${MTLD3D_VERSION} from GitHub"
    curl -fsSL --retry 3 -o "$TARBALL.part" "$MTLD3D_URL"
    got=$(shasum -a 256 "$TARBALL.part" | awk '{print $1}')
    [ "$got" = "$MTLD3D_SHA256" ] || { rm -f "$TARBALL.part"; die "SHA-256 mismatch for mtld3d: got $got, expected $MTLD3D_SHA256"; }
    mv -f "$TARBALL.part" "$TARBALL"
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
tar -xf "$TARBALL" -C "$tmp"

# 1. Keep reference docs, sample mtld3d.conf, and Zlib license in $STAGE_DIR
say "Staging mtld3d ${MTLD3D_VERSION} config and license in $STAGE_DIR"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR"
cp -R "$tmp/LICENSE" "$tmp/INSTALL.md" "$tmp/mtld3d.conf" "$tmp/prefix-markers" "$STAGE_DIR/"
echo "$MTLD3D_VERSION" > "$STAGE_DIR/VERSION"

# 2. Upgrade builtin mtld3d (mtld3d.so + ARM64X/i386 d3d9.dll & mtld3d.dll + i386 d3d8.dll)
#    across both Wine runtimes, preserving .protium backups and keeping system32/d3d9.dll free
#    for game-folder ENB/ReShade/Vietnamese proxy-DLL mods to chain into builtin mtld3d.
install_one_file() {
    local src="$1" dst="$2"
    [ -f "$dst.protium" ] || [ ! -f "$dst" ] || cp -p "$dst" "$dst.protium"
    rm -f "$dst"
    cp "$src" "$dst"
}

if [ "${1:-}" = "--build-metal4" ] || { [ ! -f "$MTLD3D_M4_DYLIB" ] && [ -f "$REPO_ROOT/third_party/mtld3d/unix/Cargo.toml" ]; }; then
    export PATH="/opt/homebrew/opt/rustup/bin:/opt/homebrew/bin:$HOME/.cargo/bin:$PATH"
    if command -v cargo >/dev/null 2>&1; then
        say "Building mtld3d ${MTLD3D_VERSION} native Metal 4 Unix backend (mtld3d.so)"
        (cd "$REPO_ROOT/third_party/mtld3d/unix" && \
            cargo rustc --profile production --target aarch64-apple-darwin -p mtld3d-unix --crate-type cdylib \
                -- -C link-arg=-Wl,-install_name,@rpath/mtld3d.so)
    fi
fi

MTLD3D_SO_SRC="$tmp/wine/aarch64-unix/mtld3d.so"
MTLD3D_FLAVOR="Metal 3 stock"
if [ -f "$MTLD3D_M4_DYLIB" ]; then
    MTLD3D_SO_SRC="$MTLD3D_M4_DYLIB"
    MTLD3D_FLAVOR="Native Metal 4"
fi

installed_any=0
for RT in "$R/runtime-stock" "$R/runtime-d3d12mtl"; do
    LIB="$RT/lib/wine"
    [ -d "$LIB/aarch64-unix" ] || continue
    install_one_file "$MTLD3D_SO_SRC" "$LIB/aarch64-unix/mtld3d.so"
    codesign -f -s - "$LIB/aarch64-unix/mtld3d.so" >/dev/null 2>&1
    if [ -d "$LIB/aarch64-windows" ]; then
        install_one_file "$tmp/wine/aarch64-windows/mtld3d.dll" "$LIB/aarch64-windows/mtld3d.dll"
        install_one_file "$tmp/wine/aarch64-windows/d3d9.dll"   "$LIB/aarch64-windows/d3d9.dll"
    fi
    if [ -d "$LIB/i386-windows" ]; then
        install_one_file "$tmp/wine/i386-windows/mtld3d.dll" "$LIB/i386-windows/mtld3d.dll"
        install_one_file "$tmp/wine/i386-windows/d3d9.dll"   "$LIB/i386-windows/d3d9.dll"
        install_one_file "$tmp/wine/i386-windows/d3d8.dll"   "$LIB/i386-windows/d3d8.dll"
    fi
    say "Upgraded builtin mtld3d ${MTLD3D_VERSION} (${MTLD3D_FLAVOR}; D3D9 ARM64X+i386, D3D8 i386) in $RT"
    installed_any=1
done

[ "$installed_any" = 1 ] || die "No target Wine runtime found under $R"
say "mtld3d ${MTLD3D_VERSION} installation complete."
