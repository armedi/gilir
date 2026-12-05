## 0. Status (GILIR-14)

GILIR-14 fixed **Part 1** (bootstrap safety/retry: W7, W8, W9, W10, W13, W14, N1/N10,
W17 tick) and **Part 2** (the dispatch prompt: W1, W1a–W1e, W17 session title).
Rows below are the audit as first written; treat W1, W7–W10, W13, W14 and N10 as
closed. Port decisions made while restoring them:

- **Prompt text lives in `server/watcher/prompt.mbt`**, a direct port of
  `internal/watcher/prompt.go` (`xml_escape`, `dispatch_prompt`, `dispatch_note`,
  `abandoned_after_work`). The comment/note adjacency rule compares *activity*
  ids (the port keeps comments in their own table, so the live text is resolved
  through the `comment.id` each `task.commented` event carries; an edit or removal
  is honoured by reading the live comment list).
- **The unblock note** is found from either neighbour of the `todo.unblocked`
  status change. Main writes the comment before the change; the port currently
  writes it after (GILIR-4 will align the order and add `purpose` to the event
  data). The port reads the note's purpose from the live comment (`purpose`
  column, exposed on `domain.Comment` but not on the wire JSON), so the note
  fires today and stays correct once GILIR-4 reorders the write.
- **Uncertain sends** are carried across ticks in `Watcher.uncertain`, like main's
  map, and surface to the planner as `AttemptObservation.prompt_uncertain` so the
  single `attempt_holds_slot` rule keeps the slot. An uncertain attempt that the
  tick observes landing (`tree_active`) is cleared and moves to running, so a
  prompt whose response was lost is followed rather than resent; an uncertain
  attempt bound to a different server/pid is dropped so it cannot hold its slot
  after a restart. Send failures are typed by `server/opencode/error.mbt`
  (`OpenCodeError::Status`); `definitive` fails on 4xx except 401/403/408/429.
- **Stale prompt claims** (a crash after `claim_prompt`, before the send) are
  resent with the same message id rather than left holding the slot forever. This
  is safe because the message id is deterministic and resending returns the
  original; main cannot reach the state because it has no persistent claim gate,
  but the port's claim is intentionally durable.
- **Pass 2** (bootstrap) recounts slots after each `Resolved` candidate with
  `open_slot_count` instead of main's arithmetic subtraction; the port's unclaimed
  busy attempt already holds its slot through `own_tree_active`, so subtraction
  would admit an extra reservation.
- `Store::abandon_attempt_before_prompt` is the port's `AbandonAttemptBeforePrompt`.
- `create_worktree` now takes `from~`; `create_session` raises `DirectoryMismatch`
  for a reused id in another directory.

# Watcher / dispatch prompt parity audit — GAPS ONLY

Scope: `MAIN/internal/watcher/watcher.go` (996 lines) and
`MAIN/internal/watcher/prompt.go` (99 lines). Port counterparts: `server/watcher/watcher.mbt`,
`server/opencode/observe.mbt`, `shared/domain/planner.mbt`, `server/store/attempts.mbt`,
`server/cli/serve.mbt`, `server/opencode/client.mbt`.

Per the scoped-down brief this file lists **only** divergences (GAP / PARTIAL /
port-only). Every row was checked on both sides by reading code; the rows marked
“(ran)” were additionally reproduced with both binaries against a copy of
`PORT/scripts/mock_opencode.py` extended in scratch (one mock per binary,
`GILIR_OPENCODE_URL` pointed at it), comparing task status traces, the actual
`POST /api/worktree`, `POST /api/session` and `.../prompt` bodies, session/prompt
counts and the event log.

Severity: H = missing/broken feature, M = noticeable difference, L = cosmetic/text.
Existing IDs refer to `PORT/docs/parity-audit.md`.

## 1. watcher.go

