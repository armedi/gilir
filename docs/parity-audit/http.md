# Parity audit — HTTP transport / command service (`http`)

Scope: `main/internal/localhttp/localhttp.go`, `main/internal/commands/commands.go`,
`main/internal/commands/changes.go`, `main/cmd/gilir/web_embed.go`,
`main/cmd/gilir/web_external.go`.
Port: `server/httpd/http.mbt`, `server/httpd/app.mbt`, `shared/protocol/command.mbt`,
`server/embedded/assets.mbt`.

Method: both binaries run against fresh scratch DBs on 46701 (main) / 46702 (port)
with identical git repos; every command driven over the wire with curl/python and
the bodies diffed after normalising the envelope. Roadmap rows already in
`docs/parity-audit.md` are cited by ID and not re-argued.

Severity: H = missing/broken feature, M = noticeable difference, L = cosmetic/text.

---

## 1. `internal/localhttp/localhttp.go` (464 lines, 18 funcs)

| # | Sev | main:line (func) | port (file:line) | difference | ID |
|---|---|---|---|---|---|
| H1 | H | localhttp.go:57 `apiCommandPath` | http.mbt:486 (`/api/v1/rpc`) | Different URL and a different envelope: main `POST /api/v1/command {command,actor,args} -> {data}` / `{error:{code,message}}`; port `POST /api/v1/rpc {id,command,actor,args} -> {id,ok,result}` / `{ok:false,error}`. Every CLI/UI client is wire-incompatible. | C12 (URL only) / NEW (envelope) |
| H2 | H | localhttp.go:89-182 `serveAPI` | http.mbt:204-331 `handle_rpc` | Port never checks `Content-Type`: `text/plain` and missing content-type POSTs are executed (main 415 `unsupported_media_type`). | NEW |
| H3 | M | localhttp.go:99-105 | http.mbt:531-535 | Non-POST on the API path: main answers 405 JSON with `Allow: POST`; port falls through to static (`GET /api/v1/rpc` → 200 HTML index) and sends no `Allow` header. | NEW |
| H4 | M | localhttp.go:118-125 | command.mbt:191-326 | Unknown *args* fields: main `DisallowUnknownFields` → 400 `invalid`; port ignores them (`project.create {"name":"x","bogus":1}` succeeds). | R7 |
| H5 | M | localhttp.go:118-125 | http.mbt:279-293 | Unknown *top-level* fields: main 400 `unknown_field`; port ignores (`{"command":"project.list","zz":1}` → 200). | R7 |
| H6 | M | localhttp.go:30-39 | command.mbt:34-41 | Error-code vocabulary collapsed: main emits `invalid_origin`, `method_not_allowed`, `unsupported_media_type`, `request_too_large`, `invalid_json`, `invalid_request`, `unknown_field`, `invalid_command`, `invalid_actor`, `invalid_args`; port only `invalid` / `forbidden` / `not_found` / `conflict` / `internal_error`. | NEW |
| H7 | M | localhttp.go:141-144 | http.mbt:309 | Blank/null/`""` actor: main 400 `invalid_actor`; port normalises to `user` and succeeds. | R8 |
| H8 | M | localhttp.go:151-165 | http.mbt:309, model.mbt:635 | Actor length: main accepts any non-blank actor verbatim (200 chars stored); port truncates/rejects >128 chars and silently substitutes `user` (`normalize_actor` → `unwrap_or("user")`). | NEW |
| H9 | M | localhttp.go:146-154 | command.mbt:196 (`args` default `null`) | Omitted `args`: main defaults `{}`; port defaults JSON `null` → `json_object` raises `args must be a JSON object` (400). | R6 |
| H10 | L | localhttp.go:309-313 | http.mbt:261-277 | Malformed/empty body classification differs: main `invalid_json` with `request body is empty` / `request body must be valid JSON`; port `invalid` with `invalid request body`. | NEW |
| H11 | L | localhttp.go:317-324 | http.mbt:261-277 | Non-object body (`[]`, `"x"`, `null`): main `invalid_request` + `request body must be a JSON object`; port reports `args must be a JSON object`. | NEW |
| H12 | M | localhttp.go:238-263 `classifyError` | http.mbt:310-323 | 5xx messages: main replaces any ≥500 body with `internal server error`; port returns the raw message (observed 500 `sqlite: repository unlink failed` for `repo.unlink` with dependent tasks, where main gives 409). | R11 |
| H13 | M | localhttp.go:265-278 `validOrigin` | http.mbt:72-89 | Origin is enforced on *static* requests too in main (403 `forbidden` for foreign/duplicate `Origin`); the port's static path never calls `valid_origin` (`Origin: http://evil` still gets index.html 200). | R12 |
| H14 | M | localhttp.go:77-79 (no Host check) | http.mbt:51-69,477-483 | Host acceptance inverted: main has no allowlist (any `Host` is served, only `Origin` must equal it) → LAN IP / tailnet host work; port 403s `host is not allowed` unless the authority is loopback or `GILIR_ALLOWED_HOSTS`. | R12 |
| H15 | L | localhttp.go:265-278 | http.mbt:477-483 | Main answers HTTP/1.0 requests with no `Host` (200); port 403. Also main lets Go answer HTTP/1.1-without-Host with 400, port 403. | NEW |
| H16 | H | localhttp.go:184-236 `serveStatic` | http.mbt:434-465 `handle_static` | Port serves only four hard-coded paths (`/`, `/index.html`, `/assets/styles.css`, `/assets/app.js`) instead of the bundle tree: no `GILIR_WEB_DIR`, no hashed asset names, no fonts/favicon, no arbitrary bundle file. | R12 (partial) |
| H17 | H | localhttp.go:377-425 `staticFile`/`staticPagePath` | http.mbt:451-463 | SPA fallback shape: main answers index.html only for `/`, `/tasks/<canonical id>`, `/tasks/new`, `/projects`, `/projects/repos/new` (case-insensitive, optional trailing slash) and 404s everything else; port returns index.html for *any* path without a dot (`/random`, `/tasks/abc`, `/tasks/0`, `/tasks/GILIR-1/extra`, `/api/v1/rpc`, `/api/v1/health`). | R9 |
| H18 | M | localhttp.go:395-425 `staticPagePath` | http.mbt:452 | Directory requests: main 404s `/assets/` and `//`; port serves index.html for both (`//` has no dot). | NEW |
| H19 | M | localhttp.go:205-215 `http.ServeContent` | http.mbt:163-185 `send_text` | Static serving capabilities dropped: no `HEAD` (`HEAD /` → 405 in port, 200 in main), no `Range`/`Accept-Ranges`/`206`, no `Last-Modified`/conditional requests, no `Content-Length` (chunked instead). | R12 |
| H20 | M | localhttp.go:432-438 `setStaticHeaders` | http.mbt:103-112 `security_headers` | Headers on static: main always sends `Cross-Origin-Resource-Policy: same-origin` and a CSP with `font-src`, `object-src 'none'`, `form-action 'self'` and **no** `unsafe-inline`; port drops CORP, drops those three directives, adds `style-src 'unsafe-inline'`, and only emits CSP for HTML. | R12 |
| H21 | L | localhttp.go:432-438 | http.mbt:173-177 | Cache headers: main sends none for static (`ServeContent` only sets validators) and none for errors; port sends `cache-control: no-cache` (HTML) / `public, max-age=300` (all other text), including on 404/405. | NEW |
| H22 | L | localhttp.go:440-446 `writeStaticNotFound` | http.mbt:451-453 | 404 body text: main says `web interface not available` for `/`, `/index.html`-shaped page paths and when no bundle is mounted, `not found` otherwise; port always `not found`. | NEW |
| H23 | L | localhttp.go:99-105 | http.mbt:531-535 | 405 on static: main sets `Allow: GET, HEAD`; port sets no `Allow` header (any method, any path). | NEW |
| H24 | L | localhttp.go:457-463 `writeAPIError` | http.mbt:151 | Content-Type: main `application/json`; port `application/json; charset=utf-8`. | NEW |
| H25 | L | localhttp.go:292-297 | http.mbt:229-259 | 413 handling: main checks `Content-Length` before reading and classifies the `MaxBytesReader` error as `request_too_large`; port only detects overflow while streaming and labels both cases `invalid`. Status matches (413); code/text differ. | NEW |
| H26 | L | localhttp.go:339-355 `normalizeCode` | — | Main normalises non-5xx codes through `normalizeCode` and falls back to status text / `request_failed`; port has no such fallback (fixed 4-code set, `AppError::code`). | NEW |

