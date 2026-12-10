#!/usr/bin/env bash
# Exercise `gilir serve` and the managed service singleton against the built
# binary, in an isolated data directory. Nothing here touches the real
# XDG_DATA_HOME, and every process it starts is stopped on exit.
set -euo pipefail
cd "$(dirname "$0")/.."

./scripts/build_assets.sh
moon build server/cmd/main --target native --release
bin="$PWD/_build/native/release/build/gilir/server/cmd/main/main.exe"

work="$(mktemp -d)"
export XDG_DATA_HOME="$work/data"
export GILIR_SERVICE_PORT="${GILIR_E2E_SERVICE_PORT:-$(scripts/free_port.sh)}"
export GILIR_SERVICE_DB="$work/gilir.sqlite"
# A reserved port: OpenCode is never reachable, and discovery never runs the
# real `opencode` CLI.
export GILIR_OPENCODE_URL="http://127.0.0.1:9"
unset GILIR_URL GILIR_DB GILIR_HOOKS
state="$XDG_DATA_HOME/gilir"
background=()

cleanup() {
  "$bin" service stop >/dev/null 2>&1 || true
  for pid in "${background[@]}"; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  rm -rf "$work"
}
trap cleanup EXIT

fail() {
  echo "service: $*" >&2
  exit 1
}

port() {
  scripts/free_port.sh "$GILIR_SERVICE_PORT"
}

mode() {
  stat -c '%a' "$1"
}

# json_field <file> <key>: one field of a JSON object, as Python prints it.
json_field() {
  python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$1" "$2"
}

# lock_free <db>: whether nothing holds <db>.lock.
lock_free() {
  python3 - "$1.lock" <<'PY'
import fcntl, sys
try:
    f = open(sys.argv[1], "r+")
except FileNotFoundError:
    sys.exit(0)
try:
    fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(1)
PY
}

status_at() {
  curl -fsS -H 'content-type: application/json' \
    -d '{"id":"e2e","command":"service.status","args":{}}' "$1/api/v1/rpc"
}

# wait_line <file>: wait for a foreground serve's startup line.
wait_line() {
  for _ in $(seq 1 100); do
    grep -q 'gilir: service listening on' "$1" 2>/dev/null && return 0
    sleep 0.1
  done
  fail "no startup line in $1: $(cat "$1" 2>/dev/null)"
}

local_url() {
  sed -n 's/.*, local URL \([^ ]*\) (database.*/\1/p' "$1"
}

# --- foreground serve ------------------------------------------------------

fg_db="$work/fg/private/serve.sqlite"
fg_port="$(port)"
"$bin" serve --port "$fg_port" --db "$fg_db" >"$work/fg.out" 2>"$work/fg.err" &
fg=$!
background+=("$fg")
wait_line "$work/fg.err"
status_at "http://127.0.0.1:$fg_port" | grep -q '"running":true'
grep -q 'listening on 127.0.0.1:'"$fg_port"', local URL http://127.0.0.1:'"$fg_port"' ' "$work/fg.err" ||
  fail "startup line: $(cat "$work/fg.err")"
grep -q 'embedded web UI, 0 hooks)' "$work/fg.err" || fail "web note: $(cat "$work/fg.err")"
grep -q "OpenCode http://127.0.0.1:9," "$work/fg.err" || fail "OpenCode endpoint: $(cat "$work/fg.err")"
lock_free "$fg_db" && fail "serve does not hold the database lock"
test "$(mode "$(dirname "$fg_db")")" = 700 || fail "database directory mode $(mode "$(dirname "$fg_db")")"
test "$(mode "$fg_db")" = 600 || fail "database mode $(mode "$fg_db")"
test "$(mode "$fg_db.lock")" = 600 || fail "lock mode $(mode "$fg_db.lock")"
test ! -e "$state" || fail "foreground serve touched $state"
kill -TERM "$fg"
code=0
wait "$fg" || code=$?
test "$code" = 0 || fail "SIGTERM exited $code instead of 0"
test ! -s "$work/fg.out" || fail "serve wrote to stdout: $(cat "$work/fg.out")"
grep -q 'gilir: service shutting down' "$work/fg.err" || fail "no shutdown line: $(cat "$work/fg.err")"
lock_free "$fg_db" || fail "serve left the database lock held"

