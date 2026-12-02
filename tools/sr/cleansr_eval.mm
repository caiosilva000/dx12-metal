// cleansr_eval <dir with NN.mfx.ppm / NN.gt.ppm> [strength=0.8] [metal file] : PSNR of MetalFX alone and of MetalFX + CleanSR
// against the native frames, and GPU time per frame. Colour in linear light (sRGB decoded), as in the game's HDR buffer.
#import <Metal/Metal.h>
#include <cmath>
#include <cstdio>
#include <string>
#include <vector>
#include <filesystem>
#include <algorithm>
struct Params { float strength, mvx, mvy; uint32_t mvw, mvh; float omx, omy; float crisp, edge, clean; uint32_t pad[2]; };
static std::vector<uint8_t> ppm(const char *p, int &w, int &h) { FILE *f = fopen(p, "rb"); fscanf(f, "P6 %d %d 255", &w, &h); fgetc(f);
  std::vector<uint8_t> d((size_t)w * h * 3); fread(d.data(), 1, d.size(), f); fclose(f); return d; }
static float dec(float v) { return v <= .04045f ? v / 12.92f : powf((v + .055f) / 1.055f, 2.4f); }
static float enc(float v) { v = fminf(fmaxf(v, 0.f), 1.f); return v <= .0031308f ? v * 12.92f : 1.055f * powf(v, 1 / 2.4f) - .055f; }
int main(int argc, char **argv) { @autoreleasepool {
  std::string dir = argv[1]; float strength = argc > 2 ? atof(argv[2]) : .8f;
  std::string metal = argc > 3 ? argv[3] : std::string(getenv("HOME")) + "/projects/protium-release/testkit/sr/cleansr.metal";
  id<MTLDevice> dev = MTLCreateSystemDefaultDevice(); id<MTLCommandQueue> q = [dev newCommandQueue];
  NSError *e = nil; NSString *src = [NSString stringWithContentsOfFile:@(metal.c_str()) encoding:NSUTF8StringEncoding error:nil];
  id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&e]; if (!lib) { printf("compile: %s\n", e.localizedDescription.UTF8String); return 1; }
  id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@(getenv("KERNEL") ? getenv("KERNEL") : "dxm_clean_sr_v3")] error:&e];
  NSData *wd = [NSData dataWithContentsOfFile:@(getenv("WEIGHTS") ? getenv("WEIGHTS") : (std::string(getenv("HOME")) + "/projects/protium-release/testkit/sr/cleansr_weights.bin").c_str())];
  id<MTLBuffer> wb = [dev newBufferWithBytes:wd.bytes length:wd.length options:0];
  std::vector<std::string> files; for (auto &de : std::filesystem::directory_iterator(dir)) { auto p = de.path().string(); if (p.size() > 8 && p.substr(p.size() - 8) == ".mfx.ppm") files.push_back(p); }
  std::sort(files.begin(), files.end());
  double se_m = 0, se_c = 0, n = 0, gpu = 0; int frames = 0;
  for (size_t k = 0; k < files.size(); k++) {
    std::string mp = files[k], gp = mp.substr(0, mp.size() - 8) + ".gt.ppm";
    int W, H, W2, H2; auto m = ppm(mp.c_str(), W, H); auto gt = ppm(gp.c_str(), W2, H2);
    std::vector<__fp16> in((size_t)W * H * 4);
    for (size_t i = 0; i < (size_t)W * H; i++) { for (int c = 0; c < 3; c++) in[i * 4 + c] = dec(m[i * 3 + c] / 255.f); in[i * 4 + 3] = 1; }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:W height:H mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite; td.storageMode = MTLStorageModeShared;
    id<MTLTexture> ti = [dev newTextureWithDescriptor:td], to = [dev newTextureWithDescriptor:td];
    MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float width:W height:H mipmapped:NO];
    dd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite; id<MTLTexture> tdlt = [dev newTextureWithDescriptor:dd];
    [ti replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:in.data() bytesPerRow:W * 8];
    // optional per-pixel motion (output px) for v6: <base>.mv.f16, W x H x 2 fp16
    std::string mvp = mp.substr(0, mp.size() - 8) + ".mv.f16"; bool has_mv = std::filesystem::exists(mvp);
    MTLTextureDescriptor *md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG32Float width:W height:H mipmapped:NO];
    md.usage = MTLTextureUsageShaderRead; md.storageMode = MTLStorageModeShared; id<MTLTexture> tmv = [dev newTextureWithDescriptor:md];
    if (has_mv) { std::vector<__fp16> h16((size_t)W * H * 2); FILE *f = fopen(mvp.c_str(), "rb"); fread(h16.data(), 2, h16.size(), f); fclose(f);
      std::vector<float> f32(h16.begin(), h16.end()); [tmv replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:f32.data() bytesPerRow:W * 8]; }
    Params p = {strength, 1, 1, has_mv || getenv("MV_ALWAYS") ? (uint32_t)W : 0u, (uint32_t)H, 1, 1, getenv("CRISP") ? (float)atof(getenv("CRISP")) : 1.0f, getenv("EDGE") ? (float)atof(getenv("EDGE")) : 0.0f, getenv("CLEAN") ? (float)atof(getenv("CLEAN")) : 0.0f, {0, 0}};
    for (int rep = 0; rep < 3; rep++) {
      id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
      [ce setComputePipelineState:pso]; [ce setTexture:ti atIndex:0]; [ce setTexture:to atIndex:1]; [ce setTexture:tdlt atIndex:2]; [ce setTexture:tmv atIndex:3];
      [ce setBuffer:wb offset:0 atIndex:0]; [ce setBytes:&p length:sizeof(p) atIndex:1];
      [ce dispatchThreadgroups:MTLSizeMake((W + 15) / 16, (H + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
      [ce endEncoding]; [cb commit]; [cb waitUntilCompleted]; if (rep == 2) { gpu += (cb.GPUEndTime - cb.GPUStartTime) * 1000; }
    }
    std::vector<__fp16> out((size_t)W * H * 4); [to getBytes:out.data() bytesPerRow:W * 8 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    if (getenv("DUMPDIR")) { std::string b = mp.substr(mp.rfind('/') + 1); b = b.substr(0, b.size() - 8);
      FILE *f = fopen((std::string(getenv("DUMPDIR")) + "/" + b + ".out.f16").c_str(), "wb"); fwrite(out.data(), 2, out.size(), f); fclose(f); }
    if (getenv("DUMP") && k == 0) { FILE *f = fopen(getenv("DUMP"), "wb"); fprintf(f, "P6\n%d %d\n255\n", W, H);
      for (size_t i = 0; i < (size_t)W * H; i++) for (int c = 0; c < 3; c++) fputc((int)lroundf(enc(out[i * 4 + c]) * 255), f); fclose(f); }
    for (size_t i = 0; i < (size_t)W * H; i++) for (int c = 0; c < 3; c++) {
      float t = gt[i * 3 + c], a = m[i * 3 + c], b = enc(out[i * 4 + c]) * 255; se_m += (a - t) * (a - t); se_c += (b - t) * (b - t); n++; }
    frames++;
  }
  printf("strength %.2f: MetalFX %.3f dB, +CleanSR %.3f dB (%+.3f), %.2f ms/frame GPU, %d frames\n", strength,
         10 * log10(65025 / (se_m / n)), 10 * log10(65025 / (se_c / n)), 10 * log10(se_m / se_c), gpu / frames, frames);
} return 0; }
