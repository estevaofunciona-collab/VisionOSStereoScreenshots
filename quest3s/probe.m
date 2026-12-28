// Passo 2: sonda. Entra no backboardd do simulador do visionOS 27 e anota
// quais funcoes do CompositorServices sao chamadas, para sabermos onde
// pegar a imagem de cada olho. Nao envia nada para lugar nenhum.
@import CompositorServices;
@import Metal;
@import Foundation;
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <unistd.h>

#define DYLD_INTERPOSE(_replacement, _replacee)                                           \
  __attribute__((used)) static struct {                                                   \
    const void* replacement;                                                              \
    const void* replacee;                                                                 \
  } _interpose_##_replacee __attribute__((section("__DATA,__interpose,interposing"))) = { \
      (const void*)(unsigned long)&_replacement, (const void*)(unsigned long)&_replacee}

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static FILE* gLog;
static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static int gCountQuery, gCountQueryArr, gCountPresent, gCountPresent4 = 0, gCountViewCount, gCountLayout,
    gCountPropViews;
static const int kMax = 3;  // registra so as primeiras chamadas de cada funcao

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

static void DescribeDrawable(const char* who, cp_drawable_t d) {
  if (!d) {
    L("  %s: drawable NULL", who);
    return;
  }
  size_t views = cp_drawable_get_view_count(d);
  size_t textures = cp_drawable_get_texture_count(d);
  L("  %s: drawable=%p views=%zu textures=%zu target=%d", who, d, views, textures,
    (int)cp_drawable_get_target(d));
  for (size_t t = 0; t < textures; t++) {
    id<MTLTexture> c = cp_drawable_get_color_texture(d, t);
    id<MTLTexture> z = cp_drawable_get_depth_texture(d, t);
    L("    tex[%zu] color %lux%lu fmt=%lu type=%lu arrayLen=%lu | depth %lux%lu fmt=%lu", t,
      (unsigned long)c.width, (unsigned long)c.height, (unsigned long)c.pixelFormat,
      (unsigned long)c.textureType, (unsigned long)c.arrayLength, (unsigned long)z.width,
      (unsigned long)z.height, (unsigned long)z.pixelFormat);
  }
  for (size_t v = 0; v < views; v++) {
    L("    view[%zu]: pegando view...", v);
    cp_view_t view = cp_drawable_get_view(d, v);
    L("    view[%zu]=%p bytes:", v, view);
    if (view) {
      const unsigned char* b = (const unsigned char*)view;
      for (int row = 0; row < 0x140; row += 32) {
        char line[200]; int n = snprintf(line, sizeof line, "      +%03x:", row);
        for (int i = 0; i < 32; i++) n += snprintf(line + n, sizeof line - n, " %02x", b[row + i]);
        L("%s", line);
      }
    }
    simd_float4x4 m = cp_view_get_transform(view);
    L("    view[%zu] pos=(%.3f %.3f %.3f)", v, m.columns[3].x, m.columns[3].y, m.columns[3].z);
    simd_float4 tg = cp_view_get_tangents(view);
    L("    view[%zu] tan=(%.3f %.3f %.3f %.3f)", v, tg.x, tg.y, tg.z, tg.w);
    cp_view_texture_map_t map = cp_view_get_view_texture_map(view);
    L("    view[%zu] map=%p", v, map);
    if (map) {
      MTLViewport vp = cp_view_texture_map_get_viewport(map);
      L("    view[%zu] texIdx=%zu slice=%zu viewport=(%.0f %.0f %.0f %.0f)", v,
        cp_view_texture_map_get_texture_index(map), cp_view_texture_map_get_slice_index(map),
        vp.originX, vp.originY, vp.width, vp.height);
    }
  }
  L("  fim do drawable");
}

static cp_drawable_t hook_query(cp_frame_t frame) {
  cp_drawable_t r = cp_frame_query_drawable(frame);
  if (gCountQuery++ < kMax) {
    L("cp_frame_query_drawable #%d", gCountQuery);
    DescribeDrawable("query", r);
  }
  return r;
}
DYLD_INTERPOSE(hook_query, cp_frame_query_drawable);

static cp_drawable_array_t hook_query_arr(cp_frame_t frame) {
  cp_drawable_array_t r = cp_frame_query_drawables(frame);
  if (gCountQueryArr++ < kMax) {
    size_t n = r ? cp_drawable_array_get_count(r) : 0;
    L("cp_frame_query_drawables #%d count=%zu", gCountQueryArr, n);
    for (size_t i = 0; i < n; i++) DescribeDrawable("arr", cp_drawable_array_get_drawable(r, i));
  }
  return r;
}
DYLD_INTERPOSE(hook_query_arr, cp_frame_query_drawables);

static void hook_present(cp_drawable_t d, id<MTLCommandBuffer> cb) {
  if (gCountPresent++ < kMax) L("cp_drawable_encode_present #%d drawable=%p", gCountPresent, d);
  cp_drawable_encode_present(d, cb);
}
DYLD_INTERPOSE(hook_present, cp_drawable_encode_present);

// cp_drawable_mtl4_encode_present fica escondido atras de um #if no SDK; nao vigiamos.

static size_t hook_view_count(cp_drawable_t d) {
  size_t r = cp_drawable_get_view_count(d);
  if (gCountViewCount++ < kMax) L("cp_drawable_get_view_count -> %zu", r);
  return r;
}
DYLD_INTERPOSE(hook_view_count, cp_drawable_get_view_count);

static size_t hook_prop_views(cp_layer_renderer_properties_t p) {
  size_t r = cp_layer_renderer_properties_get_view_count(p);
  if (gCountPropViews++ < kMax) L("cp_layer_renderer_properties_get_view_count -> %zu", r);
  return r;
}
DYLD_INTERPOSE(hook_prop_views, cp_layer_renderer_properties_get_view_count);

static cp_layer_renderer_layout hook_layout(cp_layer_renderer_configuration_t c) {
  cp_layer_renderer_layout r = cp_layer_renderer_configuration_get_layout(c);
  if (gCountLayout++ < kMax) L("cp_layer_renderer_configuration_get_layout -> %d", (int)r);
  return r;
}
DYLD_INTERPOSE(hook_layout, cp_layer_renderer_configuration_get_layout);

#include <signal.h>
static void OnCrash(int sig) {
  if (gLog) { fprintf(gLog, "!!! backboardd caiu com sinal %d\n", sig); fflush(gLog); }
  signal(sig, SIG_DFL);
  raise(sig);
}

__attribute__((constructor)) static void Start(void) {
  signal(SIGSEGV, OnCrash); signal(SIGBUS, OnCrash); signal(SIGABRT, OnCrash); signal(SIGILL, OnCrash); signal(SIGTRAP, OnCrash);
  const char* path = getenv("VQ_PROBE_LOG");
  if (!path) path = "/tmp/visionquest_probe.log";
  gLog = fopen(path, "a");
  L("=== sonda carregada em %s (pid %d) ===", getprogname(), getpid());
  // relatorio de vida a cada 5 s, para saber se o processo continua vivo
  dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                               dispatch_get_global_queue(0, 0));
  dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), 5 * NSEC_PER_SEC,
                            NSEC_PER_SEC);
  dispatch_source_set_event_handler(t, ^{
    L("vivo: query=%d queryArr=%d present=%d present4=%d", gCountQuery, gCountQueryArr,
      gCountPresent, gCountPresent4);
  });
  dispatch_resume(t);
  static dispatch_source_t keep;
  keep = t;
  (void)keep;
}
