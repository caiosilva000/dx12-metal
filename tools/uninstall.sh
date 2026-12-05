#!/bin/bash
# Undoes tools/install.sh ("Uninstall Tessera.command" runs this). Quits Steam, then:
#   - games set to a Tessera tool go back to no tool (Steam's own choice), and the tools leave compatibilitytools.d;
#   - Steam's platform switch goes, if install.sh wrote it (Steam then shows Mac games only: as with Protium,
#     it removes the Windows games it installed through the switch at its next start; their saves in our
#     prefixes stay);
#   - the steam.cfg lines install.sh added go (Steam updates itself again);
#   - runtime-stock, steamplay and python leave the root.
# Kept unless --all: the root's runtime-d3d12mtl and compatdata (the game prefixes: saves, settings).
# Options: --all (also delete the root, after a question)  --yes (no questions)  --dry-run
set -euo pipefail
S=${TESSERA_STEAM_ROOT:-$HOME/Library/Application Support/Steam}
R=${D3D12METAL_ROOT:-}; all=0; yes=0; dry=0
for a in "$@"; do
    case $a in --all) all=1 ;; --yes) yes=1 ;; --dry-run) dry=1 ;; *) echo "unknown option $a"; exit 2 ;; esac
done
if [ -z "$R" ]; then   # the root the installed tool names
    R=$(sed -n 's/^D3D12METAL_ROOT="\(.*\)"$/\1/p' "$S/compatibilitytools.d/tessera-macos/d3d12-metal.conf" 2>/dev/null || true)
    [ -n "$R" ] || R=$HOME/projects/protium-release
fi
say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
run() { if [ "$dry" = 1 ]; then echo "would run: $*"; else "$@"; fi; }
ask() { [ "$yes" = 1 ] && return 0; read -r -p "$1 [y/N] " r; [ "$r" = y ] || [ "$r" = Y ]; }
tools=(tessera-macos d3d12-metal d3d12-metal-dx11)
switch=0; [ -f "$R/.tessera-switch" ] && switch=1
[ "$switch" = 1 ] && tools+=(macos-native)
say "Tessera root: $R"
if [ "$switch" = 1 ]; then
    echo "Steam's platform switch was turned on by the installer. Without it Steam shows only Mac games and removes"
    echo "the Windows games it installed (your saves in $R/compatdata stay)."
    ask "Uninstall Tessera?" || exit 1
fi

if [ -z "${TESSERA_STEAM_ROOT:-}" ] && pgrep -x steam_osx >/dev/null; then
    say "quitting Steam (it rewrites its settings when it quits)"
    run osascript -e 'tell application "Steam" to quit'
    for _ in $(seq 60); do pgrep -x steam_osx >/dev/null || break; sleep 1; done
    if pgrep -x steam_osx >/dev/null && [ "$dry" = 0 ]; then echo "Steam did not quit: quit it, then run this again."; exit 1; fi
fi

# games mapped to our tools -> no tool
PY=$R/python/bin/python3; [ -x "$PY" ] || PY=$(command -v python3)
if [ -f "$S/config/config.vdf" ] && [ -f "$R/steamplay/steamplay" ]; then
    ids=$("$PY" -c '
import re, sys
s = open(sys.argv[1], encoding="utf-8", errors="replace").read()
i = s.find("\"CompatToolMapping\"")
if i < 0: sys.exit()
depth, j = 0, s.index("{", i)
for k in range(j, len(s)):
    depth += {"{": 1, "}": -1}.get(s[k], 0)
    if depth == 0: break
ours = set(sys.argv[2:])
print(" ".join(a for a, t in re.findall(r"\"(\d+)\"\s*\{\s*\"name\"\s*\"([^\"]*)\"", s[j:k]) if t in ours))
' "$S/config/config.vdf" "${tools[@]}")
    args=(); for a in $ids; do args+=("$a" none); done
    if [ ${#args[@]} -gt 0 ]; then
        say "games set to Tessera's tools: back to Steam's own choice"
        d=(); [ "$dry" = 1 ] && d=(--dry-run)
        STEAM_ROOT="$S" "$PY" "$R/steamplay/steamplay" map "${args[@]}" ${d[@]+"${d[@]}"}
    fi
fi
say "compatibility tools"
for t in "${tools[@]}"; do [ -d "$S/compatibilitytools.d/$t" ] && run rm -rf "${S:?}/compatibilitytools.d/$t"; done

if [ "$switch" = 1 ]; then
    say "Steam's platform switch"
    for f in "$S/steam_dev.cfg" "$S/Steam.AppBundle/Steam/Contents/MacOS/steam_dev.cfg"; do
        [ -f "$f" ] || continue
        [ "$dry" = 1 ] && { echo "would take the switch out of $f"; continue; }
        grep -v '^@sSteamCmdForcePlatformType ' "$f" > "$f.tmp" || true
        if grep -q '[^[:space:]]' "$f.tmp"; then mv "$f.tmp" "$f"; else rm -f "$f.tmp" "$f"; fi
    done
    run rm -f "$R/.tessera-switch"
fi
if [ -f "$R/.tessera-steamcfg" ] && [ -f "$S/steam.cfg" ]; then
    say "Steam updates allowed again (steam.cfg)"
    while IFS= read -r kv; do
        [ -n "$kv" ] && run sed -i '' "/^$kv\$/d" "$S/steam.cfg"
    done < "$R/.tessera-steamcfg"
    run rm -f "$R/.tessera-steamcfg"
fi

say "launcher, stock runtime and Python"
for d in runtime-stock steamplay python; do [ -e "$R/$d" ] && run rm -rf "${R:?}/$d"; done
if [ "$all" = 1 ]; then
    if ask "Delete $R too, with every game prefix and its saves in compatdata ($(du -sh "$R" 2>/dev/null | cut -f1))?"; then
        run rm -rf "${R:?}"
    fi
else
    echo "Kept: $R/runtime-d3d12mtl and $R/compatdata (game saves). --all deletes them."
fi
[ -d /Applications/NotProton.app ] && echo "NotProton stays: its own window takes its Steam hook out (and its app can then go to the Trash)."
say "done. Start Steam again."
