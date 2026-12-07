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

GitHub Releases provides binaries for Linux (x86-64 and ARM64) and macOS
(Apple Silicon; there is no macOS x64 build).

```sh
curl -fsSL https://raw.githubusercontent.com/armedi/gilir/main/install.sh | sh
```

The installer takes the same options as main's:

```sh
# pin a release, and choose where the binary goes
curl -fsSL .../install.sh | sh -s -- --version 0.6.0 --dir "$HOME/bin"

sh install.sh --help
```

| Option | Environment | Meaning |
|---|---|---|
| `--version <v>` | `GILIR_VERSION` | Install a specific release (default: latest) |
| `--dir <path>` | `GILIR_INSTALL`, `GILIR_INSTALL_DIR` | Install `<path>/gilir` (default: `$XDG_BIN_HOME` or `~/.local/bin`) |
| `-h`, `--help` | | Show the usage block |

The installer resolves `latest` from the release's `VERSION` artifact, verifies
the download against `SHA256SUMS`, tests that the binary runs, and only then
replaces `<dir>/gilir` atomically. A broken download never replaces a working
install. `GILIR_RELEASE_BASE` points at a mirror; a plain-HTTP mirror also needs
`GILIR_RELEASE_ALLOW_HTTP=1`, which never applies to the GitHub origin.

Or build from source:

```sh
./scripts/build_assets.sh
moon check
moon test
moon -C shared prove
moon build server/cmd/main --target native --release
```

The native binary embeds the compiled dashboard, so a single `gilir` executable
serves both the API and the web UI. Build the dashboard with
`./scripts/build_assets.sh` before the first native check, test, or build.

### Upgrading from the Go version

Stop the old service, then move or remove its SQLite database before starting
the MoonBit version. The default path is
`${XDG_DATA_HOME:-$HOME/.local/share}/gilir/gilir.sqlite`. If you set `GILIR_DB`
or passed `--db`, use that path instead. Move any remaining `-wal` and `-shm`
files with the database if you keep a backup. Gilir refuses the Go schema and
creates a fresh database at the configured path after you move or remove it.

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
`gilir service start` and `gilir service restart` take the same `--host`,
`--port`, and `--db` flags as `gilir serve`. Restart keeps the running
service's settings unless overridden by flags. For a new managed instance,
`GILIR_SERVICE_PORT` and `GILIR_SERVICE_DB` set defaults. `GILIR_DB` sets the
database path for either mode unless `--db` or `GILIR_SERVICE_DB` takes precedence.

The dashboard is at `http://127.0.0.1:44547/`. The CLI defaults to the same URL;
set `GILIR_URL` to override it.

### Remote access

Gilir binds to loopback by default. On a trusted network, bind to the server's
LAN IP with `gilir serve --host <server-ip>` or `gilir service start --host
<server-ip>`, then open `http://<server-ip>:44547/` or set `GILIR_URL` to that
URL for CLI commands. Gilir has no authentication, so restrict network access
to trusted clients.

Gilir accepts any `Host` (LAN names, wildcard binds, and reverse proxies all
work) and defends against cross-site requests with the `Origin` header: a
request that carries an `Origin` must have it match the request's own scheme
and host. For tailnet access over HTTPS, keep Gilir on loopback and use
Tailscale Serve, which sends a matching loopback-forwarded `Origin`.

```sh
gilir service restart --host 127.0.0.1
tailscale serve --bg --https=44547 http://127.0.0.1:44547
```

Open the Tailscale HTTPS URL, or use it as `GILIR_URL`.

The dashboard is embedded in the binary. Set `GILIR_WEB_DIR` to serve an
external bundle from disk instead (the directory must contain `index.html`).
Without an embedded bundle and without a usable `GILIR_WEB_DIR` or `web/dist`
directory, Gilir runs API-only: `/`, page routes, and assets answer
`404 web interface not available` (or `not found`) while the RPC API and the
SSE feed keep working.

## Workflow

```sh
gilir project create Core
gilir repo add /path/to/repo --project 1
gilir create "Ship the migration" --repo 1 --body "Details" --priority high
gilir update GILIR-1 --status todo
gilir show GILIR-1
gilir block GILIR-1 --message "needs product input"
gilir unblock GILIR-1
gilir approve GILIR-1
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
gilir self-update --check        # report what is available, no writes
gilir self-update                # update to the latest release
gilir self-update 0.5.0          # pin a release, or roll back to one
gilir self-update --json         # the result as JSON
```

`self-update` replaces a binary that was installed from a release: it checks
that the running binary names a release (a local `moon build` reports `dev` and
is refused), downloads the platform asset from GitHub Releases, verifies it
against `SHA256SUMS`, smoke-tests `--version`, and atomically replaces the
binary. A per-install lock serializes concurrent runs, and the version on disk
is re-read under that lock so a second run cannot downgrade a newer install. It
never downgrades implicitly; an explicit version may.

A symlinked install replaces the file the link points at, leaving the link in
place. If the managed service is running, the result says to run
`gilir service restart`.

The default origin is HTTPS-only, redirects included. `GILIR_RELEASE_BASE`
points at a different release base; a plain-HTTP mirror needs
`GILIR_RELEASE_ALLOW_HTTP=1`.

## Development

```sh
./scripts/build_assets.sh  # dashboard bundle, needed once before native builds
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
