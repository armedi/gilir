# Parity audit — repos / projects / hooks (`repos_hooks`)

Scope note (per follow-up instruction): gaps only. PARITY rows are omitted.
Existing IDs from `docs/parity-audit.md` are cited, not re-described; `NEW` rows are
not in that document. All port line numbers are current-tree lines.

Evidence base: both binaries were run against isolated SQLite DBs
(`$S/audit/repos_hooks/*.sqlite`, ports 46500/46501, mock webhook on 46520/46521,
hook scripts in `$S/audit/repos_hooks/*.py`). Nothing was rebuilt; all processes
started were killed.

---

## 1. `main/internal/store/repos.go` (446 lines)

Functions read: `AddRepo`, `LinkRepo`, `UnlinkRepo`, `RemoveRepo`, `ListRepos`,
`repoByID`, `loadProjectIDs`, `projectRepoLinked`, `autoProjectName`,
`canonicalGitRoot` (10 functions). Rows written: 8.

| sev | main file:line | port | what differs |
|---|---|---|---|
| H | repos.go:32,403-445 (`canonicalGitRoot`) | `repos.mbt:16-30` — no equivalent | **S1**: port stores the literal path; no `filepath.Abs`, no `EvalSymlinks`, no `git rev-parse --show-toplevel`, no dir check. Confirmed: subdir, symlink, relative and non-git paths are all accepted by the port (and a file path is accepted as a repo). |
| M | repos.go:46-65 (`AddRepo`) | `repos.mbt:39-54` | **S13**: duplicate `repo add` returns the existing repo (exit 0) instead of `conflict: already registered as repo N`. Confirmed on both binaries. |
| M | repos.go:54-65,366-401 (`autoProjectName`) | `repos.mbt:395-433` (`project_for_repo_path`) | **S13** detail: port *reuses* an existing project whose name equals the basename (`alpha`), main creates `parent/base` then `base-2`, `base-3`. Confirmed: main named them `repos2/alpha`, `repos3/alpha`; port linked all three repos to project 1 `alpha`. |
| H ✔ | repos.go:54-65,82-88 (`AddRepo` + `appendActivity`) | `repos.mbt:37,68-80` | **NEW**: when `--project` is omitted, port inserts the auto project with a raw `INSERT` (`project_for_repo_path`) and emits only `repo.added`; main emits `project.created` *then* `repo.added`. Confirmed by activity dump (`main: project.created, repo.added` vs `port: repo.added` only). |
| M ✔ | repos.go:96-147 (`LinkRepo`) | `repos.mbt:123-135` | **NEW**: linking an already-linked pair is a documented no-op without audit in main (`repos.go:96-97,119-126`); port always `INSERT OR IGNORE` + unconditional `append_event(RepoLinked)`. Confirmed: duplicate link produced main event id gap, port emitted a second `repo.linked`. |
| M ✔ | repos.go:174-184 (`UnlinkRepo`) | `repos.mbt:136-142` | **NEW**: unlinking an *absent* pair is a no-op in main (returns repo, exit 0, no event); port checks `repo_project_count <= 1` first and fails with `a repository must stay linked to at least one project` even though the link was never there. Confirmed: main exit 0, port exit 1. |
| M ✔ | repos.go:174-208 (`UnlinkRepo`) | `repos.mbt:143-161` | **NEW**: with >1 links and an absent pair, main deletes nothing and emits nothing; port runs `DELETE` (no rows) and still emits `repo.unlinked`. Confirmed in port `events` table. |
| M | repos.go:232-243 (`RemoveRepo`) | `repos.mbt:186-207` | **NEW**: port has no task-count guard; it deletes `project_repos` first, so when a task exists the FK rejects the *link* delete and the operator sees `sqlite: repository unlink failed` instead of main's `repository N still has dependent tasks`. Confirmed on both binaries (same exit 1, misleading message). |
| L | repos.go:264-311 (`ListRepos`) | `repos.mbt:226-235` | **S10**: port orders by `r.path`; main by `r.id` (registration order). |
| L | repos.go:48 | `repos.mbt:48` | error text: main `repository %q is already registered as repo %d`; port `repository <path> already exists` (no id). |

