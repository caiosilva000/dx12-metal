#!/bin/bash
# Runs a Windows program on Tessera's Linux engine: the engine's x86-64 Linux Wine (build-wine.sh) under voile-lkd's
# fexdarwin-run, with Tessera's D3D12 (build-bridge.sh: our PE DLLs, the guest d3d12.so and the host plugin).
#
#   tools/linux-engine/run.sh [-t SECONDS] [-g GAMEDIR] [-a APPID] [-b GUEST=HOST[:ro]]... [-e NAME=VALUE]... \
#                             -- PROGRAM [ARGS]...
#
# PROGRAM is a guest path (/opt/game/..., /home/user/...) or a Windows path. The prefix is $LE/home/prefix
# (WINEPREFIX=/home/user/prefix in the guest). -g binds GAMEDIR read-only at /opt/game. -a APPID starts PROGRAM
# behind Proton's steam.exe as Steam game APPID (build-steam.sh): the game's Steam API reaches the Steam client
# running on this Mac through Valve's Linux steamclient.so (~/.steam/sdk64 -> /opt/steam).
#
# Safety (voile-lkd docs/V1.md: runaway guests once exhausted the kernel's VM map entries and panicked the Mac): every
# guest process follows this script (FEXDARWIN_SUPERVISOR_PID) and ends within 0.5 s once it is gone, and the
# session is killed after SECONDS (default 120; 0 = no limit, for games started by the Steam tool).
set -u
unset DYLD_INSERT_LIBRARIES
LE=${LE:-$HOME/projects/linux-engine}
ENGINE=${ENGINE:-$LE/lkd-ms}
WINE=$LE/build/stage/wine
ROOTFS=$LE/build/debian-root/root
TESSERA=$LE/build/tessera
HOMEDIR=${LE_HOME:-$LE/home}
secs=120 binds= genv=() appid=
while [ $# -gt 0 ] && [ "$1" != "--" ]; do
  case $1 in
  -t) secs=$2 ;;
  -b) binds="$binds;$2" ;;
  -g) binds="$binds;/opt/game=$2:ro" ;;
  -a) appid=$2 ;;
  -e) genv+=(--env "$2") ;;
  *) echo "usage: run.sh [-t s] [-b G=H] [-e N=V] -- PROGRAM [ARGS]" >&2; exit 2 ;;
  esac
  shift 2
done
shift
[ -x "$ENGINE/fexdarwin/build/host/fexdarwin-run" ] || { echo "engine not built: $ENGINE" >&2; exit 1; }
[ -x "$WINE/bin/wineserver" ] || { echo "Wine not built: $WINE" >&2; exit 1; }
mkdir -p "$HOMEDIR"
STEAM=$LE/build/stage
if [ -f "$STEAM/steam/steamclient.so" ]; then
  binds="$binds;/opt/steam=$STEAM/steam:ro;/opt/obelisk=$STEAM/guest:ro"
  mkdir -p "$HOMEDIR/.steam"
  [ -L "$HOMEDIR/.steam/sdk64" ] || ln -sfn /opt/steam "$HOMEDIR/.steam/sdk64"
fi
if [ -n "$appid" ]; then
  pkg="$HOME/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/package"
  ch=; [ -f "$pkg/beta" ] && ch="$(head -1 "$pkg/beta")_"
  mv_=$(grep -m1 '"version"' "$pkg/steam_client_${ch}osx.manifest" 2>/dev/null | tr -dc 0-9)
  [ -n "$mv_" ] && [ "$mv_" != "$(cat "$STEAM/steam/version" 2>/dev/null)" ] &&
    echo "run.sh: macOS Steam is build $mv_, the guest's steamclient.so $(cat "$STEAM/steam/version" 2>/dev/null): rerun build-steam.sh after Steam updates" >&2
  genv+=(--env "SteamGameId=$appid" --env "SteamAppId=$appid" --env "SteamOverlayGameId=$appid")
  set -- 'C:\windows\system32\steam.exe' "$@"
fi

# Tessera's DLLs in the guest Wine's own folders (Wine looks there first); Wine's own kept as *.wine.
if [ -f "$TESSERA/x86_64-windows/d3d12.dll" ]; then
  for f in x86_64-windows/d3d12.dll x86_64-windows/dxgi.dll x86_64-unix/d3d12.so; do
    dst=$WINE/lib/wine/$f
    [ -f "$dst" ] && [ ! -f "$dst.wine" ] && cp "$dst" "$dst.wine"
    cmp -s "$TESSERA/$f" "$dst" || cp "$TESSERA/$f" "$dst"
  done
fi

