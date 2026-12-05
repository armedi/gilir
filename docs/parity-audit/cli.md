# Parity audit — CLI area (`cli` agent)

Scope: `internal/cli/*.go` (spec), `internal/taskid/taskid.go`,
`cmd/gilir/command_client.go`, `cmd/gilir/main.go` routing/DB/env, and
`internal/cli/SKILL.md`. Port files compared: `server/cli/*.mbt`,
`server/cmd/main/main.mbt`, `shared/protocol/command.mbt` (client encoding),
`shared/domain/model.mbt` (TaskId).

Method: read every assigned file top-to-bottom; then ran both binaries against
seeded servers (`gilir-main` on 46001/46003, port on 46011/46013), a mock
`/api/v1/command` + `/api/v1/rpc` server for shape/fault tests, and a
dump-comparison harness (`audit/cli/run.sh`, `mock.py`, `fault.py`,
`detail.py`). Only divergences are listed below (per the reduced-scope
instruction); rows already in `docs/parity-audit.md` are cited by ID with new
detail only.

Status legend: **GAP** = missing/broken, **PARTIAL** = partly there.
Severity: **H** missing/broken feature, **M** noticeable difference, **L** text.
All port references below are `server/cli/cli.mbt` unless stated.

## A. `internal/cli/cli.go` (133 lines: `ResultError.Error`, `ResultError.Unwrap`, `Run`)

| # | Sev | Main | Port | What differs |
|---|---|---|---|---|
| A1 | H | cli.go:23-58 | cli.mbt:696-719 | **C7** all `Run` error paths write to *stdout* and exit 1; main writes stderr and exits 2 for usage / 1 for failures (verified for every error case below). |
| A2 | H | cli.go:24-28,50-58 | absent | **C7/C6** parse/usage errors never produce the JSON envelope (`{"error": …}` on stderr) under `--json`; port prints `gilir: …` plain text. |
| A3 | M | cli.go:37-48 | cli.mbt:706-709 | **C3** `--help` is a single global help text; no `helpFor(positionals)` dispatch, no `{"help": …}` JSON. |
| A4 | M | cli.go:60-73 | cli.mbt:532 | `skill`/`version` are dispatched only by string match in `execute`; no `commandKind` (`skillCommand`/`versionCommand`/`selfUpdateCommand`) so `version --help`/`version --json` cannot work (**C1**). |
| A5 | M | cli.go:75-84 | cli.mbt:22 | **C12** default actor: main trims `GILIR_ACTOR` and falls back to `"user"` only when blank; port reads it raw and accepts a whitespace/`>128`-char `--actor` by silently substituting `user` (verified: `--actor "   "` → main exit 2, port creates the comment as `user`; `--actor aaa…(129)` → main keeps 129 chars, port stores `user`). |
| A6 | M | cli.go:99-112 | cli.mbt:221-226 | **C7** `ResultError` (partial result + non-zero exit) has no counterpart: `self-update --json` refusal must print the result shape on stdout *and* the error on stderr with exit 1; port has no such path (see V3/V4). |
| A7 | L | cli.go:114-131 | cli.mbt:231-237 | **C5** no `spec.silent` / `spec.human` / `writeHuman` dispatch: every non-`--json` result is `stringify(indent=2)`, and `serve` prints a startup line instead of staying silent (**V2**). |

## B. `internal/cli/args.go` (145 lines: `parseArguments`, `takeValue`)

| # | Sev | Main | Port | What differs |
|---|---|---|---|---|
| B1 | H | args.go:19-129 | cli.mbt:18-73 | **C6** no validation: unknown flags accepted (`project list --bogus` → main exit 2, port lists projects exit 0), duplicates (`--json --json`, `--repo 1 --repo 2`) accepted, `--json=1` accepted as value-less, missing values (`--project`, `--repo`, `--actor`) silently become presence markers instead of "flag --X requires a value". |
| B2 | M | args.go:40-123 | cli.mbt:51-66 | Port keeps value flags and "presence" flags in separate maps with no allow-list; `has_flag` treats `--message` as present even when it was a value flag (`writeSkill`/`review` behaviours follow from this). |
| B3 | M | args.go:31-34,140-142 | cli.mbt:29-35,59 | `--` semantics: main rejects a `--`-prefixed token as a flag *value*; port's `split_once("=")`/prefix test means `--message --json` stores nothing and `comment X -- --actor x` is silently accepted (no extra-positional check). |
| B4 | M | args.go:53-76 | cli.mbt:45-50 | **C8** `-v`/`--version` are recognised anywhere, even after a positional: `comment GILIR-1 -v` must post a comment whose text is `-v`; port prints `gilir 0.5.0`. `--version list` must be a usage error; port prints the version. |
| B5 | L | args.go:64-76 | cli.mbt:45 | Port-only: `-h` is a help alias; main has no `-h` (`-h` is an unknown command). |
| B6 | L | args.go:88-93 | cli.mbt:22,36 | Port-only: `--actor=` (empty inline value) is accepted and silently ignored; main rejects it. |