# A request that is still in flight when the stop arrives finishes: main
# answers it from its shutdown grace rather than cutting the connection.
drain_db="$work/drain/db.sqlite"
drain_port="$(port)"
"$bin" serve --port "$drain_port" --db "$drain_db" >/dev/null 2>"$work/drain.err" &
drain=$!
background+=("$drain")
wait_line "$work/drain.err"
python3 - "$drain_port" >"$work/drain.out" 2>&1 <<'PY2' &
import socket, sys, time
port = int(sys.argv[1])
s = socket.create_connection(("127.0.0.1", port))
s.sendall(("POST /api/v1/rpc HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n"
           "content-type: application/json\r\ncontent-length: 60\r\n\r\n"
           % port).encode())
time.sleep(1.5)
s.sendall(b'{"id":"x","command":"service.status","args":{}}'.ljust(60, b" "))
s.settimeout(10)
print(s.recv(300).split(b"\r\n")[0].decode())
PY2
slow_client=$!
sleep 0.7
kill -TERM "$drain"
code=0
wait "$drain" || code=$?
test "$code" = 0 || fail "drain serve exited $code"
wait "$slow_client" 2>/dev/null || true
grep -q 'HTTP/1.1 200 OK' "$work/drain.out" ||
  fail "an in-flight request was cut during shutdown: $(cat "$work/drain.out")"

# An existing database keeps its mode.
chmod 640 "$fg_db"
"$bin" serve --port "$fg_port" --db "$fg_db" >/dev/null 2>"$work/fg2.err" &
fg=$!
background+=("$fg")
wait_line "$work/fg2.err"
kill -TERM "$fg"
wait "$fg"
test "$(mode "$fg_db")" = 640 || fail "existing database mode changed to $(mode "$fg_db")"

# --json is a usage error for serve.
code=0
"$bin" serve --json --port "$fg_port" --db "$fg_db" >"$work/json.out" 2>"$work/json.err" || code=$?
test "$code" = 2 || fail "serve --json exited $code"
grep -q 'flag --json is not valid' "$work/json.err" || fail "serve --json stderr: $(cat "$work/json.err")"
test ! -s "$work/json.out" || fail "serve --json wrote to stdout"

# localhost and IPv6 literals bind and print a dialable local URL.
for host in localhost ::1 '[::0]' 0.0.0.0; do
  name="$(echo "$host" | tr -c 'a-z0-9\n' '_')"
  "$bin" serve --host "$host" --port "$(port)" --db "$work/$name.sqlite" \
    >/dev/null 2>"$work/$name.err" &
  pid=$!
  background+=("$pid")
  wait_line "$work/$name.err"
  url="$(local_url "$work/$name.err")"
  case "$host" in
    localhost | 0.0.0.0) expect='http://127.0.0.1:' ;;
    *) expect='http://\[::1\]:' ;;
  esac
  echo "$url" | grep -q "^$expect" || fail "$host local URL $url"
  status_at "$url" | grep -q '"running":true' || fail "$host local URL $url does not answer"
  if [ "$host" = 0.0.0.0 ]; then
    # Go's `net.Listen("tcp", "0.0.0.0:p")` binds a dual-stack [::] socket, so
    # an IPv4 wildcard accepts IPv6 clients and reports `[::]:p`.
    serve_port="$(printf '%s' "$url" | sed 's#.*:##')"
    grep -q 'listening on \[::\]:'"$serve_port"',' "$work/$name.err" ||
      fail "0.0.0.0 bound address: $(cat "$work/$name.err")"
    curl -fsS -g "http://[::1]:$serve_port/api/v1/health" >/dev/null ||
      fail "0.0.0.0 did not accept an IPv6 client"
  fi
  kill -TERM "$pid"
  wait "$pid"
done
grep -q 'listening on \[::\]:' "$work/___0_.err" || fail "IPv6 wildcard bound address: $(cat "$work/___0_.err")"

# Interrupting `service start` while its worker is still discovering OpenCode
# reports the cancelled launch like main and must not leave a worker behind.
mkdir -p "$work/startbin"
printf '#!/bin/sh\nif [ "$1" = service ] && [ "$2" = status ]; then sleep 4; fi\n' \
  >"$work/startbin/opencode"
chmod +x "$work/startbin/opencode"
env -u GILIR_OPENCODE_URL PATH="$work/startbin:$PATH" XDG_DATA_HOME="$work/cancelled" \
  "$bin" service start >"$work/cancel.out" 2>"$work/cancel.err" &
