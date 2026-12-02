// mfxpairs2 in.ppm outprefix [scale=0.588] [frames=16] [mode=pan|zoom] [a=2] [b=0] [mvsign=1]
// Like mfxpairs, but the camera moves: pan by (a,b) native px per frame, or zoom by factor (1+a/100) per frame
// about the centre (b = extra pan). The last frame is the native view, so GT = in.ppm. MetalFX gets the exact
// analytic motion (prev - cur, render px). Point-sampled, jitter sign -1, as mkpairs.
// Writes outprefix.mfx.ppm, outprefix.gt.ppm (both cropped to the region valid in every frame) and
// outprefix.mv.f16 (W'xH'x2 fp16: motion of the last frame in OUTPUT px, cropped), and the last low-res frame
// outprefix.lr.ppm (w x h, uncropped) + outprefix.jit ("jx jy cropx cropy W H": its jitter in render px, crop origin).
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>
#include <algorithm>
static std::vector<uint8_t> ppm(const char *p, int &w, int &h) {
  FILE *f = fopen(p, "rb"); fscanf(f, "P6 %d %d 255", &w, &h); fgetc(f);
  std::vector<uint8_t> d((size_t)w * h * 3); fread(d.data(), 1, d.size(), f); fclose(f); return d;
}
static float halton(int i, int b) { float f = 1, r = 0; while (i > 0) { f /= b; r += f * (i % b); i /= b; } return r; }
int main(int argc, char **argv) { @autoreleasepool {
  int W, H; auto src = ppm(argv[1], W, H); std::string pre = argv[2];
  const float scale = argc > 3 ? atof(argv[3]) : 0.588f; const int N = argc > 4 ? atoi(argv[4]) : 16;
  const bool zoom = argc > 5 && !strcmp(argv[5], "zoom");
  const float A = argc > 6 ? atof(argv[6]) : 2, B = argc > 7 ? atof(argv[7]) : 0, mvs = argc > 8 ? atof(argv[8]) : 1;
  const int w = (int)lround(W * scale), h = (int)lround(H * scale);
  const float cx = W * .5f, cy = H * .5f, z = 1 + A / 100;
  // screen point p of frame k (native px) -> native image coordinate
  auto map = [&](int k, float px, float py, float &qx, float &qy) {
    int t = k - (N - 1);   // <= 0
    if (zoom) { float zk = powf(z, (float)t); qx = cx + (px - cx) / zk - B * t; qy = cy + (py - cy) / zk; }
    else { qx = px - A * t; qy = py - B * t; } };
  // motion (prev - cur) at screen p, native px: prev screen of the same scene point
  auto motion = [&](float px, float py, float &mx, float &my) {
    if (zoom) { mx = (cx + (px - cx) / z - B) - px; my = (cy + (py - cy) / z) - py; }
    else { mx = -A; my = -B; } };
  // valid crop: every frame maps the output pixel inside the native image (2 px slack)
  int x0 = 0, y0 = 0, x1 = W, y1 = H;
  for (int k = 0; k < N; k++) {
    float ax, ay, bx, by; map(k, 0, 0, ax, ay); map(k, W, H, bx, by);
    // solve for screen bounds mapping into [2, W-2]: monotone maps, search
    for (; x0 < W; x0++) { float qx, qy; map(k, x0, cy, qx, qy); if (qx >= 2) break; }
    for (; x1 > 0; x1--) { float qx, qy; map(k, x1, cy, qx, qy); if (qx <= W - 2) break; }
    for (; y0 < H; y0++) { float qx, qy; map(k, cx, y0, qx, qy); if (qy >= 2) break; }
    for (; y1 > 0; y1--) { float qx, qy; map(k, cx, y1, qx, qy); if (qy <= H - 2) break; }
  }
  x0 = (x0 + 3) & ~3; y0 = (y0 + 3) & ~3; x1 &= ~3; y1 &= ~3;
  id<MTLDevice> dev = MTLCreateSystemDefaultDevice(); id<MTLCommandQueue> q = [dev newCommandQueue];
  MTLFXTemporalScalerDescriptor *d = [MTLFXTemporalScalerDescriptor new];
  d.colorTextureFormat = MTLPixelFormatRGBA16Float; d.depthTextureFormat = MTLPixelFormatR32Float;
  d.motionTextureFormat = MTLPixelFormatRG16Float; d.outputTextureFormat = MTLPixelFormatRGBA16Float;
  d.inputWidth = w; d.inputHeight = h; d.outputWidth = W; d.outputHeight = H; d.autoExposureEnabled = NO;
  id<MTLFXTemporalScaler> sc = [d newTemporalScalerWithDevice:dev];
  auto tex = [&](MTLPixelFormat f, int tw, int th, MTLTextureUsage u) {
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:tw height:th mipmapped:NO];
    t.usage = u; t.storageMode = MTLStorageModeShared; return [dev newTextureWithDescriptor:t]; };
  id<MTLTexture> color = tex(MTLPixelFormatRGBA16Float, w, h, sc.colorTextureUsage), depth = tex(MTLPixelFormatR32Float, w, h, sc.depthTextureUsage);
  id<MTLTexture> mot = tex(MTLPixelFormatRG16Float, w, h, sc.motionTextureUsage), out = tex(MTLPixelFormatRGBA16Float, W, H, sc.outputTextureUsage);
  id<MTLTexture> expo = tex(MTLPixelFormatR16Float, 1, 1, MTLTextureUsageShaderRead);
  { __fp16 one = 1; [expo replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&one bytesPerRow:2]; }
  std::vector<float> dz((size_t)w * h, 0.5f); [depth replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:dz.data() bytesPerRow:w * 4];
  std::vector<__fp16> mv((size_t)w * h * 2);
  for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {   // render px, at the pixel centre (no jitter: MetalFX convention)
    float mx, my; motion((x + .5f) * W / w, (y + .5f) * H / h, mx, my);
    mv[((size_t)y * w + x) * 2] = (__fp16)(mvs * mx * w / W); mv[((size_t)y * w + x) * 2 + 1] = (__fp16)(mvs * my * h / H); }
  [mot replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:mv.data() bytesPerRow:w * 4];
  std::vector<__fp16> lo((size_t)w * h * 4);
  for (int k = 0; k < N; k++) {
    float jx = halton(k + 1, 2) - .5f, jy = halton(k + 1, 3) - .5f;
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
      float qx, qy; map(k, (x + .5f + jx) * W / w, (y + .5f + jy) * H / h, qx, qy);
      int xi = std::max(0, std::min(W - 1, (int)floorf(qx))), yi = std::max(0, std::min(H - 1, (int)floorf(qy)));
      for (int c = 0; c < 3; c++) lo[((size_t)y * w + x) * 4 + c] = (__fp16)(src[((size_t)yi * W + xi) * 3 + c] / 255.f);
      lo[((size_t)y * w + x) * 4 + 3] = (__fp16)1.f; }
    [color replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:lo.data() bytesPerRow:w * 8];
    sc.colorTexture = color; sc.depthTexture = depth; sc.motionTexture = mot; sc.outputTexture = out;
    sc.jitterOffsetX = -jx; sc.jitterOffsetY = -jy; sc.motionVectorScaleX = 1; sc.motionVectorScaleY = 1;
    sc.inputContentWidth = w; sc.inputContentHeight = h; sc.reset = k == 0; sc.preExposure = 1; sc.exposureTexture = expo;
    id<MTLCommandBuffer> cb = [q commandBuffer]; [sc encodeToCommandBuffer:cb]; [cb commit]; [cb waitUntilCompleted];
  }
  std::vector<__fp16> o((size_t)W * H * 4); [out getBytes:o.data() bytesPerRow:W * 8 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
  const int CW = x1 - x0, CH = y1 - y0;
  FILE *f = fopen((pre + ".mfx.ppm").c_str(), "wb"), *g = fopen((pre + ".gt.ppm").c_str(), "wb"), *m = fopen((pre + ".mv.f16").c_str(), "wb");
  fprintf(f, "P6\n%d %d\n255\n", CW, CH); fprintf(g, "P6\n%d %d\n255\n", CW, CH);
  for (int y = y0; y < y1; y++) for (int x = x0; x < x1; x++) {
    size_t i = (size_t)y * W + x;
    for (int c = 0; c < 3; c++) { fputc((int)lroundf(std::min(1.f, std::max(0.f, (float)o[i * 4 + c])) * 255), f); fputc(src[i * 3 + c], g); }
    float mx, my; motion(x + .5f, y + .5f, mx, my); __fp16 mm[2] = {(__fp16)mx, (__fp16)my}; fwrite(mm, 2, 2, m); }
  fclose(f); fclose(g); fclose(m);
  { FILE *l = fopen((pre + ".lr.ppm").c_str(), "wb"); fprintf(l, "P6\n%d %d\n255\n", w, h);
    for (size_t i = 0; i < (size_t)w * h; i++) for (int c = 0; c < 3; c++) fputc((int)lroundf((float)lo[i * 4 + c] * 255), l); fclose(l);
    float jx = halton(N, 2) - .5f, jy = halton(N, 3) - .5f;
    FILE *j = fopen((pre + ".jit").c_str(), "w"); fprintf(j, "%f %f %d %d %d %d\n", jx, jy, x0, y0, W, H); fclose(j); }
  printf("%s %dx%d crop %d,%d\n", pre.c_str(), CW, CH, x0, y0);
} return 0; }
