#!/bin/bash
# One-click install of Tessera-macos for Mac Steam, with no Protium.app needed at play time
# ("Install Tessera.command" at the top of the repo runs this). It:
#   1. puts everything a game needs into the root (default ~/projects/protium-release, where existing prefixes
#      and saves already live; a new Mac gets ~/Library/Application Support/Tessera):
#        runtime-d3d12mtl  Wine + our D3D12/DXGI (from --runtime <dir|tar>, else the existing one, else built
#                          from Protium 0.7.0's runtime with `make -f x64.mk install`)
#        runtime-stock     the same Wine with the stock d3d12.dll/dxgi.dll back, for D3D11 / Vulkan / wined3d games
#        steamplay         Protium's Steam Play launcher (third_party/protium-steamplay, GPL-3)
#        python            an arm64 Python for the launcher (from the package or Protium.app; else Apple's)
#   2. installs the Steam compatibility tools (tools/install_steam_tool.sh);
#   3. turns Steam Play on through NotProton's Steam hook (github.com/NotProtonNot/NotProton, GPL-3; downloaded into
#      /Applications when missing, you click its Install button: no CrossOver needed, its CrossOver tool is optional);
#      with --no-notproton, or when its hook is not installed within 10 minutes, Steam's platform switch (@sSteamCmdForcePlatformType linux, as Protium does), installed
#      Windows-only games and the default for others -> tessera-macos (Protium's own "setup" cannot read the
#      split app cache of Steam since 2026, appcache/appinfo/appinfo_XX.vdf);
#   4. blocks Steam client updates (steam.cfg), which would drop the switch and could break the hook;
#   5. stops Protium's own update checks.
# tools/uninstall.sh undoes it.
# Options: --runtime <dir|.tar.*>  --root <dir>  --allow-steam-updates  --no-notproton  --dry-run
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
# TESSERA_STEAM_ROOT (a copy of a Steam folder) and TESSERA_NO_HOOK=1 are for trying the switch path safely
S=${TESSERA_STEAM_ROOT:-$HOME/Library/Application Support/Steam}
R=${D3D12METAL_ROOT:-}; runtime_src=""; allow_updates=0; dry=0; notproton=1
while [ $# -gt 0 ]; do
    case $1 in
        --runtime) runtime_src=$2; shift ;;
        --root) R=$2; shift ;;
        --allow-steam-updates) allow_updates=1 ;;
        --no-notproton) notproton=0 ;;
        --dry-run) dry=1 ;;
        *) echo "unknown option $1"; exit 2 ;;
    esac
    shift
done
if [ -z "$R" ]; then
    R=$HOME/projects/protium-release
    [ -d "$R/compatdata" ] || R="$HOME/Library/Application Support/Tessera"
fi
say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; osascript -e "display alert \"Tessera-macos\" message \"$*\"" >/dev/null 2>&1 || true; exit 1; }
run() { if [ "$dry" = 1 ]; then echo "would run: $*"; else "$@"; fi; }
[ -d /Applications/Steam.app ] || die "Install Steam for Mac first (store.steampowered.com), sign in once, then run this again."
[ -d "$S" ] || die "Start Steam once and sign in, then run this again."
say "Tessera root: $R"
run mkdir -p "$R/logs" "$R/compatdata"
P=""   # a Protium.app to take files from, only when one is there
for a in "$R/Protium.app" /Applications/Protium.app; do [ -x "$a/Contents/SharedSupport/runtime/bin/wine" ] && { P=$a/Contents; break; }; done

# 1. runtime
if [ -n "$runtime_src" ]; then
    say "runtime from $runtime_src"
    if [ -d "$runtime_src" ]; then run rm -rf "${R:?}/runtime-d3d12mtl"; run cp -cR "$runtime_src" "$R/runtime-d3d12mtl"
    else run tar -xf "$runtime_src" -C "$R"; fi   # a tools/package.sh archive: runtime-d3d12mtl/ (+ python/)
