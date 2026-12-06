#!/usr/bin/env bash
# Exercise the managed service singleton in an isolated data directory.
set -euo pipefail
cd "$(dirname "$0")/.."

./scripts/build_assets.sh
moon build server/cmd/main --target native --release
bin="_build/native/release/build/gilir/server/cmd/main/main.exe"

export XDG_DATA_HOME="$(mktemp -d)"
export GILIR_SERVICE_PORT="${GILIR_E2E_SERVICE_PORT:-$(scripts/free_port.sh)}"
export GILIR_SERVICE_DB="$XDG_DATA_HOME/gilir.sqlite"
GILIR_E2E_FOREGROUND="${GILIR_E2E_FOREGROUND_PORT:-$(scripts/free_port.sh "$GILIR_SERVICE_PORT")}"
GILIR_E2E_SIGTERM="${GILIR_E2E_SIGTERM_PORT:-$(scripts/free_port.sh "$GILIR_SERVICE_PORT" "$GILIR_E2E_FOREGROUND")}"
unset GILIR_URL
trap '"$bin" service stop >/dev/null 2>&1 || true; rm -rf "$XDG_DATA_HOME"' EXIT

"$bin" service start >/dev/null
"$bin" service status --json | grep -q '"running": true'
"$bin" service pause >/dev/null
"$bin" service status --json | grep -q '"paused": true'
"$bin" service resume >/dev/null
"$bin" service concurrency 3 >/dev/null
"$bin" service status --json | grep -q '"max_concurrency": 3'

# A second start must be refused while the singleton is alive.
if "$bin" service start >/dev/null 2>&1; then
  echo "service: a second start was accepted" >&2
  exit 1
fi

"$bin" service stop >/dev/null
"$bin" service status --json | grep -q '"running": false'

# Explicit bind and database flags override the managed defaults. A restart
# with only a port override keeps the listener host and database.
remote_db="$XDG_DATA_HOME/remote.sqlite"
"$bin" service start --host 0.0.0.0 --port "$GILIR_E2E_FOREGROUND" --db "$remote_db" >/dev/null
grep -q '"host":"0.0.0.0"' "$XDG_DATA_HOME/gilir/service.json"
if "$bin" service restart --host example.invalid >/dev/null 2>&1; then
  echo "service: an invalid restart bind address was accepted" >&2
  exit 1
fi
GILIR_URL="http://127.0.0.1:$GILIR_E2E_FOREGROUND" "$bin" project create Remote >/dev/null
"$bin" service restart --port "$GILIR_SERVICE_PORT" >/dev/null
grep -q '"host":"0.0.0.0"' "$XDG_DATA_HOME/gilir/service.json"
GILIR_URL="http://127.0.0.1:$GILIR_SERVICE_PORT" "$bin" project list --json | grep -q Remote
"$bin" service restart --host 127.0.0.1 >/dev/null
grep -q '"host":"127.0.0.1"' "$XDG_DATA_HOME/gilir/service.json"
GILIR_URL="http://127.0.0.1:$GILIR_SERVICE_PORT" "$bin" project list --json | grep -q Remote
"$bin" service stop >/dev/null

# The Go schema must be refused before initialization changes the database.
legacy_db="$XDG_DATA_HOME/legacy.sqlite"
python3 - "$legacy_db" <<'PY'
import sqlite3
import sys

with sqlite3.connect(sys.argv[1]) as db:
    db.execute("CREATE TABLE tasks (seq INTEGER PRIMARY KEY, id TEXT GENERATED ALWAYS AS ('GILIR-' || seq) STORED)")
    db.execute("INSERT INTO tasks (seq) VALUES (1)")
PY
if GILIR_DB="$legacy_db" "$bin" serve --port "$GILIR_E2E_FOREGROUND" >"$XDG_DATA_HOME/legacy.log" 2>&1; then
  echo "serve: a Go-era database was accepted" >&2
  exit 1
fi
grep -q 'uses the Go-era schema.*move or remove the database' "$XDG_DATA_HOME/legacy.log"
python3 - "$legacy_db" <<'PY'
import sqlite3
import sys

with sqlite3.connect(sys.argv[1]) as db:
    assert db.execute("SELECT name FROM sqlite_master WHERE type = 'table'").fetchall() == [("tasks",)]
    assert db.execute("SELECT id FROM tasks").fetchall() == [("GILIR-1",)]
PY

# Managed controls must not be redirected at an unrelated foreground server.
"$bin" serve --port "$GILIR_E2E_FOREGROUND" --db "$XDG_DATA_HOME/other.sqlite" \
  >/dev/null 2>&1 &
foreground=$!
for _ in $(seq 1 60); do
  curl -fsS "http://127.0.0.1:$GILIR_E2E_FOREGROUND/api/v1/health" >/dev/null 2>&1 && break
  sleep 0.1
done
if GILIR_URL="http://127.0.0.1:$GILIR_E2E_FOREGROUND" "$bin" service pause >/dev/null 2>&1; then
  echo "service: pause reached an unrelated GILIR_URL" >&2
  kill "$foreground" 2>/dev/null || true
  exit 1
fi
paused="$(curl -fsS -H 'content-type: application/json' \
  -d '{"id":"x","command":"service.status","args":{}}' \
  "http://127.0.0.1:$GILIR_E2E_FOREGROUND/api/v1/rpc" | \
  python3 -c 'import json,sys;print(json.load(sys.stdin)["result"]["paused"])')"
test "$paused" = "False" || {
  echo "service: the unrelated server was paused" >&2
  kill "$foreground" 2>/dev/null || true
  exit 1
}
kill "$foreground" 2>/dev/null || true
wait "$foreground" 2>/dev/null || true

# A requested SIGTERM shutdown is a clean stop, not signal death.
"$bin" serve --port "$GILIR_E2E_SIGTERM" --db "$XDG_DATA_HOME/sigterm.sqlite" \
  >/dev/null 2>&1 &
sigterm=$!
for _ in $(seq 1 60); do
  curl -fsS "http://127.0.0.1:$GILIR_E2E_SIGTERM/api/v1/health" >/dev/null 2>&1 && break
  sleep 0.1
done
kill -TERM "$sigterm"
status=0
wait "$sigterm" || status=$?
test "$status" = "0" || {
  echo "service: SIGTERM exited $status instead of 0" >&2
  exit 1
}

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
