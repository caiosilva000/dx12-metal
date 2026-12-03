#!/bin/bash
# Builds the Wine of Tessera's Linux engine: voile-wine (Zagrios/voile-wine, with the engine's drivers wineobelisk.drv,
# wineobeliskaudio.drv) for x86-64 Linux, which voile-lkd's fexdarwin-run runs in native macOS processes. Games whose
# Easy Anti-Cheat has a Linux module run on it (the anti-cheat takes its Linux/Proton path).
#
#   tools/linux-engine/build-wine.sh
#
# Layout under $LE (default ~/projects/linux-engine):
#   wine-src/                 voile-wine checkout
#   build/debian-root/root    the x86-64 Debian trixie root the guest runs on (Voile's pinned archive)
#   toolchain/llvm-mingw-*    llvm-mingw (PE modules; lld for the preloader)
#   dl/*.deb                  -dev packages for the headers of FreeType, GnuTLS, GStreamer, GLib, libdrm
# Results: build/stage/wine (laid out for /opt/wine in the guest).
#
# The unix side is built with zig cc for glibc 2.36; the PE side with llvm-mingw (x86_64 + i386, new WoW64).
# Engine rule: at most 4 build jobs, nice 10 (a loaded Mac and runaway guests once panicked it).
set -euo pipefail
LE=${LE:-$HOME/projects/linux-engine}
SRC=$LE/wine-src
OUT=$LE/build
ROOTFS=$OUT/debian-root/root
SYSROOT=$OUT/sysroot
TOOLS=$OUT/cross
NATIVE=$OUT/wine-tools
OBJ=$OUT/wine-obj
STAGE=$OUT/stage
MINGW=$(ls -d "$LE"/toolchain/llvm-mingw-*-macos-universal | tail -1)
ZIG=${ZIG:-$(command -v zig)}
JOBS=4
TARGET=x86_64-linux-gnu.2.36
export PATH="/opt/homebrew/opt/bison/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin"
export ZIG_GLOBAL_CACHE_DIR=$OUT/zig-cache ZIG_LOCAL_CACHE_DIR=$OUT/zig-cache-local
unset CFLAGS CXXFLAGS LDFLAGS CPPFLAGS CC CXX

[[ -f $SRC/configure ]] || { echo "no Wine source in $SRC" >&2; exit 1; }
[[ -d $ROOTFS/usr/lib/x86_64-linux-gnu ]] || { echo "no Debian root in $ROOTFS" >&2; exit 1; }
[[ -x $MINGW/bin/ld.lld ]] || { echo "llvm-mingw missing under $LE/toolchain" >&2; exit 1; }

# Cross tools: zig cc as x86_64-linux-gnu-gcc. The preloader (-static-pie -nostartfiles) links with lld directly.
# ntdll.so needs _Unwind_Find_FDE from libgcc_s.so.1, which zig lacks: a stub with that soname for the link only.
mkdir -p "$TOOLS/bin" "$TOOLS/stub"
cat > "$TOOLS/bin/x86_64-linux-gnu-gcc" <<EOF
#!/bin/sh
case " \$* " in
  *" -nostartfiles "*" -static-pie "*|*" -static-pie "*" -nostartfiles "*)
    out=; objs=
    while [ \$# -gt 0 ]; do
      case "\$1" in -o) out=\$2; shift;; -static-pie|-nostartfiles|-nodefaultlibs|-m64|-std=*) ;; *) objs="\$objs \$1";; esac
      shift
    done
    exec '$MINGW/bin/ld.lld' -pie --no-dynamic-linker -z norelro -o "\$out" \$objs;;
  *" -shared "*) exec '$ZIG' cc -target $TARGET "\$@" -L'$TOOLS/stub' -Wl,--as-needed -lgcc_s;;
esac
exec '$ZIG' cc -target $TARGET "\$@"
EOF
printf '#!/bin/sh\nexec %q c++ -target %s "$@"\n' "$ZIG" "$TARGET" > "$TOOLS/bin/x86_64-linux-gnu-g++"
printf '#!/bin/sh\nexec %q cc -target %s -E "$@"\n' "$ZIG" "$TARGET" > "$TOOLS/bin/x86_64-linux-gnu-cpp"
printf '#!/bin/sh\nexec %q ar "$@"\n' "$ZIG" > "$TOOLS/bin/x86_64-linux-gnu-ar"
printf '#!/bin/sh\nexec %q ranlib "$@"\n' "$ZIG" > "$TOOLS/bin/x86_64-linux-gnu-ranlib"
printf '#!/bin/sh\nexec %q "$@"\n' "$MINGW/bin/ld.lld" > "$TOOLS/bin/x86_64-linux-gnu-ld"
for t in nm objdump readelf strip objcopy; do
  printf '#!/bin/sh\nexec %q "$@"\n' "$MINGW/bin/llvm-$t" > "$TOOLS/bin/x86_64-linux-gnu-$t"
