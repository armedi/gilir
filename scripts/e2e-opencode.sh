#!/usr/bin/env bash
# Drive a real bootstrap against a mock OpenCode V2 server: a queued task must
# end up in-progress.running with exactly one worktree, session and prompt.
set -euo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
oc_port="${GILIR_E2E_OPENCODE_PORT:-44702}"
gilir_port="${GILIR_E2E_GILIR_PORT:-44703}"
repo="$work/repo"
mkdir -p "$repo"
trap 'kill "${gilir:-}" "${mock:-}" 2>/dev/null || true; rm -rf "$work"' EXIT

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
  status="$("$bin" show GILIR-1 | sed -n 's/.*"status": "\([^"]*\)".*/\1/p' | head -1)"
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

python3 - "$work/state.json" <<'PY'
import json, sys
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
PY

echo "opencode: ok"
