#!/bin/bash
# Installs two Steam Play tools into Steam's compatibilitytools.d (your user folder, no admin
# rights). Restart Steam afterwards, then pick one in a game's Properties -> Compatibility:
#   d3d12-metal      "D3D12 -> Metal 4 (dx12-metal, experimental)"  our Direct3D 12 layer
#   d3d12-metal-dx11 "Metal via Direct3D 11 (DXMT, stable)"         the game runs in D3D11 mode
set -euo pipefail
src=$(cd "$(dirname "$0")/steam-tool" && pwd)
base="$HOME/Library/Application Support/Steam/compatibilitytools.d"
install_one() { # <folder> <display name> <mode>
  local dst="$base/$1"
  mkdir -p "$dst"
  cp "$src/toolmanifest.vdf" "$src/run" "$dst/"
  chmod +x "$dst/run"
  sed -e "s|\"d3d12-metal\"|\"$1\"|" -e "s|\"display_name\" \".*\"|\"display_name\" \"$2\"|" \
    "$src/compatibilitytool.vdf" > "$dst/compatibilitytool.vdf"
  # keep the player's own settings (D3D12METAL_HUD=1 ...) across reinstalls
  keep=$(grep -v '^D3D12METAL_ROOT=\|^D3D12METAL_MODE=' "$dst/d3d12-metal.conf" 2>/dev/null || true)
  printf 'D3D12METAL_ROOT="%s"\nD3D12METAL_MODE=%s\n' "$HOME/projects/protium-release" "$3" > "$dst/d3d12-metal.conf"
  [ -n "$keep" ] && printf '%s\n' "$keep" >> "$dst/d3d12-metal.conf"
  echo "installed: $dst ($3)"
}
install_one d3d12-metal "D3D12 -> Metal 4 (dx12-metal, experimental)" dx12
install_one d3d12-metal-dx11 "Metal via Direct3D 11 (DXMT, stable)" dx11
