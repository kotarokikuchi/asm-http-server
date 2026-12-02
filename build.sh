#!/bin/sh
# Uso: ./build.sh                       -> porta 80, 4 threads
#      PORT=8080 THREADS=16 ./build.sh  -> outra porta / nº de threads
set -e
PORT=${PORT:-80}
THREADS=${THREADS:-4}
as --defsym PORT="$PORT" --defsym THREADS="$THREADS" server.s -o server.o
ld server.o -o server
rm -f server.o
echo "Gerado ./server (porta $PORT, $THREADS threads)"
