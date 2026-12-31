<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="assets/logo-light.svg" />
    <img alt="Gilir" src="assets/logo-light.svg" height="44" />
  </picture>
</h1>

Gilir is a task queue and review board for coding agents. Tasks, their
dependencies, comments and session records live in a SQLite database owned by a
single background service. The service answers a typed command API, serves a web
dashboard (loopback by default) and runs hooks; the `gilir` CLI is an HTTP
client for that service and never opens SQLite itself.

Gilir does not run agents. It has no scheduler and knows no harness: whoever
works a task claims it, records the session and worktree if they like, and moves
it to review. That can be a person, an agent in any harness, or an orchestrator
such as [`gilir:run`](#opencode-plugin).

It is written in MoonBit end to end:

```
shared/   target-agnostic domain and protocol (ADTs, JSON codecs, proofs)
server/   native service: SQLite, HTTP/SSE, hooks, CLI, self-update
client/   JS dashboard built with Rabbita (Elm/TEA)
agents/   integrations that know one harness, such as OpenCode
```

## Install

GitHub Releases provides binaries for Linux (x86-64 and ARM64) and macOS
(Apple Silicon; there is no macOS x64 build).

```sh
curl -fsSL https://raw.githubusercontent.com/armedi/gilir/main/install.sh | sh
```

The installer takes a few options:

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

Re-run the command to upgrade, then `gilir service restart` if the service is
running. To uninstall, delete `gilir` from that directory
(`~/.local/bin/gilir` by default).

Once installed, `gilir` can update itself in place:

```sh
gilir self-update              # latest release, upgrades only
gilir self-update --check      # report only; changes nothing
gilir self-update 0.5.0        # pin or roll back to one release
gilir self-update --json       # the result as JSON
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
`gilir service restart`. It is a human-only maintenance command: it replaces
the binary under a running service, so coding agents should not run it
unprompted.

The default origin is HTTPS-only, redirects included. `GILIR_RELEASE_BASE`
points at a different release base; a plain-HTTP mirror needs
`GILIR_RELEASE_ALLOW_HTTP=1`.

There is no npm launcher or Windows build.

### OpenCode plugin

```sh
opencode plugin add opencode-gilir
```

Upgrade it later with `opencode plugin update`, or install
`opencode-gilir@latest` to have OpenCode update it automatically.

The plugin gives OpenCode four skills and records each agent's `gilir` writes
under its session ID. Mention a skill in a prompt to use it:

- `gilir` loads by itself when a request mentions gilir or a `GILIR-<n>` task,
  and points the agent at `gilir --help`.
- `@gilir:write <what>` turns an idea or the conversation into well-formed tasks,
  and creates them once you approve.
- `@gilir:run [instructions | stop]` works through ready tasks: it claims them,
  starts a worker session for each in its own worktree, reviews the result,
  merges it locally and approves the task. By default it takes the current
  repository's tasks, two at a time, and stops when none are left.
- `@gilir:launch [--land | --pr] [--branch <name>] <idea>` turns an idea into
  tasks and starts working on them at once on a new integration branch
  `gilir/<short-name>` in its own worktree, leaving the current branch
  untouched. `--branch <name>` joins an existing integration branch; `--land`
  merges it into the branch the launch started from when all tasks are done;
  `--pr` pushes it and opens one pull request instead. Without either flag the
  branch is kept. A blocked task keeps it and reports what is needed. With the
  plugin's `remote` option set on a laptop, the branch and run session are
  created on that SSH server and the laptop can be closed right after launch;
  see [`agents/opencode`](agents/opencode/README.md) for the setup.

See [`agents/opencode`](agents/opencode/README.md) for details.

### Other harnesses

A small skill points agents in any harness at `gilir --help`, which comes from
the installed binary and so matches the version you run:

```sh
npx skills add armedi/gilir
```

An orchestrator for another harness can be built on [`claim`](#claiming-work).

## Build

Requirements: the MoonBit toolchain (with `z3`, `cvc5` or `alt-ergo` for
`moon prove`) and Node.js for the dashboard build.

```sh
./scripts/build_assets.sh
moon check
moon test
moon -C shared prove
moon build server/cmd/main --target native --release
```

`./scripts/build_assets.sh` compiles the Rabbita dashboard and embeds it in
`server/embedded`, so a single `gilir` executable serves both the API and the
web UI. Run it once before the first native check, test or build in a fresh
checkout; later rebuilds pick up a rebuilt bundle automatically.

`moon prove` must run from a workspace member, not the workspace root. Stamp a
release with `scripts/stamp_version.sh <version>`; `server/version` is the single
source both `gilir --version` and `self-update` read.

Put `gilir` on your `PATH`, and on the `PATH` of whatever launches your agents,
with `GILIR_URL` pointing at the service when it is not the default.

## Run

```sh
gilir serve                          # foreground; default http://127.0.0.1:44547
gilir serve --host 0.0.0.0           # foreground, accept remote connections

gilir service start                  # detached; default http://127.0.0.1:44547
gilir service start --host 0.0.0.0   # accept connections from other machines
gilir service status
gilir service stop
gilir service restart

# A custom listener port needs its matching client URL:
gilir service start --port 9000
GILIR_URL=http://127.0.0.1:9000 gilir list
```

`gilir serve` runs the HTTP API, dashboard, and hooks in the current
process. It logs to `stderr`, writes nothing to `stdout`, and exits 0 on
`SIGINT`/`SIGTERM`. It refuses `--json`, takes `--host`, `--port`, and `--db`,
and holds `<db>.lock` while it runs. It never touches the managed-service
files, so several `gilir serve` instances may run alongside the managed service
as long as each uses its own database and port.

`service start` launches a detached worker and returns once it is serving.
`service restart` keeps the running host, port, and database unless `--host`,
`--port`, or `--db` overrides them. The managed service is a singleton per
user: its state, log, and operation lock live in the Gilir data directory
(`<dataDir>/gilir/service.json`, `service.log`, `service.lock`, where `dataDir`
is an absolute `$XDG_DATA_HOME` or `~/.local/share`). `service.json` records the
canonical `db_path`; `service status` and `service start` report it. One managed
service runs per user: a second start is a no-op only when the requested
`--host`, `--port`, and resolved `--db` match the running one, and otherwise
asks you to run `gilir service stop` first.

Open <http://127.0.0.1:44547>. To reach the dashboard from another machine,
bind a wildcard address and visit `http://<machine-ip>:44547` or
`http://<hostname>:44547`.

Gilir accepts any `Host` (LAN names, wildcard binds, and reverse proxies all
work) and defends against cross-site requests with the `Origin` header: a
request that carries an `Origin` must have it match the request's own scheme
and host. Tailscale Serve forwards a matching loopback `Origin`, so it needs no
extra setting.

There is no authentication, and the API can create, change, and delete tasks.
Agents act on what tasks say and hooks run commands on the host, so treat an
exposed port as remote code execution and only expose it on a trusted network.
Process shutdown is served only on a private loopback listener.

### Tailscale Serve

To use MagicDNS and HTTPS while keeping Gilir on loopback:

```sh
gilir service start
tailscale serve --bg --https=44547 http://127.0.0.1:44547
```

Open the URL printed by `tailscale serve` from your tailnet. Tailscale
terminates HTTPS and forwards requests directly to Gilir. Local HTTP clients
continue to use `http://127.0.0.1:44547`. If you previously started Gilir on a
non-loopback address, run `gilir service restart --host 127.0.0.1` first. Use
Serve rather than Funnel for tailnet-only access.

### Service configuration

The `serve`/`service start`/`service restart` flags are the only way to choose
the bind address; the service never takes it from `GILIR_URL`. Every ordinary
command uses `GILIR_URL` only. The `gilir service` commands read
`<dataDir>/gilir/service.json` and reach the managed service directly, so they
only work on the host running it.

The default `GILIR_URL` matches the default listener, and a wildcard bind on the
default port still works with it. Any other port requires setting `GILIR_URL` to
an address the service accepts. If the service binds `[::1]` specifically, set
`GILIR_URL` to that address too, because the client default is IPv4 loopback.

The database schema is version 3. A version 2 database from an earlier release
is upgraded in place on startup, keeping projects, repositories, tasks,
comments and history; the upgrade runs in one transaction, so a failure leaves
the version 2 database working. A file from any other version, or one Gilir did
not write, is refused at startup and left untouched, with an error saying so.
To start over, stop the service, move or delete the file (and any `-wal`/`-shm`
siblings) and start it again; Gilir creates a fresh one. Task history is not
carried across other schema versions.

| Variable | Default | Meaning |
| --- | --- | --- |
| `GILIR_URL` | `http://127.0.0.1:44547` | HTTP origin of the service for every stateful CLI command. Host-local `service` commands ignore it. `http://` and `https://` are accepted; credentials, paths, queries, and fragments are rejected. It never chooses the service bind address. |
| `GILIR_DB` | `${XDG_DATA_HOME:-$HOME/.local/share}/gilir/gilir.sqlite` | Database file for the background service. If missing, it is created with mode 0600 in a 0700 directory. An existing file keeps its mode. CLI commands never open it. The `--db` flag on `gilir serve`, `service start`, and `service restart` overrides it. |
| `GILIR_SERVICE_PORT` | the `--port` flag | Default port for a new managed instance. |
| `GILIR_SERVICE_DB` | `GILIR_DB` or the default path | Default database for a new managed instance; `--db` still wins. |
| `GILIR_WEB_DIR` | Embedded dashboard | Serve an external bundle from disk. The directory must contain `index.html`; without it (or an embedded bundle) Gilir runs the API only and web routes answer `404 web interface not available`. |
| `GILIR_HOOKS` | unset | Path to a hook config file used by the service (see below). |
| `GILIR_ACTOR` | `user` | Default actor recorded for CLI changes. `--actor` overrides it. |

## CLI

Stateful commands send one POST to the service's command API at `GILIR_URL`, so
the service must be running. If it cannot be reached, the command exits with an
error naming the target and never opens a local database or retries the
request. `gilir serve` runs the service itself.
`service start|stop|restart|status|reload` read the local service record and
never use `GILIR_URL`; `--help`,
`gilir version`, and `gilir self-update` use no service. Add `--json` to get
machine-readable output on stdout.

```sh
gilir project create Payments                    # -> id 1
gilir repo add ~/src/payments --project 1        # -> id 1
gilir repo add ~/src/ledger                      # -> auto-creates project "ledger"
gilir repo list                                  # every repo with its project_ids
gilir repo link 2 1                              # share repo 2 with project 1
gilir repo unlink 2 1                            # remove that link
gilir create "Fix rounding" --repo 1 --status todo --priority high   # -> GILIR-1
gilir create "Ship release notes" --repo 1 --project 1 --status todo   # -> GILIR-2
gilir list --status todo                         # tasks across all projects
gilir list --project 1 --status todo
gilir list --ready --repo 1                      # claimable now, in pick-up order
gilir claim GILIR-1 --session s1 --worktree /wt  # todo -> in-progress, atomically
gilir session add GILIR-1 s2 --url http://...    # record a further session
gilir show GILIR-1                               # task, blockers, sessions, activity
gilir show GILIR-1 --json
gilir depend GILIR-2 GILIR-1                     # GILIR-2 waits for GILIR-1
gilir undepend GILIR-2 GILIR-1
gilir comment GILIR-1 "Repro in **ledger_test.go**" --actor agent:me
gilir edit-comment GILIR-1 12 "Narrowed to **rounding**" --actor agent:me
gilir remove-comment GILIR-1 12 --actor agent:me
gilir update GILIR-1 --title "Fix rounding in ledger" --priority high
gilir block GILIR-1 --message "Waiting on **ledger**"   # parked, with the reason
gilir unblock GILIR-1 --message "Migration landed"      # back to todo
gilir update GILIR-1 --status in-review          # finished, waiting for a verdict
gilir approve GILIR-1                            # or: gilir request-changes GILIR-1 --message "Add tests"
gilir service status
gilir service reload                               # hot-reload hooks without restarting
gilir delete GILIR-1                             # keep the audit history
gilir self-update --check                        # newer release? changes nothing
gilir self-update                                # replace an install.sh binary in place
gilir --help                                     # states, workflow and every command
gilir claim --help                               # one command's flags and rules
gilir --version                                  # or: gilir -v, gilir version
```

Task IDs carry a `GILIR-` prefix, for example `GILIR-1`. The prefix is stored
with the task, and appears in JSON and the dashboard, so a `GILIR-` reference always identifies Gilir task management.
Task commands accept only that form; `gilir show 1` is an error. Project,
repository, and comment IDs stay bare positive integers.

`gilir delete GILIR-<n>` removes the task, its comments, its session records and
its outgoing dependencies. The append-only activity history is preserved.
Deletion is refused while another task still depends on the task.

### Remote and central operation

SQLite, repository checkouts and command hooks are all central to the service
host. The CLI is only a client, so it can run anywhere that can reach
that service.

- `gilir repo add` sends the path you type. The service resolves it on its own
  filesystem and runs Git there, so use an absolute path on the service host.
  Relative paths resolve from the service's working directory.
- Agents run wherever you run them. Where `GILIR_URL` is not the default, set it
  in their environment, and put `gilir` on their `PATH`.
- Command hooks are started by the service and receive that service's own
  `GILIR_URL` automatically, replacing any inherited value. A hook that invokes
  `gilir` therefore reaches the service that delivered its event, including on
  a custom port or a wildcard bind.
- Any supplied browser `Origin` must match the request host and scheme.
- Remote API authentication is not part of this client/flag integration. An
  exposed service is unauthenticated, so treat adding authentication as a
  separate follow-up and only expose the port on a trusted network.

SSH local forwarding works today and keeps the API loopback-only on the service
host:

```sh
# Service on the default port, CLI on this machine using the default GILIR_URL:
ssh -N -L 127.0.0.1:44547:127.0.0.1:44547 gilir-host
gilir list

# Service started with --port 9000:
ssh -N -L 127.0.0.1:9000:127.0.0.1:9000 gilir-host
GILIR_URL=http://127.0.0.1:9000 gilir list
```

## Queue semantics

Every task has exactly one status:

| Status | Meaning |
| --- | --- |
| `backlog` | Written down, not queued. The default for `create`. |
| `todo` | Queued. *Ready* once every direct blocker is `done`. |
| `in-progress` | Claimed; someone is working on it. |
| `blocked` | Cannot proceed. `status_detail` holds the reason, and only here. |
| `in-review` | Finished and waiting for a verdict. |
| `done` | Accepted. |

Only `done` clears a dependency. Work in review may still change, so its
dependents keep waiting.

`gilir update GILIR-<n> --status <status>` sets any status directly. Steps with
a rule of their own keep it, whichever command or HTTP call spells them:

- `block` needs a message, which becomes the status detail and a comment. It
  applies to `todo`, `in-progress` and `in-review` tasks. `unblock` returns the
  task to `todo`, with an optional message.
- `request-changes` returns an `in-review` task to `todo` and needs a message,
  recorded as a comment. `approve` moves it to `done`.

`gilir list` hides `backlog` and `done`, orders by urgency and caps at 30 rows.
`--all` includes every status, `--status <s1,s2>` selects some, `--search
<query>` searches title, body and status detail across all of them, and
`--limit <n>` (0 for unlimited) changes the cap.

### Claiming work

`gilir list --ready` prints the tasks that can be claimed, in the order to take
them: priority first, then the oldest. `gilir claim GILIR-<n>` moves one from
`todo` to `in-progress` and returns its full detail. The claim is atomic: of
several callers exactly one wins, and the others get a conflict (HTTP 409), as
does a claim on a task that is not `todo` or has a blocker that is not `done`.

A claim may record where the work happens with `--session`, `--worktree` and
`--url`, and `gilir session add` records later sessions. These are notes for
whoever looks at the task: the dashboard links a session that has an http(s) URL
and shows its ID otherwise. Gilir never opens, watches or cleans up a session or
a worktree, and none of this changes the status. A task keeps the last recorded
worktree, and its repository cannot change once it has one.

## Hooks

Managed `gilir service` loads drop-in `*.json` files from
`$XDG_DATA_HOME/gilir/hooks/` (default `~/.local/share/gilir/hooks/`), one hook
object per file; non-`.json` files are ignored. Add, edit, or remove a file and
run `gilir service reload` to apply changes in place without restarting the
service.

```json
{"name": "notify", "events": ["task.commented", "task.status_changed"], "command": ["/usr/local/bin/notify-gilir"]}
```

Standalone `gilir serve` loads hooks only when `GILIR_HOOKS` points to a JSON
array file (setting `GILIR_HOOKS` on `gilir service` also overrides the default
folder):

```json
[
  {"name": "notify", "events": ["task.commented", "task.status_changed"], "command": ["/usr/local/bin/notify-gilir"]},
  {"name": "ci", "url": "http://127.0.0.1:9000/gilir"}
]
```

Each hook has a `name` and exactly one of `command` (an argv array, run without
a shell, that receives the event on stdin) or `url` (receives a POST with the
event as the JSON body). `events` is optional. It defaults to the task,
dependency and session events.

- Command hooks have a 30s delivery timeout and run in their own process group,
  which Gilir kills (`SIGKILL`) when the hook exits. Finish synchronously
  before exiting 0; do not background work with `&`, `nohup`, or `disown`.

- A new hook starts at the current latest event. It does not replay history.
- Delivery is at least once. A per-hook cursor advances only after success, so
  handlers must be idempotent. Use the `id` in the payload, the
  `X-Gilir-Event-ID` header or `GILIR_EVENT_ID` to drop duplicates.
- `task.commented` carries a person's wording under `data.message`; `body` is
  reserved for `task.body`. `task.created` records only `repo_id`, `title`,
  `status` and `priority`, and `task.updated` carries `old.body`/`new.body`. A
  handler that needs the task text should read it by `task_id`; that returns
  the current body, not the value at creation, which no event preserves.
- Failures are retried with backoff (up to 30s apart) and logged to stderr. A
  failing hook blocks only its own later events. To skip an event, fix the
  handler so it succeeds.
- Command hooks run with `GILIR_ACTOR=hook:<name>` and the service's own
  `GILIR_URL`. A `gilir` change made from a hook is not delivered back to that
  same hook.

## Design notes

- The command API is `POST /api/v1/rpc`, with live updates over SSE at
  `GET /api/v1/events` (replayed from `Last-Event-ID`).
- SQLite uses `STRICT` tables and WAL.
- Timestamps on the wire are epoch milliseconds.
- Release assets are `gilir-macos-arm64`, `gilir-linux-x64` and
  `gilir-linux-arm64`, and `server/version` stamps the version.

See [docs/architecture.md](docs/architecture.md).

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
scripts/e2e.sh            # serve, CLI, ready/claim/session, RPC, Origin, SSE
scripts/e2e-service.sh    # managed singleton, bind conflicts, SIGTERM
scripts/e2e-selfupdate.sh # redirects, checksum, HTTPS, replacement
scripts/e2e-install.sh    # install.sh verification
```

`moon.work` lists the three workspace members. `shared/domain` holds the pure
state machine, DAG, list ordering and hook cursor; `shared/protocol` holds
the command/result surface. `server/` uses SQLite WAL with `STRICT` tables and
event replay for SSE (`GET /api/v1/events`, `Last-Event-ID`).
