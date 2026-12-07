#!/usr/bin/env bash
# Drive the watcher's observation rules against the mock:
#   queued-prompt  — a prompt still in the inbox is busy, not quiet
#   stale-outcome  — an outcome from before delivery is ignored
#   foreign-question — a form owned by another session tree is not this task's
#   restart        — an OpenCode pid change fails a quiet attempt
# plus the tagged-404 rule: an untagged location 404 fails the tick.
set -euo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
oc_port="${GILIR_E2E_OBSERVE_OC:-$(scripts/free_port.sh)}"
gilir_port="${GILIR_E2E_OBSERVE_GILIR:-$(scripts/free_port.sh "$oc_port")}"
repo="$work/repo"
mkdir -p "$repo"
trap 'kill "${gilir:-}" "${mock:-}" 2>/dev/null || true; rm -rf "$work"' EXIT
git init -q "$repo"

./scripts/build_assets.sh
moon build server/cmd/main --target native --release
bin="_build/native/release/build/gilir/server/cmd/main/main.exe"

MOCK_DIRECTORY="$repo" python3 scripts/mock_opencode.py "$oc_port" "$work/state.json" &
mock=$!
for _ in $(seq 1 60); do
  curl -fsS "http://127.0.0.1:$oc_port/api/info" >/dev/null 2>&1 && break
  sleep 0.1
done

GILIR_OPENCODE_URL="http://127.0.0.1:$oc_port" OPENCODE_PASSWORD=secret \
  "$bin" serve --port "$gilir_port" --db "$work/db.sqlite" >"$work/serve.log" 2>&1 &
gilir=$!
for _ in $(seq 1 60); do
  curl -fsS "http://127.0.0.1:$gilir_port/api/v1/health" >/dev/null 2>&1 && break
  sleep 0.1
done

export GILIR_URL="http://127.0.0.1:$gilir_port"
"$bin" project create Observe >/dev/null
"$bin" repo add "$repo" --project 1 >/dev/null
# Two dispatch slots so a second task can start while the first holds one.
curl -fsS -H 'content-type: application/json' \
  -d '{"id":"c","command":"service.update","args":{"max_concurrency":2}}' \
  "$GILIR_URL/api/v1/rpc" >/dev/null

status() {
  "$bin" show "$1" --json | sed -n 's/.*"status": "\([^"]*\)".*/\1/p' | head -1
}
detail() {
  "$bin" show "$1" --json | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["task"].get("status_detail") or "")'
}
session_of() {
  python3 - "$work/state.json" "$1" <<'PYQ'
import json, sys
state = json.load(open(sys.argv[1]))
print(state["sessions"][int(sys.argv[2])]["id"])
PYQ
}
wait_for() {
  for _ in $(seq 1 "$3"); do
    if [ "$(status "$1")" = "$2" ]; then return 0; fi
    sleep 0.1
  done
  return 1
}
mock() {
  python3 - "$oc_port" "$1" "$2" <<'PYQ'
import json, sys, urllib.request
port, path, body = sys.argv[1], sys.argv[2], sys.argv[3]
req = urllib.request.Request(
    "http://127.0.0.1:%s%s" % (port, path),
    data=body.encode(), method="POST",
    headers={"content-type": "application/json"},
)
urllib.request.urlopen(req).read()
PYQ
}

# --- queued-prompt: the prompt is held in the inbox, so the task stays running
mock /mock/hold '{"hold": true}'
"$bin" create "Queued prompt" --repo 1 --status todo >/dev/null
wait_for GILIR-1 in-progress.running 100
# The prompt is accepted but queued; it must read as busy, not quiet.
sleep 2
test "$(status GILIR-1)" = "in-progress.running" || {
  echo "observe: queued prompt was not busy ($(status GILIR-1))" >&2
  cat "$work/serve.log" >&2
  cat "$work/state.json" >&2
  exit 1
}
mock /mock/hold '{"hold": false}'
sid="$(session_of 0)"
mock "/mock/deliver/$sid" '{}'
wait_for GILIR-1 in-progress.running 100
# The delivered run ends; the task settles normally. The idle time must be
# after the delivery, or the watcher reads the outcome as stale.
idle_ms="$(python3 -c 'import time; print(int(time.time()*1000))')"
mock "/mock/session/$sid" '{"running": false, "outcome": "succeeded", "idle": '"$idle_ms"'}'
wait_for GILIR-1 in-progress.settling 100 || {
  echo "observe: delivered run did not settle ($(status GILIR-1))" >&2
  cat "$work/serve.log" >&2
  exit 1
}

