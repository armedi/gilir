# Parity audit — OpenCode client / connector / discovery (`opencode` agent)

Scope: `internal/opencode/client.go` (886 lines), `connector.go` (226), `discover.go` (193)
vs `server/opencode/client.mbt` (897), `server/opencode/observe.mbt` (148),
`server/cli/serve.mbt:17-19` (discovery wiring).

Method: read all six files fully; then ran both binaries (`$S/gilir-main`,
`port/_build/.../main.exe`) against a recording mock OpenCode (§"wire capture")
and against a fake `opencode` CLI on PATH (§"discovery capture"). Only gaps are
reported, per the wrap-up instruction. Rows already covered by
`docs/parity-audit.md` carry the existing ID and only new detail.

Legend: **H** missing/broken, **M** noticeable, **L** cosmetic. `NEW` = not in
`docs/parity-audit.md`.

---

## transport layer (`client.go:24-213, 800-886`)

| Sev | main | port | differs |
|---|---|---|---|
| H | `client.go:112-189` `New` | `client.mbt:207-209` | NEW detail on **W16**: URL is never validated. Main exits 1 with `GILIR_OPENCODE_URL: opencode: server host "example.com" is not loopback`; port **exits 0 and serves** for `http://example.com:*`, `http://0.0.0.0:9`, `ftp://127.0.0.1`, `http://127.0.0.1:9/api`, `http://127.0.0.1:` (verified, both binaries, same env). |
| H | `client.go:117-125` | `client.mbt:151-153` | NEW: `GILIR_OPENCODE_URL=""` (set but empty) is a *deliberate empty override* in main → `New("")` fails → exit 1. Port treats empty as unset and falls back to CLI discovery. Different branch for the same env. |
| M | `client.go:130,140` | absent | No non-loopback **dial guard** on the resolved address (DNS remap of `localhost`). Part of W16; noted only because it is a separate mechanism from URL validation. |
| M | `client.go:25,132-151` | `client.mbt:276` | No request timeout of any kind (main: 30 s dial/TLS/header/whole-request). Port request hangs as long as the peer does. Part of W16 — new detail: the 30 s bound also covers **dial** and **TLS**, not just the body. |
| M | `client.go:26,857-863` | `client.mbt:300` | No 8 MiB response cap; port reads the whole body into memory. Part of W16. |
| L | `client.go:147-149` | `client.mbt:276` | Redirect policy: main explicitly refuses (`ErrUseLastResponse` → 3xx = `StatusError`). Port happens to error too (3xx is non-2xx), so behavior matches by accident; only the error text differs. Part of W16. |
| M | `client.go:845-848` | `client.mbt:262-275` | Port sends `content-type: application/json` **and** `content-length: 0` on every GET; main sends `Content-Type` only when it has a body. Verified on the wire (`/api/info`, `/api/session/active` carry both headers from the port, `accept`+`auth` only from main). |
| L | `client.go:864-874` | `client.mbt:289-299` | Non-2xx: main parses `_tag`/`message` and reports `opencode: METHOD path: HTTP n TAG: msg` (truncated 100/300 bytes). Port reports `OpenCode METHOD path: HTTP n — <whole body>` (truncated 200 UTF-16 units, `…` vs `...`) and drops `_tag`. |
| M | `client.go:77-82` | `client.mbt:279-283` | 401 and **403** are conflated: main's auth signal is 401 only (`IsUnauthorized`); a 403 stays a plain server error. Port maps both to "cannot authenticate to OpenCode…", so a permission-denied 403 tells the user to fix their password. |
| L | `client.go:875-878` | `client.mbt:300-303` | A 200 with a non-JSON body: main errors `malformed response`; port silently substitutes `null` and fails later with a domain-specific message (`… has no id`). |
| M | `client.go:158-189` `canonicalHost` | `client.mbt:213-231` `Client::url` | No canonicalisation: no lowercasing, no default-port elision, no IPv6 compression, no port range/empty-port check. Used for both the **request base** and the **link** (**W12**), so `HTTP://LocalHost:4096` and `http://[0:0:0:0:0:0:0:1]` produce links and a `server_url` that differ from the browser origin. |
| L | `client.go:204-206` | `client.mbt:213` | Port's `url()` strips a trailing `/` by truncating at the first `/` after the scheme, so `http://host` (no slash) is fine but a value with no scheme (`127.0.0.1:9`) is returned verbatim and used as the request base → requests go to a relative URI. Only reachable because of the empty-URL case above. |
| L | `client.go:60-69` | `client.mbt:284-299` | Error text loses method+path for 401/404 (`OpenCode 404 for {path}` keeps the path but not the method); main's every error starts `opencode: METHOD PATH:`. |

