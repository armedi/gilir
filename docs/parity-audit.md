# MoonBit port parity audit (vs `main` @ 82debe0)

Scope: every behavior of the Go server + SolidJS dashboard on `main` that the
MoonBit port lacks or changes. Intentional cuts are excluded: Windows, the npm
launcher, Go-era database migration, and the reduced release platform set.

**Design decisions (override findings below).** Parity means main's features,
behavior and UI: anything a user, an agent following `gilir skill`, or a
script using the CLI would notice. Technical details (internal structure,
data/wire/storage formats, ID schemes, error-code names, algorithms,
concurrency, libraries, unobservable constants) follow idiomatic MoonBit or
common convention instead of mirroring the Go code; findings that only name a
Go mechanism describe the result to achieve, not how. These stay as the port has them and are not
gaps: the typed RPC API at `POST /api/v1/rpc` with SSE live updates (findings
about `/api/v1/command`, its envelope and `web.changes` reduce to restoring
missing *capabilities* and validation); the port's fresh, idiomatic SQLite
schema, with Go-era databases still rejected; epoch-ms timestamps;
MoonBit-idiomatic names where only the name differs (e.g. release assets
`gilir-macos-arm64`, port env vars). Reviews use main's commands only
(`gilir approve`, `gilir request-changes`); the port-only `gilir review` and
`gilir changes` are removed. The fix tasks (GILIR-3 to GILIR-38) carry
these decisions.

`MAIN/` = `main` branch paths (read them with `git show main:<path>`; the
per-area reports in `docs/parity-audit/` write the same thing as `$S/main/` or
`MAIN/`). Other paths are in the `moonbit` branch. Line numbers were taken at
commit e6f9138 and drift as fixes land; search by function name if a line is off.
Severity: **H** = missing or broken, **M** = noticeably different, **L** = cosmetic.
Items marked ✔ were re-checked by hand. The rest come from the per-area audit
agents and cite code on both sides.

Test coverage: main has 304 Go test functions + 94 dashboard tests; the port has
112 tests. `server/watcher` has no tests at all.

**Resolved findings.** This snapshot records the baseline at `main` 82debe0.
Later fix tasks mark their own rows resolved in the sections below and in the
per-area reports; the row text stays as written to keep the history readable.
GILIR-22 resolved the `SemVer` findings: N48 (prerelease ordering is now by the
specification, not a plain string compare), V14 (leading zeros, empty
identifiers and illegal characters are rejected; build metadata is parsed and
printed; `is_pseudo`/`is_dirty`/`equal` exist; the core is a full `UInt64`),
and the `stamp_version.sh` half of N51 (it now accepts exactly what
`SemVer::parse` accepts, including build metadata, and rejects `01.2.3`).

GILIR-23 resolved the release, self-update and installer findings: V3
(eligibility gate before any network access), V4 (pin and rollback with a
`<version>` argument), V5 (installer options and environment variables), V12
(JSON result, per-install lock, on-disk re-check, strict SHA256SUMS parsing,
streamed 128 MiB-capped download, bounded smoke test, service-restart
reminder), V15 (installer tag addressing, stage-test-rename, symlink and
writability handling, `XDG_BIN_HOME`, Rosetta, shell-specific PATH hint), N49
(the build-stamp/`dev` split), N50 (symlink-target replacement and the
HTTPS-only default origin) and the `--proto`/`--retry`/`--connect-timeout` half
of N51. V13 stays intentional: the port keeps its own release layout and asset
names. See `docs/parity-audit/selfupdate.md`.

---

## Documentation status (GILIR-38)

`README.md`, `docs/architecture.md`, `AGENTS.md`, `skills/gilir/SKILL.md` and the
embedded agent manual (`gilir skill`) now describe the port as it behaves once
the restoration tasks land, and every command in the manual was run against a
port service built from those tasks to confirm it. The documents match `main`
wherever behavior matches `main`, and keep documenting the port's own design
(the `/api/v1/rpc` + `/api/v1/events` API, the fresh schema with Go-era
databases rejected, epoch-ms timestamps and the port's release asset names).

These documents are reconciled against `main`'s README and each restoring
task's own wording, and are intended to land after (or with) the blockers they
describe: GILIR-7, GILIR-10, GILIR-16, GILIR-17, GILIR-19, GILIR-20, GILIR-23
and GILIR-30. Until those are on `moonbit`, a statement below that depends on a
blocker describes that blocker's behavior, not the current `moonbit` tip.

Findings fixed by the documentation work:

- C1–C3, C5–C9, C11–C12 — the CLI section lists main's commands (`version`,
  `edit-comment`, `remove-comment`, `approve`, `request-changes`), global options,
  `--json` output and exit codes; the removed `review`/`changes`/`comment-edit`
  commands are gone from every document.
- N35 — the README no longer advertises `review`/`changes` or `--approve`.
- V2, V5, V12–V15, N49–N51 — install and `self-update` options (`--version`,
  `--dir`, `--check`, `--json`, pinning/rollback, eligibility and the
  `service restart` reminder), `GILIR_INSTALL`/`GILIR_INSTALL_DIR`,
  `GILIR_RELEASE_BASE`/`GILIR_RELEASE_ALLOW_HTTP`, and the port's release
  platforms and asset names.
- V1, V6, V10, N36–N39 — the service section documents `service restart`, the
  singleton record (`service.json`/`service.log`/`service.lock`), `db_path`, the
  host-local queue controls, and `GILIR_SERVICE_PORT`/`GILIR_SERVICE_DB`.
- R1–R5, R12, N47 — the hooks section documents `GILIR_HOOKS`, command/webhook
  hooks, `X-Gilir-Event-ID`/`GILIR_EVENT_ID`, `GILIR_ACTOR=hook:<name>`, the
  service's own `GILIR_URL`, password stripping, backoff and the fail-fast
  config load.
