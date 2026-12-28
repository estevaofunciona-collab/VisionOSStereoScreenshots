#!/bin/bash
# Passo 2: compila a sonda e coloca dentro do backboardd do simulador.
# Para desfazer: desligue e ligue o simulador de novo.
set -e
cd "$(dirname "$0")"
OUT="$PWD/relatorio"; mkdir -p "$OUT"
LOG=/tmp/visionquest_probe.log
rm -f "$LOG"
exec > >(tee "$OUT/probe_saida.txt") 2>&1

echo "== Compilando a sonda =="
xcrun -sdk xrsimulator clang -target arm64-apple-xros26.0-simulator -dynamiclib \
  -fobjc-arc -fmodules -Os -Wall -o probe.dylib probe.m
codesign -f -s - probe.dylib
file probe.dylib

echo "== Servicos do simulador =="
xcrun simctl spawn booted launchctl list > "$OUT/servicos.txt" || true
grep -iE "backboard|render|composit|reality|mrui|spring|carousel|xr" "$OUT/servicos.txt" || true

echo "== Colocando a sonda no backboardd =="
xcrun simctl spawn booted launchctl debug "user/$UID/com.apple.backboardd" \
  --environment DYLD_INSERT_LIBRARIES="$PWD/probe.dylib" VQ_PROBE_LOG="$LOG"
xcrun simctl spawn booted launchctl kill TERM "user/$UID/com.apple.backboardd"
echo "Esperando 25s... (o simulador pode piscar ou reiniciar a tela, e normal)"
sleep 25
echo "== Log da sonda =="
cat "$LOG" 2>/dev/null | tee "$OUT/probe.log" || echo "SEM LOG: a sonda nao carregou"
echo "== Fim do passo 2 =="
