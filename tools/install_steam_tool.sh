#!/bin/bash
# Installs the "d3d12-metal" Steam Play tool into Steam's compatibilitytools.d (your user folder,
# no admin rights). Restart Steam afterwards, then pick it in a game's Properties → Compatibility.
set -euo pipefail
src=$(cd "$(dirname "$0")/steam-tool" && pwd)
dst="$HOME/Library/Application Support/Steam/compatibilitytools.d/d3d12-metal"
mkdir -p "$dst"
cp "$src/compatibilitytool.vdf" "$src/toolmanifest.vdf" "$src/run" "$dst/"
chmod +x "$dst/run"
echo "D3D12METAL_ROOT=\"$HOME/projects/protium-release\"" > "$dst/d3d12-metal.conf"
echo "installed: $dst"