- R12 — remote access now documents `GILIR_WEB_DIR`, the Origin check and the
  loopback-only shutdown endpoint instead of `GILIR_ALLOWED_HOSTS` (which the
  static-serving work removes).

Findings left for their owning task (cross-area, not edited here):

- S19/D26/U26 and the per-area `web_*` cosmetic findings still track dashboard
  text and styling that the documentation summarizes rather than enumerates.
- The remaining open findings are the ones not yet moved to review; the tables
  above stay the source of truth for them.

---

## 1. Dashboard (`client/`) — biggest gap

| # | Sev | Finding | Main | Port |
|---|---|---|---|---|
| D1 | H ✔ | Block / Request changes can never succeed: `MessageChanged` is never emitted by any view; the only textarea emits `CommentChanged`. | `TaskDetailPane.jsx:465-538` | `client/app/app.mbt:157,765,794-867`, `view.mbt:951-956` |
| D2 | H ✔ | No URL routing: no `/tasks/GILIR-n`, `/tasks/new`, `/projects`, `/projects/repos/new`, 404 page; refresh/deep link/back-forward lost. | `router.js`, `shell.js`, `NotFoundPage.jsx` | `app.mbt:55-59` (in-memory `View`) |
| D3 | H ✔ | Add-repository form (first-run + Projects view) absent; no `repo.add` in client. | `AddRepoForm.jsx`, `QueuePage.jsx:14-36` | fixed: `client/app/manage.mbt`, `manage_view.mbt` (`add_repo_form`), first run in `view.mbt` (`queue_overview`) |
| D4 | H ✔ | Project/repo management absent: link/unlink/remove repo, rename/remove project, counts. | `ProjectsReposView.jsx` | fixed: `client/app/manage_view.mbt` (`projects_view`, `repo_row`, `project_row`) |
| D5 | H | Inspector panel absent: status/priority/repo selects, sessions list + OpenCode links, blocker add/remove. Detail decoder hard-codes `sessions: []`, `attempt: None`. | `TaskInspectorPanel.jsx` | `app.mbt:416,443` |
| D6 | H ✔ | Task delete (with confirm) absent. | `TaskDetailPane.jsx:718-785` | absent |
| D7 | H | Inline title editing absent. | `TaskDetailPane.jsx:254-312,648-692` | `view.mbt:829` |
| D8 | H | Comment edit/remove UI absent. | `ActivityFeed.jsx:190-440` | `view.mbt:715-747` |
| D9 | H ✔ | Filters reduced to status only (no project/repo/priority, no reset, inert “≡”). | `Filters.jsx` | `queue.mbt`, `view.mbt` (`queue_filters`) |
| D10 | H | New-task repo `<select>` has no bound value and `repo_text` starts empty → can't create with a single repo without changing the select. | `NewTaskPane.jsx:274-289` | `view.mbt:1102-1121`, `app.mbt:208,766-772` |
| D11 | H | New-task form lacks status/priority/project/preview; tasks default to backlog instead of todo. | `NewTaskPane.jsx:19-27,139-364` | `app.mbt:776-783` |
| D12 | H | Forms have no `on_submit` and buttons lack `type="button"` → native form submit/reload. | `NewTaskPane.jsx:191`, `TaskDetailPane.jsx:1036` | `view.mbt:932-1142` |
| D13 | H | Mobile layout broken: no `mobile-center-open`/back bars; CSS hides center panel <860px. | `App.jsx:177-182,851-860` | `view.mbt:1341-1343` |
| D14 | M ✔ | Task order within groups: main sorts priority → updated_at desc → id. | `utils.js:218-252` | `queue.mbt` (`compare_queue_tasks`) |
| D15 | M ✔ | Queue groups don't collapse (Done collapsed by default on main). | `TaskList.jsx:110-206` | `queue.mbt` (`group_collapsed`), `view.mbt` (`group_section`) |
| D16 | M | Empty/loading/error states (no repos, no matches + clear filters, Retry banners, “Task unavailable”, not-found) missing. | `TaskListPanel.jsx`, `TaskPage.jsx`, `App.jsx:551-561,815-849` | queue empty/loading/error and the filtered-empty center pane are done (`task_list_panel`, `queue_overview`); the task detail “Task unavailable”/Retry banner is still absent |
| D17 | M | New-task and per-task comment drafts not persisted/restored properly. | `drafts.js`, `NewTaskPane.jsx:63-123`, `TaskDetailPane.jsx:180-451` | `app.mbt:197-220,789-793,904` |
| D18 | M | Toast notices absent; watcher_error ignored (no warning banner). | `App.jsx:184-232`, `Header.jsx:176-181` | `app.mbt:355-383` |
| D19 | M | Header: no warning/unknown state, no “Add repository” CTA, no busy-disable. | `Header.jsx:80-117,259-261` | `view.mbt:1234-1337` |
| D20 | M | Review affordances: buttons not disabled until text; no “Move to in-review” for timeout_idle; no “Open in OpenCode” link; approve/unblock message dropped. | `TaskDetailPane.jsx:1009-1164` | `view.mbt:957-1015` |
| D21 | M | Activity feed: missing task.created/updated/dependency summaries, bookkeeping filter, empty state. | `ActivityFeed.jsx:34-186,451-454` | `view.mbt:646-712` |
| D22 | M | Keyboard shortcuts only on body editor (no comment ⌘↵/Esc, title, delete-confirm). | `TaskDetailPane.jsx:303-311,414-423,617-628` | `ffi.mbt:211-230` |
| D23 | M | Panel toggles, resizers, persisted widths absent. | `App.jsx:30-46,121-131,861-943` | absent |
| D24 | M ✔ | Raw inline HTML escaped instead of sanitized (DOMPurify) and rendered. **Fixed (GILIR-36):** `client/markdown/sanitize.mbt` re-serialises raw HTML through DOMPurify's html allowlist and per-tag content rules. | `markdown.js:8-31,207-214` | `sanitize.mbt` |
| D25 | M | Single global error shown in header/new-task form instead of per form. | `NewTaskPane.jsx:366-370` | `app.mbt:128-130` |
| D26 | L | Favicon/theme-color/color-scheme; `Intl.RelativeTimeFormat`; humanized event titles; `<ol>` + `actor · time`; repo shown even when same as project; mailto/relative links dropped; brand SVG icon. | various | various |

