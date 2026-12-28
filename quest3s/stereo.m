// Passo 3: teste de 3D. Faz o simulador do visionOS 27 desenhar DUAS views
// (olho esquerdo e direito) e salva uma foto de cada olho em /tmp.
// Ainda nao manda nada para o Quest: so confirma que o 3D funciona.
@import CompositorServices;
@import Metal;
@import Foundation;
@import ImageIO;
@import CoreGraphics;
@import UniformTypeIdentifiers;
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <execinfo.h>

#define DYLD_INTERPOSE(_replacement, _replacee)                                           \
  __attribute__((used)) static struct {                                                   \
    const void* replacement;                                                              \
    const void* replacee;                                                                 \
  } _interpose_##_replacee __attribute__((section("__DATA,__interpose,interposing"))) = { \
      (const void*)(unsigned long)&_replacement, (const void*)(unsigned long)&_replacee}

// Layout da cp_view descoberto pela sonda no visionOS 27.3:
//   +0x00 transform (simd_float4x4)   +0x40 tangents (simd_float4)
//   +0x60 texture_index (size_t)      +0x68 slice_index (size_t)
//   +0x70 viewport (MTLViewport, 6 doubles)
static const size_t kViewCopySize = 0x140;
static const size_t kOffTransform = 0x00;
static const size_t kOffTexIndex = 0x60;
static const size_t kOffSlice = 0x68;
static const float kIPD = 0.063f;  // distancia entre os olhos (m)

static FILE* gLog;
static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static id<MTLDevice> gDevice;
static NSMutableDictionary<NSNumber*, NSMutableDictionary*>* gPerDrawable;
static int gSnapshotsLeft = 3;
static volatile int gSnapshotNow = 0;
static int gLogged = 0;
static int gC_view1 = 0;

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

static bool IsOurs(cp_drawable_t d) {
  if (cp_drawable_get_target(d) != 0) return false;
  id<MTLTexture> c = cp_drawable_get_color_texture(d, 0);  // original (nao interceptado aqui)
  return c.textureType == MTLTextureType2DArray;
}

static id<MTLTexture> MakeArray(id<MTLTexture> like) {
  MTLTextureDescriptor* desc = [MTLTextureDescriptor new];
  desc.textureType = MTLTextureType2DArray;
  desc.pixelFormat = like.pixelFormat;
  desc.width = like.width;
  desc.height = like.height;
  desc.arrayLength = like.arrayLength;
  desc.usage = like.usage | MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
  desc.storageMode = like.storageMode;
  return [gDevice newTextureWithDescriptor:desc];
}

static NSMutableDictionary* Info(cp_drawable_t d) {
  NSNumber* key = @((uintptr_t)d);
  pthread_mutex_lock(&gLock);
  NSMutableDictionary* info = gPerDrawable[key];
  pthread_mutex_unlock(&gLock);
  if (info) return info;
  info = [NSMutableDictionary new];
  info[@"color"] = MakeArray(cp_drawable_get_color_texture(d, 0));
  info[@"depth"] = MakeArray(cp_drawable_get_depth_texture(d, 0));
  info[@"view1"] = [NSMutableData dataWithLength:kViewCopySize];
  pthread_mutex_lock(&gLock);
  gPerDrawable[key] = info;
  pthread_mutex_unlock(&gLock);
  L("novo drawable %p: texturas de 2 camadas criadas", d);
  return info;
}

static size_t hook_prop_views(cp_layer_renderer_properties_t p) { return 2; }
DYLD_INTERPOSE(hook_prop_views, cp_layer_renderer_properties_get_view_count);

static size_t hook_view_count(cp_drawable_t d) {
  return IsOurs(d) ? 2 : cp_drawable_get_view_count(d);
}
DYLD_INTERPOSE(hook_view_count, cp_drawable_get_view_count);

static cp_view_t hook_get_view(cp_drawable_t d, size_t index) {
  cp_view_t left = cp_drawable_get_view(d, 0);
  if (!IsOurs(d)) return cp_drawable_get_view(d, index);
  if (index == 0) return left;
  gC_view1++;
  NSMutableData* buf = Info(d)[@"view1"];
  unsigned char* right = buf.mutableBytes;
  memcpy(right, left, kViewCopySize);
  simd_float4x4 m;
  memcpy(&m, right + kOffTransform, sizeof m);
  // olho direito: desloca no eixo X do proprio olho
  m.columns[3] += m.columns[0] * kIPD;
  memcpy(right + kOffTransform, &m, sizeof m);
  // modo "dedicated": olho direito vai numa textura separada (indice 1, camada 0)
  size_t texIndex = 1, slice = 0;
  memcpy(right + kOffTexIndex, &texIndex, sizeof texIndex);
  memcpy(right + kOffSlice, &slice, sizeof slice);
  if (gLogged < 2) {
    gLogged++;
    L("view direita montada (pos x %.3f)", m.columns[3].x);
  }
  return (cp_view_t)right;
}
DYLD_INTERPOSE(hook_get_view, cp_drawable_get_view);

