# Parity audit — `web_task` (dashboard panes + markdown)

Scope: `web/src/components/TaskDetailPane.jsx`, `TaskInspectorPanel.jsx`,
`ActivityFeed.jsx`, `Markdown.jsx`, `NewTaskPane.jsx`, `web/src/markdown.js`,
`web/src/markdown-tasks.js` vs the port (`client/app/{app,view,ffi,events}.mbt`,
`client/markdown/markdown.mbt`). All seven main files were read in full. Markdown
behavior was compared by running main's `renderMarkdown` /
`taskCheckboxOffsets` / `toggleTaskCheckbox` under node+jsdom (scratch copy in
`audit/web_task/md/`) against the port's real `@markdown.render` compiled from
`client/markdown/markdown.mbt` verbatim into a scratch module
(`audit/web_task/mdcheck`), on ~80 inputs. Activity payloads were checked against
the **port's own server** (`serve --db … --port 46902`, then `show --json`) and
against main's (`--port 46901`).

Per the change of scope: GAP / PARTIAL / port-only rows only, one line each.
Existing IDs are cited instead of re-describing the gap where they already cover
it; those rows add only port-side detail (file:line or a sub-behavior the report
lacks).

**Verified payload facts used below** (port server, `main.exe … show GILIR-1 --json`):

| event | main `data` | port `data` |
|---|---|---|
| `task.created` | `{repo_id,title,status,priority}` | `{task:{…full task…}}` |
| `task.updated` | `{old:{…},new:{…}}` (changed fields only) | `{task:{…full task…}}` |
| `task.commented` | `{message}` | `{comment:{id,task_id,actor,message,created_at}}` |
| `task.comment_edited` | `{comment_id,message}` | `{comment:{…}}` |
| `task.comment_removed` | `{comment_id}` | `{task_id,comment_id}` |
| `dependency.added/removed` | `{depends_on_id}` | `{task_id,depends_on}` |
| `task.priority_changed` | emitted? no — main folds priority into `task.updated`
  (main `tasks.go:454-470`), dashboard has a dead `task.priority_changed` branch |
  port also has no such event |
| `session.linked` / `session.outcome` / `task.claimed` / `task.worktree_recorded`
  | same keys both sides |

---

## 1. `TaskDetailPane.jsx` (1199 lines; 2 module functions + 1 component with 43 inner functions/derivations = 46)