# --- stale-outcome: an outcome older than the delivery is ignored
"$bin" create "Stale outcome" --repo 1 --status todo >/dev/null
wait_for GILIR-2 in-progress.running 100 || {
  echo "observe: second task never started ($(status GILIR-2))" >&2
  cat "$work/serve.log" >&2
  exit 1
}
sid2="$(session_of 1)"
python3 - "$work/state.json" "$oc_port" "$sid2" <<'PYQ'
import json, sys, time, urllib.request
state = json.load(open(sys.argv[1]))
mid_created = next(iter(state["messages"][sys.argv[3]].values()))
body = json.dumps({
    "running": False,
    "outcome": "failed",
    "idle": mid_created - 60000,
}).encode()
req = urllib.request.Request(
    "http://127.0.0.1:%s/mock/session/%s" % (sys.argv[2], sys.argv[3]),
    data=body, method="POST", headers={"content-type": "application/json"},
)
urllib.request.urlopen(req).read()
PYQ
sleep 2
test "$(status GILIR-2)" = "in-progress.running" || {
  echo "observe: a stale failure closed a fresh attempt ($(status GILIR-2))" >&2
  cat "$work/serve.log" >&2
  cat "$work/state.json" >&2
  exit 1
}

# --- foreign-question: a form owned by another session tree is ignored
worktree="$(python3 - "$work/state.json" "$sid2" <<'PYQ'
import json, sys
state = json.load(open(sys.argv[1]))
for s in state["sessions"]:
    if s["id"] == sys.argv[2]:
        print(state.get("directory") if False else s["location"]["directory"])
PYQ
)"
mock /mock/session '{"id": "ses_stranger", "running": false, "directory": "'"$worktree"'"}'
mock /mock/form '{"id": "frm_x", "sessionID": "ses_stranger", "title": "Not ours", "directory": "'"$worktree"'"}'
sleep 2
test "$(status GILIR-2)" = "in-progress.running" || {
  echo "observe: a foreign question moved the task ($(status GILIR-2))" >&2
  cat "$work/serve.log" >&2
  exit 1
}
# The task's own question does move it, with main's detail.
mock /mock/form '{"id": "frm_1", "sessionID": "'"$sid2"'", "title": "Which database?", "directory": "'"$worktree"'"}'
wait_for GILIR-2 waiting.input 100 || {
  echo "observe: the task's own question did not wait ($(status GILIR-2))" >&2
  cat "$work/serve.log" >&2
  exit 1
}
test "$(detail GILIR-2)" = "Waiting on question: Which database?" || {
  echo "observe: wrong waiting detail '$(detail GILIR-2)'" >&2
  exit 1
}
mock /mock/clear '{"directory": "'"$worktree"'"}'

# --- restart: a pid change fails a quiet attempt before a leftover question
mock /mock/form '{"id": "frm_left", "sessionID": "'"$sid2"'", "title": "Left behind?", "directory": "'"$worktree"'"}'
mock /mock/pid '{"pid": 999999}'
wait_for GILIR-2 failed 100 || {
  echo "observe: restart did not fail the task ($(status GILIR-2))" >&2
  cat "$work/serve.log" >&2
  cat "$work/state.json" >&2
  exit 1
}
detail_text="$(detail GILIR-2)"
case "$detail_text" in
  *"OpenCode server restarted"*) ;;
  *)
    echo "observe: wrong restart detail '$detail_text'" >&2
    exit 1
    ;;
esac

# --- tagged-404: an untagged location 404 fails the tick, not "empty"
"$bin" create "Tagged 404" --repo 1 --status todo >/dev/null
wait_for GILIR-3 in-progress.running 100 || {
  echo "observe: third task never started ($(status GILIR-3))" >&2
  cat "$work/serve.log" >&2
  exit 1
}
mock /mock/untagged404 '{"prefix": "/api/form"}'
sleep 2
status_json="$(curl -fsS -H 'content-type: application/json' \
  -d '{"id":"c","command":"service.status","args":{}}' \
  "$GILIR_URL/api/v1/rpc")"
printf '%s' "$status_json" | python3 -c '
import json, sys
status = json.load(sys.stdin)["result"]
assert status["occupied"] is None, status
assert "HTTP 404" in status["watcher_error"], status
' || {
  echo "observe: an untagged 404 did not fail the tick: $status_json" >&2
  exit 1
}
mock /mock/untagged404 '{}'
if [ "${GILIR_E2E_OBSERVE_KEEP:-0}" = "1" ]; then
  echo "observe: scenario 3 left in place for inspection"
fi

kill "$gilir" 2>/dev/null || true
wait "$gilir" 2>/dev/null || true
echo "observe: ok"
