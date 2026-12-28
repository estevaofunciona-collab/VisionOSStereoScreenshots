#!/bin/bash
# Passo 3: teste de 3D (2 olhos). Para desfazer: desligue e ligue o simulador.
set -e
cd "$(dirname "$0")"
OUT="$PWD/relatorio"; mkdir -p "$OUT"
rm -f /tmp/visionquest_stereo.log /tmp/visionquest_olho_*.png "$OUT"/olho_*.png
exec > >(tee "$OUT/stereo_saida.txt") 2>&1
echo "== Compilando o teste 3D =="
xcrun -sdk xrsimulator clang -target arm64-apple-xros26.0-simulator -dynamiclib \
  -fobjc-arc -fmodules -Os -Wall -o stereo.dylib stereo.m
codesign -f -s - stereo.dylib
echo "== Colocando no backboardd =="
xcrun simctl spawn booted launchctl debug "user/$UID/com.apple.backboardd" \
  --environment DYLD_INSERT_LIBRARIES="$PWD/stereo.dylib"
xcrun simctl spawn booted launchctl kill TERM "user/$UID/com.apple.backboardd"
echo "Esperando 45s (vai tirar 3 fotos de cada olho)..."
sleep 45
echo "== Log =="
cat /tmp/visionquest_stereo.log 2>/dev/null | tee "$OUT/stereo.log" || echo "SEM LOG"
for f in /tmp/visionquest_olho_*.png; do [ -f "$f" ] && sips -Z 1280 "$f" --out "$OUT/$(basename "$f" | sed 's/visionquest_//')" >/dev/null; done
ls -la "$OUT"/olho_*.png 2>/dev/null || echo "Nenhuma foto"
echo "== Fim do passo 3 =="
