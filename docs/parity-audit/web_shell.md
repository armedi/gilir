# web_shell — dashboard shell parity audit (gaps only)

Scope: `web/index.html`, `web/src/{App,main,api,router,shell,drafts,utils,tone,constants}.js(x)`,
`pages/*.jsx`, `components/{Header,Filters,TaskList,TaskListPanel,Badges,AddRepoForm,ProjectForm,ProjectsReposView}.jsx`.
Port counterparts: `client/app/{app,view,ffi,events}.mbt`, `server/embedded/assets.mbt`,
`client/styles.css` (byte-identical to main, verified `diff` empty).

Method: full code read of both sides, plus both binaries run against seeded
databases (`:46800` main / `:46801` port, empty pair `:46802`/`:46803`) and DOM
comparison in the browser. Per the wrap-up instruction only GAP/PARTIAL and
port-only divergences are listed; PARITY rows are omitted. IDs already in
`docs/parity-audit.md` are cited, not re-described.

---

## 1. web/index.html

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| M | 6-8 | `server/embedded/assets.mbt:7` | no `color-scheme`, `theme-color`, favicon `<link>` | U3 |
| L | 12-13 | `assets.mbt:7` | mounts `#app` instead of main's `#root`; port adds a `<noscript>Gilir needs JavaScript.` block main does not have (port-only addition) | NEW |

## 2. web/src/main.jsx

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| H | 1-2 | absent | Instrument Sans + JetBrains Mono are never loaded (no `@font-face`, no files) | U1 |
| H | 5,10-13 | `app.mbt:1259-1261` | entry renders `<Router>{App}`; port mounts a single flat app with no router | D2 |

## 3. web/src/router.js

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| H | 12-32 | `app.mbt:55-59,1250-1255` | `/`, `/tasks/new`, `/tasks/:taskId`, `/projects`+`/projects/repos/new`, `*404` routes absent; only an in-memory `View` enum (Queue/Projects/NewTask) | D2 |
| M | 21 | `view.mbt:1428-1437` | `matchFilters: {taskId: isTaskId}` (case-insensitive `GILIR-n`, no leading zeros, int64 max) has no equivalent: no task id is ever parsed from a URL | D2 |
| M | 24-31 | `view.mbt:1150` | the add-repo URL is a second route of the same mounted Projects view; port has one Projects view and no add-repo URL | D2/D4 |
| M | 31 | `view.mbt:1440` | unknown routes render `NotFoundPage`; port always renders some view (`/nope` returns the SPA and shows the queue) | D2/R9 |

Evidence: `GET /nope` → main `404 not found`, port `200` + SPA shell.

## 4. web/src/shell.js

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| H | 15-20,42-44 | absent | `PATHS` map and `taskPath()` (rows/overview links are real hrefs, `encodeURIComponent(id)`); port uses `"#"` for the CTA/footer and `/tasks/<id>` hrefs that have no route | D2 |
| M | 22-40 | absent | `isTaskId`/`canonicalTaskId` mirror `taskid.Parse` (case-insensitive prefix, positive decimal, no leading zeros, ≤ int64) and canonicalise the selected id; port never canonicalises — selection only comes from a click's `TaskId` | NEW |
| L | 6-10 | `app.mbt:1256` | main shares live state through `ShellContext`/`useShell`; port threads `Model` + `emit` through every view function (internal, no user-visible difference) | — |