## C. `internal/cli/commands.go` (792 lines: 32 `commandSpecs` + `command.validate`, `buildDependency`, `buildReview`, `buildBlock`, `addStringFlag`, `buildServeArgs`, `addHostFlag`, `normalizeHost`, `validHostValue`, `addPortFlag`, `addDBFlag`, `addIDFlag`, `parseTaskID`, `parseID`, `parsePositiveInt`, `isPositiveInteger`, `resolveCommand`, `containsFlag`, `canonicalCommandName`)

| # | Sev | Main | Port | What differs |
|---|---|---|---|---|
| C1 | H | commands.go:491-496 | absent (cli.mbt:259-535) | **C1** `version` command missing; `gilir version` → "unknown command". |
| C2 | H | commands.go:333-368 | cli.mbt:476,496 | **C2** `edit-comment`/`remove-comment` are shipped as `comment-edit`/`comment-remove`; the documented names error out. |
| C3 | M | commands.go:549-577 | cli.mbt:259-535 | **C6** `validate` has no analogue: no "missing <positional>", no "unexpected argument", no "flag --x is not valid" per command, no "missing required flag --x". Every command is validated only by ad-hoc `require_positional`/`require_flag`. |
| C4 | M | commands.go:578-623 | cli.mbt:427-447 | **C11** `block` requires only flag *presence*, not a non-empty message; `request-changes` likewise (port raises "message is required" but only after presence check, and never trims). |
| C5 | M | commands.go:591-605 | cli.mbt:513-529 | **C11/C6** `approve --message` is not trimmed and `--message ""` is forwarded empty; main omits the key when the trimmed message is empty. |
| C6 | M | commands.go:631-702 | serve.mbt:98-124 | **C6** `--host` validation (IP or `localhost`, `[v6]` normalisation) and `--port` (1..65535) are absent client-side; port rejects `localhost` and unbracketed IPv6 later in `listen_address` with a different message (**V11**). |
| C7 | M | commands.go:658-671 | serve.mbt:4-9,98-111 | `normalizeHost` (trim + strip `[]`) has no counterpart: `--host " 127.0.0.1"` is accepted by main, rejected by port. |
| C8 | M | commands.go:717-737 | cli.mbt:398-426 | **C9** task IDs are not canonicalised client-side: `show gilir-2` works on both, but `show 42`/`GILIR-0`/`gilir-042` give main "invalid task id \"…\": expected GILIR-<positive integer>" (exit 2) vs port forwarding the raw string (`id must look like GILIR-42`, exit 1). |
| C9 | M | commands.go:728-748 | cli.mbt:140-149,255 | **C10** IDs are encoded with `num()` → `Json::number(to_double())` (2^53 precision loss), and `id_arg` parses via Int32 so IDs > 2^31-1 are rejected client-side (`list --project 9007199254740993`: main exit 0, port "project id must be a positive integer"). |
| C10 | M | commands.go:739-760 | cli.mbt:140-149 | `isPositiveInteger`/parse errors differ in wording and exit code for `--port`, `--project`, `repo link 0`, `service concurrency abc` (main `invalid X "v": must be a positive integer`, exit 2; port `X must be a positive integer`, exit 1). |
| C11 | M | commands.go:762-783 | cli.mbt:259-293,349,534 | Group dispatch: `project`/`repo`/`service` without a sub-command → main "missing project command"; unknown sub-command → `unknown command "project bogus"`; port → "project command is required" / "unknown project command bogus". |
| C12 | M | commands.go:507-527 | cli.mbt:91-114,513 | Port-only additions: `review`, `changes` command aliases and `--approve`/`--changes` flags on `review` do not exist in main (`approve`/`request-changes` only). |
| C13 | L | commands.go:276-298 | cli.mbt:439-447 | `unblock --message ""` is forwarded as an empty message by port; main drops the key (server-visible difference). |
| C14 | L | commands.go:370-391 | cli.mbt:513-529 | Two `task.review` specs map to one port branch; the port's `review` positional-message path (`positionals[2]`) has no main equivalent. |

