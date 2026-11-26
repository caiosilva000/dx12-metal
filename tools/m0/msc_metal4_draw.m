// M1 prep: HLSL -> DXC -> DXIL -> Metal Shader Converter -> metallib -> drawn with the Metal 4 API.
// Proves the binding model the backend will use for draws:
//   top-level argument buffer (MSC layout)  -> MTL4ArgumentTable index 2 (kIRArgumentBufferBindPoint)
//   draw params / uniforms (MSC runtime)    -> indices 4 and 5, from a GPU buffer (no setVertexBytes in Metal 4)
//
// Build: clang -fobjc-arc -framework Metal -framework Foundation msc_metal4_draw.m -o msc_metal4_draw
// Run:   msc_metal4_draw <vs.metallib> <ps.metallib>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

// Layouts from metal_irconverter_runtime.h (4.0.3)
typedef struct { uint64_t gpuVA, textureViewID, metadata; } IRDescriptorTableEntry;
typedef struct { uint32_t vertexCountPerInstance, instanceCount, startVertexLocation, startInstanceLocation; } IRRuntimeDrawArgument;
enum { kTopLevelAB = 2, kDrawArgs = 4, kUniforms = 5 };

#define CHECK(x, msg) do { if (!(x)) { fprintf(stderr, "FAIL: %s %s\n", msg, err ? err.localizedDescription.UTF8String : ""); return 1; } } while (0)

static id<MTLFunction> only_function(id<MTLLibrary> lib) { return [lib newFunctionWithName:lib.functionNames.firstObject]; }

int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc < 3) { fprintf(stderr, "usage: %s vs.metallib ps.metallib\n", argv[0]); return 2; }
    NSError *err = nil;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    id<MTLLibrary> vsLib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&err];
    CHECK(vsLib, "load vs metallib");
    id<MTLLibrary> psLib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[2])] error:&err];
    CHECK(psLib, "load ps metallib");
    printf("ok  : metallibs loaded, functions %s / %s\n", vsLib.functionNames.firstObject.UTF8String,
           psLib.functionNames.firstObject.UTF8String);
    (void)only_function;

    id<MTL4Compiler> compiler = [dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&err];
    MTL4RenderPipelineDescriptor *rpd = [MTL4RenderPipelineDescriptor new];
    MTL4LibraryFunctionDescriptor *vf = [MTL4LibraryFunctionDescriptor new];
    vf.library = vsLib; vf.name = vsLib.functionNames.firstObject;
    MTL4LibraryFunctionDescriptor *ff = [MTL4LibraryFunctionDescriptor new];
    ff.library = psLib; ff.name = psLib.functionNames.firstObject;
    rpd.vertexFunctionDescriptor = vf;
    rpd.fragmentFunctionDescriptor = ff;
    rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> pso = [compiler newRenderPipelineStateWithDescriptor:rpd compilerTaskOptions:nil error:&err];
    CHECK(pso, "Metal 4 render PSO from MSC metallibs");
    printf("ok  : MTL4Compiler render pipeline from converted DXIL\n");

    // b0: the tint constant buffer, referenced from the top-level AB through a descriptor entry
    const float tint[4] = {0.25f, 0.5f, 1.0f, 1.0f};
    id<MTLBuffer> cb = [dev newBufferWithBytes:tint length:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> tlab = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
    IRDescriptorTableEntry *e = (IRDescriptorTableEntry *)tlab.contents;
    e->gpuVA = cb.gpuAddress;
    e->textureViewID = 0;
    e->metadata = 256; // buffer size in the low 32 bits (kIRBufSizeOffset/Mask)
    // draw params and "non-indexed" uniform, what IRRuntimeDrawPrimitives passes with setVertexBytes
    id<MTLBuffer> drawArgs = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
    *(IRRuntimeDrawArgument *)drawArgs.contents = (IRRuntimeDrawArgument){3, 1, 0, 0};
    id<MTLBuffer> uniforms = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    *(uint16_t *)uniforms.contents = 0; // kIRNonIndexedDraw

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModeShared;
    id<MTLTexture> rt = [dev newTextureWithDescriptor:td];

    id<MTLResidencySet> rs = [dev newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&err];
    for (id<MTLAllocation> a in @[ cb, tlab, drawArgs, uniforms, rt ]) [rs addAllocation:a];
    [rs commit];

    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
    atd.maxBufferBindCount = 8;
    id<MTL4ArgumentTable> at = [dev newArgumentTableWithDescriptor:atd error:&err];
    CHECK(at, "argument table");
    [at setAddress:tlab.gpuAddress atIndex:kTopLevelAB];
    [at setAddress:drawArgs.gpuAddress atIndex:kDrawArgs];
    [at setAddress:uniforms.gpuAddress atIndex:kUniforms];

    id<MTL4CommandQueue> q = [dev newMTL4CommandQueue];
    [q addResidencySet:rs];
    id<MTL4CommandAllocator> alloc = [dev newCommandAllocator];
    id<MTL4CommandBuffer> cmd = [dev newCommandBuffer];
    [cmd beginCommandBufferWithAllocator:alloc];
    MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
    pass.colorAttachments[0].texture = rt;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    id<MTL4RenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:pass];
    [enc setRenderPipelineState:pso];
    [enc setArgumentTable:at atStages:MTLRenderStageVertex | MTLRenderStageFragment];
    [enc setViewport:(MTLViewport){0, 0, 64, 64, 0, 1}];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    [cmd endCommandBuffer];
    id<MTLSharedEvent> ev = [dev newSharedEvent];
    id<MTL4CommandBuffer> cbs[] = {cmd};
    [q commit:cbs count:1];
    [q signalEvent:ev value:1];
    CHECK([ev waitUntilSignaledValue:1 timeoutMS:5000], "GPU completion");

    // The triangle covers the viewport: every pixel must be the tint colour.
    const uint8_t want[4] = {64, 128, 255, 255};
    int bad = 0;
    uint8_t px[64 * 64 * 4];
    [rt getBytes:px bytesPerRow:64 * 4 fromRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0];
    for (int i = 0; i < 64 * 64; i++)
      for (int c = 0; c < 4; c++)
        if (abs(px[i * 4 + c] - want[c]) > 1) bad++;
    printf("%s: draw through MSC binding model, pixel 0 = %u,%u,%u,%u (want 64,128,255,255), %d bad channels\n",
           bad ? "FAIL" : "ok  ", px[0], px[1], px[2], px[3], bad);
    return bad ? 1 : 0;
  }
}
