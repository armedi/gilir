#!/usr/bin/env bash
# Drive a person resuming a finished task's OpenCode session against the mock:
# the watcher must re-attach it as in-progress.running, keep the same session and
# prompt, respect a manual block, ignore a stale failure while the tree runs, and
# let the normal lifecycle settle it again.
set -euo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
oc_port="${GILIR_E2E_RESUME_OC:-$(scripts/free_port.sh)}"
gilir_port="${GILIR_E2E_RESUME_GILIR:-$(scripts/free_port.sh "$oc_port")}"
repo="$work/repo"
mkdir -p "$repo"
trap 'kill "${gilir:-}" "${mock:-}" 2>/dev/null || true; rm -rf "$work"' EXIT
git init -q "$repo"

./scripts/build_assets.sh
moon build server/cmd/main --target native --release
bin="_build/native/release/build/gilir/server/cmd/main/main.exe"

MOCK_DIRECTORY="$repo" MOCK_WORKTREE_ROOT="$work/worktrees" python3 scripts/mock_opencode.py "$oc_port" "$work/state.json" &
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
"$bin" project create Resume >/dev/null
"$bin" repo add "$repo" --project 1 >/dev/null
"$bin" create "Resume me" --repo 1 --status todo >/dev/null

status() {
  "$bin" show "$1" --json | sed -n 's/.*"status": "\([^"]*\)".*/\1/p' | head -1
}
attempt_id() {
  "$bin" show "$1" --json | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["attempt"]["id"] if d.get("attempt") else "")'
}
settle() {
  # settle <outcome|-> <running: true|false> <session index>
  python3 - "$work/state.json" "$oc_port" "$1" "$2" "$3" <<'PYQ'
import json, sys, time, urllib.request
state_path, port, outcome, running, index = sys.argv[1:6]
state = json.load(open(state_path))
sid = state["sessions"][int(index)]["id"]
body = json.dumps({
    "running": running == "true",
    "outcome": None if outcome == "-" else outcome,
    "idle": int(time.time() * 1000),
}).encode()
req = urllib.request.Request(
    "http://127.0.0.1:%s/mock/session/%s" % (port, sid),
    data=body,
    method="POST",
    headers={"content-type": "application/json"},
)
urllib.request.urlopen(req).read()
PYQ
}

wait_for() {
  # wait_for <task> <status> <timeout-ticks>
  for _ in $(seq 1 "$3"); do
    if [ "$(status "$1")" = "$2" ]; then return 0; fi
    sleep 0.1
  done
  return 1
}

# Dispatch and finish the first run: the session settles and the agent reviews.
wait_for GILIR-1 in-progress.running 100 || {
  echo "resume: task never started ($(status GILIR-1))" >&2
  cat "$work/serve.log" >&2
  exit 1
}
first_attempt="$(attempt_id GILIR-1)"
"$bin" update GILIR-1 --status in-review >/dev/null
settle succeeded false 0
for _ in $(seq 1 100); do
  if ! "$bin" show GILIR-1 --json | grep -q '"attempt":'; then break; fi
  sleep 0.1
done
if "$bin" show GILIR-1 --json | grep -q '"attempt":'; then
  echo "resume: in-review attempt did not close" >&2
  cat "$work/serve.log" >&2
  exit 1
fi

# A person continues the session by hand.
settle succeeded true 0
wait_for GILIR-1 in-progress.running 100 || {
  echo "resume: resumed session did not re-attach ($(status GILIR-1))" >&2
  cat "$work/serve.log" >&2
  cat "$work/state.json" >&2
  exit 1
}
resumed_attempt="$(attempt_id GILIR-1)"
test -n "$resumed_attempt" || { echo "resume: no attempt after re-attach" >&2; exit 1; }
test "$resumed_attempt" != "$first_attempt" || { echo "resume: attempt was not fresh" >&2; exit 1; }
python3 - "$work/state.json" <<'PYQ'
import json, sys
state = json.load(open(sys.argv[1]))
assert len(state["sessions"]) == 1, state["sessions"]
assert len(state["prompts"]) == 1, state["prompts"]
PYQ
"$bin" show GILIR-1 --json | grep -q '"reason": "session_resumed"' || {
  echo "resume: no session_resumed event" >&2
  "$bin" show GILIR-1 --json >&2
  exit 1
}

