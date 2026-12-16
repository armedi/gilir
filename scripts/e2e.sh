#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

port="${GILIR_E2E_PORT:-$(scripts/free_port.sh)}"
data="$(mktemp -d)"
db="$data/e2e.sqlite"
base="http://127.0.0.1:${port}"
lan="gilir.lan:$port"
tailnet="gilir.example.ts.net:$port"

./scripts/build_assets.sh
moon build server/cmd/main --target native --release
bin="_build/native/release/build/gilir/server/cmd/main/main.exe"

GILIR_DB="$db" "$bin" serve --port "$port" >"$data/service.log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; rm -rf "$data"' EXIT

for _ in $(seq 1 50); do
  if curl -fsS "$base/api/v1/health" >/dev/null 2>&1; then break; fi
  sleep 0.1
done

export GILIR_URL="$base"
test -f "$db"
"$bin" project create E2E >/dev/null
"$bin" repo add "$PWD" --project 1 >/dev/null
"$bin" create "E2E task" --repo 1 --body "integration" >/dev/null
"$bin" list --all | grep -q GILIR-1
"$bin" update GILIR-1 --status in-review >/dev/null
"$bin" show GILIR-1 --json | grep -q '"status": "in-review"'

curl -fsS "$base/" | grep -q 'assets/app.js'
curl -fsS -D "$data/index.headers" -o "$data/index.html" "$base/"
grep -q 'id="root"' "$data/index.html"
grep -q 'name="theme-color" content="#f2f3f0"' "$data/index.html"
# The document's own CSP governs the browser's font load.
grep -qi "font-src 'self'" "$data/index.headers"
curl -fsS -o "$data/styles.css" "$base/assets/styles.css"
grep -q ':root' "$data/styles.css"
grep -q 'Instrument Sans Variable' "$data/styles.css"
curl -fsS -o "$data/app.js" "$base/assets/app.js"
if grep -q 'dashboard assets were not built' "$data/app.js"; then
  echo "e2e: served placeholder app.js instead of compiled dashboard" >&2
  exit 1
fi

# A vendored font serves as WOFF2 with the static CSP that allows it.
curl -fsS -D "$data/font.headers" -o "$data/font.woff2" \
  "$base/assets/instrument-sans-latin-wght-normal.woff2"
grep -qi '^content-type: font/woff2' "$data/font.headers"
grep -qi "font-src 'self'" "$data/font.headers"
head -c 4 "$data/font.woff2" | grep -q 'wOF2'
grep -q 'rabbita' "$data/app.js"
rpc='{"id":"x","command":"task.list","args":{}}'
# Any Host is served when the Origin matches it: LAN addresses and a tailnet
# reverse proxy both work without a host allowlist (main R21).
curl -fsS -H "Host: $lan" -H "Origin: http://$lan" \
  -H 'content-type: application/json' -d "$rpc" "$base/api/v1/rpc" | grep -q 'GILIR-1'
curl -fsS -H "Host: $tailnet" -H "Origin: https://$tailnet" -H 'X-Forwarded-Proto: https' \
  -H 'content-type: application/json' -d "$rpc" "$base/api/v1/rpc" | grep -q 'GILIR-1'
# main emits no CORS headers and answers OPTIONS with 405 Allow: POST.
code="$(curl -sS -o /dev/null -w '%{http_code}' -X OPTIONS \
  -H "Host: $tailnet" -H "Origin: https://$tailnet" -H 'X-Forwarded-Proto: https' "$base/api/v1/rpc")"
test "$code" = "405" || { echo "e2e: OPTIONS was not 405 ($code)" >&2; exit 1; }
allow="$(curl -sS -D - -o /dev/null -X OPTIONS "$base/api/v1/rpc" | tr -d '\r' | awk 'tolower($1)=="allow:"{print $2}')"
test "$allow" = "POST" || { echo "e2e: OPTIONS Allow header was $allow" >&2; exit 1; }
code="$(curl -sS -o /dev/null -w '%{http_code}' "$base/api/v1/rpc")"
test "$code" = "405" || { echo "e2e: GET /api/v1/rpc was not 405 ($code)" >&2; exit 1; }
# A request without a JSON content type is 415.
code="$(curl -sS -o /dev/null -w '%{http_code}' -H 'content-type: text/plain' \
  -d "$rpc" "$base/api/v1/rpc")"
test "$code" = "415" || { echo "e2e: text/plain RPC was not 415 ($code)" >&2; exit 1; }
for origin in https://evil.example http://localhost.evil.example \
  http://127.0.0.1.attacker.test "http://localhost:$port" "https://127.0.0.1:$port"; do
  code="$(curl -sS -o /dev/null -w '%{http_code}' -H "Origin: $origin" \
    -H 'content-type: application/json' \
    -d "$rpc" "$base/api/v1/rpc")"
  test "$code" = "403" || { echo "e2e: origin $origin was not rejected ($code)" >&2; exit 1; }
done
# Static routes: only the SPA page shapes answer with the entry point.
code="$(curl -sS -o /dev/null -w '%{http_code}' "$base/tasks/GILIR-1")"
test "$code" = "200" || { echo "e2e: task page was not served ($code)" >&2; exit 1; }
code="$(curl -sS -o /dev/null -w '%{http_code}' "$base/random")"
test "$code" = "404" || { echo "e2e: unknown path was not 404 ($code)" >&2; exit 1; }
code="$(curl -sS -o /dev/null -w '%{http_code}' -I "$base/")"
test "$code" = "200" || { echo "e2e: HEAD / was not 200 ($code)" >&2; exit 1; }
code="$(curl -sS -o /dev/null -w '%{http_code}' -H 'Range: bytes=0-9' "$base/assets/app.js")"
test "$code" = "206" || { echo "e2e: ranged app.js was not 206 ($code)" >&2; exit 1; }
code="$(curl -sS -o /dev/null -w '%{http_code}' -H 'Last-Event-ID: not-a-number' "$base/api/v1/events")"
test "$code" = "400" || { echo "e2e: malformed Last-Event-ID was not rejected" >&2; exit 1; }
# A fresh EventSource starts at the live edge; an explicit Last-Event-ID
# replays from the event log.
live="$(timeout 2 curl -sS -N "$base/api/v1/events" 2>/dev/null || true)"
if printf '%s' "$live" | grep -q 'id: 1'; then echo "e2e: fresh SSE replayed history" >&2; exit 1; fi
replay="$(timeout 2 curl -sS -N -H 'Last-Event-ID: 0' \
  -H "Host: $tailnet" -H "Origin: https://$tailnet" -H 'X-Forwarded-Proto: https' \
  "$base/api/v1/events" 2>/dev/null || true)"
printf '%s' "$replay" | grep -q 'id: 1'

kill "$pid"
wait "$pid" || true
echo "e2e: ok"