static id<MTLTexture> hook_color(cp_drawable_t d, size_t i) {
  if (IsOurs(d) && i == 1) return Info(d)[@"color"];
  if (IsOurs(d)) return cp_drawable_get_color_texture(d, 0);
  return cp_drawable_get_color_texture(d, i);
}
DYLD_INTERPOSE(hook_color, cp_drawable_get_color_texture);

static id<MTLTexture> hook_depth(cp_drawable_t d, size_t i) {
  if (IsOurs(d) && i == 1) return Info(d)[@"depth"];
  if (IsOurs(d)) return cp_drawable_get_depth_texture(d, 0);
  return cp_drawable_get_depth_texture(d, i);
}
DYLD_INTERPOSE(hook_depth, cp_drawable_get_depth_texture);


// --- v2: outras perguntas que o renderizador pode fazer sobre "quantas views" ---
static int gC_topo, gC_target, gC_proj, gC_rrm;

static uint64_t hook_topo_len(cp_texture_topology_t t) {
  uint64_t r = cp_texture_topology_get_array_length(t);
  if (gC_topo++ < 4) L("topology array_length real=%llu -> 2", (unsigned long long)r);
  return r;
}
DYLD_INTERPOSE(hook_topo_len, cp_texture_topology_get_array_length);

static size_t hook_target_views(cp_frame_t f, cp_drawable_target target) {
  size_t r = cp_frame_get_drawable_target_view_count(f, target);
  if (gC_target++ < 4) L("frame target(%u) view_count real=%zu -> 2", target, r);
  return target == cp_drawable_target_built_in ? 2 : r;
}
DYLD_INTERPOSE(hook_target_views, cp_frame_get_drawable_target_view_count);

static simd_float4x4 hook_proj(cp_drawable_t d, cp_axis_direction_convention conv, size_t index) {
  if (gC_proj++ < 4) L("compute_projection view %zu", index);
  if (IsOurs(d) && index == 1) index = 0;
  return cp_drawable_compute_projection(d, conv, index);
}
DYLD_INTERPOSE(hook_proj, cp_drawable_compute_projection);

static size_t hook_rrm_count(cp_drawable_t d) {
  size_t r = cp_drawable_get_rasterization_rate_map_count(d);
  if (gC_rrm++ < 4) L("rasterization_rate_map_count real=%zu", r);
  return r;
}
DYLD_INTERPOSE(hook_rrm_count, cp_drawable_get_rasterization_rate_map_count);


// --- v3: os calculos de "frustum" travavam quando diziamos 2 views ---
static int gC_frust;
static simd_float4 Wider(simd_float4 t) { return t + simd_make_float4(0.15f, 0.15f, 0.15f, 0.15f); }

static simd_float4x4 hook_mono_t(cp_frame_t f, cp_drawable_target tg, cp_axis_direction_convention c,
                                 size_t view, simd_float4 inc, simd_float2 depth) {
  if (gC_frust++ < 6) L("monocular_frustum target=%u view=%zu", tg, view);
  if (tg == cp_drawable_target_built_in && view >= 1) {
    view = 0;
    inc = Wider(inc);
  }
  return cp_frame_monocular_frustum_matrix_for_drawable_target(f, tg, c, view, inc, depth);
}
DYLD_INTERPOSE(hook_mono_t, cp_frame_monocular_frustum_matrix_for_drawable_target);

static simd_float4x4 hook_bino_t(cp_frame_t f, cp_drawable_target tg, cp_axis_direction_convention c,
                                 simd_float4 inc, simd_float2 depth) {
  if (gC_frust++ < 6) L("binocular_frustum target=%u -> usando monocular do olho 0", tg);
  if (tg == cp_drawable_target_built_in)
    return cp_frame_monocular_frustum_matrix_for_drawable_target(f, tg, c, 0, Wider(inc), depth);
  return cp_frame_binocular_frustum_matrix_for_drawable_target(f, tg, c, inc, depth);
}
DYLD_INTERPOSE(hook_bino_t, cp_frame_binocular_frustum_matrix_for_drawable_target);

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static simd_float4x4 hook_mono(cp_frame_t f, cp_axis_direction_convention c, size_t view,
                               simd_float4 inc, simd_float2 depth) {
  if (gC_frust++ < 6) L("monocular_frustum (antigo) view=%zu", view);
  if (view >= 1) { view = 0; inc = Wider(inc); }
  return cp_frame_monocular_frustum_matrix(f, c, view, inc, depth);
}
DYLD_INTERPOSE(hook_mono, cp_frame_monocular_frustum_matrix);

