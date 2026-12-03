#!/bin/bash
# Runs a Windows program on Tessera's Linux engine: the engine's x86-64 Linux Wine (build-wine.sh) under voile-lkd's
# fexdarwin-run, with Tessera's D3D12 (build-bridge.sh: our PE DLLs, the guest d3d12.so and the host plugin).
#
#   tools/linux-engine/run.sh [-t SECONDS] [-b GUEST=HOST[:ro]]... [-e NAME=VALUE]... -- PROGRAM [ARGS]...
#
# PROGRAM is a guest path (/opt/game/..., /home/user/...) or a Windows path. The prefix is $LE/home/prefix
# (WINEPREFIX=/home/user/prefix in the guest).
#
# Safety (voile-lkd docs/V1.md: runaway guests once exhausted the kernel's VM map entries and panicked the Mac): every
# guest process follows this script (FEXDARWIN_SUPERVISOR_PID) and ends within 0.5 s once it is gone, and the
# session is killed after SECONDS (default 120).
set -u
unset DYLD_INSERT_LIBRARIES
LE=${LE:-$HOME/projects/linux-engine}
ENGINE=${ENGINE:-$LE/lkd-ms}
WINE=$LE/build/stage/wine
ROOTFS=$LE/build/debian-root/root
TESSERA=$LE/build/tessera
HOMEDIR=${LE_HOME:-$LE/home}
secs=120 binds= genv=()
while [ $# -gt 0 ] && [ "$1" != "--" ]; do
  case $1 in
  -t) secs=$2 ;;
  -b) binds="$binds;$2" ;;
  -e) genv+=(--env "$2") ;;
  *) echo "usage: run.sh [-t s] [-b G=H] [-e N=V] -- PROGRAM [ARGS]" >&2; exit 2 ;;
  esac
  shift 2
done
shift
[ -x "$ENGINE/fexdarwin/build/host/fexdarwin-run" ] || { echo "engine not built: $ENGINE" >&2; exit 1; }
[ -x "$WINE/bin/wineserver" ] || { echo "Wine not built: $WINE" >&2; exit 1; }
mkdir -p "$HOMEDIR"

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

"$ENGINE/wsd/bin/wsd" --dir "$socks" &
helpers+=($!)
for _ in $(seq 1 100); do [ -S "$socks/wsd.sock" ] && break; sleep 0.05; done

export FEXDARWIN_LKD=1 FEXDARWIN_ROOT="$ROOTFS" FEXDARWIN_ROOT_RO=1 FEXDARWIN_SUPERVISOR_PID=$$
export OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES
[ -f "$TESSERA/host/libtessera_bridge.dylib" ] && export FEXDARWIN_THUNKS="$TESSERA/host/libtessera_bridge.dylib"
export FEXDARWIN_BIND="/opt/wine=$WINE:ro;/home/user=$HOMEDIR;/run/obelisk=$sroot/$socks$binds"
"$ENGINE/fexdarwin/build/host/fexdarwin-run" --cwd /home/user --env HOME=/home/user --env WINEPREFIX=/home/user/prefix \
  --env "WINEDEBUG=${WINEDEBUG:-fixme-all}" ${genv[@]+"${genv[@]}"} \
  /bin/sh -c '/opt/wine/bin/wineserver -p0; /opt/wine/bin/wine "$@"; s=$?; /opt/wine/bin/wineserver -w; exit $s' sh "$@" &
game=$!
( sleep "$secs"; echo "run.sh: ${secs}s limit, stopping" >&2; kill -TERM $$ ) &
timer=$!
wait "$game"
status=$?
game=
kill "$timer" 2>/dev/null
exit "$status"
