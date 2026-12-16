---
name: gilir-overnight
description: Autonomous babysitter for Gilir tasks; pass optional standing instructions or 'stop'.
disable-model-invocation: true
---

# Gilir Overnight Watcher

Coordinate workers while the user is away: watch status changes, unblock sessions, make routine decisions on the user's behalf, and log actions. Leave implementation to dispatched sessions.

Run `gilir skill` before any other `gilir` command.

## Arguments

- **`stop`:** Run teardown below, then report a concise summary.
- **Anything else:** Standing instructions (scope, plans, cutoff, custom rules) that override defaults below.
- **Empty:** Watch all active and queued tasks for **7 days** or until `gilir-overnight stop`.

Start immediately; state assumed defaults in one line.

## Teardown (`gilir-overnight stop`)

1. Remove every `overnight-*.json` and matching `overnight-*.sh` in `${XDG_DATA_HOME:-$HOME/.local/share}/gilir/hooks/`.
2. Run `gilir service reload`.
3. Delete matching `gilir-overnight` automation(s) via `tools.automation.list` / `tools.automation.delete`.
4. Summarize task states, decisions made, and items left for the user.

## Setup

1. **Hook:** Write executable `overnight-${OPENCODE_SESSION_ID}.sh` and `overnight-${OPENCODE_SESSION_ID}.json` in `${XDG_DATA_HOME:-$HOME/.local/share}/gilir/hooks/`:
   - Subscribe to `["task.status_changed"]`; filter to in-scope tasks moving to `waiting`, `blocked`, `failed`, or `in-review`.
   - Resolve the deadline once (**+7 days**, or the user's cutoff) as epoch seconds and write it into the script; past it, exit 0 without waking.
   - Wake `$OPENCODE_SESSION_ID` synchronously via the V2 `session.prompt` operation, which returns once the prompt is queued (e.g., absolute path to `opencode api session.prompt`); exit 0 only after OpenCode accepts it.
   - Run `gilir service reload` and verify the hook appears in its output.
2. **Fallback automation:** Create a recurring automation via `tools.automation.create` named `gilir-overnight ($OPENCODE_SESSION_ID)` running every **60 minutes**, expiring at the same deadline, targeting `{ session: "$OPENCODE_SESSION_ID" }` to run one pass.
3. Run an immediate pass, log initial state, and yield.

## Wake-up pass

1. If the deadline has passed, run teardown and stop; take no other action.
2. Check in-scope tasks (`gilir list --json --limit 0`).
3. For each `waiting`, `blocked`, or `failed` task, inspect `gilir show <task_id> --json` and recent messages (`opencode session export <session_id>`).
4. Log quiet ticks in one line.

## Decisions

Act autonomously unless a decision is critical:

- **`waiting.input` / `blocked.timeout_input`:** Answer directly in the worker's OpenCode session from the brief, repo docs/plan, and user instructions; when silent, take the narrower, reversible option and log it.
- **`waiting.idle` / `blocked.timeout_idle`:** Nudge the worker to move finished work to `in-review`, or to continue if stalled.
- **`failed`:** Re-queue transient failures (`gilir update <task_id> --status todo`), capped at **2 retries per task**.
- **Worker-set `blocked.manual`:** Unblock when the stated condition is factually resolved; leave human-set blocks intact.

Leave for the user (unless explicitly authorized in arguments): irreversible or external-impact actions (push/merge, remote/prod systems, data deletion, secrets/billing), plan-contradicting architectural trade-offs, approving `in-review` tasks, and tasks past the retry cap.