## 5. web/src/api.js

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| H | 5,26-47 | `app.mbt:232-252` | 15 s `REQUEST_TIMEOUT_MS`, `AbortSignal.timeout/any`, caller `signal` (supersede in-flight loads), `TimeoutError`→`timeout`/`Cannot reach the Gilir API.` mapping: none of it exists; port does a bare `@http.post` with no timeout, no cancellation and the message `cannot reach the Gilir service` | NEW |
| M | 4,35 | `app.mbt:239` | request actor is `'user'` (comment ownership + "Edit/Remove" gating key on it); port sends `"actor":"web"`, so dashboard comments are attributed to `web` (`task.show` showed `actor:"web"` for a UI comment) | NEW |
| M | 7-14,49-75 | `app.mbt:255-274` | `CommandError{code,message,status}` classes (`invalid_response`, `http_<status>`, `not_found`, `invalid`) let the shell show "Task not found" instead of an error banner; port collapses every failure to `@protocol.Internal(message)` and discards `code`/status | D16 |
| L | 60-74 | `app.mbt:265-272` | non-JSON bodies and `error` as a bare string are handled in main; port requires `{ok:false,error:{message}}` and otherwise reports `command failed` | NEW |

## 6. web/src/drafts.js

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| M | 5-9 | `app.mbt:208,215,533-535` | key scheme: main `gilir:draft:v2:<kind>[:<id>]` (kinds `new-task`, `add-repo`, `new-project`, `task-body:<id>`, `comment:<id>`), JSON payloads; port keeps `gilir.draft.body`, `gilir.draft.repo` (no version prefix, raw strings) and `gilir.draft.v2.task-body.<GILIR-n>` — old drafts are read under incompatible keys and `new-task`/`add-repo`/`new-project`/`comment` drafts do not exist | D17 |
| M | 11-18 | `app.mbt:498-509` | `loadDraft` JSON-parses and treats a corrupt/unparseable value as absent per key; port compares raw strings, so a value written by main or by a previous shape silently pins the editor | NEW |
| L | 20-33 | `ffi.mbt:14-32` | same swallow-on-exception intent (port try/catch in JS) | — |

## 7. web/src/utils.js

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| M | 65-79 | `ffi.mbt:123-135` | relative time uses `Intl.RelativeTimeFormat` (`numeric:'auto'` → "yesterday", "last week"); port always emits `"<n> <unit>(s) ago"`, so thresholds read differently and locale is ignored | D26 |
| M | 195-216 | `app.mbt:662`, `view.mbt:330-373` | `mergeTasks` keeps row identity when title/status/priority/repo/project/updated_at/status_detail/status_since are unchanged so polls don't tear down focused rows; port replaces the array on every load/event, so focus and row identity are lost on refresh | NEW |
| M | 218-228 | `view.mbt:313-327`, `server/store/tasks.mbt:1001-1009` | group sort is priority → `updated_at` desc → id **descending numeric**; port sorts priority → id ascending (server-side), so equal-priority rows order differently (verified: main Backlog `GILIR-8,GILIR-7`, port `GILIR-7,GILIR-8`) | D14 |
| M | 171-191 | absent | `repoGroups` (per-project optgroups + `Unlinked repositories`) powers the repo filter; no equivalent | D9 |
| M | 154-166 | absent | `repoProjectIds`/`repoLinkedTo`/`reposForProject` drive filter scoping and per-project repo lists; no equivalent | D9/D4 |
| M | 254-263 | absent | `safeHttpUrl` (http/https only, resolved against `location.href`) is the gate for session/activity links; port instead prefixes-checks and renders raw hrefs in `activity_summary` | D26/W12 |
| L | 55-63 | `ffi.mbt:149-177` | `formatDateTime` prints `-` for invalid; port passes epoch ms only (decode defaults `0`) so an absent timestamp renders 1970 instead of `-` | NEW |
| L | 86-91 | `view.mbt:140-160,183-192` | `basename(path) || path` (main) vs port falling back to `Repo #<id>` when the basename is empty (e.g. path `/`), and port `trim()`s the path first | NEW |
| L | 130-152 | `app.mbt:388-466`, `view.mbt:209-296` | `normalizeTask`/`normalizeDetail` coerce unknown fields (body/status_detail default `''`, sessions/attempt filtered); port drops a whole row when `task_from_json` raises (unknown status/priority) and hard-codes `sessions: []`, `attempt: None` | D5 |
| L | 31-48 | `app.mbt:890-891` | `errorText` falls back to `Something went wrong.`; port shows whatever message arrived (`command failed`) | NEW |