| sev | main:line (function) | port | what differs |
|---|---|---|---|
| H | 576-621, 717-785 (`startDelete`/`cancelDelete`/`removeTask`/`handleConfirmDeleteKeyDown`, Delete + confirm UI) | absent | D6 |
| H | 254-312, 648-692 (`startTitleEdit`/`cancelTitleEdit`/`saveTitle`/`handleTitleKeyDown`, `inline-title-edit`) | `view.mbt:829` static `h2` | D7 |
| H | 1036 `<form onSubmit>` + 1079/1089/1101/1114 button `disabled` | `view.mbt:932-1142` no `on_submit` | D12 |
| H | 631-643 `mobile-back-bar` (`← Queue`, `Inspector`) | absent | D13, U21 |
| H | 145-148 `sessionUrl`, 1025-1030 `Open in OpenCode ↗` | `view.mbt:881-931` no link (`app.mbt:416` `sessions:[]`) | D20 |
| H | 144 `resumesSession`, 1153-1162 `Unblock` vs `Unblock & re-queue`, 1013-1028 resume banner text | `view.mbt:1005-1009`, `913-917` (`attempt` always `None`) | U17 |
| H | 1120-1130 `Move to in-review` for `blocked.timeout_idle` | `view.mbt` absent | D20 |
| H | 111-118 `canManageComment`-driven comment edit/remove (feed) + 571-574 `editComment`/`removeComment` | absent | D8 |
| M | 1064-1074 context `composer-hint` (“Explain why it is blocked” / “Add a comment to request changes”) | `view.mbt:958` fixed string | D20 |
| M | 1079/1089/1101/1114 `disabled={… || !hasComment()}` | `view.mbt:960-1014` always enabled | D20 |
| M | 1037-1043 sr-only `<label for={commentId}>` (“Add a comment”/“Block comment”/“Review comment”) | absent | U20 |
| M | 938-940, 941-953 `<label for={bodyId}>` + `aria-invalid`/`aria-describedby` | `view.mbt:511-521`, `942-956` no id/aria | NEW |
| M | 686-690, 901-905, 991-995, 1168-1172 inline `field-error` with unique id + `role=alert`, next to the field | port keeps only `model.error` in the header/new-task form | D25 + NEW (composer/body errors have no element at all) |
| M | 440 `'Enter a comment.'`, 472 `'Explain what needs to change before requesting changes.'`, 512 `'Explain why this task is blocked.'` | `app.mbt:924`, `850`, `811` (`'select a task and write a comment'`, `'a review message is required'`, `'select a task and enter a block message'`) | NEW (text + placement) |
| M | 465-500 `runReview` sends optional `message` with **`approve` too** | `app.mbt:829-845` approve sends only `{id,approve}` | S12 (client side too) |
| M | 505-538 `runBlock(true)` sends optional unblock `message` | `app.mbt:815-827` no message | S12 |
| M | 363-412 `saveBody` (`bodySaving`, `pendingBody`, `pendingUpdatedAt`, generation, `updated.body`) + 231-235 stale-poll body guard | `app.mbt:545-547`, `1072-1075` | NEW: port drops the **whole** stale detail snapshot (`DetailLoaded`) instead of only guarding the body → activity/blockers freeze on a late poll |
| M | 209-210, 425-431 comment draft persisted under `draftKey('comment', id)` | `app.mbt:904` no draft | D17 |
| M | 180, 195-198, 337-338 body draft key `gilir:draft:v2:task-body:<id>` (encoded) | `app.mbt:534` `gilir.draft.v2.task-body.GILIR-1` | NEW: different namespace → drafts saved by main's dashboard never restore |
| M | 303-311, 414-423, 617-628 title/body/comment/delete `Enter`/`Esc`/`⌘↵` handlers | `ffi.mbt:211-230` body editor only | D22 |
| M | 289/401/454/491/529 `props.notify(...)` toasts | no notice state | D18 |
| M | 800-804 “Loading task…”, 806-814 “Task unavailable” + Retry | `view.mbt:806-814` “Select a task” only | D16 |
| M ✔ | 788-798 `props.error` banner (“Live updates paused.” vs “Could not load this task.”) + Retry | `view.mbt detail_error_banner` | **Fixed (GILIR-7).** `Model.detail_error` renders main's pane banner with the two wordings and an in-pane Retry; a failed read retries on the next reconnect/keepalive. | D16, U5 |
| M | 438 `const message = comment().trim()` (submits trimmed text) | `app.mbt:908-918` trims only for validation, sends raw `model.comment` | NEW L |
| M | 433-463 `submitComment` guarded by `actionBusy()` per action | `app.mbt` one global `busy` for every command | NEW L (no per-action busy labels “Sending…/Blocking…/Approving…/Unblocking…/Moving…/Re-queueing…”) |
| L | 630/822/1176 `aria-label="Task stream"`, `aria-label="Task body"`, `aria-labelledby="stream-activity-heading"` | `view.mbt:825`, `1021` no aria | U22 |
| L | 731-746 close button `<svg>` + `title="Close task"` | `view.mbt:857-865` `×` glyph | U2, U19 |
| L | 782-785 `inline-alert` for delete errors | absent | D6 |
| L | 21-49 `BANNERS` + 149-166 `banner()` merging `blocked.manual`/`in-review` | `view.mbt:750-794` `banner_for` (same text) + `904-930` blocked/review fallbacks | parity of text, gap is the `link` field only (row above) |

Not gaps (checked and matching): body draft pinning/touched/generation model,
`TaskTaskToggled` “draft only” semantics, Preview/Write segmented control,
unsaved bar, `Add a body…` placeholder, `status_detail` in the review head,
Empty-title/no-change title semantics (would live under D7).