cancelled=$!
sleep 1
kill -INT "$cancelled"
code=0
wait "$cancelled" || code=$?
test "$code" = 1 || fail "interrupted start exited $code"
grep -q 'context canceled' "$work/cancel.err" || fail "interrupted start: $(cat "$work/cancel.err")"
sleep 5
if pgrep -f 'GILIR_SERVICE_LISTEN' >/dev/null 2>&1 &&
  pgrep -af 'service-worker' | grep -q "$work/cancelled"; then
  fail "an interrupted start left its worker running"
fi

# A signal during slow OpenCode discovery is still a clean stop.
mkdir -p "$work/bin"
printf '#!/bin/sh\nsleep 5\n' >"$work/bin/opencode"
chmod +x "$work/bin/opencode"
slow_port="$(port)"
env -u GILIR_OPENCODE_URL PATH="$work/bin:$PATH" \
  "$bin" serve --port "$slow_port" --db "$work/slow.sqlite" >/dev/null 2>"$work/slow.err" &
slow=$!
background+=("$slow")
sleep 0.5
kill -TERM "$slow"
started="$(date +%s)"
code=0
wait "$slow" || code=$?
test "$code" = 0 || fail "SIGTERM during discovery exited $code: $(cat "$work/slow.err")"
test $(($(date +%s) - started)) -lt 4 || fail "SIGTERM during discovery waited for discovery"
lock_free "$work/slow.sqlite" || fail "early stop left the database lock held"
if curl -fsS "http://127.0.0.1:$slow_port/api/v1/health" >/dev/null 2>&1; then
  fail "early stop left the port bound"
fi

# --- managed service --------------------------------------------------------

# status and stop on a fresh data directory create nothing.
"$bin" service status --json >"$work/status.json"
test "$(json_field "$work/status.json" running)" = False || fail "fresh status: $(cat "$work/status.json")"
"$bin" service stop --json | grep -q '"stopped": false' || fail "fresh stop"
test ! -e "$state" || fail "status/stop created $state"

"$bin" service start --json >"$work/start.json"
first_pid="$(json_field "$work/start.json" pid)"
"$bin" service start --json >"$work/start2.json" || fail "identical start was refused"
test "$(json_field "$work/start2.json" pid)" = "$first_pid" || fail "identical start launched another worker"
test "$first_pid" != "$$" || fail "service runs inside the launcher"

test "$(mode "$state")" = 700 || fail "state directory mode $(mode "$state")"
for file in service.json service.log service.lock; do
  test "$(mode "$state/$file")" = 600 || fail "$file mode $(mode "$state/$file")"
done
test "$(mode "$GILIR_SERVICE_DB")" = 600 || fail "managed database mode"
test -s "$state/service.log" || fail "service.log is empty while running"
grep -q 'gilir: service listening on' "$state/service.log" || fail "service.log: $(cat "$state/service.log")"
python3 - "$state/service.json" <<'PY'
import json, re, sys
record = json.load(open(sys.argv[1]))
assert record["version"] == 1, record
assert re.fullmatch(r"[0-9a-f]{32}", record["instance"]), record
assert re.fullmatch(r"[0-9a-f]{64}", record["token"]), record
assert record["control_port"] > 0, record
assert isinstance(record["started_at"], int), record
PY
ps -o sid= -p "$first_pid" | grep -qw "$first_pid" || fail "worker is not a session leader"

# status reads local state, never GILIR_URL.
GILIR_URL="http://127.0.0.1:1" "$bin" service status --json >"$work/status.json"
python3 - "$work/status.json" "$GILIR_SERVICE_PORT" "$GILIR_SERVICE_DB" "$state/service.log" <<'PY'
import json, sys
status = json.load(open(sys.argv[1]))
want = ["running", "pid", "host", "port", "url", "db_path", "started_at",
        "log_path", "paused", "max_concurrency", "occupied"]
assert list(status)[:len(want)] == want, list(status)
assert status["running"] is True
assert status["port"] == int(sys.argv[2]), status
assert status["db_path"] == sys.argv[3], status
assert status["log_path"] == sys.argv[4], status
assert status["started_at"].endswith("Z") and "." not in status["started_at"], status
assert "token" not in status and "instance" not in status, status
PY

