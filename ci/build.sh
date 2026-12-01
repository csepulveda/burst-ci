#!/usr/bin/env bash
# Compila FFmpeg y corre sus tests en la máquina actual, midiendo cada etapa.
#   ci/build.sh <id> "<nombre>"   ->  results/<id>.json + tabla en el resumen del job
set -euo pipefail

FFMPEG_VERSION=9.1
FFMPEG_SHA256=1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433

ID="${1:?uso: ci/build.sh <id> <nombre>}"
NAME="${2:-$ID}"
JOBS="${JOBS:-$(nproc)}"
ROOT="$(pwd)"
WORK="${RUNNER_TEMP:-/tmp}/ffmpeg-$ID"
mkdir -p "$ROOT/results" "$WORK"

CPU="$(lscpu | sed -n 's/^Model name: *//p' | head -1)"
if [ -z "$CPU" ] || [ "$CPU" = "-" ]; then CPU="$(lscpu | sed -n 's/^Vendor ID: *//p' | head -1)"; fi
echo "### $NAME: $(uname -m), $JOBS hilos, CPU: $CPU"

now() { date +%s; }

# 1) Fuente (verificada con sha256)
s=$(now)
curl -fsSL "https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz" -o "$WORK/src.tar.xz"
echo "$FFMPEG_SHA256  $WORK/src.tar.xz" | sha256sum -c --quiet
tar -xJf "$WORK/src.tar.xz" -C "$WORK" --strip-components=1
t_download=$(( $(now) - s ))
cd "$WORK"

# 2) configure + compilar ffmpeg y checkasm (el test del assembly SIMD)
s=$(now)
./configure --disable-doc --disable-debug > configure.log 2>&1 || { tail -30 configure.log; exit 1; }
t_configure=$(( $(now) - s ))

s=$(now)
make -s -j"$JOBS" ffmpeg checkasm > build.log 2>&1 || { tail -40 build.log; exit 1; }
t_build=$(( $(now) - s ))

# 3) Tests: checkasm compara cada función en assembly (SSE/AVX2 o NEON) contra su versión en C
#    en ESTA CPU; fate-acodec codifica/decodifica audio y compara con referencias.
s=$(now)
tests/checkasm/checkasm > checkasm.log 2>&1 || { tail -40 checkasm.log; exit 1; }
checkasm_line="$(tail -1 checkasm.log)"
checkasm_tests="$(grep -oE '[0-9]+ tests passed' checkasm.log | grep -oE '[0-9]+' | tail -1)"
make -s -j"$JOBS" fate-acodec > fate.log 2>&1 || { tail -40 fate.log; exit 1; }
fate_tests="$(grep -c '^TEST' fate.log || true)"
t_test=$(( $(now) - s ))

# 4) Benchmark: 60 s de video 1080p sintético con el encoder mpeg4
s=$(now)
./ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc2=size=1920x1080:rate=30 -t 60 \
  -c:v mpeg4 -q:v 3 -threads "$JOBS" -f null -
t_encode=$(( $(now) - s ))

total=$(( t_download + t_configure + t_build + t_test + t_encode ))
cat > "$ROOT/results/$ID.json" <<JSON
{"id":"$ID","name":"$NAME","arch":"$(uname -m)","cpu":"$CPU","threads":$JOBS,
 "download":$t_download,"configure":$t_configure,"build":$t_build,"test":$t_test,"encode":$t_encode,"total":$total,
 "checkasm_tests":${checkasm_tests:-0},"fate_tests":${fate_tests:-0},"checkasm":"$checkasm_line"}
JSON

echo "$checkasm_line"
printf 'descarga %ss | configure %ss | build %ss | tests %ss | encode %ss | total %ss\n' \
  "$t_download" "$t_configure" "$t_build" "$t_test" "$t_encode" "$total"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### $NAME"
    echo "\`$(uname -m)\` · $JOBS hilos · $CPU"
    echo
    echo "| configure | build | tests | encode 1080p | total |"
    echo "|---|---|---|---|---|"
    echo "| ${t_configure}s | ${t_build}s | ${t_test}s | ${t_encode}s | **${total}s** |"
    echo
    echo "\`$checkasm_line\` · fate-acodec: $fate_tests tests"
  } >> "$GITHUB_STEP_SUMMARY"
fi