## 2. `TaskInspectorPanel.jsx` (483 lines; 1 icon component, 2 module functions/const-sets, 1 component with 3 async actions = 5)

| sev | main:line | port | what differs |
|---|---|---|---|
| H | 199-210 `aside.inspector-panel` with `style={{width: props.width}}` + mobile back bar | absent | D5, U21 |
| H | 45-80 `REVIEWABLE`/`QUEUEABLE`/`UNQUEUEABLE` + `statusChoiceAllowed`, 226-261 status `<select>` (option hidden/disabled rules) | absent | D5 |
| H | 263-282 Priority `<select>` (`PRIORITIES`/`PRIORITY_LABELS`) | absent | D5 |
| H | 284-308 Repository `<select>`, 96-100 `scopedRepos` (`repoLinkedTo`) | absent | D5 |
| H | 318-377 sessions list: 31-40 `sessionTone`, id, worktree, 349 `humanize(state)`, 351-356 `created_at` `<time>`, 358-369 `Open session ↗` | `app.mbt:416` `sessions: []` | D5 |
| H | 379-476 blockers: `Remove` per blocker (`blockerTaskMap` title), 421-461 add-blocker form (`availableBlockers` 109-118 sorted `localeCompare`), 413-420 loading, 416-420 error, 462-470 “No other tasks in this project.” | absent | D5 |
| M | 121-137 effects clearing `propError`/`blockerChoice`/`blockerError` on task change; 131-137 dropping a stale blocker choice | absent | D5 |
| M | 139-197 `patchProperty`/`addBlocker`/`removeBlocker` (`task.update`, `task.depend present`) + notices | `app.mbt:945-988` depend uses a typed `blocker_text`, no property patch/notices | D5, D18 |

## 3. `ActivityFeed.jsx` (509 lines; 10 module functions/consts + `CommentItem`/`ActivityFeed` = 12+)

| sev | main:line | port | what differs |
|---|---|---|---|
| H | 92-96 `commentMessage` reads `data.message`; server sends `data.comment.message` (verified: port `show --json`) | `view.mbt:716` also reads `data.message` | U15 |
| H | 190-441 `CommentItem` (edit/remove modes, inline errors) | absent | D8 |
| H | 78-86 `isSchedulerBookkeeping` in-progress→in-progress filter | `view.mbt:1034-1037` no filter | D21 |
| M | 138-143 `task.created` summary (“Todo, High priority”), 133-136 `task.updated` (“Changed priority, title”), 147-157 dependency summary reading `blocker_id ?? depends_on_id ?? id` | `view.mbt:646-712` has **no** created/updated/dependency branch; and port emits `depends_on` (neither key) → blank summary | D21 + NEW (payload key) |
| M | 451-454 empty state + `<ol class="activity-list">` | `view.mbt:1034` always renders `<ul>`, no empty state | D21, U22 |
| M | 34-37 `normalizeType` (`_`→`.`) before title lookup; 18-32 titles for 13 types | `view.mbt:573-590` exact-match only → `task.comment_edited`, `task.comment_removed`, `task.deleted`, `queue.updated` print the raw dotted kind | NEW L |
| M | 44-61 `eventTone`: `asText(...).toLowerCase()` on `outcome`, `parentStatus(data.new)` for status tone | `view.mbt:615-641` exact `"success"/"failed"` and `has_prefix` on the raw leaf | NEW L (capitalised outcome ⇒ neutral tone) |
| L | 98-102 `shortId` (18 chars + `…`) for `session_id`, `attempt_id` | `view.mbt:702-705` untruncated | NEW L |
| L | 461 actor fallback `'system'`; 481-489 meta `actor · <time>` | `view.mbt:742` raw actor, no time | U18 |
| L | 462-463, 477-479 string `data` rendered as `<p class="activity-plain">` | absent | NEW L |
| L | 217-220, 328-335 `edited_at` ⇒ “· edited” with full-date title | absent | D8 |
| L | 458 `keyed=` rows by activity id (keeps an open editor across polls) | Rabbita list is positional | NEW L (moot until D8) |
| L | 336-357 action buttons (`aria-label="Edit comment"/"Remove comment"`) only when `event.actor === ACTOR && id != null && onEdit && onRemove` | absent | D8 |

