// M0: Metal 4 end-to-end smoke test (Command Line Tools only, no `metal` compiler).
// Exercises the exact path the D3D12 backend will use:
//   MTL4Compiler (runtime MSL) -> compute PSO -> MTL4ArgumentTable (GPU addresses)
//   -> MTLResidencySet -> MTL4CommandAllocator/CommandBuffer -> MTL4CommandQueue commit
//   -> MTLSharedEvent CPU wait. Also a render pass to an offscreen texture.
// Build: clang -fobjc-arc -framework Metal -framework Foundation mtl4_smoke.m -o mtl4_smoke
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *kSrc = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void fill(device uint *out [[buffer(0)]], uint id [[thread_position_in_grid]]) { out[id] = id * 3u + 1u; }\n"
"struct V { float4 pos [[position]]; float4 col; };\n"
"vertex V vs(uint vid [[vertex_id]]) {\n"
"  float2 p[3] = { float2(0, 0.5), float2(-0.5, -0.5), float2(0.5, -0.5) };\n"
"  float4 c[3] = { float4(1,0,0,1), float4(0,1,0,1), float4(0,0,1,1) };\n"
"  V v; v.pos = float4(p[vid], 0, 1); v.col = c[vid]; return v; }\n"
"fragment float4 fs(V in [[stage_in]]) { return in.col; }\n";

#define CHECK(x, msg) do { if (!(x)) { fprintf(stderr, "FAIL: %s %s\n", msg, err ? err.localizedDescription.UTF8String : ""); return 1; } } while (0)

int main(void) {
  @autoreleasepool {
    NSError *err = nil;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    CHECK(dev, "device");
    CHECK([dev supportsFamily:MTLGPUFamilyMetal4], "MTLGPUFamilyMetal4");

    id<MTL4Compiler> compiler = [dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&err];
    CHECK(compiler, "newCompiler");
    MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
    ld.source = kSrc;
    NSDate *t0 = [NSDate date];
    id<MTLLibrary> lib = [compiler newLibraryWithDescriptor:ld error:&err];
    CHECK(lib, "MSL runtime compile");
    printf("MSL runtime compile via MTL4Compiler: ok (%.1f ms)\n", -[t0 timeIntervalSinceNow] * 1000);

    // ---- compute ----
    MTL4LibraryFunctionDescriptor *fd = [MTL4LibraryFunctionDescriptor new];
    fd.library = lib; fd.name = @"fill";
    MTL4ComputePipelineDescriptor *cpd = [MTL4ComputePipelineDescriptor new];
    cpd.computeFunctionDescriptor = fd;
    id<MTLComputePipelineState> cps = [compiler newComputePipelineStateWithDescriptor:cpd compilerTaskOptions:nil error:&err];
    CHECK(cps, "compute PSO");

    const NSUInteger N = 1 << 16;
    id<MTLBuffer> buf = [dev newBufferWithLength:N * 4 options:MTLResourceStorageModeShared];
    MTLResidencySetDescriptor *rsd = [MTLResidencySetDescriptor new];
    id<MTLResidencySet> rs = [dev newResidencySetWithDescriptor:rsd error:&err];
    CHECK(rs, "residency set");

    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
    atd.maxBufferBindCount = 8;
    id<MTL4ArgumentTable> at = [dev newArgumentTableWithDescriptor:atd error:&err];
    CHECK(at, "argument table");
    [at setAddress:buf.gpuAddress atIndex:0];

    // ---- render target ----
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModeShared;
    id<MTLTexture> rt = [dev newTextureWithDescriptor:td];
    [rs addAllocation:buf]; [rs addAllocation:rt]; [rs commit];

    MTL4RenderPipelineDescriptor *rpd = [MTL4RenderPipelineDescriptor new];
    MTL4LibraryFunctionDescriptor *vfd = [MTL4LibraryFunctionDescriptor new]; vfd.library = lib; vfd.name = @"vs";
    MTL4LibraryFunctionDescriptor *ffd = [MTL4LibraryFunctionDescriptor new]; ffd.library = lib; ffd.name = @"fs";
    rpd.vertexFunctionDescriptor = vfd; rpd.fragmentFunctionDescriptor = ffd;
    rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> rps = [compiler newRenderPipelineStateWithDescriptor:rpd compilerTaskOptions:nil error:&err];
    CHECK(rps, "render PSO");

    id<MTL4CommandQueue> q = [dev newMTL4CommandQueue];
    CHECK(q, "MTL4CommandQueue");
    [q addResidencySet:rs];
    id<MTL4CommandAllocator> alloc = [dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [dev newCommandBuffer];
    [cb beginCommandBufferWithAllocator:alloc];

    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:cps];
    [ce setArgumentTable:at];
    [ce dispatchThreads:MTLSizeMake(N, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [ce endEncoding];

    MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
    pass.colorAttachments[0].texture = rt;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:pass];
    [re setRenderPipelineState:rps];
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [re endEncoding];
    [cb endCommandBuffer];

    id<MTLSharedEvent> ev = [dev newSharedEvent];
    id<MTL4CommandBuffer> cbs[] = { cb };
    t0 = [NSDate date];
    [q commit:cbs count:1];
    [q signalEvent:ev value:1];
    BOOL done = [ev waitUntilSignaledValue:1 timeoutMS:5000];
    CHECK(done, "GPU completion (shared event)");
    printf("MTL4 queue submit + shared-event wait: ok (%.2f ms)\n", -[t0 timeIntervalSinceNow] * 1000);

    uint32_t *p = (uint32_t *)buf.contents;
    NSUInteger bad = 0;
    for (NSUInteger i = 0; i < N; i++) if (p[i] != i * 3 + 1) bad++;
    printf("compute via argument table: %s (%lu/%lu correct)\n", bad ? "FAIL" : "ok", (unsigned long)(N - bad), (unsigned long)N);

    uint8_t px[4];
    [rt getBytes:px bytesPerRow:64 * 4 fromRegion:MTLRegionMake2D(32, 32, 1, 1) mipmapLevel:0];
    uint8_t corner[4];
    [rt getBytes:corner bytesPerRow:64 * 4 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
    BOOL triOk = (px[0] + px[1] + px[2]) > 100 && corner[0] == 0 && corner[1] == 0 && corner[2] == 0;
    printf("render triangle: %s (center rgba=%u,%u,%u,%u corner=%u,%u,%u)\n", triOk ? "ok" : "FAIL",
           px[0], px[1], px[2], px[3], corner[0], corner[1], corner[2]);
    return (bad || !triOk) ? 1 : 0;
  }
}