## 1b. Dashboard — side-by-side visual comparison

Method: built `main` (`pnpm build` + `go build -tags embedweb`) and the port
(`build_assets.sh` + native build). Ran both against identical seeded databases
and an unreachable OpenCode. Compared screenshots, DOM structure and text in
the in-app browser for: queue, task detail (todo / blocked / in-review / done),
body edit mode, new task, Projects & Repos, first run (empty DB) and paused
state. Mobile width could not be rendered (both servers send
`X-Frame-Options: DENY`), so D13 is verified from code only. Neither console
showed errors.

**Global look**

| # | Sev | Finding | Evidence |
|---|---|---|---|
| U1 | H | Web fonts never load. Main bundles Instrument Sans + JetBrains Mono (`main.jsx:1-2` fontsource imports); the port has the same `font-family` CSS but no `@font-face` and no font files, so everything falls back to the system font. Every screen looks different. | `document.fonts` loaded: main `[Instrument Sans Variable, JetBrains Mono Variable]`, port `[]` |
| U2 | H | All SVG icons are missing. Main has the brand “G” mark, panel toggles, group chevrons, filter icon, stepper −/+, close ×, Projects folder icon. The port shows an empty `brand-mark`, empty chevrons and the text glyphs `≡`, `−`, `+`, `×`. | DOM: main `span.brand-mark > svg`; port `span.brand-mark` (empty) |
| U3 | M | `<head>` differs: no favicon, `theme-color` or `color-scheme`. | main `index.html:6-9`; port `server/embedded/assets.mbt:7` |
| U4 | M | Sidebar width follows content (279 px with tasks, 367 px when empty). Main uses a fixed 312 px default that can be resized and persisted. No resizers or panel toggle buttons. | screenshots; main `.panel-resizer` ×2 absent in port |

**Header**

| # | Sev | Finding |
|---|---|---|
| U5 | H | Watcher errors are invisible. With OpenCode down, main shows the **Warning** state plus an amber “OpenCode warning … Retry” banner. The port shows **Running** even though `service.status` returns `watcher_error: "cannot read OpenCode sessions"`. |
| U6 | M | Unknown occupancy renders `0/1` (main `-/1` + sr-only “- of 1 dispatch slots in use”). Decrease isn't disabled at 1; no `title` tooltips. |
| U7 | M | No inspector toggle button at the header's right edge on task pages. |
| U8 | M ✔ | With no repositories, main's header CTA becomes “Add repository”; the port keeps “New task”. |
| U9 | M | No notices (e.g. “Queue paused” after pausing). |

**Queue sidebar**

| # | Sev | Finding |
|---|---|---|
| U10 | M ✔ | No “All projects” select (only status). Missing sr-only labels and the `aria-label="Queue filters"` region. |
| U11 | M ✔ | Rows show `alpha alpha` / `beta beta` (repo repeated after the project name of the same name). |
| U12 | M ✔ | Done group isn't collapsed by default; groups have no chevrons and can't collapse. |
| U13 | H ✔ | First run (no repos): main shows “No repositories connected” + Add repository in the sidebar and a “Connect your first repository” form in the center. The port showed “Queue is clear” and the generic “Dispatch queue” landing. |
| U14 | M | Clicking a task row while Projects & Repos is open highlights the row, but the center panel stays on Projects. The task never opens. |

**Task detail**

| # | Sev | Finding |
|---|---|---|
| U15 | H | Comments never show their text. Activity shows a bare “Comment” row because the client reads `data.message` (`client/app/view.mbt:716`) while the server sends `data.comment.message`. |
| U16 | H ✔ | Block messages aren't recorded as comments (main: `task.commented` + Remove button; port: only `task.status_changed`). Event counts differ (3 vs 2). |
| U17 | M | Blocked banner shows generic text (“This task is not dispatched until it is unblocked…”) instead of the block reason. There's also a stray “Blocked:” label. |
| U18 | M | “Created task” has no summary (main: “Todo, High priority”) because the port's `task.created` payload is `{task:{…}}`. Event rows show the actor instead of the time. |
| U19 | M | Title is a static `h2` (main: an `inline-title-trigger` button). No Delete button. Close uses the `×` glyph. |
| U20 | M | Composer hints and button states differ. Main shows a context hint (“Explain why it is blocked”, “Add a comment to request changes”) and disables Comment/Block/Request changes until there's text; the port always says “Markdown supported · ⌘↵ to comment” with every button enabled. Missing sr-only labels (“Add a comment”, “Block comment”, “Review comment”). |
| U21 | M | No inspector panel (Properties: Status/Priority/Repository; OpenCode sessions; Blockers + Add blocker). No mobile back bars (“← Queue”, “Inspector”). |
| U22 | L | Edit mode: main focuses the editor (focus ring) on open; the port doesn't. Missing `aria-label` on body/composer/stream sections; activity list is `<ul>` instead of `<ol>`. |

**New task**

| # | Sev | Finding |
|---|---|---|
| U23 | H | Only Title, Body and Repository fields. Missing Preview tab, “Project: alpha” line, Status (default Todo) and Priority (default Medium). The Write tab renders as a lone bordered button, not a segmented control. No “← Queue” mobile bar. |

**Projects & Repos**

| # | Sev | Finding |
|---|---|---|
| U24 | H ✔ | A different page. Main: subtitle “2 repositories · 2 projects”. A Repositories card first (description, Add repository, per-repo project chips with ×, “Link to project…” select + Link, Remove, hint). Then a Projects card (description, New project, “1 repo · 3 tasks”, Rename, Remove). Port: subtitle “Manage projects and their linked repositories”, Projects card first listing “ID 1”, then Repositories with “Projects 1”. Read-only, no buttons, no “← Back to queue”. |