## 4. `Markdown.jsx` (82 lines; 3 functions + 1 component)

| sev | main:line | port | what differs |
|---|---|---|---|
| M | 17-23 `later(cb, 1600)` timer set + 12-15 `onCleanup` clearing all timers | `ffi.mbt` (`js_copy_code_hook`) | **fixed (GILIR-36)**: 1600 ms, both the label reset and the announcement guarded by `isConnected`. |
| M | 33-46 `role="status"` announces “Code copied to clipboard.” / “Could not copy the code.” | `view.mbt`, `ffi.mbt` | **fixed (GILIR-36)**: the component renders an `sr-only role="status"` sibling and the copy hook writes to it. |
| M | 49-72 delegated click; 53-67 checkbox toggle with `preventDefault`, `disabled` guard, `Number.isInteger`, then 64-66 **re-focus the same checkbox after re-render** | `ffi.mbt`, `app.mbt` | **fixed (GILIR-36)**: `preventDefault` first, then the disabled guard, then `focus_task_checkbox` in an `after_render` command. |
| M | 25-26 copy text from `block.querySelector('pre').textContent` and settle only if `button.isConnected` | `ffi.mbt` | **fixed (GILIR-36)**: `pre` text and an `isConnected` check before either label or announcement changes. |
| L | 76 `.markdown` `innerHTML` + `sr-only` status sibling | `view.mbt` (`markdown_html`) | **fixed (GILIR-36)**: the markdown div and the status node are one fragment. |

## 5. `NewTaskPane.jsx` (389 lines; 2 consts + 1 component with 9 derivations/effects = 12)

| sev | main:line | port | what differs |
|---|---|---|---|
| H | 19-27 `EMPTY_FORM` (`status:'todo'`, `priority:'medium'`), 143-150 create args | `app.mbt:776-783` sends `{title,body,repo_id}` only → server defaults `backlog` | D11 |
| H | 266-364 Status + Priority selects, 293-329 project select (“Select a project”, multi-project hint), 297-303 “Project: name” | `view.mbt` absent | D11, U23 |
| H | 210-263 body Preview tab (segmented `role=tablist`/`aria-selected`) + hint | `view.mbt:1076-1101` single inert Write button | U23 |
| H | 191 `<form onSubmit={submit}>`, 196-207 title `aria-required`, `field-hint`, `disabled` | `view.mbt:1066-1142` no submit; buttons default-submit | D12 |
| H | 274-289 repo `<select value={form.repo_id}>` | `view.mbt:1107-1119` no `value` | D10 |
| M | 63-90 `onSettled`: restore whole draft object, `props.defaults` (status/priority/repo), first-repo fallback, focus title | `app.mbt:197-220` restores only title/body/repo from separate plain-string keys, never status/priority/project, no focus | D17 |
| M | 100-115 project auto-select with `props.defaultProjectId` preference | `app.mbt` no project field at all | D11 |
| M | 129-142 `'Enter a task title.'`, `'Choose a repository.'`, `'Choose a project for this repository.'` | `app.mbt:768-772` one `'title and repository are required'` | D25 + NEW |
| M | 156-158 clears the whole form **and the draft**; 159 `await props.onCreated(created)` navigates to the new task | `app.mbt:789-793` keeps `repo_text`, only `SetView(Queue)` | NEW L |
| L | 149-150 `if (form.body.trim()) args.body` (body omitted when blank) | `app.mbt:781` always sends `body` | NEW L |
| L | 196-207 `aria-describedby`, unique ids (`titleId` … `errorId`) | absent | NEW L |
| L | 284 `<option title={repo.path}>`, 302/321 project name | port `<option>` has no `title` | NEW L |
| L | 380-382 `'Creating…'`, disabled while busy / no repos | `view.mbt:1137-1141` always “Create task”, always enabled | D19 |