## decoding (`client.go:344-805`)

| Sev | main | port | differs |
|---|---|---|---|
| M | `client.go:754-771` `sessionInfo.session` | `client.mbt:436-470` | Port does not reject malformed sessions: `parentID` prefix unchecked, `time.created/updated` not required, `location.directory` may be empty, and **`outcome` is not validated** (`"exploded"` is accepted and simply not treated as failed). Main fails the tick closed. |
| M | `client.go:417-422` | `client.mbt:509-515` | `parentID: ""` (empty string, not null/absent) is a **root** in main (`s.ParentID == ""`); the port decodes it as `Some("")` and then fetches session `""` → `Invalid: invalid OpenCode session id`, failing `active_trees` for every attempt that tick. Anything that emits `"parentID":""` breaks the port's whole observation pass. |
| L | `client.go:404-422` | `client.mbt:499-517` | Cycle detection: main tracks visited ids and reports `parent cycle through X`; the port relies on the 64-level depth cap and reports `has a parent cycle` for both a cycle and an over-deep chain. |
| L | `client.go:786-798` `millis` | `client.mbt:353-358` | No range check on timestamps (main rejects `<0` and `>2^53`), so a bogus idle timestamp decodes instead of failing the read. |
| L | `client.go:740-752` | `client.mbt:427-433` | Port keeps only `idle_at` from the session time block; `created`/`updated`/`busy` are decoded nowhere. Main uses `BusyAt`/`UpdatedAt` in its post-prompt ordering checks and carries the idle timestamp under `time.idle` only (port also accepts a top-level `idleAt`). |
| L | `client.go:216-227` `ServerPID` | `client.mbt:340,362-374` | Covered by **W17**: port's `data_of` falls back to the whole object, so both `{"pid":n}` and `{"data":{"pid":n}}` are accepted; main rejects the wrapped form. |
| M | `client.go:232-259` `ProjectID` | `client.mbt:713-746` | No `filepath.Clean` on the requested directory (main cleans before querying *and* before comparing the resolved directory). A repo path with a trailing slash or `//` (which `repo add` stores literally in the port — S1) makes the exact-match check fail: `OpenCode resolved "/x", expected "/x/"`. Same omission in `locationGet`/`LocationForms`/`LocationPermissions`/`RunningShells` (main `client.go:458-463`). |
| M | `client.go:458-481` `locationGet` | `client.mbt:587-594` | Covered by **W15**, new detail: the port's catch is on `NotFound(_)` — i.e. *any* 404 — so an untagged 404 (unknown route, wrong base URL, proxy error page) is silently "no pending items" and a truly idle-looking tick. Main only accepts `_tag: LocationNotFoundError`. |
| M | `client.go:95-106` | `client.mbt:284-288` | Covered by **W15**, new detail: because every 404 becomes `NotFound`, `active_trees`' stale-entry skip (`client.go:378-383`) also swallows untagged 404s, and `observe.mbt:84-93` turns an untagged 404 into "session gone" → the attempt is settled/failed instead of the tick erroring. |
| M | `client.go:450-452,511-539` | `client.mbt:626-661` | `PendingPermission.Resources` does not exist in the port at all (`PendingPermission{id,session_id,action,message}`), so the client cannot deliver `main:660-664`'s `permission: bash rm -rf build`. Detail for **W4**. |
| H | `client.go:707-734` `MessageCreatedAt`, `680-705` `Inbox` | `client.mbt:691` (inbox exists, **no caller**); `MessageCreatedAt` **absent** | Covered by **W2**; new detail: the message-created lookup has no port equivalent, and `SessionInfo` carries no "delivered after prompt" timestamp, so main's `ranAfterPrompt` (`watcher.go:471`) and `s.IdleAt >= deliveredAt` ordering cannot be reproduced even with a fixed watcher. |
| L | `client.go:543-568` `RunningShells` | `client.mbt:666-687` | Port returns only the ids; `command`/`status`/`cwd` are dropped. No behavioural impact today (the watcher only needs "any shell"), so cosmetic. |
| L | `client.go:300-342` | `client.mbt:798-820` | Covered by **W13** (`from`), new detail: main `TrimSpace`s `projectID`/`name` **before** sending; the port only trims for the emptiness check and sends the raw value, so `"  gilir-1 "` reaches OpenCode with spaces (and becomes the directory slug). |
| M | `client.go:639-646` + `596-611` | `client.mbt:850-861` | Covered by **W8**; new detail: main returns a typed `sessionDirectoryError` so the watcher can distinguish "reused id from another directory" and print both paths (`watcher.go:742`). The port has no such type and never reads the returned directory at all. |

