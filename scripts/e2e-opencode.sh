#!/usr/bin/env bash
# Drive a real bootstrap against a mock OpenCode V2 server: a queued task must
# end up in-progress.running with exactly one worktree, session and prompt,
# recovering from a transient prompt failure with the same message id.
set -euo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
oc_port="${GILIR_E2E_OPENCODE_PORT:-$(scripts/free_port.sh)}"
gilir_port="${GILIR_E2E_GILIR_PORT:-$(scripts/free_port.sh "$oc_port")}"
repo="$work/repo"
mkdir -p "$repo"
trap 'kill "${gilir:-}" "${mock:-}" 2>/dev/null || true; rm -rf "$work"' EXIT
git init -q "$repo"

./scripts/build_assets.sh
moon build server/cmd/main --target native --release
bin="_build/native/release/build/gilir/server/cmd/main/main.exe"

MOCK_DIRECTORY="$repo" MOCK_WORKTREE_ROOT="$work/worktrees" \
  python3 scripts/mock_opencode.py "$oc_port" "$work/state.json" &
mock=$!
for _ in $(seq 1 50); do
  curl -fsS "http://127.0.0.1:$oc_port/api/info" >/dev/null 2>&1 && break
  sleep 0.1
done

# A 503 on the first prompt must not fail the task: the watcher keeps the
# attempt uncertain and resends the same message id on the next tick.
curl -fsS -X POST -H 'content-type: application/json' \
  -d '{"path":"prompt","status":503,"times":1}' \
  "http://127.0.0.1:$oc_port/mock/fault" >/dev/null

GILIR_OPENCODE_URL="http://127.0.0.1:$oc_port" OPENCODE_PASSWORD=secret \
  "$bin" serve --port "$gilir_port" --db "$work/db.sqlite" >"$work/serve.log" 2>&1 &
gilir=$!
for _ in $(seq 1 50); do
  curl -fsS "http://127.0.0.1:$gilir_port/api/v1/health" >/dev/null 2>&1 && break
  sleep 0.1
done

export GILIR_URL="http://127.0.0.1:$gilir_port"
"$bin" project create Mock >/dev/null
"$bin" repo add "$repo" --project 1 >/dev/null
# A non-ASCII title and body must survive: Content-Length is a byte count, and
# a UTF-16 count would truncate the JSON body.
"$bin" create "Bootstrap me ✓ café" --repo 1 --status todo --body "details: café 日本" >/dev/null

