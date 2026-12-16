///|
pub fn skill_markdown() -> String {
  (
    #|# Gilir manual
    #|
    #|Gilir is a task queue for coding agents. This manual carries the workflows and
    #|invariants; for flags and arguments, run `gilir --help` or
    #|`gilir <command> --help`.
    #|
    #|## IDs
    #|
    #|`<task_id>` is the full task ID, including the `GILIR-` prefix. Project,
    #|repository and comment IDs are bare positive integers.
    #|
    #|## Task states
    #|
    #|Every task is in exactly one state. The parent states are `backlog`, `todo`,
    #|`in-progress`, `waiting`, `blocked`, `failed`, `in-review` and `done`; the
    #|exact substate (`todo.changes_requested`, `waiting.input`,
    #|`blocked.timeout_idle`, ...) is the task's `status`, and `status_detail` says
    #|what it waits on or why it failed. `gilir list --status <parent>` matches every
    #|substate below it.
    #|
    #|- `backlog`: not queued. `todo`: queued for dispatch; `todo.changes_requested`
    #|  and `todo.unblocked` go ahead of others at the same priority.
    #|- `in-progress`: a dispatched OpenCode session tree is working. Subagents and
    #|  background shells in the task worktree count as work.
    #|- `waiting`: the session waits on a person, either a pending question or
    #|  permission (`waiting.input`) or because it went idle without moving the task
    #|  to review (`waiting.idle`). A waiting task keeps its concurrency slot.
    #|- `blocked`: `blocked.manual` comes from `gilir block`. After 15 minutes in
    #|  `waiting`, Gilir moves the task to `blocked.timeout_input` or
    #|  `blocked.timeout_idle` and frees its slot so the queue moves on. The
    #|  OpenCode session is never interrupted, and when the session continues, the
    #|  task resumes `in-progress` by itself.
    #|- `failed`: the session failed or vanished. Moving the task to `todo` retries
    #|  it.
    #|
    #|Continuing any linked OpenCode session of a task moves it back to
    #|`in-progress` automatically, except when it is `blocked.manual`: a manual block
    #|is a human decision and OpenCode activity never lifts it.
    #|
    #|## Listing tasks
    #|
    #|`gilir list` shows the active queue only (everything except `backlog` and
    #|`done`), grouped by urgency and capped at 30 rows. `--all` widens the scope
    #|to every status, `--status <s1,s2>` selects comma-separated parent or leaf
    #|states, and `--search <query>` matches every whitespace-separated term
    #|case-insensitively across title, body and status detail in all statuses
    #|(including backlog and done). The cap is independent of `--all`: use
    #|`--limit <n>` for another cap or `--limit 0` for unlimited. The list rows
    #|are summaries; run `gilir show <task_id>` for the full body and activity.
    #|
    #|## Working a task
    #|
    #|The brief in your opening message is the task as dispatched. Run
    #|`gilir show <task_id>` for later comments, and when resuming a prior attempt,
    #|read its `sessions` and `activity` before editing.
    #|
    #|Work in the OpenCode worktree listed on the task's latest session, not in the
    #|repository's main checkout. Gilir neither creates nor tracks branches. The
    #|worktree is reused for every attempt, and Gilir never deletes it.
    #|
    #|### Updating a task
    #|
    #|Tag every write with your own actor. Comment edit and removal require the actor
    #|that wrote the comment. A dispatched parent reads its session ID from
    #|`sessions` in `gilir show <task_id>`; a subagent uses its own.
    #|
    #|```sh
    #|task_id='<task_id>'
    #|session_id=ses_your_opencode_session
    #|gilir comment "$task_id" "Progress: parser and tests are in place." --actor "agent:$session_id"
    #|```
    #|
    #|When the work is ready, you must move the task to review yourself. Gilir never
    #|does it for you: a session that stops without this step only reaches `waiting`,
    #|and is blocked after 15 minutes.
    #|
    #|```sh
    #|gilir update "$task_id" --status in-review --actor "agent:$session_id"
    #|```
    #|
    #|If you cannot continue without a person, block the task instead of finishing
    #|it:
    #|
    #|```sh
    #|gilir block "$task_id" --message "Waiting on the **ledger** migration." --actor "agent:$session_id"
    #|```
    #|
    #|Only `todo`, `in-progress` and `waiting` tasks can be blocked; `backlog` is not
    #|queued, so there is nothing to block. A blocked task is never dispatched and
    #|never reaches review, so its dependents stay held, and OpenCode activity never
    #|lifts a manual block. Clearing the block takes an optional message:
    #|
    #|```sh
    #|gilir unblock "$task_id" --message "Migration landed." --actor "agent:$session_id"
    #|```
    #|
    #|Unblocking resumes a task whose session is still open, or returns it to
    #|`todo.unblocked`, queued ahead of other tasks at the same priority. A task timed
    #|out on a pending question or permission cannot be unblocked: answer it in the
    #|OpenCode session `gilir show` links to, and the task resumes by itself.
    #|
    #|## Human-requested queue and planning work
    #|
    #|Only do these when the human asks.
    #|
    #|```sh
    #|gilir repo add /srv/payments                 # auto-creates project "payments"
    #|gilir repo add /srv/payments --project 3     # links an existing project
    #|gilir repo list                              # every repo with its project_ids
    #|gilir create "Fix rounding" --repo 1 --status todo --priority high
    #|gilir depend '<task_id>' '<blocker_task_id>' # the first task waits for the second
    #|gilir delete '<task_id>'
    #|```
    #|
    #|- Repository paths resolve on the service host, not yours. A repository shared
    #|  by several projects needs `--project` on `create`; a single-project
    #|  repository infers it.
    #|- `create` defaults to `backlog`; `--status todo` enqueues it. Runtime states
    #|  (`in-progress`, `waiting`, `blocked`, `failed`) cannot be set directly.
    #|- `depend` requires both tasks in one project. A dependency clears when the
    #|  blocker reaches `in-review` or `done`, so a blocked blocker keeps dependents
    #|  waiting.
    #|- `delete` refuses a task with a reserved dispatch attempt or with dependents.
    #|  The audit history survives.
    #|- Queue controls run only on the machine hosting the service, never through a
    #|  remote `GILIR_URL`: `gilir service status`, `gilir service pause`,
    #|  `gilir service resume`, `gilir service concurrency 2`, `gilir service reload`.
    #|- `gilir self-update` replaces the binary under the running service. When a
    #|  task needs a newer release, tell the human rather than running it.
    #|
    #|### Hooks
    #|
    #|Managed `gilir service` loads one hook object per `*.json` file from
    #|`$XDG_DATA_HOME/gilir/hooks/` (default `~/.local/share/gilir/hooks/`);
    #|non-`.json` files are ignored. After adding, editing, or removing a file, run
    #|`gilir service reload` on the host. Standalone `gilir serve` loads hooks only
    #|when `GILIR_HOOKS` points to a JSON array file (which overrides the default
    #|folder if set on `gilir service`).
    #|
    #|```json
    #|{"name": "watcher", "events": ["task.status_changed"], "command": ["/path/to/hook.sh"]}
    #|```
    #|
    #|- Fields: `name` (cursor key, unique across files), optional `events`
    #|  (defaults to task/dependency/session events), and exactly one of `command`
    #|  (argv array, no shell, event JSON on stdin) or `url` (HTTP POST).
    #|- Envelope: `{"id", "timestamp", "actor", "type", "data"}`. For
    #|  `task.status_changed`, `data` has `task_id`, `old`, `new`, `reason`, `detail`.
    #|  Other key events: `task.commented`, `session.outcome`.
    #|- **30s timeout and process-group kill:** Finish synchronously within 30s —
    #|  trigger long work via an async HTTP/API call before exiting 0. Gilir runs
    #|  command hooks in their own process group and sends `SIGKILL` to the group on
    #|  exit, terminating backgrounded children.
    #|- New hooks start at the latest event (no history replay). Delivery is
    #|  at-least-once with backoff retry (blocking only that hook's cursor). Command
    #|  hooks receive `GILIR_ACTOR=hook:<name>`, `GILIR_EVENT_ID`, and the service's
    #|  own `GILIR_URL` (OpenCode passwords stripped), and never receive their own
    #|  writes back.
    #|
    #|### Writing task bodies
    #|
    #|The body becomes the implementer's brief. The implementer has none of your
    #|context and weaker judgement than yours, so the brief leaves it nothing to find
    #|or decide again: the outcome, the files and facts it needs, every decision
    #|already made with its reason, constraints, and completion criteria.
    #|
    #|## Human-requested reviews
    #|
    #|Review only when the human asks, and never approve a task you worked on.
    #|Approval moves an `in-review` task to `done`. Requesting changes requires a
    #|message, returns the task to `todo.changes_requested`, and records the message
    #|as a comment:
    #|
    #|```sh
    #|gilir approve '<task_id>' --actor "agent:$session_id"
    #|gilir request-changes '<task_id>' --message "Add a rounding test." --actor "agent:$session_id"
    #|```
  ) +
  "\n"
}
