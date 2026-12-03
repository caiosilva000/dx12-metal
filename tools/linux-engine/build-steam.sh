#!/bin/bash
# Steam for Tessera's Linux engine, the way Proton does it on Linux (and Voile's build-linux.sh for its engine):
#   lsteamclient (Proton): the Windows steamclient's calls, handed to Valve's Linux steamclient.so in the guest,
#                          which talks over TCP (Steam3Master, 127.0.0.1:57343) to the Steam client running on macOS
#   steam.exe (Proton's steam_helper): games start behind it; it fills the Steam registry keys of the prefix
#   Valve's Linux steamclient.so + crashhandler.so (client CDN package bins_sdk_ubuntu12), for ~/.steam/sdk64
#   steam-hostpid.so (voile-lkd's guest/): getpid() in steamclient.so returns the macOS pid, as Steam requires
#
#   tools/linux-engine/build-steam.sh     (after build-wine.sh)
#
# Sources: $LE/proton (Proton 5b89db94's lsteamclient/ and steam_helper/). Valve's Linux client comes from the client
# CDN, from the 64-bit Linux channel (steam_client_[publicbeta_]steamrt64) of the macOS Steam's own channel: its IPC
# method hashes change from build to build, and the macOS Steam answers only those of its own build ("Unknown IPC
# call" in its console_log.txt). Rerun after a Steam update (run.sh warns when the builds differ).
set -euo pipefail
LE=${LE:-$HOME/projects/linux-engine}
OUT=$LE/build
OBJ=$OUT/wine-obj
STAGE=$OUT/stage
SYSROOT=$OUT/sysroot
TOOLS=$OUT/cross
MINGW=$(ls -d "$LE"/toolchain/llvm-mingw-*-macos-universal | tail -1)
ZIG=${ZIG:-$(command -v zig)}
JOBS=4
export PATH="/opt/homebrew/opt/bison/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin"
export ZIG_GLOBAL_CACHE_DIR=$OUT/zig-cache ZIG_LOCAL_CACHE_DIR=$OUT/zig-cache-local
unset CFLAGS CXXFLAGS LDFLAGS CPPFLAGS CC CXX

for name in lsteamclient steam_helper; do
  objects=$OUT/proton-obj/$name
  [[ -n ${REBUILD:-} ]] && rm -rf "$objects"
  mkdir -p "$objects"
  # Wine's top Makefile, reduced to this one module (as Proton and Voile build it)
  sed -e "1i\\
UNIX_LIBS = $OBJ/dlls/ntdll/ntdll.so
" -e '/^all:$/,$c\
all:' -e "/^SUBDIRS/,/[^\\\\]\$/c\\
SUBDIRS = $LE/proton/$name" -e "/^srcdir/a\\
objdir = $OBJ" -e '/^TOP_INSTALL_LIB/c\
TOP_INSTALL_LIB =' -e "/^CXXFLAGS/s|\$| -std=c++17 -include string.h -include wchar.h -DNOMINMAX -I$SYSROOT/usr/include|" \
    "$OBJ/Makefile" > "$objects/Makefile.new"
  cmp -s "$objects/Makefile.new" "$objects/Makefile" || mv "$objects/Makefile.new" "$objects/Makefile"
  rm -f "$objects/Makefile.new"
  touch "$objects/config.status"
  (
    cd "$objects"
    export PATH="$TOOLS/bin:$MINGW/bin:$PATH"
    "$OUT/wine-tools/tools/makedep"
    nice -n 10 make -j$JOBS
    make install-lib prefix="$STAGE/wine" bindir="$STAGE/wine/bin" libdir="$STAGE/wine/lib" \
      dlldir="$STAGE/wine/lib/wine" >/dev/null
  )
done

# Valve's Linux client of the macOS Steam's channel, and the getpid library (preloaded through the root's
# /etc/ld.so.preload: Easy Anti-Cheat starts the game without the launch's LD_PRELOAD).
PKG="$HOME/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/package"
channel=; [ -f "$PKG/beta" ] && channel="$(head -1 "$PKG/beta")_"
mac_version=$(grep -m1 '"version"' "$PKG/steam_client_${channel}osx.manifest" 2>/dev/null | tr -dc 0-9)
mkdir -p "$LE/dl/steam" "$STAGE/steam/win" "$STAGE/guest"
manifest=$LE/dl/steam/steam_client_${channel}steamrt64
curl -sfL "https://client-update.steamstatic.com/steam_client_${channel}steamrt64" -o "$manifest.new" && mv "$manifest.new" "$manifest"
linux_version=$(grep -m1 '"version"' "$manifest" | tr -dc 0-9)
entry=$(awk '/"bins_sdk_steamrt64"/{f=1} f&&/"file"/{print $2} f&&/"sha2"/{print $2; exit}' "$manifest" | tr -d '"')
file=$(echo "$entry" | sed -n 1p) sha=$(echo "$entry" | sed -n 2p)
if [ ! -f "$LE/dl/steam/$file" ]; then
  curl -sfL "https://client-update.steamstatic.com/$file" -o "$LE/dl/steam/$file.part"
  [ "$(shasum -a 256 "$LE/dl/steam/$file.part" | cut -c1-64)" = "$sha" ] || { echo "bad download: $file" >&2; exit 1; }
  mv "$LE/dl/steam/$file.part" "$LE/dl/steam/$file"
fi
unzip -oq "$LE/dl/steam/$file" linux64/steamclient.so linux64/crashhandler.so -d "$LE/sdk-$linux_version"
cp "$LE/sdk-$linux_version/linux64/steamclient.so" "$LE/sdk-$linux_version/linux64/crashhandler.so" "$STAGE/steam/"
echo "$linux_version" > "$STAGE/steam/version"
echo "Valve Linux client $linux_version (${channel:-stable }channel), macOS Steam $mac_version"
# Valve's Windows steamclient(64).dll for the prefix's C:\Program Files (x86)\Steam (run.sh copies them): from
# STEAM_WIN_DLLS, else from any Steam prefix on this Mac (the Steam client puts them there)
src=${STEAM_WIN_DLLS:-$(dirname "$(ls "$HOME/Library/Application Support/Steam/steamapps/compatdata"/*/pfx/drive_c/Program\ Files\ \(x86\)/Steam/steamclient64.dll 2>/dev/null | head -1)")}
[ -f "$src/steamclient64.dll" ] && cp "$src/steamclient.dll" "$src/steamclient64.dll" "$STAGE/steam/win/"
grep -qx /opt/obelisk/steam-hostpid.so "$OUT/debian-root/root/etc/ld.so.preload" 2>/dev/null ||
  echo /opt/obelisk/steam-hostpid.so >> "$OUT/debian-root/root/etc/ld.so.preload"
"$ZIG" cc -target x86_64-linux-gnu.2.36 -O2 -fPIC -shared -Wl,-z,max-page-size=16384 \
  "$LE/lkd-ms/guest/steam-hostpid.c" -o "$STAGE/guest/steam-hostpid.so" -ldl
echo "built: $STAGE/wine (lsteamclient, steam.exe), $STAGE/steam, $STAGE/guest"