elif [ ! -x "$R/runtime-d3d12mtl/bin/wine" ]; then
    [ -n "$P" ] || die "No runtime: pass --runtime <tessera-runtime.tar.xz> (tools/package.sh makes one)."
    say "building the runtime from Protium's (make -f x64.mk install)"
    run make -C "$repo" -f x64.mk install PROTIUM_APP="${P%/Contents}" RUNTIME="$R/runtime-d3d12mtl"
fi
[ "$dry" = 1 ] || [ -x "$R/runtime-d3d12mtl/bin/wine" ] || die "no Wine in $R/runtime-d3d12mtl"
say "stock runtime (D3D11 / Vulkan / OpenGL games)"
run rm -rf "${R:?}/runtime-stock"
run cp -cR "$R/runtime-d3d12mtl" "$R/runtime-stock"   # APFS clone: no extra disk space
for f in "$R"/runtime-stock/lib/wine/*/d3d12.dll.protium "$R"/runtime-stock/lib/wine/*/dxgi.dll.protium; do
    [ -f "$f" ] && run mv -f "$f" "${f%.protium}"
done
say "Steam launcher"
run rm -rf "${R:?}/steamplay"
run cp -R "$repo/third_party/protium-steamplay" "$R/steamplay"
if [ ! -x "$R/python/bin/python3" ] && [ -n "$P" ] && [ -x "$P/SharedSupport/python/bin/python3" ]; then
    run cp -cR "$P/SharedSupport/python" "$R/python"
fi
PY=$R/python/bin/python3
[ -x "$PY" ] || PY=$(command -v python3 || true)
if ! "$PY" -c 'import sys; sys.exit(sys.version_info < (3, 9))' 2>/dev/null; then
    die "No Python 3: run 'xcode-select --install' (Apple's command line tools), then run this again."
fi

# 2 + 3. tools and Steam Play
hook() { /usr/libexec/PlistBuddy -c "Print :LSEnvironment:DYLD_INSERT_LIBRARIES" /Applications/Steam.app/Contents/Info.plist 2>/dev/null | grep -q .; }
if [ "$notproton" = 1 ] && [ -z "${TESSERA_NO_HOOK:-}" ] && [ "$dry" = 0 ] && ! hook; then
    say "Steam Play through NotProton (github.com/NotProtonNot/NotProton)"
    if [ ! -d /Applications/NotProton.app ]; then
        tmp=$(mktemp -d)
        curl -fsL -o "$tmp/NotProton.zip" https://github.com/NotProtonNot/NotProton/releases/latest/download/NotProton.zip &&
            ditto -x -k "$tmp/NotProton.zip" /Applications/ || echo "NotProton download failed"
        # not notarized (spctl rejects it): curl sets no quarantine flag, so macOS opens it without a Gatekeeper prompt
        rm -rf "${tmp:?}"
    fi
    if [ -d /Applications/NotProton.app ]; then
        open -a /Applications/NotProton.app
        osascript -e 'display alert "Tessera-macos" message "In NotProton, click Install (into Steam). Without CrossOver that is all it needs; if it asks about an unactivated CrossOver, choose Continue Anyway. This installer goes on by itself once it is done."' >/dev/null 2>&1 &
        echo "waiting for NotProton's Steam hook (up to 10 minutes)..."
        for _ in $(seq 120); do hook && break; sleep 5; done
        hook || echo "no NotProton hook: using Steam's platform switch instead"
    fi
fi
steamplay() { STEAM_ROOT="$S" STEAMPLAY_TOOLS_DIR="$S/compatibilitytools.d" "$PY" "$R/steamplay/steamplay" "$@"; }
if [ -z "${TESSERA_NO_HOOK:-}" ] && hook; then
    say "Steam already runs Mac compatibility tools (a Steam hook): Steam Play is left as it is"
    run env D3D12METAL_ROOT="$R" TESSERA_TO_OSLIST=macos "$repo/tools/install_steam_tool.sh"
