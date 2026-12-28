#!/bin/bash
# VisionQuest: visionOS (simulador do Mac) no Meta Quest via ALVR v20.14.0
# Uso: deixe o Vision Pro ligado no Device Hub e rode ./quest3s/stream/rodar.sh
set -e -o pipefail
cd "$(dirname "$0")"
HERE="$PWD"
EYE_W=1440; EYE_H=1536; HEIGHT_OFFSET=-1.5
ALVR_TAG=v20.14.0

echo "== 1/5 Rust =="
if ! command -v cargo >/dev/null 2>&1; then
  [ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
fi
if ! command -v cargo >/dev/null 2>&1; then
  echo "Falta o Rust. Rode este comando, feche e abra o Terminal, e rode o rodar.sh de novo:"
  echo "  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y"
  exit 1
fi
cargo --version

echo "== 2/5 Servidor do ALVR $ALVR_TAG (a primeira vez demora uns 5-10 min) =="
if [ ! -d alvr ]; then
  git clone --depth 1 --branch "$ALVR_TAG" https://github.com/alvr-org/ALVR alvr
fi
# o ALVR precisa dos headers do OpenVR (submodulo)
(cd alvr && git -c advice.detachedHead=false submodule update --init --depth 1 openvr)
(cd alvr && cargo build -p alvr_server_core 2>&1 | tail -25)
LIB="$HERE/alvr/target/debug/libalvr_server_core.dylib"
[ -f "$LIB" ] || { echo "ERRO: nao gerou $LIB"; exit 1; }

echo "== 3/5 Compilando vq_server (Mac) e visionquest.dylib (simulador) =="
mkdir -p config
# configuracao sempre nova (o macOS nao aceita o buffer "Maximo" do ALVR)
rm -f config/session.json config/session_old.json
cp session.json config/session.json
clang -fobjc-arc -fmodules -O2 -Wall -o vq_server vq_server.m \
  -L"$HERE/alvr/target/debug" -lalvr_server_core -Wl,-rpath,"$HERE/alvr/target/debug" \
  -framework Foundation -framework VideoToolbox -framework CoreMedia -framework CoreVideo
xcrun -sdk xrsimulator clang -target arm64-apple-xros26.0-simulator -dynamiclib \
  -fobjc-arc -fmodules -O2 -Wall -o visionquest.dylib visionquest.m
codesign -f -s - visionquest.dylib

echo "== 4/5 Colocando o VisionQuest no simulador =="
rm -f /tmp/visionquest_sim.log
xcrun simctl spawn booted launchctl debug "user/$UID/com.apple.backboardd" \
  --environment DYLD_INSERT_LIBRARIES="$HERE/visionquest.dylib"
xcrun simctl spawn booted launchctl kill TERM "user/$UID/com.apple.backboardd"
sleep 5

echo "== 5/5 Servidor rodando. Abra o app ALVR no Quest (mesma Wi-Fi). Ctrl+C para parar =="
echo "   (se o macOS perguntar sobre conexoes de rede para o vq_server, clique em Permitir)"
( tail -n +1 -F /tmp/visionquest_sim.log 2>/dev/null | sed 's/^/[simulador] /' ) &
TAILPID=$!
trap 'kill $TAILPID 2>/dev/null' EXIT
while true; do
  set +e
  ./vq_server "$HERE/config" $EYE_W $EYE_H $HEIGHT_OFFSET 2>&1 | tee -a "$HERE/config/vq_server.log"
  rc=${PIPESTATUS[0]}
  set -e
  [ "$rc" = "3" ] || break
  echo "Reiniciando o servidor..."
  sleep 1
done
