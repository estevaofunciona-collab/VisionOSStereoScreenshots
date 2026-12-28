// vq_server: roda no macOS. Usa o servidor do ALVR v20.14 (libalvr_server_core)
// para falar com o app ALVR do Quest, manda a pose da cabeca para o simulador
// (memoria compartilhada) e codifica em H.264 (VideoToolbox, chip M3) os
// quadros lado a lado que o simulador entrega.
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <sys/mman.h>
#include <unistd.h>
#include "vq_shared.h"

// ---------------- API C do ALVR (alvr/server_core/src/c_api.rs) ----------------
typedef struct { float left, right, up, down; } AlvrFov;
typedef struct { float x, y, z, w; } AlvrQuat;
typedef struct { AlvrQuat orientation; float position[3]; } AlvrPose;
typedef struct { AlvrPose pose; float linear_velocity[3]; float angular_velocity[3]; } AlvrDeviceMotion;
typedef struct { uint64_t device_id; float gauge_value; bool is_plugged; } AlvrBatteryInfo;
typedef struct { uint32_t game_render_width, game_render_height, stream_width, stream_height; } AlvrTargetConfig;
typedef struct { float bitrate_bps; float framerate; } AlvrDynamicEncoderParams;

// enum Rust #[repr(u8)] com dados: tag de 1 byte + uniao dos dados
enum {
  ALVR_CLIENT_CONNECTED = 0,
  ALVR_CLIENT_DISCONNECTED = 1,
  ALVR_BATTERY = 2,
  ALVR_PLAYSPACE_SYNC = 3,
  ALVR_VIEWS_CONFIG = 4,
  ALVR_TRACKING_UPDATED = 5,
  ALVR_BUTTONS_UPDATED = 6,
  ALVR_REQUEST_IDR = 7,
  ALVR_CAPTURE_FRAME = 8,
  ALVR_RESTART_PENDING = 9,
  ALVR_SHUTDOWN_PENDING = 10,
};
// Rust #[repr(u8)] enum: cada variante e um struct C {u8 tag; campos...},
// entao o deslocamento dos dados depende do alinhamento de cada variante.
typedef struct { uint8_t tag; AlvrPose local_view_transform[2]; AlvrFov fov[2]; } AlvrEvViews;   // dados em +4
typedef struct { uint8_t tag; uint64_t sample_timestamp_ns; } AlvrEvTracking;                    // dados em +8
typedef union {
  uint8_t tag;
  AlvrEvViews views;
  AlvrEvTracking tracking;
  uint8_t raw[256];
} AlvrEvent;

extern uint64_t alvr_get_time_ns(void);
extern uint64_t alvr_path_to_id(const char* path);
extern void alvr_initialize_environment(const char* config_dir, const char* log_dir);
extern void alvr_initialize_logging(const char* session_log_path, const char* crash_log_path);
extern AlvrTargetConfig alvr_initialize(void);
extern void alvr_start_connection(void);
extern bool alvr_poll_event(AlvrEvent* out_event, uint64_t timeout_ns);
extern bool alvr_get_device_motion(uint64_t device_id, uint64_t sample_timestamp_ns, AlvrDeviceMotion* out);
extern void alvr_set_video_config_nals(uint8_t codec, const uint8_t* buffer, int32_t len);
extern void alvr_send_video_nal(uint64_t timestamp_ns, uint8_t* buffer, int32_t len, bool is_idr);
extern bool alvr_get_dynamic_encoder_params(AlvrDynamicEncoderParams* out);
extern void alvr_report_composed(uint64_t timestamp_ns, uint64_t offset_ns);
extern void alvr_report_present(uint64_t timestamp_ns, uint64_t offset_ns);
extern void alvr_shutdown(void);

// ---------------- estado ----------------
static VQHeader* gShm;
static uint64_t gHeadId;
static atomic_bool gForceIDR = true;
static atomic_bool gRunning = true;
static VTCompressionSessionRef gEncoder;
static uint32_t gEncW, gEncH;
static float gBitrate = 30e6f;
static NSData* gLastConfig;

static void Log(NSString* fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  NSString* s = [[NSString alloc] initWithFormat:fmt arguments:ap];
  va_end(ap);
  printf("[vq_server] %s\n", s.UTF8String);
  fflush(stdout);
}