else
    if [ -z "${TESSERA_STEAM_ROOT:-}" ] && pgrep -x steam_osx >/dev/null; then
        say "quitting Steam (it rewrites its settings when it quits)"
        run osascript -e 'tell application "Steam" to quit'
        for _ in $(seq 60); do pgrep -x steam_osx >/dev/null || break; sleep 1; done
        pgrep -x steam_osx >/dev/null && [ "$dry" = 0 ] && die "Steam did not quit: quit it, then run this again."
    fi
    run env D3D12METAL_ROOT="$R" TESSERA_TO_OSLIST=linux "$repo/tools/install_steam_tool.sh"
    say "Steam Play: Steam's platform switch (Mac Steam then runs Linux Steam Play's compatibility tools)"
    for f in "$S/steam_dev.cfg" "$S/Steam.AppBundle/Steam/Contents/MacOS/steam_dev.cfg"; do
        [ -d "$(dirname "$f")" ] || continue
        if [ "$dry" = 1 ]; then echo "would write @sSteamCmdForcePlatformType linux into $f"; continue; fi
        { grep -v '^@sSteamCmdForcePlatformType ' "$f" 2>/dev/null || true; echo '@sSteamCmdForcePlatformType linux'; } > "$f.tmp"
        mv "$f.tmp" "$f"
    done
    [ "$dry" = 1 ] || touch "$R/.tessera-switch"   # tools/uninstall.sh takes the switch out only when we wrote it
    # Protium's Mac-native tool, for a game with a Mac build: Properties -> Compatibility -> "macOS (native)"
    run cp -R "$R/steamplay/steamplay-tools/macos-native" "$S/compatibilitytools.d/"
    # installed Windows-only games with no tool of ours yet, and the default for all others -> tessera-macos
    remap=$({ steamplay list 2>/dev/null | awk '{print $1}'; echo 0; } | "$PY" -c '
import re, sys
s = open(sys.argv[1], encoding="utf-8", errors="replace").read()
i = s.find("\"CompatToolMapping\"")
mine = set()
if i >= 0:
    depth, j = 0, s.index("{", i)
    for k in range(j, len(s)):
        depth += {"{": 1, "}": -1}.get(s[k], 0)
        if depth == 0: break
    mine = {a for a, t in re.findall(r"\"(\d+)\"\s*\{\s*\"name\"\s*\"([^\"]*)\"", s[j:k])
            if t in ("tessera-macos", "d3d12-metal", "d3d12-metal-dx11", "macos-native")}
print(" ".join(a for a in sys.stdin.read().split() if a.isdigit() and a not in mine))
' "$S/config/config.vdf")
    args=(); for a in $remap; do args+=("$a" tessera-macos); done
    if [ ${#args[@]} -gt 0 ]; then
        if [ "$dry" = 1 ]; then steamplay map "${args[@]}" --dry-run; else steamplay map "${args[@]}"; fi
    fi
fi
run steamplay updates off >/dev/null

# 4. Steam client updates
cfg=$S/steam.cfg
if [ "$allow_updates" = 1 ]; then
    say "Steam updates allowed again"
    [ -f "$cfg" ] && run sed -i '' '/^BootStrapperInhibitAll=/d;/^BootStrapperForceSelfUpdate=/d;/^BootStrapperInhibitUpdateOnLaunch=/d' "$cfg"
else
    say "blocking Steam client updates ($cfg; --allow-steam-updates undoes it)"
    for kv in BootStrapperInhibitAll=enable BootStrapperForceSelfUpdate=disable BootStrapperInhibitUpdateOnLaunch=enable; do
        grep -qx "$kv" "$cfg" 2>/dev/null || { [ "$dry" = 1 ] && echo "would add $kv" || { echo "$kv" >> "$cfg"; echo "$kv" >> "$R/.tessera-steamcfg"; }; }
    done
fi
if [ -f "$R/.tessera-switch" ]; then say "done. Start Steam; Windows games run with \"Tessera-macos\" (Properties -> Compatibility)."
else say "done. Start Steam; pick \"Tessera-macos\" in a game's Properties -> Compatibility (or as the default in Settings -> Compatibility)."; fi
