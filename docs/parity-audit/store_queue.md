# Store / queue audit — assigned MAIN files

MAIN = `$S/main`, PORT = `/Users/armedi/.herdr/worktrees/gilir/moonbit`.
Scope: `internal/store/{queue,store,schema,activity,worktree_name,doc}.go` vs
`server/store/{attempts,store,schema}.mbt`, `shared/domain/{planner,status,events}.mbt`,
`server/watcher/watcher.mbt`, `server/hooks/hooks.mbt`.

Method: read both sides fully; ran both binaries for a schema dump, a
foreign-DB open, `service.update` (incl. no-op and bad types), activity/ID
output, and a mock-OpenCode dispatch probe (both daemons, same mock, same seed).
Existing IDs from `docs/parity-audit.md` are cited rather than re-described.

## queue.go (22 funcs read: QueueSettings, UpdateQueueSettings,
readQueueSettings, boolInt, Reserve, nullableTextValue, ResumeSessions,
resumeCandidates, insertReservedAttempt, ListOpenAttempts, attemptByID,
scanAttempt, openAttemptOf, SetTaskWorktree, LinkSession, FinishAttempt,
finishAttemptTx, ClaimPrompt, ReleasePrompt, FinishAttemptLeavingTask,
TransitionAttempt, waitTimeoutComment)

