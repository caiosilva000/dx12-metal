// Offline check of the 64-bit atomic emulation: for each dumped compute shader (DXIL container),
// rewrite it (src/backend/dxil_patch.cpp), convert it with Metal Shader Converter and build a
// Metal compute pipeline on this GPU. Nothing runs on the GPU.
//   clang++ -std=c++20 -fobjc-arc -I/usr/local/include tools/i64emu_check.mm src/backend/dxil_patch.cpp \
//     -framework Metal -framework Foundation -o build/i64emu_check
//   D3D12MTL_DXCOMPILER_PATH=build/dxc/lib/libdxcompiler.dylib build/i64emu_check cs_*.bin
#import <Metal/Metal.h>
#include <dlfcn.h>
#include <metal_irconverter/metal_irconverter.h>
#include <cstdio>
#include <string>
#include <vector>

namespace d3d12mtl::backend {
bool dxil_emulate_i64_atomics(const void *code, size_t size, std::vector<uint8_t> *out, int *replaced, std::string &err);
bool dxil_uses_i64_atomics(const void *code, size_t size);
}

int main(int argc, char **argv) {
  @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    void *msc = dlopen("/usr/local/lib/libmetalirconverter.dylib", RTLD_NOW);
#define F(n) auto n = (decltype(&::n))dlsym(msc, #n)
    F(IRCompilerCreate); F(IRCompilerSetMinimumGPUFamily); F(IRObjectCreateFromDXIL); F(IRCompilerAllocCompileAndLink);
    F(IRObjectGetMetalIRShaderStage); F(IRMetalLibBinaryCreate); F(IRObjectGetMetalLibBinary); F(IRMetalLibGetBytecodeData);
    F(IRShaderReflectionCreate); F(IRObjectGetReflection); F(IRShaderReflectionGetEntryPointFunctionName); F(IRErrorGetCode);
    F(IRCompilerSetCompatibilityFlags);
    int ok = 0, bad = 0;
    double t_rw = 0;
    for (int i = 1; i < argc; i++) {
      FILE *f = fopen(argv[i], "rb");
      if (!f) continue;
      std::vector<uint8_t> in;
      uint8_t buf[65536];
      size_t n;
      while ((n = fread(buf, 1, sizeof buf, f)) > 0) in.insert(in.end(), buf, buf + n);
      fclose(f);
      std::vector<uint8_t> out;
      int rep = 0;
      std::string err;
      double t0 = CFAbsoluteTimeGetCurrent();
      bool flag = d3d12mtl::backend::dxil_uses_i64_atomics(in.data(), in.size());
      if (!d3d12mtl::backend::dxil_emulate_i64_atomics(in.data(), in.size(), &out, &rep, err)) {
        printf("%s: rewrite failed: %s\n", argv[i], err.c_str());
        bad++;
        continue;
      }
      t_rw += CFAbsoluteTimeGetCurrent() - t0;
      const std::vector<uint8_t> &dxil = rep ? out : in;
      if (const char *o = getenv("OUT")) { if (FILE *g = fopen(o, "wb")) { fwrite(dxil.data(), 1, dxil.size(), g); fclose(g); } }
      IRCompiler *c = IRCompilerCreate();
      IRCompilerSetMinimumGPUFamily(c, IRGPUFamilyApple7);
      IRCompilerSetCompatibilityFlags(c, (IRCompatibilityFlags)(IRCompatibilityFlagBoundsCheck | IRCompatibilityFlagForceTextureArray));
      IRObject *o = IRObjectCreateFromDXIL(dxil.data(), dxil.size(), IRBytecodeOwnershipNone);
      IRError *e = nullptr;
      IRObject *r = IRCompilerAllocCompileAndLink(c, nullptr, o, &e);
      if (!r) {
        printf("%s: MSC failed (%u)\n", argv[i], e ? IRErrorGetCode(e) : 0);
        bad++;
        continue;
      }
      IRShaderStage st = IRObjectGetMetalIRShaderStage(r);
      IRMetalLibBinary *b = IRMetalLibBinaryCreate();
      IRObjectGetMetalLibBinary(r, st, b);
      NSError *ne = nil;
      id<MTLLibrary> lib = [dev newLibraryWithData:IRMetalLibGetBytecodeData(b) error:&ne];
      IRShaderReflection *refl = IRShaderReflectionCreate();
      IRObjectGetReflection(r, st, refl);
      NSString *fn = @(IRShaderReflectionGetEntryPointFunctionName(refl));
      if (st != IRShaderStageCompute) {
        printf("%s: stage %d, %d atomics rewritten, library %s (pipeline not checked)\n", argv[i], st, rep, lib ? "ok" : "FAILED");
        lib ? ok++ : bad++;
        continue;
      }
      id<MTLComputePipelineState> p = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:fn] error:&ne];
      printf("%s: flag %d, %d atomics rewritten, pipeline %s%s\n", argv[i], flag, rep, p ? "OK" : "FAILED: ",
             p ? "" : ne.localizedDescription.UTF8String);
      p ? ok++ : bad++;
    }
    printf("ok %d, failed %d, rewrite time %.2f s\n", ok, bad, t_rw);
  }
  return 0;
}