## 2. Watcher / OpenCode (`server/watcher`, `server/opencode`)

| # | Sev | Finding | Main | Port |
|---|---|---|---|---|
| W1 | H ✔ | Dispatch prompt is a different document (no `gilir skill`, no `<task>`/`<changes_requested>`/`<unblock_note>` tags, no handoff pointer, no `--actor agent:<session>`). | `internal/watcher/prompt.go:14-44` | `server/watcher/watcher.mbt:373-415` |
| W2 | H ✔ | Inbox/message delivery not observed (`Client::inbox` unused) → a queued prompt looks quiet and times out after 15 min. | `watcher.go:396-475` | `opencode/client.mbt:691`, `observe.mbt:80-136` |
| W3 | H | Manual block of a dispatched task never closes its attempt → unblocking never re-queues. | `watcher.go:510-563`, `tasks.go:572-591,720-724` | `planner.mbt:199-251`, `tasks.mbt:496-550` |
| W4 | H | Pending input not scoped to the attempt's session tree; status detail (“Waiting on permission: …”) lost. | `watcher.go:635-673` | `observe.mbt:44-53`, `planner.mbt:237-242` |
| W5 | H | Vanished linked session is settled/timed out instead of failed. | `watcher.go:380-388` | `observe.mbt:84-93` |
| W6 | H | OpenCode server restart (pid change) not detected for linked attempts. | `watcher.go:488-493,704-713` | `watcher.mbt:95-110` |
| W7 | H ✔ | Any send error (incl. 503/lost response) abandons the attempt; main keeps it “uncertain” and retries with the same message id, failing only on definitive 4xx. | `watcher.go:277-303,780-798`, `queue.go:908-968` | `watcher/bootstrap.mbt` `Watcher::bootstrap`/`rejected`/`definitive`, `opencode/error.mbt` |
| W8 | H ✔ | Created session's directory not verified (pre-existing same-ID session elsewhere is accepted). | `client.go:639-646` | `server/opencode/client.mbt` `create_session` (`DirectoryMismatch`), `watcher/bootstrap.mbt` |
| W9 | H ✔ | Bootstrap not re-gated on queue pause / task leaving the run before prompting. | `watcher.go:757-779,921-972` | `watcher/bootstrap.mbt` `ready`, `store/attempts.mbt` `abandon_attempt_before_prompt` |
| W10 | H ✔ | No guard against prompting an already-running session. | `watcher.go:726-769` | `watcher/bootstrap.mbt` `running` (re-reads active trees before sending) |
| W11 | M | OpenCode discovery is one-shot at startup: no re-discovery, backoff, 401 refresh or password redaction. | `connector.go:77-166` | `serve.mbt:17-19` |
| W12 | M | Web-UI link uses padded std base64 and an uncanonicalized origin. | `client.go:158-213` | `client.mbt:37-70,233-242` |
| W13 | M ✔ | Worktree create omits `from: repo_path`. | `client.go:304-342` | `server/opencode/client.mbt` `create_worktree(from~)` |
| W14 | M ✔ | Recorded worktree reused without checking it still exists. | `watcher.go:810-825` | `watcher/bootstrap.mbt` `Watcher::worktree` (`@fs.kind`, restore hint) |
| W15 | M | All 404s treated as “empty”; loses tagged location/project errors. | `client.go:95-106,458-481` | `client.mbt:284-288,575-597` |
| W16 | M | No server-URL mismatch check, loopback check, no-redirect, 8 MiB cap, 30 s timeout. | `client.go:24-28,112-202` | `client.mbt:207-304` |
| W17 | L ✔ | Worktree name from task id rather than reserved title slug; session title is raw title vs `Gilir task <id>`; tick 500 ms vs 1 s; looser discovery parsing; `ServerPID` unwraps `data`. | `watcher.go:40,741,846-917` | `watcher.mbt` `TICK_INTERVAL_MS`, `bootstrap` session title; reserved title slug is GILIR-11 (`store/worktree_name.mbt`) |

## 3. Store / state machine (`server/store`, `shared/domain`)