static void OpenShm(uint32_t eyeW, uint32_t eyeH, float heightOffset) {
  int fd = open(VQ_SHM_PATH, O_RDWR | O_CREAT, 0666);
  if (fd < 0 || ftruncate(fd, VQ_FILE_SIZE) != 0) {
    Log(@"ERRO: nao consegui criar %s", VQ_SHM_PATH);
    exit(1);
  }
  fchmod(fd, 0666);
  gShm = mmap(NULL, VQ_FILE_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  close(fd);
  memset(gShm, 0, sizeof(VQHeader));
  gShm->serverPid = getpid();
  gShm->eyeWidth = eyeW;
  gShm->eyeHeight = eyeH;
  gShm->heightOffset = heightOffset;
  gShm->headPos[1] = 1.6f;
  gShm->headRot[3] = 1;
  for (int e = 0; e < 2; e++) {
    gShm->eyePos[e][0] = e ? 0.032f : -0.032f;
    gShm->eyeRot[e][3] = 1;
    for (int i = 0; i < 4; i++) gShm->tangents[e][i] = 1.0f;
  }
  __sync_synchronize();
  gShm->magic = VQ_MAGIC;
}

// ---------------- codificador H.264 ----------------
static void AppendAnnexB(NSMutableData* out, const uint8_t* nal, size_t len) {
  static const uint8_t start[4] = {0, 0, 0, 1};
  [out appendBytes:start length:4];
  [out appendBytes:nal length:len];
}

static void EncodedCallback(void* ref, void* frameRef, OSStatus status, VTEncodeInfoFlags flags,
                            CMSampleBufferRef sample) {
  if (status != noErr || !sample || !CMSampleBufferDataIsReady(sample)) return;
  uint64_t ts = (uint64_t)(uintptr_t)frameRef;
  CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sample, false);
  bool keyframe = true;
  if (atts && CFArrayGetCount(atts) > 0) {
    CFDictionaryRef a = CFArrayGetValueAtIndex(atts, 0);
    keyframe = !CFDictionaryContainsKey(a, kCMSampleAttachmentKey_NotSync);
  }
  NSMutableData* out = [NSMutableData data];
  if (keyframe) {
    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sample);
    NSMutableData* config = [NSMutableData data];
    size_t count = 0;
    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, NULL, NULL, &count, NULL);
    for (size_t i = 0; i < count; i++) {
      const uint8_t* ps;
      size_t psLen;
      if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &ps, &psLen, NULL, NULL) == noErr)
        AppendAnnexB(config, ps, psLen);
    }
    if (![config isEqualToData:gLastConfig]) {
      gLastConfig = config;
      alvr_set_video_config_nals(0 /* H264 */, config.bytes, (int32_t)config.length);
      Log(@"configuracao do video enviada (%lu bytes)", (unsigned long)config.length);
    }
    [out appendData:config];
  }
  CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
  size_t total = 0;
  char* data = NULL;
  if (CMBlockBufferGetDataPointer(block, 0, NULL, &total, &data) != noErr) return;
  size_t off = 0;
  while (off + 4 <= total) {  // AVCC (tamanho de 4 bytes) -> Annex B
    uint32_t n = CFSwapInt32BigToHost(*(uint32_t*)(data + off));
    off += 4;
    if (off + n > total) break;
    AppendAnnexB(out, (uint8_t*)data + off, n);
    off += n;
  }
  alvr_report_present(ts, 0);
  alvr_send_video_nal(ts, out.mutableBytes, (int32_t)out.length, keyframe);
}

static void SetBitrate(float bps) {
  if (!gEncoder) return;
  int32_t v = (int32_t)bps;
  CFNumberRef n = CFNumberCreate(NULL, kCFNumberSInt32Type, &v);
  VTSessionSetProperty(gEncoder, kVTCompressionPropertyKey_AverageBitRate, n);
  CFRelease(n);
}