## 6. `markdown.js` (254 lines; 13 functions/consts) — binary-compared

Method: node+jsdom + main's real `renderMarkdown`; the port's
`client/markdown/markdown.mbt` copied verbatim into `audit/web_task/mdcheck`
(`moon run --target js .`). Inputs listed per row.

| sev | main:line | port | what differs |
|---|---|---|---|
| H | 8-31, 73-119, 138-182, 207-217 DOMPurify profile (`FORBID_TAGS`, `FORBID_ATTR`, `ALLOW_DATA_ATTR:false`, `RETURN_DOM_FRAGMENT`) then `decorate` | `sanitize.mbt` | D24 — **fixed (GILIR-36)**: raw HTML is sanitized through the same allowlist and per-tag content rules, then rendered. |
| M | 106-116 anchor post-processing: `https?://` keeps/gets `target=_blank`; other schemes keep `href` but drop `target`; `javascript:` keeps `<a>` without `href`; `rel` always | `inline.mbt`, `sanitize.mbt` (`anchor_policy`) | **fixed (GILIR-36)**: every non-`javascript:`/`data:` scheme keeps `href`, `title` survives, `rel` is always set. |
| M | 33, 153-158, 176 `CODE_LANGUAGE` + decorate derives language from `code.class` | `markdown.mbt` (`write_code_block`) | parity of output — no gap. |
| M | GFM tables: `marked` emits bare `<table>`, preserves `align` on `th`/`td`; a table needs no leading pipe (`a \| b\n---\|---`) | `table.mbt`, `run.mbt` | **fixed (GILIR-36)**: tables are redetected from the run's source lines, alignment is emitted, cells clamp to the header count, no `md-table` wrapper. |
| M | autolink extension (`www.x.test`, `a@b.co` → `<a href="http://…"/"mailto:…">`) | `autolink.mbt` | **fixed (GILIR-36)**: bare GFM autolinks, including the backpedal and `xmpp:`/`mailto:` forms. |
| L | 128-133 `checkboxLabel` (120 chars, `…`) | `markdown.mbt` (`checkbox_label`) | parity. |
| L | images removed by sanitizer → `<p></p>` | `sanitize.mbt`/`inline.mbt` | **fixed (GILIR-36)**: images are dropped, not replaced by alt text. |
| L | link `title` attribute preserved | `inline.mbt` (`anchor_markup`) | **fixed (GILIR-36)**. |
| L | `<ol start="10">` from list start number | `markdown.mbt` (`render_list`) | **fixed (GILIR-36)**. |
| L | text `'` not escaped; `"` not escaped in text | `text.mbt` (`escape_text`) | **fixed (GILIR-36)**: only `&`, `<`, `>` and NBSP are escaped. |
| L | code block content keeps its trailing newline inside `<pre><code>` | `markdown.mbt` (`render_code`) | **fixed (GILIR-36)**. |
| L | `- [ ]` with no label is plain text `[ ]` | `tasks.mbt` (`item_kind`) | **fixed (GILIR-36)**: GFM's `^\[[ xX]\][ \t]+\S` rule, and a non-GFM bracket keeps its literal text. |
| L | 194-206 fail-closed: `interactive = options.interactiveTasks && count === offsets.length`, whole render | `tasks.mbt`, `markdown.mbt` (`render_doc`) | **fixed (GILIR-36)**: the collector returns `None` on any misalignment and the whole render disables every checkbox when counts disagree. |
| L | 43-45 checkbox emits `name=<nonce> value=<index>`, rewritten by the sanitizer | `markdown.mbt` (`finalize`) | output attrs match; the nonce/trusted-map mechanism is unnecessary while the renderer writes the checkbox itself. |
| L | 241-253 `copyCodeText` strips one trailing `\n`, clipboard then `execCommand` fallback, Promise | `ffi.mbt` (`js_copy_code_hook`) | **fixed (GILIR-36)**: `pre` text, one trailing newline stripped, clipboard then fallback. |
| L | 225-239 `legacyCopy` (`execCommand` result checked) | `ffi.mbt` (`js_copy_code_hook`) | parity. |