## D. `internal/cli/help.go` (166 lines: `helpFor`, `generalHelp`, `groupHelp`, `command.helpText`, `writeCommandUsages`, `writeSkill`)

| # | Sev | Main | Port | What differs |
|---|---|---|---|---|
| D1 | H | help.go:42-59 | cli.mbt:706-709 | **C3** `--help` ignores the command path: `gilir project --help`, `gilir repo --help`, `gilir service --help`, `gilir <cmd> --help` all print the general help; main prints group help / per-command usage+summary+options. |
| D2 | M | help.go:61-109 | cli.mbt:648-693 | **C3** general help is a different document: missing "Ordinary commands use GILIR_URL…", "Global options (accepted anywhere before --)", the ID/`--` trailer, `Local commands` grouping; lists `review`/`changes` instead of `edit-comment`/`remove-comment`/`approve`/`request-changes`; no `version` (C1). |
| D3 | M | help.go:125-150 | absent | No per-command `Options:` section with `--flag <placeholder>  description (required)`; `TestCommandFlagsHaveHelpMetadata` has no port equivalent. |
| D4 | M | help.go:160-166 | lifecycle.mbt:315-324 | **C3** `--json --help` must print `{"help": …}`; port prints plain text. `--json skill` is single-line JSON vs main's indented (**C12**). |
| D5 | L | help.go:111-123 | absent | No group summaries/`groupHelp` output (`gilir project <command> [arguments]`, per-sub-command two-column list). |

## E. `internal/cli/format.go` (163 lines: `writeFailure`, `writeJSON`, `writeText`, `writeHuman`, `humanText`, `normalize`, `formatValue`, `isInlineValue`, `writeHumanErr`)

| # | Sev | Main | Port | What differs |
|---|---|---|---|---|
| E1 | H | format.go:58-148 | cli.mbt:231-237 | **C5** no human renderer at all: `ok` for a nil result, key-sorted `key: value` / `- item` text with 2-space nesting, inline vs block heuristics, exact-number walking — port always pretty-prints JSON (verified on `project create`, `list`, `create`, `depend`, `delete`, mock payloads). |
| E2 | M | format.go:29-36 | cli.mbt:221-226 + main.mbt:9-13 | **C7** `writeFailure` JSON envelope always goes to stderr with exit 2/1; port has no envelope and writes plain text. |
| E3 | L | format.go:47-56 | cli.mbt:231-237 | `writeText` newline policy (exactly one trailing newline, blank line for empty text) has no analogue. |
| E4 | L | format.go:38-45 | cli.mbt:232-236 | **C12** `--json` is `MarshalIndent(…, "  ")` + newline in main; port emits compact single-line JSON. |

## F. `internal/cli/show.go` (243 lines: `writeTaskDetail`, `statusLabel`, `statusDetailHeading`, `indentText`, `issueLabel`, `issueTime`, `sessionState`, `writeIssueActivity`, `issueActivity`, `statusChange`)