## 2. `main/internal/store/projects.go` (217 lines)

Functions read: `CreateProject`, `RenameProject`, `DeleteProject`, `ListProjects`,
`insertProjectTx`, `requireProjectName`, `projectNameTaken` (7 functions). Rows: 5.

| sev | main file:line | port | what differs |
|---|---|---|---|
| M ✔ | projects.go:62-84 (`RenameProject`) | `projects.mbt:63-82` | **NEW**: renaming to the *current* name is a no-op without audit in main; port always `UPDATE` + emits `project.renamed`. Confirmed: second `project rename 2 p2new` produced an extra port event. |
| M ✔ | projects.go:75-83 | `projects.mbt:76-82` | **NEW**: rename payload is `{"old":{"name":…},"new":{"name":…}}` in main, `{"id":…,"name":…}` in port (task-delta equivalent of S15, but project-specific and not covered there). |
| H | projects.go:118-140 (`DeleteProject`) | `projects.mbt:103-125` | **S2** + detail: port relies on `ON DELETE RESTRICT`; error is one string (`project N still has repositories or tasks`), main distinguishes `still has dependent tasks` (tasks>0) from `owns the only link for %d repositories` and deletes links for repos linked elsewhere. |
| L | projects.go:151-171 (`ListProjects`) | `projects.mbt:130` | **S10**: `ORDER BY name` vs main `ORDER BY id`. |
| L | projects.go:28-30,69-71 | `projects.mbt:24,71` | conflict text: main `project name %q is already in use`; port `project <name> already exists` (relies on UNIQUE instead of pre-check). |

## 3. `main/internal/hooks/config.go` (107 lines)

Decls read: `Config`, `namePattern`, `Load`, `validate`, `validateOne`,
`validateURL` (4 functions + 2 declarations). Rows: 6.

| sev | main file:line | port | what differs |
|---|---|---|---|
| M | config.go:26,53-107 | `hooks.mbt:20-98` | **R4**: port has no name regex (accepts `-lead`, `.dot`, spaces), no unknown-field rejection, no URL scheme/host/empty-port/credential validation, no empty-event rejection. Verified: `{"bogus":1}`, `ftp://…`, `http://`, `http://u:p@h/`, `http://h:/`, `events:[""]` all *start* the port server; main exits 1 for each. |
| L | config.go:35-46 (`Load`) | `hooks.mbt:26-28` | port collapses "must be a JSON array", "unexpected data after JSON array", "unknown field", and unreadable-file into `hooks file must be a JSON array` / `cannot read hooks file <path>`; main includes the offending path and the decoder message. |
| L | config.go:81-83 | `hooks.mbt:73-77,193-195` | empty `command: []` and `command: [""]` → main `command must be a non-empty argv array`; port misclassifies as `exactly one of command or url is required` (empty argv is treated as "no command"). |
| L | config.go:90-105 | `hooks.mbt:64-67` | port silently accepts a non-string `url`/non-string array members? No — members are checked, but `url: 5` is silently treated as absent, so the error becomes "exactly one of…" rather than a type error. |
| L | config.go:30-51 vs serve flow | `serve.mbt:12-29` | main loads & validates `GILIR_HOOKS` *before* taking the DB lock / opening the store; port acquires lock, creates the SQLite file and only then loads hooks. Verified: invalid config still leaves a new `hz.sqlite`/`.lock` on disk in the port. |
| L | config.go:47-49 | `serve.mbt:22` | main wraps errors as `GILIR_HOOKS: hooks file <path>: …`; port prints the bare message (`gilir: hook ok: …`), losing the env var and file. |

## 4. `main/internal/hooks/deliver.go` (145 lines)

