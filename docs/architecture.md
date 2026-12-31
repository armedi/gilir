# Architecture

Gilir is three MoonBit modules that share no target-specific code. It stores and
coordinates work; it never runs any. There is no scheduler, no background poll
and no knowledge of a particular agent harness.

```mermaid
flowchart TB
  subgraph clients["Clients"]
    cli["gilir CLI<br/>typed JSON RPC over GILIR_URL"]
    dashboard["Dashboard<br/>Rabbita · same-origin RPC + SSE"]
  end

  worker["Person, agent or orchestrator<br/>claims, works, moves to review"]

  subgraph server["gilir serve / gilir service start"]
    http["HTTP server<br/>POST /api/v1/rpc<br/>GET /api/v1/events"]
    app["Command service<br/>projects, repos, tasks, comments,<br/>dependencies, claims, sessions, reviews"]
    store["SQLite store<br/>WAL · STRICT · append-only events"]
    hooks["Hooks<br/>command / webhook with cursors"]
  end

  worker --> cli
  cli --> http
  dashboard --> http
  http --> app
  app --> store
  hooks --> store
```

## Modules

- `shared/domain` — the task state machine, dependency DAG and readiness, list
  selection and ordering, hook cursor, domain events, semver and origin
  validation. No I/O. `shared/domain/proof` proves the invariants of the state
  machine and the dependency graph.
- `shared/protocol` — typed `Command` / `CommandResult` / `AppError` and their
  JSON codecs, used by the CLI, the server and the web client.
- `server/` — native only: SQLite store, HTTP RPC + SSE, hooks, POSIX helpers,
  self-update, CLI and the embedded dashboard.
- `client/` — JS only: a Rabbita Elm/TEA dashboard that speaks the shared
  protocol.

## Request flow

1. A client posts `{id, command, actor, args}` to `/api/v1/rpc`.
2. `shared/protocol` decodes the args into a typed `Command`.
3. The command service executes it against the store inside one transaction.
4. Every mutation appends a typed `DomainEvent` to `events`, which is also the
   SSE feed (`GET /api/v1/events`, replayed from `Last-Event-ID`) and the hook
   feed.

The SSE stream carries domain events only, plus keepalive comments. The
dashboard reloads its snapshot whenever the stream opens, so a missed event or a
restarted server never leaves it stale.

## Task lifecycle

```mermaid
stateDiagram-v2
  direction LR
  backlog --> todo
  todo --> in_progress: claim
  in_progress --> in_review
  in_review --> done: approve
  in_review --> todo: request-changes
  todo --> blocked: block
  in_progress --> blocked: block
  in_review --> blocked: block
  blocked --> todo: unblock
```

These are the workflow steps. `task.update` may also set a status directly;
where the pair of statuses is a workflow step, `update_trigger` applies that
step, so its rules hold whichever command asked.

`task.claim` runs in one write transaction: it re-reads the task and its direct
blockers, asks the state machine, and records the optional session and worktree
with the status change. A task that is not `todo`, or has a blocker that is not
`done`, answers `409 Conflict`. `task.list` with `ready` uses the same readiness
rule and orders by priority, then age.

`task.session.add` appends a passive record: an ID, an optional URL and an
optional worktree. Nothing reads it back to decide anything.

## Storage

`PRAGMA user_version` holds the schema version, currently 3. Additive changes
migrate in place in one transaction: a genuine version 2 database gets the new
`repo_settings` and `repo_env_files` tables and is stamped version 3, leaving
all existing tables and records untouched. A migrated database has the same
schema as a fresh one, and a failed upgrade rolls back to a working version 2.
Any other version, a forged stamp or a non-empty file without a version is
refused before writing.

## Repository settings

Settings belong to a repository, not a project, so every project linked to it
reads the same setup command, minimum CPU/memory/disk and whole env files. Env
file paths are relative to the repository root and may not leave it. Gilir
stores these values and never runs the setup command or writes the files.

Only `repo.settings` returns env file contents. `repo.settings.update` returns
an acknowledgement, and the `repo.settings_changed` event names only changed
fields and env paths. Lists, task output, activity, SSE events and hook
payloads never contain the contents.

## Invariants

- Only `done` clears a dependency, and the dependency graph stays acyclic.
- Of several concurrent claims on a task exactly one succeeds.
- `status_detail` is non-empty exactly while a task is `blocked`.
- Requested changes always carry the feedback, whichever command asked.
- Session and worktree records never change a status.
- Hook cursors are monotonic over one ordered event feed.