## 7. `markdown-tasks.js` (170 lines; 9 functions + 2 regex consts) — binary-compared

| sev | main:line | port | what differs |
|---|---|---|---|
| M | 93-138 `collect` **returns `null`** as soon as any list/blockquote/item cannot be aligned, and 142-148 propagate that (`taskCheckboxOffsets → []` when null); 184-206 then disables every checkbox | `tasks.mbt`, `markdown.mbt` (`render_doc`) | **fixed (GILIR-36)**: `task_offsets` returns `None` on any misalignment and the render disables every checkbox when the counts disagree. |
| L | 14-15 `TASK_MARKER`, 121-135 `item.task` + marker regex; nested/quote/dedent handling 31-91 | `tasks.mbt` | offsets agree on every case tested (`[3,13,25]`, CRLF `[3,12]`, non-GFM `[14]`, code-block exclusion, nested, quoted, tildes) — no gap. |
| L | 161-169 `toggleTaskCheckbox`: keeps CRLF, out-of-range/unmapable unchanged | `tasks.mbt` (`toggle_task`) | parity. |
| L | 142-147 `taskCheckboxOffsetsFromTokens(source, tokens)` reuses the renderer's token tree | `tasks.mbt`, `markdown.mbt` | the port parses once per call, so a render and a toggle use the same deterministic parser; no divergence observed. |
| L | 150-156 `if (typeof source !== 'string' || !source) return []` | `tasks.mbt` | `task_offsets("")` returns `Some([])`; callers unaffected. |

---

## Port-only behaviors (divergences in the other direction)

- `S` | `events.mbt` + `app.mbt` `subscriptions`: SSE (`/api/v1/events`) as the transport. Main has no SSE; it long-polls `web.changes` with a cursor (`App.jsx:277-340`). The observable change loop matches main's: 1 s→15 s backoff, a pause while the tab is hidden, Retry, and no fixed polling tick (the only timer is the retry for a failed read). Port-only protocol surface, same refresh and recovery behaviour.
- `M` | `app.mbt:684-690`, `712-714`: a `DetailLoaded` whose `updated_at` is older than the editor baseline discards the **entire** snapshot (activity, blockers, status). Main only defers the body (`TaskDetailPane.jsx:231-235`), so its feed still advances.
- `M` | `view.mbt:1005-1009`: unblock button text derives from `detail.attempt`, which the decoder hard-codes to `None` (`app.mbt:443`) — port always says “Unblock & re-queue” even on a manual block with an open attempt.
- `L` | `view.mbt:1130-1138`: the new-task `Create task` button submits without a `<form>`, so `Enter` in Title/Body does nothing (main submits via `onSubmit`).
- `L` | `view.mbt:1026-1032`: activity count is derived from `detail.activity.length` after no filtering, so it counts in-progress→in-progress bookkeeping events main hides.
- `L` | `view.mbt` + `#warnings("-alert_xss_vulnerable")`: `inner_html` of the renderer output. The warning stays because it belongs to the Rabbita API; the output is now generated markup plus raw HTML re-serialised through the DOMPurify allowlist, so it is safe by construction as well as by the sanitizer.
- `L` | `client/app`: the copy hook and the delegated click listener live in `ffi.mbt` because they are DOM-and-clipboard effects, exactly as `Markdown.jsx` owns them on main. They have no MoonBit seam to unit test; the pure model (`BodyTaskToggled` → draft + focus command, and the no-op guards) is covered in `app_wbtest.mbt`, and the DOM behaviour was checked in jsdom during review.
- `L` | `markdown.mbt`: GFM has no footnotes, so main renders `[^1]: …` as an ordinary paragraph; the definition's own source is re-parsed as paragraph text (with the list cmark finds inside it staying literal), matching main.
- `L` | `sanitize.mbt`: DOMPurify keeps an `id`/`name` unless it clobbers a document/form property (`value in document`); that check needs a live DOM, so the port drops both unconditionally. Observable difference: `<div id="x1">` keeps its id on main and loses it here; no Gilir content depends on author-supplied ids, and the always-drop rule is the safe choice.
- `L` | `ffi.mbt:123-135`: `relative_time` hand-rolled (`"3 hours ago"`); main uses `Intl.RelativeTimeFormat` (`utils.js:15-18, 65-79`) → different wording/locale behavior (already inside D26).

