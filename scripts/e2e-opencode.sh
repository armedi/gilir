#!/usr/bin/env bash
# Drive a real bootstrap against a mock OpenCode V2 server: a queued task must
# end up in-progress.running with exactly one worktree, session and prompt.
set -euo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
oc_port="${GILIR_E2E_OPENCODE_PORT:-$(scripts/free_port.sh)}"
gilir_port="${GILIR_E2E_GILIR_PORT:-$(scripts/free_port.sh "$oc_port")}"
repo="$work/repo"
mkdir -p "$repo"
trap 'kill "${gilir:-}" "${mock:-}" 2>/dev/null || true; rm -rf "$work"' EXIT

./scripts/build_assets.sh
moon build server/cmd/main --target native --release
bin="_build/native/release/build/gilir/server/cmd/main/main.exe"

MOCK_DIRECTORY="$repo" python3 scripts/mock_opencode.py "$oc_port" "$work/state.json" &
mock=$!
for _ in $(seq 1 50); do
  curl -fsS "http://127.0.0.1:$oc_port/api/info" >/dev/null 2>&1 && break
  sleep 0.1
done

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

python3 - "$work/state.json" "$GILIR_URL" <<'PY'
import json, sys
gilir_url = sys.argv[2]
state = json.load(open(sys.argv[1]))
assert len(state["worktrees"]) == 1, state["worktrees"]
assert len(state["sessions"]) == 1, state["sessions"]
assert len(state["prompts"]) == 1, state["prompts"]
prompt = state["prompts"][0]
assert prompt["id"].startswith("msg_gilir_"), prompt
assert "Bootstrap me" in prompt["text"], prompt
assert "café" in prompt["text"], prompt
assert "日本" in prompt["text"], prompt
assert "in-review" in prompt["text"], prompt
# The brief must point at Gilir, not at OpenCode, and name the agent actor.
assert "GILIR_URL=%s" % gilir_url in prompt["text"], prompt
assert "--actor agent:" in prompt["text"], prompt
PY

# A changes-requested task must carry the review comment into its next brief.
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
assert "please add the rounding test" in prompts[1]["text"], prompts[1]
PYS

echo "opencode: ok"
