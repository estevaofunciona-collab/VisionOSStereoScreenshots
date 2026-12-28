// VisionQuest: roda dentro do backboardd do simulador do visionOS 27.
// - Quando o Quest esta conectado (vq_server avisa pela memoria compartilhada):
//   cada camada alterna olho esquerdo / direito a cada quadro, usando a pose
//   da cabeca e o campo de visao do Quest.
// - Junta as camadas (sala + interface) de cada olho numa imagem lado a lado
//   e entrega para o vq_server, que codifica e manda para o Quest.
// - Sem Quest conectado, o simulador funciona normal.
@import CompositorServices;
@import Metal;
@import Foundation;
#include <execinfo.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include "vq_shared.h"

#define DYLD_INTERPOSE(_replacement, _replacee)                                           \
  __attribute__((used)) static struct {                                                   \
    const void* replacement;                                                              \
    const void* replacee;                                                                 \
  } _interpose_##_replacee __attribute__((section("__DATA,__interpose,interposing"))) = { \
      (const void*)(unsigned long)&_replacement, (const void*)(unsigned long)&_replacee}

// cp_view no visionOS 27.3 (descoberto pela sonda):
//   +0x00 transform (simd_float4x4)  +0x40 tangents  +0x50 tangents (copia)
static const size_t kOffTransform = 0x00;
static const size_t kOffTangents = 0x40;
static const size_t kOffTangents2 = 0x50;
static const int kMaxLayers = 4;

static FILE* gLog;
static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static id<MTLDevice> gDevice;
static id<MTLComputePipelineState> gCompose;
static id<MTLTexture> gEmpty;
static VQHeader* gShm;
static NSMutableDictionary<NSNumber*, NSMutableDictionary*>* gLayers;
static NSMutableDictionary<NSNumber*, NSNumber*>* gFrameLayer;
static NSMutableDictionary<NSNumber*, NSNumber*>* gDrawableLayer;
static NSMutableDictionary<NSNumber*, NSMutableDictionary*>* gPerDrawable;
static id<MTLBuffer> gStaging[VQ_SLOTS];
static uint32_t gNextSlot;
static long gComposed;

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

static bool Active(void) { return gShm && gShm->magic == VQ_MAGIC && gShm->active; }

