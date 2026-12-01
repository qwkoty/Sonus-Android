#!/bin/bash
set -uo pipefail
BASE="https://a6c51d3f614370b4d.app.workbuddy.host"
Q="?sharecode=YVUTEIJW2I"
F="$1"; NAME="${2:-$(basename "$F")}"; TYPE="${3:-zip}"
CJ="$(dirname "$0")/.wbck.txt"
CHUNK=$((1024*1024)); SIZE=$(stat -c%s "$F"); TOTAL=$(( (SIZE+CHUNK-1)/CHUNK ))
UA='Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 Chrome/131 Mobile Safari/537.36'
curl -sS -c "$CJ" -A "$UA" -o /dev/null "$BASE/$Q"
R=$(curl -sS -b "$CJ" -A "$UA" -X POST "$BASE/api/chunk/init$Q" -H 'Content-Type: application/json' \
  -d "{\"name\":\"$NAME\",\"type\":\"$TYPE\",\"size\":$SIZE,\"total\":$TOTAL}")
UPID=$(printf '%s' "$R" | sed -n 's/.*"uploadId":"\([^"]*\)".*/\1/p')
[ -n "$UPID" ] || { echo "init failed: $R"; exit 1; }
i=0; OFF=0; P="$(dirname "$0")/.part.bin"
while [ $OFF -lt $SIZE ]; do
  dd if="$F" of="$P" bs=$CHUNK skip=$i count=1 status=none
  SZ=$(stat -c%s "$P")
  curl -sS -b "$CJ" -A "$UA" -X POST "$BASE/api/chunk$Q" -H 'Content-Type: application/octet-stream' \
    -H "X-Upload-Id: $UPID" -H "X-Chunk-Index: $i" --data-binary @"$P" -o /dev/null
  OFF=$((OFF+SZ)); i=$((i+1))
done
curl -sS -b "$CJ" -A "$UA" -X POST "$BASE/api/chunk/complete$Q" -H 'Content-Type: application/json' \
  -d "{\"uploadId\":\"$UPID\"}"; echo