| # | Sev | Finding | Main | Port |
|---|---|---|---|---|
| S1 | H ✔ | `repo add` stores the literal path: no symlink/absolute resolution, no `git rev-parse --show-toplevel`, non-git dirs accepted. | `repos.go:32,403-445` | `server/store/repos.mbt:16-30` |
| S2 | H ✔ | Projects with any repo link can't be deleted (FK RESTRICT); main removes links when repos stay linked elsewhere. | `projects.go:118-140` | `projects.mbt:103-125` |
| S3 | H | Human update/block/unblock don't settle open attempts (see W3). | `tasks.go:482-490,572-591,642-650,720-724` | `tasks.mbt:444-550` |
| S4 | H | No explanatory comment on WAIT_TIMEOUT (session, URL, how to resume). | `queue.go:1062-1107` | absent |
| S5 | M ✔ | `in-review → backlog` treated as request-changes (requires message). | `tasks.go:510-517` | `tasks.mbt:464-483` |
| S6 | M ✔ | Stray `message` on `task.update` silently ignored (main rejects). | `tasks.go:361-367` | `tasks.mbt:444-490` |
| S7 | M ✔ | Duplicate depend/undepend still logs events; no `updated_at` bump on real change. | `tasks.go:838-895` | `tasks.mbt:873-927` |
| S8 | M ✔ | No-op `service.update` still bumps `updated_at` + emits `queue.updated`. | `queue.go:48-51` | `store.mbt:679-710` |
| S9 | M | Dispatch tie-break “fewer blockers in review” dropped. | `queue.go:172-188` | `planner.mbt:261-267` |
| S10 | M | List orders differ (tasks by creation, projects/repos by id on main). | `tasks.go:1215`, `projects.go:153`, `repos.go:281` | `tasks.mbt:999-1006`, `projects.mbt:130`, `repos.mbt:229-234` |
| S11 | M ✔ | Repo change allowed after a worktree was recorded (main refuses). | `tasks.go:391-396` | `tasks.mbt:389-410` |
| S12 | M ✔ | Approval message dropped (main records a comment). | `tasks.go:1150-1161` | `tasks.mbt:832-834` |
| S13 | M | Duplicate `repo add` returns existing instead of Conflict; auto-project names not disambiguated (`parent/base`, `-2`). | `repos.go:46-65,366-401` | `repos.mbt:39-54,395-433` |
| S14 | M | `link_session` lacks validation/idempotency; duplicate emits event. | `queue.go:709-786` | `attempts.mbt:591-650` |
| S15 | M ✔ (project_id) | `task.created`/`task.updated` payloads differ (main: fields / `{old,new}` deltas; port: full task incl. body); activity `project_id` lost. The activity rows and hook feed keep `project_id`; payload deltas stay port-shaped. | `tasks.go:184-196,435-462` | `events.mbt:119-120`, `store.mbt:530-579` |
| S16 | M ✔ | `block` allowed from `blocked.timeout_*`. | `statemachine.go:191-283` | `status.mbt:832-898` |
| S17 | M ✔ | `--status todo` / `in-progress` on a task already in that superstate is no longer a no-op. | `tasks.go:506-509` | `tasks.mbt:447-462` |
| S18 | M | Hook cursor / activity paging not validated or clamped (default 100, max 1000). | `activity.go:19-110` | `store.mbt:530-626` |
| S19 | L | `auto_unblocked` reason; session state `linked` vs `active`; actor `scheduler` vs `system`; id formats; missing schema CHECKs and foreign-DB refusal; comment error codes and edit/remove projection on `show`; lost actionable error hints. | various | various |

## 4. CLI (`server/cli`)

| # | Sev | Finding | Main | Port |
|---|---|---|---|---|
| C1 | H ✔ | `gilir version` command missing (only `--version`). | `internal/cli/commands.go:491-496` | `server/cli/cli.mbt:259-535` |
| C2 | H ✔ | `edit-comment` / `remove-comment` renamed to `comment-edit` / `comment-remove`. | `commands.go:333-368` | `cli.mbt:476,496` |
| C3 | H | No per-command/group `--help`; `--json --help` not JSON; general help out of date. | `help.go:42-59` | `cli.mbt:647-709` |
| C4 | H | Human `show` page (header, blockers, worktree, sessions, activity) replaced by JSON dump. | `show.go` | `cli.mbt:398-404` |
| C5 | H | Default human output is pretty JSON instead of `ok` / key-sorted text. | `format.go:58-148` | `cli.mbt:231-237` |
| C6 | M | No flag/positional validation (unknown, duplicate, extra args, missing values all accepted). | `args.go`, `commands.go:549-577` | `cli.mbt:18-73` |
| C7 | M | Errors go to stdout, always exit 1 (main: stderr, exit 2 for usage, JSON envelope with `--json`). | `cli.go:26-90`, `format.go:29-36` | `server/cmd/main/main.mbt:9-13` |
| C8 | M | `-v`/`--version` hijacked anywhere (breaks `comment X -v`); `--version list` not an error. | `args.go:64-76`, `commands.go:516-527` | `cli.mbt:48-50,702-705` |
| C9 | M | Task IDs not validated/canonicalized client-side. | `commands.go:717-726` | `cli.mbt:398-463` |
| C10 | M | IDs sent as Double (precision loss > 2^53). | `commands.go:728-737` | `cli.mbt:253-256` |
| C11 | M | `block` / `request-changes` don't require a non-empty message locally. | `commands.go:591-623` | `cli.mbt:427-438,513-529` |
| C12 | L | Actor not trimmed; no-args prints help (main: error); `GILIR_URL` not validated; compact vs indented `--json`; `/api/v1/command` replaced by `/api/v1/rpc`. | various | various |

## 5. HTTP / RPC / hooks (`server/httpd`, `shared/protocol`, `server/hooks`)

| # | Sev | Finding | Main | Port |
|---|---|---|---|---|
| R1 | H ✔ | Hooks don't get `GILIR_ACTOR=hook:<name>` and the pump doesn't skip own events → a mutating hook loops on its own events. | `hooks/runner.go:188-190`, `deliver.go:76` | `server/hooks/hooks.mbt:114-124,272-295` |
| R2 | M | `X-Gilir-Event-ID` header and `GILIR_EVENT_ID` env missing (dedup handles). | `deliver.go:76,129` | `hooks.mbt:121-175` |
| R3 | M | Hooks delivered serially, no exponential backoff, failures not logged. | `runner.go:90-99,203-219` | `hooks.mbt:277-311` |
| R4 | M | Hook config validation (name regex, unknown fields, argv, URL scheme/host/credentials) missing. | `config.go:26,53-107` | `hooks.mbt:20-98` |
| R5 | M | Hook processes not in their own process group; descendants survive; no output caps. | `process_unix.go`, `deliver.go:19-55,139-143` | `hooks.mbt:177-258` |
| R6 | M ✔ | RPC without `args` rejected (main defaults `{}`). Fixed: a missing `args` member means `{}`. | `localhttp.go:146-154` | `protocol/args.mbt`, `command.mbt` |
| R7 | M ✔ | Unknown top-level/args fields ignored (main 400); `project_id:null` treated as absent. Fixed: a strict `ArgReader` rejects unknown top-level and per-command fields; an explicit `null`/`0`/negative id on `optionalIDValue` fields is invalid. | `commands.go:424-488` | `protocol/args.mbt`, `command.mbt` |
| R8 | M ✔ | Blank/long actor silently becomes `user` (main 400 `invalid_actor`). Fixed: a blank actor is a 400 `invalid`; a non-blank actor is kept verbatim (no 128-char cap). | `localhttp.go:137-144` | `command.mbt`, `domain/model.mbt` |
| R9 | M ✔ | SPA fallback serves index.html for any extensionless path (main 404s unknown routes). Fixed: only `/`, `/tasks/new`, `/projects`, `/projects/repos/new` and a canonical `/tasks/GILIR-<n>` answer the entry point; everything else 404s. | `localhttp.go:377-425` | `httpd/static.mbt` |
| R10 | M ✔ | CORS headers + 204 OPTIONS added (main: none, 405). Fixed: no CORS headers; `OPTIONS`/non-POST on the RPC path is 405 `Allow: POST`, and on static is 405 `Allow: GET, HEAD`. | `localhttp.go:41-100` | `httpd/http.mbt` |
| R11 | M ✔ | 5xx leaks internal error text (main: generic). Fixed: a 5xx always answers `internal server error`. | `localhttp.go:161-170,238-263` | `httpd/http.mbt` |
| R12 | L ✔ | No HEAD/Range/conditional static serving; weaker CSP, no CORP, no static Origin check; no `GILIR_WEB_DIR`; extra hook env stripping (`*TOKEN*` etc.); comment edit/remove responses differ; Host check requires `GILIR_ALLOWED_HOSTS` for tailnet setups. Static serving, headers, Host/Origin and `GILIR_WEB_DIR` are fixed in GILIR-5; the hook-env and comment-response parts belong to their own tasks. | various | various |