| # | Sev | main file:line | port | what differs |
|---|---|---|---|---|
| Q1 | H | queue.go:129-265 (`Reserve`) | attempts.mbt:382-476 | Reservation is no longer chosen by the store. Main selects the candidate **inside** the write transaction with `ORDER BY priority, todo.changes_requested/unblocked, count(in-review blockers), seq`. The port takes a `task_id` from the caller, reads settings/attempts/tasks/deps and inserts in a *later* transaction, so the ordering is the planner's (see S9) and eligibility can change between read and write. |
| Q2 | H | queue.go:160-187 | planner.mbt:261-267 (S9) | Tie-break "fewer blockers currently in review" is gone from both the SQL and `candidate_key`; a task with 2 in-review blockers outranks one with 0. |
| Q3 | H | queue.go:218-220, 199-217 | attempts.mbt:304-316 | Attempt IDs are `att-<now>-<counter>-<task>` from an in-process counter, not 128-bit random hex. Two Gilir processes opening the same DB both start their counter at 0 in the same millisecond, so the "unique across independent databases" property in doc.go:50-53 is lost; only the row PK catches a collision, and `reserve`/`resume_sessions` do not retry (main retries 3×). |
| Q4 | M | queue.go:127-136 (`Reserve` validates serverURL/serverPID) | attempts.mbt:388-393 | Same checks for `reserve`; but main also stores/validates `server_pid > 0` on the attempt, the port stores it (schema has the CHECK) — parity. No gap. *(row kept only because the store-level contract differs in who calls it; see Q1.)* |
| Q5 | H | queue.go:632-642, 713-729, 726-728 (`SetTaskWorktree`/`LinkSession` validation) | attempts.mbt:505-569, 591-650 | `attempt_id` is never trimmed/validated, and `directory`/`worktree` are not required to be **absolute** (`filepath.IsAbs`) nor `filepath.Clean`ed. A relative worktree is persisted verbatim. Main rejects blank/relative IDs and paths with ErrInvalid. |
| Q6 | H | queue.go:644-701 (`SetTaskWorktree`) | attempts.mbt:505-569 | Completed-attempt check is only `a.state='reserved'` in the lookup: a *missing* attempt and a *finished* one collapse into NotFound/Conflict inconsistently, and — more importantly — the port never rejects `SetTaskWorktree` on an attempt that is already finished if the task already has a worktree (the `existing != directory` branch runs first, so a finished attempt with the same directory returns success instead of Conflict). |
| Q7 | M | queue.go:670-694 (`SetTaskWorktree`) | attempts.mbt:544-563 | Main sets `tasks.updated_at` and calls `clearWorktreeName` when it records a worktree; the port updates only `worktree` and never releases a reserved name (see W1). `updated_at` is stale after the first dispatch. |
| Q8 | M | queue.go:709-786 (`LinkSession`) | attempts.mbt:591-650 (S14) | No conflict when the session exists under a different attempt/URL (INSERT OR IGNORE swallows it), no worktree-match check, event appended unconditionally → duplicate `session.linked`. Session state is written as `active` (main: `linked`). |
| Q9 | H | queue.go:709-786 | attempts.mbt:600 | `worktree` column is copied from the task inside SQL, so a task with no recorded worktree links a session with `NULL` worktree, where main refuses the link until a worktree exists. Sessions can therefore exist with no worktree. |
| Q10 | H | queue.go:799-839 (`FinishAttempt`) | attempts.mbt:653-663 | The failure path is missing: main closes the attempt **and** fires `SESSION_FAILED` (task → failed, detail = failure detail) when it is the task's latest attempt and the task is still scheduler-owned. The port's `finish_attempt` only closes the attempt; the watcher compensates by firing `SessionFailed` separately (watcher.mbt:169-188), so a direct store caller (or any path that finishes without firing) leaves the task running with no attempt. |
| Q11 | M | queue.go:820-836 | attempts.mbt:653-663 | No latest-attempt check in the store; a stale failure cannot be distinguished from a current one. |
| Q12 | H | queue.go:908-947 (`ClaimPrompt`) | attempts.mbt:572-588 (`mark_prompt_claimed`) | The claim is not conditional (`prompt_claimed_at IS NULL`) and returns nothing, so "true exactly once per attempt" is gone: a second caller silently re-stamps the time and proceeds to prompt again. The NotFound discrimination is also gone (missing attempt is a no-op). |
| Q13 | H | queue.go:951-961 (`ReleasePrompt`) | absent | No way to undo a claim whose POST definitely failed. Main's watcher calls it on a definitive rejection so the next tick can retry with the same message id. |
| Q14 | M | queue.go:969-1010 (`FinishAttemptLeavingTask`) | attempts.mbt:672-688 | Main returns Conflict for a finished/missing attempt; the port raises Conflict/NotFound. Mostly parity, except the port calls `require_reserved_attempt` **before** the status check, so an attempt already closed by another path makes the whole "leaving task" call an error where main also errors — parity. No gap. |
| Q15 | H | queue.go:1028-1083 (`TransitionAttempt`) | tasks.mbt:1065-1081 (`fire`) | The scheduler trigger no longer runs in one transaction with the attempt: main loads attempt + task, rejects `attempt.state != reserved` with Conflict, restricts the trigger to the six scheduler triggers, and passes `observedAt` (the scheduler's clock) as the transition's `status_since` and activity timestamp. The port's `fire` re-reads the task by ID, accepts any trigger, ignores the attempt entirely, and always uses `Store::now()` — so settle/wait timers are measured on the store clock and a trigger can be fired for a task whose attempt is already closed. |
| Q16 | H | queue.go:1062-1076, 1088-1107 (`TransitionAttempt`/`waitTimeoutComment`) | absent (S4) | WAIT_TIMEOUT no longer appends the explanatory `task.commented` (waited duration, session id + URL, "left running", resume instructions). |
| Q17 | M ✔ | queue.go:1024-1027 | status.mbt:842-843, 878-879 | A TREE_ACTIVE that lifts a timeout block is recorded with reason `auto_unblocked` on main; the port reuses `tree_active`. |
| Q18 | M | queue.go:305-409 (`ResumeSessions`) | attempts.mbt:87-236 | `observedAt` is a raw Int64 with `> 0` meaning "use it" (a legitimate 0/epoch stamp cannot be expressed); main also truncates to microseconds. Selection moved into `@domain.select_reattach` (fine), but the port iterates `list_open_attempts()` once *before* the loop, so a task whose attempt it just opened for another candidate is still considered open (harmless), while `hasOpenAttempt` per candidate in main is exact. |
| Q19 | M | queue.go:366-371, 373-383 | attempts.mbt:170-210 | Re-link writes session state `active` (main `linked`) and the port appends a `session.linked` event for the re-attach (main records only the status change + resumed attempt). It also fails the whole batch with Conflict when one candidate does not move, where main skips candidates the machine refuses (`canFire`) before opening an attempt. |
| Q20 | M | queue.go:454-476 (`insertReservedAttempt`) | attempts.mbt:149-169 | Retry-on-constraint (3 attempts) is gone; a single insert error aborts the whole resume transaction. |
| Q21 | L | queue.go:528-584 (`scanAttempt`) | attempts.mbt:3-30 | Status validation: main rejects a non-leaf status with `unsupported status %q`; the port's `column_status` accepts every leaf and raises a generic "unknown task status", and never checks leaf-ness. Cosmetic message difference. |
| Q22 | L | queue.go:594-622 (`openAttemptOf`) | absent | The `(attempt, first session, prompt_claimed)` projection used by the timeout comment is gone with Q16. |
| Q23 | L | queue.go:267-273 (`nullableTextValue`), 110-115 (`boolInt`) | n/a | Pure helpers; behavior covered by the callers above. |

## store.go (27 funcs read)

| # | Sev | main file:line | port | what differs |
|---|---|---|---|---|
| T1 | H | store.go:36, 93-118 (`checkDatabaseState`) | store.mbt:49-64, 67-81 | No `user_version` scheme at all. Main stamps/validates `PRAGMA user_version = 7` and refuses (a) a newer version, (b) any non-zero other version, (c) a non-empty file with version 0 ("not empty and carries no gilir schema version"), leaving the file byte-identical. The port runs `CREATE TABLE IF NOT EXISTS` on *any* file: **confirmed** — serving a file containing only `unrelated(x)` succeeded and stamped the full 14-table schema onto it. |
| T2 | M | store.go:88-118 | store.mbt:67-81 | Only the Go-era `tasks.id TEXT` shape (S19) is refused; a Go database whose tasks table lacks the generated column would be silently "upgraded" in place. |
| T3 | L | store.go:101-104 | store.mbt:76-79 | Error text: main distinguishes newer vs unsupported and tells the operator to delete the file; the port says "uses the Go-era schema; stop the old service and move or remove the database". |
| T4 | M | store.go:142-167 (`databaseDSN`) | schema.mbt:5 | `PRAGMA foreign_keys=ON` is executed by the schema statement list, so it applies to the single connection only and is not part of the DSN; `synchronous=NORMAL` is added (main keeps the default FULL). `busy_timeout`/WAL match. |
| T5 | M | store.go:169-229 (`initialize`) | store.mbt:49-64, schema.mbt:31 | Fresh DB seeding differs: main inserts `queue_settings` with `updated_at = now` and a **random hex** `database_id`; the port inserts `updated_at = 0` (confirmed: `1|0|1|0`) and `database_id = gilir-<now>-<counter>` (confirmed `gilir-1796485199137-0`). Two processes creating a DB in the same millisecond with counter 0 collide, and a `0` timestamp is a value `parseTime` cannot represent in main. |
| T6 | M | store.go:233-245 (`DatabaseID`) | store.mbt:197-213 | Missing row → NotFound is parity; but the port generates the ID lazily in `ensure_meta` even for an existing DB that has none (main only creates it at schema creation and errors otherwise), so a foreign/partial DB gets an identity stamped. |
| T7 | M | store.go:261-289 (`withTx`) | store.mbt:144-158 | Main bumps an in-process `activityRevision` and closes `activityChanged` after any transaction that appended activity, so `/api/v1/.../wait`-style change notification is exact; the port has no equivalent (SSE polls `events`, hooks poll). Anything waiting on "activity changed" only sees it at the next poll. |
| T8 | M | store.go:291-313 (`nowUTC`/`formatTime`/`parseTime`/`randomHex`) | store.mbt:91-93 | Timestamps are epoch-ms integers instead of RFC3339Nano text (S19-adjacent, storage format). `parseTime` has no counterpart: corrupted timestamps are silently returned as raw integers instead of a "parse stored timestamp" error. |
| T9 | M | store.go:315-340 (`validateID`, `normalizeTaskID`, `normalizeActor`) | model.mbt:26-42, 635-642 | `normalizeTaskID` canonicalizes `GILIR-n` and **rejects** malformed text before it reaches SQL; the port's command layer parses TaskId (cli does), but `TaskId::parse` rejects leading zeros where main's `taskid.Parse` *also* rejects them — parity. Actor: main trims and rejects empty; the port additionally caps at 128 chars and rejects longer (main accepts arbitrarily long actors) — port-only divergence. |
| T10 | M | store.go:342-358 (`isConstraintError`/`mapConstraintError`) | absent | No constraint-vs-other discrimination anywhere: every INSERT error becomes `Conflict("already exists")` or `Internal`, so a FK violation is reported as "already exists". |
| T11 | M | store.go:369-412 (`appendActivity`) | store.mbt:361-417 | Main inserts **one** activity row and validates type/actor; the port inserts the same row *and* a duplicate `events` row, so every mutation is stored twice (confirmed: 13 activity rows = 13 event rows for the same 13 mutations). The `events` row also embeds `"id": 0` in its JSON envelope. |
| T12 | M | store.go:377-380, 390-394 | store.mbt:361-368 | Zero `Timestamp` means now in main; the port uses whatever is passed (callers pass `Store::now()`, so mostly parity) and does not default a non-positive value. |
| T13 | M | store.go:403-411 | store.mbt:395-401 | The returned Activity has the real id and the original `task_id`/`project_id`; the port's `events` envelope hard-codes id 0 and drops `task_id`/`project_id` from the payload, so `activity_after` has to re-derive them — and sets `project_id: None` unconditionally (store.mbt:566). |
| T14 | M | store.go:456-487 (`scanActivity`) | store.mbt:530-580 | Decoding: main unmarshals `data` into a map and keeps it (nil → `{}`); the port re-derives `task_id` from inside the payload and throws away rows whose payload is not an object (`data: null`). `project_id` is always lost. |
| T15 | L | store.go:489-499 (`requireTask`) | tasks.mbt:42-64 | NotFound text `task %s` vs `task GILIR-n`; both NotFound. |

## schema.go (14 statements read)

| # | Sev | main file:line | port | what differs |
|---|---|---|---|---|
| C1 | H | schema.go:24-50 | schema.mbt:9 | `tasks.id` is not a column at all: main has `id TEXT GENERATED ALWAYS AS ('GILIR-'||seq) STORED UNIQUE` plus `UNIQUE(id, project_id)`, and every referencing table stores the text ID; the port drops the generated column, stores `INTEGER` task ids everywhere, and the composite FKs point at `tasks(seq, project_id)`. (S19 covers id format; the schema-level divergence is that a Go DB and a port DB can never interoperate and `GILIR-n` must be formatted at every boundary.) |
| C2 | H | schema.go:32-39, 42-43, 70-74, 111 | schema.mbt:9, 11, 17 | CHECK constraints dropped: `tasks.status IN (...)` (14 leaves), `tasks.priority IN (...)`, `tasks.worktree IS NULL OR trim<>''`, `dispatch_attempts.state IN ('reserved','success','failure','abandoned')`, `dispatch_attempts.outcome IN (...)`, `repo_path`/`server_url` non-blank, `queue_settings.max_concurrency > 0` is kept but `paused IN (0,1)` kept; **no** constraint guards the status/priority columns now, so a corrupted row is accepted and only fails later in `column_status`. (S19 mentions "missing schema CHECKs".) |
| C3 | M | schema.go:63-79 vs schema.mbt:11 | `dispatch_attempts.outcome` lost its `IS NULL OR ...` check and `state` its enum check, but both are still written by the port's own code. | |
| C4 | M | schema.go:4-5, 13, 20-21, 24-25 | schema.mbt:6-18, 19-26 | `STRICT` kept on all tables (parity); new tables added (`events`, `comments`) and new indexes/triggers, and the row-shape normalisation means `sqlite3 .schema` is not comparable column-for-column (confirmed diff). |
| C5 | M | schema.go:92-100 (activity) | schema.mbt:13-14 | The append-only triggers cover `activity` in both, but the port **also** makes `events` append-only (main has no events table), so a Go-era database has no place to put the port's duplicate feed. |
| C6 | L | schema.go:115-119 (`store_meta`) | schema.mbt:18 | Same table; the port also stores worktree-name reservations here (main too) — parity, but the port never calls `clearWorktreeName` (Q7). |
| C7 | L | schema.go:121-131 (indexes) | schema.mbt:19-26 | All main indexes exist plus `idx_events_id`, `idx_comments_task`. Parity. |

## activity.go (4 funcs read)

| # | Sev | main file:line | port | what differs |
|---|---|---|---|---|
| A1 | M | activity.go:19-54 (`ActivityAfter`) | store.mbt:530-580 | Cursor space changed from `activity.id` to `events.id` while the API, hooks and `hook_cursors.last_id` keep working — two autoincrement tables drift (confirmed: insert a legacy activity row without an event and the cursor skips it; `activity_after` simply cannot see it). |
| A2 | M | activity.go:20-28 | store.mbt:530-534 (S18) | No validation: a negative `after` is not rejected, `limit <= 0` is not defaulted to 100, and `limit > 1000` is not clamped — the raw Int32 goes straight into `LIMIT`. |
| A3 | M | activity.go:59-74 (`HookCursor`) | store.mbt:583-603 | `hook` is not trimmed or required: `""` is accepted and creates a cursor row keyed by the empty string (schema CHECK rejects it, so the error is a generic Internal). |
| A4 | M | activity.go:80-111 (`SaveHookCursor`) | store.mbt:608-626 | Monotonic guard is `max(existing, excluded)` (keeps new), main uses `WHERE excluded.last_id > hook_cursors.last_id`; net effect is parity for monotonicity, but the port never validates `cursor >= 0` and never rejects `cursor > latest_activity_id`, so a hook can store a cursor in the future and silently skip every future event. |
| A5 | M | activity.go:56-58, 76-79 | store.mbt:583 (comment) | Main documents/uses the *activity* id as the cursor space ("start at LatestActivityID"); the port starts at `latest_event_id()` (store.mbt:159/hooks.mbt:159) — same name, different table, so a DB that has activity rows but no events rows starts every hook at 0 and replays the whole history. |
| A6 | M | activity.go:115-123 (`LatestActivityID`) | store.mbt:420-434 (`latest_event_id`) | Returns `max(events.id)`, not `max(activity.id)`. |

## worktree_name.go (3 funcs read)

| # | Sev | main file:line | port | what differs |
|---|---|---|---|---|
| W1 | H | worktree_name.go:17-73 (`ReserveWorktreeName`) | absent | The whole durable name reservation is gone. Main keeps the first slug chosen for (OpenCode project, task) in `store_meta['worktree_name/<project>/<task>']`, returns `existing=true` on a retry, and appends `-2`, `-3` while the name is taken by another reserved name or by a directory in the project. The port derives the name from the task id every tick (watcher.mbt:354-368, 431) — so a retried bootstrap after a crash asks OpenCode for the same name again and relies on `list_worktrees` matching, and two tasks whose titles slugify the same are not disambiguated at all. |
| W2 | M | worktree_name.go:75-91 (`worktreeSlug`) | watcher.mbt:354-368 | Slug algorithm differs: main lowercases the **title**, joins non-alphanumerics with `-`, caps at 48 chars on a word boundary and falls back to `task`; the port slugifies the task **id** (`GILIR-1` → `GILIR-1`), so worktree directories are named after ticket numbers rather than the task (W17 in the existing doc covers the "name from task id" part; the 48-char cap and `-2` suffixing are new). |
| W3 | M | worktree_name.go:93-97 (`clearWorktreeName`) | absent | Reserved names are never released when the directory is finally recorded (see Q7), so a reused task keeps its old reservation forever. |
| W4 | L | worktree_name.go:17-25 | attempts.mbt:505-533 | Main validates the attempt is reserved and returns Conflict when finished; the port's equivalent path (`set_task_worktree`) checks `state='reserved'` in the lookup and maps a miss to NotFound — same idea, different code. |

## doc.go (package documentation only)

| # | Sev | main file:line | port | what differs |
|---|---|---|---|---|
| D1 | M | doc.go:3-13 | schema.mbt:1-3, store.mbt:27-41 | The documented DSN contract (`_pragma=foreign_keys(1)&_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)&_txlock=immediate`) is not what the port uses: no `_txlock=immediate` equivalent is documented/needed (the port issues `BEGIN IMMEDIATE` manually) and pragmas are per-connection statements. Tools opening either DB with main's DSN see different behavior. |
| D2 | M | doc.go:14-27 | store.mbt:40-41 | The doc's model is "text task id in every referencing table, order by seq"; the port stores integer task ids and formats `GILIR-n` at the boundary, so any direct SQL reader written against main (dashboards, scripts, `sqlite3`) sees different columns and values. |
| D3 | L | doc.go:29-42 | store.mbt:359-417 | "All domain mutations execute in one transaction and append an immutable activity row" — the port appends **two** rows (activity + events), and `events` is append-only while `activity` also is; the audit trail is duplicated. |
| D4 | L | doc.go:50-53 | store.mbt:361-417 | "Attempt IDs are random 128-bit identifiers unique across independent Gilir databases" — no longer true (Q3). |

## Port-only behaviors in this area

| # | Sev | port | what differs from main |
|---|---|---|---|
| P1 | H | schema.mbt:14, store.mbt:361-417, 437-527 | A second append-only `events` table duplicates every activity row and is the only cursor space for SSE and hooks; `activity` is written but no longer read by anything except `show`. |
| P2 | H | store.mbt:717-736 (`insert_legacy_event`), tasks.mbt:1125+ (`backfill_comments`) | A comment backfill runs on every `Store::open` and rewrites the events table into `comments`; main has no comments table. |
| P3 | M | store.mbt:161-194 (`ensure_meta`) | A database identity is generated lazily on open for any DB that lacks one, so a foreign/partial file is claimed as a Gilir database. |
| P4 | M | attempts.mbt:304-316, 87-236 | Attempt ids are human-readable and monotonic (`att-<ms>-<n>-<task>`), so they leak the DB's start time and are guessable. |
| P5 | M | status.mbt:574-586 | `SessionResumed` with no open attempt is `NotPermitted`; main would still transition. (Deliberate tightening, but it means a resumed session observed between attempt open and trigger cannot move the task.) |
| P6 | L | model.mbt:635-642 | Actors longer than 128 characters are rejected; main accepts any non-empty string. |
| P7 | M | schema.mbt:5 | `synchronous=NORMAL` is forced, where main leaves SQLite's default (`FULL`) and only sets WAL/busy_timeout/FKs. |

## Totals

Read: queue.go 22 functions, store.go 27, schema.go 14 statements, activity.go
4, worktree_name.go 3, doc.go 4 documented contracts.

Rows: 23 (queue) + 15 (store) + 7 (schema) + 6 (activity) + 4 (worktree_name) + 4 (doc) = **59** main-behavior rows; 7 port-only rows. Status: 24 GAP, 27 PARTIAL, 6 L (only listed where they are real differences), 2 rows marked parity inside the tables and not counted. Everything not rowed here matched.

### New gaps (not in docs/parity-audit.md)

- **H** Q1 — reservation selection moved out of the store transaction (stale read/write window).
- **H** Q3 — attempt ids are an in-process counter, not random 128-bit (cross-process collision, no retry).
- **H** Q5 — `set_task_worktree`/`link_session` accept blank attempt ids and relative worktree paths.
- **H** Q7 — worktree recording does not bump `tasks.updated_at` and never releases the reserved name.
- **H** Q9 — sessions can be linked with a NULL worktree (main refuses until one is recorded).
- **H** Q10 — `finish_attempt` no longer fails the task on `failure` for the latest scheduler-owned attempt.
- **H** Q12 — prompt claim is unconditional and returns no "claimed" flag (not exactly once).
- **H** Q13 — `ReleasePrompt` has no counterpart.
- **H** Q15 — scheduler triggers bypass the attempt: no attempt-state check, no scheduler-trigger whitelist, no `observedAt`.
- **H** T1 — no `user_version` check; any non-empty foreign SQLite file is adopted and schema-stamped.
- **H** W1 — worktree name reservation / `-2` suffixing removed.
- **H** P1 — duplicate `events` feed; activity and hooks written twice.
- **H** P2 — comment backfill on every open rewrites the audit feed.
- **M** Q11 — no latest-attempt check on failure.
- **M** Q18 — `observedAt` cannot express epoch-0 and is not truncated.
- **M** Q19 — re-attach records a spurious `session.linked` and aborts the batch on one refusal.
- **M** Q20 — no retry on attempt-id collision during resume.
- **M** T4 — `foreign_keys` is a statement, not a DSN pragma; `synchronous=NORMAL` added.
- **M** T5 — fresh DB seeds `queue_settings.updated_at = 0` and a predictable `database_id`.
- **M** T6 — database identity generated lazily for existing files.
- **M** T7 — no in-process activity-changed notification.
- **M** T8 — timestamps are ints; corrupted values are not rejected.
- **M** T10 — no constraint-error discrimination (FK violation reported as "already exists").
- **M** T11/T13/T14 — events envelope hard-codes id 0, drops task_id/project_id, re-derives them on read.
- **M** C3 — `dispatch_attempts.state`/`outcome` enum CHECKs dropped.
- **M** A1/A5/A6 — hook/SSE cursor moved to `events.id`; `LatestActivityID` semantics changed.
- **M** A3/A4 — hook name/cursor not validated (empty name, future cursor accepted).
- **M** W2 — worktree slug derived from task id, no 48-char cap, no `-2` suffix.
- **M** P3 — foreign files get a generated `database_id`.
- **M** P7 — `synchronous=NORMAL` forced.
- **L** Q21 — non-leaf status accepted by `column_status`.
- **L** T3 — different "delete the database file" wording.
- **L** W4 — worktree/attempt validation split across two queries.
- **L** P6 — 128-char actor cap.

### Existing IDs this area covers (new detail added)

S4 (Q16), S8 (T7-adjacent no-op `service.update` — confirmed both still write `queue.updated` on a real change; the port additionally writes it on a **no-op**, main does not, and the port emits two rows for one change because `append_event` duplicates), S9 (Q2), S14 (Q8), S18 (A2), S19 (C1, C2, T1, T8), W17 (W2).