| # | Sev | Main | Port | What differs |
|---|---|---|---|---|
| F1 | H | show.go:16-70 | cli.mbt:398-404 | **C4** the whole human task page (header `ID · Status (sub) · Priority priority`, body, `status_detail` heading, Blockers, Worktree, Current attempt, Sessions+URLs, Activity) is missing; `show` prints the raw JSON detail. |
| F2 | M | show.go:73-111 | absent | No status label tables: parent names (`In progress`, `In review`, `Done`…) and substates (`changes requested`, `unblocked`, `starting/running/settling`, `needs input`, `idle`, `timed out · input/idle`). Needed for F1 only. |
| F3 | M | show.go:113-124 | absent | No `statusDetailHeading` (`Waiting for` / `Blocked because` / `Failure` / `Status detail`). |
| F4 | L | show.go:136-149 | absent | No `issueLabel` humanisation (`in-progress`→`In progress`, `_`/`.`→space) and no `issueTime` (`02 Jan 2006 15:04 UTC · `). Verified: main prints `05 Dec 2026 15:41 UTC · Created task · user`, port prints epoch ms in JSON. |
| F5 | M | show.go:151-160 | absent | No `sessionState` mapping (`OutcomeSuccess`→`Succeeded`, `OutcomeFailure`→`Failed`). |
| F6 | M | show.go:162-212 | absent | No activity rendering/skipping: hides `task.claimed`/`task.worktree`/`session.linked`, `Comment #<id>` + body, `Edited/Removed comment #<id>`, `Added/Removed blocker <id>`, `Session: <state>`, `issueLabel(type)` fallback, and the body/blank-line framing. Verified with a 6-event payload. |
| F7 | M | show.go:214-243 | absent | No `statusChange` reason mapping (`Blocked`, `Unblocked; moved to …`, `OpenCode session resumed; moved to …`, `Timed out waiting; moved to …`, `Moved to …`, `Session failed; moved to …`, `Changes requested; moved to …`, `Approved; moved to …`, `Dispatched; moved to …`) nor the in-progress→in-progress bookkeeping filter. |
| F8 | L | show.go:26-28 | cli.mbt:188-190 | Port rejects a detail payload whose `task.id` is not a parseable ID with `invalid JSON`, where main falls back to the generic renderer (`writeHumanErr`). |

## G. `internal/cli/version.go` (56 lines: `writeVersion`, `currentVersion`, `BuildVersion`, `resolveVersion`)

| # | Sev | Main | Port | What differs |
|---|---|---|---|---|
| G1 | M | version.go:14-18,48-56 | absent; version.mbt:5 | No version resolution: main prefers a linker stamp, then module build info, then `"dev"` (strips one leading `v`, keeps pseudo/+dirty; `BuildVersion` returns display+stamped for self-update). Port hardcodes `VERSION = "0.5.0"`, so a local/dev build cannot report `dev` and `self-update` cannot gate on "is this a release build" (**V3**). |
| G2 | L | version.go:22-28 | cli.mbt:702-704 | `--json version` must print `{"version": …}`; port has no `version` command at all (**C1**). Verified: main `--json version` → `{"version":"dev"}`, port → unknown command. |

## H. `internal/cli/skill.go` + `SKILL.md` (6 + 137 lines)

| # | Sev | Main | Port | What differs |
|---|---|---|---|---|
| H1 | — | SKILL.md:1-137 | skill_text/skill.mbt | Byte-identical manual (137 lines, `diff` clean, trailing newline identical). No gap. |
| H2 | L | skill.go:1-6 | lifecycle.mbt:315-324 | `--json skill` formatting differs (indented vs compact) — **C12**. |

## I. `internal/taskid/taskid.go` (59 lines: `Format`, `Parse`, `Normalize`, `Prefix`)

| # | Sev | Main | Port | What differs |
|---|---|---|---|---|
| I1 | M | taskid.go:24-26 | model.mbt:5-21 | `TaskId` is `Int32`; `gilir show GILIR-2147483648` / `GILIR-3000000000` is a valid ID on main (→ "not found") but "id must look like GILIR-42" on port. Sequence space capped at 2^31-1 (server row ids are Int32 too). |
| I2 | L | taskid.go:31-49 | model.mbt:26-42 | Error text: main `invalid task id "X": expected GILIR-<positive integer>`; port `id must look like GILIR-42` (and the port never surfaces the offending value). |
| I3 | L | taskid.go:33,45-49 | model.mbt:28-41 | Port parses/trims then re-parses via `@string.parse_int`, so `GILIR-+2`, `GILIR- 2` are rejected by both — but port rejects at the protocol layer with a different message (`id must look like GILIR-42`) and exit 1 vs main exit 2 (**C9**). |

## J. `cmd/gilir/command_client.go` (194 lines: `postCommand`, `sendCommand`, `commandEndpoint`, `invalidEndpoint`)