## 6. Service, serve, self-update, install

| # | Sev | Finding | Main | Port |
|---|---|---|---|---|
| V1 | H | `service start` not idempotent when settings match. | `cmd/gilir/service.go:319-336` | `server/cli/lifecycle.mbt:283-285` |
| V2 | H | `serve` prints startup line to stdout and accepts `--json`. | `serve.go:279-280`, `commands.go:393-399` | `serve.mbt:47-49` |
| V3 | H ✔ | Self-update has no eligibility gate (dev/dirty build, arch, symlink, non-regular, unwritable). | `selfupdate.go:141-253` | `updater.mbt:253-268` |
| V4 | H ✔ | `self-update <version>` ignored (no pinning/rollback). | `internal/cli/selfupdate.go:30-50` | `cli.mbt:531` |
| V5 | H ✔ | `install.sh` ignores `--version`/`--dir`/`--help`, `GILIR_INSTALL_DIR`, `GILIR_RELEASES_URL`. | `MAIN/install.sh:6-18,247-330` | `install.sh:13-15` |
| V6 | M | `service status/start` lack pid/host/port/url/db_path/started_at/log_path; `stop` doesn't report `stopped`. | `service.go:144-170,658-673` | `command.mbt:148-157`, `cli.mbt:637-644` |
| V7 | M | Service identity via `ps` matching current exe path (misses after upgrade/symlink) instead of instance token + control endpoint. | `service.go:214-218,632-655,737-791` | `lifecycle.mbt:127-155` |
| V8 | M | Readiness 5 s vs 60 s; no worker kill or log tail on failure; no DB-lock preflight. | `service.go:34,338-480` | `lifecycle.mbt:163-227` |
| V9 | M | Stop: 5 s then SIGKILL vs 30 s handshake; service.json not atomic/0600/versioned; worker not `setsid`/stdin-detached. | `service.go:128-274,366-375,482-539` | `lifecycle.mbt:5-249` |
| V10 | M | `service status` errors when `GILIR_URL` set and service stopped. | `service.go:604-627` | `cli.mbt:554-601` |
| V11 | M | Signals installed after startup work; `--host localhost` and unbracketed IPv6 broken; DB dir 0755 / file default mode, no symlink resolution. | `serve.go:99-166`, `main.go:162-184`, `service.go:80-119` | `serve.mbt:4-58,127-139`, `paths.mbt:29-45` |
| V12 | M ✔ | Self-update: no JSON result/hints/service-restart reminder; no lock; weak SHA256SUMS parsing (suffix match, no hex check); no 128 MiB cap/streaming; `--version` smoke test unbounded; replaces symlink not target. | `selfupdate.go`, `release.go:141-199` | `updater.mbt` |
| V13 | M | Release layout diverges: needs `VERSION` file, `GILIR_RELEASE_BASE` instead of `GILIR_RELEASES_URL`, `macos` vs `darwin` asset names. | `release.go:25-137` | `updater.mbt:5-84,241-260` |
| V14 | M | SemVer accepts leading zeros, no build metadata, no dirty/pseudo detection. | `internal/semver/semver.go` | `shared/domain/model.mbt:398-464` |
| V15 | M ✔ | `install.sh`: `GILIR_VERSION=0.4.0` builds `/download/0.4.0` (tags are `v…`); installs before smoke test, non-atomically; no XDG_BIN_HOME, Rosetta, digest fallback, shell-specific PATH hint. | `MAIN/install.sh` | `install.sh:36-75` |

## 7. Exhaustive source audit — new gaps

Method: 11 agents each read an assigned slice of `main`'s source in full,
function by function, using the code rather than tests or the README as the
spec. They compared it with the port by reading code and, for the riskier
items, by running both binaries. They also ran a mock OpenCode for the
watcher, and node + jsdom for Markdown. Every main source file was assigned.
Per-area reports with file:line evidence are in
[`docs/parity-audit/`](parity-audit/). Only new findings are listed below; the
per-area reports also add detail to the IDs above. ✔ = re-checked by hand.