done
chmod +x "$TOOLS"/bin/*
echo 'void *_Unwind_Find_FDE(void *pc, void *bases) { return 0; }' > "$TOOLS/stub/stub.c"
"$ZIG" cc -target $TARGET -shared -Wl,-soname,libgcc_s.so.1 -o "$TOOLS/stub/libgcc_s.so" "$TOOLS/stub/stub.c"

# Sysroot: headers from the -dev packages, libraries linked against the root's own.
if [[ ! -f $SYSROOT/.done ]]; then
  rm -rf "$SYSROOT"; mkdir -p "$SYSROOT/usr/lib/x86_64-linux-gnu"
  for deb in "$LE"/dl/*.deb; do
    member=$(ar t "$deb" | grep '^data.tar')
    ar p "$deb" "$member" | tar -xf - -C "$SYSROOT" ./usr/include 2>/dev/null || true
    ar p "$deb" "$member" | tar -xf - -C "$SYSROOT" ./usr/lib/x86_64-linux-gnu/glib-2.0/include 2>/dev/null || true
  done
  for lib in libfreetype.so.6 libgnutls.so.30 libgstreamer-1.0.so.0 libgstvideo-1.0.so.0 libgstaudio-1.0.so.0 \
      libgsttag-1.0.so.0 libgobject-2.0.so.0 libglib-2.0.so.0 libvulkan.so.1; do
    ln -sf "$ROOTFS/usr/lib/x86_64-linux-gnu/$lib" "$SYSROOT/usr/lib/x86_64-linux-gnu/${lib%.so.*}.so"
  done
  touch "$SYSROOT/.done"
fi

# Wine's build tools for this Mac.
if [[ ! -x $NATIVE/tools/winebuild/winebuild ]]; then
  rm -rf "$NATIVE"; mkdir -p "$NATIVE"
  (cd "$NATIVE" && PATH="$MINGW/bin:$PATH" "$SRC/configure" --enable-archs=x86_64 --disable-tests --without-x \
      --without-gnutls --without-gstreamer --without-vulkan --without-opengl --without-cups --without-sdl \
      --without-unwind --without-coreaudio --without-pcap --without-krb5 --without-netapi --without-capi >/dev/null &&
   nice -n 10 make -j$JOBS __tooldeps__ >/dev/null)
  mkdir -p "$NATIVE/nls"; ln -sf "$SRC/nls/locale.nls" "$NATIVE/nls/locale.nls"
fi

# The guest Wine: no X11 or system audio (wsd and wineobeliskaudio replace them). Each PT_LOAD starts on its own
# 16 KiB page: the host's pages are 16 KiB, and code sharing a page with often-written data makes every store fault.
# Older EAC launchers (ELDEN RING's) start the game only from a loader named wine64-preloader beside wine64.
SL=$SYSROOT/usr/lib/x86_64-linux-gnu
LDF="-Wl,-z,max-page-size=16384 -L$SL -Wl,--allow-shlib-undefined"
GST_CF="-I$SYSROOT/usr/include/gstreamer-1.0 -I$SYSROOT/usr/include/glib-2.0 -I$SL/glib-2.0/include"
GST_LIBS="-L$SL -lgstvideo-1.0 -lgstaudio-1.0 -lgsttag-1.0 -lgstreamer-1.0 -lgobject-2.0 -lglib-2.0 -Wl,--allow-shlib-undefined"
mkdir -p "$OBJ"
(
  cd "$OBJ"
  export PATH="$TOOLS/bin:$MINGW/bin:$PATH"
  if [[ ! -f Makefile ]]; then
    enable_lsteamclient=no enable_steam_exe=no \
    "$SRC/configure" --host=x86_64-linux-gnu --with-wine-tools="$NATIVE" --prefix=/opt/wine \
      --enable-win64 --enable-archs=i386,x86_64 --disable-tests --without-x --without-fontconfig --with-gstreamer \
      --without-pulse --without-alsa --without-cups --without-sdl --with-vulkan --without-opengl --without-dbus \
      --without-udev --without-usb --without-v4l2 --without-gphoto --without-sane --without-pcap --without-krb5 \
      --without-oss --without-capi --without-netapi --without-unwind --without-wayland --without-inotify \
      LDFLAGS="$LDF" \
      FREETYPE_CFLAGS="-I$SYSROOT/usr/include/freetype2" FREETYPE_LIBS="-L$SL -lfreetype -Wl,--allow-shlib-undefined" \
      GNUTLS_CFLAGS="-I$SYSROOT/usr/include" GNUTLS_LIBS="-L$SL -lgnutls -Wl,--allow-shlib-undefined" \
      GSTREAMER_CFLAGS="$GST_CF" GSTREAMER_LIBS="$GST_LIBS"
  fi
  nice -n 10 make -j$JOBS
  [[ -d $STAGE/wine ]] && chmod -R u+w "$STAGE/wine" && rm -rf "$STAGE/wine"
  make install-lib prefix="$STAGE/wine" bindir="$STAGE/wine/bin" libdir="$STAGE/wine/lib" \
    dlldir="$STAGE/wine/lib/wine" datadir="$STAGE/wine/share" fontdir="$STAGE/wine/share/wine/fonts" \
    nlsdir="$STAGE/wine/share/wine/nls" >/dev/null
)
U=$STAGE/wine/lib/wine/x86_64-unix
ln -sf ../lib/wine/x86_64-unix/wine "$STAGE/wine/bin/wine"
mv "$U/wine-preloader" "$U/wine64-preloader"
ln -s wine64-preloader "$U/wine-preloader"
ln -s wine "$U/wine64"
echo "Wine for Linux $(git -C "$SRC" rev-parse --short=12 HEAD)" > "$STAGE/wine/VERSION"
echo "built: $STAGE/wine"
