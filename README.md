# Gilir

Gilir tracks projects, repositories, and tasks for coding agents. It runs a
small local service backed by SQLite, exposes a typed JSON RPC API, watches
OpenCode sessions passively, and ships a browser dashboard.

The implementation is MoonBit end-to-end (see [docs/architecture.md](docs/architecture.md)):

```
shared/   target-agnostic domain and protocol (ADTs, JSON codecs, proofs)
server/   native service: SQLite, HTTP/SSE, watcher, hooks, CLI, self-update
client/   JS dashboard built with Rabbita (Elm/TEA)
```

## Install

macOS and Linux binaries are published on GitHub Releases.

```sh
curl -fsSL https://raw.githubusercontent.com/armedi/gilir/main/install.sh | sh
```

Or build from source:

```sh
moon check
moon test
moon -C shared prove
moon build server/cmd/main --target native --release
moon build client/app --target js --release
```

The native binary embeds the compiled dashboard, so a single `gilir` executable
serves both the API and the web UI.

## Run

Foreground development server:

```sh
gilir serve --db "$PWD/dev.sqlite"
```

`serve` stays attached to the terminal, logs to stderr, and exits 0 on
`SIGINT`/`SIGTERM`. It acquires `<db>.lock` and never touches the managed
service files in the user data directory.

Managed singleton service:

```sh
gilir service start
gilir service status
gilir service pause
gilir service resume
gilir service concurrency 2
gilir service stop
```

The managed lifecycle reads `<dataDir>/gilir/service.json`, `service.log`, and
`service.lock`, where `<dataDir>` is `$XDG_DATA_HOME` or `~/.local/share`.
Set `GILIR_SERVICE_PORT` / `GILIR_SERVICE_DB` to isolate a development service.

The dashboard is at `http://127.0.0.1:44547/`. The CLI defaults to the same URL;
set `GILIR_URL` to override it.

## Workflow

```sh
gilir project create Core
gilir repo add /path/to/repo --project 1
gilir create "Ship the migration" --repo 1 --body "Details" --priority high
gilir update GILIR-1 --status todo
gilir show GILIR-1
gilir block GILIR-1 --message "needs product input"
gilir unblock GILIR-1
gilir review GILIR-1 --approve
```

`--actor` sets the audit identity, `--json` emits machine-readable output, and
`gilir skill` prints the agent manual. Task IDs are `GILIR-<n>`.

## Task lifecycle

Tasks live in a nested state machine. Only leaves are persisted:

```
backlog
todo.queued | todo.changes_requested | todo.unblocked
in-progress.starting | in-progress.running | in-progress.settling
waiting.input | waiting.idle
blocked.manual | blocked.timeout_input | blocked.timeout_idle
failed
in-review
done
```

A manual block is a human decision: passive OpenCode observation never lifts
it. Dependencies clear when the blocker reaches `in-review` or `done`.

Queue dispatch is fail-closed: it never dispatches when OpenCode is unavailable
or the queue is paused, and never exceeds `max_concurrency`. That limit is
compared with the slots held by Gilir's own open attempts in this database:

- `in-progress.running`, `in-progress.settling` and `waiting` always hold one.
- `in-progress.starting` holds one once its first prompt may be in flight, or
  as soon as its own session tree is already running, even when the prompt
  acknowledgement was lost before the link was persisted.
- `blocked.manual` holds one only while its session tree or worktree shells are
  still active.
- `blocked.timeout_input` and `blocked.timeout_idle` never hold one, even while
  OpenCode still lists the paused session.

OpenCode sessions outside this database's open attempts — an interactive chat
you started, for example — never take a slot, so they can never stall the
queue. Continuing any linked session of a task is different: the watcher
re-attaches it as a fresh open attempt and moves the task back to
`in-progress.running`, so it counts toward the limit like any other run and may
push `occupied` past `max_concurrency` without being dropped. A task that left
the run keeps its attempt open while its session tree is still working, so a
wrap-up turn never bounces it back; a manual block is never lifted this way.
`gilir service status` reports `occupied`, the number of slots in use, or
`null` while the watcher cannot read OpenCode, together with a `watcher_error`.

## OpenCode

Gilir discovers the managed OpenCode service with `opencode service status` and
`opencode service get password`, or uses `GILIR_OPENCODE_URL` and
`OPENCODE_PASSWORD`. Gilir never starts OpenCode itself.

## Hooks

Set `GILIR_HOOKS` to a JSON array of hooks:

```json
[
  { "name": "notify", "url": "https://example.test/gilir" },
  { "name": "local", "command": ["/usr/local/bin/gilir-hook"], "events": ["task.created"] }
]
```

Hooks receive the activity payload as JSON and keep a durable cursor so events
are delivered at least once and in order. Command hooks receive `GILIR_URL`.

## Updates

```sh
gilir self-update --check
gilir self-update
```

`self-update` downloads the platform asset from GitHub Releases, verifies it
against `SHA256SUMS`, smoke-tests `--version`, and atomically replaces the
binary.

## Development

```sh
moon check                 # all modules
moon test                  # shared wasm, client js, server native
moon -C shared prove       # formal obligations
moon fmt
```

End-to-end scripts (also run by CI):

```sh
scripts/e2e.sh            # serve + CLI CRUD + RPC + Origin + SSE
scripts/e2e-service.sh    # managed singleton, bind conflicts, SIGTERM
scripts/e2e-selfupdate.sh # redirects, checksum, HTTPS, replacement
scripts/e2e-opencode.sh   # V2 bootstrap, review feedback, non-ASCII titles
scripts/e2e-recovery.sh   # resume a bootstrap interrupted by a restart
scripts/e2e-resume.sh     # re-attach a session a person continued by hand
```

`moon.work` lists the three workspace members. `shared/domain` holds the pure
state machine, DAG, watcher planner and hook cursor; `shared/protocol` holds
the command/result surface. `server/` uses SQLite WAL with `STRICT` tables and
event replay for SSE (`GET /api/v1/events`, `Last-Event-ID`).
