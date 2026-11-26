// M1 prep: does libmetalirconverter (Metal Shader Converter) load and build a D3D12-style root
// signature from our build? Prints the top-level argument buffer layout it chooses, which is
// what our root-parameter writes (SetGraphicsRoot*) must match.
//
// Build: clang -I/usr/local/include msc_smoke.c -L/usr/local/lib -lmetalirconverter \
//          -Wl,-rpath,/usr/local/lib -o msc_smoke
#include <metal_irconverter/metal_irconverter.h>
#include <stdio.h>

int main(void) {
  IRCompiler *compiler = IRCompilerCreate();
  if (!compiler) { printf("FAIL: IRCompilerCreate\n"); return 1; }
  IRCompilerSetMinimumGPUFamily(compiler, IRGPUFamilyApple7); // M1
  IRCompilerSetMinimumDeploymentTarget(compiler, IROperatingSystem_macOS, "26.0.0");
  printf("ok  : IRCompilerCreate, min GPU family Apple7, macOS 26.0\n");

  // Root signature: 4 root constants (b0), a root CBV (b1), a table of 4 SRVs (t0-t3).
  IRDescriptorRange1 range = {0};
  range.RangeType = IRDescriptorRangeTypeSRV;
  range.NumDescriptors = 4;
  range.BaseShaderRegister = 0;
  range.OffsetInDescriptorsFromTableStart = 0;

  IRRootParameter1 params[3] = {0};
  params[0].ParameterType = IRRootParameterType32BitConstants;
  params[0].Constants.ShaderRegister = 0;
  params[0].Constants.Num32BitValues = 4;
  params[1].ParameterType = IRRootParameterTypeCBV;
  params[1].Descriptor.ShaderRegister = 1;
  params[2].ParameterType = IRRootParameterTypeDescriptorTable;
  params[2].DescriptorTable.NumDescriptorRanges = 1;
  params[2].DescriptorTable.pDescriptorRanges = &range;
  for (int i = 0; i < 3; i++) params[i].ShaderVisibility = IRShaderVisibilityAll;

  IRVersionedRootSignatureDescriptor desc = {0};
  desc.version = IRRootSignatureVersion_1_1;
  desc.desc_1_1.NumParameters = 3;
  desc.desc_1_1.pParameters = params;
  desc.desc_1_1.Flags = IRRootSignatureFlagNone;

  IRError *err = NULL;
  IRRootSignature *rs = IRRootSignatureCreateFromDescriptor(&desc, &err);
  if (!rs) {
    printf("FAIL: IRRootSignatureCreateFromDescriptor (error %u)\n", err ? IRErrorGetCode(err) : 0);
    if (err) IRErrorDestroy(err);
    return 1;
  }
  size_t n = IRRootSignatureGetResourceCount(rs);
  IRResourceLocation locs[16];
  if (n > 16) n = 16;
  IRRootSignatureGetResourceLocations(rs, locs);
  printf("ok  : root signature created, %zu top-level entries:\n", n);
  for (size_t i = 0; i < n; i++)
    printf("        type %d space %u slot %u -> offset %u, %llu bytes\n", (int)locs[i].resourceType, locs[i].space,
           locs[i].slot, locs[i].topLevelOffset, (unsigned long long)locs[i].sizeBytes);
  IRCompilerSetGlobalRootSignature(compiler, rs);
  printf("ok  : IRCompilerSetGlobalRootSignature\n");

  IRRootSignatureDestroy(rs);
  IRCompilerDestroy(compiler);
  printf("MSC smoke passed\n");
  return 0;
}
