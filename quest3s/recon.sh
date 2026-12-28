#!/bin/bash
# Passo 1: coleta informacoes do Xcode/visionOS para adaptar o projeto.
# Nao altera nada no sistema. Gera a pasta quest3s/relatorio.
cd "$(dirname "$0")"
OUT="$PWD/relatorio"
rm -rf "$OUT"; mkdir -p "$OUT"
exec > >(tee "$OUT/relatorio.txt") 2>&1

echo "== Sistema =="; sw_vers; uname -m
echo "== Xcode =="; xcodebuild -version
SDK=$(xcrun --sdk xrsimulator --show-sdk-path)
echo "SDK: $SDK"

echo "== Headers do CompositorServices =="
H="$SDK/System/Library/Frameworks/CompositorServices.framework/Headers"
ls "$H"
mkdir -p "$OUT/headers" && cp -R "$H/" "$OUT/headers/" 2>/dev/null
grep -ho 'cp_[a-z_0-9]*(' "$H"/*.h | sort -u > "$OUT/funcoes_cp.txt"
wc -l "$OUT/funcoes_cp.txt"

echo "== Simuladores =="
xcrun simctl list devices available | grep -i -E "vision|==" 
UDID=$(xcrun simctl list devices available | grep -i "Apple Vision Pro" | head -1 | grep -oE '[0-9A-F-]{36}')
echo "Vision Pro UDID: $UDID"
if [ -n "$UDID" ]; then
  xcrun simctl boot "$UDID" 2>/dev/null
  open -a Simulator
  echo "Esperando o simulador ligar (40s)..."
  xcrun simctl bootstatus "$UDID" -b >/dev/null 2>&1
  sleep 40
fi

echo "== Processos do simulador que usam CompositorServices =="
for pid in $(pgrep -f "xrOS|visionOS|XROS" ); do
  if lsof -p "$pid" 2>/dev/null | grep -q CompositorServices; then
    echo "$pid $(ps -o comm= -p $pid)"
  fi
done | tee "$OUT/processos_compositor.txt"

echo "== Exports do CompositorServices no runtime =="
RT=$(xcrun simctl runtime list -j 2>/dev/null | grep -o '"runtimeBundlePath" : "[^"]*xrOS[^"]*"' | head -1 | sed 's/.*: "//;s/"$//')
[ -z "$RT" ] && RT=$(ls -d /Library/Developer/CoreSimulator/Volumes/xrOS_*/Library/Developer/CoreSimulator/Profiles/Runtimes/*.simruntime 2>/dev/null | head -1)
echo "Runtime: $RT"
CSBIN=$(find "$RT" -path "*CompositorServices.framework/CompositorServices" 2>/dev/null | head -1)
echo "Binario: $CSBIN"
if [ -n "$CSBIN" ]; then
  nm -gU "$CSBIN" 2>/dev/null | awk '{print $3}' | grep -E '^_cp_' | sort -u > "$OUT/exports_cp.txt"
else
  # runtime em dyld shared cache: usa dyld_info se existir
  CACHE=$(find "$RT" -name "dyld_sim_shared_cache_arm64*" 2>/dev/null | grep -v '\.' | head -1)
  echo "Cache: $CACHE"
  xcrun dyld_info -exports -platform xros_simulator "$CACHE" 2>/dev/null | grep -A100000 CompositorServices | grep -oE '_cp_[A-Za-z0-9_]+' | sort -u > "$OUT/exports_cp.txt"
fi
wc -l "$OUT/exports_cp.txt"

echo "== Fim. Relatorio em: $OUT =="