| # | Sev | Main | Port | What differs |
|---|---|---|---|---|
| J1 | H | command_client.go:138-190 | cli.mbt:152-154 | **C12** no `commandEndpoint` validation: `ftp://…`, `notaurl`, ` http://…`, `…#frag`, `http://user:pass@…`, a path, `:0460`, an unbracketed IPv6 literal are all rejected with a specific message on main; port posts to them verbatim ("cannot reach Gilir at …"). |
| J2 | H | command_client.go:65-70 | cli.mbt:152-154,180-186 | **Trailing slash breaks the port.** Main accepts `GILIR_URL=http://127.0.0.1:PORT/`; port builds `base + "/api/v1/rpc"` → `//api/v1/rpc` and fails "Gilir returned invalid JSON". Verified on a live server. |
| J3 | M | command_client.go:31-41 | cli.mbt:180-184 | No custom transport: no `Proxy: nil`, no 5 s dial timeout, no 60 s total timeout, and `CheckRedirect` is not set, so `GILIR_URL` can follow a redirect off-host and a hung server hangs the CLI forever. |
| J4 | M | command_client.go:110-131 | cli.mbt:187-227 | Response handling collapses every failure to `Gilir returned invalid JSON`: main distinguishes invalid body, trailing data after the envelope, HTTP 200 without data, HTTP status text, and server error messages (verified with 8 fault modes: non-JSON, trailing, missing data, 400, 302, empty body all read differently on main, all "invalid JSON" on port). |
| J5 | M | command_client.go:118-122 | cli.mbt:199-203 | A 200 response with **no** `result` is silently treated as success `{"ok":true}` by port; main errors "returned HTTP 200 without command data". |
| J6 | L | command_client.go:43-47 | cli.mbt:172-177 | Wire shape differs: port adds an `id` field (epoch ms) and omits `actor`/`args` defaults; main posts `{command, actor, args}` to `/api/v1/command` — **C12**. |
| J7 | L | command_client.go:96-107 | cli.mbt:185 | Connection-failure text: main adds the dial cause, the `gilir service start`/`GILIR_URL` hint, and a "a mutation may have been applied" note on timeout; port prints only `cannot reach Gilir at <base>`. |
| J8 | L | command_client.go:49-55,124-126 | cli.mbt:221-226 | Port re-maps error codes to exceptions and loses the original code/message pairing for non-standard codes (always `internal_error` text), so `--json` callers cannot see the server code. |

## K. `cmd/gilir/main.go` (217 lines: `main`, `execute`, `dbArg`, `hostArg`, `portArg`, `prepareDatabase`, `databasePath`, `dataDir`) — routing/DB/env only

| # | Sev | Main | Port | What differs |
|---|---|---|---|---|
| K1 | H | main.go:26-36 | absent (main.mbt:2-15) | No private `__service-worker` argv path: the launcher passes a marker checked before CLI parsing so the detached worker cannot recurse through the launcher. Port's worker is a plain `serve …` invocation and `gilir __service-worker` is "unknown command". `test main.go:114` expects `__service-worker x` to be a usage error. |
| K2 | H | main.go:40-42 | main.mbt:2-15 | No `signal.NotifyContext` for ordinary/local commands: Ctrl-C during `self-update` (staging/rename) or a long `repo add` cannot unwind, and `serve` signal handling lives only inside `serve_run` (**V11** covers serve; cancellation of local commands is new). |
| K3 | M | main.go:162-184 | serve.mbt:127-140, paths.mbt:39-45 | **V11** database preparation: main creates parent 0700 and file 0600, then `Abs`+`EvalSymlinks` canonicalises; port creates parent 0755 and the DB file 0644 (verified `-rw-r--r--` vs `-rw-------`), and does not canonicalise (symlinked `--db` keeps the symlink path). |
| K4 | M | main.go:202-217 | paths.mbt:4-16 | `dataDir` requires `XDG_DATA_HOME` to be **absolute** (`filepath.IsAbs`) and otherwise falls back to `$HOME/.local/share`; port accepts a relative `XDG_DATA_HOME` verbatim, so `XDG_DATA_HOME=reldata gilir serve` creates `./reldata/gilir/gilir.sqlite` (verified) instead of `~/.local/share/gilir`. |
| K5 | M | main.go:186-200 | paths.mbt:19-24, serve.mbt:7-10 | Relative `--db`/`GILIR_DB` handling: main `filepath.Abs`; port passes the relative path through and `serve` accepts it (startup line shows a relative database path). |
| K6 | M | main.go:112-156 | serve.mbt:98-124, 292-306 | Arg coercion helpers (`dbArg` trims and rejects blank with `flag --db requires a non-empty value`; `hostArg`/`portArg` type-check) are re-implemented ad hoc: blank `--db` gives `--db requires a value` at exit 1 (main exit 2), and `--host`/`--port` are validated only at bind time (**C6/V11**). |
| K7 | L | main.go:45-110 | cli.mbt:259-535, serve.mbt:4 | Command routing: `serve`/`service.*`/`self.update` are host-local in main via `execute`; port threads them through `execute` (service) and `run` (serve) — behaviourally close, but `service pause/resume/concurrency` never consult `GILIR_URL` refusal / DB-lock preflight as main does (**V10**, service area). |
| K8 | L | main.go:49-64 | serve.mbt:4-6 | No `hostArg` defaults distinction: main leaves host/port empty so a restart reuses the running instance's address (**V6**, listed); port's `lifecycle_run` also does this (parity) — recorded for completeness, no action. |