# A different host, port or database is refused.
for args in "--port $(port)" "--host 0.0.0.0" "--db $work/other.sqlite"; do
  code=0
  # shellcheck disable=SC2086
  "$bin" service start $args >/dev/null 2>"$work/mismatch.err" || code=$?
  test "$code" = 1 || fail "mismatched start ($args) exited $code"
  grep -q 'gilir service stop' "$work/mismatch.err" || fail "mismatched start ($args): $(cat "$work/mismatch.err")"
done

"$bin" service pause >/dev/null
"$bin" service status --json | grep -q '"paused": true'
# A queue result prints updated_at as RFC 3339 text, like main.
"$bin" service resume --json >"$work/queue.json"
python3 - "$work/queue.json" <<'PY'
import json, re, sys
result = json.load(open(sys.argv[1]))
assert re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z",
                    result["updated_at"]), result
PY
# Repeating an already-applied setting is not a write: updated_at stays put.
before="$(json_field "$work/queue.json" updated_at)"
"$bin" service resume --json >"$work/queue2.json"
after="$(json_field "$work/queue2.json" updated_at)"
test "$before" = "$after" || fail "a no-op queue control moved updated_at"
"$bin" service concurrency 3 >/dev/null
"$bin" service status --json | grep -q '"max_concurrency": 3'

# A second serve on the managed database is refused by the database lock.
code=0
"$bin" serve --port "$(port)" --db "$GILIR_SERVICE_DB" >/dev/null 2>"$work/second.err" || code=$?
test "$code" = 1 || fail "second serve exited $code"
grep -q 'another gilir service is already running for' "$work/second.err" || fail "second serve: $(cat "$work/second.err")"

# Queue controls go to the recorded service, never to GILIR_URL.
other_port="$(port)"
"$bin" serve --port "$other_port" --db "$work/other-fg.sqlite" >/dev/null 2>"$work/other.err" &
other=$!
background+=("$other")
wait_line "$work/other.err"
GILIR_URL="http://127.0.0.1:$other_port" "$bin" service pause >/dev/null
GILIR_URL="http://127.0.0.1:$other_port" "$bin" service concurrency 5 >/dev/null
status_at "http://127.0.0.1:$other_port" | grep -q '"paused":false,"max_concurrency":1' ||
  fail "queue controls reached GILIR_URL: $(status_at "http://127.0.0.1:$other_port")"
"$bin" service status --json | grep -q '"max_concurrency": 5' || fail "concurrency missed the managed service"
"$bin" service resume >/dev/null

# A forged record names a live service that answers as another instance: it
# is reported stopped, stop refuses to touch it, and the worker keeps running.
url="$(json_field "$state/service.json" url)"
cp "$state/service.json" "$work/service.json.saved"
python3 - "$state/service.json" <<'PY'
import json, sys
record = json.load(open(sys.argv[1]))
record["instance"] = "f" * 32
record["token"] = "0" * 64
open(sys.argv[1], "w").write(json.dumps(record, indent=2) + "\n")
PY
"$bin" service status --json | grep -q '"running": false' || fail "forged record reported running"
"$bin" service stop --json | grep -q '"stopped": false' || fail "forged record was stopped"
status_at "$url" | grep -q '"running":true' || fail "forged stop killed the live worker"
install -m 600 "$work/service.json.saved" "$state/service.json"
"$bin" service stop --json | grep -q '"stopped": true' || fail "stop did not stop"
"$bin" service stop --json | grep -q '"stopped": false' || fail "second stop"
lock_free "$GILIR_SERVICE_DB" || fail "stop returned before the database lock was released"
test ! -e "$state/service.json" || fail "stop left service.json"
GILIR_URL="http://127.0.0.1:1" "$bin" service status --json >"$work/status.json"
python3 - "$work/status.json" "$state/service.log" <<'PY'
import json, sys
status = json.load(open(sys.argv[1]))
assert status == {"running": False, "log_path": sys.argv[2], "paused": False,
                  "max_concurrency": 0, "occupied": None}, status
PY
if "$bin" service pause >/dev/null 2>"$work/pause.err"; then
  fail "pause succeeded with no service"
fi
grep -q 'gilir service is not running; start it with "gilir service start"' "$work/pause.err"