| # | Sev | main | port | what differs |
|---|---|---|---|---|
| W1 (detail) | H | `watcher.go:14-44` (`dispatchPrompt`→`prompt.go`) | `server/watcher/watcher.mbt:373-415` (`brief`) | A different document: no `gilir skill` line, no `<task id>/<title>/<body>` XML, no `--actor "agent:<ses>"` form. (ran) |
| W1a | M | `prompt.go:12,19` | `watcher.mbt:390-394` | Task content is never XML-escaped: port emits `<`, `&`, `]]>` verbatim, so a body/title can close the task tag. (ran: body `a <tag> & ]]>`) |
| W1b | M | `prompt.go:26-30` | `watcher.mbt:449-454` | “Continue from the existing work in this worktree … read `sessions` and `activity`” handoff pointer for any prior attempt (incl. `AbandonedForFreshAttempt`) is absent. (ran: second dispatch) |
| W1c | M | `prompt.go:31-36` | `watcher.mbt:380-386` | Fallback “Read the task comments in `gilir show …` before editing” (latest human comment, excluding the note already attached) is absent; only `review_feedback` is used. |
| W1d | M | `prompt.go:17-19,67-98` | absent | `<changes_requested>` / `<unblock_note>` notes with the claim/comment adjacency rules are absent; review feedback is a free-form `## Review feedback` section instead, and an unblock note is never sent. (ran: changes / unblock_note) |
| W1e | L | `prompt.go:12,19` | `watcher.mbt:393-394` | Body is sent with its trailing newline, and the prompt ends without main's exact footer wording (`--actor "agent:…"`, “Gilir does not move the task for you”). |
| W2 | H | `watcher.go:396-475` | `observe.mbt:97-136`, `client.mbt:691` (`inbox` never called) | Inbox/`MessageCreatedAt` are never read: a queued (not yet delivered) prompt looks quiet, so a task settles/`waiting.idle` while its prompt is still queued; a restart of OpenCode under a queued inbox is also indistinguishable. (ran: quiet_none / queued_prompt) |
| W3 | H | `watcher.go:510-563`; `store/tasks.go` (block settles attempt) | `planner.mbt:199-251`; `store/tasks.mbt` block path | A manual block of a dispatched task never closes its attempt; Unblock therefore returns to `in-progress.running` on the dead session instead of `todo.unblocked` + a fresh dispatch, and no fresh prompt/unblock note is ever sent. (ran: sessions 1/prompts 1 vs 2/2) |
| W4 | H | `watcher.go:635-673` | `observe.mbt:44-53`, `planner.mbt:237-242` | Pending forms/permissions are not scoped to the attempt's session tree (no `SessionRoot` walk) and the detail text `Waiting on question: <title>` / `Waiting on permission: <action> <resources…>` `(and N more)` is lost — the port stores the generic `OpenCode is waiting for input`. (ran: form, permission) |
| W5 | H | `watcher.go:380-388,567-581` | `observe.mbt:80-104`, `planner.mbt:190-192` | A vanished linked session is settled as quiet (`settling`→`waiting.idle`) instead of failed; the “a running shell under the attempt keeps the slot” escape (`shellsRunning`) does not exist. (ran: vanish) |
| W6 | H | `watcher.go:488-493,704-713,943-949` | `planner.mbt:186-258` (no pid rule) | No server-pid comparison for linked attempts (a restarted OpenCode under a quiet session is never detected) and no failure of an unprompted reservation bound to a stale pid — such a `starting` attempt is never resumed and never failed, so it blocks its task forever. (ran: pid_change_running stays `running`/`settling`) |
| W7 | H | `watcher.go:277-303,721-803,974-991` | `watcher.mbt:324-348,438-455` | Any prompt/worktree/session error (5xx, timeout, lost response) abandons the attempt and fails the task; main keeps the identical message id and retries, fails only on definitive 4xx (not 401/403/408/429). Also no `uncertain` set, no `ReleasePrompt` after a failed send, no re-`ClaimPrompt` arbitration, and the “skip capacity-blocked candidate so a later uncertain one can retry” loop. (ran: prompt_503 → port task failed, main retried and ran; uncertain_retry) |
| W8 | H | `opencode/client.go:639-646`, `watcher.go:741-749` | `client.mbt:850-861`, `watcher.mbt:438-440` | A pre-existing session id in another directory is accepted: the port never compares the created session's directory, and has no `SessionDirectoryMismatch` failure message. |
| W9 | H | `watcher.go:757-779,921-972` | `watcher.mbt:88-128,418-458` | Bootstrap is never re-gated on the task leaving the run or on the queue being paused between worktree/link and prompt; `AbandonAttemptBeforePrompt` has no port equivalent. |
| W10 | H | `watcher.go:726-769,933-949` | `watcher.mbt:218-246` | No guard against prompting an already-running session: the port checks only the tick's cached observation (and not at all before the prompt), main re-reads `ActiveTrees` immediately before sending. |
| W11 | M | `watcher.go:161-186`, `opencode/connector.go` | `watcher.mbt:506-528`, `serve.mbt:18-19` | No connection abstraction: discovery happens once at startup, there is no 401 re-discovery/backoff, no immediate tick retry after credential rotation, and no secret redaction of the published error. |
| W13 | M | `opencode/client.go:304-342` | `client.mbt:798-820` | Worktree creation sends no `from: <repo_path>`. (ran: bodies) |
| W14 | M | `watcher.go:810-825` | `watcher.mbt:427-435` | A recorded worktree is reused without checking it still exists / is a directory; main fails closed with the `git worktree add` restore hint. (ran: worktree_missing scenario reads the same) |
| W16 | M | `watcher.go:221-225` | `watcher.mbt:100` only | No per-tick “attempt belongs to another OpenCode server” refusal: only the recovery path compares `server_url`, so the port can dispatch/reconcile attempts reserved against a different endpoint. |
| W17 | L | `watcher.go:40,741,846-917` | `watcher.mbt:354-368,431,438-439`, `serve.mbt:66` | Tick 1 s vs 500 ms; worktree name from the task id instead of a reserved title slug; session title is the raw task title instead of `Gilir task <id>`. (ran: bodies) |