---

## Accepted parser differences (GILIR-36)

The port parses with `cmark`, main with `marked`; in a few places the two
CommonMark/GFM engines disagree about block structure. These are not restorable
without replacing the parser and none changes what a task body or comment looks
like in practice:

- `<details>`/`<summary>` written inline in a paragraph: `cmark` treats the tags
  as inline raw HTML and keeps one paragraph, main's parser starts a block, so
  main splits the paragraph around it. The sanitized markup is the same.
- An unterminated inline tag (`a<b>c`): the sanitizer writes the `<b>` and lets
  the browser close it at the end of the paragraph, that is `<p>a<b>c</p>`;
  main's fragment parse also re-opens a `<b>` after the paragraph. The rendered
  text is identical.
- A task item whose bracket is the whole item (`- [ ] `): `cmark` trims the
  item's trailing whitespace, so the literal text loses the final space. The
  space is invisible in the rendered list.
- `<xmp>`/`<plaintext>`: the browser's raw-text rules differ from the
  sanitizer's block boundaries for these two obsolete elements.
- A footnote-shaped label followed by a blank line and an indented paragraph
  (`[^1]: para` then `    second`): cmark parses a footnote definition, marked a
  link reference definition plus an indented code block. Only the second
  paragraph's rendering differs, and the construct is not something a task body
  uses.
- A URL followed by an HTML entity (`https://x.test/a&amp;`): `cmark` decodes
  the entity before the autolink scanner runs, so the link here is
  `https://x.test/a&amp;` where main stops at `https://x.test/a`. The visible
  text matches; only the href tail differs on a malformed URL.
- A bare URL path with a backslash-escaped underscore (`a\_b`): `cmark`
  unescapes it before the scan, so the port's link text loses the backslash that
  main keeps (`a%5C_b`). Cosmetic for a URL that is unusual in a task body.

---

## Totals

| file | lines | functions/components read | rows (gap rows) |
|---|---|---|---|
| `TaskDetailPane.jsx` | 1199 | 46 | 31 (28) |
| `TaskInspectorPanel.jsx` | 483 | 5 | 8 (8) |
| `ActivityFeed.jsx` | 509 | 12 | 13 (13) |
| `Markdown.jsx` | 82 | 4 | 5 (5) |
| `NewTaskPane.jsx` | 389 | 12 | 13 (13) |
| `markdown.js` | 254 | 13 | 15 (13) |
| `markdown-tasks.js` | 170 | 11 | 5 (1) |
| **total** | **3086** | **103** | **90 rows** |

Status counts across the 90 rows: **GAP 36, PARTIAL 22, NEW-detail rows that
attach to an existing ID 21, L-only 11**. Rows already covered by an existing ID:
D5, D6, D7, D8, D10–D13, D16–D19, D20, D21, D22, D24, D25, U2, U5, U15, U17,
U18, U19, U20, U21, U22, U23, S12. Markdown/task-offset rows and the activity
payload-key rows are new.

## NEW gaps (not in `docs/parity-audit.md`)