# A foreground serve that owns the database blocks start before a worker is
# spawned, and no record is published.
code=0
"$bin" service start --db "$work/other-fg.sqlite" >/dev/null 2>"$work/held.err" || code=$?
test "$code" = 1 || fail "start on a served database exited $code"
grep -q 'in use by another gilir process' "$work/held.err" || fail "held start: $(cat "$work/held.err")"
test ! -e "$state/service.json" || fail "refused start published service.json"
kill -TERM "$other"
wait "$other"

# A worker that cannot bind fails start with its log tail.
blocker_port="$(port)"
python3 -c 'import socket,sys,time
s=socket.socket(); s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(); time.sleep(5)' "$blocker_port" &
blocker=$!
background+=("$blocker")
sleep 0.3
code=0
"$bin" service start --port "$blocker_port" >/dev/null 2>"$work/bind.err" || code=$?
test "$code" = 1 || fail "start on a taken port exited $code"
grep -q 'gilir service failed to start: exit status 1 (see ' "$work/bind.err" || fail "bind failure: $(cat "$work/bind.err")"
test "$(wc -l <"$work/bind.err")" -ge 2 || fail "bind failure has no log tail"
kill "$blocker" 2>/dev/null || true
wait "$blocker" 2>/dev/null || true

# Explicit bind and database flags override the managed defaults. A restart
# keeps the running host and database unless a flag overrides them.
remote_db="$work/remote.sqlite"
remote_port="$(port)"
"$bin" service start --host 0.0.0.0 --port "$remote_port" --db "$remote_db" >/dev/null
test "$(json_field "$state/service.json" host)" = 0.0.0.0
test "$(json_field "$state/service.json" url)" = "http://127.0.0.1:$remote_port"
code=0
"$bin" service restart --host example.invalid >/dev/null 2>&1 || code=$?
test "$code" = 2 || fail "an invalid restart bind address exited $code"
GILIR_URL="http://127.0.0.1:$remote_port" "$bin" project create Remote >/dev/null
GILIR_DB="$work/elsewhere.sqlite" "$bin" service restart --port "$GILIR_SERVICE_PORT" >/dev/null
test "$(json_field "$state/service.json" host)" = 0.0.0.0 || fail "restart dropped the host"
test "$(json_field "$state/service.json" db_path)" = "$remote_db" || fail "restart dropped the database"
GILIR_URL="http://127.0.0.1:$GILIR_SERVICE_PORT" "$bin" project list --json | grep -q Remote
"$bin" service restart --host 127.0.0.1 >/dev/null
test "$(json_field "$state/service.json" host)" = 127.0.0.1
test "$(json_field "$state/service.json" requested_port)" = "$GILIR_SERVICE_PORT"
GILIR_URL="http://127.0.0.1:$GILIR_SERVICE_PORT" "$bin" project list --json | grep -q Remote
"$bin" service stop >/dev/null

# The Go schema must be refused before initialization changes the database.
legacy_db="$work/legacy.sqlite"
python3 - "$legacy_db" <<'PY'
import sqlite3
import sys

with sqlite3.connect(sys.argv[1]) as db:
    db.execute("CREATE TABLE tasks (seq INTEGER PRIMARY KEY, id TEXT GENERATED ALWAYS AS ('GILIR-' || seq) STORED)")
    db.execute("INSERT INTO tasks (seq) VALUES (1)")
PY
if GILIR_DB="$legacy_db" "$bin" serve --port "$(port)" >"$work/legacy.log" 2>&1; then
  fail "serve: a Go-era database was accepted"
fi
grep -q 'uses the Go-era schema.*move or remove the database' "$work/legacy.log"
python3 - "$legacy_db" <<'PY'
import sqlite3
import sys

with sqlite3.connect(sys.argv[1]) as db:
    assert db.execute("SELECT name FROM sqlite_master WHERE type = 'table'").fetchall() == [("tasks",)]
    assert db.execute("SELECT id FROM tasks").fetchall() == [("GILIR-1",)]
PY

# Bind conflicts must fail instead of printing "listening" and exiting 0.
conflict_port="$(port)"
"$bin" serve --port "$conflict_port" --db "$work/a.sqlite" >/dev/null 2>"$work/a.err" &
first=$!
background+=("$first")
wait_line "$work/a.err"
if "$bin" serve --port "$conflict_port" --db "$work/b.sqlite" >/dev/null 2>&1; then
  fail "serve: a port conflict was reported as success"
fi
kill -TERM "$first"
wait "$first"

echo "service: ok"
