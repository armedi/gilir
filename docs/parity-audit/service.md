# Parity audit — service / serve / lifecycle (agent `service`)

Scope: `MAIN/cmd/gilir/{service.go, serve.go, service_unix.go, lock_unix.go, main.go}`
and the parts of `MAIN/internal/cli` that route them. Port counterparts:
`server/cli/{lifecycle.mbt, serve.mbt, paths.mbt, cli.mbt}`, `server/sys/sys.mbt`,
`server/httpd/{app.mbt,http.mbt}`, `server/cmd/main/main.mbt`.

GAPS ONLY (per the wrap-up instruction). Rows already in
`docs/parity-audit.md` are cited by ID with only *new* detail; everything else
is NEW. Verified by running both binaries with isolated
`XDG_DATA_HOME`/`HOME`, private `--db`, `GILIR_OPENCODE_URL=http://127.0.0.1:9`,
`OPENCODE_PASSWORD=x`, `GILIR_HOOKS=`, ports 46100-46199, plus code reading of
the rest.

Severity: H = missing/broken feature, M = noticeable difference, L = cosmetic.

---

## service.go (816 lines; 28 functions + 5 types)

| sev | main:line (fn) | port | what differs | id |
|---|---|---|---|---|
| H | service.go:319-336 (`startServiceLocked`) | `lifecycle.mbt:283-285` | `service start` with identical host+port+db is idempotent on main (returns the live status, exit 0); port always fails `service is already running (pid N)` exit 1. Verified both. | V1 |
| H | service.go:128-142 (`serviceState`), 205-252 | `lifecycle.mbt:5-12,21-59,63-72,200-202` | `service.json` shape is a different record: main has `version, instance, pid, requested_host, requested_port, host, port, url, control_port, token, db_path, log_path, started_at`; port has only `pid, host, port, db, url, started_at` (no version/instance/token/control_port/log_path/requested_*). | V9 |
| H | service.go:223-252 (`writeServiceState`) | `lifecycle.mbt:200-202` | Main writes the record atomically (temp file, chmod 0600, rename, trailing newline); port writes in place with `@fs.write_file`, and the file is 0644 (`umask`-default) — verified `-rw-r--r--`. | V9 |
| H | service.go:261-274 (`removeServiceStateIf`) | absent | No instance-aware record removal: port deletes `service.json` unconditionally (`lifecycle.mbt:246-248`, `cli.mbt:582-600`), so an exiting worker can drop a replacement worker's record. | NEW |
| H | service.go:144-158, 658-673 (`serviceStatus`, `statusFrom`) | `cli.mbt:592-600`, `app.mbt:119-129` | `service status`/`start` lose `pid, host, port, url, db_path, started_at, log_path`; port prints only the server payload (`running, paused, max_concurrency, occupied, watcher_error, instance`) or a 3-key stub. Verified side by side. | V6 |
| M | service.go:604-627 (`queryServiceStatus`) | `cli.mbt:575-581` | With `GILIR_URL` set and the managed service stopped, main reports `running:false` exit 0; port treats any set `GILIR_URL` as "ask that server" and exits 1 `the managed service is not running`. Verified. | V10 |
| M | service.go:609, 658-660 | `cli.mbt:592-600` | Stopped-state stub differs: main `{running:false, log_path, paused:false, max_concurrency:0, occupied:null}`; port `{running:false, paused:false, max_concurrency:1}` (wrong value, no log_path). | V6 |
| H | service.go:482-539 (`stopService`, `stopServiceLocked`) | `lifecycle.mbt:231-249` | No control-endpoint handshake: port SIGTERMs `record.pid` immediately, polls 5 s, then SIGKILLs, and never reports `stopped:true/false` (always exit 0 + `service stop: ok`). Main POSTs `/v1/stop` with the token, then waits up to 30 s for the **db lock** to be released and returns `stopped`. Verified: port `stop` twice → identical `ok`. | V6, V9 |
| H | service.go:512-528, 616-625, 648-650 | `lifecycle.mbt:130-155`, `cli.mbt:545-566` | No instance identity: main verifies the live `instance` token from `service.status` before stopping/pausing and treats a mismatched URL answer as stale. Port identifies via `ps` argv substring match and never compares instances, so a stale record whose URL:port is now served by *another* gilir instance reports `running:true` and `service stop` kills that other instance. Reproduced: forged record → status `running:true` with a foreign `instance`, `service stop` killed the unrelated foreground `serve`. | V7 |
| M | service.go:304-343 (`startService`) | `lifecycle.mbt:163-311` | No DB-lock preflight: main refuses before spawning with `<db> is in use by another gilir process (not the managed service recorded in <state>); stop it first`. Port spawns the worker anyway; the worker dies on the lock and the user sees `service exited during startup; see <log>` with no reason. Verified against a locked db. | V8 |
| M | service.go:386-414 (`startServiceLocked` wait loop) | `lifecycle.mbt:204-227` | Readiness budget is 5 s (100 × 50 ms) instead of 60 s, so a slow startup (slow `opencode service status`) fails while the worker keeps running and later binds — an orphan not tracked by the record. On timeout main also kills the worker process; port does not. | V8 |
| M | service.go:393-398, 437-480 (`serviceStartError`, `tailSuffix`) | `lifecycle.mbt:206,226` | Startup failure text has no cause and no log tail: main prints `gilir service failed to start: <err> (see <log>)` plus the last ≤8 KiB / ≤12 log lines; port prints one line and points at the log. Verified with a port held by another process. | V8 |
| M | service.go:345-353 | `lifecycle.mbt:168-180` | The service log is opened/seeked for the tail; port only shell-redirects. Consequence: port `service.log` stays **0 bytes while running** (block-buffered stdout) and flushes at exit — verified (`wc -c` = 0 running, 279 after stop). All in-run diagnosis (V8) and any user `tail -f` is lost. | NEW |
| M | service.go:366-375 (`exec.Command(exe, serviceWorkerCommand)`) | `lifecycle.mbt:170-180` | The detached worker is a private `__service-worker` argv with `Setsid` and `Stdin=nil`; port uses `nohup <exe> serve --host … --port … --db … &` — no new session (`@sys.setsid` is never called anywhere), so the worker stays in the launcher's session/process group; its argv also exposes the full db path. | V9 (new detail) |
| M | service.go:417-435 (`serviceWorkerEnv`) | absent | Main strips inherited `GILIR_SERVICE_INSTANCE`, `GILIR_SERVICE_LISTEN`, `GILIR_LISTEN`, `GILIR_DB` before re-exec and injects the resolved listen address + db, so no client setting can retarget the worker. Port passes the whole environment through and selects the bind address with plain flags. | NEW |
| L | service.go:24-32, 67-78 (`resolveWorkerListen`) | `lifecycle.mbt:170-180` | No `GILIR_SERVICE_LISTEN` re-exec channel at all (follow-on from the row above). | NEW |
| M | service.go:80-102 (`normalizeListen`, `normalizeHost`) | `serve.mbt:114-124`, `paths.mbt`, `httpd/http.mbt:547-554` | Host/port are validated and canonicalized on main (IP literal or `localhost`, bracketed IPv6 accepted, `[::0]`→`::`, port 0 allowed for ephemeral, `0-65535`, no `+`/leading zeros). Port parses `"<host>:<port>"` with `@socket.Addr::parse`, so it **rejects `localhost`, bare `::1`, `::`** (`invalid listen address localhost:46102`) and `--port 0`. Verified for both binaries. | V11 |
| M | service.go:110-123 (`boundURLFor`, `listenConfig.matches`) | `paths.mbt:29-36` | Bound-URL mapping is only partially ported: main derives the dialable loopback URL from the **actual** listener (`0.0.0.0`→`127.0.0.1`, `::`→`::1`, maps `::ffff:0.0.0.0`); port maps from the *requested* host string only. Also `matches()` (case-insensitive host) has no analogue, which is why V1 fires even on identical settings. | V11 |
| M | service.go:104-119, 168-174 | `serve.mbt:40-49` | Startup line reports the bound address (`[::]:46170`) and a dialable `local URL`; port echoes the requested `host:port` verbatim (`127.0.0.1:0`, `[::0]:…`) so the printed URL can be unusable. | V2 |
| L | service.go:334-336, 507-510 | `cli.mbt:592-600` | Port keeps a stale/garbage `service.json` after `status`; main removes it when the record is unreadable or the instance no longer answers. Verified with malformed JSON: both report `running:false`, only main cleans up. | NEW |
| L | service.go:15, 30-38 | `lifecycle.mbt:253-257` | Defaults diverge in provenance: main hard-codes `127.0.0.1:44547` and never reads `GILIR_SERVICE_PORT`/`GILIR_SERVICE_DB` from the environment; port defaults the port from `GILIR_SERVICE_PORT` and the db from `GILIR_SERVICE_DB` (port-only behavior). | NEW (port-only) |
| L | service.go:308-315, 550-557 | `lifecycle.mbt:266-267,307` | Operation-lock error text: main `another gilir service operation is in progress`; port echoes the lock path `another Gilir instance holds …/service.lock`. Same exit class. | L |

