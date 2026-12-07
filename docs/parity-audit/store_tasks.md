# Parity audit — `store_tasks` (store/tasks.go, statemachine.go, models.go)

Scope: main `internal/store/{tasks,statemachine,models}.go` vs port
`server/store/{tasks,store}.mbt`, `shared/domain/{status,model,events,dag}.mbt`.

Method: read every function on both sides; drove `$S/gilir-main` (port 46300) and
the port binary (port 46301) against identical seeded SQLite DBs through each
binary's own CLI (`--json`) and through raw `POST /api/v1/command` vs
`/api/v1/rpc`, including a full 15 leaf-state × 2 attempt-states × 11 command
matrix with the task pinned identically in both DBs (log: `audit/store_tasks/table.out`),
plus attempt-side-effect fixtures (`attempts.out`). Gaps below were reproduced;
everything else in the matrix matched. **GAP rows only**, per updated brief.
Existing IDs are cited instead of re-described where the row already covers it.

## internal/store/tasks.go (1365 lines, 28 functions)

| # | sev | main:line (fn) | port | what differs |
|---|---|---|---|---|
| T1 | M ✔ | tasks.go:337-339 + 510-517 (UpdateTask/updateTrigger) | tasks.mbt:464-483 | `in-review → backlog` is treated as request-changes: port requires `--message` and lands in `todo.changes_requested`; main fires UNQUEUE and lands in `backlog` with no message. Verified both directions (`update GILIR-3 --status backlog`). | S5 |
| T2 | M ✔ | tasks.go:361-367 (UpdateTask) | tasks.mbt:444-490 | A non-blank `message` on any non-request-changes update is rejected by main (`a message is only valid when requesting changes`); port silently ignores it and succeeds. Verified for backlog/todo/failed/done sources. | S6 |
| T3 | M ✔ | tasks.go:506-509 (updateTrigger) | tasks.mbt:447-450 | `--status todo` (parent) on a task already in `todo.changes_requested`/`todo.unblocked` is a silent no-op in main; port raises `queued is not permitted while the task is todo.changes_requested`. Verified. | S17 |
| T4 | M ✔ | tasks.go:337-339 (UpdateTask) | shared/protocol/command.mbt:270-279, tasks.mbt:385-388 | Empty-string `"status":""` / `"priority":""` in a raw `task.update` is rejected by main (`unsupported task status ""`); port accepts it and returns an unchanged task. Verified over raw RPC. | NEW |
| T5 | L ✔ | tasks.go:328-333 (UpdateTask) | tasks.mbt:373-376 | Blank title error text: main `task title is required`; port `title cannot be empty`. | NEW |
| T6 | L ✔ | tasks.go:340-344,404-410 (UpdateTask) | tasks.mbt:389-410 | Repo-change error text/codes differ: main `repository N does not belong to project P`; port `repository is not linked to this task's project`; with an open attempt main `has an outstanding dispatch attempt`, port `cannot change the repository while an attempt is open`. | NEW |
| T7 | M ✔ | tasks.go:391-396 (UpdateTask) | tasks.mbt:403-409 | A task that already has a worktree must not change repository (main conflict); port clears the worktree and moves the task to the new repo. Verified: main kept `repo_id=1`+worktree, port returned `repo_id=2`,`worktree=None`. | S11 |
| T8 | H | tasks.go:482-491,566-591 (settleAttemptAfterMove) | tasks.mbt:444-490 (absent) | No attempt settling on human moves. Verified: main closes an idle attempt as `success` (`task moved to in-review while the OpenCode session was idle`) for settling/waiting.idle/timeout_idle → in-review/done; port leaves every attempt `reserved`. | S3 |
| T9 | H | tasks.go:576-583 (settleAttemptAfterMove) | tasks.mbt:496-516 (absent) | `in-progress.starting` (unclaimed prompt) → todo/backlog/block abandons the attempt in main (`... before the prompt was accepted`); port leaves it reserved so the watcher can still prompt a queued task. Verified. | S3 |
| T10 | H ✔ | tasks.go:632-641 (Block) | tasks.mbt:496-516 | Block must append a `task.commented` event carrying the block message (main: 2 events, comment then status_changed); port appends only `task.status_changed`, so `show` loses the reason and it cannot be edited/removed. Verified event lists differ. | U16 |
| T11 | M ✔ | tasks.go:353-357,619-625 (Block) | tasks.mbt:511-513 | Block from `blocked.timeout_input`/`blocked.timeout_idle` is refused by main (`already blocked; add an ordinary comment instead`) but succeeds in port and rewrites the task to `blocked.manual`. Verified both leaves. | S16 |
| T12 | L | tasks.go:619-625 (Block) | tasks.mbt:349-352 | Block refusal text: main names the state and the allowed set (`task X is backlog; only todo, in-progress and waiting tasks can be blocked`); port emits only `blocked is not permitted while the task is backlog`. | S19 |
| T13 | H | tasks.go:720-724,663 (Unblock) | tasks.mbt:519-550 (absent) | `blocked.timeout_idle` unblock must close the idle attempt as `abandoned` with detail `unblocked for a fresh attempt`; port leaves it reserved (no `AbandonedForFreshAttempt` constant exists). Verified. | S3 |
| T14 | L ✔ (order) | tasks.go:704-715 (Unblock) | tasks.mbt:533-546 | Comment/transition order and payload: main writes the `task.commented` (`purpose:"unblock"`) **before** the status change; port writes it after, and the event payload is `{comment:{...}}` without `purpose`, so `show` ordering and filtering differ. Verified. | S15 |
| T15 | L | tasks.go:697-700 (Unblock) | tasks.mbt:349-352 | Timeout-input unblock refusal: main `cannot be unblocked: its OpenCode session is still waiting for input; answer it in OpenCode or stop that session first` (with session id/URL when known); port `unblocked is not permitted while the task is blocked.timeout_input`. | S19 |
| T16 | L ✔ | tasks.go:540-550 (explainRefusedUpdate) | tasks.mbt:349-352 | All actionable refusal hints lost: main distinguishes timeout-input (`waitingForInputHint`, session+URL), manual block (`is blocked; unblock it before moving it to X`), scheduler-owned (`the scheduler owns it until its OpenCode session settles (block it to take it back)`), and generic `cannot move from A to B`; port emits one generic `<reason> is not permitted while the task is <state>`. Verified across the matrix. | S19 |
| T17 | L ✔ | tasks.go:811-813 (SetDependency) | tasks.mbt:873-885 (present branch only) | Self-edge is validated for **both** add and remove in main; port only validates on `present=true`, so `undepend X X` returns `ok` and logs a bogus `dependency.removed`. Verified (`present:false` raw + `undepend` CLI). | S7 |
| T18 | M ✔ | tasks.go:838-869,872-895 (SetDependency) | tasks.mbt:886-927 | Duplicate add / no-op remove: main returns without an event and without touching `updated_at`; port always appends `dependency.added`/`removed` and never bumps `updated_at` (main bumps it on a real change). Verified: 2 adds + 2 removes produced 2 events each in port vs 1 each in main, and main's `updated_at` moved while port's did not. | S7 |
| T19 | L | tasks.go:861-868,887-894 (SetDependency) | shared/domain/events.mbt:151-160 | Event payload key differs: main `{"depends_on_id":"GILIR-2"}`, port `{"task_id":"GILIR-1","depends_on":"GILIR-2"}`. Breaks any consumer keyed on `depends_on_id` (dashboard activity, hooks). Verified via `show`. | NEW |
| T20 | M | tasks.go:941-947 (Comment) | tasks.mbt:664-691 | `task.comment` response shape: main returns the activity record (`{id,type,actor,task_id,project_id,timestamp,data:{message}}`); port returns a `Comment` row (`{id,task_id,actor,message,created_at}`), and stores the event as `{comment:{...}}`. Verified. | NEW |
| T21 | L ✔ | tasks.go:1023-1041 (commentProjectID) | tasks.mbt:599-661 | Edit/remove by a **different actor**: main reports `not found: comment N` (ownership is part of the lookup); port reports `conflict: comment N was written by <actor>`, leaking the author. Verified. | S19 |
| T22 | L ✔ | tasks.go:1002-1004 (mutateComment) | tasks.mbt:599-661 | Editing/removing an already-removed comment: main `conflict: comment N has been removed`; port `not found: comment N on GILIR-x`. Verified. | S19 |
| T23 | L ✔ | tasks.go:1032,1051 (commentProjectID/commentRemoved) | tasks.mbt:644-659 | Unknown comment text: main `not found: comment N`; port `comment N on GILIR-x`. Cosmetic. | S19 |
| T24 | M | tasks.go:1075-1110 (projectTaskActivity) | absent (`tasks.mbt:1029-1061` returns raw rows; `command.mbt:355-371` adds `comments`) | `Show` must fold comment mutations into the original `task.commented`: edit → message+`edited_at` on the same row, removal → row hidden, and mutation events never listed. Port lists `task.comment_edited`/`task.comment_removed` rows verbatim and never applies the edit to the original comment, so every edited comment shows its pre-edit text. Verified. | S19 |
| T25 | M ✔ | tasks.go:1150-1161 (Review) | tasks.mbt:832-834 | A non-blank **approval** message must be recorded as a `task.commented`; port drops it entirely. Verified (main 3 events, port 2). | S12 |
| T26 | L ✔ | tasks.go:1144-1147 (Review) | tasks.mbt:349-352 | Non-review refusal: main `task X is not in review`; port `review_approved is not permitted while the task is backlog`. | S19 |
| T27 | M | tasks.go:1188-1239 (ListTasks) | tasks.mbt:999-1006 | Listing order: main `ORDER BY seq` (creation order); port sorts by priority rank then id, so any mixed-priority list is reordered. Verified (`[1..7]` vs `[8,5,1,2,3,4,6,7]`). | S10 |
| T28 | L | tasks.go:1178-1186 (ListTasks) | tasks.mbt:960-963 | Invalid filter text: main `unsupported task status "bogus"` / `unsupported task priority "bogus"` (quoted value); port drops the quotes. | S19 |
| T29 | L | tasks.go:242,261-263 (DeleteTask) | tasks.mbt:198-202 | Incoming-dependency refusal: main lists the dependent IDs (`still has incoming dependencies from tasks [GILIR-12]`); port only says `blocks other tasks`. Verified. | S19 |
| T30 | L | tasks.go:233-236 (DeleteTask) | tasks.mbt:203-207 | Reserved-attempt refusal: main names the attempt id; port says `has an open dispatch attempt`. Verified. | S19 |
| T31 | L | tasks.go:157-183 (CreateTask) | tasks.mbt:142-167 | `task.created` payload: main `{repo_id,title,status,priority}`; port serialises the whole task under `{task:{...}}`. Verified. | S15 |
| T32 | L | tasks.go:435-462 (UpdateTask) | tasks.mbt:436-442 | `task.updated` payload: main `{old:{field:...},new:{field:...}}` deltas; port the whole task. Verified. | S15 |
| T33 | L | tasks.go:294-300 (DeleteTask) | events.mbt:121-122 | `task.deleted` payload: main `{}` (identity lives in the envelope columns); port `{task_id}`. Verified in both DBs. | NEW |
| T34 | L | tasks.go:960-964 (EditComment) | tasks.mbt:694-744 | `edit-comment` response: main the `task.comment_edited` activity; port the updated `Comment` row. Same class as T20. | R12 |
| T35 | L | tasks.go:969-971 (RemoveComment) | tasks.mbt:747-781 | `remove-comment` response: main the `task.comment_removed` activity (`{comment_id:"N"}` as a *string*); port `{"ok":true}`. | R12 |
| T36 | L ✔ | tasks.go:103-105 (CreateTask) | tasks.mbt:126-132 | Unknown `project_id` in `task.create`: main `not found: project 99`; port `invalid: repository is not linked to project 99` (wrong code). Verified over raw RPC. | NEW |
| T37 | L ✔ | tasks.go:137-146 (CreateTask) | tasks.mbt:133-140 | A repo linked to **zero** projects must be `conflict: repository N is not linked to any project`; port collapses it into `invalid: repository is linked to several projects; project_id is required`. (Currently unreachable: repo unlink refuses the last link.) | NEW |
| T38 | L | tasks.go:88-92 (creatableStatus) | tasks.mbt:110-118 | Un-creatable status: main echoes the requested value (`a task cannot be created as "in-progress.running"; use backlog, todo, in-review or done`); port generic `tasks may only be created in backlog, todo, in-review or done`. Verified. | S19 |
| T39 | L ✔ | tasks.go:133-136,140-155 (CreateTask) | tasks.mbt:125-141 | Project validation order: main validates `project_id` existence (`requireProjectName`) *before* repo lookup; port checks repo linkage only. Observable as T36. | NEW |
| T40 | M | tasks.go:1264-1280 (Show) | tasks.mbt:1022, `command.mbt:404-441` | Open-attempt projection: main emits `finished_at: null` and omits `prompt_claimed` when false (`omitempty`); port emits `prompt_claimed:false` and omits `finished_at`. Verified side by side. | NEW |
| T41 | L | models.go:207 (Task.StatusDetail) | events.mbt:267 | `status_detail` is `omitempty` in main (absent for backlog/todo/in-review/done) but always emitted (often `""`) by the port in every task JSON. | NEW |
| T42 | L | models.go:249 (TaskDetail) | command.mbt:355-371 | Port adds a `comments` array to `task.show`; main has no such field (comments are derived from activity). Extra response field. | NEW |
| T43 | L | tasks.go:76,253; 1365 (Show) | `command.mbt:64-100` | Port returns `{"ok":true}` for delete/depend and a `Comment` for comment; main returns `{"ok":true}` for delete/depend — parity there — but the port's success envelope adds `id` (RPC-level, covered by C12/R12). |
| T44 | M | tasks.go:747-795 (AbandonAttemptBeforePrompt) | `attempts.mbt` (no equivalent), `watcher.mbt:441-455` | The fail-closed "did the task leave the run before the prompt was sent" transaction (re-reads task status + `PromptClaimed` in the same tx, abandons with `task moved to X before the prompt was sent` / `task was blocked before the prompt was sent`, else leaves the attempt for the watcher) has no store-side equivalent. Code-read; overlaps W7 but the store method itself is missing. | W7/NEW |

