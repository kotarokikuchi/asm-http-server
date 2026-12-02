#!/bin/bash
# dev.sh - hot reload do servidor em Assembly.
#
# Observa server.s; a cada alteração salva:
#   1. monta uma build de desenvolvimento (--defsym DEV=1, com live reload no navegador)
#   2. se compilar, derruba o servidor antigo e sobe o novo
#   3. se NÃO compilar, mostra o erro e mantém o servidor antigo no ar
# A aba aberta no navegador recarrega sozinha quando o HTML servido muda.
#
# Uso: ./dev.sh                       (porta 8080, 4 threads)
#      PORT=9000 THREADS=2 ./dev.sh
#      sudo PORT=80 ./dev.sh          (porta 80 exige root)

set -u
cd "$(dirname "$0")"

PORT=${PORT:-8080}
THREADS=${THREADS:-4}
TIMEOUT=${TIMEOUT:-10}
SRC=server.s
OUT=.dev
BIN=$OUT/server
PID=""

mkdir -p "$OUT"

log() { printf '\033[36m[dev %s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*"; }

build() {
    as --defsym PORT="$PORT" --defsym THREADS="$THREADS" --defsym TIMEOUT="$TIMEOUT" --defsym DEV=1 \
        "$SRC" -o "$OUT/server.o" && ld "$OUT/server.o" -o "$OUT/server.new"
}

stop() {
    if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
        kill "$PID" 2>/dev/null
        wait "$PID" 2>/dev/null
    fi
    PID=""
}

start() {
    mv -f "$OUT/server.new" "$BIN"
    "$BIN" &
    PID=$!
    sleep 0.2
    if kill -0 "$PID" 2>/dev/null; then
        log "servidor no ar: http://localhost:$PORT/ (pid $PID)"
    else
        log "o servidor encerrou logo após iniciar (porta $PORT em uso?)"
        PID=""
    fi
}

reload() {
    if build; then
        stop
        start
    else
        log "erro de compilação: servidor anterior mantido no ar"
    fi
}

mtime() { stat -c %y "$SRC" 2>/dev/null; }

trap 'echo; log "encerrando"; stop; exit 0' INT TERM HUP

log "observando $SRC (Ctrl+C para sair)"
reload
last=$(mtime)

while true; do
    sleep 0.3
    now=$(mtime)
    [ -z "$now" ] && continue            # arquivo sendo regravado pelo editor
    if [ "$now" != "$last" ]; then
        sleep 0.2                         # espera o editor terminar de gravar
        last=$(mtime)
        log "$SRC alterado, recompilando..."
        reload
    fi
done