// ---------- memoria compartilhada ----------
static void TryOpenShm(void) {
  if (gShm && gShm->magic == VQ_MAGIC) return;
  int fd = open(VQ_SHM_PATH, O_RDWR);
  if (fd < 0) return;
  void* p = mmap(NULL, VQ_FILE_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  close(fd);
  if (p == MAP_FAILED) return;
  if (((VQHeader*)p)->magic != VQ_MAGIC) {
    munmap(p, VQ_FILE_SIZE);
    return;
  }
  gShm = p;
  gShm->simPid = getpid();
  L("conectado na memoria compartilhada do vq_server (pid %u)", gShm->serverPid);
}

typedef struct {
  simd_float3 head;
  simd_quatf rot;
  uint64_t ts;
} Pose;

static Pose ReadPose(void) {
  Pose p;
  for (int tries = 0; tries < 100; tries++) {
    uint32_t s1 = gShm->poseSeq;
    if (s1 & 1) continue;
    __sync_synchronize();
    p.head = simd_make_float3(gShm->headPos[0], gShm->headPos[1], gShm->headPos[2]);
    p.rot = simd_quaternion(gShm->headRot[0], gShm->headRot[1], gShm->headRot[2], gShm->headRot[3]);
    p.ts = gShm->poseTimestampNs;
    __sync_synchronize();
    if (gShm->poseSeq == s1) return p;
  }
  return p;
}

// ---------- camadas ----------
static NSMutableDictionary* LayerOf(cp_drawable_t d) {
  pthread_mutex_lock(&gLock);
  NSNumber* lk = gDrawableLayer[@((uintptr_t)d)];
  if (!lk) lk = @0;
  NSMutableDictionary* layer = gLayers[lk];
  if (!layer) {
    layer = [NSMutableDictionary new];
    layer[@"index"] = @(gLayers.count);
    layer[@"nextEye"] = @0;
    gLayers[lk] = layer;
    if (gShm) gShm->simLayers = (uint32_t)gLayers.count;
    pthread_mutex_unlock(&gLock);
    L("camada nova #%d", [layer[@"index"] intValue]);
    return layer;
  }
  pthread_mutex_unlock(&gLock);
  return layer;
}

static NSMutableDictionary* Info(cp_drawable_t d) {
  NSNumber* key = @((uintptr_t)d);
  pthread_mutex_lock(&gLock);
  NSMutableDictionary* info = gPerDrawable[key];
  if (!info) {
    info = [NSMutableDictionary new];
    gPerDrawable[key] = info;
  }
  pthread_mutex_unlock(&gLock);
  return info;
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

static bool IsOurs(cp_drawable_t d) {
  return cp_drawable_get_target(d) == cp_drawable_target_built_in;
}

// Decide o olho deste drawable (uma vez por quadro) e escreve a pose do Quest
// direto na view real, para que tudo (projecao, culling) use os mesmos dados.
static int PrepareEye(cp_drawable_t d) {
  NSMutableDictionary* info = Info(d);
  NSNumber* eye = info[@"eye"];
  if (eye) return eye.intValue;
  NSMutableDictionary* layer = LayerOf(d);
  eye = layer[@"nextEye"];
  info[@"eye"] = eye;
  int e = eye.intValue;

  Pose pose = ReadPose();
  simd_float4x4 head = simd_matrix4x4(pose.rot);
  head.columns[3] = simd_make_float4(pose.head.x, pose.head.y + gShm->heightOffset, pose.head.z, 1);
  simd_float4x4 local = simd_matrix4x4(simd_quaternion(gShm->eyeRot[e][0], gShm->eyeRot[e][1],
                                                       gShm->eyeRot[e][2], gShm->eyeRot[e][3]));
  local.columns[3] = simd_make_float4(gShm->eyePos[e][0], gShm->eyePos[e][1], gShm->eyePos[e][2], 1);
  simd_float4x4 eyeM = simd_mul(head, local);
  simd_float4 tan = simd_make_float4(gShm->tangents[e][0], gShm->tangents[e][1],
                                     gShm->tangents[e][2], gShm->tangents[e][3]);

  unsigned char* v = (unsigned char*)cp_drawable_get_view(d, 0);
  memcpy(v + kOffTransform, &eyeM, sizeof eyeM);
  if (tan.x > 0 && tan.y > 0 && tan.z > 0 && tan.w > 0) {
    memcpy(v + kOffTangents, &tan, sizeof tan);
    memcpy(v + kOffTangents2, &tan, sizeof tan);
  }
  info[@"ts"] = @(pose.ts);
  return e;
}

static cp_view_t hook_get_view(cp_drawable_t d, size_t index) {
  if (index == 0 && IsOurs(d) && Active()) PrepareEye(d);
  return cp_drawable_get_view(d, index);
}
DYLD_INTERPOSE(hook_get_view, cp_drawable_get_view);

static simd_float4x4 hook_proj(cp_drawable_t d, cp_axis_direction_convention conv, size_t index) {
  if (index == 0 && IsOurs(d) && Active()) PrepareEye(d);
  return cp_drawable_compute_projection(d, conv, index);
}
DYLD_INTERPOSE(hook_proj, cp_drawable_compute_projection);

// ---------- juntar camadas e entregar o quadro ----------
static id<MTLTexture> StoreTexture(NSMutableDictionary* layer, int eye, id<MTLTexture> like) {
  NSString* key = eye ? @"texR" : @"texL";
  id<MTLTexture> t = layer[key];
  if (!t || t.width != like.width || t.height != like.height || t.pixelFormat != like.pixelFormat) {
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

// descobre se a camada e opaca (fundo/sala) lendo um pixel do canto
static void CheckOpaque(NSMutableDictionary* layer, id<MTLBlitCommandEncoder> blit, id<MTLCommandBuffer> cb,
                        id<MTLTexture> src) {
  if (layer[@"opaqueChecked"]) return;
  layer[@"opaqueChecked"] = @YES;
  id<MTLBuffer> px = [gDevice newBufferWithLength:4 options:MTLResourceStorageModeShared];
  [blit copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(8, 8, 0)
             sourceSize:MTLSizeMake(1, 1, 1) toBuffer:px destinationOffset:0
    destinationBytesPerRow:4 destinationBytesPerImage:4];
  [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
    uint8_t a = ((uint8_t*)px.contents)[3];
    layer[@"opaque"] = @(a > 250);
    L("camada #%d opaca=%d (alfa %u)", [layer[@"index"] intValue], a > 250, a);
  }];
}

static NSArray<NSMutableDictionary*>* OrderedLayers(void) {
  pthread_mutex_lock(&gLock);
  NSArray* all = gLayers.allValues;
  pthread_mutex_unlock(&gLock);
  return [all sortedArrayUsingComparator:^NSComparisonResult(NSMutableDictionary* a, NSMutableDictionary* b) {
    int oa = [a[@"opaque"] boolValue], ob = [b[@"opaque"] boolValue];
    if (oa != ob) return oa ? NSOrderedAscending : NSOrderedDescending;  // opacas embaixo
    return [a[@"index"] compare:b[@"index"]];
  }];
}

typedef struct {
  uint32_t eyeW, eyeH, layerCount, pad;
} ComposeParams;

static void Compose(id<MTLCommandBuffer> cb, uint64_t ts) {
  uint32_t W = gShm->eyeWidth, H = gShm->eyeHeight;
  if (!W || !H || W > VQ_MAX_EYE_W || H > VQ_MAX_EYE_H || !gCompose) return;
  NSArray* layers = OrderedLayers();
  uint32_t slot = gNextSlot;
  gNextSlot = (gNextSlot + 1) % VQ_SLOTS;
  size_t bytes = (size_t)W * 2 * H * 4;
  if (!gStaging[slot] || gStaging[slot].length < bytes)
    gStaging[slot] = [gDevice newBufferWithLength:bytes options:MTLResourceStorageModeShared];
  id<MTLBuffer> out = gStaging[slot];

  id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
  [enc setComputePipelineState:gCompose];
  uint32_t count = 0;
  for (NSMutableDictionary* layer in layers) {
    if (count >= kMaxLayers) break;
    id<MTLTexture> l = layer[@"texL"], r = layer[@"texR"];
    if (!l || !r) continue;
    [enc setTexture:l atIndex:count];
    [enc setTexture:r atIndex:4 + count];
    count++;
  }
  for (uint32_t i = count; i < kMaxLayers; i++) {
    [enc setTexture:gEmpty atIndex:i];
    [enc setTexture:gEmpty atIndex:4 + i];
  }
  ComposeParams params = {W, H, count, 0};
  [enc setBuffer:out offset:0 atIndex:0];
  [enc setBytes:&params length:sizeof params atIndex:1];
  [enc dispatchThreads:MTLSizeMake(W * 2, H, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
  [enc endEncoding];

  [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
    if (!Active()) return;
    memcpy(VQSlot(gShm, slot), out.contents, bytes);
    gShm->slotTimestampNs[slot] = ts;
    __sync_synchronize();
    gShm->frameSlot = slot;
    gShm->frameSeq = gShm->frameSeq + 1;
    if ((++gComposed % 450) == 1) L("quadros entregues: %ld (camadas %u, %ux%u por olho)", gComposed, count, W, H);
  }];
}

static void hook_present(cp_drawable_t d, id<MTLCommandBuffer> cb) {
  NSMutableDictionary* info = IsOurs(d) ? Info(d) : nil;
  NSNumber* eyeN = info[@"eye"];
  if (!eyeN) return cp_drawable_encode_present(d, cb);
  int eye = eyeN.intValue;
  uint64_t ts = [info[@"ts"] unsignedLongLongValue];
  [info removeObjectForKey:@"eye"];
  NSMutableDictionary* layer = LayerOf(d);
  layer[@"nextEye"] = @(1 - eye);

  id<MTLTexture> real = cp_drawable_get_color_texture(d, 0);
  id<MTLTexture> store = StoreTexture(layer, eye, real);
  id<MTLTexture> left = layer[@"texL"];
  id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
  [blit copyFromTexture:real sourceSlice:0 sourceLevel:0 toTexture:store destinationSlice:0
       destinationLevel:0 sliceCount:1 levelCount:1];
  if (eye == 0) CheckOpaque(layer, blit, cb, real);
  if (eye == 1 && left) {  // a janela do simulador mostra so o olho esquerdo
    [blit copyFromTexture:left sourceSlice:0 sourceLevel:0 toTexture:real destinationSlice:0
         destinationLevel:0 sliceCount:1 levelCount:1];
  }
  [blit endEncoding];

  // a camada de fundo (opaca) dispara a entrega do quadro, a cada olho direito
  bool trigger = [layer[@"opaque"] boolValue];
  if (!trigger) {
    bool anyOpaque = false;
    pthread_mutex_lock(&gLock);
    for (NSMutableDictionary* l in gLayers.allValues) anyOpaque |= [l[@"opaque"] boolValue];
    pthread_mutex_unlock(&gLock);
    trigger = !anyOpaque && [layer[@"index"] intValue] == 0;
  }
  if (eye == 1 && trigger) Compose(cb, ts);
  cp_drawable_encode_present(d, cb);
}
DYLD_INTERPOSE(hook_present, cp_drawable_encode_present);

static NSString* const kShader =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct P { uint eyeW; uint eyeH; uint layerCount; uint pad; };\n"
     "static float3 toSRGB(float3 c) { c = saturate(c);\n"
     "  return select(1.055 * pow(c, float3(1.0 / 2.4)) - 0.055, c * 12.92, c <= 0.0031308); }\n"
     "kernel void vq_compose(texture2d<float> L0 [[texture(0)]], texture2d<float> L1 [[texture(1)]],\n"
     "  texture2d<float> L2 [[texture(2)]], texture2d<float> L3 [[texture(3)]],\n"
     "  texture2d<float> R0 [[texture(4)]], texture2d<float> R1 [[texture(5)]],\n"
     "  texture2d<float> R2 [[texture(6)]], texture2d<float> R3 [[texture(7)]],\n"
     "  device uint* outp [[buffer(0)]], constant P& p [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {\n"
     "  uint W = p.eyeW * 2; if (gid.x >= W || gid.y >= p.eyeH) return;\n"
     "  bool right = gid.x >= p.eyeW;\n"
     "  float2 uv = (float2(float(gid.x % p.eyeW), float(gid.y)) + 0.5) / float2(p.eyeW, p.eyeH);\n"
     "  constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
     "  float4 c = float4(0); float4 t;\n"
     "  if (right) {\n"
     "    if (p.layerCount > 0) { t = R0.sample(s, uv); c = t + c * (1.0 - t.a); }\n"
     "    if (p.layerCount > 1) { t = R1.sample(s, uv); c = t + c * (1.0 - t.a); }\n"
     "    if (p.layerCount > 2) { t = R2.sample(s, uv); c = t + c * (1.0 - t.a); }\n"
     "    if (p.layerCount > 3) { t = R3.sample(s, uv); c = t + c * (1.0 - t.a); }\n"
     "  } else {\n"
     "    if (p.layerCount > 0) { t = L0.sample(s, uv); c = t + c * (1.0 - t.a); }\n"
     "    if (p.layerCount > 1) { t = L1.sample(s, uv); c = t + c * (1.0 - t.a); }\n"
     "    if (p.layerCount > 2) { t = L2.sample(s, uv); c = t + c * (1.0 - t.a); }\n"
     "    if (p.layerCount > 3) { t = L3.sample(s, uv); c = t + c * (1.0 - t.a); }\n"
     "  }\n"
     "  float3 o = toSRGB(c.rgb);\n"
     "  uint B = uint(o.b * 255.0 + 0.5), G = uint(o.g * 255.0 + 0.5), R = uint(o.r * 255.0 + 0.5);\n"
     "  outp[gid.y * W + gid.x] = B | (G << 8) | (R << 16) | (255u << 24);\n"
     "}\n";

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
  gLog = fopen("/tmp/visionquest_sim.log", "a");
  gDevice = MTLCreateSystemDefaultDevice();
  gLayers = [NSMutableDictionary new];
  gFrameLayer = [NSMutableDictionary new];
  gDrawableLayer = [NSMutableDictionary new];
  gPerDrawable = [NSMutableDictionary new];
  L("=== VisionQuest carregado em %s (pid %d) ===", getprogname(), getpid());

  NSError* err = nil;
  id<MTLLibrary> lib = [gDevice newLibraryWithSource:kShader options:nil error:&err];
  id<MTLFunction> fn = [lib newFunctionWithName:@"vq_compose"];
  gCompose = fn ? [gDevice newComputePipelineStateWithFunction:fn error:&err] : nil;
  if (!gCompose) L("ERRO no shader: %s", err.localizedDescription.UTF8String);
  MTLTextureDescriptor* ed = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                               width:1
                                                                              height:1
                                                                           mipmapped:NO];
  gEmpty = [gDevice newTextureWithDescriptor:ed];
  uint32_t zero = 0;
  [gEmpty replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&zero bytesPerRow:4];

  // procura o vq_server a cada segundo
  static dispatch_source_t timer;
  timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(0, 0));
  dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC, NSEC_PER_SEC / 4);
  dispatch_source_set_event_handler(timer, ^{
    TryOpenShm();
    static int wasActive = -1;
    int a = Active();
    if (a != wasActive) {
      L(a ? "Quest conectado: 3D ligado" : "sem Quest: simulador normal");
      wasActive = a;
    }
  });
  dispatch_resume(timer);
}