## discovery (`discover.go`)

| Sev | main | port | differs |
|---|---|---|---|
| H | `cmd/gilir/serve.go:50-58,105-116` | `serve.mbt:18` | NEW: `OPENCODE_PASSWORD` is **ignored unless `GILIR_OPENCODE_URL` is also set**. `discover()` uses `env_password` only inside the `Some(url)` arm (`client.mbt:151-153`); otherwise it runs the CLI and takes the password from it. Verified with a fake CLI that logs argv: `OPENCODE_PASSWORD=explicit` alone → main runs `service status` only and uses the explicit password; port runs `service status` **and** `service get password` and discards the explicit one. |
| H | `cmd/gilir/serve.go:52-57` | `client.mbt:151-153` | NEW: with `GILIR_OPENCODE_URL` set and no `OPENCODE_PASSWORD`, main still reads the managed password (`connector.resolveLocked` → `discovery.Password`, `connector.go:179-188`); the port sends **no `Authorization` header** (password `""`), so a password-protected server answers 401 for the life of the process. Verified: URL-only → main CLI calls `["service get password"]`, port CLI calls `[]`. |
| M | `discover.go:95-107` `runCLI` | `client.mbt:155,183` | No per-invocation timeout. Main wraps each `opencode` call in a 10 s context and reports `the opencode CLI did not respond in time`; the port calls `@process.collect_output` unbounded, so a wedged `opencode service status` blocks startup forever (verified: fake CLI that `sleep 30` still had the port serving/hanging after 12 s; main's own 10 s bound fires only for the child process it can kill). |
| M | `discover.go:152-167` `parseServicePassword` | `client.mbt:189-194` | Port takes the **whole trimmed output** as the password instead of requiring exactly one non-blank line. `opencode service get password` printing `first\nsecond` → main: error `printed unexpected output`; port: password `"first\nsecond"` (credential corruption, not a failure). |
| M | `discover.go:65-91` `exec` | `client.mbt:155-182` | Exit status is ignored for `service status` whenever stdout contains an `http…` line: port parses the URL first and never looks at `code`; main treats any non-zero exit as a failure and never parses stdout. A crashing CLI that prints a stale URL is trusted by the port. |
| M | `discover.go:128-148` `parseServiceStatus` | `client.mbt:137-145` | Parser is looser *and* stricter: port accepts any line merely starting `http://`/`https://` (no host required, e.g. `http://` alone) and rejects `HTTP://…` which main accepts (`url.Parse` lowercases the scheme). Stress rows: `""`, `"something else"`, `"127.0.0.1:9"` → main prints `unexpected output from opencode service status`; port prints `opencode service status failed (exit 0): …`. |
| M | `discover.go:181-192` `Describe` | absent | No actionable mapping for the three known failures. Main prints `OpenCode is not running: start it with "opencode service start"` / `cannot authenticate to OpenCode: …` / `OpenCode is not reachable: the service may not be running`; the port has no equivalent text anywhere (its `discover()` raises protocol errors that `serve.mbt:18` then swallows). |
| M | `cmd/gilir/serve.go:114-116` | `serve.mbt:18` | Discovery failure is **completely silent**: main prints `gilir: warning: <Describe>` on stderr at startup; the port `catch { _ => { url: "", password: "" } }` prints nothing and the listening line shows `OpenCode ` (empty). Verified for `stopped`, `exit-nonzero`, `two-line-password`, `blank-password`, `unknown-output`, `no-cli`. This is the startup half of **U5**/**W11**; the operator gets no diagnosis at all. |
| L | `discover.go:80-88` | `client.mbt:173-180` | Failure detail: main reports the **first stderr line** (else first stdout line, else `err.Error()`), truncated to 200 bytes. Port reports the whole stderr (or whole stdout) unbounded inside `opencode service status failed (exit N): …`, so multi-line advisories leak into the error. |
| L | `discover.go:76-79` | `client.mbt:157-161` | Missing-binary message: main `opencode: the opencode CLI is not installed: install OpenCode or set GILIR_OPENCODE_URL and OPENCODE_PASSWORD`; port drops the `opencode:` prefix and adds no reason (any `collect_output` failure — including permission denied — becomes "is not installed"). |
| L | `discover.go:14-16,144-146` | `client.mbt:168-170` | No sentinel for "service stopped": main returns `ErrServiceStopped` and every consumer can tell it apart (retry fast, distinct message); the port maps "stopped"/"not running" to a protocol `Conflict` with UI text baked in at the discovery layer. |

## connector (`connector.go`) — entire file

| Sev | main | port | differs |
|---|---|---|---|
| H | `connector.go:77-102` | `serve.mbt:18-19` | **W11**: client resolved exactly once at startup; no `stale`/retry, so a managed service started after Gilir is never picked up for the process lifetime (main re-resolves on the first failure, backing off 2 s → 10 s). |
| H | `connector.go:113-154` | absent | **W11**: no 401 refresh. Main re-reads the managed password on the first 401 and retries immediately; the port converts the 401 to a permanent "cannot authenticate" error string. |
| M | `connector.go:126-141` | absent | **W11**: the repeated-401 fallback (authFailures > 1 → back off instead of running the CLI twice per tick) has no equivalent; there is nothing to damage, but it is the reason a naive re-discovery fix must not simply retry every tick. |
| M | `connector.go:143-152` | absent | **W11**: transport failures never schedule a re-discovery; with overrides for both URL and password main deliberately does *not* re-discover (`connector.go:144-146`) — that distinction is lost. |
| M | `connector.go:156-166` | absent | **W11**: no `Redact`. Passwords discovered from the CLI are never scrubbed from log lines; main redacts every password it has seen (explicit and discovered, up to 8) wherever it prints an error. |
| M | `connector.go:213-226` | absent | **W11**: no secret ring (dedupe, keep the last 8) so no redaction of *previous* passwords after a rotation. |
| M | `connector.go:193-201` | absent | **W11**: no "new endpoint or password resets the retry cycle" logic; without it, a service that starts with a new password keeps the old backoff window. |
| L | `connector.go:53-71` | `serve.mbt:18-19` | Main validates an explicit URL at construction so a bad `GILIR_OPENCODE_URL` fails startup (`GILIR_OPENCODE_URL: …`, exit 1); the port cannot fail startup for a bad URL at all. See the H row in the transport table. |
| L | `connector.go:67-69` | absent | No "discovery is required when the URL or password is not set" guard: the port always has a `Discovery` struct (possibly `{url:"",password:""}`), so the configuration error is invisible. |

## serve wiring (`server/cli/serve.mbt`)

| Sev | main | port | differs |
|---|---|---|---|
| L | `cmd/gilir/serve.go:145-158,279` | `serve.mbt:47-49` | Startup line drops the web-UI note (`embedded web UI` / `web UI from <dir>` / `no web UI (<dir>/index.html not found)`); port prints only the database and hooks. |
| L | `cmd/gilir/serve.go:106-116` | `serve.mbt:18` | Main resolves the client *before* the store/lock so the first watcher tick reuses it and a stopped service is reported immediately; the port resolves before the store too, so ordering matches — but the error is discarded (row above), so the "reported immediately" half is gone. |

---

## Port-only behaviours (no main equivalent)

1. **`GET` requests carry `content-type: application/json` and `content-length: 0`** (`client.mbt:269-275`). Main sends neither on body-less requests. Observable on the wire; a strict proxy/firewall can reject a GET with `Content-Type`.
2. **`/api/info` is polled 2–3× per watcher tick** — `observe.mbt:138` ends every observation pass with `server_pid()`, and `watcher.mbt:37` + `:222` each call it again. Verified against the recording mock: `/api/info` arrives more often than `/api/session/active`. Main calls `ServerPID` once per tick.
3. **`data_of` accepts both wrapped and unwrapped objects** for every endpoint (`client.mbt:340-342`), so the port is tolerant of shapes main rejects. This hides schema drift instead of failing closed (W17 for `ServerPID`).
4. **`SessionInfo.directory` defaults to `""`** when the response has neither `directory` nor `location.directory`; every caller then treats `""` as a real worktree path (`observe.mbt:38` falls back to `repo_path`, but `client.link`/`project_id` see `""`). Main errors `missing session location`.
5. **`discover()` bakes UI copy into protocol errors** (`Conflict("OpenCode is not running: start it with …")`, `Internal("the opencode CLI is not installed: …")`), which `serve.mbt:18` then discards, so the text is unreachable from both the log and the dashboard.
6. **Port accepts a top-level `idleAt`** as an alternative to `time.idle` (`client.mbt:455-462`) "for older fixtures" — an undocumented second schema with no main counterpart.

## Wire capture (appendix, both binaries, same mock)

Bootstrap of one todo task, both servers against `mock.py` (records method, raw target, headers, body):

- main: `GET /api/location?location%5Bdirectory%5D=…`, `GET /api/worktree?projectID=prj_mock`, `POST /api/worktree {"projectID","name":"task-one","from":"<repo>"}`, `POST /api/session {"id","title":"Gilir task GILIR-1","location":{"directory":…}}`, `POST /api/session/<ses>/prompt`, then per tick `GET /api/info`, `/api/session/active`, `/api/session/<ses>`, `/api/session/<ses>/inbox`, `/api/session/<ses>/message/<msg>`.
- port: same paths and query encoding, but `POST /api/worktree` body is `{"projectID":"prj_mock","name":"GILIR-1"}` (no `from` — W13; name from task id — W17), `POST /api/session` title is the raw task title (`"Task one"`, not `Gilir task GILIR-1` — W17), the inbox/message lookups are absent (W2), and every request carries `content-type`/`content-length: 0`.
- Startup discovery with a fake `opencode` on PATH: both invoke exactly `service status` then `service get password`, with the divergences in the discovery table above.

## Totals

- Rows written: **55** (all gaps; PARITY rows omitted per instruction). H = 8, M = 30, L = 17.
- FUNCTIONS READ: `client.go` 37, `connector.go` 7, `discover.go` 11 (+ `serve.go` discovery wiring).
- NEW gaps: 14 (5 H, 6 M, 3 L) — the rest cite W2/W4/W8/W11/W13/W15/W16/W17/U5 with added detail.

## NEW gaps (one line each)

1. H — `discover.go:57` / `client.mbt:151-153`: `OPENCODE_PASSWORD` alone is ignored; the port uses the CLI password and discards the explicit override.
2. H — `connector.go:179-188` / `client.mbt:151-153`: `GILIR_OPENCODE_URL` without `OPENCODE_PASSWORD` sends no auth header (main reads the managed password) → permanent 401.
3. H — `client.go:112-189` / `client.mbt:207-209`: invalid `GILIR_OPENCODE_URL` (non-loopback, path, ftp, empty port) does not fail startup; main exits 1, port serves.
4. H — `cmd/gilir/serve.go:114-116` / `serve.mbt:18`: discovery failure is completely silent (no `gilir: warning:` line); the startup half of U5/W11.
5. H — `client.go:112-125` / `client.mbt:151-153`: `GILIR_OPENCODE_URL=""` means "empty override → error" in main but "unset → discover" in the port.
6. M — `discover.go:152-167` / `client.mbt:189-194`: multi-line `service get password` output is used verbatim as the password instead of erroring.
7. M — `discover.go:65-91` / `client.mbt:155-182`: exit status of `service status` ignored when stdout contains a URL.
8. M — `discover.go:95-107` / `client.mbt:155,183`: no timeout on the `opencode` CLI invocation (main: 10 s, actionable timeout message).
9. M — `client.go:754-771` / `client.mbt:436-470`: session validation dropped (`parentID` prefix, required `time`/`location`, `outcome` whitelist) → malformed sessions are accepted.
10. M — `client.go:417-422` / `client.mbt:509-515`: `"parentID":""` treated as a parent instead of the tree root → `active_trees` fails for the whole tick.
11. M — `client.go:236,251,463` / `client.mbt:713-746,585`: no `filepath.Clean` on location directories before querying/comparing → trailing-slash repo paths fail `project_id`.
12. M — `discover.go:181-192` / absent: no `Describe` mapping, so stopped / unauthorized / unreachable have no actionable text.
13. L — `client.go:845-848` / `client.mbt:269-275`: `content-type` + `content-length: 0` added to every GET (port-only).
14. L — `cmd/gilir/serve.go:279` / `serve.mbt:48`: startup line omits the web-UI note.