## internal/store/statemachine.go (398 lines, 7 funcs + 4 types/const maps)

| # | sev | main:line (fn) | port | what differs |
|---|---|---|---|---|
| M1 | M ✔ | statemachine.go:206-211 (newTaskMachine) | status.mbt:657-658 | `in-progress.starting` + TREE_ACTIVE: main configures no permit (would be `ErrConflict`); port transitions to `in-progress.running`. Port-only divergence, deliberately commented. Code-read only — the CLI exposes no trigger command, so this is not executable through either binary. | NEW |
| M2 | L ✔ | statemachine.go:206-211 | status.mbt:659 | `in-progress.starting` + TREE_QUIET / SETTLE_ELAPSED / PENDING_INPUT / WAIT_TIMEOUT are `Ignored` in the port; main refuses all four. Code-read only (no trigger surface in the CLI). | NEW |
| M3 | L | statemachine.go:184-303 | status.mbt:574-586 | SESSION_RESUMED is guarded on `HasOpenAttempt` in the port (`NotPermitted` without one) and unguarded in main (the caller owns it). Port-only stricter behavior. | NEW |
| M4 | L ✔ | statemachine.go:174-179 (autoUnblock) | status.mbt:380-426 (`Trigger::detail`) | Main's only source of `ReasonAutoUnblocked` is an entry action keyed on the *source* state; the port has no `auto_unblocked` reason at all (`Trigger::reason` always `tree_active`). | S19 |
| M5 | L ✔ | statemachine.go:160-173 (detail) | status.mbt:496-549 | Default detail for `blocked.manual` is `""` in main (`defaultDetails` has no entry) and `"Blocked"` in the port. Only reachable through the internal trigger with a blank message. | NEW |
| M6 | L | statemachine.go:363-392 (applyTransition) | tasks.mbt:333-345 | `task.status_changed` data: main omits `detail` when empty and adds extra keys (e.g. WAIT_TIMEOUT's session/URL comment data); port always writes `detail:""` and adds a redundant `task_id` inside `data`. Verified on every transition in the matrix. | NEW |
| M7 | L | statemachine.go:343-348 (TaskStateMachineGraph) | absent | `TaskStateMachineGraph()`/DOT rendering has no port equivalent (test/documentation seam only). | NEW |
| M8 | L | statemachine.go:325 (fireTransition) | tasks.mbt:349-352 | "not permitted" error text: main `<TRIGGER> is not permitted while the task is <state>`; port same shape but with the *reason* word rather than the trigger constant (`review_approved`, `changes_requested`, `blocked`, `unblocked`). Mostly hidden behind the CLI's T16 generic message. | S19 |

State × trigger matrix result: all 15 leaves × 15 triggers agree on
permitted/refused/ignored and on destination state, with the M1/M2 exceptions.
Clock rules (superstate keep vs restart) and detail defaults for
waiting/blocked.timeout/failed match. `StatusFilter` group-vs-leaf matching also
matches (`--status todo` vs `--status todo.queued`, `blocked` including
timeouts) — verified.

## internal/store/models.go (393 lines, 12 methods/functions)

| # | sev | main:line (fn) | port | what differs |
|---|---|---|---|---|
| — | — | models.go:68-176 (all `Status`/`Priority` helpers) | model.mbt:110-273, status.mbt:104-297 | No gap: identical leaf set, superstate table, `Parent`/`In`/`ExpandFilter`/`SchedulerOwned`/`HoldsSlot`/`IsDispatchable`/`ClearsDependency`/`Priority.Valid`/`AttemptOutcome.Valid` semantics, verified by a 15×15 matrix run and by reading. Divergences attributable to models.go are the two field-level ones already listed as T41 (`status_detail` omitempty) and T42 (extra `comments`), located in the port's JSON encoders rather than in its status model. |

Port-only additions in this area (not gaps in main's model, but extra surface):
`StatusFilter` (model.mbt:125-178) with group-vs-leaf filter semantics, and
`TaskStatus::explains_detail` (status.mbt:244-249). Both are additions; matching
behavior was verified as equivalent where main has an analogue.

No gap found in the hierarchy helpers themselves; the divergences live in the
callers (T1–T3, T11, M1–M2).

## Port-only behaviors (break 1:1 parity)

1. **`task.show` returns a parallel `comments` array** (`command.mbt:355-371`, `tasks.mbt:1024`) — main derives comments from activity only.
2. **`task.comment` / `comment-edit` return a `Comment` row, not an activity record** (T20, T34), and `comment-remove` returns `{"ok":true}` (T35).
3. **`in-progress.starting` + TREE_ACTIVE escalates to `running`; four other triggers are `Ignored`** where main refuses (M1, M2).
4. **SESSION_RESUMED requires an open attempt** (M3).
5. **`TaskStatus::explains_detail`, `StatusFilter`, `TaskDetail.comments`, `Comment` model, and a writable `comments` table with `review_feedback`/`backfill_comments`** — a second comment store main does not have (`tasks.mbt:553-814,1093-1275`).
6. **A repo linked to zero projects reports "linked to several projects"** (T37) — a message main never produces.
7. **`update` accepts empty-string `status`/`priority` as no-ops** (T4).
8. **`undepend` skips the self-edge check** (T17).
9. **Empty-string `project_id` treated as absent** in `task.create` (R7, confirmed here: main rejects `null` with `project_id must be a positive ID`, port creates the task).

## Totals

- Gap rows: **52**
  - tasks.go: 44 rows — **H 4** (T8, T9, T10, T13), **M 13** (T1, T2, T3, T4, T7, T11, T18, T20, T24, T25, T27, T44), **L 27**
  - statemachine.go: 8 rows — **M 1** (M1), **L 7** (M2–M8)
  - models.go: 0 rows of its own. The two models.go-attributable gaps tighten into T41 (`status_detail` omitempty) and T42 (extra `comments`), both counted under tasks.go. Level totals: **H 4 / M 14 / L 34**.
- Existing IDs referenced instead of re-described: S3, S5, S6, S7, S10, S11, S12, S15, S16, S17, S19, U16, R7, R12, W7.
- NEW (not in `docs/parity-audit.md`): T4, T5, T6, T19, T20, T33, T36, T37, T39, T40, T41, T42, M1, M2, M3, M5, M6, M7, plus port-only 1–9 below.

## Per-file proof

| main file | lines | functions/definitions read | gap rows written |
|---|---|---|---|
| internal/store/tasks.go | 1365 | 28: `scanTask`, `nullableText`, `taskByID`, `creatableStatus`, `CreateTask`, `DeleteTask`, `UpdateTask`, `updateTrigger`, `explainRefusedUpdate`, `waitingForInputHint`, `settleAttemptAfterMove`, `Block`, `Unblock`, `hasOpenAttempt`, `AbandonAttemptBeforePrompt`, `SetDependency`, `dependencyCreatesCycle`, `Comment`, `EditComment`, `RemoveComment`, `mutateComment`, `commentProjectID`, `commentRemoved`, `commentEventID`, `projectTaskActivity`, `Review`, `ListTasks`, `Show` | 44 |
| internal/store/statemachine.go | 398 | 11 defs + 3 const maps/var: `Trigger` const block, `Reason*` consts, `triggerReasons`, `Detail*` consts, `defaultDetails`, `stateTarget`, `fireArgs`, `argsOf`, `newTaskMachine`, `fireTransition`, `canFire`, `TaskStateMachineGraph`, `applyTransition` | 8 |
| internal/store/models.go | 393 | 12: `Status.IsLeaf`, `IsSuperstate`, `ValidFilter`, `Parent`, `In`, `ExpandFilter`, `SchedulerOwned`, `HoldsSlot`, `IsDispatchable`, `ClearsDependency`, `Priority.Valid`, `AttemptOutcome.Valid` (+ `LeafStatuses`, `superstateOf`, struct/const declarations) | 0 own (T41, T42 filed under tasks.go) |

Total gap rows: 52. Raw evidence: `audit/store_tasks/table.out` (429 matrix
comparisons), `attempts.out` (14 attempt-side-effect fixtures), `cmp2.sh`,
`run.sh`, `restart.sh`. All binaries ran with `HOME`/`XDG_DATA_HOME` under
`audit/store_tasks/{home,xdg}` and an explicit `--db`/`GILIR_URL`; the user's
real `~/.local/share/gilir` was never touched (verified absent). Ports
46300/46301 and both servers started for this audit are stopped.