## 2. NEW gaps (not in docs/parity-audit.md)

| # | Sev | main | port | what differs |
|---|---|---|---|---|
| N1 | H | `watcher.go:272-315` (candidates bootstrapped through `ready()` capacity gate, ≤1 dispatch/tick) | `watcher.mbt:88-128` + `418-458` | The recovery path calls `start_attempt` for **every** `in-progress.starting`+reserved attempt in one tick with no `queue_settings`, no `open_slot_count` and no pause check, so a crash after reserving several tasks (or `max_concurrency` lowered while they are stranded) is resumed past `max_concurrency` and past the one-dispatch-per-tick rule. |
| N2 | H | `watcher.go:471,510-541` (`ranAfterPrompt := resumed \|\| !delivered \|\| s.IdleAt >= deliveredAt`) | `observe.mbt:97-104` (`idle_at` computed, never used), `planner.mbt:225-236` | The port judges `failed`/`interrupted`/`succeeded` without comparing `idleAt` to the prompt's delivery time, so a stale outcome from an earlier run in the same session fails (or “completes”) a freshly re-prompted attempt; `outcome` is also trusted when the prompt was never delivered. |
| N3 | M | `watcher.go:483-508` (`work.busy` wins over `pending`) | `planner.mbt:237-242` (`pending_input` first) | When one session of the tree asks a question while another (subagent/sibling) still works, main keeps the task `in-progress.running` and only main's `blocked`-ancestor walk suppresses “busy”; the port immediately moves it to `waiting.input`, so a tree that is still working is recorded as waiting on a person (and its wait clock starts). |
| N4 | M | `watcher.go:512-528,519-520` (`FinishAttemptLeavingTask(…, t.status)`) | `watcher.mbt:194-206` (`expected = [InReview, Done, Backlog, Todo(Queued), Todo(ChangesRequested), Todo(Unblocked)]`) | The port accepts any departed status, not just the one observed; a task that moved again between observation and write (e.g. in-review→done, or backlog→todo) still gets its attempt closed, which is exactly the case main's single-expected-status check protects against. |
| N5 | M | `watcher.go:846-905` (`ReserveWorktreeName`, duplicate-name failure, `matchesLegacyWorktreeName`, `legacyWorktreeName`) | `watcher.mbt:464-479` (`reusing_worktree`) | No reserved-name bookkeeping (a second task can pick the same slug and the retry cannot recognise its own earlier create), no “multiple OpenCode worktrees are named %q” failure, and no adoption of the pre-reservation `gilir-<dbid>-<n>` name (and its `-2` suffix), so a worktree created by an older Gilir is duplicated. |
| N6 | M | `watcher.go:130-141,175-185`; `cmd/gilir/serve.go:239-249`, `commands/changes.go:36-50` | `watcher.mbt:498-528`, `httpd/app.mbt:141-144` | No `Snapshot.Revision` / `Changed` channel: `set_runtime` overwrites the published count on every tick with no change detection, so nothing wakes status listeners/SSE; main bumps a revision **only** when `Occupied`/`Error` change (external session activity deliberately leaves it untouched). |
| N7 | M | `watcher.go:209-212` | `watcher.mbt:37` (`server_pid() catch {0}`), `observe.mbt:138-147` | An unreadable `GET /api/info` fails the whole tick in main; the port swallows it (`pid = 0`), still reports `health = Available` and still applies attempt decisions (settle/timeout/close) with no known server identity, only refusing the reservation itself. |
| N8 | L | `watcher.go:113` | `watcher.mbt:498-501` | The initial snapshot error `not yet polled` is absent: the port publishes `occupied = None, error = ""`, i.e. “unknown but healthy”, before the first tick. |
| N9 | L | `watcher.go:372-374` | `planner.mbt:190-258` | No validation that a linked session id starts with `ses`; the port only discovers it when a client call rejects the id, so the failure surfaces as a generic tick error rather than “attempt … is linked to unexpected session …”. |
| N10 | L | `watcher.go:114-128` | `watcher.mbt:36-63` | Port-only: the recovery gate is stricter than main (`client.url() == attempt.server_url` **and** pid), while every other attempt is not checked at all (see W16). |

