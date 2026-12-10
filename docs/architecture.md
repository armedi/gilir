# Architecture

Gilir is three MoonBit modules that share no target-specific code.

```mermaid
flowchart TB
  subgraph clients["Clients"]
    cli["gilir CLI<br/>typed JSON RPC over GILIR_URL"]
    dashboard["Dashboard<br/>Rabbita · same-origin RPC + SSE"]
  end

  subgraph server["gilir serve / gilir service start"]
    http["HTTP server<br/>POST /api/v1/rpc<br/>GET /api/v1/events"]
    app["Command service<br/>projects, repos, tasks,<br/>comments, dependencies, approve/request-changes"]
    store["SQLite store<br/>WAL · STRICT · append-only events"]
    watcher["Watcher<br/>passive OpenCode observation"]
    hooks["Hooks<br/>command / webhook with cursors"]
  end

  opencode[("OpenCode V2<br/>managed or external")]

  cli --> http
  dashboard --> http
  http --> app
  app --> store
  watcher --> store
  watcher --> opencode
  hooks --> store
```

## Modules

- `shared/domain` — the task state machine, dependency DAG, pure watcher tick
  planner, hook cursor, domain events, semver and origin validation. No I/O.
- `shared/protocol` — typed `Command` / `CommandResult` / `AppError` and their
  JSON codecs, used by the CLI, the server and the web client.
- `server/` — native only: SQLite store, HTTP RPC + SSE, OpenCode V2 client,
  passive watcher, hooks, POSIX helpers, self-update, CLI and the embedded
  dashboard.
- `client/` — JS only: a Rabbita Elm/TEA dashboard that speaks the shared
  protocol.

## Request flow

1. A client posts `{id, command, actor, args}` to `/api/v1/rpc`.
2. `shared/protocol` decodes the args into a typed `Command`.
3. The command service executes it against the store inside one transaction.
4. Every mutation appends a typed `DomainEvent` to `events`, which is also the
   SSE feed (`GET /api/v1/events`, replayed from `Last-Event-ID`).

## Dispatch flow

1. The watcher collects a `StoreSnapshot` and an `OpenCodeObservation`.
2. `reconcile` decides, purely: which attempts to advance, and whether one task
   may be reserved. It fails closed on an unavailable observation or a paused
   queue, and never exceeds `max_concurrency`. Slots are counted only from this
   database's open attempts (`attempt_holds_slot`, shared with
   `Store::open_slot_count`); OpenCode sessions Gilir did not dispatch never
   count.
3. Before observing attempts, the shell re-attaches tasks whose linked sessions
   a person continued: `Store::resume_sessions` opens a fresh claimed attempt
   and re-points the existing session row in one transaction, then
   `@domain.SessionResumed` moves the task to `in-progress.running`. This runs
   while paused too, and may exceed `max_concurrency`, which only holds back new
   reservations.
4. The shell applies the decisions. Every scheduler trigger goes through
   `Store::transition_attempt`, which re-reads the attempt and task inside its
   transaction, accepts only the scheduler's triggers, and stamps the tick's
   observation time. A reservation is chosen by the store itself, inside the
   write transaction, in the same order the planner used: priority, then the
   changes-requested/unblocked bonus, then fewer blockers currently in review,
   then task order.
5. For a reservation the shell creates the worktree, the session and the first
   prompt, then fires `PromptAccepted`. The worktree directory name is a task
   title slug reserved per task and OpenCode project, so a retry reuses it
   instead of creating a second directory. The same tick reports the slot count
   and its health to `service.status`.

## Invariants

- A manual block is human-owned; scheduler triggers never move it.
- Passive observation never moves a task to in-review or done.
- Dependencies clear only when a blocker reaches in-review or done.
- Only Gilir's own open attempts take concurrency slots. Re-attaching a session
  a person resumed opens an attempt first, so it counts; an OpenCode session with
  no Gilir task never does.
- A task that left the run keeps its attempt open while its session tree runs,
  so a wrap-up turn cannot re-attach and bounce the task.
- `service.status` reports `occupied: null` while the watcher cannot read
  OpenCode, never a stale count.
- Hook cursors are monotonic over one ordered event feed.