### Data model and storage (structural)
| # | Sev | Finding |
|---|---|---|
| N1 | H ✔ | Two parallel append-only logs (`activity` + `events`) plus a writable `comments` table. Every mutation is written twice. Hooks and SSE read `events`, so hook cursors use `events.id`, not activity ids. Main has one activity log. (`server/store/schema.mbt`, `store.mbt:371,403`) |
| N2 | H ✔ | `backfill_comments()` runs on every `Store::open` (`store.mbt:61`). |
| N3 | H ✔ | No `user_version` check: an unrelated SQLite file is adopted and stamped with the Gilir schema (main refuses foreign DBs). |
| N4 | H | Comment ids are their own sequence, not activity ids. `task.comment` returns a `Comment`, not the activity record; remove returns `{ok:true}`. |
| N5 | H | Timestamps are epoch ms on the wire; main sends date strings. Any API consumer of main breaks. |
| N6 | H | Attempt ids are `att-<now>-<counter>-<task>` from an in-process counter (main: random 128-bit with collision retry). `database_id` is predictable too. |
| N7 | M | Schema drops the attempt `state`/`outcome` enum CHECKs, forces `synchronous=NORMAL`, seeds `updated_at=0`. Timestamps are stored as ints with no corrupt-value rejection, and constraint errors aren't told apart. |

### Dispatch, attempts and watcher
| # | Sev | Finding |
|---|---|---|
| N8 | H | Moving a settling / waiting.idle / timeout_idle task to in-review or done leaves its attempt `reserved` (main closes it `success`). The slot stays held. |
| N9 | H | A stale `succeeded`/`failed` from an earlier turn of the same session closes a freshly prompted attempt: no `idle_at >= delivered_at` check (`observe.mbt:97-104`, `planner.mbt:225-236`). |
| N10 | M ✔ | Crash recovery resumes every stranded `starting` attempt in one tick, even while paused. Main does one per tick, gated on the queue. Fixed: `watcher.mbt` pass 2 bootstraps at most one candidate per tick, only while unpaused and under `max_concurrency`. |
| N11 | H | Reservation picks the task outside the write transaction (`Reserve` takes a pre-chosen task), leaving a stale-read window. |
| N12 | H | Prompt claim is unconditional with no “claimed” result (not exactly-once). No release of the claim after a definite send failure. |
| N13 | H | Scheduler triggers bypass attempt-state checks and the scheduler-trigger whitelist, and use the store clock instead of `observedAt`. |
| N14 | H | `finish_attempt(failure)` doesn't fail the latest scheduler-owned task, and there's no latest-attempt check. |
| N15 | H | Sessions can be linked with a NULL worktree; blank attempt ids and relative worktree paths are accepted. Recording a worktree doesn't bump `updated_at`. |
| N16 | H | Worktree-name reservation (`store_meta`, existing-name adoption, `-2` suffixes, 48-char cap, legacy `gilir-<dbid>-<n>` names) is removed entirely. |
| N17 | M | `pending_input` is evaluated before `busy`, so a tree still working elsewhere is recorded as waiting on a person. |
| N18 | M | `CloseDeparted` accepts any departed status instead of the single observed one. Re-attach emits spurious `session.linked`, and one refusal aborts the batch. |
| N19 | M | Unreadable `/api/info` is swallowed (`pid=0`) and the tick still settles/closes attempts. Main fails the tick. |
| N20 | M ✔ | No occupancy revision/change detection. **Fixed by GILIR-7:** the initial state is `not yet polled`; a change to `occupied` or `watcher_error` advances the watcher revision and emits a `service` frame. |
| N21 | M ✔ | State machine: `in-progress.starting` + TREE_ACTIVE → `running` (main refuses). Quiet/settle/input/timeout triggers there are ignored rather than refused. `blocked.manual` had a default detail of `Blocked` while main's default table leaves it empty. |

### OpenCode connection
| # | Sev | Finding |
|---|---|---|
| N22 | H ✔ | `OPENCODE_PASSWORD` alone is ignored; the CLI password is always used (`client.mbt:148-197`). |
| N23 | H ✔ | `GILIR_OPENCODE_URL` without `OPENCODE_PASSWORD` sends no auth → permanent 401 (main asks the CLI for the password). |
| N24 | H | Invalid `GILIR_OPENCODE_URL` (non-loopback, path, ftp, `foo`) doesn't fail startup. Empty value means “discover” instead of an error. Discovery failure prints no warning. |
| N25 | M | `opencode` CLI calls have no timeout (main 10 s). Exit code is ignored when output contains a URL. Multi-line password output is used verbatim. No actionable stopped/unauthorized/unreachable messages. |
| N26 | M | Session validation dropped (parentID prefix, required time/location, outcome whitelist). `"parentID":""` is treated as a parent and fails the whole tick. |
| N27 | M | Location directories aren't cleaned, so trailing-slash repo paths break the project lookup. |

