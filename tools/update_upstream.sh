#!/bin/bash
# Checks the upstream projects Tessera takes code or binaries from, moves the pins of the ones with a new release,
# rebuilds and tests, and commits + pushes only when every test passes (else the pins go back and it says why).
#   metalsharp  MetalSharp-Wine release (tools/make_runtime_metalsharp.sh: tag + sha): new runtime-metalsharp built
#               and tested with the x64 suite (the old one kept as runtime-metalsharp.prev)
#   protium     Protium release: its Steam Play launcher, vendored in third_party/protium-steamplay
#   headers     microsoft/DirectX-Headers release (tools/fetch_deps.sh)
#   dxc         microsoft/DirectXShaderCompiler release (tools/fetch_deps.sh; rebuilt with patches/dxc-dxilconv-macos.patch)
#   dxmt        reported only: its releases are x86_64 builds, our arm64 runtimes get it from MetalSharp / Protium
# Not automatic: Protium's runtime (our winemac/winebus patches are made against Protium 0.6.1's Wine).
# Usage: tools/update_upstream.sh [--check] [--no-push] [source...]   (default: all sources)
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd); cd "$repo"
R=${D3D12METAL_ROOT:-$HOME/projects/protium-release}
check=0; push=1; want=()
for a in "$@"; do
    case $a in --check) check=1 ;; --no-push) push=0 ;; -*) echo "unknown option $a"; exit 2 ;; *) want+=("$a") ;; esac
done
[ ${#want[@]} -gt 0 ] || want=(metalsharp protium headers dxc dxmt)
say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
latest() { gh api "repos/$1/releases/latest" --jq .tag_name; }
tag_sha() { gh api "repos/$1/commits/$2" --jq .sha; }
ms=tools/make_runtime_metalsharp.sh
pin_of() { sed -n "s/^$1=//p" "$2" | head -1; }
dep_sha() { grep "github.com/$1 " tools/fetch_deps.sh | awk '{print $NF}'; }
[ -z "$(git status --porcelain -- tools/fetch_deps.sh "$ms" third_party/protium-steamplay)" ] ||
    { echo "pinned files have uncommitted changes: commit them first"; exit 1; }

changed=(); notes=(); runtime_new=""
for s in "${want[@]}"; do
    case $s in
    metalsharp)
        cur=$(pin_of tag "$ms"); new=$(latest metalsharp/MetalSharp-Wine)
        say "MetalSharp-Wine: $cur -> $new"; [ "$cur" = "$new" ] && continue; [ "$check" = 1 ] && continue
        sum=$(gh api "repos/metalsharp/MetalSharp-Wine/releases/tags/$new" --jq '.assets[]|select(.name=="SHA256SUMS")|.browser_download_url' |
            xargs curl -fsL | awk -v n="metalsharp-wine-${new#v}-arm64.tar.xz" '$2==n {print $1}')
        [ -n "$sum" ] || { echo "  no arm64 tarball in $new: skipped"; continue; }
        sed -i '' "s/^tag=.*/tag=$new/; s/^sha=.*/sha=$sum/" "$ms"
        runtime_new=$R/runtime-metalsharp-$new
        rm -rf "${runtime_new:?}"
        if "$ms" "$runtime_new"; then changed+=("MetalSharp-Wine $cur -> $new"); notes+=("MetalSharp-Wine $new")
        else git checkout -- "$ms"; rm -rf "${runtime_new:?}"; runtime_new=""; echo "  build failed: pin kept at $cur"; fi
        ;;
    protium)
        v=third_party/protium-steamplay/VERSION; cur=v$(cat "$v"); new=$(latest 0xLeathery/protium)
        say "Protium (launcher): $cur -> $new"; [ "$cur" = "$new" ] && continue; [ "$check" = 1 ] && continue
        tmp=$(mktemp -d); dmg=$tmp/Protium.dmg
        curl -fsL -o "$dmg" "https://github.com/0xLeathery/protium/releases/download/$new/Protium-${new#v}.dmg"
        mnt=$(hdiutil attach -nobrowse -readonly "$dmg" | awk -F'\t' '/\/Volumes\//{print $NF}' | tail -1)
        sp=$(find "$mnt" -maxdepth 4 -path "*Contents/Resources/steamplay" -type d | head -1)
        if [ -n "$sp" ]; then
            rsync -a --delete --exclude README.md --exclude VERSION --exclude 'LICENSE.*' "$sp/" third_party/protium-steamplay/
            echo "${new#v}" > "$v"
            changed+=("Protium launcher $cur -> $new"); notes+=("Protium $new launcher (third_party/protium-steamplay; run tools/install.sh to install it)")
        else echo "  no Contents/Resources/steamplay in the DMG: skipped"; fi
        hdiutil detach -quiet "$mnt" || true; rm -rf "${tmp:?}"
        ;;
    headers|dxc)
        [ "$s" = headers ] && r=microsoft/DirectX-Headers || r=microsoft/DirectXShaderCompiler
        cur=$(dep_sha $r); t=$(latest $r); new=$(tag_sha $r "$t")
        say "$r: ${cur:0:12} -> $t (${new:0:12})"; [ "$cur" = "$new" ] && continue; [ "$check" = 1 ] && continue
        sed -i '' "s|\(github.com/$r \)[0-9a-f]*|\1$new|" tools/fetch_deps.sh
        changed+=("$r $t"); notes+=("$r $t")
        ;;
    dxmt)
        say "DXMT: latest $(latest 3Shain/dxmt) (x86_64 builds only: comes with the MetalSharp / Protium runtime)"
        ;;
    *) echo "unknown source $s"; exit 2 ;;
    esac
