#!/bin/bash
# Fetch the pinned third-party sources this project builds against (see docs/NOTES.md).
set -euo pipefail
cd "$(dirname "$0")/.."
fetch() { # dir url commit [extra clone args]
  local dir=$1 url=$2 commit=$3; shift 3
  if [ ! -d "$dir/.git" ]; then git clone -q --filter=blob:none "$@" "$url" "$dir"; fi
  git -C "$dir" fetch -q --depth 1 origin "$commit" 2>/dev/null || true
  git -C "$dir" -c advice.detachedHead=false checkout -q "$commit"
  echo "$dir @ $commit"
}
fetch third_party/DirectX-Headers https://github.com/microsoft/DirectX-Headers 61c7718954ec73dbdd43c723240fe1a0452a3724
fetch third_party/dxc-src https://github.com/microsoft/DirectXShaderCompiler 01b62ad47db7dee3dd33f90e7339cf9e860b3f93
git -C third_party/dxc-src submodule update -q --init --depth 1
echo "DXC: cmake -S third_party/dxc-src -B build/dxc -G Ninja -C third_party/dxc-src/cmake/caches/PredefinedParams.cmake -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DENABLE_SPIRV_CODEGEN=OFF -DHLSL_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_TESTS=OFF -DCLANG_INCLUDE_TESTS=OFF && ninja -C build/dxc dxc"
