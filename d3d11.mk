# d3d11-d3d10: Direct3D 11 / 10 -> Metal 4 unix library (derived from 3Shain/dxmt, LGPL-2.1+).
#   make -f d3d11.mk          native libd3d11_m4.dylib + tests/m4_d3d11.c
#   make -f d3d11.mk test     run tests with Metal 4 (DXMT_METAL4=1) and Metal 3 (DXMT_METAL4=0)
#   make -f d3d11.mk wine     drop-in winemetal.so for Protium's runtime (forwards SM50* to winemetal.so.protium)
S := src/d3d11-d3d10
B := build/d3d11-d3d10
CFLAGS := -O2 -g -fno-objc-arc -Wall -Wno-unused-function -Wno-deprecated-declarations -mmacosx-version-min=26.0 -ObjC
FW := -framework Metal -framework MetalFX -framework Foundation -framework QuartzCore -framework CoreGraphics \
      -framework CoreFoundation -framework ColorSync -framework Cocoa -lsqlite3

HDRS := $(S)/winemetal.h $(S)/winemetal_thunks.h $(S)/airconv_thunks.h $(S)/airconv_public.h \
        $(S)/unix/winemetal_metal4.h $(S)/native/wineunixlib.h
NATIVE_SRC := $(S)/winemetal_thunks.c $(S)/unix/winemetal_unix.c $(S)/unix/cache.c $(S)/unix/winemetal_metal4.m $(S)/sm50_stubs.c
WINE_SRC := $(S)/unix/winemetal_unix.c $(S)/unix/cache.c $(S)/unix/winemetal_metal4.m $(S)/airconv_dlopen.c

all: $(B)/m4_d3d11

$(B)/libd3d11_m4.dylib: $(NATIVE_SRC) $(HDRS)
	@mkdir -p $(B)
	clang -std=gnu17 $(CFLAGS) -I$(S)/native -I$(S) -I$(S)/unix -DDXMT_NATIVE=1 -dynamiclib \
	  -install_name @rpath/libd3d11_m4.dylib $(NATIVE_SRC) $(FW) -o $@

$(B)/m4_d3d11: tests/m4_d3d11.c $(B)/libd3d11_m4.dylib $(HDRS)
	@mkdir -p $(B)
	clang -std=gnu17 $(CFLAGS) -I$(S)/native -I$(S) -I$(S)/unix -DDXMT_NATIVE=1 tests/m4_d3d11.c \
	  -L$(B) -ld3d11_m4 -Wl,-rpath,@executable_path $(FW) -o $@

test: $(B)/m4_d3d11
	@echo "=== d3d11-d3d10 Metal 4 (DXMT_METAL4=1) ==="; MTL_DEBUG_LAYER=1 DXMT_METAL4=1 $(B)/m4_d3d11
	@echo "=== d3d11-d3d10 Metal 3 (DXMT_METAL4=0) ==="; MTL_DEBUG_LAYER=1 DXMT_METAL4=0 $(B)/m4_d3d11

# Wine's own ntdll/winemac symbols are resolved at load time by Wine's loader.
$(B)/winemetal.so: $(WINE_SRC) $(HDRS)
	@mkdir -p $(B)
	clang -std=gnu17 $(CFLAGS) -I$(S) -I$(S)/unix -DWINE_UNIX_LIB -dynamiclib \
	  -Wl,-install_name,@rpath/winemetal.so -Wl,-undefined,dynamic_lookup $(WINE_SRC) $(FW) -o $@
	codesign -f -s - $@

wine: $(B)/winemetal.so

clean:
	rm -rf $(B)

.PHONY: all test wine clean