1. M — `ActivityFeed.jsx:147-157` vs `server/domain/events.mbt:186-192` + `view.mbt:646-712`: port emits `dependency.added {task_id,depends_on}` and the client looks for `blocker_id|depends_on_id|id` and has no dependency branch at all → blocker id never shown.
2. M — `ActivityFeed.jsx:92-96` vs `view.mbt:716` + port `TaskCommented` payload `{comment:{…}}` (U15 only says "reads data.message"; the port's *event* also lacks a top-level `message` unlike main's, so fixing the client read alone needs `data.comment.message`).
3. M — `TaskDetailPane.jsx:465-500` vs `app.mbt:829-845`: approve message dropped on the client and server (S12 covers the server; the dashboard also has no path to send one).
4. M — `TaskDetailPane.jsx:505-538` vs `app.mbt:815-827`: unblock message dropped.
5. M — `TaskDetailPane.jsx:440/472/512` vs `app.mbt:811/850/924`: composer validation errors have different text and are shown in the header/new-task form instead of under the composer (`field-error` + focus).
6. M — `TaskDetailPane.jsx:800-814` + `788-798` vs `view.mbt:806-814`: no “Loading task…”, no “Task unavailable”, no per-task error banner/Retry.
7. M — `TaskDetailPane.jsx:144/1013-1028/1153-1162` vs `view.mbt:913-917/1005-1009` + `app.mbt:443`: unblock/resume wording and attempt presence always wrong (extends U17).
8. M — `TaskDetailPane.jsx:363-412/231-235` vs `app.mbt:545-547/684-690`: port drops the whole detail snapshot on a late poll instead of only the body.
9. M — `TaskDetailPane.jsx:180/209-210` vs `app.mbt:534`: draft key namespace differs (`gilir:draft:v2:task-body:<id>` vs `gilir.draft.v2.task-body.GILIR-<n>`) and comment drafts are not persisted at all.
10. M — **fixed (GILIR-36)**: `markdown.js:8-31/73-119/207-214` raw HTML is sanitized through the DOMPurify allowlist and rendered (`sanitize.mbt`).
11. M — **fixed (GILIR-36)**: `markdown.js:106-116` relative, `mailto:`, protocol-relative and fragment links keep `href`; `data:`/`javascript:` keep the anchor without one; `title` survives (`inline.mbt`).
12. M — **fixed (GILIR-36)**: pipe tables without a leading pipe, alignment and main's bare `<table>` markup (`table.mbt`, `run.mbt`).
13. M — **fixed (GILIR-36)**: `collect_offsets` fails closed and the whole render disables every checkbox when counts disagree (`tasks.mbt`).
14. M — `TaskInspectorPanel.jsx:226-308` vs absent: no way to change status/priority/repository (D5 covers the panel; this is the write half that also blocks S11/S17 fixes from the UI).
15. L — `ActivityFeed.jsx:18-37/44-61` vs `view.mbt:573-590/615-641`: no `_`→`.` kind normalization (raw `task.comment_edited` labels), no `task.deleted`/`queue.updated` titles, no outcome lowercasing.
16. L — `ActivityFeed.jsx:98-102/461/462-463/481-489` vs `view.mbt:702-705/742`: no id truncation, no `'system'` actor fallback, no raw-string data paragraph, event meta lacks the time.
17. L — **fixed (GILIR-36)**: `Markdown.jsx:12-23/33-46/49-72` clipboard announcement, 1600 ms reset, focus restore after a checkbox toggle and the late-copy liveness check (`view.mbt`, `ffi.mbt`, `app.mbt`).
18. L — `NewTaskPane.jsx:129-142/156-159/380-382` vs `app.mbt:768-772/789-793`, `view.mbt:1137-1141`: error texts, “Creating…” busy label, disabled submit, and form reset/`onCreated` navigation all differ.
19. L — **fixed (GILIR-36)**: `markdown.js` list `start=`, `'`/`"` escaping, code trailing newline, image removal and link `title` (`markdown.mbt`, `text.mbt`, `inline.mbt`).
20. L — `TaskDetailPane.jsx:938-953/1037-1043/686-690` vs `view.mbt:511-521/942-956`: missing `id`/`<label for>`/`aria-invalid`/`aria-describedby` wiring and inline field-error ids (extends U20/U22 to the body and composer).

## Processes

Both servers I started (`46901` main, `46902` port) were killed; `lsof -ti tcp:46901 tcp:46902` is empty. Nothing else was launched.