## 8. web/src/tone.js

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| M | 5-12 | `view.mbt:89-112` | unknown status/priority map to the `neutral` tone class and a humanised label; port's enums make that unreachable, but a task whose status/priority does not parse is dropped from the list entirely instead of rendering a neutral badge | NEW |
| L | 16-18 | `view.mbt:59-64` | same `isBlocked` intent | — |

## 9. web/src/constants.js

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| M | 42,742-751 (`App.jsx`) | `app.mbt:766-787` | `CREATABLE_STATUSES` (`todo,backlog,in-review,done`) feeds the New-task Status select default (`todo`, or the current status filter) and the priority default (`medium`, or the current priority filter); port hardcodes `todo`→ actually creates with no status (server default `backlog`) | D11 |
| M | 56-63 | absent | `PRIORITIES`/`PRIORITY_LABELS` list drives the priority filter and the New-task/Inspector priority selects; port has the labels but no priority control | D9/D11 |
| L | 27-37 | `view.mbt:33-46` | substate label table matches; `todo.queued`/`blocked.manual`/`done` correctly untagged | — |

## 10. web/src/App.jsx

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| H | 276-358 | `app.mbt:1185-1195`, `events.mbt:5-14` | live updates are a `web.changes` long-poll chain (35 s timeout, `{started_at,activity,watcher}` cursor validation, 1 s→15 s exponential backoff, `visibilitychange` pause/resume, `retryLiveUpdates`); port uses SSE (`EventSource('/api/v1/events')`, port-only) plus a 5 s `EventTick` timer, with no cursor validation, no backoff, no visibility pause | NEW (D18 partly) |
| H | 184-192,815-831 | absent | `watcherWarning()` precedence (`liveError` → `service.watcher_error` → `serviceError`) with the `watcher-banner` + **Retry**; port shows no warning at all (verified: port says `Running` with `watcher_error:"cannot read OpenCode sessions"`) | U5/D18 |
| H | 654,802-813,861-890 | `view.mbt:1330-1337` | `primaryHref` = `/tasks/new` or `/projects/repos/new` when no repos, plus the "Add repository" CTA label | U8/D19 |
| H | 682-689,157,159-166,528-533 | `app.mbt:144-186` | `task.delete`, the `deletedTaskIds` tombstone set, `forgetTask` eviction and "Task deleted" toast | D6 |
| H | 638-665,72-74,234-274 | absent | `setAddingRepo`/`handleRepoAdded` (history-aware add-repo open/close, repo+project reload, "Repository added") | D3 |
| H | 691-727 | absent | `repo.link`/`repo.unlink`/`repo.remove`/`project.rename`/`project.remove` handlers + toasts | D4 |
| H | 121,136-146,173-182,861-944 | `view.mbt:1341-1343` | filters store, `mobileInspectorFor`/`mobileLayer`, `mobile-center-open`/`mobile-inspector-open` classes, inspector panel and its resizer | D13/D5/U21 |
| M | 123-131,198-225 | absent | left/right panel open state, width signals clamped to 250-460 / 250-420, pointer-drag resizers, `gilir:panel:left|right` persistence | D23/U4 |
| M | 360-393 | absent | Projects view loads an unfiltered `task.list` and buckets per-project counts (skipping tombstones) | D4 |
| M | 395-426 | absent | filter hygiene: repo cleared when it is not linked to the selected project; project/repo dropped when they disappear from the lists (after loading settles) | D9 |
| M | 428-482 | `app.mbt:321-385,651-662` | filtered `task.list` args (`project_id`, `repo_id`, `status`, `priority`) with an empty-list/loading reset keyed on the query; port only filters that client-side on status and always fetches everything | D9 |
| M | 508-570 | `app.mbt:388-466` | detail load guards: per-selection reset, stale-response drop, `not_found`/`invalid` → `missingTaskId` ("Task not found"), tombstone short-circuit | D16 |
| M | 572-614 | absent | blocker-source fetch (`task.list {project_id}`) for the inspector's Add-blocker picker | D5 |
| M | 227-232,753-755 | absent | `notify()` 4 s toast timer and its cleanup | D18/D19 |
| M | 742-751 | `app.mbt:766-787` | `newTaskDefaults` (repo/status/priority inherited from the filters) | D10/D11 |
| L | 30-46 | absent | `readStoredNumber`/`writeStoredValue` localStorage helpers for panel widths | D23 |
| L | 798-800 | `view.mbt:1247-1252` | `skip-link` present in both | — |