static void CreateEncoder(uint32_t w, uint32_t h) {
  if (gEncoder) {
    VTCompressionSessionInvalidate(gEncoder);
    CFRelease(gEncoder);
    gEncoder = NULL;
  }
  NSDictionary* spec = @{
    (__bridge NSString*)kVTVideoEncoderSpecification_EnableLowLatencyRateControl : @YES,
  };
  OSStatus st = VTCompressionSessionCreate(NULL, w, h, kCMVideoCodecType_H264, (__bridge CFDictionaryRef)spec,
                                           NULL, NULL, EncodedCallback, NULL, &gEncoder);
  if (st != noErr) {
    Log(@"modo baixa latencia indisponivel (%d), usando modo normal", (int)st);
    st = VTCompressionSessionCreate(NULL, w, h, kCMVideoCodecType_H264, NULL, NULL, NULL, EncodedCallback, NULL,
                                    &gEncoder);
  }
  if (st != noErr) {
    Log(@"ERRO criando codificador H.264: %d", (int)st);
    return;
  }
  VTSessionSetProperty(gEncoder, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
  VTSessionSetProperty(gEncoder, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
  VTSessionSetProperty(gEncoder, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel);
  int32_t gop = 100000;
  CFNumberRef g = CFNumberCreate(NULL, kCFNumberSInt32Type, &gop);
  VTSessionSetProperty(gEncoder, kVTCompressionPropertyKey_MaxKeyFrameInterval, g);
  CFRelease(g);
  SetBitrate(gBitrate);
  VTCompressionSessionPrepareToEncodeFrames(gEncoder);
  gEncW = w;
  gEncH = h;
  Log(@"codificador H.264 pronto: %ux%u (lado a lado)", w, h);
}

static void* EncodeThread(void* arg) {
  uint32_t lastSeq = gShm->frameSeq;
  CVPixelBufferPoolRef pool = NULL;
  uint32_t poolW = 0, poolH = 0;
  uint64_t frames = 0;
  while (gRunning) {
    if (!gShm->active || gShm->frameSeq == lastSeq) {
      usleep(1000);
      continue;
    }
    lastSeq = gShm->frameSeq;
    __sync_synchronize();
    uint32_t slot = gShm->frameSlot % VQ_SLOTS;
    uint64_t ts = gShm->slotTimestampNs[slot];
    uint32_t w = gShm->eyeWidth * 2, h = gShm->eyeHeight;
    if (!gEncoder || w != gEncW || h != gEncH) CreateEncoder(w, h);
    if (!gEncoder) continue;
    if (!pool || poolW != w || poolH != h) {
      if (pool) CVPixelBufferPoolRelease(pool);
      NSDictionary* attrs = @{
        (__bridge NSString*)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
        (__bridge NSString*)kCVPixelBufferWidthKey : @(w),
        (__bridge NSString*)kCVPixelBufferHeightKey : @(h),
        (__bridge NSString*)kCVPixelBufferIOSurfacePropertiesKey : @{},
      };
      CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attrs, &pool);
      poolW = w;
      poolH = h;
    }
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &pb) != kCVReturnSuccess) continue;
    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t* dst = CVPixelBufferGetBaseAddress(pb);
    size_t dstStride = CVPixelBufferGetBytesPerRow(pb);
    const uint8_t* src = VQSlot(gShm, slot);
    for (uint32_t y = 0; y < h; y++) memcpy(dst + y * dstStride, src + (size_t)y * w * 4, (size_t)w * 4);
    CVPixelBufferUnlockBaseAddress(pb, 0);

    AlvrDynamicEncoderParams params;
    if (alvr_get_dynamic_encoder_params(&params) && params.bitrate_bps > 1e6f &&
        fabsf(params.bitrate_bps - gBitrate) > 1e6f) {
      gBitrate = params.bitrate_bps;
      SetBitrate(gBitrate);
    }
    NSDictionary* props = nil;
    if (atomic_exchange(&gForceIDR, false))
      props = @{(__bridge NSString*)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES};
    alvr_report_composed(ts, 0);
    VTCompressionSessionEncodeFrame(gEncoder, pb, CMTimeMake((int64_t)(ts / 1000), 1000000), kCMTimeInvalid,
                                    (__bridge CFDictionaryRef)props, (void*)(uintptr_t)ts, NULL);
    CVPixelBufferRelease(pb);
    if ((++frames % 450) == 1) Log(@"quadros codificados: %llu (bitrate %.0f Mbps)", frames, gBitrate / 1e6);
  }
  return NULL;
}

static float Tan(float a) { return tanf(fabsf(a)); }

static void OnSignal(int s) {
  gRunning = false;
  if (gShm) gShm->active = 0;
  _exit(0);
}

