// d3d12mtl backend: root signatures and pipelines through Apple's Metal Shader Converter.
// SPDX-License-Identifier: LGPL-2.1-or-later
//
// libmetalirconverter is loaded with dlopen at first use, not linked: the user installs MSC
// (its binary's redistribution terms are unknown, docs/NOTES.md), and a missing library must
// fail pipeline creation with a clear message rather than the whole DLL load.
// Path: $D3D12MTL_MSC_PATH, else /usr/local/lib/libmetalirconverter.dylib.
#include "backend.hpp"
#include "../common/stages.hpp"

#include <metal_irconverter/metal_irconverter.h>

#include <dlfcn.h>
#include <cstring>
#include <memory>

namespace d3d12mtl::backend {

// The ABI's root-signature numbers must be MSC's (they are also D3D12's).
static_assert(D3DMTL_ROOT_PARAM_TABLE == IRRootParameterTypeDescriptorTable);
static_assert(D3DMTL_ROOT_PARAM_CONSTANTS == IRRootParameterType32BitConstants);
static_assert(D3DMTL_ROOT_PARAM_CBV == IRRootParameterTypeCBV);
static_assert(D3DMTL_ROOT_PARAM_SRV == IRRootParameterTypeSRV);
static_assert(D3DMTL_ROOT_PARAM_UAV == IRRootParameterTypeUAV);
static_assert(D3DMTL_RANGE_SRV == IRDescriptorRangeTypeSRV && D3DMTL_RANGE_UAV == IRDescriptorRangeTypeUAV);
static_assert(D3DMTL_RANGE_CBV == IRDescriptorRangeTypeCBV && D3DMTL_RANGE_SAMPLER == IRDescriptorRangeTypeSampler);
static_assert(sizeof(d3dmtl_root_param) == 32 && sizeof(d3dmtl_descriptor_range) == 24);
// D3D12_SHADER_VISIBILITY values are passed through (front end asserts the D3D12 side).
static_assert(IRShaderVisibilityAll == 0 && IRShaderVisibilityVertex == 1 && IRShaderVisibilityPixel == 5 &&
              IRShaderVisibilityMesh == 7);

namespace {

struct Msc {
#define MSC_FN(name) decltype(&::name) name = nullptr;
  MSC_FN(IRCompilerCreate)
  MSC_FN(IRCompilerDestroy)
  MSC_FN(IRCompilerSetMinimumGPUFamily)
  MSC_FN(IRCompilerSetMinimumDeploymentTarget)
  MSC_FN(IRCompilerSetGlobalRootSignature)
  MSC_FN(IRCompilerAllocCompileAndLink)
  MSC_FN(IRObjectCreateFromDXIL)
  MSC_FN(IRObjectDestroy)
  MSC_FN(IRObjectGetMetalIRShaderStage)
  MSC_FN(IRObjectGetMetalLibBinary)
  MSC_FN(IRObjectGetReflection)
  MSC_FN(IRMetalLibBinaryCreate)
  MSC_FN(IRMetalLibBinaryDestroy)
  MSC_FN(IRMetalLibGetBytecodeData)
  MSC_FN(IRShaderReflectionCreate)
  MSC_FN(IRShaderReflectionDestroy)
  MSC_FN(IRShaderReflectionGetEntryPointFunctionName)
  MSC_FN(IRErrorGetCode)
  MSC_FN(IRErrorDestroy)
  MSC_FN(IRRootSignatureCreateFromDescriptor)
  MSC_FN(IRRootSignatureDestroy)
  MSC_FN(IRRootSignatureGetResourceCount)
  MSC_FN(IRRootSignatureGetResourceLocations)
#undef MSC_FN
  bool ok = false;
  std::string error;
};

Msc &msc() {
  static Msc m;
  static std::once_flag once;
  std::call_once(once, [] {
    const char *path = getenv("D3D12MTL_MSC_PATH");
    if (!path) path = "/usr/local/lib/libmetalirconverter.dylib";
    void *lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!lib) {
      m.error = std::string("cannot load Metal Shader Converter (") + path + "): " + dlerror() +
                ". Install it from developer.apple.com/metal/shader-converter.";
      BERR("%s", m.error.c_str());
      return;
    }
    bool all = true;
#define MSC_LOAD(name)                                                                             \
  m.name = reinterpret_cast<decltype(m.name)>(dlsym(lib, #name));                                  \
  if (!m.name) { all = false; m.error += " missing " #name; }
    MSC_LOAD(IRCompilerCreate) MSC_LOAD(IRCompilerDestroy) MSC_LOAD(IRCompilerSetMinimumGPUFamily)
    MSC_LOAD(IRCompilerSetMinimumDeploymentTarget) MSC_LOAD(IRCompilerSetGlobalRootSignature)
    MSC_LOAD(IRCompilerAllocCompileAndLink) MSC_LOAD(IRObjectCreateFromDXIL) MSC_LOAD(IRObjectDestroy)
    MSC_LOAD(IRObjectGetMetalIRShaderStage) MSC_LOAD(IRObjectGetMetalLibBinary) MSC_LOAD(IRObjectGetReflection)
    MSC_LOAD(IRMetalLibBinaryCreate) MSC_LOAD(IRMetalLibBinaryDestroy) MSC_LOAD(IRMetalLibGetBytecodeData)
    MSC_LOAD(IRShaderReflectionCreate) MSC_LOAD(IRShaderReflectionDestroy)
    MSC_LOAD(IRShaderReflectionGetEntryPointFunctionName) MSC_LOAD(IRErrorGetCode) MSC_LOAD(IRErrorDestroy)
    MSC_LOAD(IRRootSignatureCreateFromDescriptor) MSC_LOAD(IRRootSignatureDestroy)
    MSC_LOAD(IRRootSignatureGetResourceCount) MSC_LOAD(IRRootSignatureGetResourceLocations)
#undef MSC_LOAD
    if (!all) {
      m.error = "Metal Shader Converter at " + std::string(path) + " lacks symbols:" + m.error;
      BERR("%s", m.error.c_str());
      return;
    }
    m.ok = true;
    BLOG("Metal Shader Converter loaded from %s", path);
  });
  return m;
}

void set_error(char *out, size_t n, const std::string &s) {
  snprintf(out, n, "%s", s.c_str());
  BERR("%s", s.c_str());
}

} // namespace

struct RootSignature {
  IRRootSignature *ir = nullptr;
  ~RootSignature() { if (ir) msc().IRRootSignatureDestroy(ir); }
};

uint32_t rootsig_create(d3dmtl_rootsig_create *a) {
  Msc &m = msc();
  if (!m.ok) return D3DMTL_E_FAIL;
  if (a->num_params > D3DMTL_MAX_ROOT_PARAMS) return D3DMTL_E_INVALIDARG;
  if (a->num_static_samplers) {
    BERR("static samplers are not implemented yet (M2)");
    return D3DMTL_E_INVALIDARG;
  }
  auto *params = reinterpret_cast<const d3dmtl_root_param *>((uintptr_t)a->params);
  std::vector<IRRootParameter1> ir(a->num_params);
  std::vector<std::vector<IRDescriptorRange1>> ranges(a->num_params);
  for (uint32_t i = 0; i < a->num_params; i++) {
    const d3dmtl_root_param &p = params[i];
    IRRootParameter1 &q = ir[i];
    memset(&q, 0, sizeof(q));
    q.ParameterType = (IRRootParameterType)p.type;
    q.ShaderVisibility = (IRShaderVisibility)p.visibility;
    switch (p.type) {
    case D3DMTL_ROOT_PARAM_TABLE: {
      auto *r = reinterpret_cast<const d3dmtl_descriptor_range *>((uintptr_t)p.ranges);
      for (uint32_t j = 0; j < p.num_ranges; j++)
        ranges[i].push_back({(IRDescriptorRangeType)r[j].type, r[j].num_descriptors, r[j].base_register,
                             r[j].register_space, (IRDescriptorRangeFlags)r[j].flags, r[j].offset_from_table_start});
      q.DescriptorTable.NumDescriptorRanges = p.num_ranges;
      q.DescriptorTable.pDescriptorRanges = ranges[i].data();
      break;
    }
    case D3DMTL_ROOT_PARAM_CONSTANTS:
      q.Constants = {p.shader_register, p.register_space, p.num_32bit_values};
      break;
    default:
      q.Descriptor = {p.shader_register, p.register_space, IRRootDescriptorFlagNone};
      break;
    }
  }
  IRVersionedRootSignatureDescriptor desc;
  memset(&desc, 0, sizeof(desc));
  desc.version = IRRootSignatureVersion_1_1;
  desc.desc_1_1.NumParameters = a->num_params;
  desc.desc_1_1.pParameters = ir.data();
  desc.desc_1_1.Flags = (IRRootSignatureFlags)a->flags;

  IRError *err = nullptr;
  IRRootSignature *rs = m.IRRootSignatureCreateFromDescriptor(&desc, &err);
  if (!rs) {
    BERR("IRRootSignatureCreateFromDescriptor failed (code %u)", err ? m.IRErrorGetCode(err) : 0);
    if (err) m.IRErrorDestroy(err);
    return D3DMTL_E_INVALIDARG;
  }
  // MSC reports one top-level entry per root parameter, in parameter order (verified with
  // tools/m0/msc_smoke.c). Anything else means our offset mapping would be wrong: refuse.
  size_t n = m.IRRootSignatureGetResourceCount(rs);
  if (n != a->num_params) {
    BERR("root signature: MSC reports %zu top-level entries for %u parameters", n, a->num_params);
    m.IRRootSignatureDestroy(rs);
    return D3DMTL_E_FAIL;
  }
  std::vector<IRResourceLocation> locs(n);
  if (n) m.IRRootSignatureGetResourceLocations(rs, locs.data());
  uint32_t end = 0;
  for (size_t i = 0; i < n; i++) {
    a->param_offset[i] = locs[i].topLevelOffset;
    end = std::max<uint32_t>(end, locs[i].topLevelOffset + (uint32_t)locs[i].sizeBytes);
  }
  a->top_level_size = end;
  auto *R = new RootSignature;
  R->ir = rs;
  a->rootsig = (d3dmtl_handle)(uintptr_t)R;
  return D3DMTL_OK;
}

uint32_t rootsig_destroy(d3dmtl_handle_arg *a) {
  delete reinterpret_cast<RootSignature *>((uintptr_t)a->handle);
  return D3DMTL_OK;
}

namespace {

// DXIL -> metallib -> MTLLibrary, with the function name MSC gave the entry point.
bool convert(Device *d, RootSignature *rs, const void *dxil, size_t size, IRShaderStage want, id<MTLLibrary> *lib,
             NSString **fn, std::string &error) {
  Msc &m = msc();
  std::unique_ptr<IRCompiler, void (*)(IRCompiler *)> c(m.IRCompilerCreate(), m.IRCompilerDestroy);
  m.IRCompilerSetMinimumGPUFamily(c.get(), (IRGPUFamily)(1000 + std::max<uint32_t>(d->apple_family, 7)));
  m.IRCompilerSetMinimumDeploymentTarget(c.get(), IROperatingSystem_macOS, "26.0.0");
  if (rs) m.IRCompilerSetGlobalRootSignature(c.get(), rs->ir);

  IRObject *in = m.IRObjectCreateFromDXIL((const uint8_t *)dxil, size, IRBytecodeOwnershipNone);
  if (!in) { error = "not a DXIL container"; return false; }
  IRError *err = nullptr;
  IRObject *out = m.IRCompilerAllocCompileAndLink(c.get(), nullptr, in, &err);
  m.IRObjectDestroy(in);
  if (!out) {
    error = "Metal Shader Converter failed (error code " + std::to_string(err ? m.IRErrorGetCode(err) : 0) + ")";
    if (err) m.IRErrorDestroy(err);
    return false;
  }
  IRShaderStage stage = m.IRObjectGetMetalIRShaderStage(out);
  if (stage != want) {
    error = "shader stage " + std::to_string(stage) + " where " + std::to_string(want) + " was expected";
    m.IRObjectDestroy(out);
    return false;
  }
  IRMetalLibBinary *bin = m.IRMetalLibBinaryCreate();
  m.IRObjectGetMetalLibBinary(out, stage, bin);
  dispatch_data_t data = m.IRMetalLibGetBytecodeData(bin);
  IRShaderReflection *refl = m.IRShaderReflectionCreate();
  m.IRObjectGetReflection(out, stage, refl);
  *fn = @(m.IRShaderReflectionGetEntryPointFunctionName(refl));
  m.IRShaderReflectionDestroy(refl);

  NSError *nserr = nil;
  *lib = [d->mtl newLibraryWithData:data error:&nserr];
  m.IRMetalLibBinaryDestroy(bin);
  m.IRObjectDestroy(out);
  if (!*lib) {
    error = std::string("newLibraryWithData: ") + nserr.localizedDescription.UTF8String;
    return false;
  }
  return true;
}

MTLColorWriteMask write_mask(uint32_t d3d) {
  MTLColorWriteMask m = MTLColorWriteMaskNone;
  if (d3d & 1) m |= MTLColorWriteMaskRed;
  if (d3d & 2) m |= MTLColorWriteMaskGreen;
  if (d3d & 4) m |= MTLColorWriteMaskBlue;
  if (d3d & 8) m |= MTLColorWriteMaskAlpha;
  return m;
}

} // namespace

uint32_t pso_create_graphics(d3dmtl_graphics_pso_create *a) {
  Msc &m = msc();
  if (!m.ok) { set_error(a->error, sizeof(a->error), m.error); return D3DMTL_E_FAIL; }
  Device *d = dev(a->device);
  auto *rs = reinterpret_cast<RootSignature *>((uintptr_t)a->rootsig);
  std::string error;

  id<MTLLibrary> vsLib = nil, psLib = nil;
  NSString *vsName = nil, *psName = nil;
  if (!convert(d, rs, (const void *)(uintptr_t)a->vs, a->vs_size, IRShaderStageVertex, &vsLib, &vsName, error)) {
    set_error(a->error, sizeof(a->error), "vertex shader: " + error);
    return D3DMTL_E_INVALIDARG;
  }
  if (a->ps && !convert(d, rs, (const void *)(uintptr_t)a->ps, a->ps_size, IRShaderStageFragment, &psLib, &psName, error)) {
    set_error(a->error, sizeof(a->error), "pixel shader: " + error);
    return D3DMTL_E_INVALIDARG;
  }

  MTL4RenderPipelineDescriptor *rpd = [MTL4RenderPipelineDescriptor new];
  MTL4LibraryFunctionDescriptor *vf = [MTL4LibraryFunctionDescriptor new];
  vf.library = vsLib;
  vf.name = vsName;
  rpd.vertexFunctionDescriptor = vf;
  if (psLib) {
    MTL4LibraryFunctionDescriptor *ff = [MTL4LibraryFunctionDescriptor new];
    ff.library = psLib;
    ff.name = psName;
    rpd.fragmentFunctionDescriptor = ff;
  }
  for (uint32_t i = 0; i < a->num_rts && i < D3DMTL_MAX_RTS; i++) {
    rpd.colorAttachments[i].pixelFormat = (MTLPixelFormat)a->rt_format[i];
    rpd.colorAttachments[i].writeMask = write_mask(a->rt_write_mask[i]);
  }
  rpd.rasterSampleCount = a->sample_count ? a->sample_count : 1;
  rpd.inputPrimitiveTopology = (MTLPrimitiveTopologyClass)a->topology_class;

  NSError *nserr = nil;
  id<MTLRenderPipelineState> pso = [d->compiler newRenderPipelineStateWithDescriptor:rpd compilerTaskOptions:nil error:&nserr];
  if (!pso) {
    set_error(a->error, sizeof(a->error), std::string("render pipeline: ") + nserr.localizedDescription.UTF8String);
    return D3DMTL_E_INVALIDARG;
  }
  auto *P = new GraphicsPipeline;
  P->pso = pso;
  a->pso = (d3dmtl_handle)(uintptr_t)P;
  BLOG("graphics PSO: vs %s, ps %s", vsName.UTF8String, psName ? psName.UTF8String : "(none)");
  return D3DMTL_OK;
}

uint32_t pso_destroy(d3dmtl_handle_arg *a) {
  delete reinterpret_cast<GraphicsPipeline *>((uintptr_t)a->handle);
  return D3DMTL_OK;
}

} // namespace d3d12mtl::backend