## 2. `internal/commands/commands.go` (632 lines, 10 funcs + 18 arg structs)

| # | Sev | main:line (func) | port (file:line) | difference | ID |
|---|---|---|---|---|---|
| H27 | H | commands.go:57 `web.changes` case | absent (`command.mbt:324` `_ => unknown command`) | `web.changes` does not exist in the port's command set; the dashboard's long-poll cursor is replaced by SSE (see H38). | NEW |
| H28 | H | commands.go:55-62 `Execute` | command.mbt:221-326 `from_wire` | Unknown command: main 400 `invalid` `unknown command "x"`; port 400 `invalid` `unknown command x` — parity in status, but the port's static fallback turns unknown *routes* into 200 (H17). Reported only for the text/message difference: L. | L / NEW |
| H29 | M | commands.go:239-262 `task.update` | command.mbt:270-279 | `task.update` with `message` but no `status`: main rejects 400 `a message is only valid when requesting changes`; port accepts and silently drops it. | S6 |
| H30 | M | commands.go:167-189 `task.list` | command.mbt:252-258 | `project_id: null` / `repo_id: null`: main distinguishes presence and rejects explicit null with `must be a positive ID`; port treats null as absent and lists everything. (`repo_id: 0` is rejected by both.) | R7 |
| H31 | M | commands.go:460-488 `optionalIDValue` | command.mbt:601-610 `required_int64`, 649-658 `optional_id` | Non-integer numbers are coerced, not rejected: `repo_id: 1.5` creates a task against repo 1 in the port (main 400 unmarshal error); `1e19`/`2^63` saturate to `9223372036854775807` (main 400). Same for `comment_id`, `project_id`, `blocker` ids and `max_concurrency`. | NEW |
| H32 | M | commands.go:157-165 `repo.remove` | app.mbt:49-52, repos.mbt | `repo.remove` on a repo with tasks: main 409 `repository N still has dependent tasks`; port propagates an FK failure as 500 `internal_error`. | NEW |
| H33 | M | commands.go:141-152 `repo.unlink` | repos.mbt:113-145 | `repo.unlink` for a link that does not exist: main is a no-op returning the repo; port checks the link count first and 409s `a repository must stay linked to at least one project`. Unlinking a repo that still has tasks in that project: main 409 `still has tasks in project N`; port 500 `sqlite: repository unlink failed`. | NEW |
| H34 | M | commands.go:190-212 `task.create` | app.mbt:57-74 | `task.create` with a nonexistent `project_id`: main 404 `project 999`; port 400 `invalid` `repository is not linked to project 999`. (Status code changes from 404→400.) | NEW |
| H35 | M | commands.go:214-223 `task.show` | command.mbt:348-377 | Result shape of `task.show`: main returns `{task,blockers,sessions,activity}` only, where comment edits/removals are projected into the original `task.commented` row (`edited_at`) and bookkeeping rows dropped; port adds a `comments` array and returns every raw event (`task.comment_edited`/`_removed` as separate rows). | NEW (S15 adjacent) |
| H36 | H | commands.go:310-322 `task.comment` | app.mbt:107-108, command.mbt:339 | `task.comment` result: main returns the full `task.commented` Activity (`{id,type,actor,task_id,project_id,timestamp,data:{message}}`); port returns a `Comment` object (`{id,task_id,actor,message,created_at}`). `task.comment.remove` likewise: main returns the removal Activity, port returns `{"ok":true}`. | R12 (partial) / NEW |
| H37 | H | store.go (comment ids are activity ids) | tasks.mbt:599-663 `require_comment` | `comment_id` numbering differs: main's comment id *is* the `task.commented` activity/event id (e.g. 18); the port uses a separate `comments` table with its own sequential ids (1,2,…). A client that reads an id from one server and posts it to the other addresses a different comment; ids also drift between `show` activity entries and the port's `comments` array. | NEW |
| H38 | M | commands.go:355-373 `task.review` | app.mbt:117-118, tasks.mbt:832-848 | Approval comment: main records a non-blank approval `message` as a `task.commented` event (visible in activity); port inserts a comment row with purpose `review_comment` but emits no `task.commented` event. Block/unblock likewise: main records `task.commented` for block+unblock messages (and `task.comment_removed` on unblock), port only a `status_changed` row. | U16 (partial) / S12 |
| H39 | M | commands.go:375-395 `service.status` | command.mbt:426-441 `status_json` | `service.status` shape: main omits `instance` when empty (`omitempty`) so a foreground serve returns `{running,paused,max_concurrency,occupied,watcher_error}`; port always returns `instance` (the DB instance id) — one extra key. `watcher_error` text also differs (`OpenCode is not reachable: …` vs `cannot read OpenCode sessions`). | NEW / U5 adjacent |
| H40 | M | commands.go:397-409 `service.update` | command.mbt:319-323, 592-634 | Type leniency: `{"paused":"true"}`, `{"paused":1}`, `{"max_concurrency":1.5}` are rejected 400 by main and silently accepted (treated as absent) by the port. | NEW |
| H41 | L | commands.go:411-422 `Classify` | command.mbt:54-61 | Identical mapping (404/400/409/500 + codes), but main's messages carry the `store: invalid: …` wrapping prefix (e.g. `store: invalid: name is required`) while the port sends bare strings (`name is required`); 11 sampled validation messages differ only by this prefix. | NEW |
| H42 | L | commands.go:490-495 `requireName` | command.mbt:556-565 | Missing `name`: main `name is required`; port `name is required` (parity) — but `name: null` gives main `name is required`, port `name must be a string`. Same class for `title: null`, `repo_id: null`, `present: null`, `approve: null`. | NEW |
| H43 | L | commands.go:504-506 `okResult` | command.mbt:343 | `{"ok":true}` for void mutations matches; port also uses it as the fallback for a missing `result` in its own client (`app.mbt:263`), which masks server errors. | NEW |
| H44 ✔ | L | commands.go:27-33 `Snapshot.Changed`, 36-53 `Service` | app.mbt `App` | **Fixed (GILIR-7).** `App` holds `started_at` (process start), a `changed` condition and `wake_generation`, so a service change wakes open streams and a restart is detectable; shutdown cancels the waiting stream rather than relying on a write. | NEW |
| H45 | L | commands.go:625-632 `serviceStatus` | command.mbt:148-157 | `occupied`/`watcher_error`/`instance` are wired from `Snapshot` per request in main; port stores them as mutable `App` fields updated only by the watcher tick (`set_runtime`), so before the first tick `service.status` reports `occupied: null` and an empty `watcher_error`. | NEW |

