// Passo 3 (v6): 3D por quadros alternados. O renderizador do visionOS 27
// so desenha numa textura, entao em vez de pedir 2 views ao mesmo tempo
// fazemos: quadro par = olho esquerdo, quadro impar = olho direito.
// Cada quadro e guardado numa textura propria (esquerda/direita) e a janela
// do simulador continua mostrando so o olho esquerdo.
@import CompositorServices;
@import Metal;
@import Foundation;
@import ImageIO;
@import CoreGraphics;
@import UniformTypeIdentifiers;
#include <execinfo.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define DYLD_INTERPOSE(_replacement, _replacee)                                           \
  __attribute__((used)) static struct {                                                   \
    const void* replacement;                                                              \
    const void* replacee;                                                                 \
  } _interpose_##_replacee __attribute__((section("__DATA,__interpose,interposing"))) = { \
      (const void*)(unsigned long)&_replacement, (const void*)(unsigned long)&_replacee}

// cp_view no visionOS 27.3: +0x00 transform (simd_float4x4)
static const size_t kViewCopySize = 0x140;
static const float kIPD = 0.063f;

static FILE* gLog;
static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static id<MTLDevice> gDevice;
static NSMutableDictionary<NSNumber*, NSMutableDictionary*>* gPerDrawable;
static int gNextEye = 0;  // 0 = esquerdo, 1 = direito
static id<MTLTexture> gEyeTex[2];  // ultimo quadro de cada olho
static int gSnapshotsLeft = 3;
static volatile int gSnapshotNow = 0;
static long gFrames[2];

static void L(const char* fmt, ...) {
  if (!gLog) return;
  pthread_mutex_lock(&gLock);
  va_list ap;
  va_start(ap, fmt);
  vfprintf(gLog, fmt, ap);
  va_end(ap);
  fputc('\n', gLog);
  fflush(gLog);
  pthread_mutex_unlock(&gLock);
}

static bool IsOurs(cp_drawable_t d) { return cp_drawable_get_target(d) == cp_drawable_target_built_in; }

static NSMutableDictionary* Info(cp_drawable_t d) {
  NSNumber* key = @((uintptr_t)d);
  pthread_mutex_lock(&gLock);
  NSMutableDictionary* info = gPerDrawable[key];
  if (!info) {
    info = [NSMutableDictionary new];
    info[@"view"] = [NSMutableData dataWithLength:kViewCopySize];
    gPerDrawable[key] = info;
  }
  pthread_mutex_unlock(&gLock);
  return info;
}

static int EyeFor(cp_drawable_t d) {
  NSMutableDictionary* info = Info(d);
  NSNumber* eye = info[@"eye"];
  if (!eye) {
    eye = @(gNextEye);
    info[@"eye"] = eye;
  }
  return eye.intValue;
}

static cp_view_t hook_get_view(cp_drawable_t d, size_t index) {
  cp_view_t real = cp_drawable_get_view(d, index);
  if (!IsOurs(d) || index != 0 || EyeFor(d) == 0) return real;
  NSMutableData* buf = Info(d)[@"view"];
  unsigned char* v = buf.mutableBytes;
  memcpy(v, real, kViewCopySize);
  simd_float4x4 m;
  memcpy(&m, v, sizeof m);
  m.columns[3] += m.columns[0] * kIPD;  // olho direito: desloca no eixo X do olho
  memcpy(v, &m, sizeof m);
  return (cp_view_t)v;
}
DYLD_INTERPOSE(hook_get_view, cp_drawable_get_view);

static id<MTLTexture> EyeTexture(int eye, id<MTLTexture> like) {
  if (!gEyeTex[eye] || gEyeTex[eye].width != like.width || gEyeTex[eye].height != like.height) {
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:like.pixelFormat
                                                                                 width:like.width
                                                                                height:like.height
                                                                             mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageShaderRead;
    gEyeTex[eye] = [gDevice newTextureWithDescriptor:d];
  }
  return gEyeTex[eye];
}

