// Passo 3 (v7): 3D por quadros alternados, separado por camada.
// O backboardd tem varias camadas (ambiente/sala, interface...), cada uma com
// seu proprio layer renderer; cada camada alterna os olhos sozinha.
// O renderizador do visionOS 27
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
static NSMutableDictionary<NSNumber*, NSMutableDictionary*>* gLayers;  // por layer renderer
static NSMutableDictionary<NSNumber*, NSNumber*>* gFrameLayer;           // frame -> layer
static NSMutableDictionary<NSNumber*, NSNumber*>* gDrawableLayer;        // drawable -> layer
static int gSnapshotsLeft = 3;
static volatile int gSnapshotNow = 0;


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


static NSMutableDictionary* LayerOf(cp_drawable_t d) {
  pthread_mutex_lock(&gLock);
  NSNumber* lk = gDrawableLayer[@((uintptr_t)d)];
  if (!lk) lk = @0;
  NSMutableDictionary* layer = gLayers[lk];
  if (!layer) {
    layer = [NSMutableDictionary new];
    layer[@"index"] = @(gLayers.count);
    layer[@"nextEye"] = @0;
    layer[@"frames"] = @0;
    gLayers[lk] = layer;
    pthread_mutex_unlock(&gLock);
    L("camada nova #%@ (layer %p)", layer[@"index"], (void*)lk.unsignedLongValue);
    return layer;
  }
  pthread_mutex_unlock(&gLock);
  return layer;
}

static cp_frame_t hook_next_frame(cp_layer_renderer_t lr) {
  cp_frame_t f = cp_layer_renderer_query_next_frame(lr);
  if (f) {
    pthread_mutex_lock(&gLock);
    gFrameLayer[@((uintptr_t)f)] = @((uintptr_t)lr);
    pthread_mutex_unlock(&gLock);
  }
  return f;
}
DYLD_INTERPOSE(hook_next_frame, cp_layer_renderer_query_next_frame);

static cp_drawable_array_t hook_query_arr(cp_frame_t f) {
  cp_drawable_array_t arr = cp_frame_query_drawables(f);
  if (arr) {
    pthread_mutex_lock(&gLock);
    NSNumber* lr = gFrameLayer[@((uintptr_t)f)];
    if (lr) {
      size_t n = cp_drawable_array_get_count(arr);
      for (size_t i = 0; i < n; i++)
        gDrawableLayer[@((uintptr_t)cp_drawable_array_get_drawable(arr, i))] = lr;
    }
    pthread_mutex_unlock(&gLock);
  }
  return arr;
}
DYLD_INTERPOSE(hook_query_arr, cp_frame_query_drawables);

static int EyeFor(cp_drawable_t d) {
  NSMutableDictionary* info = Info(d);
  NSNumber* eye = info[@"eye"];
  if (!eye) {
    eye = LayerOf(d)[@"nextEye"];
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

static id<MTLTexture> EyeTexture(NSMutableDictionary* layer, int eye, id<MTLTexture> like) {
  NSString* key = eye ? @"texR" : @"texL";
  id<MTLTexture> t = layer[key];
  if (!t || t.width != like.width || t.height != like.height) {
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:like.pixelFormat
                                                                                 width:like.width
                                                                                height:like.height
                                                                             mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageShaderRead;
    t = [gDevice newTextureWithDescriptor:d];
    layer[key] = t;
  }
  return t;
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
  NSMutableDictionary* layer = LayerOf(d);
  int eye = EyeFor(d);
  [Info(d) removeObjectForKey:@"eye"];
  layer[@"nextEye"] = @(1 - eye);
  layer[@"frames"] = @([layer[@"frames"] longValue] + 1);
  id<MTLTexture> real = cp_drawable_get_color_texture(d, 0);
  id<MTLTexture> store = EyeTexture(layer, eye, real);
  id<MTLTexture> left = layer[@"texL"];
  id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
  [blit copyFromTexture:real sourceSlice:0 sourceLevel:0 toTexture:store destinationSlice:0
       destinationLevel:0 sliceCount:1 levelCount:1];
  if (eye == 1 && left) {  // janela do simulador: sempre o olho esquerdo
    [blit copyFromTexture:left sourceSlice:0 sourceLevel:0 toTexture:real destinationSlice:0
         destinationLevel:0 sliceCount:1 levelCount:1];
  }
  id<MTLTexture> shotL = nil, shotR = nil;
  NSString* shotKey = [NSString stringWithFormat:@"shot%d", 3 - gSnapshotsLeft];
  if (eye == 1 && left && gSnapshotNow && !layer[shotKey]) {
    layer[shotKey] = @YES;
    shotL = SharedCopy(blit, left);
    shotR = SharedCopy(blit, store);
  }
  [blit endEncoding];
  if (shotL) {
    int n = 3 - gSnapshotsLeft;
    int idx = [layer[@"index"] intValue];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
      dispatch_async(dispatch_get_global_queue(0, 0), ^{
        SavePNG(shotL, [NSString stringWithFormat:@"/tmp/visionquest_olho_esq_%d_camada%d.png", n, idx]);
        SavePNG(shotR, [NSString stringWithFormat:@"/tmp/visionquest_olho_dir_%d_camada%d.png", n, idx]);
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
  gLayers = [NSMutableDictionary new];
  gFrameLayer = [NSMutableDictionary new];
  gDrawableLayer = [NSMutableDictionary new];
  L("=== teste 3D v7 (quadros alternados por camada) em %s (pid %d) ===", getprogname(), getpid());
  static dispatch_source_t timer;
  timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(0, 0));
  dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC),
                            8 * NSEC_PER_SEC, NSEC_PER_SEC);
  dispatch_source_set_event_handler(timer, ^{
    for (NSNumber* k in gLayers.allKeys)
      L("camada #%@: %@ quadros", gLayers[k][@"index"], gLayers[k][@"frames"]);
    if (gSnapshotsLeft > 0) {
      gSnapshotsLeft--;
      gSnapshotNow = 1;  // cada camada tira a sua foto no proximo quadro do olho direito
      L("pedindo foto dos dois olhos");
    }
  });
  dispatch_resume(timer);
}
