// cleansr_eval <dir with NN.mfx.ppm / NN.gt.ppm> [strength=1] [metalfx_cnn.inc] : PSNR of MetalFX alone and of MetalFX +
// DXM-SR (KERNEL=dxm_clean_sr_v5 default, or dxm_clean_sr_v4) against the native frames, and GPU time per frame.
// Colour in linear light (sRGB decoded), as in the game's HDR buffer. The kernels are read from the backend's
// src/backend/metalfx_cnn.inc; WEIGHTS=<export5.py .bin> (v5). CRISP (default 0.5), DUMPDIR / DUMP write the outputs.
#import <Metal/Metal.h>
#include <cmath>
#include <cstdio>
#include <string>
#include <vector>
#include <filesystem>
#include <algorithm>
struct Params { float strength, crisp; uint32_t pad[2]; };
static std::vector<uint8_t> ppm(const char *p, int &w, int &h) { FILE *f = fopen(p, "rb"); fscanf(f, "P6 %d %d 255", &w, &h); fgetc(f);
  std::vector<uint8_t> d((size_t)w * h * 3); fread(d.data(), 1, d.size(), f); fclose(f); return d; }
static float dec(float v) { return v <= .04045f ? v / 12.92f : powf((v + .055f) / 1.055f, 2.4f); }
static float enc(float v) { v = fminf(fmaxf(v, 0.f), 1.f); return v <= .0031308f ? v * 12.92f : 1.055f * powf(v, 1 / 2.4f) - .055f; }
int main(int argc, char **argv) { @autoreleasepool {
  std::string dir = argv[1]; float strength = argc > 2 ? atof(argv[2]) : 1.f;
  std::string inc = argc > 3 ? argv[3] : std::string(getenv("HOME")) + "/dx12-metal/src/backend/metalfx_cnn.inc";
  id<MTLDevice> dev = MTLCreateSystemDefaultDevice(); id<MTLCommandQueue> q = [dev newCommandQueue];
  NSError *e = nil; NSString *all = [NSString stringWithContentsOfFile:@(inc.c_str()) encoding:NSUTF8StringEncoding error:nil];
  NSRange a = [all rangeOfString:@"@R\"("], b = [all rangeOfString:@")\";" options:NSBackwardsSearch];
  if (!all || a.location == NSNotFound || b.location == NSNotFound) { printf("no kernel source in %s\n", inc.c_str()); return 1; }
  NSString *src = [all substringWithRange:NSMakeRange(a.location + a.length, b.location - a.location - a.length)];
  id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&e]; if (!lib) { printf("compile: %s\n", e.localizedDescription.UTF8String); return 1; }
  id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@(getenv("KERNEL") ? getenv("KERNEL") : "dxm_clean_sr_v5")] error:&e];
  NSData *wd = getenv("WEIGHTS") ? [NSData dataWithContentsOfFile:@(getenv("WEIGHTS"))] : nil;
  if (!wd) wd = [NSMutableData dataWithLength:1024]; // v4 reads no weights
  id<MTLBuffer> wb = [dev newBufferWithBytes:wd.bytes length:wd.length options:0];
  std::vector<std::string> files; for (auto &de : std::filesystem::directory_iterator(dir)) { auto p = de.path().string(); if (p.size() > 8 && p.substr(p.size() - 8) == ".mfx.ppm") files.push_back(p); }
  std::sort(files.begin(), files.end());
  double se_m = 0, se_c = 0, n = 0, gpu = 0; int frames = 0;
  double ov_m = 0, ov_c = 0, halo_m = 0, halo_c = 0, np = 0; // overshoot past the native frame's 3x3 luma range (halos)
  for (size_t k = 0; k < files.size(); k++) {
    std::string mp = files[k], gp = mp.substr(0, mp.size() - 8) + ".gt.ppm";
    int W, H, W2, H2; auto m = ppm(mp.c_str(), W, H); auto gt = ppm(gp.c_str(), W2, H2);
    std::vector<__fp16> in((size_t)W * H * 4);
    for (size_t i = 0; i < (size_t)W * H; i++) { for (int c = 0; c < 3; c++) in[i * 4 + c] = dec(m[i * 3 + c] / 255.f); in[i * 4 + 3] = 1; }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:W height:H mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite; td.storageMode = MTLStorageModeShared;
    id<MTLTexture> ti = [dev newTextureWithDescriptor:td], to = [dev newTextureWithDescriptor:td];
    [ti replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:in.data() bytesPerRow:W * 8];
    Params p = {strength, getenv("CRISP") ? (float)atof(getenv("CRISP")) : 0.5f, {0, 0}};
    for (int rep = 0; rep < 3; rep++) {
      id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
      [ce setComputePipelineState:pso]; [ce setTexture:ti atIndex:0]; [ce setTexture:to atIndex:1];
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
    { // halos: sRGB luma (r + 2g + b) / 4 beyond the native 3x3 min/max
      auto L = [&](auto get, int x, int y) { return 0.25f * (get(x, y, 0) + 2 * get(x, y, 1) + get(x, y, 2)); };
      auto g_ = [&](int x, int y, int c) { return (float)gt[((size_t)y * W + x) * 3 + c]; };
      auto m_ = [&](int x, int y, int c) { return (float)m[((size_t)y * W + x) * 3 + c]; };
      auto o_ = [&](int x, int y, int c) { return enc(out[((size_t)y * W + x) * 4 + c]) * 255; };
      for (int y = 1; y < H - 1; y++) for (int x = 1; x < W - 1; x++) {
        float lo = 1e9f, hi = -1e9f;
        for (int dy = -1; dy <= 1; dy++) for (int dx = -1; dx <= 1; dx++) { float v = L(g_, x + dx, y + dy); lo = std::min(lo, v); hi = std::max(hi, v); }
        float a = L(m_, x, y), b = L(o_, x, y);
        float oa = std::max(0.f, a - hi) + std::max(0.f, lo - a), ob = std::max(0.f, b - hi) + std::max(0.f, lo - b);
        ov_m += oa; ov_c += ob; halo_m += oa > 8; halo_c += ob > 8; np++;
      }
    }
    frames++;
  }
  printf("strength %.2f: MetalFX %.3f dB, +DXM-SR %.3f dB (%+.3f), %.2f ms/frame GPU, %d frames\n", strength,
         10 * log10(65025 / (se_m / n)), 10 * log10(65025 / (se_c / n)), 10 * log10(se_m / se_c), gpu / frames, frames);
  printf("halos (luma past the native 3x3 range): MetalFX %.3f levels/px, %.3f %% of pixels > 8; +DXM-SR %.3f, %.3f %%\n",
         ov_m / np, 100 * halo_m / np, ov_c / np, 100 * halo_c / np);
} return 0; }