done
[ "$check" = 1 ] && exit 0
[ ${#changed[@]} -gt 0 ] || { say "everything is current"; exit 0; }

say "fetch, build and test"
dxc_changed=0; printf '%s\n' "${changed[@]}" | grep -q DirectXShaderCompiler && dxc_changed=1
deps() {   # checks out the pinned sources; DXC with our dxilconv port on top, rebuilt
    if [ "$dxc_changed" = 1 ]; then git -C third_party/dxc-src checkout -q -- .; git -C third_party/dxc-src clean -fdq; fi
    tools/fetch_deps.sh >/dev/null
    if [ "$dxc_changed" = 1 ]; then
        git -C third_party/dxc-src apply "$repo/patches/dxc-dxilconv-macos.patch"
        ninja -C build/dxc dxc dxilconv dxcompiler >/dev/null
    fi
}
rollback() {
    echo "build or tests failed: pins put back, nothing committed"
    git checkout -- tools/fetch_deps.sh "$ms" third_party/protium-steamplay; git clean -fdq third_party/protium-steamplay
    [ -n "$runtime_new" ] && rm -rf "${runtime_new:?}"
    deps || echo "could not rebuild the old DXC: run tools/fetch_deps.sh and rebuild build/dxc"
    exit 1
}
deps || rollback
make -j8 >/dev/null && make test || rollback
make -f x64.mk test || rollback
if [ -n "$runtime_new" ]; then
    make -f x64.mk test RUNTIME="$runtime_new" || rollback
    [ -d "$R/runtime-metalsharp" ] && { rm -rf "${R:?}/runtime-metalsharp.prev"; mv "$R/runtime-metalsharp" "$R/runtime-metalsharp.prev"; }
    mv "$runtime_new" "$R/runtime-metalsharp"
fi

msg="Upstream update: $(IFS=,; echo "${changed[*]}" | sed 's/,/, /g')"
printf '\n### %s (%s)\n%s\n' "Upstream update" "$(date +%F)" "$(printf -- '- %s\n' "${notes[@]}")" >> docs/NOTES.md
git add tools/fetch_deps.sh "$ms" third_party/protium-steamplay docs/NOTES.md
git commit -q -m "$msg (tools/update_upstream.sh; all tests pass)

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
say "$msg"
[ "$push" = 1 ] && git push -q && say "pushed"