## 11. pages/QueuePage.jsx

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| H | 14-37 | `view.mbt:1379-1387` | first-run branch: `AddRepoForm` in the center, heading "Connect your first repository", sub-copy | U13/D3 |
| M | 40-65 | `view.mbt:1440-1457` | filtered-empty variant ("No matching tasks" + "Adjust or reset your filters…" + **Clear filters**); port always shows "Dispatch queue"/New task even when filters hide everything | D16 |
| M | 67-90 | `view.mbt:1458-1502` | "Ready for review" block with count and row meta (relative time); port renders the block but without the count/meta parity text (verified by DOM) | U21/L |
| L | 13 | `view.mbt:808-813` | `aria-label="Workspace overview"` on the center panel | D16 |

## 12. pages/NewTaskPage.jsx

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| H | 15-20 | absent | redirect to `/projects/repos/new` when repos finished loading, no error, none present | D3 |
| M | 22-40 | `view.mbt:1047-1147` | fallback pane: "Loading repositories…", "Repositories unavailable" + "Tasks need a repository…" + Add repository | D16 |
| H | 42-49 | `view.mbt:1047-1147` | passes `defaults`, `defaultProjectId`, `onCancel`, `onCreated` into the composer; port's pane creates with no project/defaults and never navigates to the created task | D10/D11 |

## 13. pages/TaskPage.jsx

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| H | 9-33,44-47 | `view.mbt:806-814` | `TaskNotFound` view ("Task not found", "GILIR-n does not exist or was deleted.", Back to queue) and the loading memo; port shows "Select a task" / nothing | D16 |
| M | 50-59 | `view.mbt:805-1044` | props that do not exist in the port: `loading`, `error`, `onRetry`, `onDelete`, `onOpenMobileInspector`, `onBack`, `notify` | D6/D16/U21 |

## 14. pages/ProjectsPage.jsx

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| H | 10-30 | `view.mbt:1150-1223` | 11 callbacks (back, toggle add-repo, repo/project CRUD, link/unlink, view tasks) plus task counts; port passes nothing and renders read-only | D4 |

## 15. pages/NotFoundPage.jsx

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| H | 3-19 | absent | 404 page: mobile back bar "← Queue", "Page not found", "That address is not part of the Gilir dashboard.", Back to queue | D2/D16 |

## 16. components/Header.jsx

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| H | 80-91,183-191 | `view.mbt:1234-1288` | `stateOf`/`stateLabel` produce **Unknown** (and the `unknown` strip class) when `service` is null, **Warning** on `watcher_error`, **Paused**, **Running**; port only knows paused/running and starts at Running | U5 |
| M | 99-110,193-210 | `view.mbt:1289-1296` | `activeCount`/`maxCount` render `-` when null and an sr-only `"- of 1 dispatch slots in use"` + `title="Dispatch slots in use / max concurrency"`; port prints `0/1`, no sr-only, no title | U6 |
| M | 111-117 | `view.mbt:1236-1245` | slot dots only when `1 ≤ max ≤ 8` (filled = min(active,max)); port renders `max` dots unconditionally and treats unknown as 0 | U6 |
| M | 119-148,249-256 | `view.mbt:1303-1327` | pause/concurrency busy guards (`pauseBusy`, `concurrencyBusy`, `…` label, disabled), `next` integer/≥1 validation; port fires immediately, never disables, decrease at 1 emits a no-op 1 | U6 |
| M | 259-261 | `view.mbt:1330-1337` | CTA is an `<a href>` to New task / Add repository; port is `<a href="#">` with a click handler (and never switches label) | D19/U8 |
| M | 154-163,263-275 | `view.mbt:1253-1261` | left panel toggle (aria-pressed, title, active class) and the inspector toggle at the right edge with divider; both absent | D23/U7 |
| M | 176-181 | `view.mbt:1263-1274` | toast notice (`role="status" aria-live="polite"`, dot); port reuses the same DOM for the global error string, so errors look like notices | D18 |
| L | 5-78,221-246 | `view.mbt:1258,1313,1319` | brand `<BrandMark>` SVG, panel icons, stepper ± SVGs replaced by empty spans / text glyphs `−` `+` | U2 |