## serve.go (378 lines; 11 functions)

| sev | main:line (fn) | port | what differs | id |
|---|---|---|---|---|
| H | serve.go:279-280 | `serve.mbt:47-49` | `serve` writes the startup line to **stderr** and nothing to stdout on a clean exit; port prints it to **stdout**. Verified: main stdout empty, port stdout has the line. | V2 |
| H | serve.go:289 | `serve.mbt:59-94` | Main prints `gilir: service shutting down` before draining; port prints nothing on shutdown. | V2 |
| M | serve.go:99-116 + `commands.go:396-400` | `cli.mbt:714-716`, `serve.mbt:4` | `serve --json` is rejected by main (`serve: flag --json is not valid`, exit 2, stderr JSON envelope); port accepts `--json` and serves normally (hangs). Verified (port hung until killed). | V2, C3 |
| H | serve.go:99-166 | `serve.mbt:4-58,59-94` | Signal handling on main is installed **before** OpenCode discovery, hooks load and store open, and a signal during startup exits 0 (`return nil`). Port installs `set_global_cancellation_signals` only after bind, so a SIGINT during discovery kills the process with the default handler: reproduced with a slow fake `opencode service status` → main `exit=0` + `warning: … context canceled`, port `exit=-2` (killed by SIGINT). | V11 |
| H | serve.go:105-116 (`opencodeOverrides`, warning) | `serve.mbt:18-19` | Main validates `GILIR_OPENCODE_URL` at startup (`GILIR_OPENCODE_URL: opencode: server URL scheme must be http or https, got ""`, exit 1) and pre-resolves once, printing `gilir: warning: <redacted>` when discovery fails. Port swallows the error (`catch { _ => { url: "", password: "" } }`) and serves: `GILIR_OPENCODE_URL=foo` → main exit 1, port exit 0 and prints `OpenCode foo`. | NEW |
| M | serve.go:39-59, 279-280 (`opencodeEndpoint`) | `serve.mbt:48` | The startup line's OpenCode field is a description on main (`http://127.0.0.1:9`, or `auto-discovered from the managed opencode service`, never the password); port prints `OpenCode {client.url()}` which is empty when discovery failed (`OpenCode ,`) and can echo an unvalidated user URL. | W11 |
| M | serve.go:144-159 (`openWeb`) | `serve.mbt` (absent; `httpd/http.mbt:505-529` serves embedded only) | No `GILIR_WEB_DIR` override and no disk bundle / `os.Root` containment: main reports `web UI from <dir>` or `no web UI (<dir>/index.html not found)` and serves the disk bundle when set; port ignores `GILIR_WEB_DIR` entirely (verified: main picks up the custom `index.html`/reports the missing dir, port's startup line has no web field and always serves embedded). | R12 |
| M | serve.go:125-138 | `serve.mbt:12-16` | Lock-conflict message differs: main `another gilir service is already running for <db>` (exit 1, stderr); port `another Gilir instance holds <db>.lock` (exit 1, stdout). Main also distinguishes the managed-service case explicitly; port has one message for both. | L |
| M | serve.go:141-143, 320-340 (`initHookCursors`) | `serve.mbt:20-29` | Hook load errors lose the `GILIR_HOOKS:` prefix and the concrete cause: main `gilir: GILIR_HOOKS: open <path>: no such file or directory` / `hooks file <path>: must be a JSON array`; port `cannot read hooks file <path>` / `hooks file must be a JSON array`. Verified. | R4 |
| L | serve.go:176-189, 210-224 | `serve.mbt` (absent) | Managed mode publishes instance/PID/control port from the bound listener; port's managed mode is just `serve` under `nohup`, so no `/v1/stop` control listener exists at all (main binds `127.0.0.1:0` and serves `controlHandler`). | V7, V9 |
| L | serve.go:373-378 (`envOr`) | `paths.mbt:19-24` | `envOr`/`defaultWebDir` helpers have no port use (dead on main too, but the `web/dist` fallback path is part of V11/R12). | R12 |

## service_unix.go (14 lines; 1 function)

| sev | main:line (fn) | port | what differs | id |
|---|---|---|---|---|
| M | service_unix.go:12-14 (`configureDetached`) | absent (`server/sys/sys.mbt:23-25` defines `setsid` but nothing calls it) | `SysProcAttr{Setsid:true}` puts the worker in its own session with no controlling terminal; port's `nohup … &` does not, so the worker inherits the launcher's session/process group and is reachable by group signals. | V9 |
| L | service_unix.go:1 (`//go:build unix`) | `server/sys/sys.mbt:4-10` | The detachment primitive exists in the port's FFI surface but is unused by lifecycle — no `kill_group`/`setsid` call site anywhere in `server/cli`. | NEW (port-only dead code) |

## lock_unix.go (26 lines; 1 function)

| sev | main:line (fn) | port | what differs | id |
|---|---|---|---|---|
| M | lock_unix.go:14 | `paths.mbt:48-62` | Lock files are created 0600 on main; port passes `permission=0o644` — verified `-rw-r--r--` for `<db>.lock` and `service.lock`, and the db itself is 0644 (main: 0600). | V11 |
| L | lock_unix.go:18-23 | `paths.mbt:57-61` | Same semantics (non-blocking exclusive flock, kernel release) but the port loses the `EWOULDBLOCK`→`errLocked` distinction: any failure becomes one generic `Conflict("another Gilir instance holds <path>")`, so a real I/O error is reported as contention. | NEW |

## main.go (217 lines; 8 functions)

| sev | main:line (fn) | port | what differs | id |
|---|---|---|---|---|
| M | main.go:30-36 | `server/cmd/main/main.mbt:1-18` | The private `__service-worker` re-exec entry (checked before CLI parsing) does not exist in the port; the marker cannot be reused by a worker/tests and the worker path is not private from CLI parsing. | NEW |
| M | main.go:162-184 (`prepareDatabase`) | `paths.mbt:39-45`, `serve.mbt:127-139` | Main resolves the path (`filepath.Abs` + `EvalSymlinks`), creates the parent dir 0700 and the db file 0600 via `O_EXCL` (keeping an existing file's mode), and reports `create database: … permission denied` on an unwritable dir. Port mkdirs 0755, never creates the db file, never canonicalizes symlinks (verified: main prints the resolved target for a symlinked db, port prints the symlink; main db 0600 / dir 0700, port db 0644 / dir 0755, and an unwritable dir fails as `cannot open lock file` instead of a database error). | V11 |
| M | main.go:49-110 (`execute` routing) | `cli.mbt:259-535,569-644` | `serve` and all six `service.*` verbs are routed before the HTTP client; port has them, but validation amount differs: main validates host/port/db at the CLI layer for `serve`, `service start`, `service restart` (`serve: invalid host "example.com": must be an IP address or localhost`, exit 2) while the port defers host parsing to bind time (`invalid listen address …`, exit 1, stdout) and only rejects the port at the CLI layer. Verified. | C7 |
| M | main.go:112-156 (`dbArg`, `hostArg`, `portArg`) | `serve.mbt:98-124`, `lifecycle.mbt:273-279` | Argument validation is much weaker: `--bogus` on `service status` is silently ignored (main: `unknown flag --bogus`, exit 2); extra positionals are accepted (`service concurrency 2 3` forwards 2; `serve extra` keeps serving; main: `unexpected argument "extra"`, exit 2); `service stop --port 46150` → main exit 2 `flag --port is not valid` vs port exit 1 with the start/restart hint. All verified. | C6 |
| L | main.go:202-217 (`dataDir`) | `paths.mbt:4-16` | Same XDG logic (absolute-only `XDG_DATA_HOME`, else `$HOME/.local/share`, then `/gilir`) but main appends `gilir` after the join while the port string-concatenates and treats whitespace-only values as unset — confirmed no relative `XDG_DATA_HOME` directory is created by either. | L |

---

## Port-only behaviors (also parity breaks)

| sev | port | what it does that main does not |
|---|---|---|
| M | `cli.mbt:575-581` | `service status` honors `GILIR_URL` by proxying `service.status` to it, so a dev server's status is reported as the managed service's (exit 0 vs main's local `running:false`). |
| M | `lifecycle.mbt:252-257,292-298` | `GILIR_SERVICE_PORT` / `GILIR_SERVICE_DB` change real `service start` defaults; on main these are test-only conveniences that the production binary ignores. |
| M | `httpd/http.mbt:490-500` | A public `GET /api/v1/health` returning `{ok, instance}` (main 404s it); used as the start readiness probe, so the readiness contract is a new endpoint. |
| L | `lifecycle.mbt:246-248` | `service stop` with no data directory creates `<data>/gilir` + `service.lock` as a side effect (main exits `stopped:false` without creating anything). Verified. |
| L | `lifecycle.mbt:130-155` | Service identity by `ps -o command=` substring matching (`exe`, `" serve "`, `--port`, db) — brittle across upgrades/symlinks/argv quoting, and an extra `ps` spawn on every `status`/`pause`/`stop`. |
| L | `app.mbt:18` | `App::new` derives `instance` from `store.database_id()` (a per-database string) instead of the 32-hex per-process token written to `service.json`. |
| L | `cli.mbt:642-644` | Every lifecycle verb prints `service <sub>: ok` (including `stop` of nothing), where main prints the typed result (`stopped: true/false`). |

---

## Evidence highlights (commands, abbreviated)

- `serve --json`: main `gilir: serve: flag --json is not valid` stderr exit 2; port served until killed (TIMEOUT).
- SIGINT during slow discovery (fake `opencode` sleeping 3s): main `exit=0`, stderr `gilir: warning: opencode: … context canceled`; port `exit=-2`.
- `serve --host localhost|::1|::`: main binds and prints `[::1]:PORT`/dialable URL; port `gilir: invalid listen address localhost:PORT` exit 1.
- `service start` twice with identical host/port/db: main exit 0 with the same `pid`; port exit 1 `service is already running (pid N)`.
- `service status` field set: main prints `db_path … watcher_error …`; port prints the 6-key server payload.
- `service stop` on a forged record pointing at a foreign `serve`: port reported `running:true` and SIGTERMed that unrelated process; main reported `running:false` / `stopped:false` and left it alive.
- File modes: main `service.json`/`service.log`/`service.lock`/db `0600`, dir `0700`; port `service.json`/log/lock/db `0644`, dir `0755`.
- Port `service.log` size while running: 0 bytes; after stop: 279 bytes.

## Totals

- Rows written (gaps only): **48**
  - `service.go`: 21 rows (28 functions read)
  - `serve.go`: 10 rows (11 functions read)
  - `service_unix.go`: 2 rows (1 function read)
  - `lock_unix.go`: 2 rows (1 function read)
  - `main.go`: 5 rows (8 functions read)
  - Port-only: 7 rows
- By status: GAP 30, PARTIAL 11, INTENTIONAL 0, UNVERIFIED 0 (all rows above were reproduced or read directly).
- By severity: H 12, M 22, L 14.
- Existing IDs reused: V1, V2, V6, V7, V8, V9, V10, V11, R4, R12, C3, C6, C7.
- NEW gaps: 17 (listed below).

---

## Resolution (GILIR-20)

Every finding this report raised for `serve`, `service` and `lock` is fixed on
`moonbit`, verified by running the port and a Go build of `main` side by side
with isolated data directories. The fixes, which may make the file:line
evidence above stale, are:

- **V1** identical `service start` is idempotent (same pid, exit 0); only a
  different host/port/db says `run "gilir service stop" first`.
- **V2** startup and shutdown lines go to stderr; `serve --json` is a usage
  error with exit 2; nothing is printed on stdout.
- **V6** `status`/`start` return `pid, host, port, url, db_path, started_at,
  log_path, paused, max_concurrency, occupied` (plus `watcher_error` when
  set); `stop` returns `{stopped}`; the stopped stub has `log_path` and
  `max_concurrency: 0`.
- **V7 / N36** identity is the recorded instance and token over the private
  control endpoint; nothing signals a recorded pid, and a worker removes only
  its own record (an atomic claim).
- **V8** 60 s readiness, the worker is killed on timeout with the last log
  lines appended, and the DB lock is preflighted.
- **V9** 30 s stop that waits for the DB lock, a versioned 0600 record written
  atomically, and a worker detached with `setsid` and no stdin.
- **V10 / N39** `status` never consults `GILIR_URL` and reports
  `running: false` when stopped.
- **V11** signals are installed before discovery/store, `localhost` and IPv6
  literals are accepted and canonicalized, `--port 0` reports the bound
  address, and the database is created 0600 in a 0700 directory with symlinks
  resolved.
- **N37 / N38** `service.log` is unbuffered, the worker's environment is
  scrubbed, `__service-worker` is the private entry, `status` clears a stale
  record, and `stop` with no data directory creates nothing.

Kept as deliberate port behavior: `GILIR_SERVICE_PORT` / `GILIR_SERVICE_DB`
defaults, epoch-ms `started_at` in `service.json` (RFC 3339 in results), and
the typed `/api/v1/rpc` surface the worker probes. Out of scope here and owned
by other tasks: `GILIR_WEB_DIR` / disk bundle (R12), OpenCode discovery
internals, the `GILIR_HOOKS:` prefix (R4), and main's `listen on …` bind text
(GILIR-5).