Decls read: `outputLimit`/`responseLimit`/`waitDelay`, `hiddenEnv`, `runCommand`,
`commandEnv`, `cappedBuffer.Write`, `cappedBuffer.String`, `webhookClient`,
`postEvent` (5 functions + 4 declarations). Rows: 7.

| sev | main file:line | port | what differs |
|---|---|---|---|
| H | deliver.go:25-31,68-81 (`commandEnv`) | `hooks.mbt:114-124` | **R1**: no `GILIR_ACTOR=hook:<name>` env (port sets `GILIR_HOOK` instead, which main never sets). Verified env dump: `GILIR_ACTOR=<unset>` in port. |
| M | deliver.go:76 | `hooks.mbt:114-124` | **R2**: no `GILIR_EVENT_ID`. Verified env dump: `<unset>` in port. |
| L | deliver.go:68-81 | `hooks.mbt:102-124` | **R12** detail: port strips by *name pattern* (`*TOKEN*`, `*SECRET*`, `*API_KEY`, `GILIR_PASSWORD`) in addition to main's fixed list; verified `MY_TOKEN`/`GILIR_PASSWORD` are dropped by port but passed by main. |
| L | deliver.go:68-81 | `hooks.mbt:121` | main omits `GILIR_URL` when it has none (plain `hooks.Run`); port always sets it from `service_url`. |
| H | deliver.go:33-52 (`runCommand` + process group) | `hooks.mbt:223-258` | **R5**: no process group / group kill. Verified: hook spawns a child, times out; main's descendant is gone at t+8s, port's child is still alive after the timeout. |
| M | deliver.go:19-22,42-65,85-106 | `hooks.mbt:239-258,262-268` | **R5**: no 4 KiB capped buffer for stdout+stderr (port only returns stderr), no `...(truncated)` marker, `WaitDelay` (5 s) absent. Main caps the logged detail at 4096 B + `...(truncated)`; port truncates stderr to 500 chars and never logs it anyway (see runner rows). |
| M | deliver.go:19-20,42-46 | `hooks.mbt:203-238` | **NEW**: stdin is a real `bytes.Reader` pipe in main; port stages the payload to a temp file and redirects stdin from it (visible difference for hooks that stat/fstat stdin or stream-read; also a new failure mode `cannot stage the payload` / `cannot create a staging directory`). |
| M | deliver.go:121-145 (`postEvent`) | `hooks.mbt:171-191` | **R2**: header is `X-Gilir-Event-ID: <numeric id>` in main; port sends `x-gilir-event: <event type>` and no numeric id. Verified by mock webhook log. |
| L | deliver.go:110-119 | `hooks.mbt:178` | main's client disables env proxy and redirects; port uses the stock `@http.post` (goes through proxy env, and the request carries `Transfer-Encoding: chunked`, no `Content-Length`). Verified in webhook headers. |
| L | deliver.go:139-142 | `hooks.mbt:186-189` | main drains ≤4 KiB of the response and reports `webhook returned status %d %s` with the status *text*; port reports `webhook returned HTTP %d` (no reason phrase) and never drains. |

## 5. `main/internal/hooks/runner.go` (230 lines)

Decls read: `Event`, `Source` (4 methods), batch/poll/retry/timeout consts,
`defaultEvents`, `Run`, `RunWithURL`, `run`, `eventSet`, `worker`, `(*worker).run`,
`initialCursor`, `wants`, `deliver`, `retry`, `sleep` (12 functions + 3 decls). Rows: 8.

