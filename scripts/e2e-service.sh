#!/usr/bin/env bash
# Exercise the managed service singleton in an isolated data directory.
set -euo pipefail
cd "$(dirname "$0")/.."

moon build server/cmd/main --target native --release
bin="_build/native/release/build/gilir/server/cmd/main/main.exe"

export XDG_DATA_HOME="$(mktemp -d)"
export GILIR_SERVICE_PORT="${GILIR_E2E_SERVICE_PORT:-44559}"
export GILIR_SERVICE_DB="$XDG_DATA_HOME/gilir.sqlite"
unset GILIR_URL
trap '"$bin" service stop >/dev/null 2>&1 || true; rm -rf "$XDG_DATA_HOME"' EXIT

"$bin" service start >/dev/null
"$bin" service status | grep -q '"running": true'
"$bin" service pause >/dev/null
"$bin" service status | grep -q '"paused": true'
"$bin" service resume >/dev/null
"$bin" service concurrency 3 >/dev/null
"$bin" service status | grep -q '"max_concurrency": 3'

# A second start must be refused while the singleton is alive.
if "$bin" service start >/dev/null 2>&1; then
  echo "service: a second start was accepted" >&2
  exit 1
fi

"$bin" service stop >/dev/null
"$bin" service status | grep -q '"running": false'

# Bind conflicts must fail instead of printing "listening" and exiting 0.
"$bin" serve --port "$GILIR_SERVICE_PORT" --db "$XDG_DATA_HOME/a.sqlite" \
  >/dev/null 2>&1 &
first=$!
sleep 0.7
if "$bin" serve --port "$GILIR_SERVICE_PORT" --db "$XDG_DATA_HOME/b.sqlite" >/dev/null 2>&1; then
  echo "serve: a port conflict was reported as success" >&2
  kill "$first" 2>/dev/null || true
  exit 1
fi
kill "$first" 2>/dev/null || true
wait "$first" 2>/dev/null || true

echo "service: ok"