static void SavePNG(id<MTLTexture> t, NSString* path) {
  size_t w = t.width, h = t.height, bpr = w * 4;
  NSMutableData* px = [NSMutableData dataWithLength:bpr * h];
  [t getBytes:px.mutableBytes bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
  CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef ctx = CGBitmapContextCreate(px.mutableBytes, w, h, 8, bpr, cs,
                                           kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
  CGImageRef img = CGBitmapContextCreateImage(ctx);
  CGImageDestinationRef dst = CGImageDestinationCreateWithURL(
      (__bridge CFURLRef)[NSURL fileURLWithPath:path], (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
  CGImageDestinationAddImage(dst, img, NULL);
  bool ok = CGImageDestinationFinalize(dst);
  CFRelease(dst); CGImageRelease(img); CGContextRelease(ctx); CGColorSpaceRelease(cs);
  L("foto salva %s (%s)", path.UTF8String, ok ? "ok" : "FALHOU");
}

static id<MTLTexture> SharedCopy(id<MTLBlitCommandEncoder> blit, id<MTLTexture> src) {
  MTLTextureDescriptor* sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat
                                                                                width:src.width
                                                                               height:src.height
                                                                            mipmapped:NO];
  sd.storageMode = MTLStorageModeShared;
  id<MTLTexture> t = [gDevice newTextureWithDescriptor:sd];
  [blit copyFromTexture:src sourceSlice:0 sourceLevel:0 toTexture:t destinationSlice:0
       destinationLevel:0 sliceCount:1 levelCount:1];
  return t;
}

static void hook_present(cp_drawable_t d, id<MTLCommandBuffer> cb) {
  if (!IsOurs(d)) return cp_drawable_encode_present(d, cb);
  int eye = EyeFor(d);
  [Info(d) removeObjectForKey:@"eye"];
  gNextEye = 1 - eye;
  gFrames[eye]++;
  id<MTLTexture> real = cp_drawable_get_color_texture(d, 0);
  id<MTLTexture> store = EyeTexture(eye, real);
  id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
  // guarda o quadro deste olho
  [blit copyFromTexture:real sourceSlice:0 sourceLevel:0 toTexture:store destinationSlice:0
       destinationLevel:0 sliceCount:1 levelCount:1];
  // janela do simulador: sempre o olho esquerdo (evita tremer)
  if (eye == 1 && gEyeTex[0]) {
    [blit copyFromTexture:gEyeTex[0] sourceSlice:0 sourceLevel:0 toTexture:real destinationSlice:0
         destinationLevel:0 sliceCount:1 levelCount:1];
  }
  id<MTLTexture> shotL = nil, shotR = nil;
  if (eye == 1 && gSnapshotNow && gEyeTex[0]) {
    gSnapshotNow = 0;
    shotL = SharedCopy(blit, gEyeTex[0]);
    shotR = SharedCopy(blit, store);
  }
  [blit endEncoding];
  if (shotL) {
    int n = 3 - gSnapshotsLeft;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
      dispatch_async(dispatch_get_global_queue(0, 0), ^{
        SavePNG(shotL, [NSString stringWithFormat:@"/tmp/visionquest_olho_esq_%d.png", n]);
        SavePNG(shotR, [NSString stringWithFormat:@"/tmp/visionquest_olho_dir_%d.png", n]);
      });
    }];
  }
  cp_drawable_encode_present(d, cb);
}
DYLD_INTERPOSE(hook_present, cp_drawable_encode_present);

static void OnCrash(int sig) {
  if (gLog) {
    fprintf(gLog, "!!! backboardd caiu com sinal %d. Pilha:\n", sig);
    fflush(gLog);
    void* frames[40];
    int n = backtrace(frames, 40);
    backtrace_symbols_fd(frames, n, fileno(gLog));
    fflush(gLog);
  }
  signal(sig, SIG_DFL);
  raise(sig);
}

__attribute__((constructor)) static void Start(void) {
  signal(SIGSEGV, OnCrash); signal(SIGBUS, OnCrash); signal(SIGABRT, OnCrash);
  signal(SIGILL, OnCrash); signal(SIGTRAP, OnCrash);
  gLog = fopen("/tmp/visionquest_stereo.log", "a");
  gDevice = MTLCreateSystemDefaultDevice();
  gPerDrawable = [NSMutableDictionary new];
  L("=== teste 3D v6 (quadros alternados) em %s (pid %d) ===", getprogname(), getpid());
  static dispatch_source_t timer;
  timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(0, 0));
  dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC),
                            8 * NSEC_PER_SEC, NSEC_PER_SEC);
  dispatch_source_set_event_handler(timer, ^{
    L("quadros: esquerdo=%ld direito=%ld", gFrames[0], gFrames[1]);
    if (gSnapshotsLeft > 0) {
      gSnapshotsLeft--;
      gSnapshotNow = 1;
      L("pedindo foto dos dois olhos");
    }
  });
  dispatch_resume(timer);
}