status=""
for _ in $(seq 1 100); do
  status="$("$bin" show GILIR-1 --json | sed -n 's/.*"status": "\([^"]*\)".*/\1/p' | head -1)"
  [ "$status" = "in-progress.running" ] && break
  sleep 0.1
done
test "$status" = "in-progress.running" || {
  echo "opencode: task stayed in '$status'" >&2
  echo "--- serve log" >&2
  cat "$work/serve.log" >&2
  echo "--- mock state" >&2
  cat "$work/state.json" >&2
  exit 1
}

python3 - "$work/state.json" "$GILIR_URL" "$repo" <<'PY'
import json, sys
gilir_url = sys.argv[2]
repo = sys.argv[3]
state = json.load(open(sys.argv[1]))
assert len(state["worktrees"]) == 1, state["worktrees"]
assert len(state["sessions"]) == 1, state["sessions"]
assert len(state["prompts"]) == 1, state["prompts"]
# The transient 503 was retried with the SAME message id, and the retry was
# the one that landed.
attempts = state["prompt_attempts"]
assert len(attempts) == 2, attempts
assert attempts[0]["id"] == attempts[1]["id"], attempts
prompt = state["prompts"][0]
assert prompt["id"].startswith("msg_gilir_"), prompt
assert prompt["id"] == attempts[0]["id"], prompt
# Main's prompt shape: the skill line, the escaped task tags, and the footer.
assert prompt["text"].startswith("Work on GILIR-1. Run `gilir skill` before starting."), prompt
assert '<task id="GILIR-1">' in prompt["text"], prompt
assert "<title>Bootstrap me ✓ café</title>" in prompt["text"], prompt
assert "details: café 日本\n</body>" in prompt["text"], prompt
assert "in-review" in prompt["text"], prompt
assert '--actor "agent:ses_gilir_' in prompt["text"], prompt
assert "Gilir does not move the task for you" in prompt["text"], prompt
# The port's old Markdown brief and server URL are gone.
assert "GILIR_URL=" not in prompt["text"], prompt
assert "## How to work" not in prompt["text"], prompt
# The worktree is created from the task's repository.
assert state["worktree_requests"][0]["from"] == repo, state["worktree_requests"]
assert state["worktree_requests"][0]["name"], state["worktree_requests"]
# The session title is Gilir's.
assert state["sessions"][0]["title"] == "Gilir task GILIR-1", state["sessions"]
PY

# A changes-requested task must carry the review comment into its next brief,
# escaped, and point at the previous attempt's handoff.
"$bin" update GILIR-1 --status in-review >/dev/null
# The agent's turn ends when its session goes quiet. A task that left the run
# keeps its attempt open until then, so simulate the mock session settling
# before asking for changes.
python3 - "$work/state.json" "$oc_port" <<'PYQ'
import json, sys, time, urllib.request
state = json.load(open(sys.argv[1]))
sid = state["sessions"][0]["id"]
body = json.dumps({"running": False, "outcome": "succeeded", "idle": int(time.time() * 1000)}).encode()
req = urllib.request.Request("http://127.0.0.1:%s/mock/session/%s" % (sys.argv[2], sid), data=body, method="POST", headers={"content-type": "application/json"})
urllib.request.urlopen(req).read()
PYQ
# The departed attempt closes once its tree is quiet; `attempt` is only present
# while one is open.
for _ in $(seq 1 100); do
  if ! "$bin" show GILIR-1 --json | grep -q '"attempt":'; then break; fi
  sleep 0.1
done
if "$bin" show GILIR-1 --json | grep -q '"attempt":'; then
  echo "opencode: the in-review attempt did not close after its session settled" >&2
  cat "$work/serve.log" >&2
  exit 1
fi
"$bin" request-changes GILIR-1 --message "please add the rounding test" >/dev/null
status=""
for _ in $(seq 1 100); do
  status="$("$bin" show GILIR-1 --json | sed -n 's/.*"status": "\([^"]*\)".*/\1/p' | head -1)"
  [ "$status" = "in-progress.running" ] && break
  sleep 0.1
done
test "$status" = "in-progress.running" || {
  echo "opencode: retry stayed in '$status'" >&2
  cat "$work/serve.log" >&2
  exit 1
}
python3 - "$work/state.json" <<'PYS'
import json, sys
state = json.load(open(sys.argv[1]))
prompts = state["prompts"]
assert len(prompts) == 2, prompts
text = prompts[1]["text"]
assert "<changes_requested>\nplease add the rounding test\n</changes_requested>" in text, text
assert "Continue from the existing work in this worktree" in text, text
# The same worktree is reused, not a second one.
assert len(state["worktrees"]) == 1, state["worktrees"]
PYS

# A prompt that is accepted but whose response is lost must not be resent or
# failed: the watcher observes the now-running session and the task moves on.
# Give the queue a second slot so the new task can start beside the first.
curl -fsS -X POST -H 'content-type: application/json' \
  -d '{"path":"prompt","status":503,"times":1,"after":true}' \
  "http://127.0.0.1:$oc_port/mock/fault" >/dev/null
curl -fsS -H 'content-type: application/json' \
  -d '{"id":"c","command":"service.update","args":{"max_concurrency":2}}' \
  "$GILIR_URL/api/v1/rpc" >/dev/null
"$bin" create "Lost response" --repo 1 --status todo --body "second task" >/dev/null
status=""
for _ in $(seq 1 100); do
  status="$("$bin" show GILIR-2 --json | sed -n 's/.*"status": "\([^"]*\)".*/\1/p' | head -1)"
  [ "$status" = "in-progress.running" ] && break
  sleep 0.1
done
test "$status" = "in-progress.running" || {
  echo "opencode: lost-response dispatch stayed in '$status'" >&2
  cat "$work/serve.log" >&2
  exit 1
}
python3 - "$work/state.json" <<'PYR'
import json, sys
state = json.load(open(sys.argv[1]))
# GILIR-1 has two prompts; the lost-response task stored exactly one, with no
# duplicate resend, even though its response was a 503.
assert len(state["prompts"]) == 3, state["prompts"]
ids = [p["id"] for p in state["prompts"]]
assert len(set(ids)) == 3, ids
PYR

echo "opencode: ok"