int main(int argc, const char** argv) {
  @autoreleasepool {
    if (argc < 4) {
      printf("uso: vq_server <pasta_config> <largura_olho> <altura_olho> [ajuste_altura]\n");
      return 1;
    }
    signal(SIGINT, OnSignal);
    signal(SIGTERM, OnSignal);
    NSString* dir = [NSString stringWithUTF8String:argv[1]];
    uint32_t eyeW = (uint32_t)atoi(argv[2]), eyeH = (uint32_t)atoi(argv[3]);
    float heightOffset = argc > 4 ? (float)atof(argv[4]) : -1.5f;
    OpenShm(eyeW, eyeH, heightOffset);
    Log(@"memoria compartilhada pronta (%ux%u por olho). Esperando o simulador e o Quest...", eyeW, eyeH);

    alvr_initialize_environment(dir.UTF8String, dir.UTF8String);
    alvr_initialize_logging([dir stringByAppendingPathComponent:@"session_log.txt"].UTF8String,
                            [dir stringByAppendingPathComponent:@"crash_log.txt"].UTF8String);
    AlvrTargetConfig cfg = alvr_initialize();
    Log(@"ALVR iniciado (config: render %ux%u, stream %ux%u)", cfg.game_render_width, cfg.game_render_height,
        cfg.stream_width, cfg.stream_height);
    gHeadId = alvr_path_to_id("/user/head");
    alvr_start_connection();

    pthread_t th;
    pthread_create(&th, NULL, EncodeThread, NULL);

    uint64_t lastSimSeq = 0, lastCheck = 0;
    while (gRunning) {
      AlvrEvent ev;
      memset(&ev, 0, sizeof ev);
      ev.tag = 0xFF;  // eventos que o ALVR nao preenche (propriedades do SteamVR) ficam 0xFF
      if (alvr_poll_event(&ev, 100000000ull)) {
        switch (ev.tag) {
          case ALVR_CLIENT_CONNECTED:
            if (gShm->active) break;
            Log(@"Quest CONECTADO");
            gShm->active = 1;
            atomic_store(&gForceIDR, true);
            break;
          case ALVR_CLIENT_DISCONNECTED:
            Log(@"Quest desconectado");
            gShm->active = 0;
            break;
          case ALVR_VIEWS_CONFIG:
            for (int e = 0; e < 2; e++) {
              AlvrPose p = ev.views.local_view_transform[e];
              AlvrFov f = ev.views.fov[e];
              memcpy(gShm->eyePos[e], p.position, sizeof p.position);
              gShm->eyeRot[e][0] = p.orientation.x;
              gShm->eyeRot[e][1] = p.orientation.y;
              gShm->eyeRot[e][2] = p.orientation.z;
              gShm->eyeRot[e][3] = p.orientation.w;
              gShm->tangents[e][0] = Tan(f.left);
              gShm->tangents[e][1] = Tan(f.right);
              gShm->tangents[e][2] = Tan(f.up);
              gShm->tangents[e][3] = Tan(f.down);
            }
            gShm->viewsSeq++;
            Log(@"olhos: IPD %.1f mm, FOV esq (%.0f %.0f %.0f %.0f) graus",
                (ev.views.local_view_transform[1].position[0] - ev.views.local_view_transform[0].position[0]) * 1000,
                ev.views.fov[0].left * 57.3, ev.views.fov[0].right * 57.3, ev.views.fov[0].up * 57.3,
                ev.views.fov[0].down * 57.3);
            break;
          case ALVR_TRACKING_UPDATED: {
            AlvrDeviceMotion m;
            if (alvr_get_device_motion(gHeadId, ev.tracking.sample_timestamp_ns, &m)) {
              gShm->poseSeq++;
              __sync_synchronize();
              memcpy(gShm->headPos, m.pose.position, sizeof m.pose.position);
              gShm->headRot[0] = m.pose.orientation.x;
              gShm->headRot[1] = m.pose.orientation.y;
              gShm->headRot[2] = m.pose.orientation.z;
              gShm->headRot[3] = m.pose.orientation.w;
              gShm->poseTimestampNs = ev.tracking.sample_timestamp_ns;
              __sync_synchronize();
              gShm->poseSeq++;
            }
            break;
          }
          case ALVR_REQUEST_IDR:
            atomic_store(&gForceIDR, true);
            break;
          case ALVR_RESTART_PENDING:
          case ALVR_SHUTDOWN_PENDING:
            Log(@"ALVR pediu reinicio/encerramento");
            gShm->active = 0;
            alvr_shutdown();
            return 3;
          default:
            break;
        }
      }
      uint64_t now = alvr_get_time_ns();
      if (now - lastCheck > 5000000000ull) {
        lastCheck = now;
        if (gShm->active && gShm->frameSeq == lastSimSeq)
          Log(@"AVISO: o simulador nao esta mandando quadros (rodou o injetar? simPid=%u)", gShm->simPid);
        lastSimSeq = gShm->frameSeq;
      }
    }
  }
  return 0;
}
