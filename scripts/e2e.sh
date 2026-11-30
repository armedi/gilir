#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

port="${GILIR_E2E_PORT:-44557}"
db="$(mktemp -d)/e2e.sqlite"
base="http://127.0.0.1:${port}"

moon build server/cmd/main --target native --release
bin="_build/native/release/build/gilir/server/cmd/main/main.exe"

"$bin" serve --port "$port" --db "$db" >/tmp/gilir-e2e.log 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true' EXIT

for _ in $(seq 1 50); do
  if curl -fsS "$base/api/v1/health" >/dev/null 2>&1; then break; fi
  sleep 0.1
done

export GILIR_URL="$base"
"$bin" project create E2E >/dev/null
"$bin" repo add "$PWD" --project 1 >/dev/null
"$bin" create "E2E task" --repo 1 --body "integration" >/dev/null
"$bin" list | grep -q GILIR-1
"$bin" update GILIR-1 --status in-review >/dev/null
"$bin" show GILIR-1 | grep -q '"status": "in-review"'

curl -fsS "$base/" | grep -q 'assets/app.js'
for origin in https://evil.example http://localhost.evil.example http://127.0.0.1.attacker.test; do
  code="$(curl -sS -o /dev/null -w '%{http_code}' -H "Origin: $origin" \
    -H 'content-type: application/json' \
    -d '{"id":"x","command":"task.list","args":{}}' "$base/api/v1/rpc")"
  test "$code" = "403" || { echo "e2e: origin $origin was not rejected ($code)" >&2; exit 1; }
done
code="$(curl -sS -o /dev/null -w '%{http_code}' -X OPTIONS -H 'Origin: https://evil.example' "$base/api/v1/rpc")"
test "$code" = "403" || { echo "e2e: evil preflight was not rejected" >&2; exit 1; }
code="$(curl -sS -o /dev/null -w '%{http_code}' -H 'Last-Event-ID: not-a-number' "$base/api/v1/events")"
test "$code" = "400" || { echo "e2e: malformed Last-Event-ID was not rejected" >&2; exit 1; }
# A fresh EventSource starts at the live edge; an explicit Last-Event-ID
# replays from the event log.
live="$(timeout 2 curl -sS -N "$base/api/v1/events" 2>/dev/null || true)"
if printf '%s' "$live" | grep -q 'id: 1'; then echo "e2e: fresh SSE replayed history" >&2; exit 1; fi
replay="$(timeout 2 curl -sS -N -H 'Last-Event-ID: 0' "$base/api/v1/events" 2>/dev/null || true)"
printf '%s' "$replay" | grep -q 'id: 1'

kill "$pid"
wait "$pid" || true
echo "e2e: ok"