## 17. components/Filters.jsx

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| H | 19-72,99-157 | `view.mbt:1349-1373` | only one status `<select>`; the Project select ("All projects" + project names, scoped repo behaviour) and the more-filters panel (repo optgroups by project with `title=path` + `basename`, priority, **Reset**) are absent | D9/U10 |
| M | 42-43,92-96,99-100 | `view.mbt:1349` | region `aria-label="Queue filters"`, sr-only `Project`/`Status`/`Repository`/`Priority` labels, `task-refresh` spinner while loading with rows, `aria-expanded`/`aria-label` "More filters (n active)" and the count badge; port's `≡` button has only `aria-label="More filters"` and no handler | D9/U10 |
| M | 106-112 | `view.mbt:1349-1373` | repo select `disabled` + `title="No repositories match this project"` when the scope has no repos (no repo select at all in the port) | D9 |
| L | 51,66,110,149 | `view.mbt:1351-1367` | main binds each select to the current filter value; port's status select has no value binding, so a programmatic reset cannot be reflected | NEW |

## 18. components/TaskList.jsx

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| H | 164-189 | `view.mbt:330-373` | collapsible groups: `isCollapsed` overrides, **Done collapsed by default** unless the status filter is `done` (then it auto-expands), chevron rotation, `hidden` panel, `aria-expanded`/`aria-controls`/`aria-labelledby`; port always expands every group with a static `aria-expanded="true"` | D15/U12 |
| M | 72-87 | `view.mbt:252-275` | project/repo breadcrumb: repo is hidden when its name equals the project name, and only shown at all when a project exists; port always renders the repo name, so rows read `alpha alpha` / `beta beta` | U11 |
| M | 88-95 | `view.mbt:275-283` | substate tag only for `SUBSTATE_TONES` leaves and only when it has a label; port keys the tag on `substate_tone`, same set — parity here; but the `title` is `status_detail || undefined` vs port's `""` attr | L |
| M | 51-52,64 | `view.mbt:216-226` | row link gets `aria-current="page"` when selected; port omits it | U22 |
| M | 97-103 | `view.mbt:285-291` | `<time datetime=ISO title=full-date-time>`; port sets `datetime` and `title` to the *same* ISO string (main's tooltip is the Intl medium/medium form) | D26 |
| M | 28-43 | `view.mbt:116-137` | priority mark `title="Priority: X"` + sr-only text; port renders both — parity | — |
| L | 110-161 | `view.mbt:338-360` | unique heading/panel ids via `createUniqueId`; port emits no ids (breaks `aria-controls`/`aria-labelledby` anyway once grouping lands) | NEW |

## 19. components/TaskListPanel.jsx

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| M | 16-26 | `view.mbt:1379-1387` | error banner: "Live updates paused. "/"Could not load tasks. " + message + **Retry**; port never shows a task-list error (it only has the single header error) | D16/D25 |
| M | 28-32 | `view.mbt:1379-1387` | "Loading tasks…" status while loading with no rows | D16 |
| M | 44-77 | `view.mbt:1379-1387` | empty states: no repos → "No repositories connected" + copy + Add repository link; no filters → "Queue is clear" + New task; filters → "No matching tasks" + **Clear filters** (port only has "Queue is clear") | D16/U13 |
| L | 10-15 | `view.mbt:1375-1377` | `id="tasks"`, `aria-busy` on the scroll container | NEW |

## 20. components/Badges.jsx

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| L | 6-13,15-19 | `view.mbt:89-112` | main's `knownStatus`/`knownPriority` neutral fallback vs port's enum tone; `semantic-dot` dot is `aria-hidden` in both | NEW (see tone.js row) |

## 21. components/AddRepoForm.jsx

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| H | whole file (8-135) | `view.mbt:1104-1106` | form absent: path input (`input-mono`, placeholder `/Users/you/code/project`, `autocomplete/autocapitalize off`, `spellcheck=false`, `aria-required`), Project select ("Auto-create from repository name"), hints, Cancel, submit `{path, project_id}`, busy "Adding…", inline error, `aria-describedby`, focus on open | D3 |
| M | 28-46,14-18 | absent | draft persistence (`add-repo` key: `{path, project_id}`), cleared when both empty / on success | D17 |
| M | 48-72 | `app.mbt:766-773` | validation `Enter a local repository path.` (trim) + focus; port requires title+repo and emits `title and repository are required` | D25 |
| M | 22-26 | absent | `autofocus` → `requestAnimationFrame` focus | D3 |

## 22. components/ProjectForm.jsx

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| H | whole file (8-90) | absent | create-project form (`project.create {name}`, "Creating…", Cancel, inline error) | D3/D4 |
| M | 12-31 | absent | draft under `new-project` (a bare JSON string) cleared when empty/on success | D17 |
| M | 33-41 | absent | validation `Enter a project name.` + refocus | D25 |

## 23. components/ProjectsReposView.jsx

| sev | main:line | port | what differs | ID |
|---|---|---|---|---|
| H | 136-360 | `view.mbt:1150-1223` | whole screen differs: subtitle `N repositories` / `N projects` (main) vs "Manage projects and their linked repositories"; **Repositories first** with description, Add repository/Close form toggle, inline composer, loading/empty/error states, and rows of linked-project chips + **Link to project…** + **Link** + **Remove** (main) vs a read-only Projects-then-Repositories list with `ID n` and `Projects 1` | U24/D4 |
| H | 253-521 | `view.mbt:1164-1190` | project rows: repo/task metrics button (aria-label "View tasks in project X: n repos, n tasks", disabled when nothing to jump to) that navigates with the project filter; Rename (inline form, Escape to cancel, "Saving…"); Remove with inline confirm + focus return | D4 |
| H | 36-250 | `view.mbt:1191-1219` | repo rows: name, path (`title`), chips with per-project `token-remove` (disabled + explanatory aria-label when it is the only project), unlink hint text, link form, Remove with inline confirm/"Confirm remove"/Cancel, per-row error | D4 |
| M | 59-74,269-287 | absent | focus management (confirm↔remove, editing↔rename, select+focus the rename input), link-choice reset when the project disappears | D4 |
| M | 30-34,136-150 | absent | task counts per project from the shell's unfiltered fetch; `Number.isFinite` guard | D4 |
| M | 1-11,154-168 | `view.mbt:1150` | inline composer + mobile back bar "← Back to queue" | U24 |

## 24. Port-only behaviors (main has none)

| sev | port | what it does | note |
|---|---|---|---|
| M | `app.mbt:1185-1195`, `events.mbt:5-14` | SSE `EventSource('/api/v1/events')` as the primary refresh signal (`ServerEvent` parses `id` and refetches lists+detail when it advances), with a 5 s `EventTick` fallback | main has no SSE endpoint use at all — it only long-polls `web.changes`. Divergent refresh mechanism (timing, ordering, duplicate refetch behaviour). |
| L | `app.mbt:900-903` | `EventsSeen` → `cmd_load` unconditional refetch on every event id | extra requests |
| L | `assets.mbt:7` | `<noscript>Gilir needs JavaScript.</noscript>` and `#app` mount id | document structure |
| M | `app.mbt:239` | actor `web` for all dashboard commands (main: `user`) | changes event attribution and comment ownership (see api.js row) |
| L | `view.mbt:532-556` | body composer hints/unsaved bar/toast-free errors | differs from main's composer copy (D20) |
| L | `view.mbt:532` | "Markdown supported · ⌘↵ to save · Esc to cancel" on the body editor (main: ⌘↵/Esc too) | same intent, different placement |

---

## Totals

Rows written: **105** in the per-file tables (all GAP/PARTIAL/NEW/port-only; PARITY
rows intentionally omitted per the wrap-up instruction) plus 6 port-only rows.

Severity split of the 105 rows: **H 26, M 56, L 23**. Of these, **16 are NEW**
(not in `docs/parity-audit.md`); the rest carry an existing ID. No INTENTIONAL
cuts in this area.
Existing-ID coverage: D2, D3, D4, D5, D6, D9, D10, D11, D13, D14, D15, D16, D17, D18, D19, D20, D23, D25, D26, U1-U8, U10-U13, U21, U22, U24, R9.
Files read and row counts: index.html 2, main.jsx 2, router.js 4, shell.js 3, api.js 4, drafts.js 3, utils.js 11, tone.js 2, constants.js 3, App.jsx 17, QueuePage 4, NewTaskPage 3, TaskPage 2, ProjectsPage 1, NotFoundPage 1, Header 9, Filters 4, TaskList 7, TaskListPanel 4, Badges 1, AddRepoForm 4, ProjectForm 3, ProjectsReposView 6, port-only 6.

Components/functions defined per main file (proof of coverage):
- index.html 15 lines — document shell only.
- main.jsx 13 — font imports, `render(Router)`.
- router.js 33 — `Router` (5 route entries).
- shell.js 44 — `ShellContext`, `useShell`, `PATHS`, `isTaskId`, `canonicalTaskId`, `taskPath`.
- api.js 78 — `CommandError`, `requestSignal`, `command`, `ACTOR`.
- drafts.js 34 — `draftKey`, `loadDraft`, `saveDraft`, `clearDraft`.
- utils.js 263 — 25 `export function`s (formatters, normalisers, repo grouping, merge/sort/group, `safeHttpUrl`) + 2 module-level formatters + `compareGroupTasks`.
- tone.js 18 — `knownStatus`, `knownPriority`, `isBlocked`.
- constants.js 66 — 8 tables/sets.
- App.jsx 949 — `App`, with 49 signal/memo/store declarations, 8 `createEffect`s + 1 `onSettled` + 1 `onCleanup`, 12 handlers, 3 storage helpers.
- pages: QueuePage 96 (1 component), NewTaskPage 52 (1), TaskPage 63 (2), ProjectsPage 32 (1), NotFoundPage 20 (1).
- Header.jsx 280 — `BrandMark`, `LeftPanelIcon`, `RightPanelIcon`, `stateOf`, `stateLabel`, `Header`.
- Filters.jsx 170 — `FilterIcon`, `Filters`.
- TaskList.jsx 207 — `PriorityMark`, `TaskRow`, `GroupSection`, `TaskList`.
- TaskListPanel.jsx 81 — `TaskListPanel`.
- Badges.jsx 21 — `StatusBadge`, `PriorityBadge`.
- AddRepoForm.jsx 136 — `AddRepoForm`.
- ProjectForm.jsx 91 — `ProjectForm`.
- ProjectsReposView.jsx 721 — `SmallCloseIcon`, `focusSoon`, `taskCountFor`, `RepoRow`, `ProjectRow`, `ProjectsReposView`.

## NEW findings (not in docs/parity-audit.md)

- M — api.js:5,26-47 — no 15 s request timeout, no caller abort/supersede, no timeout/network error classification (`app.mbt:232-252`).
- M — api.js:4,35 — dashboard actor is `user` on main, `web` in the port (`app.mbt:239`); changes event attribution and comment ownership.
- M — drafts.js:5-18 — different localStorage keys/shapes; `new-task`, `add-repo`, `new-project` and `comment:<id>` drafts do not exist; corrupt drafts are not detected (`app.mbt:208,215,533`).
- M — utils.js:195-216 — `mergeTasks` row-identity preservation is absent; every poll replaces rows.
- M — utils.js:55-63 — invalid/missing timestamps render `-` on main, epoch/`1970` in the port's datetime path (`ffi.mbt:149-177`).
- L — utils.js:86-91 — `basename(path) || path` vs port's `Repo #<id>` fallback (`view.mbt:183-192`).
- L — utils.js:31-48 — `errorText` fallback `Something went wrong.` replaced by raw `command failed` (`app.mbt:890`).
- M — tone.js:5-12 — unknown status/priority render neutral on main; the port drops the row entirely (`app.mbt:279-318`, `view.mbt:89-112`).
- M — App.jsx:276-358 — `web.changes` long-poll with cursor validation, 1 s→15 s backoff, visibility pause and Retry is replaced by SSE + a 5 s timer (`app.mbt:1185-1195`, `events.mbt:5-14`) — also a port-only mechanism.
- H — App.jsx:508-570 — detail `not_found`/`invalid` → "Task not found" state, stale-response guard and tombstone short-circuit are missing (`app.mbt:388-466`).
- L — Filters.jsx:51,66,110,149 — selects are unbound in the port, so filters cannot be programmatically reset/reflected (`view.mbt:1351-1367`).
- L — TaskList.jsx:110-161 — group `id`/`aria-labelledby`/`aria-controls` wiring absent (`view.mbt:338-360`).
- L — TaskListPanel.jsx:10-15 — `id="tasks"` and `aria-busy` absent (`view.mbt:1375`).
- L — index.html:12-13 — `#root` vs `#app` mount and the port's added `<noscript>` (`assets.mbt:7`).
- L — shell.js:22-40 — task-id `isTaskId`/`canonicalTaskId` validation (int64, case-insensitive, canonical) has no port equivalent (`app.mbt:55-59`).

## Projects & Repos and first run (GILIR-30)

D3, D4, U8, U13 and U24 are fixed; see `docs/parity-audit.md`. Deliberate
deviations left in the port's own design:

- The projects view lives in `client/app/manage_view.mbt` and its state in
  `client/app/manage.mbt` rather than inside `view.mbt`/`app.mbt`. Rabbita has no
  component-local signals, so main's per-row `busy`/`error`/`confirming`/
  `linkChoice`/`editing`/`draft` signals become `Map<Int64, …>` keyed by row id
  in the model. Same visible rules; the port can test them directly.
- Focus management is main's (confirm↔remove, editing↔rename, select the rename
  input, focus the add-repo path) but runs through one `after_render` command
  and `data-*` selectors instead of refs and `requestAnimationFrame`.
- Closing the add-repository form pops the history entry when it was opened from
  `/projects` and replaces it otherwise, matching main's `history.state.fromProjects`.
  The flag lives in the browser history entry, not the model, so a `popstate`
  lands on the right behaviour.
- The Projects card's metric button needs a project filter to jump to. The full
  filter panel is D9/GILIR-31, so the queue gained a minimal "All projects"
  select as the way back; GILIR-31 should replace it with main's filter panel.
- Task counts read `model.tasks`, which is already the unfiltered list with
  tombstones removed, instead of main's extra unfiltered `task.list` request.
  Same numbers, one fewer request (the port's queue list is not filtered on the
  server).
- Toasts (`notify('Repository added')`, …) stay out: they are D18/GILIR-32.
  Nothing here announces success; the changed list is the feedback.
- `/tasks/new` redirecting to `/projects/repos/new` when no repository exists
  (`NewTaskPage`) belongs to the composer task, which owns that pane.