### CLI and process
| # | Sev | Finding |
|---|---|---|
| N28 | H | `GILIR_URL` with a trailing slash breaks every command (`//api/v1/rpc` → “invalid JSON”). |
| N29 | H | No Ctrl-C handling for ordinary commands (self-update staging can't unwind). |
| N30 | H | No `ResultError` path: e.g. `self-update --json` refusal should print the result on stdout and the reason on stderr with exit 1. |
| N31 | M | Task ids are Int32; ids > 2,147,483,647 rejected. |
| N32 | M | Relative `XDG_DATA_HOME` honoured verbatim (main requires absolute); relative `--db`/`GILIR_DB` not made absolute. |
| N33 | M | Command client: no proxy bypass, no 5 s dial / 60 s total timeout, follows redirects off-host. All response faults collapse to “invalid JSON”, and a 200 without `result` counts as success. |
| N34 | M | `--` handling, per-command flag/positional validation, error wording and exit codes all differ. Messages aren't trimmed, and an empty `--message` is forwarded. |
| N35 | M | Port-only CLI surface: `review`/`changes` commands, `--approve`/`--changes`, `-h`, `GILIR_SERVICE_PORT`/`GILIR_SERVICE_DB`. |

### Service
| # | Sev | Finding |
|---|---|---|
| N36 | H | `service.json` removal isn't instance-aware: a worker or `stop` deletes another instance's record. A forged record makes `stop` SIGTERM an unrelated `serve`. |
| N37 | M | `service.log` is block-buffered (empty while running), so live diagnosis and the startup log tail are lost. |
| N38 | M | The worker inherits client env (`GILIR_DB`, `GILIR_URL`, …) and no private `__service-worker` entry exists. Stale `service.json` is never cleaned by `status`. `stop` with no data dir creates one. |
| N39 | M | `service status` proxies to `GILIR_URL`, so a dev server is reported as the managed service. Public `GET /api/v1/health` is port-only. |

### HTTP and RPC
| # | Sev | Finding |
|---|---|---|
| N40 | H | No Content-Type gate: `text/plain` POSTs execute (main 415). |
| N41 | M | Error-code vocabulary collapsed from main's set to 5 codes. Floats truncated and huge ints saturated (`repo_id:1.5` creates a task). Unknown `project_id` on create → 400 (main 404). `repo.remove` with tasks → 500 (main 409). |
| N42 | M | `GET /api/v1/rpc` and directory or `//` paths return index.html. No `Allow` header on 405. Static responses get cache headers, and HTTP/1.0 requests without Host get 403. |
| N43 | M | `instance` and `status_detail` are always present (main omits them when empty). `paused:"true"`/`1` and `max_concurrency:1.5` are silently ignored. |

### Repos, projects and hooks
| # | Sev | Finding |
|---|---|---|
| N44 | H ✔ | Auto-created project on `repo add` emits no `project.created` event. |
| N45 | M ✔ | No-op operations still emit events: duplicate `repo link`, rename to the same name, unlink of an absent pair when >1 links. Unlinking an absent pair with one link fails with “must stay linked”. |
| N46 | M ◐ | Payload shapes differ: `project.renamed` now carries `{id, old, new}` (keeping `id`); dependency `{task_id,depends_on}` and `task.deleted` `{task_id}` stay port-shaped because they carry the same information. |
| N47 | M | Hooks: stdin is a temp file, not a pipe. No out-of-order event guard. The cursor is saved once at the end instead of after each event. Invalid config is detected only after the DB and lock are created. |

### Self-update, version, install
| # | Sev | Finding |
|---|---|---|
| N48 | H ✔ | SemVer prerelease comparison is a plain string compare (`model.mbt:451`): `1.2.3-beta` sorts newer than `1.2.3-rc`. Numeric parts use Int32 subtraction (overflow), and Compare isn't normalised to -1/0/1. |
| N49 | M ✔ | No build-stamp/`dev` resolution: a local build reports `0.5.0` and looks like a release. Unparsable VERSION falls back to `0.0.0`, so “update available”. |
| N50 | M ✔ | Self-update renames over a symlink, with no regular-file/writability preflight (`--check` says “available”, then fails). Default GitHub origin isn't canonicalised to HTTPS-only. |
| N51 | M ✔ | `install.sh`: no `--proto =https --proto-redir =https`, `--retry` or `--connect-timeout`. `stamp_version.sh` accepts `01.2.3` and rejects `+build`. |

### Dashboard (beyond D/U items)
| # | Sev | Finding |
|---|---|---|
| N52 | H | Missing task / `not_found` / `invalid` → no “Task not found”; no stale-response guard, so an old response can overwrite a newer one. |
| N53 | M | Dashboard actor is `web` (main `user`), so CLI and dashboard comments have different owners and can't be edited across. |
| N54 | M | Dependency activity never shows its blocker (client reads `blocker_id|depends_on_id|id`, server sends `depends_on`). The comment payload is `{comment:{message}}`, which is the U15 root cause. |
| N55 | M | Approve and unblock messages are dropped by the client. |
| N56 | M | A late poll drops the whole detail snapshot, freezing activity and blockers. |
| N57 | M | No request timeout/abort/supersede (main 15 s) and no network vs timeout error classification. Non-JSON error bodies aren't handled. |
| N58 | M ✔ | Unknown status/priority hides the task row (main: neutral tone). Invalid timestamps render as 1970 (main `-`). Rows are replaced on every poll (no row-identity merge). |
| N59 | M | Draft storage keys and shapes differ from main (`gilir.draft.v2.task-body.GILIR-n` vs `gilir:draft:v2:task-body:<id>`). No new-task, add-repo, new-project or comment drafts, and corrupt drafts aren't detected. |
| N60 | M ✔ | Markdown: pipe tables without a leading pipe render as a paragraph, alignment is lost, and the `div.md-table` wrapper has no CSS. Relative/`mailto:`/protocol-relative/`data:` links are dropped and `title` is lost. Checkbox offset collection can't fail, so the fail-closed guarantee is gone. **Fixed (GILIR-36):** `table.mbt`/`run.mbt` redetect GFM tables from the run's source lines, `inline.mbt` restores main's link policy and titles, `tasks.mbt` fails closed. |
| N61 | L | Activity titles, id truncation, `system` fallback, copy-button timing and focus restore, list `start=`, quote escaping, `#root` vs `#app`, missing ids/labels/aria wiring. See the `web_*` reports. **Markdown half fixed (GILIR-36):** copy timing/announcement/liveness/focus restore and list `start=`, quote escaping. |

### Tooling
| # | Sev | Finding |
|---|---|---|
| N62 | L | No dashboard dev server: main has Vite on :5173 with an `/api` proxy and origin rewrite (`web/vite.config.js`). |

---

## Suggested order of work

1. **Broken core flows:** D1, D10, D12, D13, W3/S3, R1, W2, W7.
2. **Missing dashboard features:** D2–D9, D11 (routing, repo onboarding, inspector, delete, edit, filters).
3. **Watcher correctness:** W4–W10, then W11–W16.
4. **CLI contract:** C1–C7, V2, V1.
5. **Store semantics:** S1, S2, S4, then S5–S18.
6. **Release/update/install:** V3–V5, V12–V15.
7. Port the main test suites (tests double as the parity checklist).