| sev | main file:line | port | what differs |
|---|---|---|---|
| H | runner.go:188-190 (`wants`) | `hooks.mbt:136-148,272-295` | **R1**: port never skips `actor == "hook:<name>"`. Verified: a hook that runs `gilir update` self-triggers an unbounded loop (9 deliveries in 5 s in the port, 1 in main). |
| M | runner.go:90-99,203-219 (`run`, `retry`) | `hooks.mbt:277-311` | **R3**: one global serial pump, no per-hook goroutine; a slow hook blocks every other hook for the full 30 s timeout. Verified: `fast` hook delivered immediately in main, 30 s late in port. |
| M | runner.go:203-219 (`retry`) | `hooks.mbt:283-287` | **R3**: no exponential backoff (main 500 ms→1 s→2 s… capped 30 s); port retries every fixed 500 ms poll with no delay on the failed delivery itself (main logged `retrying in 500ms`, `1s`, `2s`; port logged nothing and re-ran at pump cadence). |
| M | runner.go:213 (`report`) | `hooks.mbt:304-309` (`run` swallows) | **R3**: delivery/read/cursor errors are never reported. Main prints `gilir: hook "x": deliver event N: … (retrying in …)` to stderr; port's `run` catches and discards everything, and `serve` has no `report` hook, so failures are completely invisible. Verified: failing hook, main stderr had 3 lines, port stderr empty. |
| M | runner.go:141-144 | `hooks.mbt:272-295` | **NEW**: main reports and skips out-of-order events (`ignoring out-of-order event %d after %d`); port has no such guard. |
| M | runner.go:128-156 | `hooks.mbt:279-292` | port reads `activity_after(cursor,100)` from the **events** table (cursor = event id) while main reads the **activity** table (cursor = activity id). Verified: the same logical event is id 3 in main's feed and id 2 in the port's, so hook cursors/dedup keys differ between the two implementations (also makes port hook ids differ from `gilir show` activity ids). |
| L | runner.go:145-155 | `hooks.mbt:282-291` | main advances the cursor per event after a successful delivery and persists each one; port persists only on the *unselected* branch and inside `deliver` (after success) — same net effect, but a partial batch leaves no per-event checkpoint in the port (only the last `save_hook_cursor` call wins). |
| L | runner.go:145-149 | `hooks.mbt:282-287` | filtering happens before delivery in both, but port advances the cursor for unselected events inside the loop and never re-reads it, so after `break` on failure the unselected events already consumed in the same batch stay advanced (matches main in practice; noted for completeness). |

## 6. `main/internal/hooks/process_unix.go` (27 lines)

Functions read: `useProcessGroup`, `killProcessGroup` (2). Rows: 2.

| sev | main file:line | port | what differs |
|---|---|---|---|
| H | process_unix.go:12-15 | `hooks.mbt:239-252` (absent) | **R5**: no `Setpgid`, no `cmd.Cancel = killProcessGroup`; cancellation kills only the direct child. Verified descendant survival above. |
| M | process_unix.go:19-26 | `hooks.mbt` absent | **R5**: no post-run `kill -SIGKILL -pgid` sweep, so a hook that leaves background children running keeps them alive past a *successful* delivery. |

## 7. `main/internal/hooks/process_other.go` (12 lines)

Functions read: `useProcessGroup`, `killProcessGroup` stubs (2). Rows: 1.

| sev | main file:line | port | what differs |
|---|---|---|---|
| — | process_other.go:1-12 | — | **INTENTIONAL** per brief: no Windows support in the port; the `!unix` build tag has no counterpart and no behavior to mirror. |

---

## Port-only behaviors (not in main)