static simd_float4x4 hook_bino(cp_frame_t f, cp_axis_direction_convention c, simd_float4 inc,
                               simd_float2 depth) {
  if (gC_frust++ < 6) L("binocular_frustum (antigo) -> monocular do olho 0");
  return cp_frame_monocular_frustum_matrix(f, c, 0, Wider(inc), depth);
}
DYLD_INTERPOSE(hook_bino, cp_frame_binocular_frustum_matrix);
#pragma clang diagnostic pop


static int gC_texcount, gC_layout, gC_topocount;
static size_t hook_tex_count(cp_drawable_t d) {
  size_t r = cp_drawable_get_texture_count(d);
  if (gC_texcount++ < 3) L("texture_count real=%zu -> 2", r);
  return IsOurs(d) ? 2 : r;
}
DYLD_INTERPOSE(hook_tex_count, cp_drawable_get_texture_count);

static cp_layer_renderer_layout hook_layout(cp_layer_renderer_configuration_t c) {
  cp_layer_renderer_layout r = cp_layer_renderer_configuration_get_layout(c);
  if (gC_layout++ < 3) L("layout real=%d -> dedicated(0)", (int)r);
  return cp_layer_renderer_layout_dedicated;
}
DYLD_INTERPOSE(hook_layout, cp_layer_renderer_configuration_get_layout);

static size_t hook_topo_count(cp_layer_renderer_properties_t p) {
  size_t r = cp_layer_renderer_properties_get_texture_topology_count(p);
  if (gC_topocount++ < 3) L("texture_topology_count real=%zu -> 2", r);
  return 2;
}
DYLD_INTERPOSE(hook_topo_count, cp_layer_renderer_properties_get_texture_topology_count);

static cp_texture_topology_t hook_topo(cp_layer_renderer_properties_t p, size_t i) {
  return cp_layer_renderer_properties_get_texture_topology(p, 0);
}
DYLD_INTERPOSE(hook_topo, cp_layer_renderer_properties_get_texture_topology);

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

static void hook_present(cp_drawable_t d, id<MTLCommandBuffer> cb) {
  if (!IsOurs(d) || !gSnapshotNow) return cp_drawable_encode_present(d, cb);
  gSnapshotNow = 0;
  id<MTLTexture> left = cp_drawable_get_color_texture(d, 0);
  id<MTLTexture> right = Info(d)[@"color"];
  MTLTextureDescriptor* sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:left.pixelFormat
                                                                                width:left.width
                                                                               height:left.height
                                                                            mipmapped:NO];
  sd.storageMode = MTLStorageModeShared;
  id<MTLTexture> shotL = [gDevice newTextureWithDescriptor:sd];
  id<MTLTexture> shotR = [gDevice newTextureWithDescriptor:sd];
  id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
  [blit copyFromTexture:left sourceSlice:0 sourceLevel:0 toTexture:shotL destinationSlice:0
       destinationLevel:0 sliceCount:1 levelCount:1];
  [blit copyFromTexture:right sourceSlice:0 sourceLevel:0 toTexture:shotR destinationSlice:0
       destinationLevel:0 sliceCount:1 levelCount:1];
  [blit endEncoding];
  int n = 3 - gSnapshotsLeft;
  [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
      SavePNG(shotL, [NSString stringWithFormat:@"/tmp/visionquest_olho_esq_%d.png", n]);
      SavePNG(shotR, [NSString stringWithFormat:@"/tmp/visionquest_olho_dir_%d.png", n]);
    });
  }];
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
  L("=== teste 3D carregado em %s (pid %d) ===", getprogname(), getpid());
  static dispatch_source_t timer;
  timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(0, 0));
  dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC),
                            8 * NSEC_PER_SEC, NSEC_PER_SEC);
  dispatch_source_set_event_handler(timer, ^{
    if (gSnapshotsLeft > 0) {
      gSnapshotsLeft--;
      gSnapshotNow = 1;
      L("pedindo foto dos dois olhos");
    } else {
      L("vivo: pedidos da view 1=%d topo=%d target=%d proj=%d rrm=%d", gC_view1, gC_topo, gC_target, gC_proj, gC_rrm);
    }
  });
  dispatch_resume(timer);
}