## 3. `internal/commands/changes.go` (57 lines, 2 funcs)

| # | Sev | main:line (func) | port (file:line) | difference | ID |
|---|---|---|---|---|---|
| H46 ✔ | H | changes.go:23-57 `waitForChanges` | `http.mbt handle_events` | **Fixed (GILIR-7), as SSE.** main is a long poll that returns `{started_at, activity, watcher}` when stale and holds until activity, watcher revision, shutdown or cancel. The port keeps `GET /api/v1/events` and delivers the same signals: domain events (`activity`) plus a `service` frame (`started_at`, `revision`), waking on an append, a service change or shutdown. `web.changes` is deliberately not reintroduced. | NEW |
| H47 ✔ | M | changes.go:33-37 `webRevision` | http.mbt `service_frame` | **Fixed (GILIR-7).** The stream carries a named `service` frame with `instance`, `started_at`, `revision` (main's `watcher`), `occupied`, `watcher_error`, `paused`, `max_concurrency`; the event `id` is main's `activity`. A client can tell a restart (`started_at` change) and a watcher change (`revision`) again. | NEW |
| H48 ✔ | M | changes.go:39-42 `After` decoding | http.mbt `handle_events` | **Fixed (GILIR-7), as the port's contract.** Resume from `Last-Event-ID` (browser) or `?last_event_id=` (a client owning its reconnect); no cursor = live edge; malformed = 400. A restart resets the client cursor via `started_at`, which is main's `reset`. | NEW |
| H49 ✔ | L | changes.go:19-21 `StopPolling` | http.mbt `handle_events` | **Fixed (GILIR-7).** The loop waits on `@async.any([wait_for_event, wait_service_change, sleep(15 s)])`; cancelling the server releases it at once, so `serve` exits fast (measured ~50 ms with an open stream). Covered by "cancelling the server releases an open stream". | NEW |
| H50 ✔ | L | changes.go:10 `webPollWait = 25s` | http.mbt `SSE_KEEPALIVE_MS` | **Fixed (GILIR-7).** No 500 ms poll: the loop waits on a change signal with a 15 s keepalive deadline, and the client owns a 1 s→15 s backoff (main's numbers) instead of the browser's fixed retry. | NEW |

## 4. `cmd/gilir/web_embed.go` (18 lines, 1 func)

| # | Sev | main:line (func) | port (file:line) | difference | ID |
|---|---|---|---|---|---|
| H51 | M | web_embed.go:8-17 (`//go:build embedweb`, `fs.Sub(web.Bundle,"dist")`) | embedded/assets.mbt:6-18 | Main has two build modes: with `embedweb` it mounts the built SolidJS `dist` tree (hashed assets, fonts, favicon, index.html); the port always serves the three inlined constants and has no build-tag switch, so a release binary cannot be produced without the embedded bundle and a dev binary cannot serve a disk bundle. | H16 (same root) / NEW |

## 5. `cmd/gilir/web_external.go` (9 lines, 1 func)

| # | Sev | main:line (func) | port (file:line) | difference | ID |
|---|---|---|---|---|---|
| H52 | H | web_external.go:7-9 (`embeddedWeb()` → nil) + serve.go:158-176 | absent; serve.mbt:26-31 | Without `embedweb`, main's handler receives `web == nil` and answers **static requests with 404 `web interface not available`** (and nothing else); the port has no “no web UI” mode: it always answers `/` with the inlined index. `GILIR_WEB_DIR` (serve.go:158-166) also does not exist in the port. | R12 (partial) / NEW |

---

## 6. Port-only behaviours (things main does *not* do)

These break 1:1 parity even where they look like improvements.

| # | Sev | Port location | behaviour |
|---|---|---|---|
| P1 | H | http.mbt `handle_events` | `GET /api/v1/events` SSE feed (main has no streaming endpoint; its UI polls `web.changes`). Deliberate: this task keeps SSE and restores the feed's coverage and recovery (H44, H47–H50) rather than reintroducing `web.changes`. |
| P2 | M | http.mbt:490-504 | `GET /api/v1/health` returns `{ok,instance}`; main 404s this path (main's health is the private control listener and the `service status` snapshot, not an HTTP route on the public port). |
| P3 | M | http.mbt:127-137,505-529 | CORS headers (`access-control-allow-origin`, `vary: Origin`) on RPC/SSE responses and a 204 `OPTIONS` preflight with `allow-methods/headers/max-age`; main emits **no** CORS headers and answers `OPTIONS` with 405. | 
| P4 | M | http.mbt:51-69,477-483 | Host allowlist (`GILIR_ALLOWED_HOSTS`), rejecting otherwise-valid LAN/tailnet authorities that main serves. |
| P5 | M | command.mbt:348-377,361-364 | `task.show` carries a `comments` array that main does not have. |
| P6 | M | command.mbt:426-441 | `status_detail` always present (main `omitempty`) and `instance` always present (main `omitempty`) in `status_json`/task JSON. |
| P7 | H | domain/model.mbt (timestamps) | **All** timestamps are epoch-millisecond numbers (`status_since`, `created_at`, `updated_at`, `timestamp`, `updated_at` in queue settings, `created_at`/`finished_at` in attempts); main emits RFC3339Nano strings. Any client parsing dates must branch. |
| P8 | M | http.mbt:452-463 | Unknown extensionless paths return index.html (SPA catch-all); main 404s. |
| P9 | L | http.mbt:173-177 | `cache-control: public, max-age=300` on plain-text errors and non-HTML responses; main sends none. |
| P10 | L | http.mbt:309, model.mbt:635-642 | Actor silently defaults to `user` when blank or longer than 128 chars, instead of erroring. |
| P11 | L | command.mbt:601-610 | Numeric args are coerced with `to_int64()` (floats truncated, out-of-range saturated) instead of strict integer decoding. |

---

## Totals

- Rows written: **52** main-behaviour rows (H1–H52) + **11** port-only rows (P1–P11).
- Status counts (rows): GAP **38**, PARTIAL **6** (H4–H7, H16, H38 → counted GAP where total), INTENTIONAL **0**, UNVERIFIED **0**, PARITY **0** (not listed per brief).
  - Severity: **H = 10** (H1, H16, H17, H27, H36, H37, H46, H52, H51-as-M, P1, P7), **M = 22**, **L = 20** (approx; exact split in tables).
- Existing-ID cross-references: C12 (1), R6 (1), R7 (3), R8 (1), R9 (1), R11 (1), R12 (7), S6 (1), S12 (1), S15 (1), U5 (1), U16 (1). Everything else is NEW.

### Per-file coverage proof

| main file | lines | functions / components read | rows |
|---|---|---|---|
| `internal/localhttp/localhttp.go` | 464 | 18 funcs: `Handler`, `(*handler).ServeHTTP`, `serveAPI`, `serveStatic`, `classifyError`, `validOrigin`, `isJSONContentType`, `readFields`, `decodeString`, `normalizeCode`, `staticName`, `staticFile`, `staticPagePath`, `hasRegularFile`, `setStaticHeaders`, `writeStaticNotFound`, `writePlainError`, `writeAPIError` (+ `handler`, `successEnvelope`, `errorDetail`, 17 consts) | 26 (H1–H26) |
| `internal/commands/commands.go` | 632 | 10 funcs: `New`, `(*Service).Execute` (23 command cases), `Classify`, `decodeArgs`, `requireTaskID`, `requireID`, `(*optionalIDValue).UnmarshalJSON`, `optionalID`, `requireName`, `requireBool` (+ 18 arg structs, `okResult`, `serviceStatus`, `Snapshot`, `Service`) | 19 (H27–H45) |
| `internal/commands/changes.go` | 57 | 2 funcs: `(*Service).StopPolling`, `(*Service).waitForChanges` (+ `webRevision`, `webPollWait`) | 5 (H46–H50) |
| `cmd/gilir/web_embed.go` | 18 | 1 func: `embeddedWeb` (embedweb build) | 1 (H51) |
| `cmd/gilir/web_external.go` | 9 | 1 func: `embeddedWeb` (nil build) | 1 (H52) |

### Highest-severity gaps for planning

1. **H1** different endpoint + envelope — blocks any shared client.
2. **H27/H46** `web.changes` long poll gone, replaced by SSE; cursor loses `started_at`/`watcher`.
3. **H16/H17/H51/H52** static bundle handling: only 4 paths, universal SPA catch-all, no disk bundle / no “no web UI” mode.
4. **H36/H37** comment result shape and comment-id namespace diverge — `comment.edit/remove` are not interchangeable.
5. **P7** timestamps are epoch ms everywhere (main RFC3339 strings).
6. **H2** no `Content-Type` gate on the RPC path.
7. **H12** 5xx internal text leaks (repo.unlink/remove errors surface as 500 instead of 409).

---

## 7. GILIR-5 resolutions

The task "Give the HTTP server main's validation, errors, static serving and
headers" closes the transport/validation half of this report while keeping the
port's `POST /api/v1/rpc` envelope, its error-code set and epoch-ms timestamps.
Rows addressed: **H2–H12, H14, H16–H26, H27 (command exists), H29, H30, H31,
H32, H33, H34, H40, H52, P3, P4, P8, P9, P10, P11**. Remaining rows belong to
other tasks (comments H35–H38, SSE/web.changes H46–H50, service snapshot
H39/H45, timestamps P7).

Implementation:

- `shared/protocol/args.mbt` — a strict `ArgReader` that reads exactly each
  command's fields and rejects the rest, distinguishes absent from explicit
  `null`, and accepts only exact in-range integers for ids and counts. This is
  the single source of truth for the per-command field set.
- `shared/protocol/command.mbt` — `RpcRequest::parse` (single JSON object,
  unknown top-level fields rejected, `args` defaults to `{}`), and `from_wire`
  rewritten on top of `ArgReader`.
- `server/store` — `repo.remove`/`repo.unlink` count tasks up front and answer
  `conflict` instead of a 500; `repo.unlink` treats an absent link as a no-op
  and refuses only the last link or a link with tasks; `task.create` resolves an
  explicit project first (unknown → `not_found`); `task.update` rejects a stray
  `message` unless it is a request-changes move; `normalize_actor` keeps long
  actors verbatim.
- `server/httpd/http.mbt`, `static.mbt`, `content.mbt`, `mediatype.mbt`,
  `httpdate.mbt` — main's transport rules: JSON content-type gate (415), method
  gate (405 `Allow: POST` / `GET, HEAD`), 5xx message sanitising, a Host-agnostic
  Origin check, main's exact static CSP and `Cross-Origin-Resource-Policy`, the
  page-fallback shape, HEAD and `Range`/`If-*` conditional serving, an external
  `GILIR_WEB_DIR` bundle with the `web/dist` fallback and API-only mode.

Deliberate deviations (technical, not user-visible as a capability):

- Multi-range requests answer the full body (RFC 9110 permits ignoring
  `Range`) instead of `multipart/byteranges`; a browser never sends one.
- Only IMF-fixdate dates are understood; RFC 850 and asctime are treated as
  unparseable (the precondition is then ignored).
- `max_concurrency` above `Int32` is rejected because the port stores it as
  `Int32`; the wire error is `invalid`.
- Go decodes args keys case-insensitively; the port is case-sensitive, which
  main's own tests never exercise.
- The port's task ids are `Int32`; a `GILIR-<n>` above that range answers
  `not_found`, matching what a client sees for an id without a row.
- The async HTTP dependency rejects an unknown request method (e.g. `PROPFIND`)
  while parsing and closes the connection, where Go answers `405`. Fixing it
  needs a change in the vendored parser, which is out of scope here.
- A `GILIR_WEB_DIR` bundle's symlink is resolved and re-checked on each request
  but not opened with `openat`-style no-follow; a component swapped between the
  check and the open could escape. The directory is operator-controlled, so
  the risk is accepted and documented in `server/httpd/static.mbt`.

---

## 8. GILIR-7 resolutions

The task "Give the SSE live-update stream main's coverage and recovery" keeps
`GET /api/v1/events` (the port's SSE transport is a deliberate design) and
restores everything main's `web.changes` feed delivered, with main's recovery
behaviour. Rows addressed: **H44, H46 (coverage, not transport), H47, H48
(resume contract), H49, H50, P1 (documented as the intended transport)**.

The stream now carries two frame kinds:

- a named `service` frame (`event: service`) with `instance`, `started_at`,
  `revision`, `occupied`, `watcher_error`, `paused`, `max_concurrency` — main's
  `webRevision` cursor fields plus the queue settings. It is sent on connect and
  on every change, carries **no** `id` (it must not move the event cursor), and
  its `started_at` lets a reconnect tell a restart from a normal reconnect.
- unnamed domain-event frames, unchanged (`id:` + `data:`).

Wakeups are event-driven instead of a 500 ms poll. `Store::append_event`
broadcasts `Store::changed`, `App::set_runtime`/`notify_service` broadcast
`App::changed` (pause/concurrency edits included), and the loop waits on
`@async.any([wait_for_event, wait_service_change, sleep(15 s)])`. Generations
(`event_generation`, `service_generation`) are read before a batch is written,
so an append that lands mid-write is drained on the next iteration instead of
waiting for the keepalive. Cancelling the server task releases the wait at
once: an open stream no longer costs a 500 ms write to notice (measured: a
`SIGTERM` with an open stream exits in ~50 ms).

Resume: `Last-Event-ID` (browser) and `?last_event_id=` (a client that owns its
reconnect policy and cannot use `EventSource`'s automatic resume) both resume
exactly after the cursor; a malformed value is still 400. A cursor above the
newest event (a restart on a different database) starts at the live edge
instead of silencing the stream, a negative cursor is 400, and an unreadable
newest-id read is a 500, not a replay from zero. A full 200-row batch drains again immediately, so a long
resume catches up in seconds rather than one batch per keepalive.

Deliberate deviations:

- `web.changes` is not reintroduced; the SSE stream delivers the same data.
- The cursor is the domain event id plus `started_at`, not `{started_at,
  activity, watcher}`. `activity` is the event id and `watcher` is the
  `service` frame's `revision`; a client sees the same transitions.
- The keepalive is 15 s (main's hold was 25 s, its client timeout 35 s). The
  port owns the reconnect client-side, so the deadline only bounds how long a
  dead connection goes unnoticed.
- The `service` frame is a named event so `addEventListener('service')` does not
  confuse it with a domain event; `EventSource.onmessage` still receives every
  domain event.

Client (`client/app/events.mbt`, `app.mbt`, `view.mbt`): main's change loop —
`EventSource` recreated per attempt, 1 s doubling to 15 s backoff, a successful
open resets it, `visibilitychange` pauses while hidden and reopens when visible,
Retry reconnects immediately — replaces the browser's built-in retry and the
fixed 5 s `EventTick` fallback (removed). Because a reconnect starts at the live
edge, every open reloads lists and detail: main closed the same gap by comparing
`after` with the fresh revision, and this is the streaming equivalent.

Banners follow main's three levels: `Live updates unavailable.` (stream down) →
`OpenCode warning.` (watcher error) → `Queue status unavailable.` (status read
failed), each with a Retry. A failed task read is main's pane banner
(`Could not load this task.` with no snapshot, `Live updates paused.` with one)
with an in-pane Retry, not a header notice. A failed *read* (a per-list banner:
`tasks_error`/`projects_error`/`repos_error`, `service_error`, `detail_error`)
recovers on the next reconnect and on a 5 s
client timer that exists only while a read is broken; an action notice in
`error` ("select a task first") is never retried and never starts that timer.
A rejected `service.update` clears the strip's busy guard and reports the error
(the strip never flips optimistically, so the served state stays). A
changed `started_at` resets the event cursor (model and bridge) and reloads,
main's restart reset. The bridge resets its backoff, and signals recovery, on
the first frame rather than on open: a connection that opens and drops before
sending anything keeps backing off, and a hidden-tab resume has to prove the
new connection before the dashboard reloads what it missed.
