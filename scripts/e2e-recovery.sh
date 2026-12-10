#!/usr/bin/env bash
# A bootstrap interrupted between reservation and PromptAccepted must resume on
# the next start against the same OpenCode server, not stay in starting.
set -euo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
oc_port="${GILIR_E2E_RECOVERY_OC:-$(scripts/free_port.sh)}"
gilir_port="${GILIR_E2E_RECOVERY_GILIR:-$(scripts/free_port.sh "$oc_port")}"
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

export GILIR_OPENCODE_URL="http://127.0.0.1:$oc_port"
export OPENCODE_PASSWORD=p
export GILIR_URL="http://127.0.0.1:$gilir_port"

serve() {
  "$bin" serve --port "$gilir_port" --db "$work/db.sqlite" >>"$work/serve.log" 2>&1 &
  gilir=$!
  for _ in $(seq 1 60); do
    curl -fsS "$GILIR_URL/api/v1/health" >/dev/null 2>&1 && return 0
    sleep 0.1
  done
  echo "recovery: server did not start" >&2
  cat "$work/serve.log" >&2
  exit 1
}

serve
"$bin" project create R >/dev/null
"$bin" repo add "$repo" --project 1 >/dev/null || {
  echo "recovery: repo add failed" >&2
  "$bin" repo add "$repo" --project 1 >&2 || true
  cat "$work/serve.log" >&2
  exit 1
}
"$bin" create "Recover me" --repo 1 >/dev/null

kill "$gilir" 2>/dev/null || true
wait "$gilir" 2>/dev/null || true

# Leave the database exactly as a crash between reservation and PromptAccepted
# would: the task in starting and a reserved attempt with no session.
# The reservation is bound to the OpenCode pid it was made against, exactly as
# `store.reserve` records it.
oc_pid="$(curl -fsS "http://127.0.0.1:$oc_port/api/info" | python3 -c 'import json,sys;print(json.load(sys.stdin)["pid"])')"

python3 - "$work/db.sqlite" "$oc_port" "$repo" "$oc_pid" <<'PY'
import sqlite3, sys, time
db, port, repo, oc_pid = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
conn = sqlite3.connect(db)
now = int(time.time() * 1000)
conn.execute("UPDATE tasks SET status='in-progress.starting', status_detail='', status_since=? WHERE title='Recover me'", (now,))
conn.execute(
    "INSERT INTO dispatch_attempts (id, task_id, repo_path, server_url, server_pid, state, detail, created_at)"
    " VALUES ('att-recover', 1, ?, ?, ?, 'reserved', '', ?)",
    (repo, f"http://127.0.0.1:{port}", oc_pid, now),
)
conn.commit()
conn.close()
PY

serve
status=""
for _ in $(seq 1 100); do
  status="$("$bin" show GILIR-1 --json | sed -n 's/.*"status": "\([^"]*\)".*/\1/p' | head -1)"
  [ "$status" = "in-progress.running" ] && break
  sleep 0.1
done
test "$status" = "in-progress.running" || {
  echo "recovery: task stayed in '$status'" >&2
  cat "$work/serve.log" >&2
  cat "$work/state.json" >&2
  exit 1
}
python3 - "$work/state.json" <<'PY'
import json, sys
state = json.load(open(sys.argv[1]))
assert len(state["sessions"]) == 1, state["sessions"]
assert len(state["prompts"]) == 1, state["prompts"]
PY
echo "recovery: ok"