# A stale failure while the tree still runs must not fail the task; a pending
# question wins and the loop must not re-attach every tick.
settle failed true 0
python3 - "$work/state.json" "$oc_port" <<'PYQ'
import json, sys, time, urllib.request
state = json.load(open(sys.argv[1]))
session = state["sessions"][0]
body = json.dumps({"id": "frm_resume", "sessionID": session["id"], "title": "Continue?", "directory": session["location"]["directory"]}).encode()
req = urllib.request.Request("http://127.0.0.1:%s/mock/form" % sys.argv[2], data=body, method="POST", headers={"content-type": "application/json"})
urllib.request.urlopen(req).read()
PYQ
for tick in 1 2 3 4 5; do
  wait_for GILIR-1 waiting.input 20 || {
    echo "resume: tick $tick: stale failure looped ($(status GILIR-1))" >&2
    cat "$work/serve.log" >&2
    exit 1
  }
done
[ "$(python3 - "$work/state.json" <<'PYQ'
import json, sys
state = json.load(open(sys.argv[1]))
print(len([s for s in state["sessions"] if s.get("running")]))
PYQ
)" = "1" ] || { echo "resume: more than one session is active" >&2; exit 1; }

# A manual block is human-owned: waking its session never lifts it.
"$bin" block GILIR-1 --message "hold for a human" >/dev/null
settle succeeded true 0
sleep 1
test "$(status GILIR-1)" = "blocked.manual" || {
  echo "resume: manual block was lifted ($(status GILIR-1))" >&2
  exit 1
}

# Capacity for the second task: the first still holds its slot while blocked.
python3 - "$gilir_port" <<'PYQ'
import json, sys, urllib.request
payload = json.dumps({"command": "service.update", "actor": "alice", "args": {"max_concurrency": 2}}).encode()
req = urllib.request.Request(
    "http://127.0.0.1:%s/api/v1/rpc" % sys.argv[1],
    data=payload,
    method="POST",
    headers={"content-type": "application/json"},
)
urllib.request.urlopen(req).read()
PYQ
# A second task exercises the quiet-block close on its own session: a run that
# finishes while its task is manually blocked closes the attempt as a success,
# and the next Unblock re-queues it for a fresh dispatch rather than resuming
# the dead session.
"$bin" create "Block and finish" --repo 1 --status todo >/dev/null
wait_for GILIR-2 in-progress.running 100 || {
  echo "resume: second task never started ($(status GILIR-2))" >&2
  cat "$work/serve.log" >&2
  exit 1
}
blocked_attempt="$(attempt_id GILIR-2)"
"$bin" block GILIR-2 --message "hold until the run ends" >/dev/null
test "$(status GILIR-2)" = "blocked.manual" || {
  echo "resume: second task did not block ($(status GILIR-2))" >&2
  exit 1
}
# The session running a task that was just blocked must keep its attempt.
test -n "$(attempt_id GILIR-2)" || {
  echo "resume: blocking a running task closed its attempt" >&2
  exit 1
}
settle succeeded false 1
for _ in $(seq 1 100); do
  if ! "$bin" show GILIR-2 --json | grep -q '"attempt":'; then break; fi
  sleep 0.1
done
if "$bin" show GILIR-2 --json | grep -q '"attempt":'; then
  echo "resume: the manual block kept its attempt after the run ended" >&2
  "$bin" show GILIR-2 --json >&2
  exit 1
fi
test "$(status GILIR-2)" = "blocked.manual" || {
  echo "resume: closing the attempt changed the block ($(status GILIR-2))" >&2
  exit 1
}
before_prompts="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["prompts"]))' "$work/state.json")"
"$bin" unblock GILIR-2 --message "fresh start" >/dev/null
for _ in $(seq 1 100); do
  case "$(status GILIR-2)" in
    in-progress.*) break ;;
  esac
  sleep 0.1
done
case "$(status GILIR-2)" in
  in-progress.starting|in-progress.running) ;;
  *)
    echo "resume: unblock did not re-dispatch ($(status GILIR-2))" >&2
    cat "$work/serve.log" >&2
    exit 1
    ;;
esac
python3 - "$work/state.json" "$before_prompts" <<'PYQ'
import json, sys
state = json.load(open(sys.argv[1]))
before = int(sys.argv[2])
# The re-queued task was dispatched again with a brand new prompt.
assert len(state["prompts"]) == before + 1, state["prompts"]
PYQ
test "$(attempt_id GILIR-2)" != "$blocked_attempt" || {
  echo "resume: unblock reused the dead attempt" >&2
  exit 1
}

kill "$gilir" 2>/dev/null || true
wait "$gilir" 2>/dev/null || true
echo "resume: ok"