ulimit -S -n 10240 2>/dev/null
tz=$(tail -n 1 /etc/localtime 2>/dev/null | LC_ALL=C tr -cd '[:print:]')
[ -n "$tz" ] && genv+=(--env "TZ=$tz")
# The guest side's own switches (src/linux_engine/guest.c) and our PE front end's (D3D12MTL_*, read in the guest's Wine),
# from the Steam tool's environment
for v in $(env | grep -oE '^(TESSERA_LE|D3D12MTL)_[A-Z0-9_]*'); do genv+=(--env "$v=${!v}"); done
sroot=${TMPDIR:-/tmp}
socks=tessera-le-$$
cd "$sroot" || exit 1
mkdir -m 700 "$socks" || exit 1
helpers=() game=
finish() {
  trap '' TERM INT HUP
  [ -n "$game" ] && kill -TERM "$game" 2>/dev/null
  for h in ${helpers[@]+"${helpers[@]}"}; do kill -TERM "$h" 2>/dev/null; done
  sleep 0.3
  for h in ${helpers[@]+"${helpers[@]}"}; do kill -KILL "$h" 2>/dev/null; done
  rm -rf "${sroot:?}/$socks"
}
trap 'finish; trap - EXIT; exit 143' TERM INT HUP
trap finish EXIT

# Retina screens: the game sees the screen in points (1728x1117, not 3456x2234), as on the Steam tool's usual path;
# D3D12METAL_RETINA=1 (-dxm-retina) gives it the real pixels.
wsd_args=()
if [ "${D3D12METAL_RETINA:-0}" != 1 ]; then
  scale=$(osascript -l JavaScript -e 'ObjC.import("AppKit"); $.NSScreen.mainScreen.backingScaleFactor' 2>/dev/null || echo 1)
  [ "${scale%.*}" -ge 2 ] 2>/dev/null && wsd_args=(--render-percent $((100 / ${scale%.*})))
fi
"$ENGINE/wsd/bin/wsd" --dir "$socks" ${wsd_args[@]+"${wsd_args[@]}"} &
helpers+=($!)
for _ in $(seq 1 100); do [ -S "$socks/wsd.sock" ] && break; sleep 0.05; done
unset MTL_HUD_ENABLED # (the Metal HUD, when asked for, belongs to wsd: it presents the frames)
# The Mac's gamepads (SDL3) for the Wine bus at /run/obelisk/input.sock (winebus.sys bus_obelisk.c)
if [ -x "$ENGINE/input/bin/obelisk-input" ]; then
  # Steam hands its games SDL hints that hide the real pads behind its virtual one, which macOS does not have here
  env | grep '^SDL_' | sed 's/^/run.sh: Steam set /' >&2
  env -u SDL_GAMECONTROLLER_IGNORE_DEVICES -u SDL_GAMECONTROLLER_IGNORE_DEVICES_EXCEPT -u SDL_GAMECONTROLLERCONFIG \
    -u SDL_GAMECONTROLLER_ALLOW_STEAM_VIRTUAL_GAMEPAD "$ENGINE/input/bin/obelisk-input" --dir "$socks" &
  helpers+=($!)
fi

export FEXDARWIN_LKD=1 FEXDARWIN_ROOT="$ROOTFS" FEXDARWIN_ROOT_RO=1 FEXDARWIN_SUPERVISOR_PID=$$
export OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES
[ -f "$TESSERA/host/libtessera_bridge.dylib" ] && export FEXDARWIN_THUNKS="$TESSERA/host/libtessera_bridge.dylib"
export FEXDARWIN_BIND="/opt/wine=$WINE:ro;/home/user=$HOMEDIR;/run/obelisk=$sroot/$socks$binds"
# Start in the program's folder when it is under /opt/game (games open their data relative to it, as Steam starts them)
cwd=/home/user
for a in "$@"; do
  u=$(printf '%s' "$a" | sed -E 's#^[Zz]:##; s#\\#/#g')
  case $u in /opt/game/*) cwd=${u%/*}; break ;; esac
done
"$ENGINE/fexdarwin/build/host/fexdarwin-run" --cwd "$cwd" --env HOME=/home/user --env WINEPREFIX=/home/user/prefix \
  --env "WINEDEBUG=${WINEDEBUG:-fixme-all}" ${genv[@]+"${genv[@]}"} \
  /bin/sh -c '/opt/wine/bin/wineserver -p0
  [ -d "$WINEPREFIX/drive_c" ] || /opt/wine/bin/wine wineboot -i
  # Valve'"'"'s Windows steamclient libraries, whose exports Wine'"'"'s ntdll redirects to lsteamclient
  sd="$WINEPREFIX/drive_c/Program Files (x86)/Steam"
  [ -f /opt/steam/win/steamclient64.dll ] && [ ! -f "$sd/steamclient64.dll" ] && mkdir -p "$sd" && cp /opt/steam/win/*.dll "$sd/"
  /opt/wine/bin/wine "$@"; s=$?; /opt/wine/bin/wineserver -w; exit $s' sh "$@" &
game=$!
timer=
if [ "$secs" != 0 ]; then
  ( sleep "$secs"; echo "run.sh: ${secs}s limit, stopping" >&2; kill -TERM $$ ) &
  timer=$!
fi
wait "$game"
status=$?
game=
[ -n "$timer" ] && kill "$timer" 2>/dev/null
exit "$status"
