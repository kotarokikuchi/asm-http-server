#!/bin/sh
# Uso: ./build.sh                       -> porta 80, 4 threads
#      PORT=8080 THREADS=16 ./build.sh  -> outra porta / nº de threads
#      TIMEOUT=30 ./build.sh            -> tempo limite das conexões, em segundos
set -e
PORT=${PORT:-80}
THREADS=${THREADS:-4}
TIMEOUT=${TIMEOUT:-10}
as --defsym PORT="$PORT" --defsym THREADS="$THREADS" --defsym TIMEOUT="$TIMEOUT" server.s -o server.o
ld server.o -o server
rm -f server.o
echo "Gerado ./server (porta $PORT, $THREADS threads, timeout ${TIMEOUT}s)"
