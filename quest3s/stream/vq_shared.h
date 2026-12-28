// Memoria compartilhada entre o simulador (visionquest.dylib, dentro do
// backboardd) e o servidor no Mac (vq_server). Os dois abrem o mesmo arquivo.
#pragma once
#include <stdint.h>

#define VQ_SHM_PATH "/tmp/visionquest.shm"
#define VQ_MAGIC 0x56513033u
#define VQ_SLOTS 3
#define VQ_HEADER_SIZE 16384u
#define VQ_MAX_EYE_W 2048u
#define VQ_MAX_EYE_H 2048u
#define VQ_PAGE 16384u
#define VQ_SLOT_SIZE (((VQ_MAX_EYE_W * 2u * VQ_MAX_EYE_H * 4u) + VQ_PAGE - 1u) / VQ_PAGE * VQ_PAGE)
#define VQ_FILE_SIZE (VQ_HEADER_SIZE + VQ_SLOTS * VQ_SLOT_SIZE)

typedef struct {
  uint32_t magic;
  uint32_t serverPid;
  // ---- servidor -> simulador ----
  volatile uint32_t active;     // 1 = Quest conectado e pedindo video
  uint32_t eyeWidth;            // resolucao de cada olho no video
  uint32_t eyeHeight;
  float heightOffset;           // ajuste de altura (m)
  volatile uint32_t poseSeq;    // impar = escrevendo
  float headPos[3];
  float headRot[4];             // x y z w
  uint64_t poseTimestampNs;     // timestamp do ALVR para esta pose
  float eyePos[2][3];           // posicao de cada olho relativa a cabeca
  float eyeRot[2][4];
  float tangents[2][4];         // esquerda, direita, cima, baixo (positivos)
  volatile uint32_t viewsSeq;   // muda quando eyePos/tangents mudam
  // ---- simulador -> servidor ----
  volatile uint32_t simPid;
  volatile uint32_t frameSeq;   // +1 a cada quadro pronto
  volatile uint32_t frameSlot;  // slot do ultimo quadro
  uint64_t slotTimestampNs[VQ_SLOTS];
  volatile uint32_t simLayers;  // camadas vistas pelo simulador
} VQHeader;

static inline uint8_t* VQSlot(void* base, uint32_t slot) {
  return (uint8_t*)base + VQ_HEADER_SIZE + (uint64_t)slot * VQ_SLOT_SIZE;
}
