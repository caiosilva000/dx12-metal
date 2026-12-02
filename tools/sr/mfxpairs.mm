// mfxpairs in.ppm out.ppm [scale=0.588] [frames=16]: the native frame rendered at `scale` with Halton jitter
// (point samples, as a game renders), accumulated by MetalFX's temporal scaler with zero motion: what MetalFX
// would output for that (static) view. Pairs with in.ppm for training.
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#include <cmath>
#include <cstdio>
#include <vector>
static std::vector<uint8_t> ppm(const char *p, int &w, int &h) {
  FILE *f = fopen(p, "rb"); fscanf(f, "P6 %d %d 255", &w, &h); fgetc(f);
  std::vector<uint8_t> d((size_t)w * h * 3); fread(d.data(), 1, d.size(), f); fclose(f); return d;
}
static float halton(int i, int b) { float f = 1, r = 0; while (i > 0) { f /= b; r += f * (i % b); i /= b; } return r; }
int main(int argc, char **argv) { @autoreleasepool {
  int W, H; auto src = ppm(argv[1], W, H);
  const float scale = argc > 3 ? atof(argv[3]) : 0.588f; const int frames = argc > 4 ? atoi(argv[4]) : 16;
  const int w = (int)lround(W * scale), h = (int)lround(H * scale);
  id<MTLDevice> dev = MTLCreateSystemDefaultDevice(); id<MTLCommandQueue> q = [dev newCommandQueue];
  MTLFXTemporalScalerDescriptor *d = [MTLFXTemporalScalerDescriptor new];
  d.colorTextureFormat = MTLPixelFormatRGBA16Float; d.depthTextureFormat = MTLPixelFormatR32Float;
  d.motionTextureFormat = MTLPixelFormatRG16Float; d.outputTextureFormat = MTLPixelFormatRGBA16Float;
  d.inputWidth = w; d.inputHeight = h; d.outputWidth = W; d.outputHeight = H; d.autoExposureEnabled = getenv("AE") && getenv("AE")[0] == '1';
  id<MTLFXTemporalScaler> sc = [d newTemporalScalerWithDevice:dev];
  auto tex = [&](MTLPixelFormat f, int tw, int th, MTLTextureUsage u) {
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:tw height:th mipmapped:NO];
    t.usage = u; t.storageMode = MTLStorageModeShared; return [dev newTextureWithDescriptor:t]; };
  id<MTLTexture> color = tex(MTLPixelFormatRGBA16Float, w, h, sc.colorTextureUsage), depth = tex(MTLPixelFormatR32Float, w, h, sc.depthTextureUsage);
  id<MTLTexture> motion = tex(MTLPixelFormatRG16Float, w, h, sc.motionTextureUsage), out = tex(MTLPixelFormatRGBA16Float, W, H, sc.outputTextureUsage);
  id<MTLTexture> expo = tex(MTLPixelFormatR16Float, 1, 1, MTLTextureUsageShaderRead);
  { __fp16 one = 1; [expo replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&one bytesPerRow:2]; }
  std::vector<float> dz((size_t)w * h, 0.5f); [depth replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:dz.data() bytesPerRow:w * 4];
  std::vector<uint16_t> mz((size_t)w * h * 2, 0); [motion replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:mz.data() bytesPerRow:w * 4];
  std::vector<__fp16> lo((size_t)w * h * 4);
  auto sample = [&](float x, float y, int c) {   // bilinear on the native frame, pixel-centre coordinates
    if (getenv("NEAREST")) { int xi = std::max(0, std::min(W - 1, (int)floorf(x))), yi = std::max(0, std::min(H - 1, (int)floorf(y)));
      return src[((size_t)yi * W + xi) * 3 + c] / 255.f; }
    x -= .5f; y -= .5f; int x0 = std::max(0, std::min(W - 1, (int)floorf(x))), y0 = std::max(0, std::min(H - 1, (int)floorf(y)));
    int x1 = std::min(W - 1, x0 + 1), y1 = std::min(H - 1, y0 + 1); float fx = std::min(1.f, std::max(0.f, x - x0)), fy = std::min(1.f, std::max(0.f, y - y0));
    auto at = [&](int xx, int yy) { return src[((size_t)yy * W + xx) * 3 + c] / 255.f; };
    return (at(x0, y0) * (1 - fx) + at(x1, y0) * fx) * (1 - fy) + (at(x0, y1) * (1 - fx) + at(x1, y1) * fx) * fy; };
  const float noise = getenv("NOISE") ? atof(getenv("NOISE")) : 0.f;
  uint32_t seed = 12345u; for (const char *q = argv[1]; *q; q++) seed = seed * 31u + (uint8_t)*q;
  for (int k = 0; k < frames; k++) {
    float jx = halton(k + 1, 2) - .5f, jy = halton(k + 1, 3) - .5f;
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
      float sx = (x + .5f + jx) * W / w, sy = (y + .5f + jy) * H / h;
      // NOISE=a: the game's per-frame render noise (dithered hair and foliage, stochastic shadows/GI), which the
      // native frames lack: luminance x (1 + a u), u uniform in [-1, 1], new for every pixel and frame.
      float nz = 1.f; if (noise > 0) { seed = seed * 1664525u + 1013904223u; nz = 1.f + noise * ((seed >> 8) * (2.f / 16777216.f) - 1.f); }
      for (int c = 0; c < 3; c++) lo[((size_t)y * w + x) * 4 + c] = (__fp16)(sample(sx, sy, c) * nz);
      lo[((size_t)y * w + x) * 4 + 3] = (__fp16)1.f; }
    [color replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:lo.data() bytesPerRow:w * 8];
    sc.colorTexture = color; sc.depthTexture = depth; sc.motionTexture = motion; sc.outputTexture = out;
    { const float js = getenv("JS") ? atof(getenv("JS")) : 1.f; sc.jitterOffsetX = js * jx; sc.jitterOffsetY = js * jy; } sc.motionVectorScaleX = 1; sc.motionVectorScaleY = 1;
    sc.inputContentWidth = w; sc.inputContentHeight = h; sc.reset = k == 0; sc.preExposure = 1;
    if (!getenv("AE") || getenv("AE")[0] != '1') sc.exposureTexture = expo;
    id<MTLCommandBuffer> cb = [q commandBuffer]; [sc encodeToCommandBuffer:cb]; [cb commit]; [cb waitUntilCompleted];
  }
  std::vector<__fp16> o((size_t)W * H * 4); [out getBytes:o.data() bytesPerRow:W * 8 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
  FILE *f = fopen(argv[2], "wb"); fprintf(f, "P6\n%d %d\n255\n", W, H);
  for (size_t i = 0; i < (size_t)W * H; i++) for (int c = 0; c < 3; c++) { float v = o[i * 4 + c]; fputc((int)lroundf(std::min(1.f, std::max(0.f, v)) * 255), f); }
  fclose(f);
} return 0; }