## L. Port-only behaviours (not in main)

| # | Sev | Port | What it adds |
|---|---|---|---|
| L1 | M | cli.mbt:91-114,513 | `review`, `changes` commands and `--approve`/`--changes` flags (main: `approve`, `request-changes` only). |
| L2 | L | cli.mbt:45 | `-h` accepted as a help alias (main: unknown command). |
| L3 | L | lifecycle.mbt:252-257,292-298 | `GILIR_SERVICE_PORT` / `GILIR_SERVICE_DB` environment defaults for `service start` (main uses only `GILIR_LISTEN` for the worker and `--db`/`GILIR_DB`). |
| L4 | L | command.mbt:148-157,426-441 | `service.status` result gains `instance` and always emits `occupied: null`; main's `serviceStatus` has `pid/host/port/url/db_path/started_at/log_path` instead (**V6**). |
| L5 | L | command.mbt:348-377 | `task.show` result adds a `comments` array and always emits `status_detail`; main's detail has no `comments` key and omits empty `status_detail`/`worktree`. |
| L6 | L | cli.mbt:231-237 | `--json` is compact single-line; main indents two spaces. |
| L7 | L | cli.mbt:170-177 | Every RPC carries an `id` (epoch-ms string) that main's `/api/v1/command` has no concept of (**C12**). |
| L8 | M | model.mbt:5-21 | `TaskId` capped at Int32; task sequences above 2 147 483 647 are unrepresentable. |

## Totals

| Status | Count |
|---|---|
| GAP | 22 |
| PARTIAL | 6 |
| INTENTIONAL | 0 |
| PARITY (not listed) | — (reduced scope: divergences only) |

Per main file: rows written / functions (or units) read:

| Main file | Lines | Functions/units read | Rows |
|---|---|---|---|
| internal/cli/cli.go | 133 | 3 (`ResultError.Error`, `Unwrap`, `Run`) | 7 |
| internal/cli/args.go | 145 | 2 (`parseArguments`, `takeValue`) | 6 |
| internal/cli/commands.go | 792 | 19 funcs + 32 command specs = 51 | 14 |
| internal/cli/help.go | 166 | 6 | 5 |
| internal/cli/format.go | 163 | 9 | 4 |
| internal/cli/show.go | 243 | 10 | 8 |
| internal/cli/version.go | 56 | 4 | 2 |
| internal/cli/skill.go | 6 | 1 (embed) | 2 |
| internal/cli/SKILL.md | 137 | 9 sections (doc) | 2 |
| internal/taskid/taskid.go | 59 | 3 funcs + 1 const | 3 |
| cmd/gilir/command_client.go | 194 | 4 | 8 |
| cmd/gilir/main.go | 217 | 8 (routing/DB/env only) | 8 |

Verification artefacts: `audit/cli/logs/` (help and skill diffs, serve/signal
logs), `audit/cli/run.sh` (both binaries), `audit/cli/mock.py` and
`audit/cli/fault.py` (shape/fault servers), `audit/cli/detail.py` (status
renders), `audit/cli/statuscmp.sh` (status-filter matrix). All processes
started for this audit were killed; only other agents' servers remain.
