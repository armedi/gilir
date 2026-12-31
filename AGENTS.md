# Agent notes

Gilir is a MoonBit workspace. The three members are:

- `shared/` — target-agnostic `domain` (task state machine, dependency DAG,
  readiness, hooks cursor) and `protocol` (typed commands, results and
  JSON codecs). No I/O, no platform dependencies.
- `server/` — native service: SQLite store, HTTP RPC + SSE, hooks, POSIX
  helpers, updater and CLI. The `cmd/main`
  package builds the `gilir` executable and embeds the compiled dashboard.
- `client/` — JS Rabbita dashboard. Pure TEA `update`; effects call
  `shared/protocol` over `POST /api/v1/rpc`.

Outside the workspace, `agents/opencode/` is the OpenCode plugin (TypeScript,
Bun): `bun install`, `bun run typecheck` and `bun test` from that directory.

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
- Gilir is harness-agnostic: it never starts, watches or prompts an agent. Code
  that knows a harness belongs in `agents/<harness>/`; `skills/` works in any
  harness. Session and worktree records stay passive.
- `--help` is the only manual and covers how Gilir behaves: a command's rules go
  in its `Spec.notes`, the rest in `server/cli/guide.mbt`. How to write a good
  task belongs in `agents/opencode/skills/write.md`.
- Statuses are flat: `backlog`, `todo`, `in-progress`, `blocked`, `in-review`,
  `done`. Only `done` clears a dependency. Status rules live in
  `shared/domain.step` and `update_trigger`; the store and the dashboard ask
  them instead of repeating them.
- `task.claim` is the only way to start work atomically; keep its readiness check
  and its write in one transaction.
- Schema changes are additive and migrate in place in one transaction:
  version 2 upgrades to 3, and any other version is refused without writing.
  Changing or removing an existing table is not additive; a new version needs
  its own explicit step. A migrated database has the same schema as a fresh one.
- Repository settings (env files, setup command and minimum CPU/memory/disk)
  belong to the repository. Env file contents are returned only by
  `repo.settings`; lists, task output, events, activity and hook payloads never
  include them. Gilir stores settings but never applies them.
- Use `moon ide doc` to verify stdlib and package APIs instead of guessing.
- Add focused tests for behavior changes. Domain tests are white-box; store
  tests run native against a fresh SQLite file.
