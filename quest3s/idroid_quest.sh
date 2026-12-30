#!/bin/bash
# Instala o iDroid (iOS/visionOS no Android) no Meta Quest 3S pelo cabo USB.
# Antes: Quest em modo desenvolvedor e ligado no Mac pelo cabo USB-C.
set -e
cd "$(dirname "$0")"
mkdir -p idroid_quest && cd idroid_quest

echo "== 1/5 ADB (ferramenta do Android) =="
if ! command -v adb >/dev/null 2>&1 && [ ! -x platform-tools/adb ]; then
  curl -L -o pt.zip https://dl.google.com/android/repository/platform-tools-latest-darwin.zip
  unzip -q -o pt.zip && rm pt.zip
fi
ADB=$(command -v adb || echo "$PWD/platform-tools/adb")
"$ADB" start-server >/dev/null
echo "Procurando o Quest... (se aparecer um aviso no oculos, marque 'Sempre permitir' e toque em Permitir)"
"$ADB" wait-for-device
"$ADB" devices -l

echo "== 2/5 Conferindo o Quest =="
{
  echo "modelo: $("$ADB" shell getprop ro.product.model)"
  echo "android: $("$ADB" shell getprop ro.build.version.release)"
  echo "kernel: $("$ADB" shell uname -r)"
  echo "cpu: $("$ADB" shell cat /proc/cpuinfo | grep -m1 -i features)"
  echo "memoria: $("$ADB" shell cat /proc/meminfo | head -1)"
  echo "espaco: $("$ADB" shell df -h /data | tail -1)"
  echo "gpu: $("$ADB" shell dumpsys SurfaceFlinger | grep -m1 -i GLES)"
} | tee quest_info.txt

echo "== 3/5 Baixando o iDroid mais novo =="
URL=$(curl -s https://api.github.com/repos/tiann/iDroid/releases/latest | grep -o '"browser_download_url": *"[^"]*\.apk"' | head -1 | sed 's/.*"\(http[^"]*\)"/\1/')
echo "APK: $URL"
[ -n "$URL" ] || { echo "ERRO: nao achei o APK no GitHub"; exit 1; }
curl -L -o iDroid.apk "$URL"

echo "== 4/5 Instalando no Quest =="
"$ADB" install -r iDroid.apk

echo "== 5/5 Liberando os processos (limite de 'phantom processes' do Android) =="
"$ADB" shell settings put global settings_enable_monitor_phantom_procs false || true
"$ADB" shell device_config set_sync_disabled_for_tests persistent || true
"$ADB" shell device_config put activity_manager max_phantom_processes 2147483647 || true
echo "max_phantom_processes = $("$ADB" shell device_config get activity_manager max_phantom_processes)"

echo
echo "PRONTO. No Quest: Biblioteca > Fontes desconhecidas > iDroid."
echo "Na tela inicial escolha visionOS. Se travar no primeiro quadro: Ajustes > Display and graphics > GPU Driver > Turnip, Safe (No UBWC)."