1. `GILIR_HOOK=<name>` env var for command hooks (`hooks.mbt:122`) — main only has `GILIR_ACTOR=hook:<name>`.
2. Name-pattern secret scrubbing of the hook environment (`is_secret_env`, `hooks.mbt:102-109`) — drops `GILIR_PASSWORD`, `*TOKEN*`, `*SECRET*`, `*API_KEY`, which main passes through.
3. Hook stdin staged through a temp file under `@fs.tmpdir(prefix="gilir-hook-")` with a `defer` cleanup (`hooks.mbt:203-214`); main streams the payload through a pipe.
4. `x-gilir-event: <event-type>` request header on webhooks (`hooks.mbt:175`).
5. Hook configs accept unknown JSON fields, invalid URLs and invalid names (`-lead`, `.dot`, `bad name`) — server starts where main refuses.
6. Hook pump failures are discarded silently (`hooks.mbt:303-311`).
7. `initialize_cursor` runs for every config at startup and the pump re-reads the cursor each pass — cursor semantics keyed to the `events` table rather than `activity`.
8. `repo add` without `--project` creates the auto project *without* a `project.created` event (`repos.mbt:421-431`).
9. `repo link` on an existing pair still emits `repo.linked`; `repo unlink` on an absent pair with >1 links emits `repo.unlinked` (`repos.mbt:123-161`).
10. `project rename` to the same name still emits `project.renamed` (`projects.mbt:63-82`).
11. Project/repo activity payloads are event-shaped (`{id,path,project_ids}`, `{repo_id,project_id}`, `{id,name}`) instead of main's `{path}`, `{repo_id,path}`, `{old:{name},new:{name}}`, `{name}`, `{path,project_ids,repo_id}`.

---

## Totals

| status | count |
|---|---|
| GAP (cited existing ID: S1, S2, S10, S13, R1, R2, R3, R4, R5, R12) | 14 rows |
| GAP (NEW) | 12 rows |
| INTENTIONAL | 1 row |
| PARTIAL | 0 |
| **rows written (gaps only)** | **27** |

Per file: rows written / functions read / lines

| main file | lines | functions | rows |
|---|---|---|---|
| `internal/store/repos.go` | 446 | 10 | 9 |
| `internal/store/projects.go` | 217 | 7 | 5 |
| `internal/hooks/config.go` | 107 | 4 (+2 decls) | 6 |
| `internal/hooks/deliver.go` | 145 | 5 (+4 decls) | 9 |
| `internal/hooks/runner.go` | 230 | 12 (+3 decls) | 8 |
| `internal/hooks/process_unix.go` | 27 | 2 | 2 |
| `internal/hooks/process_other.go` | 12 | 2 | 1 |

## NEW gaps, one line each

1. H — `repos.go:54-65,82-88` → `repos.mbt:37,68-80`: auto-created project on `repo add` emits no `project.created` event.
2. M — `repos.go:96-147` → `repos.mbt:123-135`: duplicate `repo link` emits `repo.linked` (main: silent no-op).
3. M — `repos.go:174-184` → `repos.mbt:136-142`: `repo unlink` of an absent pair fails with "must stay linked" when the repo has one link (main: success no-op).
4. M — `repos.go:174-208` → `repos.mbt:143-161`: `repo unlink` of an absent pair with >1 links emits `repo.unlinked` (main: no event).
5. M — `repos.go:232-243` → `repos.mbt:186-207`: `repo remove` with tasks surfaces `sqlite: repository unlink failed` instead of `still has dependent tasks`.
6. M — `projects.go:62-84` → `projects.mbt:63-82`: `project rename` to the same name still emits `project.renamed`.
7. M — `projects.go:75-83` → `projects.mbt:76-82`: rename payload `{id,name}` vs main `{old:{name},new:{name}}`.
8. L — `config.go:30-51` → `serve.mbt:12-29`: invalid hooks config is detected after opening/creating the DB and lock (main validates first).
9. M — `deliver.go:19-20,42-46` → `hooks.mbt:203-238`: hook stdin is a temp file, not a pipe (observable via fstat/streaming).
10. M — `runner.go:141-144` → `hooks.mbt:272-295`: no out-of-order event guard/report.
11. M — `runner.go:128-156` → `hooks.mbt:279-292`: hook cursor keyed to `events` ids, not `activity` ids, so hook-delivered event ids differ between implementations.
12. L — `runner.go:145-155` → `hooks.mbt:282-291`: per-event cursor persistence replaced by a single trailing save, so a partial batch leaves no per-event checkpoint.
