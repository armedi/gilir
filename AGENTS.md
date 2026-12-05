# Agent notes

Gilir is a MoonBit workspace. The three members are:

- `shared/` — target-agnostic `domain` (task state machine, dependency DAG,
  watcher planner, hooks cursor) and `protocol` (typed commands, results and
  JSON codecs). No I/O, no platform dependencies.
- `server/` — native service: SQLite store, HTTP RPC + SSE, OpenCode client,
  passive watcher, hooks, POSIX helpers, updater and CLI. The `cmd/main`
  package builds the `gilir` executable and embeds the compiled dashboard.
- `client/` — JS Rabbita dashboard. Pure TEA `update`; effects call
  `shared/protocol` over `POST /api/v1/rpc`.

## Commands

```sh
./scripts/build_assets.sh
moon check
moon test
moon -C shared prove
moon build server/cmd/main --target native
```

`server/embedded` embeds the release JS bundle as a build input, so run
`./scripts/build_assets.sh` once before any native command in a fresh checkout.
Later rebuilds pick up a rebuilt bundle automatically.

`moon prove` must be run from a workspace member, not the workspace root.
Install `z3` (or `cvc5` / `alt-ergo`) before proving.

## Development service

Run a foreground server against a disposable database:

```sh
gilir serve --db "$PWD/dev.sqlite"
```

`serve` stays attached, logs to stderr, and exits 0 on `SIGINT`/`SIGTERM`.
It acquires `<db>.lock`. The managed `gilir service` lifecycle is a singleton
under `$XDG_DATA_HOME/gilir`; isolate it with a temporary `XDG_DATA_HOME` and
`GILIR_SERVICE_PORT` / `GILIR_SERVICE_DB`:

```sh
export XDG_DATA_HOME="$PWD/.dev-data"
export GILIR_SERVICE_PORT=44548
export GILIR_SERVICE_DB="$PWD/dev.sqlite"
gilir service start
gilir service status
gilir service stop
```

## Conventions

- Keep `shared/domain` pure. Timestamps are epoch milliseconds; `format_time`
  converts at the display boundary, never in the domain.
- Server-internal task IDs are integers; `GILIR-<n>` is formatted only at the
  CLI/UI boundary.
- Manual blocks are human-owned: scheduler triggers must never change
  `Blocked(Manual)`. Passive observation must never reach `in-review`/`done`.
- Queue dispatch is fail-closed: no reservation on unavailable OpenCode or a
  paused queue, and never more than `max_concurrency`. Slots are counted only
  from this database's open attempts (`shared/domain.attempt_holds_slot`, shared
  with `Store::open_slot_count`); sessions Gilir did not dispatch never count.
  A session a person resumes is re-attached as a fresh open attempt, so it
  counts and may exceed the limit; dispatch then holds back until capacity
  frees. A task that left the run keeps its attempt open while its session tree
  still runs, so a wrap-up turn cannot bounce it back.
- Use `moon ide doc` to verify stdlib and package APIs instead of guessing.
- Add focused tests for behavior changes. Domain tests are white-box; store
  tests run native against a fresh SQLite file.