## 3. Port-only behaviors (no main equivalent)

| # | Sev | behavior |
|---|---|---|
| P1 | H | Recovery loop inside `tick` (`watcher.mbt:88-128`) bypasses capacity/pause and is not limited to one dispatch per tick (N1). |
| P2 | M | `CloseDeparted` with a status *set* instead of the observed status (N4). |
| P3 | L | `start_attempt` maps every bootstrap error to `Abandoned` + `SessionFailed` (`watcher.mbt:324-348`), producing an `abandoned` attempt outcome where main records `failure` with a specific message (also W7). |
| P4 | L | Port-only stricter recovery gate (`url`+`pid`, N10). |

## 4. Coverage / proof

| main file | lines | functions read | gap rows |
|---|---|---|---|
| `internal/watcher/watcher.go` | 996 | 28 (`New`, `NewWithConnection`, `fixedConnection.Client/Failed/Redact`, `Snapshot`, `Run`, `Tick`, `tick`, `SessionID`, `reattach`, `MessageID`, `observe`, `shellsRunning`, `transition`, `treeWork`, `orUntitled`, `unprompted`, `bootstrap`, `worktree`, `matchesLegacyWorktreeName`, `legacyWorktreeName`, `ready`, `busy`, `running`, `closedMeanwhile`, `abandonIfMoved`, `rejected`, `definitive`, `finish`) + 8 types/consts | 20 (W1–W17 with sub-rows + N1–N10) |
| `internal/watcher/prompt.go` | 99 | 4 (`dispatchPrompt`, `abandonedAfterWork`, `dispatchNote`, `promptNote` type) + `promptXML` | 5 (W1, W1a–W1e) |

Cross-checked against `main/internal/store/{queue,statemachine,worktree_name,models}.go` and
`main/internal/opencode/{client,connector,discover}.go` for the store/client behavior the
watcher depends on; and against port `server/store/attempts.mbt`, `server/store/tasks.mbt`,
`shared/domain/{planner,status,model}.mbt`, `server/opencode/{client,observe}.mbt`,
`server/cli/serve.mbt`.

Existing IDs already covering parts of this area (not re-detailed here): W1, W2, W3, W4, W5,
W6, W7, W8, W9, W10, W11, W13, W14, W16, W17, S3, S4, S9, S14, S19.

Scratch evidence (mock + drivers + per-scenario main/port results and request logs):
`$S/audit/watcher/` (`mock.py`, `run.sh`, `compare.sh`, `scenario.py`, `out-*.txt`,
`c-<scenario>-{main,port}/`). No processes left running. Every binary run used a copied
executable, `--db` inside the scenario directory, `GILIR_URL=http://127.0.0.1:<own port>`,
`GILIR_OPENCODE_URL` pointing at that scenario's own mock, and
`HOME`/`XDG_DATA_HOME` inside the scenario directory, so nothing touched
`~/.local/share/gilir`.
